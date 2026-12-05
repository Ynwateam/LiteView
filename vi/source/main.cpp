#include <stratosphere.hpp>
#include <switch/nvidia/graphic_buffer.h>
#include <cstdio>
#include "bridge.h"
#include "nvmap.hpp"
#include "parcel.hpp"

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

#define LV_BINDER(C, H) \
    AMS_SF_METHOD_INFO(C, H, 0, Result, Transact, (s32 id, u32 operation, u32 flags, const sf::InMapAliasBuffer &in, const sf::OutMapAliasBuffer &out), (id, operation, flags, in, out)) \
    AMS_SF_METHOD_INFO(C, H, 3, Result, TransactAuto, (s32 id, u32 operation, u32 flags, const sf::InAutoSelectBuffer &in, const sf::OutAutoSelectBuffer &out), (id, operation, flags, in, out))

AMS_SF_DEFINE_MITM_INTERFACE(ams::liteview, IBinder, LV_BINDER, 0xC2B56641)

#define LV_APPLICATION(C, H) \
    AMS_SF_METHOD_INFO(C, H, 100, Result, OpenBinder, (sf::Out<sf::SharedPointer<::ams::liteview::IBinder>> out), (out))

AMS_SF_DEFINE_MITM_INTERFACE(ams::liteview, IApplication, LV_APPLICATION, 0x103CB257)

#define LV_ROOT(C, H) \
    AMS_SF_METHOD_INFO(C, H, 0, Result, OpenApplication, (sf::Out<sf::SharedPointer<::ams::liteview::IApplication>> out, u32 policy), (out, policy)) \
    AMS_SF_METHOD_INFO(C, H, 1, Result, OpenApplicationWithProxy, (sf::Out<sf::SharedPointer<::ams::liteview::IApplication>> out, u32 policy), (out, policy))

AMS_SF_DEFINE_MITM_INTERFACE(ams::liteview, IRoot, LV_ROOT, 0x676D0186)

#define LV_NV_DRIVER(C, H) \
    AMS_SF_METHOD_INFO(C, H, 0, Result, OpenDevice, (sf::Out<u32> fd, sf::Out<u32> error, const sf::InMapAliasBuffer &path), (fd, error, path)) \
    AMS_SF_METHOD_INFO(C, H, 1, Result, Ioctl, (sf::Out<u32> error, u32 fd, u32 request, const sf::InAutoSelectBuffer &in, const sf::OutAutoSelectBuffer &out), (error, fd, request, in, out)) \
    AMS_SF_METHOD_INFO(C, H, 2, Result, CloseDevice, (sf::Out<u32> error, u32 fd), (error, fd))

AMS_SF_DEFINE_MITM_INTERFACE(ams::liteview, INvDriver, LV_NV_DRIVER, 0xACADC351)

namespace ams::liteview {

namespace {
    constexpr char LogPath[] = "sdmc:/config/liteview/vi.log";
    constexpr auto ServiceName = sm::ServiceName::Encode("vi:u");
    constexpr auto NvServiceName = sm::ServiceName::Encode("nvdrv");
    enum ProducerOperation : u32 {
        RequestBuffer = 1, DetachBuffer = 4, QueueBuffer = 7, Disconnect = 11, SetPreallocatedBuffer = 14,
    };
    bool log_ready = false;
    constexpr u32 LogSlots = 32;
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

    void LogThread(void *) {
        while (true) {
            os::AcquireSemaphore(&log_semaphore);
            const u32 tail = log_tail.load(std::memory_order_relaxed);
            if (tail == log_head.load(std::memory_order_acquire)) continue;
            const LogEntry entry = log_entries[tail % LogSlots];
            log_tail.store(tail + 1, std::memory_order_release);
            Append(entry);
        }
    }

