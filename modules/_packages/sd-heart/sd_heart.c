/* SPDX-License-Identifier: GPL-3.0-or-later */
#include <math.h>
#include <onnxruntime_c_api.h>
#include "kokoro.h"
#include "tts-module.h"

extern char *heart_ipa (const char *data, const char *text);
extern void heart_ipa_free (char *ipa);

static gchar *root, *espeak;
static KokoroModel *model;
static gfloat *style;
static const OrtApi *ort;
static GMutex run_lock;
static OrtRunOptions *active;

static gboolean
configure (const gchar *key, const gchar *value)
{
  if (g_ascii_strcasecmp (key, "HeartModelDir") != 0)
    return FALSE;
  g_free (root);
  root = g_strdup (value);
  return TRUE;
}

static gboolean
init (gchar **msg)
{
  if (!root || !g_path_is_absolute (root))
    {
      *msg = g_strdup ("HeartModelDir must be an absolute path");
      return FALSE;
    }
  ort = OrtGetApiBase ()->GetApi (ORT_API_VERSION);
  if (!ort)
    {
      *msg = g_strdup ("incompatible ONNX Runtime");
      return FALSE;
    }
  espeak = g_build_filename (root, "espeak", NULL);
  tts_voice_add ("af_heart", "en-US", "female", root, NULL);
  return TRUE;
}

static gboolean
load (gpointer unused, GError **error)
{
  g_autofree gchar *graph = g_build_filename (root, "kokoro-v1.0-q8f16.ort", NULL);
  g_autofree gchar *config = g_build_filename (root, "config.json", NULL);
  g_autofree gchar *voice = g_build_filename (root, "af_heart.style.bin", NULL);
  g_autofree gfloat *bank = kokoro_voice_load (voice, error);
  if (!bank)
    return FALSE;
  g_autofree gchar *hash = g_compute_checksum_for_data (G_CHECKSUM_SHA256, (guchar *) bank,
                                                        510 * 256 * sizeof (gfloat));
  if (strcmp (hash, "d583ccff3cdca2f7fae535cb998ac07e9fcb90f09737b9a41fa2734ec44a8f0b") != 0)
    {
      g_set_error_literal (error, G_FILE_ERROR, G_FILE_ERROR_INVAL, "unexpected af_heart style");
      return FALSE;
    }
  char *probe = heart_ipa (espeak, "Hello");
  if (!probe)
    {
      g_set_error_literal (error, G_FILE_ERROR, G_FILE_ERROR_INVAL, "invalid English G2P data");
      return FALSE;
    }
  heart_ipa_free (probe);
  model = kokoro_model_new (graph, config, 2, NULL, error);
  if (!model)
    return FALSE;
  style = g_steal_pointer (&bank);
  TTS_DBG ("Heart session loaded");
  return TRUE;
}

static void
unload (gpointer unused)
{
  g_clear_pointer (&model, kokoro_model_free);
  g_clear_pointer (&style, g_free);
}

static void
cancel (void)
{
  g_mutex_lock (&run_lock);
  if (active)
    {
      OrtStatus *s = ort->RunOptionsSetTerminate (active);
      if (s)
        ort->ReleaseStatus (s);
    }
  g_mutex_unlock (&run_lock);
}

static gboolean
render (const gchar *text, const TtsSettings *settings, gboolean retry, GError **error)
{
  if (tts_stopped ())
    return TRUE;
  char *ipa = heart_ipa (espeak, text);
  if (!ipa)
    {
      g_set_error_literal (error, G_FILE_ERROR, G_FILE_ERROR_FAILED, "English phonemization failed");
      return FALSE;
    }
  if (!*ipa || tts_stopped ())
    {
      heart_ipa_free (ipa);
      return TRUE;
    }

  /* Number expansion can exceed the graph limit even for a short piece. */
  gboolean oversized = g_utf8_strlen (ipa, -1) > KOKORO_MAX_PHONEMES - 2;
  g_autofree gfloat *pcm = NULL;
  if (oversized)
    {
      heart_ipa_free (ipa);
      goto split;
    }
  OrtRunOptions *run = NULL;
  OrtStatus *s = ort->CreateRunOptions (&run);
  if (s)
    {
      g_set_error_literal (error, G_FILE_ERROR, G_FILE_ERROR_FAILED, ort->GetErrorMessage (s));
      ort->ReleaseStatus (s);
      heart_ipa_free (ipa);
      return FALSE;
    }
  /* Only this worker publishes a run. STOP sees it or sets the stop flag
   * before publication. Retire the handle before starting another message. */
  g_mutex_lock (&run_lock);
  active = run;
  g_mutex_unlock (&run_lock);
  gsize n = 0;
  if (!tts_stopped ())
    {
      TTS_DBG ("Heart run begin");
      pcm = kokoro_synth_full (model, style, ipa, tts_model_speed (settings),
                               &n, error, TRUE, run);
      TTS_DBG ("Heart run end: %zu samples", n);
    }
  g_mutex_lock (&run_lock);
  active = NULL;
  g_mutex_unlock (&run_lock);
  ort->ReleaseRunOptions (run);
  heart_ipa_free (ipa);
  if (tts_stopped ())
    {
      if (*error)
        TTS_DBG ("Heart interrupted: %s", (*error)->message);
      g_clear_error (error);
      return TRUE;
    }
  if (!pcm)
    return FALSE;
  /* The Fono q8f16 graph can return NaNs on ARM. Never pass those to
   * float-to-s16 conversion, which would silently turn them into zeros. */
  for (gsize i = 0; i < n; i++)
    if (!isfinite (pcm[i]))
      goto split;
  if (n)
    {
      tts_audio_float (pcm, n, KOKORO_SAMPLE_RATE);
      return TRUE;
    }
split:
  if (oversized || retry)
    {
      glong len = g_utf8_strlen (text, -1);
      const gchar *cut = g_utf8_offset_to_pointer (text, tts_cut_point (text, len / 2 + 1));
      if (cut > text && *cut && (oversized || *cut == ' '))
        {
          g_autofree gchar *left = g_strndup (text, cut - text);
          while (*cut == ' ')
            cut++;
          TTS_DBG ("Heart splitting %s", oversized ? "long input" : "invalid waveform");
          return render (left, settings, oversized && retry, error)
                 && render (cut, settings, oversized && retry, error);
        }
    }
  g_set_error_literal (error, G_FILE_ERROR, G_FILE_ERROR_FAILED, "invalid Kokoro waveform or input length");
  return FALSE;
}

static gboolean
speak (const TtsPiece *p, GError **error)
{
  return render (p->text, p->settings, TRUE, error);
}

static void
profile (const TtsVoice *voice, TtsTextProfile *p)
{
  p->normalize = FALSE; /* The English translator handles numbers and dates. */
}

static void
cleanup (void)
{
  g_free (root);
  g_free (espeak);
}

const TtsEngine tts_engine = {
  .name = "sd_heart", .prefix = "Heart", .max_models = 1, .idle_timeout = 0,
  .max_piece = 180, .config = configure, .init = init, .load = load,
  .unload = unload, .speak = speak, .text_profile = profile,
  .close = cleanup, .cancel = cancel, .sonic_pitch = TRUE,
  .trim_lead = TRUE,
};
