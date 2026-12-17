package main

import (
	"crypto"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"math/big"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"
)

type testKeyPair struct {
	kid string
	rsa *rsa.PrivateKey
	ec  *ecdsa.PrivateKey
}

func newRSAKeyPair(t *testing.T, kid string) testKeyPair {
	t.Helper()
	priv, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatalf("generate RSA key: %v", err)
	}
	return testKeyPair{kid: kid, rsa: priv}
}

func newECKeyPair(t *testing.T, kid string) testKeyPair {
	t.Helper()
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("generate EC key: %v", err)
	}
	return testKeyPair{kid: kid, ec: priv}
}

func (kp testKeyPair) toJWK() jwk {
	if kp.rsa != nil {
		eBytes := big.NewInt(int64(kp.rsa.PublicKey.E)).Bytes()
		return jwk{
			KID: kp.kid,
			Kty: "RSA",
			Alg: "RS256",
			Use: "sig",
			N:   base64.RawURLEncoding.EncodeToString(kp.rsa.PublicKey.N.Bytes()),
			E:   base64.RawURLEncoding.EncodeToString(eBytes),
		}
	}
	coordSize := (kp.ec.Curve.Params().BitSize + 7) / 8
	xBuf := make([]byte, coordSize)
	yBuf := make([]byte, coordSize)
	kp.ec.PublicKey.X.FillBytes(xBuf)
	kp.ec.PublicKey.Y.FillBytes(yBuf)
	return jwk{
		KID: kp.kid,
		Kty: "EC",
		Alg: "ES256",
		Use: "sig",
		Crv: "P-256",
		X:   base64.RawURLEncoding.EncodeToString(xBuf),
		Y:   base64.RawURLEncoding.EncodeToString(yBuf),
	}
}

func signToken(t *testing.T, kp testKeyPair, algOverride string, claims map[string]any) string {
	t.Helper()
	alg := algOverride
	if alg == "" {
		if kp.rsa != nil {
			alg = "RS256"
		} else {
			alg = "ES256"
		}
	}
	hdrJSON, err := json.Marshal(map[string]string{
		"alg": alg,
		"kid": kp.kid,
		"typ": "JWT",
	})
	if err != nil {
		t.Fatalf("marshal header: %v", err)
	}
	claimsJSON, err := json.Marshal(claims)
	if err != nil {
		t.Fatalf("marshal claims: %v", err)
	}
	hEnc := base64.RawURLEncoding.EncodeToString(hdrJSON)
	pEnc := base64.RawURLEncoding.EncodeToString(claimsJSON)
	signingInput := hEnc + "." + pEnc

	if alg == "none" {
		return signingInput + "."
	}

	digest := sha256.Sum256([]byte(signingInput))
	var sig []byte
	if kp.rsa != nil {
		sig, err = rsa.SignPKCS1v15(rand.Reader, kp.rsa, crypto.SHA256, digest[:])
		if err != nil {
			t.Fatalf("sign RSA: %v", err)
		}
	} else {
		r, s, err := ecdsa.Sign(rand.Reader, kp.ec, digest[:])
		if err != nil {
			t.Fatalf("sign EC: %v", err)
		}
		coordSize := (kp.ec.Curve.Params().BitSize + 7) / 8
		sig = make([]byte, 2*coordSize)
		r.FillBytes(sig[:coordSize])
		s.FillBytes(sig[coordSize:])
	}
	return signingInput + "." + base64.RawURLEncoding.EncodeToString(sig)
}

func epsilonTestPolicy() PolicyConfig {
	return PolicyConfig{
		TeamDomain: "https://repparw.cloudflareaccess.com",
		Services: map[string]ServicePolicy{
			"paperless": {
				Hostname: "paper.repparw.com",
				Audience: "aud-paperless-111",
			},
			"miniflux": {
				Hostname: "rss.repparw.com",
				Audience: "aud-miniflux-222",
				RemoteUserMap: map[string]string{
					"ubritos@gmail.com": "repparw",
				},
			},
			"wealthfolio": {
				Hostname: "portfolio.repparw.com",
				Audience: "aud-wealthfolio-333",
			},
			"market-desk": {
				Hostname: "market.repparw.com",
				Audience: "aud-market-desk-444",
			},
			"prowlarr": {
				Hostname: "prowlarr.repparw.com",
				Audience: "aud-prowlarr-555",
			},
		},
	}
}

