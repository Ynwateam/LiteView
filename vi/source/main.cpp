#include <stratosphere.hpp>
#include <switch/nvidia/graphic_buffer.h>
#include <cstdio>
#include "bridge.h"
#include "hid_rumble.hpp"
#include "nvmap.hpp"
#include "parcel.hpp"
#include "shared_ui.hpp"

static_assert(sizeof(NativeHandle) == 12);
static_assert(offsetof(NvGraphicBuffer, nvmap_id) - sizeof(NativeHandle) == 4);
static_assert(offsetof(NvGraphicBuffer, magic) - sizeof(NativeHandle) == 12);
static_assert(offsetof(NvGraphicBuffer, num_planes) - sizeof(NativeHandle) == 44);
static_assert(offsetof(NvGraphicBuffer, planes) - sizeof(NativeHandle) == 52);
static_assert(offsetof(NvSurface, layout) == 16 && offsetof(NvSurface, pitch) == 20);
static_assert(offsetof(NvSurface, offset) == 28 && offsetof(NvSurface, block_height_log2) == 36);

/* The build extends libstratosphere's non-domain object serialization to
 * return a pre-created move handle. Domain children use the real object ID. */
namespace ams::sf::impl {
    extern thread_local os::NativeHandle g_liteview_child_handle;
}

namespace ams::liteview {
    struct SharedPresent {
        u32 fence_count;
        LvViFence fences[LV_VI_MAX_FENCES];
        s32 crop[4];
        u32 transform;
        s32 swap_interval;
        u64 layer;
        s64 slot;
    };
    static_assert(sizeof(SharedPresent) == 0x50 && offsetof(SharedPresent, layer) == 0x40);

    struct SharedAcquire {
        u32 fence_count;
        LvViFence fences[LV_VI_MAX_FENCES];
        s32 available[4];
        s64 slot;
    };
    static_assert(sizeof(SharedAcquire) == 0x40 && offsetof(SharedAcquire, slot) == 0x38);
}

#define LV_SYSTEM_DISPLAY(C, H) \
    AMS_SF_METHOD_INFO(C, H, 8254, Result, AcquireShared, (sf::Out<::ams::liteview::SharedAcquire> out, u64 layer), (out, layer)) \
    AMS_SF_METHOD_INFO(C, H, 8255, Result, PresentShared, (const ::ams::liteview::SharedPresent &frame), (frame))

AMS_SF_DEFINE_MITM_INTERFACE(ams::liteview, ISystemDisplay, LV_SYSTEM_DISPLAY, 0x4C564953)

#define LV_BINDER(C, H) \
    AMS_SF_METHOD_INFO(C, H, 0, Result, Transact, (s32 id, u32 operation, u32 flags, const sf::InMapAliasBuffer &in, const sf::OutMapAliasBuffer &out), (id, operation, flags, in, out)) \
    AMS_SF_METHOD_INFO(C, H, 3, Result, TransactAuto, (s32 id, u32 operation, u32 flags, const sf::InAutoSelectBuffer &in, const sf::OutAutoSelectBuffer &out), (id, operation, flags, in, out))

AMS_SF_DEFINE_MITM_INTERFACE(ams::liteview, IBinder, LV_BINDER, 0xC2B56641)

#define LV_APPLICATION(C, H) \
    AMS_SF_METHOD_INFO(C, H, 100, Result, OpenBinder, (sf::Out<sf::SharedPointer<::ams::liteview::IBinder>> out), (out)) \
    AMS_SF_METHOD_INFO(C, H, 101, Result, OpenSystemDisplay, (sf::Out<sf::SharedPointer<::ams::liteview::ISystemDisplay>> out), (out)) \
    AMS_SF_METHOD_INFO(C, H, 103, Result, OpenIndirectBinder, (sf::Out<sf::SharedPointer<::ams::liteview::IBinder>> out), (out))

AMS_SF_DEFINE_MITM_INTERFACE(ams::liteview, IApplication, LV_APPLICATION, 0x103CB257)

#define LV_ROOT(C, H) \
    AMS_SF_METHOD_INFO(C, H, 0, Result, OpenApplication, (sf::Out<sf::SharedPointer<::ams::liteview::IApplication>> out, u32 policy), (out, policy)) \
    AMS_SF_METHOD_INFO(C, H, 1, Result, OpenApplicationWithProxy, (sf::Out<sf::SharedPointer<::ams::liteview::IApplication>> out, u32 policy), (out, policy)) \
    AMS_SF_METHOD_INFO(C, H, 2, Result, OpenManagerDisplay, (sf::Out<sf::SharedPointer<::ams::liteview::IApplication>> out, u32 policy), (out, policy)) \
    AMS_SF_METHOD_INFO(C, H, 3, Result, OpenDisplayWithProxy, (sf::Out<sf::SharedPointer<::ams::liteview::IApplication>> out, u32 policy), (out, policy))

AMS_SF_DEFINE_MITM_INTERFACE(ams::liteview, IRoot, LV_ROOT, 0x676D0186)

#define LV_NV_DRIVER(C, H) \
    AMS_SF_METHOD_INFO(C, H, 0, Result, OpenDevice, (sf::Out<u32> fd, sf::Out<u32> error, const sf::InMapAliasBuffer &path), (fd, error, path)) \
    AMS_SF_METHOD_INFO(C, H, 1, Result, Ioctl, (sf::Out<u32> error, u32 fd, u32 request, const sf::InAutoSelectBuffer &in, const sf::OutAutoSelectBuffer &out), (error, fd, request, in, out)) \
    AMS_SF_METHOD_INFO(C, H, 2, Result, CloseDevice, (sf::Out<u32> error, u32 fd), (error, fd))

AMS_SF_DEFINE_MITM_INTERFACE(ams::liteview, INvDriver, LV_NV_DRIVER, 0xACADC351)

namespace ams::liteview {

namespace {
    constexpr char LogPath[] = "sdmc:/config/liteview/vi.log";
    constexpr auto ServiceNameU = sm::ServiceName::Encode("vi:u");
    constexpr auto ServiceNameS = sm::ServiceName::Encode("vi:s");
    constexpr auto ServiceNameM = sm::ServiceName::Encode("vi:m");
    constexpr auto DispDrvServiceName = sm::ServiceName::Encode("dispdrv");
    constexpr auto NvServiceName  = sm::ServiceName::Encode("nvdrv");
    constexpr auto NvServiceNameA = sm::ServiceName::Encode("nvdrv:a");
    constexpr auto NvServiceNameS = sm::ServiceName::Encode("nvdrv:s");
    constexpr u64 OverlayProgramId = 0x420000000007E51AULL; /* nx-ovlloader */
    constexpr bool IsTargetApplet(ncm::ProgramId id) {
        return id.value >= 0x0100000000001000ULL &&
               id.value <= 0x01000000000010FFULL &&
               id.value != 0x010000000000100CULL; /* overlayDisp popup layer */
    }
    constexpr bool ShouldMitmProgram(ncm::ProgramId id) {
        return ncm::IsApplicationId(id) || IsTargetApplet(id) || id.value == OverlayProgramId;
    }
    enum ProducerOperation : u32 {
        RequestBuffer = 1, DetachBuffer = 4, QueueBuffer = 7, Disconnect = 11, SetPreallocatedBuffer = 14,
    };
    std::atomic<bool> log_ready{false};
    os::SdkMutex log_lock;
    constexpr u32 LogSlots = 128;
    struct LogEntry { size_t length; char bytes[256]; };
    LogEntry log_entries[LogSlots];
    std::atomic<u32> log_head{0};
    std::atomic<u32> log_tail{0};
    os::SemaphoreType log_semaphore;
    os::ThreadType log_thread;
    alignas(os::MemoryPageSize) u8 log_stack[16_KB];
    os::ThreadType nv_thread;
    alignas(os::MemoryPageSize) u8 nv_stack[16_KB];
    os::SdkMutex allocations_lock;
    constinit lv::vi::NvMapRegistry allocations;

    void Append(const LogEntry &entry) {
        fs::FileHandle file;
        if (R_FAILED(fs::OpenFile(std::addressof(file), LogPath, fs::OpenMode_Write | fs::OpenMode_AllowAppend))) return;
        ON_SCOPE_EXIT { fs::CloseFile(file); };
        s64 offset = 0;
        if (R_SUCCEEDED(fs::GetFileSize(std::addressof(offset), file))) {
            AMS_UNUSED(fs::WriteFile(file, offset, entry.bytes, entry.length, fs::WriteOption::Flush));
        }
    }

