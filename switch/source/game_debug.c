#include "game_debug.h"

enum {
    DebugContinueHandled = 1u << 0,
    DebugContinueAll = 1u << 2,
    KernelNoDebugEvent = 70,
};

static Result bad_input(void) {
    return MAKERESULT(Module_Libnx, LibnxError_BadInput);
}

static Result resume_game(LvGameDebug *debug, Handle handle) {
    bool debug_fault = false;
    DebugEventInfo event;
    Result read_rc;
    while (R_SUCCEEDED(read_rc = svcGetDebugEvent(&event, handle))) {
        switch (event.type) {
        case DebugEventType_CreateProcess:
            debug->verified = event.info.create_process.process_id == debug->process_id &&
                              event.info.create_process.program_id == debug->program_id;
            break;
        case DebugEventType_Exception:
            debug_fault |= event.info.exception.type != DebugException_DebuggerAttached;
            break;
        case DebugEventType_ExitProcess:
            return MAKERESULT(Module_Libnx, LibnxError_NotInitialized);
        }
    }

    if (read_rc != MAKERESULT(Module_Kernel, KernelNoDebugEvent)) return read_rc;
    if (!debug->verified) return bad_input();
    Result rc = svcContinueDebugEvent(handle, DebugContinueAll | (debug_fault ? 0u : DebugContinueHandled), NULL, 0);
    if (R_SUCCEEDED(rc) && debug_fault) return MAKERESULT(Module_Libnx, LibnxError_NotInitialized);
    return rc;
}

static void debug_thread_fn(void *arg) {
    LvGameDebug *debug = arg;
    const Handle handle = debug->handle;
    Result rc = resume_game(debug, handle);
    mutexLock(&debug->lock);
    debug->status = rc;
    debug->ready_done = true;
    condvarWakeAll(&debug->ready_cv);
    mutexUnlock(&debug->lock);

    while (R_SUCCEEDED(rc) && !__atomic_load_n(&debug->closing, __ATOMIC_ACQUIRE)) {
        rc = svcWaitSynchronizationSingle(handle, 50000000ULL);
        if (rc == KERNELRESULT(TimedOut)) {
            rc = 0;
            continue;
        }
        if (R_FAILED(rc)) break;
        if (__atomic_load_n(&debug->closing, __ATOMIC_ACQUIRE)) break;
        rc = resume_game(debug, handle);
    }
    mutexLock(&debug->lock);
    debug->status = R_FAILED(rc) ? rc : MAKERESULT(Module_Libnx, LibnxError_NotInitialized);
    svcCloseHandle(handle);
    debug->handle = INVALID_HANDLE;
    mutexUnlock(&debug->lock);
}

void lv_game_debug_close(LvGameDebug *debug) {
    if (debug->started) {
        __atomic_store_n(&debug->closing, 1u, __ATOMIC_RELEASE);
        svcCancelSynchronization(debug->thread.handle);
        threadWaitForExit(&debug->thread);
        threadClose(&debug->thread);
    } else if (debug->handle != INVALID_HANDLE) {
        svcCloseHandle(debug->handle);
    }
    *debug = (LvGameDebug){0};
}