func startJWKSServer(t *testing.T, keysFn func() ([]jwk, int)) (*httptest.Server, *atomic.Int32) {
	t.Helper()
	var hits atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		keys, status := keysFn()
		if status != http.StatusOK {
			w.WriteHeader(status)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(jwksResponse{Keys: keys})
	}))
	t.Cleanup(srv.Close)
	return srv, &hits
}

func TestAllFiveProtectedServicesValidAndSpoofedHeadersIgnored(t *testing.T) {
	rsaKey := newRSAKeyPair(t, "kid-rsa-1")
	ecKey := newECKeyPair(t, "kid-ec-1")
	jwksSrv, _ := startJWKSServer(t, func() ([]jwk, int) {
		return []jwk{rsaKey.toJWK(), ecKey.toJWK()}, http.StatusOK
	})

	now := time.Unix(1800000000, 0)
	v, err := NewVerifier(epsilonTestPolicy(), nil, jwksSrv.URL, jwksSrv.Client(), time.Hour, 30*time.Second, 30*time.Second, func() time.Time { return now })
	if err != nil {
		t.Fatalf("NewVerifier: %v", err)
	}

	cases := []struct {
		service        string
		host           string
		aud            string
		key            testKeyPair
		wantRemoteUser string
	}{
		{"paperless", "paper.repparw.com", "aud-paperless-111", rsaKey, ""},
		{"miniflux", "rss.repparw.com", "aud-miniflux-222", rsaKey, "repparw"},
		{"wealthfolio", "portfolio.repparw.com", "aud-wealthfolio-333", ecKey, ""},
		{"market-desk", "market.repparw.com", "aud-market-desk-444", rsaKey, ""},
		{"prowlarr", "prowlarr.repparw.com", "aud-prowlarr-555", ecKey, ""},
	}

	for _, tc := range cases {
		t.Run(tc.service, func(t *testing.T) {
			tok := signToken(t, tc.key, "", map[string]any{
				"iss":   "https://repparw.cloudflareaccess.com",
				"aud":   []string{tc.aud},
				"exp":   now.Add(10 * time.Minute).Unix(),
				"nbf":   now.Add(-1 * time.Minute).Unix(),
				"iat":   now.Add(-1 * time.Minute).Unix(),
				"email": "ubritos@gmail.com",
			})

			req := httptest.NewRequest(http.MethodPost, "/verify?service="+tc.service, nil)
			req.Header.Set("X-Forwarded-Host", tc.host+":8443")
			req.Header.Set(jwtHeaderName, tok)
			// Attacker-supplied headers must never influence output.
			req.Header.Set(emailHeaderName, "attacker@evil.example")
			req.Header.Set(remoteUserHeaderName, "admin")

			rec := httptest.NewRecorder()
			v.ServeHTTP(rec, req)

			if rec.Code != http.StatusOK {
				t.Fatalf("got status %d, want 200 (body=%q)", rec.Code, rec.Body.String())
			}
			if got := rec.Header().Get(emailHeaderName); got != "ubritos@gmail.com" {
				t.Fatalf("got email header %q, want ubritos@gmail.com", got)
			}
			if got := rec.Header().Get(remoteUserHeaderName); got != tc.wantRemoteUser {
				t.Fatalf("got Remote-User %q, want %q", got, tc.wantRemoteUser)
			}
		})
	}
}

