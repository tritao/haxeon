#pragma once

#include "nativekit_gpu.h"
#include <array>
#include <cstdint>
#include <cstring>
#include <limits>
#include <vector>

namespace nkui {

/** State records that survived compaction, by kind. */
struct CommandStateCounts {
    uint32_t pipelines = 0, bindings = 0, uniforms = 0, draws = 0;
};

/**
 * Removes redundant state records within one owned pass, in place; draws remain in their original
 * order. Kept records move toward the front, so `previous` holds offsets of already kept records.
 */
inline bool compact_gpu_commands(std::vector<uint8_t> &commands, CommandStateCounts *counts = nullptr) {
    constexpr auto missing = std::numeric_limits<std::size_t>::max();
    std::array<std::size_t, 35> previous;
    previous.fill(missing);
    uint8_t *bytes = commands.data();
    const std::size_t size_in = commands.size();
    std::size_t written = 0;
    const auto read = [](const uint8_t *data) {
        uint8_t word[4];
        std::memcpy(word, data, sizeof(word));
        return uint32_t(word[0]) | uint32_t(word[1]) << 8 | uint32_t(word[2]) << 16 |
            uint32_t(word[3]) << 24;
    };
    for (std::size_t offset = 0; offset < size_in;) {
        if (size_in - offset < 8) return false;
        const uint8_t *record = bytes + offset;
        const auto opcode = read(record), size = read(record + 4);
        if (size < 8 || size > size_in - offset) return false;
        std::size_t slot = missing;
        switch (opcode) {
        case NKGPU_COMMAND_APPLY_PIPELINE: slot = 0; break;
        case NKGPU_COMMAND_APPLY_SCISSOR: slot = 1; break;
        case NKGPU_COMMAND_APPLY_INDEX_BUFFER: slot = 2; break;
        case NKGPU_COMMAND_APPLY_VERTEX_BUFFER:
        case NKGPU_COMMAND_APPLY_IMAGE:
        case NKGPU_COMMAND_APPLY_GRAPHICS_IMAGE:
        case NKGPU_COMMAND_APPLY_SAMPLER:
        case NKGPU_COMMAND_APPLY_UNIFORMS:
            if (size < 12) return false;
            if (read(record + 8) < 8) {
                const auto base = opcode == NKGPU_COMMAND_APPLY_VERTEX_BUFFER ? 3 :
                    opcode == NKGPU_COMMAND_APPLY_SAMPLER ? 19 :
                    opcode == NKGPU_COMMAND_APPLY_UNIFORMS ? 27 : 11;
                slot = base + read(record + 8);
            }
            break;
        case NKGPU_COMMAND_DRAW: break;
        default: previous.fill(missing); break;
        }
        if (slot != missing) {
            const auto old = previous[slot];
            if (old != missing && read(bytes + old + 4) == size &&
                !std::memcmp(bytes + old, record, size)) {
                offset += size;
                continue;
            }
            if (opcode == NKGPU_COMMAND_APPLY_PIPELINE) {
                // A changed shader invalidates uniform state; a non-indexed pipeline also drops its index binding.
                for (std::size_t uniform = 27; uniform < previous.size(); ++uniform) previous[uniform] = missing;
                previous[2] = missing;
            }
            previous[slot] = written;
        }
        if (counts) {
            if (opcode == NKGPU_COMMAND_APPLY_PIPELINE) ++counts->pipelines;
            else if (opcode == NKGPU_COMMAND_APPLY_UNIFORMS) ++counts->uniforms;
            else if (opcode == NKGPU_COMMAND_DRAW) ++counts->draws;
            else if (slot != missing && opcode != NKGPU_COMMAND_APPLY_SCISSOR) ++counts->bindings;
        }
        if (written != offset) std::memmove(bytes + written, record, size);
        written += size;
        offset += size;
    }
    commands.resize(written);
    return true;
}

} // namespace nkui