Result lv_game_debug_open(LvGameDebug *debug, u64 process_id, u64 program_id) {
    if (debug->started && debug->process_id == process_id && debug->program_id == program_id) {
        mutexLock(&debug->lock);
        Result rc = debug->status;
        mutexUnlock(&debug->lock);
        return rc;
    }
    lv_game_debug_close(debug);
    if (!process_id || !program_id) return bad_input();
    Result rc = svcContinueDebugEvent(INVALID_HANDLE, DebugContinueAll, NULL, 0);
    if (rc != KERNELRESULT(InvalidHandle)) return R_FAILED(rc) ? rc : bad_input();

    debug->process_id = process_id;
    debug->program_id = program_id;
    debug->ready_done = false;
    debug->closing = 0;
    mutexInit(&debug->lock);
    condvarInit(&debug->ready_cv);
    rc = threadCreate(&debug->thread, debug_thread_fn, debug, NULL, 0x4000, 0x2E, 3);
    if (R_SUCCEEDED(rc)) {
        rc = svcDebugActiveProcess(&debug->handle, process_id);
        if (R_SUCCEEDED(rc)) rc = threadStart(&debug->thread);
        if (R_FAILED(rc)) threadClose(&debug->thread);
    }
    if (R_SUCCEEDED(rc)) {
        debug->started = true;
        mutexLock(&debug->lock);
        while (!debug->ready_done && R_SUCCEEDED(rc)) {
            rc = condvarWaitTimeout(&debug->ready_cv, &debug->lock, 100000000ULL);
        }
        if (R_SUCCEEDED(rc)) rc = debug->status;
        mutexUnlock(&debug->lock);
    }
    if (R_FAILED(rc)) lv_game_debug_close(debug);
    return rc;
}

static Result read_chunked_yield(LvGameDebug *debug, u64 address, size_t size, void *out) {
    enum { DebugChunkBytes = 0x200000u };
    size_t done = 0;
    while (done < size) {
        size_t chunk = size - done;
        if (chunk > DebugChunkBytes) chunk = DebugChunkBytes;
        Result rc = debug->status;
        if (R_FAILED(rc)) return rc;
        if (debug->handle == INVALID_HANDLE) return bad_input();
        rc = svcReadDebugProcessMemory((u8 *)out + done, debug->handle, address + done, chunk);
        if (R_FAILED(rc)) return rc;
        done += chunk;
        if (done < size) {
            mutexUnlock(&debug->lock);
            svcSleepThread(0);
            mutexLock(&debug->lock);
        }
    }
    return 0;
}

Result lv_game_debug_read(LvGameDebug *debug, u64 address, size_t size, void *out) {
    mutexLock(&debug->lock);
    Result rc = debug->status;
    if (R_SUCCEEDED(rc) && debug->handle != INVALID_HANDLE) {
        u8 hit = 0xFF;
        for (u8 i = 0; i < debug->region_count; i++) {
            const LvGameDebugRegion *r = &debug->regions[i];
            if (address >= r->start && address < r->end && size <= (size_t)(r->end - address)) {
                hit = i;
                break;
            }
        }
        if (hit != 0xFF) {
            rc = read_chunked_yield(debug, address, size, out);
            if (R_SUCCEEDED(rc)) {
                mutexUnlock(&debug->lock);
                return rc;
            }
            if (hit < debug->region_count) {
                debug->regions[hit] = debug->regions[--debug->region_count];
                if (debug->region_next >= debug->region_count) debug->region_next = 0;
            }
        }
        MemoryInfo region;
        u32 page = 0;
        rc = svcQueryDebugProcessMemory(&region, &page, debug->handle, address);
        if (R_SUCCEEDED(rc)) {
            if (!(region.perm & Perm_R) || (region.perm & Perm_X) || !(region.attr & MemAttr_IsDeviceMapped) ||
                region.addr > address || address - region.addr >= region.size ||
                size > region.size - (address - region.addr)) {
                rc = bad_input();
            } else {
                rc = read_chunked_yield(debug, address, size, out);
                if (R_SUCCEEDED(rc)) {
                    u64 start = region.addr;
                    u64 end = region.addr + region.size;
                    bool exists = false;
                    for (u8 i = 0; i < debug->region_count; i++) {
                        if (debug->regions[i].start == start && debug->regions[i].end == end) {
                            exists = true;
                            break;
                        }
                    }
                    if (!exists) {
                        u8 slot = (debug->region_count < 4) ? debug->region_count++ : debug->region_next;
                        debug->regions[slot].start = start;
                        debug->regions[slot].end = end;
                        if (debug->region_count == 4) debug->region_next = (u8)((slot + 1u) & 3u);
                    }
                }
            }
        }
    } else if (R_SUCCEEDED(rc)) {
        rc = bad_input();
    }
    mutexUnlock(&debug->lock);
    return rc;
}
