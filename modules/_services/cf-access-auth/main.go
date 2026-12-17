package main

import (
	"context"
	"crypto"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rsa"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"math/big"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strings"
	"sync"
	"syscall"
	"time"
)

const (
	jwtHeaderName        = "Cf-Access-Jwt-Assertion"
	emailHeaderName      = "Cf-Access-Authenticated-User-Email"
	remoteUserHeaderName = "Remote-User"
	maxJWKSBodyBytes     = 1 << 20 // 1 MiB
	minRSAModulusBits    = 2048
)

var (
	errMissingToken      = errors.New("missing Cf-Access-Jwt-Assertion header")
	errMalformedToken    = errors.New("malformed JWT")
	errUnsupportedAlg    = errors.New("unsupported JWT algorithm")
	errMissingKID        = errors.New("missing JWT key id")
	errKeyNotFound       = errors.New("signing key not found in JWKS")
	errInvalidSignature  = errors.New("invalid JWT signature")
	errInvalidIssuer     = errors.New("invalid JWT issuer")
	errTokenExpired      = errors.New("JWT expired")
	errTokenNotYetValid  = errors.New("JWT not yet valid")
	errUnknownService    = errors.New("unknown protected service")
	errHostMismatch      = errors.New("forwarded host does not match service")
	errMissingAudience   = errors.New("service audience not configured")
	errAudienceMismatch  = errors.New("JWT audience mismatch")
	errMissingEmail      = errors.New("JWT email claim missing or invalid")
	errUnmappedEmailUser = errors.New("verified email is not authorized for service")
)

type ServicePolicy struct {
	Hostname      string            `json:"hostname"`
	Audience      string            `json:"audience,omitempty"`
	RemoteUserMap map[string]string `json:"remoteUserMap,omitempty"`
}

type PolicyConfig struct {
	TeamDomain string                   `json:"teamDomain"`
	Services   map[string]ServicePolicy `json:"services"`
}

type jwtHeader struct {
	Alg string `json:"alg"`
	KID string `json:"kid"`
	Typ string `json:"typ"`
}

type audienceClaim []string

func (a *audienceClaim) UnmarshalJSON(data []byte) error {
	var single string
	if err := json.Unmarshal(data, &single); err == nil {
		*a = []string{single}
		return nil
	}
	var multi []string
	if err := json.Unmarshal(data, &multi); err == nil {
		*a = multi
		return nil
	}
	return errors.New("aud claim must be a string or array of strings")
}

type jwtClaims struct {
	Iss   string        `json:"iss"`
	Aud   audienceClaim `json:"aud"`
	Exp   *int64        `json:"exp"`
	Nbf   *int64        `json:"nbf"`
	Iat   *int64        `json:"iat"`
	Email string        `json:"email"`
	Sub   string        `json:"sub"`
}

type jwk struct {
	KID string `json:"kid"`
	Kty string `json:"kty"`
	Alg string `json:"alg"`
	Use string `json:"use"`
	N   string `json:"n"`
	E   string `json:"e"`
	Crv string `json:"crv"`
	X   string `json:"x"`
	Y   string `json:"y"`
}

type jwksResponse struct {
	Keys []jwk `json:"keys"`
}

type parsedKey struct {
	alg string
	pub crypto.PublicKey
}

type jwksCache struct {
	url        string
	client     *http.Client
	ttl        time.Duration
	minRefresh time.Duration
	now        func() time.Time

	mu          sync.RWMutex
	keys        map[string]parsedKey
	fetchedAt   time.Time
	lastAttempt time.Time

	refreshMu sync.Mutex
}

func newJWKSCache(url string, client *http.Client, ttl, minRefresh time.Duration, now func() time.Time) *jwksCache {
	if client == nil {
		client = &http.Client{Timeout: 5 * time.Second}
	}
	if now == nil {
		now = time.Now
	}
	return &jwksCache{
		url:        url,
		client:     client,
		ttl:        ttl,
		minRefresh: minRefresh,
		now:        now,
		keys:       make(map[string]parsedKey),
	}
}

func (c *jwksCache) GetKey(ctx context.Context, kid string) (parsedKey, error) {
	now := c.now()
	c.mu.RLock()
	k, ok := c.keys[kid]
	expired := c.fetchedAt.IsZero() || now.Sub(c.fetchedAt) >= c.ttl
	c.mu.RUnlock()

	if ok && !expired {
		return k, nil
	}

	if err := c.refresh(ctx, !ok); err != nil {
		// Fail closed if key is unknown or cache is expired/empty.
		c.mu.RLock()
		k2, ok2 := c.keys[kid]
		stillValid := !c.fetchedAt.IsZero() && c.now().Sub(c.fetchedAt) < c.ttl
		c.mu.RUnlock()
		if ok2 && stillValid {
			return k2, nil
		}
		return parsedKey{}, fmt.Errorf("jwks refresh failed: %w", err)
	}

	c.mu.RLock()
	k, ok = c.keys[kid]
	c.mu.RUnlock()
	if !ok {
		return parsedKey{}, errKeyNotFound
	}
	return k, nil
}

