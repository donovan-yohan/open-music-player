#pragma once
#include <cstdint>

namespace soundq::nativeengine::mp3 {
inline constexpr uint32_t packetFrames = 1152;
inline constexpr uint32_t synthesisDelay = 529; // dr_mp3's Xing/LAME convention
inline uint32_t be32(const uint8_t* p) {
    return uint32_t(p[0]) << 24 | uint32_t(p[1]) << 16 | uint32_t(p[2]) << 8 | p[3];
}
struct Frame {
    uint32_t size, rate, channels;
};
inline Frame parse(const uint8_t* p) {
    // Layer III, MPEG-1, CRC-free, no free-format or reserved fields.
    if (p[0] != 0xff || p[1] != 0xfb || (p[3] & 3) == 2) return {};
    const uint32_t bitrate = p[2] >> 4, index = p[2] >> 2 & 3;
    if (!bitrate || bitrate == 15 || index == 3) return {};
    constexpr uint32_t rates[]{44100,48000,32000};
    constexpr uint32_t kbps[]{0,32,40,48,56,64,80,96,112,128,160,192,224,256,320};
    const auto hz = rates[index];
    return {144000 * kbps[bitrate] / hz + ((p[2] >> 1) & 1), hz,
            (p[3] >> 6) == 3 ? 1u : 2u};
}
}