    void StartupRecord(const char *stage, Result result);

    void LogThread(void *) {
        if (R_SUCCEEDED(fs::MountSdCard("sdmc"))) {
            AMS_UNUSED(fs::CreateDirectory("sdmc:/config"));
            AMS_UNUSED(fs::CreateDirectory("sdmc:/config/liteview"));
            AMS_UNUSED(fs::CreateFile(LogPath, 0));
            fs::FileHandle file;
            if (R_SUCCEEDED(fs::OpenFile(std::addressof(file), LogPath, fs::OpenMode_Write | fs::OpenMode_AllowAppend))) {
                fs::CloseFile(file);
                StartupRecord("initialized", ResultSuccess());
                log_ready = true;
            }
        }
        while (true) {
            os::AcquireSemaphore(&log_semaphore);
            const u32 tail = log_tail.load(std::memory_order_relaxed);
            if (tail == log_head.load(std::memory_order_acquire)) continue;
            const LogEntry entry = log_entries[tail % LogSlots];
            log_tail.store(tail + 1, std::memory_order_release);
            if (log_ready) Append(entry);
        }
    }

    template <typename ...Args>
    void Log(const char *format, Args... args) {
        if (!log_ready.load(std::memory_order_acquire)) return;
        std::scoped_lock lock(log_lock);
        const u32 head = log_head.load(std::memory_order_relaxed);
        if (head - log_tail.load(std::memory_order_acquire) == LogSlots) return;
        LogEntry &entry = log_entries[head % LogSlots];
        const int length = std::snprintf(entry.bytes, sizeof(entry.bytes), format, args...);
        if (length <= 0 || static_cast<size_t>(length) >= sizeof(entry.bytes)) return;
        entry.length = length;
        log_head.store(head + 1, std::memory_order_release);
        os::ReleaseSemaphore(&log_semaphore);
    }

    void StartupRecord(const char *stage, Result result) {
        LogEntry entry{};
        const u32 version = hosversionGet();
        const int length = std::snprintf(entry.bytes, sizeof(entry.bytes),
            "liteview_vi stage=%s hos=%u.%u.%u result=%08x\n",
            stage, HOSVER_MAJOR(version), HOSVER_MINOR(version), HOSVER_MICRO(version), result.GetValue());
        if (length <= 0 || static_cast<size_t>(length) >= sizeof(entry.bytes)) return;
        entry.length = static_cast<size_t>(length);
        Append(entry);
    }

    ::Service capture_service{};
    u64 capture_retry_tick = 0;
    u64 capture_sequence = 0;

    Result Capture(const LvViFrame &frame, u64 tick) {
        if (!serviceIsActive(&capture_service)) {
            if (tick < capture_retry_tick) return MAKERESULT(Module_Libnx, LibnxError_NotInitialized);
            capture_retry_tick = tick + armNsToTicks(1000000000ULL);
            Handle handle = INVALID_HANDLE;
            const Result rc = svcConnectToNamedPort(&handle, LV_VI_PORT_NAME);
            Log("capture_port result=%08x\n", rc.GetValue());
            R_TRY(rc);
            serviceCreate(&capture_service, handle);
        }
        const Result rc = serviceDispatchIn(&capture_service, LV_CAP_CMD_CAPTURE_VI_FRAME, frame, .in_send_pid = true);
        if (rc.GetValue() == KERNELRESULT(ConnectionClosed)) serviceClose(&capture_service);
        R_RETURN(rc);
    }

    os::SdkMutex raw_ss_lock;
    bool raw_ss_enabled = false;
    u64 raw_ss_retry_tick = 0;

    bool DecodeAdrpLdrAddress(const u32 *insns, size_t ldr_idx, u64 window_base, u64 *out_addr) {
        const u32 ldr = insns[ldr_idx];
        // ldr x0, [xRn, #uimm12 * 8]
        if ((ldr & 0xffc0001fu) != 0xf9400000u) return false;
        const u32 rn = (ldr >> 5) & 0x1fu;
        const u64 uimm = static_cast<u64>((ldr >> 10) & 0xfffu) << 3;
        for (size_t back = 1; back <= 8 && ldr_idx >= back; ++back) {
            const size_t adrp_idx = ldr_idx - back;
            const u32 adrp = insns[adrp_idx];
            if ((adrp & 0x9f00001fu) == (0x90000000u | rn)) {
                const u64 adrp_pc = window_base + static_cast<u64>(adrp_idx) * 4u;
                const u32 imm21_raw = (((adrp >> 5) & 0x7ffffu) << 2) | ((adrp >> 29) & 0x3u);
                const s64 imm21 = static_cast<s64>(static_cast<s32>(imm21_raw << 11) >> 11);
                const u64 page = (adrp_pc & ~UINT64_C(0xfff)) + static_cast<u64>(imm21 << 12);
                *out_addr = page + uimm;
                return true;
            }
            // Abort if rn was clobbered by another instruction writing to xRn.
            if (rn != 31u && (adrp & 0x1fu) == rn && (adrp & 0x1f000000u) != 0x10000000u) break;
        }
        return false;
    }

    bool FindViDebugFlagPointer(Handle dbg, u64 *out_ptr_addr) {
        static u32 chunk[1024];
        u32 prev_insn = 0;
        u64 prev_addr = 0;
        for (u64 at = 0, count = 0; count < 4096; ++count) {
            ::MemoryInfo info{};
            u32 pages = 0;
            if (R_FAILED(::svcQueryDebugProcessMemory(&info, &pages, dbg, at))) break;
            if (info.addr && info.size >= 8u && info.type == MemType_CodeStatic &&
                (info.perm & Perm_Rx) == Perm_Rx) {
                prev_insn = 0;
                prev_addr = 0;
                for (u64 off = 0; off + 4u <= info.size; off += sizeof(chunk)) {
                    const u64 bytes = std::min<u64>(sizeof(chunk), (info.size - off) & ~UINT64_C(3));
                    if (bytes < 4u) break;
                    if (R_FAILED(::svcReadDebugProcessMemory(chunk, dbg, info.addr + off, bytes))) break;
                    const size_t n = static_cast<size_t>(bytes / 4u);
                    for (size_t i = 0; i < n; ++i) {
                        const u32 insn = chunk[i];
                        const u64 cur_addr = info.addr + off + static_cast<u64>(i) * 4u;
                        if (prev_insn == 0x528d19c0u && insn == 0x72a000c0u) {
                            // Found mov w0, #0x68ce; movk w0, #0x6, lsl #16 at prev_addr.
                            const u64 hit_addr = prev_addr;
                            const u64 win_start = (hit_addr >= info.addr + 256u) ? (hit_addr - 256u) : info.addr;
                            u32 win[64]{};
                            const u64 win_bytes = hit_addr - win_start;
                            if (win_bytes >= 12u && win_bytes <= sizeof(win) &&
                                R_SUCCEEDED(::svcReadDebugProcessMemory(win, dbg, win_start, win_bytes))) {
                                const size_t wn = static_cast<size_t>(win_bytes / 4u);
                                for (size_t k = wn; k-- > 1;) {
                                    const u32 tbz = win[k];
                                    // tbz w0, #0, label
                                    if ((tbz & 0xfff8001fu) != 0x36000000u) continue;
                                    const s64 imm14 = static_cast<s64>(static_cast<s32>(tbz << 13) >> 18);
                                    const u64 tbz_pc = win_start + static_cast<u64>(k) * 4u;
                                    if (tbz_pc + static_cast<u64>(imm14 * 4) != hit_addr) continue;

                                    const u32 bl = win[k - 1];
                                    if ((bl & 0xfc000000u) != 0x94000000u) continue;
                                    const s64 imm26 = static_cast<s64>(static_cast<s32>(bl << 6) >> 6);
                                    const u64 bl_pc = win_start + static_cast<u64>(k - 1) * 4u;
                                    const u64 target = bl_pc + static_cast<u64>(imm26 * 4);
                                    u32 callee[2]{};
                                    if (R_FAILED(::svcReadDebugProcessMemory(callee, dbg, target, sizeof(callee)))) continue;
                                    // ldrb w0, [x0, #1]; ret
                                    if (callee[0] != 0x39400400u || callee[1] != 0xd65f03c0u) continue;

                                    if (k >= 2 && DecodeAdrpLdrAddress(win, k - 2, win_start, out_ptr_addr)) {
                                        return true;
                                    }
                                }
                            }
                        }
                        prev_insn = insn;
                        prev_addr = cur_addr;
                    }
                }
            }
            if (info.size > UINT64_MAX - info.addr || info.addr + info.size <= at) break;
            at = info.addr + info.size;
        }
        return false;
    }

