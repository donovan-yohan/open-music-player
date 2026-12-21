#pragma once
#include "portable_pcm_reader.hpp"
#include "mp3_frame.hpp"
#include "sq_file_decoder.h"
#include <algorithm>
#include <array>
#include <cerrno>
#include <cmath>
#include <cstring>
#include <fcntl.h>
#include <stdexcept>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>

#define DR_MP3_FLOAT_OUTPUT
#define DR_MP3_ONLY_MP3
#define DR_MP3_NO_STDIO
#define DR_MP3_NO_SIMD
#include "dr_mp3.h"

namespace soundq::nativeengine {
// Worker only. The writer publishes a contiguous prefix, never a sparse length.
// The tag bounds prefix decoding but cannot establish EOF. Only after a clean
// transfer do we switch to the normal indexed decoder on the same descriptor.
class ProgressiveMp3Reader final : public PcmReader {
    using Progress = std::function<int64_t(uint64_t)>;
    struct Input {
        int fd = -1;
        ~Input() { if (fd >= 0) ::close(fd); }
    } input;
    Progress progress;
    std::function<bool()> stale;
    std::unique_ptr<sq_file_decoder, decltype(&sq_file_decoder_destroy)> sealed{nullptr, sq_file_decoder_destroy};
    uint64_t length, available = 0, declared = 0;
    mp3::Frame format{};
    uint32_t trim = 0;
    std::vector<uint32_t> offsets;
    std::array<uint8_t, 1441> packet{};