    template <typename ...Args>
    void Log(const char *format, Args... args) {
        if (!log_ready) return;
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

    struct ServerOptions : sf::hipc::DefaultServerManagerOptions {
        static constexpr size_t PointerBufferSize = 0x1000;
        static constexpr size_t MaxDomains = 8;
        static constexpr size_t MaxDomainObjects = 48;
        static constexpr bool CanManageMitmServers = true;
    };

    class Manager final : public sf::hipc::ServerManager<1, ServerOptions, 20> {
        Result OnNeedsToAccept(int port, Server *server) override;
    };
    Manager manager;

    class NvDriver : public sf::MitmServiceImplBase {
      public:
        using MitmServiceImplBase::MitmServiceImplBase;
        static bool ShouldMitm(const sm::MitmProcessInfo &client) {
            return ncm::IsApplicationId(client.program_id);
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

    class NvManager final : public sf::hipc::ServerManager<1, ServerOptions, 20> {
        Result OnNeedsToAccept(int port, Server *server) override {
            AMS_UNUSED(port);
            std::shared_ptr<::Service> forward;
            sm::MitmProcessInfo client;
            server->AcknowledgeMitmSession(&forward, &client);
            R_RETURN(this->AcceptMitmImpl(server, sf::CreateSharedObjectEmplaced<INvDriver, NvDriver>(
                std::shared_ptr<::Service>(forward), client), forward));
        }
    };
    NvManager nv_manager;

    void ObserveNv(void *) {
        nv_manager.LoopProcess();
    }

    template <class Interface, class Implementation>
    void WrapChild(sf::Out<sf::SharedPointer<Interface>> out, ::Service child,
                   const sm::MitmProcessInfo &client) {
        auto forward = sf::hipc::ServerSession::CreateForwardService();
        *forward = child;
        if (child.object_id != 0) {
            out.SetValue(sf::CreateSharedObjectEmplaced<Interface, Implementation>(
                             std::shared_ptr<::Service>(forward), client),
                         sf::cmif::DomainObjectId{child.object_id});
            return;
        }

        /* With low session headroom, return the original move handle. */
        os::NativeHandle server = os::InvalidNativeHandle;
        os::NativeHandle peer = os::InvalidNativeHandle;
        if (child.pointer_buffer_size <= ServerOptions::PointerBufferSize &&
            R_SUCCEEDED(sf::hipc::CreateSession(&server, &peer))) {
            auto object = sf::CreateSharedObjectEmplaced<Interface, Implementation>(
                std::shared_ptr<::Service>(forward), client);
            const Result rc = manager.RegisterMitmSession(
                server, sf::cmif::ServiceObjectHolder(std::move(object)),
                std::shared_ptr<::Service>(forward));
            if (R_SUCCEEDED(rc)) {
                sf::impl::g_liteview_child_handle = peer;
                return;
            }
            os::CloseNativeHandle(peer);
            os::CloseNativeHandle(server);
            Log("child_passthrough result=%08x\n", rc.GetValue());
        } else {
            Log("child_passthrough no_session\n");
        }
        sf::impl::g_liteview_child_handle = child.session;
        *forward = {};
    }

    class Binder : public sf::MitmServiceImplBase {
      public:
        using MitmServiceImplBase::MitmServiceImplBase;
        static bool ShouldMitm(const sm::MitmProcessInfo &) { return false; }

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

        void CaptureFrame(s32 id, const lv::vi::Presentation &frame, u64 tick) {
            const auto *entry = Find(id, frame.slot);
            if (!entry || !frame.fence_count || frame.transform != 0) {
                if (++capture_skipped <= 2) {
                    Log("capture_skipped tid=%016llx producer=%d slot=%u registered=%u fences=%u transform=%u\n",
                        static_cast<unsigned long long>(m_client_info.program_id.value), id, frame.slot,
                        entry ? 1u : 0u, frame.fence_count, frame.transform);
                }
                return;
            }
            const auto &buffer = entry->buffer;
            if (buffer.layout != NvLayout_BlockLinear || buffer.kind != NvKind_Generic_16BX2 ||
                frame.crop[0] || frame.crop[1] ||
                (frame.crop[2] && frame.crop[2] != buffer.width) ||
                (frame.crop[3] && frame.crop[3] != buffer.height)) {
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
            request.frame = {
                .magic = LV_CAP_MAGIC, .nvmap_id = buffer.id, .syncpt_id = 0, .syncpt_val = 0,
                .width = buffer.width, .height = buffer.height, .pitch = buffer.pitch,
                .offset = buffer.offset, .block_height_log2 = buffer.height_log2,
                .pixel_format = buffer.format, .frame_seq = ++capture_sequence,
                .pts_us = armTicksToNs(tick) / 1000, .reserved = 0,
            };
            request.fence_count = frame.fence_count;
            for (u32 i = 0; i < frame.fence_count; ++i) {
                request.fences[i] = {frame.fences[i].id, frame.fences[i].value};
            }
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

    class Application : public sf::MitmServiceImplBase {
      public:
        using MitmServiceImplBase::MitmServiceImplBase;
        static bool ShouldMitm(const sm::MitmProcessInfo &) { return false; }

        Result OpenBinder(sf::Out<sf::SharedPointer<IBinder>> out) {
            ::Service child{};
            R_TRY(serviceDispatch(m_forward_service.get(), 100,
                .out_num_objects = 1, .out_objects = &child));
            Log("vi_relay tid=%016llx domain_id=%u\n",
                static_cast<unsigned long long>(m_client_info.program_id.value), child.object_id);
            WrapChild<IBinder, Binder>(out, child, m_client_info);
            R_SUCCEED();
        }
    };

    class Root : public sf::MitmServiceImplBase {
      public:
        using MitmServiceImplBase::MitmServiceImplBase;
        static bool ShouldMitm(const sm::MitmProcessInfo &client) {
            return ncm::IsApplicationId(client.program_id);
        }

        Result OpenApplication(sf::Out<sf::SharedPointer<IApplication>> out, u32 policy) {
            R_RETURN(Open(out, 0, policy));
        }

        Result OpenApplicationWithProxy(sf::Out<sf::SharedPointer<IApplication>> out, u32 policy) {
            R_RETURN(Open(out, 1, policy));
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
            WrapChild<IApplication, Application>(out, child, m_client_info);
            R_SUCCEED();
        }
    };

    Result Manager::OnNeedsToAccept(int port, Server *server) {
        AMS_UNUSED(port);
        std::shared_ptr<::Service> forward;
        sm::MitmProcessInfo client;
        server->AcknowledgeMitmSession(&forward, &client);
        Log("vi_connect tid=%016llx\n", static_cast<unsigned long long>(client.program_id.value));
        R_RETURN(this->AcceptMitmImpl(server, sf::CreateSharedObjectEmplaced<IRoot, Root>(
            std::shared_ptr<::Service>(forward), client), forward));
    }

    alignas(os::MemoryPageSize) constinit u8 heap[192_KB];
}

void Observe() {
    if (R_FAILED(fs::MountSdCard("sdmc"))) return;
    AMS_UNUSED(fs::CreateDirectory("sdmc:/config"));
    AMS_UNUSED(fs::CreateDirectory("sdmc:/config/liteview"));
    AMS_UNUSED(fs::CreateFile(LogPath, 0));
    fs::FileHandle file;
    if (R_FAILED(fs::OpenFile(std::addressof(file), LogPath, fs::OpenMode_Write | fs::OpenMode_AllowAppend))) return;
    fs::CloseFile(file);
    StartupRecord("initialized", ResultSuccess());
    os::InitializeSemaphore(&log_semaphore, 0, LogSlots);
    constexpr s32 LoggerPriority = os::DefaultThreadPriority + 1;
    static_assert(LoggerPriority <= os::LowestThreadPriority);
    /* os::CreateThread takes an SDK priority. libstratosphere adds the kernel
       offset itself, so passing the kernel priority 45 would request 73. */
    const Result thread = os::CreateThread(&log_thread, LogThread, nullptr, log_stack, sizeof(log_stack), LoggerPriority);
    StartupRecord("logger_created", thread);
    if (R_FAILED(thread)) return;
    os::StartThread(&log_thread);
    log_ready = true;

    const Result nv_thread_rc = os::CreateThread(&nv_thread, ObserveNv, nullptr, nv_stack, sizeof(nv_stack),
                                                 os::DefaultThreadPriority);
    StartupRecord("nv_thread_created", nv_thread_rc);
    if (R_SUCCEEDED(nv_thread_rc)) {
        const Result nv_rc = nv_manager.RegisterMitmServer<NvDriver>(0, NvServiceName);
        StartupRecord("registered_nv", nv_rc);
        if (R_SUCCEEDED(nv_rc)) os::StartThread(&nv_thread);
    }
    StartupRecord("register_vi", ResultSuccess());
    const Result rc = manager.RegisterMitmServer<Root>(0, ServiceName);
    StartupRecord("registered_vi", rc);
    if (R_SUCCEEDED(rc)) manager.LoopProcess();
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
