#ifndef LV_SWITCH_INPUT_H
#define LV_SWITCH_INPUT_H

#include <stdatomic.h>
#include <switch.h>
#include "../../shared/InputReport.h"

typedef struct {
    UsbDsEndpoint *endpoint;
    const atomic_bool *running;
    void (*log)(const char *stage, Result rc);
    void (*rumble)(const LVInputRumble *report);
} LVInputReceiver;

void lvInputReceive(void *context);
#endif