    bool waitFor(uint64_t wanted) {
        if (wanted > length) return false;
        do {
            if (stale && stale()) return false;
            const auto next = progress(wanted);
            if (next < 0 || uint64_t(next) < available || uint64_t(next) > length) return false;
            available = uint64_t(next);
        } while (available < wanted);
        return !stale || !stale();
    }
    bool fetch(uint64_t at, uint32_t count) {
        if (count > packet.size() || at > length || count > length - at ||
            (at + count > available && !waitFor(at + count))) return false;
        size_t done = 0;
        while (done < count) {
            const auto n = ::pread(input.fd, packet.data() + done, count - done, static_cast<off_t>(at + done));
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) return false;
            done += static_cast<size_t>(n);
        }
        return true;
    }
    bool header() {
        if (!fetch(0, 10)) return false;
        uint32_t start = 0;
        const auto* b = packet.data();
        if (!std::memcmp(b,"ID3",3)) {
            if (b[3] < 2 || b[3] > 4 || b[4] == 255 || (b[6]|b[7]|b[8]|b[9]) & 128) return false;
            start = 10 + (uint32_t(b[6])<<21) + (uint32_t(b[7])<<14) + (uint32_t(b[8])<<7) + b[9] + ((b[5]&16) ? 10 : 0);
        }
        if (!fetch(start, 4)) return false;
        const auto tag = mp3::parse(b);
        const unsigned marker = tag.channels == 1 ? 21 : 36;
        if (tag.size < marker + 16 || !fetch(start, tag.size)) return false;
        const auto* x = b + marker;
        if (std::memcmp(x,"Info",4) && std::memcmp(x,"Xing",4)) {
            // A raw stream has no metadata frame or gapless trim. Only start it
            // early if even the smallest legal packets cannot reach bookmark age.
            const auto minSize = 144000u * 32 / tag.rate;
            if ((length - start) / minSize * mp3::packetFrames > 600u * tag.rate) return false;
            offsets.push_back(start);
            format = tag;
            return true;
        }
        const auto flags = mp3::be32(x+4);
        const auto encoder = marker + 16 + ((flags&4) ? 100 : 0) + ((flags&8) ? 4 : 0);
        if ((flags & 3) != 3 || flags > 15 || encoder + 36 > tag.size || mp3::be32(x+12) != length - start) return false;
        const auto* p = b + encoder;
        if (std::memcmp(p,"Lavc",4) && std::memcmp(p,"LAME",4)) return false;
        const uint64_t raw = uint64_t(mp3::be32(x+8)) * mp3::packetFrames;
        const uint32_t delay = uint32_t(p[21]) << 4 | p[22] >> 4;
        const uint32_t padding = uint32_t(p[22] & 15) << 8 | p[23];
        // Long recordings require the exact verified bookmark before first Play.
        if (padding < mp3::synthesisDelay || raw <= delay + padding || raw - delay - padding > 600u * tag.rate) return false;
        trim = delay + mp3::synthesisDelay;
        declared = raw - delay - padding;
        offsets.push_back(start + tag.size);
        format = tag;
        return true;
    }
    bool seal() {
        if (sealed) return true;
        if (!waitFor(length)) return false;
        struct stat facts{};
        if (fstat(input.fd, &facts) || !S_ISREG(facts.st_mode) || facts.st_size != static_cast<int64_t>(length)) return false;
        sq_file_decoder* decoder = nullptr;
        const int fd = input.fd;
        input.fd = -1; // open_fd consumes this descriptor even on refusal.
        if (sq_file_decoder_open_fd(fd, length, &decoder) != SQ_FILE_OK) return false;
        decltype(sealed) next(decoder, sq_file_decoder_destroy);
        const auto hz = sq_file_decoder_sample_rate(decoder);
        const auto frames = sq_file_decoder_frame_count(decoder);
        if (!hz || frames <= 0 || (format.rate && hz != format.rate) ||
            (declared && uint64_t(frames) != declared)) return false;
        sealed = std::move(next);
        stale = {}; // no more byte waits; a subsequent seek has a new fill token
        format.rate = hz;
        return true;
    }
    bool index(uint32_t through) {
        while (offsets.size() <= through + 1u) {
            const auto at = offsets.back();
            // Only the indexed decoder can accept a final partial page or an ID3v1 trailer.
            if (!declared && (at == length || length - at == 128)) return seal();
            if (!fetch(at, 4)) return false;
            const auto f = mp3::parse(packet.data());
            if (f.rate != format.rate || f.channels != format.channels || f.size > length - at) return false;
            offsets.push_back(at + f.size);
        }
        return true;
    }
public:
    ProgressiveMp3Reader(int borrowed, uint64_t size, Progress progress)
        : progress(std::move(progress)), length(size) {
        if (!size || size > SQ_FILE_MAX_ENCODED_BYTES) throw std::runtime_error("Bad encoded length");
        input.fd = duplicateReadOnly(borrowed);
        struct stat facts{};
        if (input.fd < 0 || fstat(input.fd, &facts) || !S_ISREG(facts.st_mode) || !waitFor(1))
            throw std::runtime_error("No audio bytes");
        if ((available == length || !header()) && !seal()) throw std::runtime_error("Invalid encoded file");
    }
    void beginFill(std::function<bool()> cancelled) override { stale = std::move(cancelled); }
    bool growing() const override { return !sealed; }
    uint32_t sampleRate() const override { return format.rate; }
    uint64_t endFrames() const override { return sealed ? static_cast<uint64_t>(sq_file_decoder_frame_count(sealed.get())) : 0; }
    int read(uint64_t first, uint32_t count, float* out, size_t capacity, uint32_t& n) override {
        n = 0;
        if (!out || !count || count > SQ_FILE_MAX_WINDOW_FRAMES || capacity < size_t(count)*8) return SQ_FILE_INVALID_ARGUMENT;
        if (!waitFor(0)) return SQ_FILE_IO;
        const uint64_t limit = declared ? declared : 600u * format.rate;
        const bool prefix = available < length && first < limit && count < limit - first;
        const uint64_t begin = first + trim, end = begin + count;
        const auto last = static_cast<uint32_t>((end - 1) / mp3::packetFrames);
        if (prefix && !index(last)) return SQ_FILE_IO;
        if (!prefix || sealed) {
            if (!seal()) return SQ_FILE_DECODE;
            if (first >= endFrames()) return SQ_FILE_OK;
            const int status = sq_file_decoder_read_window(sealed.get(), first, count, out, capacity, &n);
            return waitFor(0) ? status : SQ_FILE_IO;
        }
        // At most ten minutes of exact packet offsets. Rebuild reservoir and
        // synthesis state from bounded preroll, never a Xing TOC approximation.
        const auto target = static_cast<uint32_t>(begin / mp3::packetFrames);
        if (!waitFor(offsets[last+1])) return SQ_FILE_IO;
        drmp3dec decoder{};
        drmp3dec_init(&decoder);
        std::array<float, mp3::packetFrames*2> pcm{};
        for (uint32_t i = target > 24 ? target - 24 : 0; i <= last; ++i) {
            const uint32_t size = offsets[i+1] - offsets[i];
            if (!fetch(offsets[i], size)) return SQ_FILE_IO;
            drmp3dec_frame_info info{};
            const auto frames = drmp3dec_decode_frame(&decoder, packet.data(), int(size), pcm.data(), &info);
            if (info.frame_bytes != int(size) || info.layer != 3 || info.sample_rate != int(format.rate) ||
                info.channels != int(format.channels)) return SQ_FILE_DECODE;
            if (i < target) continue;
            if (frames != int(mp3::packetFrames)) return SQ_FILE_DECODE;
            const uint64_t base = uint64_t(i)*mp3::packetFrames;
            for (uint64_t j = std::max(begin, base); j < std::min(end, base + mp3::packetFrames); ++j) {
                const auto at = size_t(j-base)*format.channels;
                const auto left = pcm[at], right = pcm[at+format.channels-1];
                if (!std::isfinite(left) || !std::isfinite(right)) return SQ_FILE_DECODE;
                out[n*2] = left; out[n*2+1] = right; ++n;
            }
        }
        return n == count && waitFor(0) ? SQ_FILE_OK : SQ_FILE_IO;
    }
};
}
