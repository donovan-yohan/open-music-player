#ifndef SQ_DEVICE_TRANSPORT_FILE_H
#define SQ_DEVICE_TRANSPORT_FILE_H

#include "soundq_transport.hpp"
#include "soundq_transport_device.h"
#include "sq_file_decoder.h"

#include <array>
#include <condition_variable>
#include <memory>
#include <mutex>
#include <optional>
#include <thread>

namespace sq_host {
// One decoder thread per admitted file. Control owns every slot lease and the
// Engine producer; the worker only writes slots reserved in its current job.
// Nothing in this class is called by the audio callback.
class TransportFile final {
 public:
  static constexpr uint32_t page_frames = SQ_TRANSPORT_FILE_PAGE_FRAMES;
  static constexpr uint32_t slot_count = SQ_TRANSPORT_FILE_PCM_CAP_FRAMES / page_frames;
  static constexpr uint32_t window_pages = 4;
  struct Input {
    int fd = -1;
    const char *path = nullptr; // copied by the constructor before thread start
    Input(int owned_fd, const char *local_path) : fd(owned_fd), path(local_path) {}
    ~Input();
    Input(const Input &) = delete;
    int take_fd();
  };
  struct Plan {
    uint64_t first = 0; // page index, not source frame
    uint32_t count = 0;
    std::array<uint32_t, window_pages> slots{};
    uint32_t fresh = 0; // window-relative write mask
    bool same(const Plan &other) const { return first == other.first && count == other.count; }
    bool covers(double cursor, uint64_t frames) const;
    bool covers_loop(double in, double out, uint64_t frames) const;
  };
  struct Reply {
    Plan plan{};
    uint64_t frames = 0, failure_frame = UINT64_MAX;
    uint32_t rate = 0;
    int status = SQ_FILE_OK;
  };

  TransportFile(Input &input, uint64_t identity, uint64_t generation, double base);
  ~TransportFile();
  void start();
  void stop();
  bool join_exited();
  bool harvest(Reply &result);
  void request(const Plan &plan);
  static Plan around(uint64_t frames, double cursor, bool reverse, const Plan &active);
  soundq::transport::PcmWindow window(const Plan &plan) const;

  // Serialized control-side state. A queued window cannot replace committed
  // slot ownership until the Engine's post-block structural receipt arrives.
  sq_transport_file_state_v1 state{};
  std::optional<Reply> ready;
  struct CueWindow {
    sq_transport_hotcue_command_v1 press;
    bool playing;
    bool wanted = true;
  };
  std::optional<CueWindow> cue_window; // only while its private worker job owns pages
  const double base_speed;
  Plan committed{}, submitted{};
  uint64_t window_sequence = 0, seek_sequence = 0;
  soundq::transport::WindowResult window_result = soundq::transport::WindowResult::Refused;
  bool work_pending = true, retiring = false, fault_paused = false;
  bool loop_window_pinned = false;
  struct HotCueWindow {
    sq_transport_hotcue_command_v1 command;
    uint64_t ticket;
    bool playing, wanted = true, prepared = false;
  };
  std::optional<HotCueWindow> hotcue_window;
  uint64_t last_hotcue_ticket = 0;

 private:
  struct Page { float stereo[page_frames * 2]; };
  std::array<char, SQ_TRANSPORT_FILE_MAX_PATH_BYTES + 1> path_{};
  std::unique_ptr<Page[]> pages_;
  int fd_ = -1;
  std::thread thread_;
  std::mutex mutex_;
  std::condition_variable wake_;
  Plan job_{};
  Reply reply_{};
  bool stop_ = false, exited_ = false, has_job_ = false, has_reply_ = false;

  void run();
  bool stopped();
  void finish(const Reply &reply);
};
}
#endif
