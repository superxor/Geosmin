#ifndef USB_NATIVE_H
#define USB_NATIVE_H

#include <stddef.h>
#include <stdint.h>

/// Writes a description of the named DAC's UAC2 alternate settings into `buf`.
/// `product_name` is the Core Audio output name. Returns 0 when a RAW_DATA
/// (native DSD) alternate setting was found.
int usb_native_describe(const char *product_name, char *buf, size_t len);

/// Claims the named DAC and selects its native-DSD alternate setting.
/// `slot_rate_hz` is the USB frame rate (DSD bit rate / 32): 705600 for DSD512.
/// Returns 0 on success. `out_session` receives an opaque session.
int usb_native_open(const char *product_name, uint32_t slot_rate_hz, void **out_session, char *err, size_t err_len);

/// Sends interleaved native-DSD frames. Each frame is 8 bytes: 4 MSB-first
/// DSD bytes for the left channel, then 4 for the right. Blocks until the
/// USB bus accepts them. Returns 0 on success.
int usb_native_write(void *session, const uint8_t *frames, uint32_t frame_count);

/// Releases the DAC and re-enumerates it so Core Audio can see it again.
void usb_native_close(void *session);

#endif
