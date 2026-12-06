#include <stratosphere.hpp>
#include <cmath>
#include "RumbleBridge.h"
#include "hid_rumble.hpp"

#define LV_HID_OBSERVER(C, H)
AMS_SF_DEFINE_MITM_INTERFACE(ams::liteview, IHidObserver, LV_HID_OBSERVER, 0x4C564849)

#define LV_RUMBLE_POLL(C, H) \
    AMS_SF_METHOD_INFO(C, H, 0, Result, Poll, (sf::Out<LVRumbleSnapshot> out, u64 routes, sf::ClientProcessId client), (out, routes, client))
AMS_SF_DEFINE_INTERFACE(ams::liteview, IRumblePoll, LV_RUMBLE_POLL, 0x4C56524D)

namespace ams::liteview {
namespace {
    constexpr auto HidService = sm::ServiceName::Encode("hid");
    constexpr u64 LeaseNs = 250'000'000;
    constexpr u64 CommandNs = 1'000'000'000;

    struct Actuator {
        LVPadRumble latest;
        LVPadRumble peak;
        u64 tick;
    };
    Actuator motors[LVNpadPlayers][LVNpadActuators]{};
    u64 active_routes = 0;
    u64 poll_tick = 0;
    // The HID manager and poll port share a thread. Other servers only check this flag.
    thread_local bool is_hid_thread = false;

    bool Within(u64 now, u64 last, u64 limit) {
        return last && armTicksToNs(now - last) < limit;
    }

    u8 Amplitude(float value) {
        if (!std::isfinite(value) || value <= 0.0f) return 0;
        return static_cast<u8>(std::min(value, 1.0f) * 255.0f + 0.5f);
    }

    void Record(unsigned player, unsigned side, HidVibrationValue value, u64 tick) {
        auto &motor = motors[player][side];
        if (!Within(tick, motor.tick, CommandNs)) motor = {};
        motor.tick = tick;
        motor.latest = {Amplitude(value.amp_low), Amplitude(value.amp_high)};
        motor.peak.low = std::max(motor.peak.low, motor.latest.low);
        motor.peak.high = std::max(motor.peak.high, motor.latest.high);
    }

    class RumblePoll {
      public:
        Result Poll(sf::Out<LVRumbleSnapshot> out, u64 routes, sf::ClientProcessId client) {
            R_UNLESS(lvRumbleRoutesValid(routes), MAKERESULT(Module_Libnx, LibnxError_BadInput));
            const u64 pid = static_cast<u64>(client.GetValue());
            if (!pid || pid != verified_pid) {
                u64 program = 0;
                R_TRY(pminfoInitialize());
                const Result rc = pminfoGetProgramId(&program, pid);
                pminfoExit();
                R_TRY(rc);
                R_UNLESS(program == LV_NX_PROGRAM_ID, MAKERESULT(Module_Libnx, LibnxError_BadInput));
                verified_pid = pid;
                active_routes = 0;
            }
            const u64 now = armGetSystemTick();
            LVRumbleSnapshot reply{};
            reply.report = lvInputRumbleNeutral();
            for (unsigned player = 0; player < LVNpadPlayers; ++player) {
                const unsigned route = lvRumbleRoute(routes, player);
                if (!Within(now, poll_tick, LeaseNs) || lvRumbleRoute(active_routes, player) != route) {
                    for (auto &motor : motors[player]) motor = {};
                }
                if (!route) continue;
                const unsigned slot = route - 1;
                for (auto &motor : motors[player]) {
                    if (!Within(now, motor.tick, CommandNs)) continue;
                    reply.observed |= 1u << slot;
                    auto &pad = reply.report.pads[slot];
                    pad.low = std::max({pad.low, motor.latest.low, motor.peak.low});
                    pad.high = std::max({pad.high, motor.latest.high, motor.peak.high});
                    motor.peak = {};
                }
            }
            active_routes = routes;
            poll_tick = now;
            out.SetValue(reply);
            R_SUCCEED();
        }
      private:
        u64 verified_pid = 0;
    };