func (c *jwksCache) refresh(ctx context.Context, unknownKID bool) error {
	c.refreshMu.Lock()
	defer c.refreshMu.Unlock()

	now := c.now()
	c.mu.RLock()
	lastAttempt := c.lastAttempt
	fetchedAt := c.fetchedAt
	hasKeys := len(c.keys) > 0
	c.mu.RUnlock()

	if !lastAttempt.IsZero() && now.Sub(lastAttempt) < c.minRefresh {
		if unknownKID {
			return errKeyNotFound
		}
		if hasKeys && now.Sub(fetchedAt) < c.ttl {
			return nil
		}
		return errors.New("jwks refresh throttled")
	}

	c.mu.Lock()
	c.lastAttempt = now
	c.mu.Unlock()

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, c.url, nil)
	if err != nil {
		return err
	}
	req.Header.Set("Accept", "application/json")

	resp, err := c.client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("unexpected JWKS HTTP status %d", resp.StatusCode)
	}

	body, err := io.ReadAll(io.LimitReader(resp.Body, maxJWKSBodyBytes+1))
	if err != nil {
		return err
	}
	if len(body) > maxJWKSBodyBytes {
		return errors.New("JWKS response exceeds maximum size")
	}

	var doc jwksResponse
	if err := json.Unmarshal(body, &doc); err != nil {
		return fmt.Errorf("decode JWKS JSON: %w", err)
	}

	parsed := make(map[string]parsedKey, len(doc.Keys))
	for _, k := range doc.Keys {
		if k.KID == "" {
			continue
		}
		if k.Use != "" && k.Use != "sig" {
			continue
		}
		pub, err := parseJWK(k)
		if err != nil {
			continue
		}
		parsed[k.KID] = parsedKey{
			alg: k.Alg,
			pub: pub,
		}
	}
	if len(parsed) == 0 {
		return errors.New("JWKS contains no valid signing keys")
	}

	c.mu.Lock()
	c.keys = parsed
	c.fetchedAt = c.now()
	c.mu.Unlock()
	return nil
}

func parseJWK(k jwk) (crypto.PublicKey, error) {
	switch k.Kty {
	case "RSA":
		nBytes, err := base64.RawURLEncoding.DecodeString(k.N)
		if err != nil || len(nBytes) == 0 {
			return nil, errors.New("invalid RSA modulus")
		}
		eBytes, err := base64.RawURLEncoding.DecodeString(k.E)
		if err != nil || len(eBytes) == 0 || len(eBytes) > 8 {
			return nil, errors.New("invalid RSA exponent")
		}
		n := new(big.Int).SetBytes(nBytes)
		if n.BitLen() < minRSAModulusBits {
			return nil, errors.New("RSA modulus too small")
		}
		e := 0
		for _, b := range eBytes {
			e = (e << 8) | int(b)
		}
		if e < 3 || e%2 == 0 {
			return nil, errors.New("invalid RSA exponent value")
		}
		return &rsa.PublicKey{N: n, E: e}, nil

	case "EC":
		var curve elliptic.Curve
		switch k.Crv {
		case "P-256":
			curve = elliptic.P256()
		case "P-384":
			curve = elliptic.P384()
		case "P-521":
			curve = elliptic.P521()
		default:
			return nil, errors.New("unsupported EC curve")
		}
		xBytes, err := base64.RawURLEncoding.DecodeString(k.X)
		if err != nil || len(xBytes) == 0 {
			return nil, errors.New("invalid EC x coordinate")
		}
		yBytes, err := base64.RawURLEncoding.DecodeString(k.Y)
		if err != nil || len(yBytes) == 0 {
			return nil, errors.New("invalid EC y coordinate")
		}
		x := new(big.Int).SetBytes(xBytes)
		y := new(big.Int).SetBytes(yBytes)
		if !curve.IsOnCurve(x, y) {
			return nil, errors.New("EC point not on curve")
		}
		return &ecdsa.PublicKey{Curve: curve, X: x, Y: y}, nil

	default:
		return nil, errors.New("unsupported JWK key type")
	}
}