    bool EnsureRawScreenshotEnabled(u64 now) {
        std::scoped_lock lk(raw_ss_lock);
        if (raw_ss_enabled) return true;
        if (now < raw_ss_retry_tick) return false;
        raw_ss_retry_tick = now + armNsToTicks(1000000000ULL);

        os::ProcessId vi_pid{};
        Result rc = pmdmntInitialize();
        if (R_FAILED(rc)) {
            Log("raw_ss_unlock step=pm_init rc=%08x\n", rc.GetValue());
            return false;
        }
        rc = pm::dmnt::GetProcessId(&vi_pid, ncm::ProgramId{LV_SYSTEM_VI_PROGRAM_ID});
        pmdmntExit();
        if (R_FAILED(rc)) {
            Log("raw_ss_unlock step=pm_pid rc=%08x\n", rc.GetValue());
            return false;
        }

        Handle dbg = INVALID_HANDLE;
        rc = ::svcDebugActiveProcess(&dbg, vi_pid.value);
        if (R_FAILED(rc)) {
            Log("raw_ss_unlock step=dbg_attach pid=%llu rc=%08x\n",
                static_cast<unsigned long long>(vi_pid.value), rc.GetValue());
            return false;
        }

        const char *fail_step = nullptr;
        Result fail_rc = ResultSuccess();
        u64 ptr_addr = 0;
        u64 info_addr = 0;
        u8 old_flag = 0;
        u8 new_flag = 0;
        {
            ON_SCOPE_EXIT { ::svcCloseHandle(dbg); };
            if (!FindViDebugFlagPointer(dbg, &ptr_addr)) {
                fail_step = "pattern";
            } else if (R_FAILED(fail_rc = ::svcReadDebugProcessMemory(&info_addr, dbg, ptr_addr, sizeof(info_addr)))) {
                fail_step = "read_ptr";
            } else if (!info_addr) {
                fail_step = "null_ptr";
            } else {
                ::MemoryInfo mem{};
                u32 pages = 0;
                if (R_FAILED(fail_rc = ::svcQueryDebugProcessMemory(&mem, &pages, dbg, info_addr + 1u))) {
                    fail_step = "query_flag";
                } else if ((mem.perm & Perm_Rw) != Perm_Rw || (mem.perm & Perm_X)) {
                    fail_step = "flag_perm";
                } else if (R_FAILED(fail_rc = ::svcReadDebugProcessMemory(&old_flag, dbg, info_addr + 1u, 1u))) {
                    fail_step = "read_flag";
                } else if (old_flag == 1u) {
                    new_flag = old_flag;
                } else {
                    const u8 one = 1u;
                    if (R_FAILED(fail_rc = ::svcWriteDebugProcessMemory(dbg, &one, info_addr + 1u, 1u))) {
                        fail_step = "write_flag";
                    } else if (R_FAILED(fail_rc = ::svcReadDebugProcessMemory(&new_flag, dbg, info_addr + 1u, 1u))) {
                        fail_step = "verify_flag";
                    } else if (new_flag != 1u) {
                        fail_step = "verify_val";
                    }
                }
            }
        }

        if (fail_step) {
            Log("raw_ss_unlock step=%s pid=%llu ptr=%llx info=%llx old=%u new=%u rc=%08x\n",
                fail_step, static_cast<unsigned long long>(vi_pid.value),
                static_cast<unsigned long long>(ptr_addr), static_cast<unsigned long long>(info_addr),
                old_flag, new_flag, fail_rc.GetValue());
            return false;
        }
        raw_ss_enabled = true;
        Log("raw_ss_unlock ok pid=%llu ptr=%llx info=%llx old=%u new=%u\n",
            static_cast<unsigned long long>(vi_pid.value),
            static_cast<unsigned long long>(ptr_addr), static_cast<unsigned long long>(info_addr),
            old_flag, new_flag);
        return true;
    }

    os::SdkMutex nvmap_remote_lock;
    bool nvmap_remote_enabled = false;
    u64 nvmap_remote_retry_tick = 0;

    bool FindNvServicesPatchSite(Handle dbg, u64 *out_patch_addr, u32 *out_patch_insn) {
        static u32 chunk[1024];
        for (u64 at = 0, count = 0; count < 4096; ++count) {
            ::MemoryInfo info{};
            u32 pages = 0;
            if (R_FAILED(::svcQueryDebugProcessMemory(&info, &pages, dbg, at))) break;
            if (info.addr && info.size >= 24u && info.type == MemType_CodeStatic &&
                (info.perm & Perm_Rx) == Perm_Rx) {
                for (u64 off = 0; off + 24u <= info.size;) {
                    const u64 bytes = std::min<u64>(sizeof(chunk), (info.size - off) & ~UINT64_C(3));
                    if (bytes < 24u) break;
                    if (R_FAILED(::svcReadDebugProcessMemory(chunk, dbg, info.addr + off, bytes))) break;
                    const size_t n = static_cast<size_t>(bytes / 4u);
                    for (size_t i = 0; i + 5u < n; ++i) {
                        if (chunk[i] != 0xb9405ea8u || chunk[i + 1] != 0xb9428269u ||
                            chunk[i + 2] != 0x6b09011fu || chunk[i + 4] != 0xb94062a8u) {
                            continue;
                        }
                        const u32 beq = chunk[i + 3];
                        const u32 tbnz = chunk[i + 5];
                        if ((beq & 0xff00001fu) != 0x54000000u) continue;
                        const s64 beq_off = static_cast<s64>(static_cast<s32>(beq << 8) >> 13);
                        const u64 beq_pc = info.addr + off + static_cast<u64>(i + 3u) * 4u;
                        const u64 tbnz_pc = info.addr + off + static_cast<u64>(i + 5u) * 4u;
                        if ((tbnz & 0xfc000000u) == 0x14000000u) {
                            // Already patched to unconditional branch b target.
                            const s64 b_off = static_cast<s64>(static_cast<s32>(tbnz << 6) >> 6);
                            if (beq_pc + static_cast<u64>(beq_off * 4) == tbnz_pc + static_cast<u64>(b_off * 4)) {
                                *out_patch_addr = tbnz_pc;
                                *out_patch_insn = tbnz;
                                return true;
                            }
                            continue;
                        }
                        if ((tbnz & 0xfff8001fu) != 0x37480008u) continue;
                        const s64 tbnz_off = static_cast<s64>(static_cast<s32>(tbnz << 13) >> 18);
                        if (beq_pc + static_cast<u64>(beq_off * 4) != tbnz_pc + static_cast<u64>(tbnz_off * 4)) continue;
                        *out_patch_addr = tbnz_pc;
                        *out_patch_insn = 0x14000000u | (static_cast<u32>(tbnz_off) & 0x03ffffffu);
                        return true;
                    }
                    if (off + bytes >= info.size) break;
                    off += bytes - 20u;
                }
            }
            if (info.size > UINT64_MAX - info.addr || info.addr + info.size <= at) break;
            at = info.addr + info.size;
        }
        return false;
    }