    class HidObserver : public sf::MitmServiceImplBase {
      public:
        using MitmServiceImplBase::MitmServiceImplBase;
        static bool ShouldMitm(const sm::MitmProcessInfo &client) {
            return ncm::IsApplicationId(client.program_id);
        }
    };

    struct Options : sf::hipc::DefaultServerManagerOptions {
        static constexpr size_t PointerBufferSize = 0x1000;
        static constexpr size_t MaxDomains = 8;
        static constexpr size_t MaxDomainObjects = 48;
        static constexpr bool CanManageMitmServers = true;
    };

    class Manager final : public sf::hipc::ServerManager<2, Options, 16> {
        Result OnNeedsToAccept(int, Server *server) override {
            std::shared_ptr<::Service> forward;
            sm::MitmProcessInfo client;
            server->AcknowledgeMitmSession(&forward, &client);
            // A new game must never inherit the previous game's rumble.
            if (client.process_id != last_game) {
                for (auto &row : motors) for (auto &motor : row) motor = {};
                last_game = client.process_id;
            }
            auto object = sf::CreateSharedObjectEmplaced<IHidObserver, HidObserver>(
                std::shared_ptr<::Service>(forward), client);
            R_RETURN(this->AcceptMitmImpl(server, std::move(object), forward));
        }
        os::ProcessId last_game{};
    };
    Manager manager;
    os::ThreadType thread;
    alignas(os::MemoryPageSize) u8 stack[16_KB];

    bool Contains(const void *start, size_t span, const void *ptr, size_t length) {
        const auto base = reinterpret_cast<uintptr_t>(start);
        const auto address = reinterpret_cast<uintptr_t>(ptr);
        return length <= span && address >= base && address - base <= span - length;
    }

    Result Install() {
        bool mitm = false;
        R_TRY(sm::mitm::HasMitm(&mitm, HidService));
        R_UNLESS(!mitm, MAKERESULT(Module_Libnx, LibnxError_AlreadyInitialized));
        R_TRY(smInitialize());
        ON_SCOPE_EXIT { smExit(); };
        Service original{};
        R_TRY(smGetService(&original, "hid"));
        const u16 pointer_size = original.pointer_buffer_size;
        serviceClose(&original);
        R_UNLESS(pointer_size <= Options::PointerBufferSize, MAKERESULT(Module_Libnx, LibnxError_BadInput));

        Handle port = INVALID_HANDLE;
        R_TRY(svcManageNamedPort(&port, LV_RUMBLE_PORT_NAME, 1));
        const Result rc = manager.RegisterMitmServer<HidObserver>(1, HidService);
        if (R_FAILED(rc)) {
            Handle unused = INVALID_HANDLE;
            svcManageNamedPort(&unused, LV_RUMBLE_PORT_NAME, 0);
            svcCloseHandle(port);
            R_RETURN(rc);
        }
        auto poll = sf::CreateSharedObjectEmplaced<IRumblePoll, RumblePoll>();
        manager.RegisterObjectForServer(std::move(poll), port);
        R_SUCCEED();
    }