type Verifier struct {
	teamDomain string
	jwks       *jwksCache
	clockSkew  time.Duration
	now        func() time.Time

	mu             sync.RWMutex
	servicesByName map[string]ServicePolicy
	servicesByHost map[string]string
}

func normalizeHost(raw string) string {
	h := strings.TrimSpace(raw)
	if h == "" {
		return ""
	}
	if host, _, err := net.SplitHostPort(h); err == nil {
		h = host
	}
	h = strings.TrimSuffix(h, ".")
	return strings.ToLower(h)
}

func normalizePolicy(cfg PolicyConfig, audiences map[string]string) (string, map[string]ServicePolicy, map[string]string, error) {
	teamDomain := strings.TrimRight(strings.TrimSpace(cfg.TeamDomain), "/")
	if teamDomain == "" || !strings.HasPrefix(teamDomain, "https://") {
		return "", nil, nil, errors.New("teamDomain must be an https:// URL")
	}

	byName := make(map[string]ServicePolicy, len(cfg.Services))
	byHost := make(map[string]string, len(cfg.Services))
	for name, svc := range cfg.Services {
		host := normalizeHost(svc.Hostname)
		if host == "" {
			return "", nil, nil, fmt.Errorf("service %q missing hostname", name)
		}
		aud := strings.TrimSpace(svc.Audience)
		if override, ok := audiences[name]; ok {
			aud = strings.TrimSpace(override)
		}
		userMap := make(map[string]string, len(svc.RemoteUserMap))
		for email, user := range svc.RemoteUserMap {
			e := strings.ToLower(strings.TrimSpace(email))
			u := strings.TrimSpace(user)
			if e != "" && u != "" {
				userMap[e] = u
			}
		}
		byName[name] = ServicePolicy{
			Hostname:      host,
			Audience:      aud,
			RemoteUserMap: userMap,
		}
		byHost[host] = name
	}
	return teamDomain, byName, byHost, nil
}

func NewVerifier(cfg PolicyConfig, audiences map[string]string, jwksURL string, client *http.Client, cacheTTL, minRefresh, clockSkew time.Duration, now func() time.Time) (*Verifier, error) {
	teamDomain, byName, byHost, err := normalizePolicy(cfg, audiences)
	if err != nil {
		return nil, err
	}
	if jwksURL == "" {
		jwksURL = teamDomain + "/cdn-cgi/access/certs"
	}
	if now == nil {
		now = time.Now
	}
	return &Verifier{
		teamDomain:     teamDomain,
		jwks:           newJWKSCache(jwksURL, client, cacheTTL, minRefresh, now),
		clockSkew:      clockSkew,
		now:            now,
		servicesByName: byName,
		servicesByHost: byHost,
	}, nil
}

func (v *Verifier) UpdateAudiences(audiences map[string]string) {
	v.mu.Lock()
	defer v.mu.Unlock()
	for name, svc := range v.servicesByName {
		if aud, ok := audiences[name]; ok {
			svc.Audience = strings.TrimSpace(aud)
			v.servicesByName[name] = svc
		}
	}
}

func (v *Verifier) resolveService(serviceParam, forwardedHost string) (string, ServicePolicy, error) {
	host := normalizeHost(forwardedHost)

	v.mu.RLock()
	defer v.mu.RUnlock()

	if serviceParam != "" {
		svc, ok := v.servicesByName[serviceParam]
		if !ok {
			return "", ServicePolicy{}, errUnknownService
		}
		if host != "" && host != svc.Hostname {
			return "", ServicePolicy{}, errHostMismatch
		}
		return serviceParam, svc, nil
	}

	if host == "" {
		return "", ServicePolicy{}, errUnknownService
	}
	name, ok := v.servicesByHost[host]
	if !ok {
		return "", ServicePolicy{}, errUnknownService
	}
	return name, v.servicesByName[name], nil
}

