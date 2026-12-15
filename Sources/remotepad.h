#pragma once
#include <stdbool.h>
typedef void (*rp_connection_handler)(bool connected);
void rp_start(void);
/// True if Input Monitoring (listen-event) access is granted.
bool rp_input_monitoring_granted(void);
void rp_set_enabled(bool on);
/// Reverse the wheel-scroll direction (default on: clockwise/inward rolls down/right).
void rp_set_reverse_scroll(bool on);
/// Wheel-scroll the ring vertically only, ignoring the left/right halves (default on).
void rp_set_vertical_only(bool on);
void rp_set_connection_handler(rp_connection_handler handler);
typedef void (*rp_siri_handler)(bool down);
/// Called on the main run loop when the Siri button goes down or up (only while enabled).
void rp_set_siri_handler(rp_siri_handler handler);

// Virtual microphone producer (vmic_feeder.c wraps Driver/vmic_shared.h).
#include <stdint.h>
void *rp_vmic_open(void);
void rp_vmic_begin(void *ring);
void rp_vmic_end(void *ring);
void rp_vmic_write(void *ring, const float *src, uint32_t n);
void rp_vmic_close(void *ring);
