#pragma once
#include "pcm_reader.hpp"
#include "sq_file_decoder.h"
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

namespace soundq::nativeengine {
// Worker-only adapter shared by private staging files and leased local copies.
class PortablePcmReader final : public PcmReader {
public:
    using Decoder = std::unique_ptr<sq_file_decoder, decltype(&sq_file_decoder_destroy)>;
    explicit PortablePcmReader(Decoder decoder) : decoder(std::move(decoder)) {}
    uint32_t sampleRate() const override { return sq_file_decoder_sample_rate(decoder.get()); }
    uint64_t endFrames() const override {
        const auto n = sq_file_decoder_frame_count(decoder.get());
        return n > 0 ? static_cast<uint64_t>(n) : 0;
    }
    int read(uint64_t first, uint32_t count, float* out, size_t bytes, uint32_t& n) override {
        return sq_file_decoder_read_window(decoder.get(), static_cast<int64_t>(first), count, out, bytes, &n);
    }
private:
    Decoder decoder;
};

inline int duplicateReadOnly(int borrowed) {
    const int flags = fcntl(borrowed, F_GETFL);
    return flags < 0 || (flags & O_ACCMODE) != O_RDONLY ? -1 : fcntl(borrowed, F_DUPFD_CLOEXEC, 0);
}

// The caller retains its verified descriptor until worker drain. The portable
// decoder consumes only the duplicate, including on a rejected format.
inline std::unique_ptr<PcmReader> openVerifiedPcm(int borrowed, uint64_t length) {
    struct stat facts{};
    if (borrowed < 0 || !length || length > SQ_FILE_MAX_ENCODED_BYTES ||
        fstat(borrowed, &facts) || !S_ISREG(facts.st_mode) || facts.st_size != static_cast<int64_t>(length)) return {};
    const int fd = duplicateReadOnly(borrowed);
    if (fd < 0) return {};
    sq_file_decoder* raw = nullptr;
    if (sq_file_decoder_open_fd(fd, length, &raw) != SQ_FILE_OK) return {}; // consumes fd on all paths
    PortablePcmReader::Decoder decoder(raw, sq_file_decoder_destroy);
    if (!raw || sq_file_decoder_channels(raw) != 2 || sq_file_decoder_frame_count(raw) <= 0) return {};
    return std::make_unique<PortablePcmReader>(std::move(decoder));
}
}