func verifySignature(alg string, key parsedKey, signingInput, sig []byte) error {
	if key.alg != "" && key.alg != alg {
		return errUnsupportedAlg
	}

	var hashAlgo crypto.Hash
	var expectedCurve elliptic.Curve
	switch alg {
	case "RS256":
		hashAlgo = crypto.SHA256
	case "RS384":
		hashAlgo = crypto.SHA384
	case "RS512":
		hashAlgo = crypto.SHA512
	case "ES256":
		hashAlgo = crypto.SHA256
		expectedCurve = elliptic.P256()
	case "ES384":
		hashAlgo = crypto.SHA384
		expectedCurve = elliptic.P384()
	case "ES512":
		hashAlgo = crypto.SHA512
		expectedCurve = elliptic.P521()
	default:
		return errUnsupportedAlg
	}

	h := hashAlgo.New()
	h.Write(signingInput)
	digest := h.Sum(nil)

	if strings.HasPrefix(alg, "RS") {
		rsaPub, ok := key.pub.(*rsa.PublicKey)
		if !ok {
			return errInvalidSignature
		}
		if err := rsa.VerifyPKCS1v15(rsaPub, hashAlgo, digest, sig); err != nil {
			return errInvalidSignature
		}
		return nil
	}

	ecPub, ok := key.pub.(*ecdsa.PublicKey)
	if !ok || ecPub.Curve != expectedCurve {
		return errInvalidSignature
	}
	coordSize := (expectedCurve.Params().BitSize + 7) / 8
	if len(sig) != 2*coordSize {
		return errInvalidSignature
	}
	r := new(big.Int).SetBytes(sig[:coordSize])
	s := new(big.Int).SetBytes(sig[coordSize:])
	if !ecdsa.Verify(ecPub, digest, r, s) {
		return errInvalidSignature
	}
	return nil
}

func isValidHeaderValue(s string) bool {
	if s == "" {
		return false
	}
	for i := 0; i < len(s); i++ {
		if s[i] == '\r' || s[i] == '\n' || s[i] == 0 {
			return false
		}
	}
	return true
}

func audienceMatches(claims []string, expected string) bool {
	expBytes := []byte(expected)
	for _, aud := range claims {
		if subtle.ConstantTimeCompare([]byte(aud), expBytes) == 1 {
			return true
		}
	}
	return false
}

type authResult struct {
	Email      string
	RemoteUser string
}

func (v *Verifier) verifyRequest(ctx context.Context, serviceParam, forwardedHost, rawToken string) (authResult, int, error) {
	_, svc, err := v.resolveService(serviceParam, forwardedHost)
	if err != nil {
		return authResult{}, http.StatusForbidden, err
	}
	if svc.Audience == "" {
		return authResult{}, http.StatusForbidden, errMissingAudience
	}

	token := strings.TrimSpace(rawToken)
	if token == "" {
		return authResult{}, http.StatusUnauthorized, errMissingToken
	}

	parts := strings.Split(token, ".")
	if len(parts) != 3 || parts[0] == "" || parts[1] == "" || parts[2] == "" {
		return authResult{}, http.StatusUnauthorized, errMalformedToken
	}

	headerBytes, err := base64.RawURLEncoding.DecodeString(parts[0])
	if err != nil {
		return authResult{}, http.StatusUnauthorized, errMalformedToken
	}
	var hdr jwtHeader
	if err := json.Unmarshal(headerBytes, &hdr); err != nil {
		return authResult{}, http.StatusUnauthorized, errMalformedToken
	}
	switch hdr.Alg {
	case "RS256", "RS384", "RS512", "ES256", "ES384", "ES512":
	default:
		return authResult{}, http.StatusUnauthorized, errUnsupportedAlg
	}
	if hdr.KID == "" {
		return authResult{}, http.StatusUnauthorized, errMissingKID
	}

	sigBytes, err := base64.RawURLEncoding.DecodeString(parts[2])
	if err != nil {
		return authResult{}, http.StatusUnauthorized, errMalformedToken
	}

	key, err := v.jwks.GetKey(ctx, hdr.KID)
	if err != nil {
		return authResult{}, http.StatusUnauthorized, err
	}

	signingInput := []byte(parts[0] + "." + parts[1])
	if err := verifySignature(hdr.Alg, key, signingInput, sigBytes); err != nil {
		return authResult{}, http.StatusUnauthorized, err
	}

	payloadBytes, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return authResult{}, http.StatusUnauthorized, errMalformedToken
	}
	var claims jwtClaims
	if err := json.Unmarshal(payloadBytes, &claims); err != nil {
		return authResult{}, http.StatusUnauthorized, errMalformedToken
	}

	iss := strings.TrimRight(strings.TrimSpace(claims.Iss), "/")
	if subtle.ConstantTimeCompare([]byte(iss), []byte(v.teamDomain)) != 1 {
		return authResult{}, http.StatusUnauthorized, errInvalidIssuer
	}

	nowUnix := v.now().Unix()
	skew := int64(v.clockSkew.Seconds())

	if claims.Exp == nil || nowUnix >= *claims.Exp+skew {
		return authResult{}, http.StatusUnauthorized, errTokenExpired
	}
	if claims.Nbf != nil && nowUnix+skew < *claims.Nbf {
		return authResult{}, http.StatusUnauthorized, errTokenNotYetValid
	}
	if claims.Iat != nil && *claims.Iat > nowUnix+skew {
		return authResult{}, http.StatusUnauthorized, errTokenNotYetValid
	}

	if !audienceMatches(claims.Aud, svc.Audience) {
		return authResult{}, http.StatusForbidden, errAudienceMismatch
	}

	email := strings.TrimSpace(claims.Email)
	if !isValidHeaderValue(email) {
		return authResult{}, http.StatusForbidden, errMissingEmail
	}

	res := authResult{Email: email}
	if len(svc.RemoteUserMap) > 0 {
		mapped, ok := svc.RemoteUserMap[strings.ToLower(email)]
		if !ok || !isValidHeaderValue(mapped) {
			return authResult{}, http.StatusForbidden, errUnmappedEmailUser
		}
		res.RemoteUser = mapped
	}

	return res, http.StatusOK, nil
}

