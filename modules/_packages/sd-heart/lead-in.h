#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* Heart submits a whole render before the transport splits it into chunks.
 * Consume the first nonempty buffer even if it is entirely silent. */
static inline size_t
heart_leading_skip (bool *started, const int16_t *pcm, size_t n, int rate)
{
  if (*started || !n)
    return 0;
  *started = true;
  size_t zeros = 0;
  while (zeros < n && pcm[zeros] == 0)
    zeros++;
  const size_t keep = rate / 50; /* 20 ms */
  return zeros < n && zeros > keep ? zeros - keep : 0;
}
