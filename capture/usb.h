#pragma once
#include <switch.h>

Result lv_usb_open(void);
void lv_usb_close(void);
bool lv_usb_connected(void);
bool lv_usb_send(void *ctx, uint8_t kind, uint64_t pts, const uint8_t *data, size_t size);