    bool EnsureNvMapRemoteEnabled(u64 now) {
        std::scoped_lock lk(nvmap_remote_lock);
        if (nvmap_remote_enabled) return true;
        if (now < nvmap_remote_retry_tick) return false;
        nvmap_remote_retry_tick = now + armNsToTicks(1000000000ULL);

        os::ProcessId nv_pid{};
        Result rc = pmdmntInitialize();
        if (R_FAILED(rc)) {
            Log("nvmap_remote_unlock step=pm_init rc=%08x\n", rc.GetValue());
            return false;
        }
        rc = pm::dmnt::GetProcessId(&nv_pid, ncm::ProgramId{LV_SYSTEM_NVSERVICES_PROGRAM_ID});
        pmdmntExit();
        if (R_FAILED(rc)) {
            Log("nvmap_remote_unlock step=pm_pid rc=%08x\n", rc.GetValue());
            return false;
        }

        Handle dbg = INVALID_HANDLE;
        rc = ::svcDebugActiveProcess(&dbg, nv_pid.value);
        if (R_FAILED(rc)) {
            Log("nvmap_remote_unlock step=dbg_attach pid=%llu rc=%08x\n",
                static_cast<unsigned long long>(nv_pid.value), rc.GetValue());
            return false;
        }

        const char *fail_step = nullptr;
        Result fail_rc = ResultSuccess();
        u64 patch_addr = 0;
        u32 old_insn = 0, want_insn = 0, new_insn = 0;
        {
            ON_SCOPE_EXIT { ::svcCloseHandle(dbg); };
            if (!FindNvServicesPatchSite(dbg, &patch_addr, &want_insn)) {
                fail_step = "pattern";
            } else if (R_FAILED(fail_rc = ::svcReadDebugProcessMemory(&old_insn, dbg, patch_addr, sizeof(old_insn)))) {
                fail_step = "read_insn";
            } else if (old_insn == want_insn) {
                new_insn = old_insn;
            } else if (R_FAILED(fail_rc = ::svcWriteDebugProcessMemory(dbg, &want_insn, patch_addr, sizeof(want_insn)))) {
                fail_step = "write_insn";
            } else if (R_FAILED(fail_rc = ::svcReadDebugProcessMemory(&new_insn, dbg, patch_addr, sizeof(new_insn)))) {
                fail_step = "verify_insn";
            } else if (new_insn != want_insn) {
                fail_step = "verify_val";
            }
        }

        if (fail_step) {
            Log("nvmap_remote_unlock step=%s pid=%llu addr=%llx old=%08x want=%08x new=%08x rc=%08x\n",
                fail_step, static_cast<unsigned long long>(nv_pid.value),
                static_cast<unsigned long long>(patch_addr), old_insn, want_insn, new_insn, fail_rc.GetValue());
            return false;
        }
        nvmap_remote_enabled = true;
        Log("nvmap_remote_unlock ok pid=%llu addr=%llx old=%08x new=%08x\n",
            static_cast<unsigned long long>(nv_pid.value),
            static_cast<unsigned long long>(patch_addr), old_insn, new_insn);
        return true;
    }

    struct ViServerOptions : sf::hipc::DefaultServerManagerOptions {
        static constexpr size_t PointerBufferSize = 0x1000;
        static constexpr size_t MaxDomains = 16;
        static constexpr size_t MaxDomainObjects = 128;
        static constexpr bool CanManageMitmServers = true;
    };

    struct NvServerOptions : sf::hipc::DefaultServerManagerOptions {
        static constexpr size_t PointerBufferSize = 0x8000;
        static constexpr size_t MaxDomains = 4;
        static constexpr size_t MaxDomainObjects = 16;
        static constexpr bool CanManageMitmServers = true;
    };

    class Manager final : public sf::hipc::ServerManager<4, ViServerOptions, 32> {
        Result OnNeedsToAccept(int port, Server *server) override;
    };
    Manager manager;

    struct TrackedObject {
        const void *ptr;
        u64 tid;
        char role[12];
    };
    os::SdkMutex tracked_lock;
    TrackedObject tracked_objects[32]{};
    u32 tracked_count = 0;

    void TrackSessionObject(const void *ptr, u64 tid, const char *role) {
        if (!ptr) return;
        std::scoped_lock lk(tracked_lock);
        auto *slot = &tracked_objects[tracked_count % std::size(tracked_objects)];
        for (auto &entry : tracked_objects) {
            if (entry.ptr == ptr) {
                slot = &entry;
                break;
            }
        }
        if (slot->ptr != ptr) ++tracked_count;
        slot->ptr = ptr;
        slot->tid = tid;
        std::snprintf(slot->role, sizeof(slot->role), "%s", role);
    }

    const TrackedObject *FindTrackedObject(const void *ptr) {
        if (!ptr) return nullptr;
        for (const auto &entry : tracked_objects) {
            if (entry.ptr == ptr) return &entry;
        }
        return nullptr;
    }

    class NvDriver : public sf::MitmServiceImplBase {
      public:
        using MitmServiceImplBase::MitmServiceImplBase;
        static bool ShouldMitm(const sm::MitmProcessInfo &client) {
            return ShouldMitmProgram(client.program_id);
        }

        Result OpenDevice(sf::Out<u32> fd, sf::Out<u32> error, const sf::InMapAliasBuffer &path) {
            static constexpr char name[] = "/dev/nvmap";
            const auto length = path.GetSize();
            const bool nvmap = (length == sizeof(name)-1 || length == sizeof(name)) &&
                               std::memcmp(path.GetPointer(), name, length) == 0;
            struct { u32 fd; u32 error; } reply{};
            R_TRY(serviceDispatchOut(m_forward_service.get(), 0, reply,
                .buffer_attrs = {SfBufferAttr_HipcMapAlias | SfBufferAttr_In},
                .buffers = {{path.GetPointer(), length}}));
            fd.SetValue(reply.fd);
            error.SetValue(reply.error);
            if (!reply.error) {
                std::scoped_lock lock(allocations_lock);
                allocations.Open(static_cast<u64>(m_client_info.process_id), reply.fd, nvmap);
            }
            R_SUCCEED();
        }

        Result Ioctl(sf::Out<u32> error, u32 fd, u32 request,
                     const sf::InAutoSelectBuffer &in, const sf::OutAutoSelectBuffer &out) {
            const struct { u32 fd; u32 request; } args{fd, request};
            u8 input[32];
            const size_t size = in.GetSize();
            const bool tracked = lv::vi::NvMapRegistry::IsTrackedRequest(request) && size && size <= sizeof(input);
            if (tracked) std::memcpy(input, in.GetPointer(), size);
            u32 reply = 0;
            R_TRY(serviceDispatchInOut(m_forward_service.get(), 1, args, reply,
                .buffer_attrs = {SfBufferAttr_HipcAutoSelect | SfBufferAttr_In, SfBufferAttr_HipcAutoSelect | SfBufferAttr_Out},
                .buffers = {{in.GetPointer(), size}, {out.GetPointer(), out.GetSize()}}));
            error.SetValue(reply);
            if (tracked && !reply) {
                std::scoped_lock lock(allocations_lock);
                allocations.Ioctl(static_cast<u64>(m_client_info.process_id),
                                   fd, request, input, size, out.GetPointer(), out.GetSize());
            }
            R_SUCCEED();
        }

        Result CloseDevice(sf::Out<u32> error, u32 fd) {
            u32 reply = 0;
            R_TRY(serviceDispatchInOut(m_forward_service.get(), 2, fd, reply));
            error.SetValue(reply);
            if (!reply) {
                std::scoped_lock lock(allocations_lock);
                allocations.Close(static_cast<u64>(m_client_info.process_id), fd);
            }
            R_SUCCEED();
        }
    };

    class NvManager final : public sf::hipc::ServerManager<3, NvServerOptions, 12> {
        Result OnNeedsToAccept(int port, Server *server) override {
            std::shared_ptr<::Service> forward;
            sm::MitmProcessInfo client;
            server->AcknowledgeMitmSession(&forward, &client);
            Log("nv_connect port=%d tid=%016llx ptr=%u\n", port,
                static_cast<unsigned long long>(client.program_id.value), forward->pointer_buffer_size);
            auto object = sf::CreateSharedObjectEmplaced<INvDriver, NvDriver>(
                std::shared_ptr<::Service>(forward), client);
            if (client.program_id.value == 0x0100000000001000ULL) {
                TrackSessionObject(static_cast<sf::IServiceObject *>(object.Get()),
                                   client.program_id.value, "nvdrv");
            }
            R_RETURN(this->AcceptMitmImpl(server, std::move(object), forward));
        }
    };
    NvManager nv_manager;

    void ObserveNv(void *) {
        nv_manager.LoopProcess();
    }