func (v *Verifier) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	switch r.URL.Path {
	case "/healthz":
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("ok\n"))
		return
	case "/verify":
		serviceParam := strings.TrimSpace(r.URL.Query().Get("service"))
		forwardedHost := r.Header.Get("X-Forwarded-Host")
		rawToken := r.Header.Get(jwtHeaderName)

		res, status, err := v.verifyRequest(r.Context(), serviceParam, forwardedHost, rawToken)
		if err != nil {
			log.Printf("auth denied: service=%q host=%q status=%d reason=%v", serviceParam, normalizeHost(forwardedHost), status, err)
			http.Error(w, http.StatusText(status), status)
			return
		}

		w.Header().Set(emailHeaderName, res.Email)
		if res.RemoteUser != "" {
			w.Header().Set(remoteUserHeaderName, res.RemoteUser)
		}
		w.WriteHeader(http.StatusOK)
	default:
		http.NotFound(w, r)
	}
}

func loadPolicyFile(path string) (PolicyConfig, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return PolicyConfig{}, err
	}
	var cfg PolicyConfig
	if err := json.Unmarshal(data, &cfg); err != nil {
		return PolicyConfig{}, err
	}
	return cfg, nil
}

func loadAudiencesFile(path string) (map[string]string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var audiences map[string]string
	if err := json.Unmarshal(data, &audiences); err != nil {
		return nil, err
	}
	return audiences, nil
}

func main() {
	var (
		listenAddr    = flag.String("listen", "127.0.0.1:4181", "Loopback address to listen on")
		configPath    = flag.String("config", "", "Path to policy JSON configuration")
		audiencesPath = flag.String("audiences-file", "", "Optional path to JSON map of service name to Cloudflare Access AUD tag")
		jwksURL       = flag.String("jwks-url", "", "Override JWKS URL (defaults to <teamDomain>/cdn-cgi/access/certs)")
		cacheTTL      = flag.Duration("jwks-cache-ttl", time.Hour, "JWKS cache TTL")
		minRefresh    = flag.Duration("jwks-min-refresh", 30*time.Second, "Minimum interval between JWKS refresh attempts")
		clockSkew     = flag.Duration("clock-skew", 30*time.Second, "Allowed clock skew for exp/nbf checks")
	)
	flag.Parse()

	if *configPath == "" {
		log.Fatal("--config is required")
	}

	cfg, err := loadPolicyFile(*configPath)
	if err != nil {
		log.Fatalf("load config %s: %v", *configPath, err)
	}

	var audiences map[string]string
	if *audiencesPath != "" {
		audiences, err = loadAudiencesFile(*audiencesPath)
		if err != nil {
			log.Printf("warning: failed to load audiences file %s (failing closed until loaded): %v", *audiencesPath, err)
		}
	}

	verifier, err := NewVerifier(cfg, audiences, *jwksURL, nil, *cacheTTL, *minRefresh, *clockSkew, nil)
	if err != nil {
		log.Fatalf("init verifier: %v", err)
	}

	if *audiencesPath != "" {
		sighup := make(chan os.Signal, 1)
		signal.Notify(sighup, syscall.SIGHUP)
		go func() {
			for range sighup {
				updated, err := loadAudiencesFile(*audiencesPath)
				if err != nil {
					log.Printf("reload audiences file %s failed: %v", *audiencesPath, err)
					continue
				}
				verifier.UpdateAudiences(updated)
				log.Printf("reloaded %d service audiences from %s", len(updated), *audiencesPath)
			}
		}()
	}

	srv := &http.Server{
		Addr:              *listenAddr,
		Handler:           verifier,
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       10 * time.Second,
		WriteTimeout:      10 * time.Second,
		IdleTimeout:       60 * time.Second,
	}

	log.Printf("cf-access-auth listening on %s (team=%s)", *listenAddr, verifier.teamDomain)
	if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		log.Fatalf("server error: %v", err)
	}
}