    void Run(void *) {
        if (R_FAILED(Install())) return;
        is_hid_thread = true;
        manager.LoopProcess();
    }
}

Result StartHidRumble() {
    R_TRY(os::CreateThread(&thread, Run, nullptr, stack, sizeof(stack), os::DefaultThreadPriority + 1));
    os::StartThread(&thread);
    R_SUCCEED();
}

extern "C" void lv_on_hid_forward(const HipcParsedRequest &request, const void *message, size_t message_size,
    const void *pointer_data, size_t pointer_size, const HipcResponse &response, void *reply, bool domain, u32 object_id) {
    if (!is_hid_thread || !active_routes) return;
    const u64 tick = armGetSystemTick();
    if (!Within(tick, poll_tick, LeaseNs)) return;

    const auto *raw = static_cast<const u8 *>(cmifGetAlignedDataStart(request.data.data_words, const_cast<void *>(message)));
    const size_t words = request.meta.num_data_words * sizeof(u32);
    if (!Contains(message, message_size, request.data.data_words, words) ||
        !Contains(request.data.data_words, words, raw, sizeof(CmifInHeader))) return;
    size_t available = words - (raw - reinterpret_cast<const u8 *>(request.data.data_words));
    if (domain) {
        CmifDomainInHeader header;
        if (available < sizeof(header)) return;
        std::memcpy(&header, raw, sizeof(header));
        if (header.type != CmifDomainRequestType_SendMessage || header.object_id != object_id ||
            header.data_size > available - sizeof(header)) return;
        raw += sizeof(header);
        available = header.data_size;
    }
    if (available < sizeof(CmifInHeader)) return;
    CmifInHeader header;
    std::memcpy(&header, raw, sizeof(header));
    if (header.magic != CMIF_IN_HEADER_MAGIC ||
        (header.command_id != 201 && header.command_id != 206 && header.command_id != 211)) return;
    raw += sizeof(header);
    available -= sizeof(header);

    auto *out = static_cast<u8 *>(cmifGetAlignedDataStart(response.data_words, reply));
    if (domain) out += sizeof(CmifDomainOutHeader);
    const size_t out_words = response.num_data_words * sizeof(u32);
    if (!Contains(reply, message_size, response.data_words, out_words) ||
        !Contains(response.data_words, out_words, out, sizeof(CmifOutHeader))) return;
    CmifOutHeader result;
    std::memcpy(&result, out, sizeof(result));
    if (result.magic != CMIF_OUT_HEADER_MAGIC || R_FAILED(result.result)) return;

    if (header.command_id == 201 || header.command_id == 211) {
        const bool send = header.command_id == 201;
        if (available < (send ? 32u : 16u)) return;
        u32 handle;
        std::memcpy(&handle, raw, sizeof(handle));
        unsigned player, side;
        if (!lvRumbleDevice(handle, &player, &side) || !lvRumbleRoute(active_routes, player)) return;
        if (send) {
            HidVibrationValue value;
            std::memcpy(&value, raw + sizeof(handle), sizeof(value));
            Record(player, side, value, tick);
        } else if (Contains(response.data_words, out_words, out, sizeof(result) + 1)) {
            // The currently mapped Mac actuator is mounted for this virtual FullKey pad.
            out[sizeof(result)] = 1;
        }
        return;
    }

    if (available < sizeof(u64) || request.meta.num_send_statics != 2) return;
    const auto &h = request.data.send_statics[0];
    const auto &v = request.data.send_statics[1];
    const size_t handles_size = hipcGetStaticSize(&h), values_size = hipcGetStaticSize(&v);
    const auto *handles = static_cast<const u8 *>(hipcGetStaticAddress(&h));
    const auto *values = static_cast<const u8 *>(hipcGetStaticAddress(&v));
    const size_t count = handles_size / sizeof(u32);
    if (h.index != 0 || v.index != 1 || handles_size % sizeof(u32) || count > 32 ||
        values_size != count * sizeof(HidVibrationValue) ||
        !Contains(pointer_data, pointer_size, handles, handles_size) ||
        !Contains(pointer_data, pointer_size, values, values_size)) return;
    for (size_t i = 0; i < count; ++i) {
        u32 handle;
        std::memcpy(&handle, handles + i * sizeof(handle), sizeof(handle));
        unsigned player, side;
        if (!lvRumbleDevice(handle, &player, &side) || !lvRumbleRoute(active_routes, player)) continue;
        HidVibrationValue value;
        std::memcpy(&value, values + i * sizeof(value), sizeof(value));
        Record(player, side, value, tick);
    }
}
}
