#include "device_transport_file.h"

#include <algorithm>
#include <cassert>
#include <chrono>
#include <cmath>
#include <cstring>
#include <fcntl.h>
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
    : base_speed(base), pages_(new Page[slot_count]) {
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
  Plan plan;
  plan.count = static_cast<uint32_t>(std::min<uint64_t>(window_pages, total));
  plan.first = std::min(center > behind ? center - behind : 0, total - plan.count);
  uint32_t used = 0;
  for (uint32_t i = 0; i < active.count; ++i) used |= 1u << active.slots[i];
  for (uint32_t i = 0; i < plan.count; ++i) {
    const uint64_t index = plan.first + i;
    if (index >= active.first && index < active.first + active.count) {
      plan.slots[i] = active.slots[index - active.first];
    } else {
      uint32_t slot = 0;
      while (used & (1u << slot)) ++slot;
      assert(slot < slot_count);
      used |= 1u << slot;
      plan.slots[i] = slot;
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
    result.pages[result.count++] = {pages_[plan.slots[i]].stereo, first, count};
  }
  return result;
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
          auto &page = pages_[result.plan.slots[i]];
          uint32_t got = 0;
          const int status = sq_file_decoder_read_window(raw, static_cast<int64_t>(first), count, page.stereo,
                                                         sizeof(page.stereo), &got);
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
}
