#pragma once

#include <cstddef>
#include <cstdint>
#include <cstring>

namespace lv::vi {

struct Fence {
    uint32_t id;
    uint32_t value;
};

struct Presentation {
    uint32_t slot;
    uint32_t transform;
    uint32_t fence_count;
    Fence fences[4];
    uint32_t crop[4];
};

struct BufferRegistration {
    uint32_t slot, id, width, height, pitch, offset, layout, height_log2, format, kind;
};

inline uint32_t ReadWord(const uint8_t *p) {
    return uint32_t(p[0]) | uint32_t(p[1]) << 8 | uint32_t(p[2]) << 16 | uint32_t(p[3]) << 24;
}

inline const uint8_t *Payload(const void *parcel, size_t size, size_t *length) {
    if (!parcel || size < 16) return nullptr;
    const auto *bytes = static_cast<const uint8_t *>(parcel);
    const uint32_t payload_size = ReadWord(bytes);
    const uint32_t offset = ReadWord(bytes + 4);
    if (offset < 16 || offset > size || payload_size > size - offset) return nullptr;
    *length = payload_size;
    return bytes + offset;
}

inline const uint8_t *ProducerPayload(const void *parcel, size_t size, size_t *length) {
    const uint8_t *p = Payload(parcel, size, length);
    constexpr char token[] = "android.gui.IGraphicBufferProducer";
    constexpr size_t token_bytes = (2 * sizeof(token) + 3) & ~size_t(3);
    constexpr size_t head = 8 + token_bytes;
    if (!p || *length < head || ReadWord(p + 4) != sizeof(token) - 1) return nullptr;
    for (size_t i = 0; i < sizeof(token); ++i) {
        if (p[8 + 2 * i] != static_cast<uint8_t>(token[i]) || p[9 + 2 * i] != 0) return nullptr;
    }
    *length -= head;
    return p + head;
}

inline bool ParsePresentation(const void *parcel, size_t size, Presentation *out) {
    size_t length = 0;
    const uint8_t *p = ProducerPayload(parcel, size, &length);
    constexpr size_t flat = 84;
    if (!out || !p || length < 12 + flat) return false;

    Presentation frame{};
    frame.slot = ReadWord(p);
    const uint32_t object_size = ReadWord(p + 4);
    if (frame.slot >= 64 || object_size < flat || object_size > length - 12 ||
        ReadWord(p + 8) != 0) return false;
    p += 12;
    for (size_t i = 0; i < 4; ++i) frame.crop[i] = ReadWord(p + 12 + i * 4);
    frame.transform = ReadWord(p + 32);
    frame.fence_count = ReadWord(p + 48);
    if (frame.fence_count > 4) return false;
    for (uint32_t i = 0; i < frame.fence_count; ++i) {
        frame.fences[i] = {ReadWord(p + 52 + i * 8), ReadWord(p + 56 + i * 8)};
    }
    *out = frame;
    return true;
}

inline bool ParseBuffer(const uint8_t *p, size_t length, uint32_t slot, BufferRegistration *out) {
    constexpr size_t graphic_header = 40;
    constexpr size_t plane_start = 52;
    constexpr size_t min_size = graphic_header + plane_start + 40;
    if (!out || !p || slot >= 64 || length < 12 + min_size || ReadWord(p) != 1) return false;
    const uint32_t object_size = ReadWord(p + 4);
    if (object_size < min_size || object_size > length - 12 || ReadWord(p + 8) != 0) return false;
    const uint8_t *graphic = p + 12;
    if (ReadWord(graphic) != 0x47424652 || ReadWord(graphic + 32) != 0) return false;
    const uint32_t ints = ReadWord(graphic + 36);
    if (ints < (plane_start + 40) / 4 || ints > (object_size - graphic_header) / 4) return false;
    const uint8_t *native = graphic + graphic_header;
    if (ReadWord(native + 12) != 0xDAFFCAFF || ReadWord(native + 44) != 1) return false;
    const uint8_t *plane = native + plane_start;
    *out = {slot, ReadWord(native + 4), ReadWord(plane), ReadWord(plane + 4),
            ReadWord(plane + 20), ReadWord(plane + 28), ReadWord(plane + 16),
            ReadWord(plane + 36), ReadWord(graphic + 16), ReadWord(plane + 32)};
    return true;
}

inline bool ParseRegistration(const void *parcel, size_t size, BufferRegistration *out) {
    size_t length = 0;
    const uint8_t *p = ProducerPayload(parcel, size, &length);
    return p && length >= 4 && ParseBuffer(p + 4, length - 4, ReadWord(p), out);
}

inline bool ParseRequestedBuffer(const void *reply, size_t size, uint32_t slot, BufferRegistration *out) {
    size_t length = 0;
    const uint8_t *p = Payload(reply, size, &length);
    if (!p || length < 16 || !ParseBuffer(p, length - 4, slot, out)) return false;
    const size_t padded_size = (static_cast<size_t>(ReadWord(p + 4)) + 3) & ~size_t(3);
    return padded_size <= length - 16 && !ReadWord(p + 12 + padded_size);
}

inline bool ParseSlot(const void *parcel, size_t size, uint32_t *slot) {
    size_t length = 0;
    const uint8_t *p = ProducerPayload(parcel, size, &length);
    if (!p || length < 4 || ReadWord(p) >= 64) return false;
    *slot = ReadWord(p);
    return true;
}

inline bool QueueSucceeded(const void *reply, size_t size, uint32_t *width, uint32_t *height) {
    size_t length = 0;
    const uint8_t *data = Payload(reply, size, &length);
    if (!data || length < 20 || ReadWord(data + 16) != 0) return false;
    *width = ReadWord(data);
    *height = ReadWord(data + 4);
    return true;
}

}
