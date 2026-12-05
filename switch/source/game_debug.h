#pragma once

#include <switch.h>

typedef struct {
    u64 start;
    u64 end;
} LvGameDebugRegion;

typedef struct {
    Mutex lock;
    Thread thread;
    CondVar ready_cv;
    Handle handle;
    u64 program_id;
    u64 process_id;
    bool started;
    bool verified;
    bool ready_done;
    volatile u32 closing;
    Result status;
    LvGameDebugRegion regions[4];
    u8 region_count;
    u8 region_next;
} LvGameDebug;

Result lv_game_debug_open(LvGameDebug *debug, u64 process_id, u64 program_id);
void lv_game_debug_close(LvGameDebug *debug);
Result lv_game_debug_read(LvGameDebug *debug, u64 address, size_t size, void *out);
