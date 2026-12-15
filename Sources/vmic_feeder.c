// Producer shim for the "Siri Remote" virtual microphone ring (Driver/vmic_shared.h).
// Non-static wrappers so Swift can call them.
#include "../Driver/vmic_shared.h"

void *rp_vmic_open(void) { return vmic_producer_open(); }
void rp_vmic_begin(void *r) { vmic_session_begin((VMicRing *)r); }
void rp_vmic_end(void *r) { vmic_session_end((VMicRing *)r); }
void rp_vmic_write(void *r, const float *src, uint32_t n) { vmic_write((VMicRing *)r, src, n); }
void rp_vmic_close(void *r) { vmic_producer_close((VMicRing *)r); }