    template <class Interface, class Implementation>
    void WrapChild(sf::Out<sf::SharedPointer<Interface>> out, ::Service child,
                   const sm::MitmProcessInfo &client, const char *role) {
        auto forward = sf::hipc::ServerSession::CreateForwardService();
        *forward = child;
        if (child.object_id != 0) {
            auto object = sf::CreateSharedObjectEmplaced<Interface, Implementation>(
                std::shared_ptr<::Service>(forward), client);
            if (client.program_id.value == 0x0100000000001000ULL) {
                TrackSessionObject(static_cast<sf::IServiceObject *>(object.Get()),
                                   client.program_id.value, role);
            }
            out.SetValue(std::move(object), sf::cmif::DomainObjectId{child.object_id});
            return;
        }

        /* libnx inherits the parent's pointer-buffer size for a moved child.
           Query the actual session so Binder auto-select uses the same buffers as qlaunch. */
        const bool home = client.program_id.value == 0x0100000000001000ULL;
        if (home && serviceIsActive(&child)) {
            u16 pointer_size = 0;
            const Result rc = cmifQueryPointerBufferSize(child.session, &pointer_size);
            Log("wrap_pointer role=%s inherited=%u actual=%u rc=%08x\n",
                role, child.pointer_buffer_size, pointer_size, rc.GetValue());
            if (R_SUCCEEDED(rc)) forward->pointer_buffer_size = pointer_size;
        }

        /* With low session headroom, return the original move handle. */
        os::NativeHandle server = os::InvalidNativeHandle;
        os::NativeHandle peer = os::InvalidNativeHandle;
        if (serviceIsActive(&child) && forward->pointer_buffer_size <= ViServerOptions::PointerBufferSize &&
            R_SUCCEEDED(sf::hipc::CreateSession(&server, &peer))) {
            auto object = sf::CreateSharedObjectEmplaced<Interface, Implementation>(
                std::shared_ptr<::Service>(forward), client);
            sf::cmif::ServiceObjectHolder holder(std::move(object));
            const void *tracked_ptr = holder.GetServiceObjectUnsafe();
            const Result rc = manager.RegisterMitmSession(
                server, std::move(holder),
                std::shared_ptr<::Service>(forward));
            if (R_SUCCEEDED(rc)) {
                if (client.program_id.value == 0x0100000000001000ULL) {
                    TrackSessionObject(tracked_ptr, client.program_id.value, role);
                    Log("wrap_child tid=%016llx role=%s child_ptr=%u obj=%p\n",
                        static_cast<unsigned long long>(client.program_id.value), role,
                        forward->pointer_buffer_size, tracked_ptr);
                }
                sf::impl::g_liteview_child_handle = peer;
                return;
            }
            os::CloseNativeHandle(peer);
            os::CloseNativeHandle(server);
            Log("child_passthrough result=%08x\n", rc.GetValue());
        } else {
            Log("child_passthrough no_session ptr=%u\n", forward->pointer_buffer_size);
        }
        sf::impl::g_liteview_child_handle = child.session;
        *forward = {};
    }

    class Binder : public sf::MitmServiceImplBase {
      public:
        using MitmServiceImplBase::MitmServiceImplBase;
        ~Binder() { ClearOverlay(); }
        static bool ShouldMitm(const sm::MitmProcessInfo &client) {
            return ShouldMitmProgram(client.program_id);
        }

        Result Transact(s32 id, u32 operation, u32 flags, const sf::InMapAliasBuffer &in,
                        const sf::OutMapAliasBuffer &out) {
            R_RETURN(TransactImpl(0, SfBufferAttr_HipcMapAlias, id, operation, flags,
                                  in.GetPointer(), in.GetSize(), out.GetPointer(), out.GetSize()));
        }

        Result TransactAuto(s32 id, u32 operation, u32 flags, const sf::InAutoSelectBuffer &in,
                            const sf::OutAutoSelectBuffer &out) {
            R_RETURN(TransactImpl(3, SfBufferAttr_HipcAutoSelect, id, operation, flags,
                                  in.GetPointer(), in.GetSize(), out.GetPointer(), out.GetSize()));
        }

      private:
        uint64_t queued = 0;
        uint64_t rejected = 0;
        uint64_t preallocated = 0;
        uint64_t capture_attempted = 0;
        uint64_t capture_skipped = 0;
        uint64_t qlaunch_tx = 0;
        bool overlay_active = false;
        struct Slot {
            s32 producer;
            lv::vi::BufferRegistration buffer;
        } slots[32]{};
        size_t next_slot = 0;

        Slot *Find(s32 id, u32 slot) {
            for (auto &entry : slots) {
                if (entry.buffer.id && entry.producer == id && entry.buffer.slot == slot) return &entry;
            }
            return nullptr;
        }

        void SetBuffer(s32 id, u32 slot, const lv::vi::BufferRegistration &buffer) {
            if (auto *entry = Find(id, slot); entry) {
                entry->buffer = buffer;
            } else if (buffer.id) {
                slots[next_slot++ % std::size(slots)] = {id, buffer};
            }
        }

        void ClearOverlay() {
            if (!overlay_active) return;
            overlay_active = false;
            LvViFrame request{};
            request.program_id = m_client_info.program_id.value;
            request.process_id = static_cast<u64>(m_client_info.process_id);
            request.frame = {
                .magic = LV_CAP_MAGIC,
                .nvmap_id = 1,
                .width = 64,
                .height = 16,
                .pitch = 256,
                .pixel_format = PIXEL_FORMAT_RGBA_8888,
                .frame_seq = ++capture_sequence,
                .pts_us = armTicksToNs(armGetSystemTick()) / 1000,
                .reserved = LV_FRAME_FLAG_OVERLAY | LV_FRAME_FLAG_OVERLAY_CLEAR,
            };
            AMS_UNUSED(Capture(request, armGetSystemTick()));
        }

        void CaptureFrame(s32 id, const lv::vi::Presentation &frame, u64 tick) {
            const auto *entry = Find(id, frame.slot);
            const bool is_overlay = (m_client_info.program_id.value == OverlayProgramId);
            const bool is_applet = IsTargetApplet(m_client_info.program_id);
            if (!entry || frame.fence_count > LV_VI_MAX_FENCES ||
                (!frame.fence_count && !is_overlay && !is_applet)) {
                if (++capture_skipped <= 2) {
                    Log("capture_skipped tid=%016llx producer=%d slot=%u registered=%u fences=%u transform=%u\n",
                        static_cast<unsigned long long>(m_client_info.program_id.value), id, frame.slot,
                        entry ? 1u : 0u, frame.fence_count, frame.transform);
                }
                return;
            }
            const auto &buffer = entry->buffer;
            if (buffer.layout == NvLayout_BlockLinear && buffer.kind != NvKind_Generic_16BX2 &&
                ncm::IsApplicationId(m_client_info.program_id)) {
                const u32 cap_w = frame.crop[2] ? frame.crop[2] : buffer.width;
                const u32 cap_h = frame.crop[3] ? frame.crop[3] : buffer.height;
                const bool nvmap_ok = (buffer.kind == NvKind_C32_2CRA) && EnsureNvMapRemoteEnabled(tick);
                if (nvmap_ok && frame.fence_count > 0 && frame.transform == 0 &&
                    !frame.crop[0] && !frame.crop[1] &&
                    cap_w >= 64u && cap_w <= buffer.width && cap_h >= 16u && cap_h <= buffer.height) {
                    EnsureRawScreenshotEnabled(tick);
                    LvViFrame request{};
                    request.program_id = m_client_info.program_id.value;
                    request.process_id = static_cast<u64>(m_client_info.process_id);
                    request.frame = {
                        .magic = LV_CAP_MAGIC,
                        .nvmap_id = buffer.id,
                        .syncpt_id = buffer.kind,
                        .syncpt_val = 0,
                        .width = cap_w,
                        .height = cap_h,
                        .pitch = buffer.pitch,
                        .offset = buffer.offset,
                        .block_height_log2 = buffer.height_log2,
                        .pixel_format = buffer.format,
                        .frame_seq = ++capture_sequence,
                        .pts_us = armTicksToNs(tick) / 1000,
                        .reserved = LV_FRAME_GPU_RESOLVE | LV_FRAME_READ_LEASE,
                    };
                    request.fence_count = frame.fence_count;
                    for (u32 i = 0; i < frame.fence_count; ++i) {
                        request.fences[i] = {frame.fences[i].id, frame.fences[i].value};
                    }
                    const Result rc = Capture(request, tick);
                    if (++capture_attempted == 1 || capture_attempted % 120 == 0) {
                        Log("capture_resolve tid=%016llx producer=%d slot=%u kind=%u result=%08x us=%llu\n",
                            static_cast<unsigned long long>(request.program_id), id, frame.slot, buffer.kind,
                            rc.GetValue(),
                            static_cast<unsigned long long>(armTicksToNs(armGetSystemTick() - tick) / 1000));
                    }
                    return;
                }
                const bool unlocked = EnsureRawScreenshotEnabled(tick);
                if (!unlocked) return;
                LvViFrame request{};
                request.program_id = m_client_info.program_id.value;
                request.process_id = static_cast<u64>(m_client_info.process_id);
                request.frame = {
                    .magic = LV_CAP_MAGIC,
                    .nvmap_id = 1u,
                    .syncpt_id = buffer.kind,
                    .syncpt_val = 0,
                    .width = LV_COMPOSITOR_WIDTH,
                    .height = LV_COMPOSITOR_HEIGHT,
                    .pitch = LV_COMPOSITOR_WIDTH * 4u,
                    .offset = 0,
                    .block_height_log2 = 0,
                    .pixel_format = PIXEL_FORMAT_RGBA_8888,
                    .frame_seq = ++capture_sequence,
                    .pts_us = armTicksToNs(tick) / 1000,
                    .reserved = LV_FRAME_COMPOSITOR_RGBA,
                };
                const Result rc = Capture(request, tick);
                if (++capture_attempted == 1 || capture_attempted % 120 == 0) {
                    Log("capture_compositor tid=%016llx producer=%d slot=%u kind=%u result=%08x us=%llu\n",
                        static_cast<unsigned long long>(request.program_id), id, frame.slot, buffer.kind,
                        rc.GetValue(),
                        static_cast<unsigned long long>(armTicksToNs(armGetSystemTick() - tick) / 1000));
                }
                return;
            }
            if (ncm::IsApplicationId(m_client_info.program_id)) {
                EnsureNvMapRemoteEnabled(tick);
            }
            const u32 cap_w = frame.crop[2] ? frame.crop[2] : buffer.width;
            const u32 cap_h = frame.crop[3] ? frame.crop[3] : buffer.height;
            if ((frame.transform != 0 && frame.transform != 2) ||
                buffer.layout != NvLayout_BlockLinear || buffer.kind != NvKind_Generic_16BX2 ||
                frame.crop[0] || frame.crop[1] ||
                cap_w < 64u || cap_w > buffer.width || cap_h < 16u || cap_h > buffer.height) {
                if (++capture_skipped <= 2) {
                    Log("capture_skipped tid=%016llx producer=%d slot=%u layout=%u kind=%u crop=%u,%u,%u,%u\n",
                        static_cast<unsigned long long>(m_client_info.program_id.value), id, frame.slot,
                        buffer.layout, buffer.kind, frame.crop[0], frame.crop[1], frame.crop[2], frame.crop[3]);
                }
                return;
            }
            LvViFrame request{};
            request.program_id = m_client_info.program_id.value;
            request.process_id = static_cast<u64>(m_client_info.process_id);
            {
                std::scoped_lock lock(allocations_lock);
                const auto allocation = allocations.Get(request.process_id, buffer.id);
                request.allocation_address = allocation.address;
                request.allocation_size = allocation.size;
            }
            uint64_t flags = 0;
            if (frame.transform == 2) flags |= LV_FRAME_FLAG_FLIP_Y;
            if (is_overlay) flags |= LV_FRAME_FLAG_OVERLAY;
            if (is_applet)  flags |= LV_FRAME_FLAG_APPLET;
            request.frame = {
                .magic = LV_CAP_MAGIC, .nvmap_id = buffer.id, .syncpt_id = 0, .syncpt_val = 0,
                .width = cap_w, .height = cap_h, .pitch = buffer.pitch,
                .offset = buffer.offset, .block_height_log2 = buffer.height_log2,
                .pixel_format = buffer.format, .frame_seq = ++capture_sequence,
                .pts_us = armTicksToNs(tick) / 1000, .reserved = flags,
            };
            request.fence_count = frame.fence_count;
            for (u32 i = 0; i < frame.fence_count; ++i) {
                request.fences[i] = {frame.fences[i].id, frame.fences[i].value};
            }
            if (is_overlay) overlay_active = true;
            const Result rc = Capture(request, tick);
            if (++capture_attempted == 1 || capture_attempted % 120 == 0) {
                Log("capture tid=%016llx producer=%d slot=%u result=%08x us=%llu\n",
                    static_cast<unsigned long long>(request.program_id), id, frame.slot, rc.GetValue(),
                    static_cast<unsigned long long>(armTicksToNs(armGetSystemTick() - tick) / 1000));
            }
        }