func TestRejectsForgedInvalidAndReplayedTokens(t *testing.T) {
	rsaKey := newRSAKeyPair(t, "kid-rsa-1")
	otherKey := newRSAKeyPair(t, "kid-rsa-1") // same kid, different private key
	jwksSrv, _ := startJWKSServer(t, func() ([]jwk, int) {
		return []jwk{rsaKey.toJWK()}, http.StatusOK
	})

	now := time.Unix(1800000000, 0)
	v, err := NewVerifier(epsilonTestPolicy(), nil, jwksSrv.URL, jwksSrv.Client(), time.Hour, 30*time.Second, 30*time.Second, func() time.Time { return now })
	if err != nil {
		t.Fatalf("NewVerifier: %v", err)
	}

	validPaperlessTok := signToken(t, rsaKey, "", map[string]any{
		"iss":   "https://repparw.cloudflareaccess.com",
		"aud":   []string{"aud-paperless-111"},
		"exp":   now.Add(10 * time.Minute).Unix(),
		"email": "ubritos@gmail.com",
	})

	cases := []struct {
		name       string
		service    string
		host       string
		token      string
		wantStatus int
	}{
		{
			name:       "missing token",
			service:    "paperless",
			host:       "paper.repparw.com",
			token:      "",
			wantStatus: http.StatusUnauthorized,
		},
		{
			name:       "inert non-JWT value",
			service:    "paperless",
			host:       "paper.repparw.com",
			token:      "not-a-jwt-token",
			wantStatus: http.StatusUnauthorized,
		},
		{
			name:    "alg none rejected",
			service: "paperless",
			host:    "paper.repparw.com",
			token: signToken(t, rsaKey, "none", map[string]any{
				"iss":   "https://repparw.cloudflareaccess.com",
				"aud":   []string{"aud-paperless-111"},
				"exp":   now.Add(10 * time.Minute).Unix(),
				"email": "ubritos@gmail.com",
			}),
			wantStatus: http.StatusUnauthorized,
		},
		{
			name:    "wrong signing key",
			service: "paperless",
			host:    "paper.repparw.com",
			token: signToken(t, otherKey, "", map[string]any{
				"iss":   "https://repparw.cloudflareaccess.com",
				"aud":   []string{"aud-paperless-111"},
				"exp":   now.Add(10 * time.Minute).Unix(),
				"email": "ubritos@gmail.com",
			}),
			wantStatus: http.StatusUnauthorized,
		},
		{
			name:       "tampered signature",
			service:    "paperless",
			host:       "paper.repparw.com",
			token:      validPaperlessTok[:len(validPaperlessTok)-4] + "AAAA",
			wantStatus: http.StatusUnauthorized,
		},
		{
			name:    "wrong issuer",
			service: "paperless",
			host:    "paper.repparw.com",
			token: signToken(t, rsaKey, "", map[string]any{
				"iss":   "https://attacker.cloudflareaccess.com",
				"aud":   []string{"aud-paperless-111"},
				"exp":   now.Add(10 * time.Minute).Unix(),
				"email": "ubritos@gmail.com",
			}),
			wantStatus: http.StatusUnauthorized,
		},
		{
			name:    "expired token",
			service: "paperless",
			host:    "paper.repparw.com",
			token: signToken(t, rsaKey, "", map[string]any{
				"iss":   "https://repparw.cloudflareaccess.com",
				"aud":   []string{"aud-paperless-111"},
				"exp":   now.Add(-2 * time.Minute).Unix(),
				"email": "ubritos@gmail.com",
			}),
			wantStatus: http.StatusUnauthorized,
		},
		{
			name:    "not yet valid nbf",
			service: "paperless",
			host:    "paper.repparw.com",
			token: signToken(t, rsaKey, "", map[string]any{
				"iss":   "https://repparw.cloudflareaccess.com",
				"aud":   []string{"aud-paperless-111"},
				"exp":   now.Add(10 * time.Minute).Unix(),
				"nbf":   now.Add(2 * time.Minute).Unix(),
				"email": "ubritos@gmail.com",
			}),
			wantStatus: http.StatusUnauthorized,
		},
		{
			name:       "cross-service replay paperless to miniflux",
			service:    "miniflux",
			host:       "rss.repparw.com",
			token:      validPaperlessTok,
			wantStatus: http.StatusForbidden,
		},
		{
			name:       "cross-service replay paperless to wealthfolio",
			service:    "wealthfolio",
			host:       "portfolio.repparw.com",
			token:      validPaperlessTok,
			wantStatus: http.StatusForbidden,
		},
		{
			name:       "cross-service replay paperless to market-desk",
			service:    "market-desk",
			host:       "market.repparw.com",
			token:      validPaperlessTok,
			wantStatus: http.StatusForbidden,
		},
		{
			name:       "cross-service replay paperless to prowlarr",
			service:    "prowlarr",
			host:       "prowlarr.repparw.com",
			token:      validPaperlessTok,
			wantStatus: http.StatusForbidden,
		},
		{
			name:       "forwarded host mismatch",
			service:    "paperless",
			host:       "rss.repparw.com",
			token:      validPaperlessTok,
			wantStatus: http.StatusForbidden,
		},
		{
			name:    "miniflux unmapped email rejected",
			service: "miniflux",
			host:    "rss.repparw.com",
			token: signToken(t, rsaKey, "", map[string]any{
				"iss":   "https://repparw.cloudflareaccess.com",
				"aud":   []string{"aud-miniflux-222"},
				"exp":   now.Add(10 * time.Minute).Unix(),
				"email": "other@example.com",
			}),
			wantStatus: http.StatusForbidden,
		},
		{
			name:    "missing email claim rejected",
			service: "paperless",
			host:    "paper.repparw.com",
			token: signToken(t, rsaKey, "", map[string]any{
				"iss": "https://repparw.cloudflareaccess.com",
				"aud": []string{"aud-paperless-111"},
				"exp": now.Add(10 * time.Minute).Unix(),
			}),
			wantStatus: http.StatusForbidden,
		},
		{
			name:       "unknown service rejected",
			service:    "unknown",
			host:       "unknown.repparw.com",
			token:      validPaperlessTok,
			wantStatus: http.StatusForbidden,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			req := httptest.NewRequest(http.MethodGet, "/verify?service="+tc.service, nil)
			req.Header.Set("X-Forwarded-Host", tc.host)
			if tc.token != "" {
				req.Header.Set(jwtHeaderName, tc.token)
			}
			rec := httptest.NewRecorder()
			v.ServeHTTP(rec, req)

			if rec.Code != tc.wantStatus {
				t.Fatalf("got status %d, want %d (body=%q)", rec.Code, tc.wantStatus, rec.Body.String())
			}
			if rec.Header().Get(emailHeaderName) != "" || rec.Header().Get(remoteUserHeaderName) != "" {
				t.Fatalf("denied request must not emit identity headers")
			}
		})
	}
}

