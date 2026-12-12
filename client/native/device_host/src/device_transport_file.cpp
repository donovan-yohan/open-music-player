#include "device_transport_file.h"

#include <algorithm>
#include <cassert>
#include <chrono>
#include <cmath>
#include <cstring>
#include <fcntl.h>
#include <new>
#include <sys/stat.h>
#include <unistd.h>
#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
#include <atomic>
#endif

namespace sq_host {
namespace {
static_assert(TransportFile::slot_count >= 2 * TransportFile::window_pages);
static_assert(TransportFile::page_frames <= SQ_FILE_MAX_WINDOW_FRAMES);
static_assert(TransportFile::page_frames <= soundq::transport::maxPcmPageFrames);
static_assert(uint64_t{SQ_TRANSPORT_FILE_MAX_BYTES} <= SQ_FILE_MAX_FILE_BYTES);

bool unchanged(int fd, const struct stat &before) {
  struct stat after{};
  if (fstat(fd, &after) != 0 || before.st_size != after.st_size) return false;
  // Route renames/unlinks don't invalidate a retained descriptor. Check data
  // extent and mtime, in addition to the mandatory immutable caller lease.
#if defined(__APPLE__)
  const auto a = before.st_mtimespec, b = after.st_mtimespec;
#else
  const auto a = before.st_mtim, b = after.st_mtim;
#endif
  return a.tv_sec == b.tv_sec && a.tv_nsec == b.tv_nsec;
}

#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
std::atomic<unsigned> hold_read{0}, entered_read{0};
std::atomic<uint64_t> hold_source{0}, hold_generation{0};
std::atomic<uint64_t> finished_refills{0};
void before_read(unsigned stage, uint64_t source, uint64_t generation) {
  if (hold_read.load() != stage) return;
  const auto target = hold_source.load();
  if (target && (source != target || generation != hold_generation.load())) return;
  entered_read.store(stage);
  const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
  while (hold_read.load() == stage && std::chrono::steady_clock::now() < deadline)
    std::this_thread::yield();
  entered_read.store(0);
}
#endif
}

#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
extern "C" {
SQ_API void sq_ffi_test_hold_file_source_read(unsigned stage, uint64_t source, uint64_t generation) {
  hold_source.store(source);
  hold_generation.store(generation);
  hold_read.store(stage);
}
SQ_API void sq_ffi_test_hold_file_read(unsigned stage) { sq_ffi_test_hold_file_source_read(stage, 0, 0); }
SQ_API unsigned sq_ffi_test_entered_file_read() { return entered_read.load(); }
SQ_API uint64_t sq_ffi_test_finished_file_refills() { return finished_refills.load(); }
}
#endif

TransportFile::Input::~Input() { if (fd >= 0) close(fd); }
int TransportFile::Input::take_fd() { const int fd_taken = fd; fd = -1; return fd_taken; }

TransportFile::TransportFile(Input &input, uint64_t id, uint64_t gen, double base)
    : base_speed(base), pages_(new float[2 * SQ_TRANSPORT_FILE_PCM_CAP_FRAMES]) {
  if (input.path) std::memcpy(path_.data(), input.path, std::strlen(input.path) + 1);
  fd_ = input.take_fd();
  state.source_id = id;
  state.generation = gen;
  state.phase = SQ_TRANSPORT_FILE_PREPARING;
  state.failure_frame = UINT64_MAX;
}
TransportFile::~TransportFile() {
  stop();
  if (thread_.joinable()) thread_.join();
  // Still owned here only if thread startup threw.
  if (fd_ >= 0) close(fd_);
}
void TransportFile::start() { thread_ = std::thread(&TransportFile::run, this); }
void TransportFile::stop() {
  { std::lock_guard<std::mutex> guard(mutex_); stop_ = true; }
  wake_.notify_one();
}
bool TransportFile::stopped() {
  std::lock_guard<std::mutex> guard(mutex_);
  return stop_;
}
bool TransportFile::join_exited() {
  {
    std::lock_guard<std::mutex> guard(mutex_);
    if (!exited_) return false;
  }
  if (thread_.joinable()) thread_.join();
  return true;
}
void TransportFile::finish(const Reply &reply) {
  std::lock_guard<std::mutex> guard(mutex_);
  if (!stop_) { reply_ = reply; has_reply_ = true; }
  exited_ = true;
}
bool TransportFile::harvest(Reply &result) {
  std::lock_guard<std::mutex> guard(mutex_);
  if (!has_reply_) return false;
  result = reply_;
  has_reply_ = false;
  return true;
}
void TransportFile::request(const Plan &plan) {
  loop_cache = {}; // this job may now write previously staged slots
  {
    std::lock_guard<std::mutex> guard(mutex_);
    assert(!stop_ && !exited_ && !has_job_ && !has_reply_);
    job_ = plan;
    has_job_ = true;
  }
  wake_.notify_one();
}

bool TransportFile::Plan::covers(double cursor, uint64_t frames) const {
  if (!count || !frames) return false;
  const auto tap = static_cast<uint64_t>(std::min(cursor, static_cast<double>(frames - 1)));
  return tap / page_frames >= first && std::min(tap + 1, frames - 1) / page_frames < first + count;
}
bool TransportFile::Plan::covers_loop(double in, double out, uint64_t frames) const {
  if (!count || !frames || in < 0 || out <= in || out > frames) return false;
  const auto first_tap = static_cast<uint64_t>(in);
  const auto last_tap = std::min(static_cast<uint64_t>(std::ceil(out)), frames - 1);
  return first_tap / page_frames >= first && last_tap / page_frames < first + count;
}
TransportFile::Plan TransportFile::around(uint64_t frames, double cursor, bool reverse, const Plan &active) {
  const uint64_t total = (frames + page_frames - 1) / page_frames;
  const uint64_t center = static_cast<uint64_t>(std::min(cursor, static_cast<double>(frames - 1))) / page_frames;
  const uint64_t behind = reverse ? 2 : 1;
  const auto count = static_cast<uint32_t>(std::min<uint64_t>(window_pages, total));
  const auto first = std::min(center > behind ? center - behind : 0, total - count);
  if (auto plan = reserve(first, count, active)) return *plan;
  // Only a large loop can occupy more than half the pool. Refill the target
  // first; after the callback retires that loop, ordinary four-page reads resume.
  const auto free = slot_count - active.count;
  assert(free >= 2 && free < count);
  return *reserve(std::min(center, total - free), free, active);
}
TransportFile::Plan TransportFile::refill(const soundq::transport::DeckSnapshot &deck) const {
  const bool reverse = deck.rate < 0;
  const auto plan = around(state.source_frames, deck.sourceFrame, reverse, committed);
  if (!plan.same(committed) || !deck.scratching || !deck.playing || deck.rate == 0 ||
      committed.count != window_pages) return plan;

  // Budget 180 ms of source travel (144 ms read plus polling and shared
  // publication margin), capped at one page earlier than the two-page slide.
  // A forward sample needs its right tap even at an integer cursor.
  const double travel = std::min(3. * page_frames, .180 * state.source_rate_hz * std::abs(deck.rate));
  const double remaining = reverse ? deck.sourceFrame - state.window_first_frame :
      state.window_end_frame - 1 - deck.sourceFrame;
  if (travel <= 2 * page_frames || remaining > travel ||
      (reverse ? !committed.first : state.window_end_frame == state.source_frames)) return plan;

  // Reuse three immutable pages. Only the adjacent page needs a worker read.
  const auto first = reverse ? committed.first - 1 : committed.first + 1;
  auto next = reserve(first, window_pages, committed);
  if (!next) return plan;
  next->ahead = true;
  return *next;
}

std::optional<TransportFile::Plan> TransportFile::reserve(uint64_t first, uint32_t count, const Plan &active) {
  Plan plan;
  if (!count || count > plan.slots.size()) return {};
  plan.first = first; plan.count = count;
  uint32_t used = 0;
  for (uint32_t i = 0; i < active.count; ++i) used |= 1u << active.slots[i];
  // Place consecutive source pages consecutively around the fixed pool. A
  // five/six-page loop is then at most four 48k descriptors even at wrap.
  const auto overlap = std::max(first, active.first);
  const auto origin = overlap < std::min(first + count, active.first + active.count)
      ? (active.slots[overlap - active.first] + slot_count - (overlap - first)) % slot_count
      : active.count ? (active.slots[active.count - 1] + 1) % slot_count : 0;
  for (uint32_t i = 0; i < count; ++i) {
    const auto index = first + i;
    const auto slot = plan.slots[i] = (origin + i) % slot_count;
    if (index >= active.first && index < active.first + active.count) {
      assert(slot == active.slots[index - active.first]);
    } else {
      if (used & (1u << slot)) return {}; // old callback still borrows this page
      plan.fresh |= 1u << i;
    }
  }
  return plan;
}
soundq::transport::PcmWindow TransportFile::window(const Plan &plan) const {
  soundq::transport::PcmWindow result{};
  for (uint32_t i = 0; i < plan.count; ++i) {
    const uint64_t first = (plan.first + i) * page_frames;
    const uint32_t count = static_cast<uint32_t>(std::min<uint64_t>(page_frames, state.source_frames - first));
    auto *samples = page(plan.slots[i]);
    if (plan.count > window_pages && result.count) {
      auto &last = result.pages[result.count - 1];
      if (last.samples + 2 * last.frames == samples && last.frames + count <= soundq::transport::maxPcmPageFrames) {
        last.frames += count; continue;
      }
    }
    if (result.count == result.pages.size()) return {}; // fragmented loop cannot fit the renderer
    result.pages[result.count++] = {samples, first, count};
  }
  return result;
}

std::optional<TransportFile::Plan> TransportFile::loop_plan(double in, double out) const {
  if (!state.source_frames || out > state.source_frames) return {};
  const auto first = static_cast<uint64_t>(in) / page_frames;
  const auto last = std::min(static_cast<uint64_t>(std::ceil(out)), state.source_frames - 1) / page_frames;
  if (last - first >= Plan{}.slots.size()) return {};
  auto plan = reserve(first, static_cast<uint32_t>(last - first + 1), committed);
  if (!plan || !window(*plan).count) return {};
  return plan;
}
void TransportFile::harvest_loop() {
  Reply reply;
  if (!loop_read || !harvest(reply)) return;
  if (reply.status == SQ_FILE_OK) {
    loop_cache = reply.plan; loop_cache_traversal = loop_read;
    work_pending = false;
  } else ready = reply; // normal decoder failure/retirement owns this worker
  loop_read = 0;
}

void TransportFile::run() {
  Reply result;
  {
    Input owned(fd_, nullptr);
    fd_ = -1;
    auto decode = [&]() -> int {
      if (stopped()) return SQ_FILE_OK;
      if (owned.fd < 0) owned.fd = open(path_.data(), O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
      if (owned.fd < 0) return SQ_FILE_IO;
      const int mode = fcntl(owned.fd, F_GETFL), flags = fcntl(owned.fd, F_GETFD);
      if (mode < 0 || flags < 0 || (mode & O_ACCMODE) != O_RDONLY || !(flags & FD_CLOEXEC))
        return SQ_FILE_INVALID_ARGUMENT;
      struct stat identity{};
      const int borrowed_fd = owned.fd;
      if (fstat(borrowed_fd, &identity) != 0 || !S_ISREG(identity.st_mode) || identity.st_size <= 0)
        return SQ_FILE_IO;
      sq_file_decoder *raw = nullptr;
      const int open_result = sq_file_decoder_open_fd(owned.take_fd(), SQ_TRANSPORT_FILE_MAX_BYTES, &raw);
      if (open_result != SQ_FILE_OK) return open_result;
      std::unique_ptr<sq_file_decoder, decltype(&sq_file_decoder_destroy)> decoder(raw, sq_file_decoder_destroy);
      const auto frames = sq_file_decoder_frame_count(raw);
      const auto rate = sq_file_decoder_sample_rate(raw);
      if (frames <= 0 || frames > (int64_t{1} << 52) || rate < 8000 || rate > 192000)
        return SQ_FILE_UNSUPPORTED;
      result.frames = static_cast<uint64_t>(frames);
      result.rate = rate;
      result.plan = around(result.frames, 0, false, {});
#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
      unsigned test_stage = 1;
#endif
      for (;;) {
#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
        const auto stage = test_stage;
        before_read(stage, state.source_id, state.generation);
        test_stage = 2;
#endif
        for (uint32_t i = 0; i < result.plan.count; ++i) {
          if (!(result.plan.fresh & (1u << i))) continue;
          if (stopped()) return SQ_FILE_OK;
          const uint64_t first = (result.plan.first + i) * page_frames;
          result.failure_frame = first;
          if (!unchanged(borrowed_fd, identity)) return SQ_FILE_IO;
          const uint32_t count = static_cast<uint32_t>(std::min<uint64_t>(page_frames, result.frames - first));
          auto *samples = page(result.plan.slots[i]);
          uint32_t got = 0;
          const int status = sq_file_decoder_read_window(raw, static_cast<int64_t>(first), count, samples,
                                                         page_frames * 2 * sizeof(float), &got);
          if (status != SQ_FILE_OK) return status;
          if (got != count) return SQ_FILE_DECODE;
          if (!unchanged(borrowed_fd, identity)) return SQ_FILE_IO;
        }
        result.failure_frame = UINT64_MAX;
        std::unique_lock<std::mutex> guard(mutex_);
        if (stop_) return SQ_FILE_OK;
        reply_ = result;
        has_reply_ = true;
#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
        if (stage == 2) ++finished_refills;
#endif
        wake_.wait(guard, [this] { return stop_ || has_job_; });
        if (stop_) return SQ_FILE_OK;
        result.plan = job_;
        has_job_ = false;
      }
    };
    result.status = decode();
    // Both fd owners (including decoder-owned fd) exit before thread retirement.
  }
  finish(result);
}

namespace {
// One streaming Butterworth section per cutoff, per channel. Filter state
// spans both bin and decoder-window boundaries; no transform or allocation
// per bin. This runs only in the independently opened waveform worker.
class WaveBandFilter {
 public:
  WaveBandFilter(uint32_t rate, double hz, bool high_pass) {
    const double w = 2 * std::acos(-1.) * hz / rate;
    const double c = std::cos(w), alpha = std::sin(w) / std::sqrt(2.);
    const double inverse_a0 = 1. / (1. + alpha);
    b0_ = (high_pass ? 1 + c : 1 - c) * 0.5 * inverse_a0;
    b1_ = (high_pass ? -2 : 2) * b0_;
    a1_ = -2 * c * inverse_a0;
    a2_ = (1 - alpha) * inverse_a0;
  }

  double step(int channel, double sample) {
    auto &s = delay_[channel];
    const double result = b0_ * sample + s[0];
    s[0] = b1_ * sample - a1_ * result + s[1];
    s[1] = b0_ * sample - a2_ * result;
    return result;
  }

 private:
  double b0_, b1_, a1_, a2_;
  double delay_[2][2]{};
};

uint32_t measure_waveform(int fd, uint32_t capacity, float *pairs,
                          uint32_t *rate, uint64_t *frames, float *bands,
                          uint32_t *band_bins) {
  if (band_bins) *band_bins = 0;
  struct stat before{};
  if (fd < 0) return 0;
  if (!capacity || capacity > 32768 || !pairs || !rate || !frames ||
      fstat(fd, &before) != 0 || !S_ISREG(before.st_mode) || before.st_size <= 0) {
    close(fd);
    return 0;
  }
  *frames = 0;
  *rate = 0;
  const auto started = std::chrono::steady_clock::now();
  const auto deadline = started + std::chrono::seconds(6);
  const auto band_deadline = started + std::chrono::seconds(4);
  sq_file_decoder *raw = nullptr;
  if (sq_file_decoder_open_fd(fd, SQ_TRANSPORT_FILE_MAX_BYTES, &raw) != SQ_FILE_OK) return 0;
  std::unique_ptr<sq_file_decoder, decltype(&sq_file_decoder_destroy)> decoder(raw, sq_file_decoder_destroy);
  const auto count = sq_file_decoder_frame_count(raw);
  const auto hz = sq_file_decoder_sample_rate(raw);
  if (count <= 0 || count > SQ_TRANSPORT_FILE_MAX_BYTES || hz < 8000 || hz > 192000) return 0;
  const auto total = static_cast<uint64_t>(count);
  const auto bins = std::min<uint64_t>(capacity, (total * 100 + hz - 1) / hz);
  constexpr uint32_t block = 16384;
  std::unique_ptr<float[]> pcm(new (std::nothrow) float[2 * block]);
  if (!pcm) return 0;
  uint64_t bin = 0, end = total / bins;
  float lo = 1, hi = -1;
  // Same 200/2000 Hz split and fixed perceptual weights as SoundQ analysis
  // (audio_mir.py). Use streaming band RMS rather than its offline mel STFT.
  WaveBandFilter low(hz, 200, false), mid_lower(hz, 200, true),
      mid_upper(hz, 2000, false), high(hz, 2000, true);
  constexpr double weights[]{1., 1.6, 2.8};
  double power[3]{};
  float shared_max = 0;
  bool measure_bands = bands && band_bins;
  for (uint64_t first = 0; first < total;) {
    if (std::chrono::steady_clock::now() >= deadline || !unchanged(fd, before)) return 0;
    const auto length = static_cast<uint32_t>(std::min<uint64_t>(block, total - first));
    uint32_t got = 0;
    if (sq_file_decoder_read_window(raw, static_cast<int64_t>(first), length, pcm.get(),
        sizeof(float) * 2 * block, &got) != SQ_FILE_OK || got != length) return 0;
    // Don't publish an incomplete spectrum or use the full decoder budget on
    // optional work when there is still time to finish measuring amplitudes.
    if (measure_bands && std::chrono::steady_clock::now() >= band_deadline) measure_bands = false;
    for (uint32_t i = 0; i < length; ++i) {
      const auto l = pcm[2 * i], r = pcm[2 * i + 1];
      lo = std::min(lo, std::min(l, r));
      hi = std::max(hi, std::max(l, r));
      if (measure_bands) {
        // Measure each channel before taking power; anti-phase stereo must
        // not cancel and make a real band disappear.
        for (int channel = 0; channel < 2; ++channel) {
          const double sample = channel == 0 ? l : r;
          const double a = low.step(channel, sample);
          const double b = mid_upper.step(channel, mid_lower.step(channel, sample));
          const double c = high.step(channel, sample);
          power[0] += a * a;
          power[1] += b * b;
          power[2] += c * c;
        }
      }
      if (first + i + 1 == end) {
        pairs[2 * bin] = lo;
        pairs[2 * bin + 1] = hi;
        if (measure_bands) {
          const auto samples = 2. * (end - bin * total / bins);
          for (int band = 0; band < 3; ++band) {
            const auto rms = static_cast<float>(weights[band] * std::sqrt(power[band] / samples));
            if (!std::isfinite(rms)) measure_bands = false;
            bands[3 * bin + band] = rms;
            shared_max = std::max(shared_max, rms);
            power[band] = 0;
          }
        }
        ++bin;
        end = (bin + 1) * total / bins;
        lo = 1;
        hi = -1;
      }
    }
    first += length;
  }
  if (bin != bins || std::chrono::steady_clock::now() >= deadline || !unchanged(fd, before)) return 0;
  if (measure_bands) {
    const float scalar = shared_max > 1e-12f ? shared_max : 1;
    for (uint64_t i = 0; i < 3 * bins; ++i) bands[i] /= scalar;
    *band_bins = static_cast<uint32_t>(bins);
  }
  *frames = total;
  *rate = hz;
  return static_cast<uint32_t>(bins);
}
}  // namespace

extern "C" SQ_API uint32_t sq_transport_measure_waveform_fd_v1(int fd, uint32_t capacity,
    float *pairs, uint32_t *rate, uint64_t *frames) {
  return measure_waveform(fd, capacity, pairs, rate, frames, nullptr, nullptr);
}

extern "C" SQ_API uint32_t sq_transport_measure_waveform_fd_v2(int fd, uint32_t capacity,
    float *pairs, uint32_t *rate, uint64_t *frames, float *bands, uint32_t *band_bins) {
  return measure_waveform(fd, capacity, pairs, rate, frames, bands, band_bins);
}
}