        Result TransactImpl(u32 command, u32 mode, s32 id, u32 operation, u32 flags,
                            const void *input, size_t size, void *output, size_t capacity) {
            lv::vi::Presentation frame{};
            const bool parsed = operation == QueueBuffer && lv::vi::ParsePresentation(input, size, &frame);
            const u64 tick = parsed ? armGetSystemTick() : 0;
            // Hold the original slot only until LiteView has taken its copy.
            if (parsed) CaptureFrame(id, frame, tick);
            const struct { s32 id; u32 operation; u32 flags; } request{id, operation, flags};
            const Result result = serviceDispatchIn(m_forward_service.get(), command, request,
                .buffer_attrs = {mode | SfBufferAttr_In, mode | SfBufferAttr_Out},
                .buffers = {{input, size}, {output, capacity}});
            if (m_client_info.program_id.value == 0x0100000000001000ULL && ++qlaunch_tx <= 8) {
                Log("qlaunch_tx cmd=%u id=%d op=%u in=%zu out=%zu rc=%08x\n",
                    command, id, operation, size, capacity, result.GetValue());
            }
            u32 slot = 0;
            if (operation == RequestBuffer || operation == DetachBuffer || operation == SetPreallocatedBuffer) {
                lv::vi::BufferRegistration buffer{};
                const auto tid = static_cast<unsigned long long>(m_client_info.program_id.value);
                if (R_SUCCEEDED(result) && lv::vi::ParseSlot(input, size, &slot)) {
                    if (operation == RequestBuffer) lv::vi::ParseRequestedBuffer(output, capacity, slot, &buffer);
                    if (operation == SetPreallocatedBuffer) lv::vi::ParseRegistration(input, size, &buffer);
                    SetBuffer(id, slot, buffer);
                }
                if (buffer.id && ++preallocated <= 8) {
                    Log("prealloc tid=%016llx producer=%d slot=%u nvmap=%u surface=%ux%u pitch=%u offset=%u layout=%u bh=%u fmt=%u\n",
                        tid, id, buffer.slot, buffer.id, buffer.width, buffer.height,
                        buffer.pitch, buffer.offset, buffer.layout, buffer.height_log2, buffer.format);
                }
            }
            if (operation == Disconnect && R_SUCCEEDED(result)) {
                ClearOverlay();
                for (auto &entry : slots) if (entry.producer == id) entry = {};
            }
            if (operation != QueueBuffer) R_RETURN(result);

            u32 width = 0, height = 0;
            if (R_FAILED(result) || !parsed ||
                !lv::vi::QueueSucceeded(output, capacity, &width, &height)) {
                if (++rejected <= 2) {
                    Log("queue_unparsed tid=%016llx producer=%d ipc=%08x cmd=%u flags=%u request=%zu reply=%zu\n",
                        static_cast<unsigned long long>(m_client_info.program_id.value),
                        id, result.GetValue(), command, flags, size, capacity);
                }
                R_RETURN(result);
            }

            if (++queued == 1 || queued % 120 == 0) {
                Log("queue tid=%016llx producer=%d n=%llu tick=%llu slot=%u reply=%ux%u transform=%u fences=%u sync=%u/%u,%u/%u,%u/%u,%u/%u\n",
                    static_cast<unsigned long long>(m_client_info.program_id.value), id,
                    static_cast<unsigned long long>(queued), static_cast<unsigned long long>(tick),
                    frame.slot, width, height, frame.transform, frame.fence_count,
                    frame.fences[0].id, frame.fences[0].value, frame.fences[1].id, frame.fences[1].value,
                    frame.fences[2].id, frame.fences[2].value, frame.fences[3].id, frame.fences[3].value);
            }
            R_RETURN(result);
        }
    };

    struct SharedUiPool {
        u64 pid;
        u64 address;
    };
    SharedUiPool ui_pool{};
    LvViFrame ui_pending_reset{};
    lv::vi::SharedUiLayout ui_layout{};
    bool ui_layout_reported = false;
    u32 ui_layout_generation = 1;
    u64 retry_ui_pool = 0;

    const lv::vi::SharedUiLayout &SharedUiLayoutForDisplay() {
        // Preserve the known 20.5.0 handheld profile if HOME did not request
        // a layout through the observed session. Never override a rejected reply.
        if (ui_layout_reported || hosversionGet() != MAKEHOSVERSION(20, 5, 0)) return ui_layout;
        static const auto legacy = [] {
            lv::vi::SharedUiLayout layout{};
            layout.count = 7;
            layout.usable = (1u << layout.count) - 1u;
            layout.bytes = layout.count * LV_UI_SLOT_BYTES;
            for (u32 slot = 0; slot < layout.count; ++slot) layout.offsets[slot] = slot * LV_UI_SLOT_BYTES;
            return layout;
        }();
        return legacy;
    }