func TestJWKSCachingBoundedRefreshAndFailClosed(t *testing.T) {
	key1 := newRSAKeyPair(t, "kid-1")
	key2 := newRSAKeyPair(t, "kid-2")
	var currentKeys []jwk
	currentStatus := http.StatusOK
	currentKeys = []jwk{key1.toJWK()}

	jwksSrv, hits := startJWKSServer(t, func() ([]jwk, int) {
		return currentKeys, currentStatus
	})

	now := time.Unix(1800000000, 0)
	v, err := NewVerifier(epsilonTestPolicy(), nil, jwksSrv.URL, jwksSrv.Client(), time.Hour, 30*time.Second, 30*time.Second, func() time.Time { return now })
	if err != nil {
		t.Fatalf("NewVerifier: %v", err)
	}

	tok1 := signToken(t, key1, "", map[string]any{
		"iss":   "https://repparw.cloudflareaccess.com",
		"aud":   []string{"aud-paperless-111"},
		"exp":   now.Add(2 * time.Hour).Unix(),
		"email": "ubritos@gmail.com",
	})
	tok2 := signToken(t, key2, "", map[string]any{
		"iss":   "https://repparw.cloudflareaccess.com",
		"aud":   []string{"aud-paperless-111"},
		"exp":   now.Add(2 * time.Hour).Unix(),
		"email": "ubritos@gmail.com",
	})

	// First request fetches JWKS once.
	req := httptest.NewRequest(http.MethodGet, "/verify?service=paperless", nil)
	req.Header.Set("X-Forwarded-Host", "paper.repparw.com")
	req.Header.Set(jwtHeaderName, tok1)
	rec := httptest.NewRecorder()
	v.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || hits.Load() != 1 {
		t.Fatalf("first verify: status=%d hits=%d", rec.Code, hits.Load())
	}

	// Second request uses cached JWKS without hitting upstream.
	rec = httptest.NewRecorder()
	v.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || hits.Load() != 1 {
		t.Fatalf("cached verify: status=%d hits=%d", rec.Code, hits.Load())
	}

	// Forged/unknown kid within minRefresh cooldown does NOT trigger upstream fetch.
	req2 := httptest.NewRequest(http.MethodGet, "/verify?service=paperless", nil)
	req2.Header.Set("X-Forwarded-Host", "paper.repparw.com")
	req2.Header.Set(jwtHeaderName, tok2)
	rec = httptest.NewRecorder()
	v.ServeHTTP(rec, req2)
	if rec.Code != http.StatusUnauthorized || hits.Load() != 1 {
		t.Fatalf("throttled unknown kid: status=%d hits=%d", rec.Code, hits.Load())
	}

	// Rotate key and advance past minRefresh cooldown -> refresh succeeds and verifies key2.
	currentKeys = []jwk{key2.toJWK()}
	now = now.Add(31 * time.Second)
	rec = httptest.NewRecorder()
	v.ServeHTTP(rec, req2)
	if rec.Code != http.StatusOK || hits.Load() != 2 {
		t.Fatalf("rotated kid verify: status=%d hits=%d", rec.Code, hits.Load())
	}

	// Advance past cache TTL while JWKS endpoint fails -> must fail closed.
	currentStatus = http.StatusBadGateway
	now = now.Add(2 * time.Hour)
	rec = httptest.NewRecorder()
	v.ServeHTTP(rec, req2)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("expired cache with failing JWKS must fail closed, got %d", rec.Code)
	}
}

