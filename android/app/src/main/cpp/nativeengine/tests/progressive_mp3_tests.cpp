#include "progressive_mp3.hpp"
#include "portable_pcm_reader.hpp"
#include <algorithm>
#include <cassert>
#include <cmath>
#include <cstdio>
#include <fstream>
#include <iostream>
#include <string>
#include <vector>

using namespace soundq::nativeengine;

// Only expose the prefix to the worker. Compare real stereo windows before and
// after sealing with the product's independent, fully indexed file decoder.
int main(int argc, char** argv) {
    assert(argc == 3);
    std::ifstream file(argv[1], std::ios::binary);
    const std::vector<uint8_t> bytes{std::istreambuf_iterator<char>(file), {}};
    assert(bytes.size() > 65536);
    std::string path = std::string(argv[2]) + "/progressive-test-XXXXXX";
    const int fd = mkstemp(path.data());
    assert(fd >= 0);
    auto* spool = fdopen(fd, "wb");
    assert(spool);
    int64_t available = 0;
    auto extend = [&](size_t end) {
        assert(end <= bytes.size() && end > size_t(available));
        assert(fwrite(bytes.data() + available, 1, end - available, spool) == end - available);
        assert(fflush(spool) == 0);
        available = static_cast<int64_t>(end);
    };
    extend(65536);
    sq_file_decoder* full = nullptr;
    assert(sq_file_decoder_open(argv[1], bytes.size(), &full) == SQ_FILE_OK);
    const uint64_t extent = sq_file_decoder_frame_count(full);
    const auto rate = sq_file_decoder_sample_rate(full);
    assert(extent > 100000 && rate > 0);
    bool interrupted = false;
    auto observe = [&](uint64_t requested) -> int64_t {
        if (requested > uint64_t(available)) {
            // Construction has no fill-cancellation callback yet. Fail rather than
            // spin if opening the stream tries to read past the supplied prefix.
            if (interrupted) return -1;
            interrupted = true;
        }
        return available;
    };
    const int borrowed = ::open(path.c_str(), O_RDONLY|O_CLOEXEC|O_NOFOLLOW);
    assert(borrowed >= 0 && !std::remove(path.c_str()));
    ProgressiveMp3Reader reader(borrowed, bytes.size(), observe);
    reader.beginFill([&] { return interrupted; });
    assert(reader.sampleRate() == rate && reader.endFrames() == 0 && reader.growing());
    std::vector<float> actual(2 * 48000), expected(actual.size());
    auto compare = [&](uint64_t at, uint32_t frames) {
        uint32_t got=0, want=0;
        assert(reader.read(at, frames, actual.data(), actual.size()*sizeof(float), got) == SQ_FILE_OK);
        assert(sq_file_decoder_read_window(full, at, frames, expected.data(), expected.size()*sizeof(float), &want) == SQ_FILE_OK);
        assert(want == got && got > 0);
        float peak = 0, signal = 0;
        for (size_t i=0; i<got*2; ++i) {
            assert(std::isfinite(actual[i]));
            signal = std::max(signal, std::abs(actual[i]));
            peak = std::max(peak, std::abs(actual[i] - expected[i]));
        }
        std::cout << "window " << at << "+" << got << " peak error " << peak << std::endl;
        assert(signal > 0.001f && peak < 0.0001f);
    };
    compare(0, 48000);
    compare(48000, 8000);
    compare(35800, 12000);
    compare(1000, 12500);
    assert(!interrupted);
    uint32_t n = 0;
    assert(reader.read(extent - 100, 100, actual.data(), actual.size()*sizeof(float), n) != SQ_FILE_OK);
    assert(interrupted && reader.endFrames() == 0);
    interrupted = false;
    compare(18000, 2000);
    assert(!interrupted);
    extend(bytes.size());
    compare(extent - 4000, 5000);
    assert(reader.endFrames() == extent && !reader.growing());
    compare(0, 4000);
    compare(extent/2, 7041);
    // Even verified bytes stop being readable after the grant is retired.
    available = -1;
    assert(reader.read(10, 100, actual.data(), actual.size()*sizeof(float), n) != SQ_FILE_OK);
    // The decoder must use the verified read-only handle, not reopen a path.
    assert(!openVerifiedPcm(fd, bytes.size())); // writable spool
    assert(!fclose(spool));
    assert(!openVerifiedPcm(borrowed, bytes.size()-1));
    auto local = openVerifiedPcm(borrowed, bytes.size());
    assert(local && local->sampleRate() == rate && local->endFrames() == extent);
    uint32_t reference = 0;
    assert(local->read(43000, 2000, actual.data(), actual.size()*sizeof(float), n) == SQ_FILE_OK);
    assert(sq_file_decoder_read_window(full, 43000, 2000, expected.data(), expected.size()*sizeof(float), &reference) == SQ_FILE_OK);
    assert(n == 2000 && reference == n && std::equal(actual.begin(), actual.begin()+2*n, expected.begin()));
    local.reset();
    assert(fcntl(borrowed, F_GETFD) >= 0 && !::close(borrowed));
    sq_file_decoder_destroy(full);
}