    SharedUiPool FindSharedUiPool(u64 now, const lv::vi::SharedUiLayout &layout) {
        if (!layout.count) return {};
        if (ui_pool.address || now < retry_ui_pool) return ui_pool;
        retry_ui_pool = now + armNsToTicks(1000000000ULL);

        Result rc = pmdmntInitialize();
        if (R_FAILED(rc)) {
            Log("shared_ui_pm rc=%08x\n", rc.GetValue());
            return {};
        }
        ON_SCOPE_EXIT { pmdmntExit(); };

        os::ProcessId pid{};
        rc = pm::dmnt::GetProcessId(&pid, ncm::ProgramId{LV_SYSTEM_VI_PROGRAM_ID});
        if (R_FAILED(rc)) {
            Log("shared_ui_pid rc=%08x\n", rc.GetValue());
            return {};
        }
        os::NativeHandle handle = os::InvalidNativeHandle;
        ncm::ProgramLocation location{};
        cfg::OverrideStatus status{};
        rc = pm::dmnt::AtmosphereGetProcessInfo(&handle, &location, &status, pid);
        if (R_FAILED(rc)) {
            Log("shared_ui_process rc=%08x\n", rc.GetValue());
            return {};
        }
        ON_SCOPE_EXIT { os::CloseNativeHandle(handle); };

        u64 base = 0;
        for (u64 at = 0, count = 0; count < 4096; ++count) {
            ::MemoryInfo info{};
            u32 pages = 0;
            if (R_FAILED(::svcQueryProcessMemory(&info, &pages, handle, at))) break;
            if (info.addr && info.size == layout.bytes &&
                info.device_refcount >= 2 && (info.attr & MemAttr_IsDeviceMapped) &&
                (info.perm & Perm_R) && !(info.perm & Perm_X)) {
                if (base) {
                    Log("shared_ui_pool ambiguous\n");
                    return {};
                }
                base = info.addr;
            }
            if (info.size > UINT64_MAX - info.addr || info.addr + info.size <= at) break;
            at = info.addr + info.size;
        }
        if (!base) {
            Log("shared_ui_pool missing\n");
            return {};
        }
        ui_pool = {pid.value, base};
        Log("shared_ui_pool size=%u pid=%llu\n", layout.bytes,
            static_cast<unsigned long long>(ui_pool.pid));
        return ui_pool;
    }

    void FlushUiReset(u64 tick) {
        if (!ui_pending_reset.frame.magic) return;
        AMS_UNUSED(Capture(ui_pending_reset, tick));
        ui_pending_reset = {};
    }

    class SystemDisplay : public sf::MitmServiceImplBase {
      public:
        using MitmServiceImplBase::MitmServiceImplBase;
        static bool ShouldMitm(const sm::MitmProcessInfo &) { return false; }

        Result AcquireShared(sf::Out<SharedAcquire> out, u64 layer) {
            SharedAcquire response{};
            R_TRY(serviceDispatchInOut(m_forward_service.get(), 8254, layer, response));
            const u64 tick = armGetSystemTick();
            FlushUiReset(tick);
            const auto &layout = SharedUiLayoutForDisplay();
            if (IsTargetApplet(m_client_info.program_id) && ui_pool.address && ValidSlot(response.slot, layout)) {
                // Invalidate before returning the acquired slot to the renderer.
                LvViFrame message = MakeFrame(ui_pool, layout, response.slot, LV_FRAME_FLAG_UI_ACQUIRE, tick);
                AMS_UNUSED(Capture(message, tick));
            }
            out.SetValue(response);
            R_SUCCEED();
        }

        Result PresentShared(const SharedPresent &frame) {
            R_TRY(serviceDispatchIn(m_forward_service.get(), 8255, frame));
            if (!IsTargetApplet(m_client_info.program_id)) R_SUCCEED();
            const u64 tick = armGetSystemTick();
            FlushUiReset(tick);
            if (++presents == 1) {
                Log("shared_ui_present tid=%016llx layer=%llu slot=%lld fences=%u crop=%d,%d,%d,%d xf=%u\n",
                    static_cast<unsigned long long>(m_client_info.program_id.value),
                    static_cast<unsigned long long>(frame.layer), static_cast<long long>(frame.slot),
                    frame.fence_count, frame.crop[0], frame.crop[1], frame.crop[2], frame.crop[3], frame.transform);
            }
            const auto &layout = SharedUiLayoutForDisplay();
            if (!ValidSlot(frame.slot, layout) || !frame.layer || !frame.fence_count ||
                frame.fence_count > LV_VI_MAX_FENCES || frame.transform ||
                frame.crop[0] || frame.crop[1] ||
                (frame.crop[2] && frame.crop[2] != LV_UI_WIDTH) ||
                (frame.crop[3] && frame.crop[3] != LV_UI_HEIGHT)) R_SUCCEED();

            const auto pool = FindSharedUiPool(tick, layout);
            if (!pool.address) R_SUCCEED();
            auto message = MakeFrame(pool, layout, frame.slot, 0, tick);
            message.fence_count = frame.fence_count;
            for (u32 i = 0; i < frame.fence_count; ++i) message.fences[i] = frame.fences[i];
            const Result rc = Capture(message, tick);
            if (++offers == 1 || offers % 120 == 0) {
                Log("shared_ui_offer n=%llu slot=%lld rc=%08x\n",
                    static_cast<unsigned long long>(offers), static_cast<long long>(frame.slot), rc.GetValue());
            }
            R_SUCCEED();
        }

      private:
        u64 presents = 0;
        u64 offers = 0;

        static bool ValidSlot(s64 slot, const lv::vi::SharedUiLayout &layout) {
            return slot >= 0 && slot < layout.count && (layout.usable & (1u << slot));
        }

        static LvViFrame MakeFrame(SharedUiPool pool, const lv::vi::SharedUiLayout &layout,
                                   s64 slot, u64 flags, u64 tick) {
            LvViFrame msg{};
            msg.program_id = LV_SYSTEM_VI_PROGRAM_ID;
            msg.process_id = pool.pid;
            msg.allocation_address = pool.address;
            msg.allocation_size = layout.bytes;
            msg.frame = {
                .magic = LV_CAP_MAGIC, .nvmap_id = static_cast<u32>(slot) + 1u, .syncpt_id = ui_layout_generation, .syncpt_val = 0,
                .width = LV_UI_WIDTH, .height = LV_UI_HEIGHT, .pitch = LV_UI_PITCH,
                .offset = layout.offsets[slot],
                .block_height_log2 = LV_UI_BLOCK_HEIGHT_LOG2, .pixel_format = PIXEL_FORMAT_RGBA_8888,
                .frame_seq = ++capture_sequence, .pts_us = armTicksToNs(tick) / 1000,
                .reserved = LV_FRAME_FLAG_APPLET | LV_FRAME_FLAG_SHARED_UI | flags,
            };
            return msg;
        }
    };

    class Application : public sf::MitmServiceImplBase {
      public:
        using MitmServiceImplBase::MitmServiceImplBase;
        static bool ShouldMitm(const sm::MitmProcessInfo &) { return false; }

        Result OpenBinder(sf::Out<sf::SharedPointer<IBinder>> out) {
            R_RETURN(OpenBinderCmd(out, 100));
        }

        Result OpenSystemDisplay(sf::Out<sf::SharedPointer<ISystemDisplay>> out) {
            ::Service child{};
            R_TRY(serviceDispatch(m_forward_service.get(), 101,
                .out_num_objects = 1, .out_objects = &child));
            WrapChild<ISystemDisplay, SystemDisplay>(out, child, m_client_info, "vi_system");
            R_SUCCEED();
        }

        Result OpenIndirectBinder(sf::Out<sf::SharedPointer<IBinder>> out) {
            R_RETURN(OpenBinderCmd(out, 103));
        }

      private:
        Result OpenBinderCmd(sf::Out<sf::SharedPointer<IBinder>> out, u32 command) {
            ::Service child{};
            R_TRY(serviceDispatch(m_forward_service.get(), command,
                .out_num_objects = 1, .out_objects = &child));
            Log("vi_relay tid=%016llx cmd=%u domain_id=%u\n",
                static_cast<unsigned long long>(m_client_info.program_id.value), command, child.object_id);
            WrapChild<IBinder, Binder>(out, child, m_client_info, "binder");
            R_SUCCEED();
        }
    };

    class Root : public sf::MitmServiceImplBase {
      public:
        using MitmServiceImplBase::MitmServiceImplBase;
        static bool ShouldMitm(const sm::MitmProcessInfo &client) {
            return ShouldMitmProgram(client.program_id);
        }

        Result OpenApplication(sf::Out<sf::SharedPointer<IApplication>> out, u32 policy) {
            R_RETURN(Open(out, 0, policy));
        }

