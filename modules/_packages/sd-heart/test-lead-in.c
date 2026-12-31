#undef NDEBUG
#include <assert.h>
#include "lead-in.h"

int
main (void)
{
  int16_t pcm[6000] = { 0 };
  bool started = false;
  assert (heart_leading_skip (&started, pcm, 0, 24000) == 0);
  pcm[5010] = -1;
  pcm[5011] = 1;
  assert (heart_leading_skip (&started, pcm, 6000, 24000) == 4530);
  /* Later pieces, including a split retry, retain their entire pause. */
  assert (heart_leading_skip (&started, pcm, 6000, 24000) == 0);

  started = false;
  assert (heart_leading_skip (&started, pcm, 5010, 24000) == 0);
  assert (heart_leading_skip (&started, pcm, 6000, 24000) == 0);

  /* A new message after STOP owns independent state. */
  started = false;
  assert (heart_leading_skip (&started, pcm, 6000, 24000) == 4530);
  started = false;
  pcm[480] = 1;
  assert (heart_leading_skip (&started, pcm, 6000, 24000) == 0);
  started = false;
  assert (heart_leading_skip (&started, pcm + 480, 1, 24000) == 0);
}
