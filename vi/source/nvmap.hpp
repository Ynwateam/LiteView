#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <cstring>

namespace lv::vi {

struct NvAllocation {
    uint64_t address = 0;
    uint32_t size = 0;
};

class NvMapRegistry {
  public:
    static constexpr uint32_t Create = 0xC0080101u;
    static constexpr uint32_t Alloc = 0xC0200104u;
    static constexpr uint32_t Free = 0xC0180105u;
    static constexpr uint32_t GetId = 0xC008010Eu;

    void Open(uint64_t pid, uint32_t fd, bool is_nvmap) {
        Close(pid, fd);
        if (!is_nvmap) return;
        auto &file = files[next_file++ % files.size()];
        if (file.pid) Close(file.pid, file.fd);
        file = {pid, fd};
    }

    void Close(uint64_t pid, uint32_t fd) {
        for (auto &file : files) {
            if (file.pid == pid && file.fd == fd) file = {};
        }
        for (auto &entry : allocations) {
            if (entry.pid == pid && entry.fd == fd) entry = {};
        }
    }

    static bool IsTrackedRequest(uint32_t code) {
        return code == Create || code == Alloc || code == Free || code == GetId;
    }

    void Ioctl(uint64_t pid, uint32_t fd, uint32_t code,
               const void *input, size_t in_size, const void *output, size_t out_size) {
        if (!pid || !IsTrackedRequest(code) || !IsNvMap(pid, fd) || !input || !output) return;
        const auto *in = static_cast<const uint8_t *>(input);
        const auto *out = static_cast<const uint8_t *>(output);
        const size_t size = (code >> 16) & 0x3FFFu;
        if (in_size != size || out_size != size) return;
        const uint32_t handle = code == Create ? Read<uint32_t>(out + 4)
                              : code == GetId ? Read<uint32_t>(in + 4)
                              : Read<uint32_t>(in);
        if (!handle) return;
        auto *entry = Find(pid, fd, handle);
        if (code == Create) {
            if (entry) *entry = {};
            const uint32_t bytes = Read<uint32_t>(in);
            if (bytes < 0x40000u) return;
            auto &slot = allocations[AllocSlot()];
            slot = {pid, fd, handle, 0, {0, bytes}};
        } else if (entry && code == Alloc) {
            entry->allocation.address = Read<uint64_t>(in + 24);
        } else if (entry && code == GetId) {
            const uint32_t id = Read<uint32_t>(out);
            entry->id = id != UINT32_MAX ? id : 0;
        } else if (entry && code == Free) {
            *entry = {};
        }
    }

    NvAllocation Get(uint64_t pid, uint32_t id) const {
        if (!pid || !id) return {};
        for (const auto &entry : allocations) {
            if (entry.pid == pid && entry.id == id) return entry.allocation;
        }
        return {};
    }

  private:
    struct File { uint64_t pid; uint32_t fd; };
    struct Entry {
        uint64_t pid;
        uint32_t fd;
        uint32_t handle;
        uint32_t id;
        NvAllocation allocation;
    };
    std::array<File, 32> files{};
    std::array<Entry, 2048> allocations{};
    size_t next_file = 0;
    size_t next_allocation = 0;

    size_t AllocSlot() {
        const size_t n = allocations.size();
        for (size_t i = 0; i < n; ++i) {
            const size_t idx = (next_allocation + i) % n;
            if (!allocations[idx].handle) {
                next_allocation = idx + 1;
                return idx;
            }
        }
        for (size_t i = 0; i < n; ++i) {
            const size_t idx = (next_allocation + i) % n;
            if (!allocations[idx].id) {
                next_allocation = idx + 1;
                return idx;
            }
        }
        return next_allocation++ % n;
    }

    template <class T>
    static T Read(const uint8_t *input) {
        T value;
        std::memcpy(&value, input, sizeof(value));
        return value;
    }

    bool IsNvMap(uint64_t pid, uint32_t fd) const {
        for (const auto &file : files) {
            if (file.pid == pid && file.fd == fd) return true;
        }
        return false;
    }

    Entry *Find(uint64_t pid, uint32_t fd, uint32_t handle) {
        for (auto &entry : allocations) {
            if (entry.pid == pid && entry.fd == fd && entry.handle == handle) return &entry;
        }
        return nullptr;
    }
};

}