        Result OpenApplicationWithProxy(sf::Out<sf::SharedPointer<IApplication>> out, u32 policy) {
            R_RETURN(Open(out, 1, policy));
        }

        Result OpenManagerDisplay(sf::Out<sf::SharedPointer<IApplication>> out, u32 policy) {
            R_RETURN(Open(out, 2, policy));
        }

        Result OpenDisplayWithProxy(sf::Out<sf::SharedPointer<IApplication>> out, u32 policy) {
            R_RETURN(Open(out, 3, policy));
        }

      private:
        Result Open(sf::Out<sf::SharedPointer<IApplication>> out, u32 command, u32 policy) {
            ::Service child{};
            const Result rc = serviceDispatchIn(m_forward_service.get(), command, policy,
                .out_num_objects = 1, .out_objects = &child);
            Log("vi_application tid=%016llx cmd=%u domain_id=%u policy=%u result=%08x\n",
                static_cast<unsigned long long>(m_client_info.program_id.value), command, child.object_id, policy,
                rc.GetValue());
            R_TRY(rc);
            WrapChild<IApplication, Application>(out, child, m_client_info, "vi_app");
            R_SUCCEED();
        }
    };

    Result Manager::OnNeedsToAccept(int port, Server *server) {
        std::shared_ptr<::Service> forward;
        sm::MitmProcessInfo client;
        server->AcknowledgeMitmSession(&forward, &client);
        Log("vi_connect port=%d tid=%016llx ptr=%u\n", port,
            static_cast<unsigned long long>(client.program_id.value), forward->pointer_buffer_size);
        if (port == 3) {
            auto object = sf::CreateSharedObjectEmplaced<IBinder, Binder>(
                std::shared_ptr<::Service>(forward), client);
            if (client.program_id.value == 0x0100000000001000ULL) {
                TrackSessionObject(static_cast<sf::IServiceObject *>(object.Get()),
                                   client.program_id.value, "dispdrv");
            }
            R_RETURN(this->AcceptMitmImpl(server, std::move(object), forward));
        }
        auto object = sf::CreateSharedObjectEmplaced<IRoot, Root>(
            std::shared_ptr<::Service>(forward), client);
        if (client.program_id.value == 0x0100000000001000ULL) {
            TrackSessionObject(static_cast<sf::IServiceObject *>(object.Get()),
                               client.program_id.value, "vi_root");
        }
        R_RETURN(this->AcceptMitmImpl(server, std::move(object), forward));
    }

    alignas(os::MemoryPageSize) constinit u8 heap[384_KB];
}

void Observe() {
    const Result nv_rc_u = nv_manager.RegisterMitmServer<NvDriver>(0, NvServiceName);
    const Result nv_rc_a = nv_manager.RegisterMitmServer<NvDriver>(1, NvServiceNameA);
    const Result nv_rc_s = nv_manager.RegisterMitmServer<NvDriver>(2, NvServiceNameS);
    if (R_SUCCEEDED(nv_rc_u) || R_SUCCEEDED(nv_rc_a) || R_SUCCEEDED(nv_rc_s)) {
        if (R_SUCCEEDED(os::CreateThread(&nv_thread, ObserveNv, nullptr, nv_stack, sizeof(nv_stack),
                                         os::DefaultThreadPriority))) {
            os::StartThread(&nv_thread);
        }
    }

    const Result rc_u = manager.RegisterMitmServer<Root>(0, ServiceNameU);
    const Result rc_s = manager.RegisterMitmServer<Root>(1, ServiceNameS);
    const Result rc_m = manager.RegisterMitmServer<Root>(2, ServiceNameM);
    const Result rc_d = manager.RegisterMitmServer<Binder>(3, DispDrvServiceName);

    os::InitializeSemaphore(&log_semaphore, 0, LogSlots);
    constexpr s32 LoggerPriority = os::DefaultThreadPriority + 1;
    static_assert(LoggerPriority <= os::LowestThreadPriority);
    if (R_SUCCEEDED(os::CreateThread(&log_thread, LogThread, nullptr, log_stack, sizeof(log_stack), LoggerPriority))) {
        os::StartThread(&log_thread);
    }

    const Result hid_rumble = StartHidRumble();
    Log("input_hid_rumble result=%08x\n", hid_rumble.GetValue());

    if (R_SUCCEEDED(rc_u) || R_SUCCEEDED(rc_s) || R_SUCCEEDED(rc_m) || R_SUCCEEDED(rc_d)) {
        manager.LoopProcess();
    }
}

}

namespace ams::init {
void InitializeSystemModule() {
    R_ABORT_UNLESS(sm::Initialize());
    fs::InitializeForSystem();
    fs::SetEnabledAutoAbort(false);
}
void FinalizeSystemModule() {}
void Startup() { InitializeAllocator(liteview::heap, sizeof(liteview::heap)); }
}

namespace ams {
void Main() { liteview::Observe(); }
}

extern "C" void lv_on_session_event(u32 kind, const void *srv_obj, u32 a, u32 b, u32 c, u32 d) {
    static ams::os::SdkMutex lock;
    static struct { u32 kind; const void *obj; u32 a; u32 b; } seen[64]{};
    static u32 count = 0;
    std::scoped_lock lk(lock);

    const char *role = "?";
    u64 tid = 0;
    {
        std::scoped_lock tlk(ams::liteview::tracked_lock);
        if (const auto *t = ams::liteview::FindTrackedObject(srv_obj)) {
            role = t->role;
            tid = t->tid;
        }
    }

    if (tid != 0x0100000000001000ULL) return;

    for (u32 i = 0; i < count; ++i) {
        if (seen[i].kind == kind && seen[i].obj == srv_obj && seen[i].a == a && seen[i].b == b) return;
    }
    if (count < std::size(seen)) {
        seen[count++] = {kind, srv_obj, a, b};
        ams::liteview::Log("sess kind=%u tid=%016llx role=%s obj=%p a=%u b=%u c=%08x d=%08x\n",
                           kind, static_cast<unsigned long long>(tid), role, srv_obj, a, b, c, d);
    }
}

extern "C" void lv_on_forward(u32 cmd_id, u32 out_moves, u32 in_bufs, u32 out_bufs) {
    static ams::os::SdkMutex lock;
    static struct { u32 cmd; u32 moves; } seen[32]{};
    static u32 count = 0;
    std::scoped_lock lk(lock);
    for (u32 i = 0; i < count; ++i) {
        if (seen[i].cmd == cmd_id && seen[i].moves == out_moves) return;
    }
    if (count < 32) {
        seen[count++] = {cmd_id, out_moves};
        ams::liteview::Log("fwd cmd=%u moves=%u in=%u out=%u\n", cmd_id, out_moves, in_bufs, out_bufs);
    }
}

extern "C" void lv_on_vi_layout(const void *object, uint64_t bytes, const void *payload, size_t length) {
    using namespace ams::liteview;
    {
        std::scoped_lock lock(tracked_lock);
        const auto *tracked = FindTrackedObject(object);
        if (!tracked || tracked->tid != 0x0100000000001000ULL ||
            std::strcmp(tracked->role, "vi_system")) return;
    }
    lv::vi::SharedUiLayout next{};
    const bool valid = lv::vi::ParseSharedUiLayout(bytes, payload, length, next);
    const bool changed = std::memcmp(&next, &ui_layout, sizeof(next)) != 0;
    if (ui_layout_reported && !changed) return;
    Log("shared_ui_layout valid=%u bytes=%llu slots=%u usable=%04x\n",
        valid ? 1u : 0u, static_cast<unsigned long long>(bytes), next.count, next.usable);
    if (ui_pool.address) {
        const auto &previous = SharedUiLayoutForDisplay();
        LvViFrame reset{};
        reset.program_id = LV_SYSTEM_VI_PROGRAM_ID;
        reset.process_id = ui_pool.pid;
        reset.allocation_address = ui_pool.address;
        reset.allocation_size = previous.bytes;
        reset.frame = {
            .magic = LV_CAP_MAGIC,
            .nvmap_id = 1u,
            .syncpt_id = ui_layout_generation,
            .frame_seq = ++capture_sequence,
            .reserved = LV_FRAME_FLAG_APPLET | LV_FRAME_FLAG_SHARED_UI | LV_FRAME_FLAG_UI_RESET,
        };
        // The forwarded reply is still in TLS. The next typed call sends the reset.
        ui_pending_reset = reset;
    }
    ui_layout_reported = true;
    ++ui_layout_generation;
    ui_layout = next;
    ui_pool = {};
    retry_ui_pool = 0;
}
