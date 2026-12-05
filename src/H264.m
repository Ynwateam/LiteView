#include "H264.h"

typedef struct {
    const uint8_t *bytes;
    size_t size, offset;
    unsigned available, zeroBytes;
    uint8_t byte;
    bool failed;
} LVRBSP;

static unsigned readBit(LVRBSP *r) {
    if (!r->available) {
        if (r->offset >= r->size) { r->failed = true; return 0; }
        uint8_t b = r->bytes[r->offset++];
        if (r->zeroBytes == 2 && b == 3) {
            if (r->offset >= r->size) { r->failed = true; return 0; }
            b = r->bytes[r->offset++];
            r->zeroBytes = 0;
        }
        r->zeroBytes = b == 0 ? r->zeroBytes + 1 : 0;
        if (r->zeroBytes > 2) r->zeroBytes = 2;
        r->byte = b;
        r->available = 8;
    }
    return (r->byte >> --r->available) & 1;
}

static uint32_t readBits(LVRBSP *r, unsigned n) {
    uint32_t result = 0;
    for (unsigned i = 0; i < n; i++) result = (result << 1) | readBit(r);
    return result;
}

static uint32_t readUE(LVRBSP *r) {
    unsigned zeros = 0;
    while (!readBit(r)) {
        if (r->failed || ++zeros >= 31) { r->failed = true; return 0; }
    }
    return ((1u << zeros) - 1) + readBits(r, zeros);
}

static int readSE(LVRBSP *r) {
    uint32_t code = readUE(r);
    return code & 1 ? (int)((code + 1) / 2) : -(int)(code / 2);
}

static bool hasChromaFields(unsigned profile) {
    switch (profile) {
        case 44: case 83: case 86: case 100: case 110: case 118: case 122:
        case 128: case 134: case 135: case 138: case 139: case 144: case 244: return true;
        default: return false;
    }
}

static void skipScalingList(LVRBSP *r, unsigned size) {
    int last = 8, next = 8;
    for (unsigned i = 0; i < size && !r->failed; i++) {
        if (next) next = (last + (readSE(r) % 256) + 256) % 256;
        if (next) last = next;
    }
}

void LVH264Configure(LVH264State *s, const uint8_t *sps, size_t length) {
    *s = (LVH264State){ .waiting = true };
    if (length < 4 || (sps[0] & 31) != 7) return;
    LVRBSP r = { .bytes = sps + 1, .size = length - 1 };
    unsigned profile = readBits(&r, 8);
    readBits(&r, 16);
    readUE(&r); // seq_parameter_set_id
    if (hasChromaFields(profile)) {
        unsigned chroma = readUE(&r);
        if (chroma > 3 || (chroma == 3 && readBit(&r))) return;
        readUE(&r); // bit_depth_luma_minus8
        readUE(&r); // bit_depth_chroma_minus8
        readBit(&r);
        if (readBit(&r)) {
            for (unsigned i = 0; i < (chroma == 3 ? 12 : 8) && !r.failed; i++)
                if (readBit(&r)) skipScalingList(&r, i < 6 ? 16 : 64);
        }
    }
    unsigned bitsMinus4 = readUE(&r);
    unsigned order = readUE(&r);
    if (bitsMinus4 > 12 || order > 2) return;
    if (order == 0) readUE(&r);
    if (order == 1) {
        readBit(&r); readSE(&r); readSE(&r);
        unsigned count = readUE(&r);
        if (count > 255) return;
        for (unsigned i = 0; i < count && !r.failed; i++) readSE(&r);
    }
    readUE(&r); // max_num_ref_frames
    bool gapsAllowed = readBit(&r);
    readUE(&r); readUE(&r); // picture size
    bool progressive = readBit(&r);
    if (!r.failed && progressive && !gapsAllowed) {
        s->trackReferences = true;
        s->frameBits = bitsMinus4 + 4;
    }
}

LVH264Decision LVH264Inspect(LVH264State *s, const uint8_t *avcc, size_t length) {
    bool foundPicture = false, key = false, ref = false;
    uint32_t number = 0;
    size_t offset = 0;
    while (offset < length) {
        if (length - offset < 4) goto corrupt;
        const uint8_t *prefix = avcc + offset;
        uint32_t count = ((uint32_t)prefix[0] << 24) | ((uint32_t)prefix[1] << 16) |
                         ((uint32_t)prefix[2] << 8) | prefix[3];
        offset += 4;
        if (!count || count > length - offset) goto corrupt;
        const uint8_t *nal = avcc + offset;
        offset += count;
        unsigned type = nal[0] & 31;
        if ((nal[0] & 128) || !type) goto corrupt;
        if (type != 1 && type != 5) continue;
        if (count < 2) goto corrupt;
        bool idr = type == 5;
        bool isRef = ((nal[0] >> 5) & 3) != 0;
        uint32_t value = 0;
        if (s->trackReferences) {
            LVRBSP r = { .bytes = nal + 1, .size = count - 1 };
            readUE(&r); // first_mb_in_slice
            readUE(&r); // slice_type
            readUE(&r); // pic_parameter_set_id
            value = readBits(&r, s->frameBits);
            if (r.failed) goto corrupt;
        }
        if (foundPicture && (idr != key || isRef != ref || value != number)) goto corrupt;
        foundPicture = true; key = idr; ref = isRef; number = value;
    }
    if (!foundPicture) return LVH264Skip;
    if (key) {
        if (!ref || (s->trackReferences && number)) goto corrupt;
        s->waiting = false; s->haveRef = true; s->lastRef = 0;
        return LVH264Keyframe;
    }
    if (s->waiting) return LVH264Skip;
    if (s->trackReferences && ref && s->haveRef) {
        unsigned expected = (s->lastRef + 1) & ((1u << s->frameBits) - 1);
        // MMCO 5 can legally reset the reference frame counter to zero.
        if (number != expected && number != 1) goto corrupt;
    }
    if (ref) { s->haveRef = true; s->lastRef = number; }
    return LVH264Submit;

corrupt:
    s->waiting = true; s->haveRef = false;
    return LVH264Broken;
}