func TestFailsClosedWhenAudienceUnconfiguredAndLoadsAudiencesFile(t *testing.T) {
	rsaKey := newRSAKeyPair(t, "kid-1")
	jwksSrv, _ := startJWKSServer(t, func() ([]jwk, int) {
		return []jwk{rsaKey.toJWK()}, http.StatusOK
	})

	now := time.Unix(1800000000, 0)
	policy := PolicyConfig{
		TeamDomain: "https://repparw.cloudflareaccess.com",
		Services: map[string]ServicePolicy{
			"paperless": {Hostname: "paper.repparw.com"},
		},
	}

	v, err := NewVerifier(policy, nil, jwksSrv.URL, jwksSrv.Client(), time.Hour, 30*time.Second, 30*time.Second, func() time.Time { return now })
	if err != nil {
		t.Fatalf("NewVerifier: %v", err)
	}

	tok := signToken(t, rsaKey, "", map[string]any{
		"iss":   "https://repparw.cloudflareaccess.com",
		"aud":   []string{"aud-from-tofu"},
		"exp":   now.Add(10 * time.Minute).Unix(),
		"email": "ubritos@gmail.com",
	})

	req := httptest.NewRequest(http.MethodGet, "/verify?service=paperless", nil)
	req.Header.Set("X-Forwarded-Host", "paper.repparw.com")
	req.Header.Set(jwtHeaderName, tok)
	rec := httptest.NewRecorder()
	v.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("unconfigured audience must fail closed with 403, got %d", rec.Code)
	}

	// Simulate `tofu output -json service_access_audiences` file.
	audFile := filepath.Join(t.TempDir(), "audiences.json")
	if err := os.WriteFile(audFile, []byte(`{"paperless":"aud-from-tofu"}`), 0o600); err != nil {
		t.Fatalf("write audiences file: %v", err)
	}
	loaded, err := loadAudiencesFile(audFile)
	if err != nil {
		t.Fatalf("loadAudiencesFile: %v", err)
	}
	v.UpdateAudiences(loaded)

	rec = httptest.NewRecorder()
	v.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("after loading audiences file, got %d, want 200", rec.Code)
	}
}
