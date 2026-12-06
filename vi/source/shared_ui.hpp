#pragma once
#include "bridge.h"
#include <cstddef>
#include <cstdint>
#include <cstring>

namespace lv::vi {
    struct SharedUiLayout {
        uint32_t bytes = 0;
        uint32_t count = 0;
        uint32_t usable = 0;
        uint32_t offsets[LV_UI_MAX_SLOTS]{};
    };

    // Command 8225 returns the pool size and an output buffer of slot records.
    // These records describe extents, not a Tegra tiling mode. Accept only the
    // observed RGBA8, 1280×720, block-height-16 surface profile.
    inline bool ParseSharedUiLayout(uint64_t bytes, const void *payload, size_t length,
                                    SharedUiLayout &out) {
        struct Slot {
            uint64_t offset, size;
            int32_t width, height;
        };
        static_assert(sizeof(Slot) == 0x18);
        constexpr size_t header_size = 8;
        if (!payload || length < header_size || bytes > LV_UI_MAX_POOL_BYTES ||
            bytes < LV_UI_SLOT_BYTES || (bytes & 0xFFFu)) return false;

        const auto *data = static_cast<const uint8_t *>(payload);
        int32_t count = 0;
        std::memcpy(&count, data, sizeof(count));
        if (count < 2 || count > LV_UI_MAX_SLOTS ||
            length < header_size + static_cast<size_t>(count) * sizeof(Slot)) return false;

        SharedUiLayout result{};
        result.bytes = static_cast<uint32_t>(bytes);
        result.count = static_cast<uint32_t>(count);
        Slot slots[LV_UI_MAX_SLOTS]{};
        std::memcpy(slots, data + header_size, result.count * sizeof(Slot));
        for (uint32_t i = 0; i < result.count; ++i) {
            const auto &slot = slots[i];
            if (!slot.size) continue;
            if (slot.size > bytes || (slot.offset & 0xFFFu) || slot.offset > bytes - slot.size) return false;
            for (uint32_t j = 0; j < i; ++j) {
                const auto &previous = slots[j];
                if (previous.size && previous.offset < slot.offset + slot.size &&
                    slot.offset < previous.offset + previous.size) return false;
            }
            if (slot.width != LV_UI_WIDTH || slot.height != LV_UI_HEIGHT ||
                slot.size != LV_UI_SLOT_BYTES) continue;
            result.usable |= 1u << i;
            result.offsets[i] = static_cast<uint32_t>(slot.offset);
        }
        if (!result.usable) return false;
        out = result;
        return true;
    }
}
