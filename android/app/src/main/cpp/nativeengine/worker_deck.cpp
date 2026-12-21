#include "worker_deck.hpp"
#include "portable_pcm_reader.hpp"
#include "decoder_budget.hpp"
#include "tempo_processor.hpp"
#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <condition_variable>
#include <functional>
#include <vector>
#include <limits>
#include <mutex>
#include <optional>
#include <thread>
#include <utility>

namespace soundq::nativeengine {
#ifdef SOUNDQ_CALLBACK_TEST_BARRIERS
namespace test { void workerJoin() noexcept; }
#endif
#ifdef SOUNDQ_FORWARD_REFILL_TEST_BARRIERS
namespace test { void workerCopy() noexcept; }
#endif
namespace {
constexpr uint32_t pageFrames = 48000;
constexpr uint32_t pageSamples = pageFrames * 2;
constexpr uint32_t poolPages = 8;
constexpr uint64_t poolBytes = uint64_t{poolPages} * pageSamples * sizeof(float);
static_assert(pageFrames == transport::maxPcmPageFrames);
static_assert(pageFrames == SQ_FILE_MAX_WINDOW_FRAMES);

// Slot metadata belongs only to the serialized control producer. A submitted
// worker task exclusively owns its reserved PCM bytes until its concrete reply.
struct Batch {
    std::array<uint32_t, 4> slots{};
    std::array<uint64_t, 4> first{};
    std::array<uint32_t, 4> frames{};
    uint32_t count = 0;
};
Batch neighborhood(Batch batch, uint64_t extent, uint64_t cursor) {
    if (!extent) {
        // Unknown logical end is not a two-page residency limit. Use the same
        // existing four-page half of the fixed pool, entirely forward of the
        // demanded cursor, so a real bounded refill/IPC pause has headroom.
        // These resident samples still establish no duration or decoded EOS.
        batch.count=4;
        for(uint32_t i=0;i<batch.count;++i){batch.first[i]=(cursor/pageFrames+i)*pageFrames;batch.frames[i]=pageFrames;}
        return batch;
    }
    const uint64_t last = (extent - 1) / pageFrames;
    const uint64_t center = std::min(cursor, extent - 1) / pageFrames;
    const uint64_t first = center == 0 ? 0 : center - 1;
    const uint64_t end = std::min(last, center + 2);
    batch.count = static_cast<uint32_t>(end - first + 1);
    for (uint32_t i = 0; i < batch.count; ++i) {
        batch.first[i] = (first + i) * pageFrames;
        batch.frames[i] = static_cast<uint32_t>(std::min<uint64_t>(pageFrames, extent - batch.first[i]));
    }
    return batch;
}
// Initial admission demands only one short page. Refills keep the current page
// and copy it into a new two-page bank before reading the next (forward only).
Batch previewWindow(Batch batch, uint64_t extent, uint64_t cursor, bool open) {
    const auto center = cursor / previewPageFrames * previewPageFrames;
    batch.count = 0;
    for (uint32_t i = 0; i < (open ? 1u : 2u); ++i) {
        const auto first = center + i * previewPageFrames;
        if (extent && first >= extent) break;
        batch.first[i] = first;
        batch.frames[i] = extent ? static_cast<uint32_t>(std::min<uint64_t>(previewPageFrames,extent-first)) : previewPageFrames;
        ++batch.count;
    }
    return batch;
}
// Worker-thread only. Pitch-compensated ordinary listening pages: one continuous
// stretch stream at transpose 1/speed with an identity source-time map, plus a
// private processed-page cache so neighborhood refills republish identical
// bytes and only newly required pages advance the stream (no per-page seams).
struct SpeedPages {
    struct Page { uint64_t first = 0; uint32_t frames = 0; std::vector<float> pcm; };
    double speed = 1; uint64_t extent = 0; uint32_t rate = 0;
    std::unique_ptr<TempoProcessor> processor;
    std::vector<Page> cache;
    std::array<float, size_t{tempoPageFrames} * 2> a{}, b{};
    void reset() { processor.reset(); cache.clear(); speed = 1; extent = 0; rate = 0; }
    int fill(PcmReader* decoder, double nextSpeed, uint32_t hz, uint64_t frames, uint64_t first,
             uint32_t count, float* out, const std::function<bool()>& obsolete) {
        if (!processor || speed != nextSpeed || extent != frames || rate != hz) {
            cache.clear();
            transport::ScheduleClip clip{};
            clip.instance = 1; clip.start = 0; clip.end = frames; clip.trimIn = 0;
            clip.trimOut = static_cast<double>(frames); clip.sourceRate = hz; clip.sourceFrames = frames;
            processor = std::make_unique<TempoProcessor>(clip, hz, 1.0 / nextSpeed);
            speed = nextSpeed; extent = frames; rate = hz;
        }
        for (const auto& page : cache) if (page.first == first && page.frames == count) {
            std::copy_n(page.pcm.data(), size_t{count} * 2, out);
            return SQ_FILE_OK;
        }
        for (uint64_t block = first / tempoPageFrames * tempoPageFrames; block < first + count; block += tempoPageFrames) {
            if (obsolete()) return SQ_FILE_OK; // reply is discarded by token
            uint32_t na = 0, nb = 0;
            const int error = processor->window(*decoder, block, a.data(), na, b.data(), nb);
            if (error) return error;
            const uint64_t from = std::max(block, first), to = std::min(block + na, first + count);
            if (to > from) std::copy_n(a.data() + (from - block) * 2, size_t(to - from) * 2, out + (from - first) * 2);
        }
        if (cache.size() >= 6) {
            // Evict the page farthest from this request; the window is local.
            auto far = std::max_element(cache.begin(), cache.end(), [&](const Page& x, const Page& y) {
                const auto dx = x.first > first ? x.first - first : first - x.first;
                const auto dy = y.first > first ? y.first - first : first - y.first;
                return dx < dy;
            });
            cache.erase(far);
        }
        cache.push_back({first, count, std::vector<float>(out, out + size_t{count} * 2)});
        return SQ_FILE_OK;
    }
};
bool sameRange(const Batch& a, const Batch& b) {
    if (a.count != b.count) return false;
    for (uint32_t i = 0; i < a.count; ++i)
        if (a.first[i] != b.first[i] || a.frames[i] != b.frames[i]) return false;
    return true;
}
}

struct WorkerDeck::Impl {
    enum class Phase { Empty, Priming, Assigning, Live, Retiring, Failed };
    enum class Pending { None, Filling, Ready, Submitted };
    struct Intent {
        std::string path;
        uint64_t identity = 0, generation = 0, start = 0;
        double speed = 1;
        std::shared_ptr<const PcmReaderFactory> factory;
        bool progressive = false;
    };
    struct Job {
        bool open = false, progressive = false;
        uint64_t token = 0, extent = 0, cursor = 0;
        std::string path;
        Batch batch{}, reuse{}; // immutable current-bank sources, never shared destinations
        double speed = 1;
        std::shared_ptr<const PcmReaderFactory> factory;
    };
    struct Reply {
        uint64_t token = 0, extent = 0;
        uint32_t rate = 0;
        int error = 0;
        Batch batch{};
        double speed = 1;
    };

    uint32_t deck;
    transport::Engine& engine;
    uint64_t& sequence;
    std::array<std::unique_ptr<float[]>, poolPages> pages;
    std::array<bool, poolPages> occupied{};
    Intent intended{};
    Phase phase = Phase::Empty;
    Pending pendingState = Pending::None;
    Batch current{}, pending{};
    uint32_t rate = 0;
    double pendingSpeed = 1, submittedSpeed = 1;
    uint64_t submittedRateReceipt = 0;
    bool unloading = false;
    uint64_t extent = 0, acknowledgedExtent = 0, pendingReceipt = 0, retirementReceipt = 0, seekReceipt = 0;
    WorkerStats controlStats{};

    // Single-task/single-reply mailbox. No mutex is held during open/read/close.
    // pump only tries this mutex; the callback has no reference to this class.
    std::mutex mutex;
    std::condition_variable changed;
    std::optional<Job> queued;
    std::optional<Reply> reply;
    bool outstanding = false; // producer-only, includes an unconsumed reply
    std::atomic<bool> stopping{false};
    std::atomic<uint64_t> token{1}, decodedFrames{0}, decodeCalls{0};
    std::atomic<uint32_t> openDecoders{0}, fillsInFlight{0};
    std::thread worker;

    Impl(uint32_t d, transport::Engine& e, uint64_t& s) : deck(d), engine(e), sequence(s) {
        for (auto& page : pages) page.reset(new float[pageSamples]);
        controlStats.poolBytes = poolBytes;
        worker = std::thread([this] { run(); });
    }
    ~Impl() {
        // Caller MUST have quiesced output or acquired retired() postblock ACK.
        // Worker destroys decoder before join returns and pages can be freed.
        {
            // Pair the wait predicate with its mutex so shutdown cannot lose a
            // notification between the worker's predicate check and CV wait.
            std::lock_guard<std::mutex> lock(mutex);
            stopping.store(true, std::memory_order_release);
            token.fetch_add(1, std::memory_order_acq_rel);
        }
        changed.notify_one();
#ifdef SOUNDQ_CALLBACK_TEST_BARRIERS
        test::workerJoin();
#endif
        if (worker.joinable()) worker.join();
    }
    bool valid(const std::string& path, uint64_t id, uint64_t generation) const {
        return deck < 4 && !path.empty() && path[0] == '/' &&
               path.find('\0') == std::string::npos && id != 0 && generation != 0 &&
               generation > intended.generation;
    }
    uint64_t nextSequence() {
        if (sequence == std::numeric_limits<uint64_t>::max()) return 0;
        return ++sequence;
    }
    bool obsolete(uint64_t jobToken) const {
        return stopping.load(std::memory_order_acquire) ||
               token.load(std::memory_order_acquire) != jobToken;
    }
    void release(Batch& batch) {
        for (uint32_t i = 0; i < batch.count; ++i) {
            occupied[batch.slots[i]] = false;
            ++controlStats.recycledPages;
        }
        batch = {};
    }
    void discardUnborrowed(Batch& batch) {
        // Cancellation/rejection has no Engine release authority to account for.
        for (uint32_t i = 0; i < batch.count; ++i) occupied[batch.slots[i]] = false;
        batch = {};
    }
    bool dispatch(Job job, bool blocking) {
        std::unique_lock<std::mutex> lock(mutex, std::defer_lock);
        if (blocking) lock.lock(); else if (!lock.try_lock()) return false;
        if (outstanding || queued || reply || stopping.load(std::memory_order_acquire)) return false;
        queued.emplace(std::move(job));
        outstanding = true;
        lock.unlock();
        changed.notify_one();
        return true;
    }
    bool startFill(bool open, uint64_t cursor, bool blocking = false) {
        if (outstanding || pendingState != Pending::None) return false;
        Job job{};
        job.open = open;
        job.progressive = intended.progressive;
        job.path = open ? intended.path : std::string{};
        if(open)job.factory=intended.factory;
        job.token = token.load(std::memory_order_acquire);
        job.extent = extent;
        job.cursor = cursor; // milliseconds for open, source frames for subsequent fills
        job.speed = intended.speed;
        if (!open && !job.progressive && !extent && job.speed == 1 && submittedSpeed == 1 &&
            current.count == current.first.size()) {
            const auto end = current.first.back() + current.frames.back();
            // The ordinary target is at least two pages ahead of this bank and
            // at most two pages of acknowledged PCM remain. Publish the first
            // missing page before waiting on more reads, so one late fill does
            // not cause more underruns despite timely individual page reads.
            // This chooses a fill range, not a transport cursor. Uncovered seeks
            // outside this bank still demand a neighborhood at their target.
            if (cursor < end && cursor >= current.first.front() + 2 * pageFrames)
                job.cursor = current.first.front() + pageFrames;
        }
        if (job.progressive) job.batch = previewWindow({}, extent, cursor, open);
        else if (open) job.batch.count = 4;
        else job.batch = neighborhood({}, extent, job.cursor);
        // Only an ordinary forward turnover of acknowledged, unprocessed PCM.
        // A strictly newer last page requires real reader work only while the
        // worker's endpoint still matches this job (rechecked before copying).
        // Backward fills and speed transitions retain existing decoding behavior.
        // No processed SpeedPages enter here.
        if (!open && job.progressive) job.reuse = current;
        else if (!open && job.speed == 1 && submittedSpeed == 1 && current.count &&
            job.batch.first[0] >= current.first[0] &&
            job.batch.first[job.batch.count - 1] > current.first[current.count - 1])
            job.reuse = current;
        uint32_t found = 0;
        for (uint32_t i = 0; i < poolPages && found < job.batch.count; ++i)
            if (!occupied[i]) job.batch.slots[found++] = i;
        if (found != job.batch.count) return false;
        const auto reserved = job.batch;
        if (!dispatch(std::move(job), blocking)) return false;
        for (uint32_t i = 0; i < reserved.count; ++i) occupied[reserved.slots[i]] = true;
        pending = reserved;
        pendingState = Pending::Filling;
        return true;
    }
    void acceptReply(Reply result) {
        outstanding = false;
        if (pendingState != Pending::Filling) return;
        if (result.token != token.load(std::memory_order_acquire) || phase == Phase::Retiring) {
            discardUnborrowed(pending);
            pendingState = Pending::None;
            return;
        }
        if (result.error != 0) {
            discardUnborrowed(pending);
            pendingState = Pending::None;
            controlStats.error = result.error;
            controlStats.ready = controlStats.preparing = false;
            phase = Phase::Failed;
            return;
        }
        for (uint32_t i = result.batch.count; i < pending.count; ++i)
            occupied[pending.slots[i]] = false;
        pending = result.batch;
        pendingSpeed = result.speed;
        extent = result.extent;
        if (result.rate != 0) rate = result.rate;
        pendingState = Pending::Ready;
    }
    bool harvest(bool wait = false) {
        std::unique_lock<std::mutex> lock(mutex, std::defer_lock);
        if (wait) {
            lock.lock();
            changed.wait(lock, [this] { return reply.has_value() || stopping.load(std::memory_order_acquire); });
        } else if (!lock.try_lock()) return false;
        if (!reply) return false;
        Reply result = *reply;
        reply.reset();
        lock.unlock();
        acceptReply(result);
        return true;
    }
    transport::PcmWindow window(const Batch& batch) const {
        transport::PcmWindow w{};
        w.count = batch.count;
        for (uint32_t i = 0; i < batch.count; ++i)
            w.pages[i] = {pages[batch.slots[i]].get(), batch.first[i], batch.frames[i]};
        return w;
    }
    bool assign() {
        if (pendingState != Pending::Ready) return false;
        const auto seq = nextSequence();
        if (seq == 0 || !engine.assignPaged(deck, seq, intended.generation,
                {extent, rate, intended.identity, pendingSpeed}, window(pending))) return false;
        submittedSpeed = pendingSpeed;
        submittedRateReceipt = seq;
        pendingReceipt = seq;
        pendingState = Pending::Submitted;
        phase = Phase::Assigning;
        ++controlStats.publishedWindows;
        return true;
    }
    static uint64_t millisecondsToFrame(uint64_t ms, uint32_t hz, uint64_t frames) {
        const long double target = static_cast<long double>(ms) * hz / 1000.0L;
        return frames && target >= frames ? frames : static_cast<uint64_t>(target);
    }
    uint64_t startFrame() const { return millisecondsToFrame(intended.start, rate, extent); }
    void seek() {
        if (seekReceipt != 0) return;
        transport::Command command{};
        command.operation = transport::Operation::Seek;
        command.deck = deck;
        command.generation = intended.generation;
        command.sequence = nextSequence();
        command.value = static_cast<double>(startFrame());
        if (command.sequence != 0 && engine.submit(command)) seekReceipt = command.sequence;
    }
    void reconcile(uint64_t completed) {
        if (phase == Phase::Retiring) {
            if (completed < retirementReceipt) return;
            // The old bank may also be a copy source for the single outstanding
            // job. Callback ACK alone cannot retire that worker read: its actual
            // reply must be harvested before ANY old slot becomes free. Token
            // cancellation does not prove exit. Reopen also waits on this fence.
            if (outstanding) return;
            // A later unassign retires both borrowed descriptor sets. A filling
            // task is different custody and cannot be recycled until its reply.
            release(current);
            if (pendingState == Pending::Submitted) {
                release(pending);
                pendingState = Pending::None;
            } else if (pendingState == Pending::Ready) {
                discardUnborrowed(pending);
                pendingState = Pending::None;
            }
            if (!unloading && !outstanding && startFill(true, intended.start)) phase = Phase::Priming;
            return;
        }
        if (pendingState == Pending::Submitted && completed >= pendingReceipt) {
            release(current);
            current = pending;
            acknowledgedExtent = extent;
            pending = {};
            pendingState = Pending::None;
        }
    }
    void pump(const transport::Snapshot& snapshot) {
        harvest();
        // Never use Snapshot::appliedSequence. A coalesced movement can advance
        // it before the block has finished reading an old structural window.
        const auto completed = engine.completedStructuralSequence();
        reconcile(completed);
        if (phase == Phase::Retiring || phase == Phase::Failed || phase == Phase::Empty) return;
        if (phase == Phase::Priming && pendingState == Pending::Ready) assign();
        if (phase == Phase::Assigning) {
            seek();
            if (pendingState == Pending::None && current.count != 0 &&
                seekReceipt != 0 && completed >= seekReceipt) {
                controlStats.ready = true;
                controlStats.preparing = false;
                phase = Phase::Live;
            }
            return;
        }
        if (phase != Phase::Live) return;
        if (pendingState == Pending::Ready) {
            const auto seq = nextSequence();
            const bool retimed = pendingSpeed != submittedSpeed;
            const bool sealing = extent && !acknowledgedExtent;
            if (seq != 0 && (sealing ? engine.publishWindowEnd(deck, seq, intended.generation, window(pending), extent, pendingSpeed) : retimed ? engine.publishWindowRate(deck, seq, intended.generation, window(pending), pendingSpeed)
                                     : engine.publishWindow(deck, seq, intended.generation, window(pending)))) {
                submittedSpeed = pendingSpeed;
                if (retimed) submittedRateReceipt = seq;
                pendingReceipt = seq;
                pendingState = Pending::Submitted;
                ++controlStats.publishedWindows;
            }
            // False borrows nothing; retain the ready slots and retry unchanged.
            return;
        }
        if (pendingState != Pending::None) return;
        const auto& observed = snapshot.decks[deck];
        if (observed.generation != intended.generation || observed.identity != intended.identity ||
            !std::isfinite(observed.sourceFrame) || observed.sourceFrame < 0) return;
        // A prepared preview has one acknowledged page, and must not discover a
        // tail failure while the old selection still owns playback. Only the
        // committed preview receives Play; wait for its native playback receipt.
        if (intended.progressive && !observed.playing) return;
        const auto cursor = extent && observed.sourceFrame >= static_cast<double>(extent)
            ? extent - 1 : static_cast<uint64_t>(observed.sourceFrame);
        const auto target = intended.progressive ? previewWindow({}, extent, cursor, false) : neighborhood({}, extent, cursor);
        if (!sameRange(current, target) || intended.speed != submittedSpeed) startFill(false, cursor);
    }
    void run() {
        std::unique_ptr<PcmReader> decoder; // worker-only lifetime, including platform close
        DecoderPermit permit;
        SpeedPages speedPages;
        for (;;) {
            Job job;
            {
                std::unique_lock<std::mutex> lock(mutex);
                changed.wait(lock, [this] { return stopping.load(std::memory_order_acquire) || queued.has_value(); });
                if (stopping.load(std::memory_order_acquire)) break;
                job = std::move(*queued);
                queued.reset();
            }
            Reply result{};
            result.token = job.token;
            result.extent = job.extent;
            result.speed = job.speed;
            fillsInFlight.store(1, std::memory_order_release);
            try {
            if (job.open && !obsolete(job.token)) {
                decoder.reset();
                speedPages.reset();
                openDecoders.store(0, std::memory_order_release);
                permit.release();
                if(!permit.acquire())result.error=SQ_FILE_LIMIT;
                else if(job.factory) decoder=(*job.factory)();
                else {
                    sq_file_decoder* portable=nullptr;
                    result.error=sq_file_decoder_open(job.path.c_str(),SQ_FILE_MAX_FILE_BYTES,&portable);
                    if(portable) {
                        if(sq_file_decoder_channels(portable)!=2 || sq_file_decoder_frame_count(portable)<=0) result.error=SQ_FILE_INVALID_STREAM;
                        decoder=std::make_unique<PortablePcmReader>(PortablePcmReader::Decoder(portable, sq_file_decoder_destroy));
                    }
                }
                if (decoder) openDecoders.store(1, std::memory_order_release);
                if (result.error == 0 && !decoder) result.error = SQ_FILE_DECODE;
                if (result.error == 0) {
                    const auto frames = decoder->endFrames();
                    result.rate = decoder->sampleRate();
                    if (result.rate == 0)
                        result.error = SQ_FILE_UNSUPPORTED;
                    else if (static_cast<uint64_t>(frames) > (uint64_t{1} << 52)) result.error = SQ_FILE_LIMIT;
                    else {
                        result.extent = static_cast<uint64_t>(frames);
                        job.cursor = millisecondsToFrame(job.cursor, result.rate, result.extent);
                    }
                }
            }
            if (result.error == 0 && !obsolete(job.token)) {
                if (!decoder) result.error = SQ_FILE_DECODE;
                else for (unsigned attempt = 0; attempt < 2 && !obsolete(job.token); ++attempt) {
                    // A cancelled read can learn EOS without updating control extent.
                    // Its newer endpoint could skip every uncopied page; fall back
                    // to real in-range reads and their final source-validation fence.
                    if (!job.progressive && decoder->endFrames() != job.extent) job.reuse = {};
                    result.batch = job.progressive ? previewWindow(job.batch, result.extent, job.cursor, job.open)
                                                   : neighborhood(job.batch, result.extent, job.cursor);
                    if (decoder->growing()) {
                        decoder->beginFill([this, token = job.token] { return obsolete(token); });
                        if (job.speed == 1 && !job.progressive) {
                            // Publish the first useful page immediately. Grow the
                            // acknowledged bank one forward page at a time; a slow
                            // later packet must not hold up an earlier refill.
                            const auto covered = job.reuse.count ?
                                job.reuse.first[job.reuse.count - 1] + job.reuse.frames[job.reuse.count - 1] : 0;
                            const auto needed = job.cursor / pageFrames * pageFrames;
                            const auto next = covered > needed && job.reuse.first[0] <= needed ? covered : needed;
                            while (result.batch.count > 1 && result.batch.first[result.batch.count - 1] > next)
                                --result.batch.count;
                        }
                    }
                    const auto center = (result.extent ? std::min(job.cursor, result.extent - 1) : job.cursor) / pageFrames;
                    // Decode the cursor/interpolation-neighbor pair first.
                    // Known ends add backward/forward safety; unknown ends use
                    // all remaining slots forward, including the fourth page.
                    // Publish only after every sorted descriptor has real PCM.
                    std::array<uint64_t, 4> priority{{center, center + 1,
                        result.extent ? (center == 0 ? std::numeric_limits<uint64_t>::max() : center - 1) : center + 2,
                        result.extent ? center + 2 : center + 3}};
                    // Missing ordinary forward pages must extend the decoder in
                    // source order, not rewind through unchanged overlap pages.
                    if (job.reuse.count) {
                        priority.fill(std::numeric_limits<uint64_t>::max());
                        for (uint32_t i = 0; i < result.batch.count; ++i)
                            priority[i] = result.batch.first[i] / pageFrames;
                    }
                    if (job.speed != 1) {
                        // One continuous ascending stream; cached pages are reused verbatim.
                        const auto stale = [&] { return obsolete(job.token); };
                        for (uint32_t i = 0; i < result.batch.count && !stale(); ++i) {
                            const auto knownEnd=decoder->endFrames();
                            if(knownEnd && result.batch.first[i]>=knownEnd) {
                                result.extent=knownEnd;result.batch.frames[i]=0;continue;
                            }
                            const int error = speedPages.fill(decoder.get(), job.speed, decoder->sampleRate(), result.extent,
                                result.batch.first[i], result.batch.frames[i], pages[result.batch.slots[i]].get(), stale);
                            if (error != SQ_FILE_OK) { result.error = error; break; }
                            decodedFrames.fetch_add(result.batch.frames[i], std::memory_order_relaxed);
                        }
                    } else if (job.progressive) {
                        for (uint32_t i = 0; i < result.batch.count && !obsolete(job.token); ++i) {
                            const auto first = result.batch.first[i];
                            const auto count = result.batch.frames[i];
                            auto* dst = pages[result.batch.slots[i]].get();
                            bool copied = false;
                            for (uint32_t old = 0; old < job.reuse.count; ++old) {
                                if (job.reuse.first[old] != first || job.reuse.frames[old] != count) continue;
                                std::copy_n(pages[job.reuse.slots[old]].get(), size_t{count} * 2, dst);
                                copied = true;
                                break;
                            }
                            if (copied) continue;
                            if (result.extent && first >= result.extent) break;
                            uint32_t read = 0;
                            decodeCalls.fetch_add(1, std::memory_order_relaxed);
                            result.error = decoder->read(first, count, dst, size_t{pageSamples} * sizeof(float), read);
                            result.extent = decoder->endFrames();
                            if (result.error || (read != count && (!result.extent || first + read != result.extent))) {
                                if (!result.error) result.error = SQ_FILE_DECODE;
                                break;
                            }
                            result.batch.frames[i] = read;
                            decodedFrames.fetch_add(read, std::memory_order_relaxed);
                        }
                    } else for (const auto page : priority) {
                        for (uint32_t i = 0; i < result.batch.count; ++i) {
                            if (result.batch.first[i] / pageFrames != page) continue;
                            if (obsolete(job.token)) break;
                            bool copied = false;
                            for (uint32_t old = 0; old < job.reuse.count; ++old) {
                                if (job.reuse.first[old] != result.batch.first[i] ||
                                    job.reuse.frames[old] != result.batch.frames[i]) continue;
#ifdef SOUNDQ_FORWARD_REFILL_TEST_BARRIERS
                                test::workerCopy();
#endif
                                std::copy_n(pages[job.reuse.slots[old]].get(),
                                    size_t{result.batch.frames[i]} * 2, pages[result.batch.slots[i]].get());
                                copied = true;
                                break;
                            }
                            if (copied) continue;
                            const auto first = result.batch.first[i];
                            const auto knownEnd=decoder->endFrames();
                            if(knownEnd && first>=knownEnd) {
                                result.extent=knownEnd;result.batch.frames[i]=0;continue;
                            }
                            uint32_t read = 0;
                            decodeCalls.fetch_add(1, std::memory_order_relaxed);
                            const int error = decoder->read(first, result.batch.frames[i],
                                pages[result.batch.slots[i]].get(), size_t{pageSamples} * sizeof(float), read);
                            const auto end=decoder->endFrames();
                            if(end)result.extent=end;
                            if (error != SQ_FILE_OK || (end && first >= end && read) ||
                                (read != result.batch.frames[i] && (!end || first + read < end))) {
                                result.error = error == SQ_FILE_OK ? SQ_FILE_DECODE : error;
                                break;
                            }
                            result.batch.frames[i]=read;
                            decodedFrames.fetch_add(read, std::memory_order_relaxed);
                        }
                        if (result.error != 0 || obsolete(job.token)) break;
                    }
                    if (result.error || obsolete(job.token)) break;
                    const auto end = decoder->endFrames();
                    if (!end) break;
                    result.extent = end;
                    for (uint32_t i = 0; i < result.batch.count; ++i) {
                        const auto first = result.batch.first[i];
                        auto& frames = result.batch.frames[i];
                        frames = first < end ? static_cast<uint32_t>(std::min<uint64_t>(frames, end - first)) : 0;
                    }
                    while (result.batch.count && !result.batch.frames[result.batch.count - 1]) --result.batch.count;
                    if (result.batch.count) break;
                    // A forward-only seek can learn EOF without a single in-range
                    // page. Rebuild once from the sealed end in the same reserved
                    // slots, with fresh reads and the original cancellation token.
                    if (!attempt && !job.progressive && !job.extent && job.cursor >= end) continue;
                    result.error = SQ_FILE_INVALID_ARGUMENT;
                    break;
                }
            }
            } catch (...) { result.error = SQ_FILE_DECODE; }
            if (result.error != 0 && decoder && !obsolete(job.token)) {
                speedPages.reset();
                decoder.reset();
                openDecoders.store(0, std::memory_order_release);
                permit.release();
            }
            fillsInFlight.store(0, std::memory_order_release);
            {
                std::lock_guard<std::mutex> lock(mutex);
                reply = result; // proves obsolete writes AND old-bank copy reads have exited
            }
            changed.notify_one();
        }
        decoder.reset();
        openDecoders.store(0, std::memory_order_release);
        fillsInFlight.store(0, std::memory_order_release);
    }
};

WorkerDeck::WorkerDeck(uint32_t deck, transport::Engine& engine, uint64_t& sequence)
    : impl_(std::make_unique<Impl>(deck, engine, sequence)) {}
WorkerDeck::~WorkerDeck() = default;

void WorkerDeck::pump(const transport::Snapshot& snapshot) { impl_->pump(snapshot); }

bool WorkerDeck::replace(const std::string& path, uint64_t identity, uint64_t generation, uint64_t startMs, double speed) {
    auto& p = *impl_;
    if (!p.valid(path, identity, generation) || !std::isfinite(speed) || speed < transport::minListeningSpeed ||
        speed > transport::maxListeningSpeed) return false;
    // Copy before committing any side effect. Refusal leaves the old request,
    // decoder and ready/current slot custody unchanged.
    Impl::Intent next{path, identity, generation, startMs, speed, {}};
    uint64_t retirement = p.phase == Impl::Phase::Retiring ? p.retirementReceipt : 0;
    if (p.phase != Impl::Phase::Retiring && (p.current.count != 0 || p.pendingState == Impl::Pending::Submitted)) {
        retirement = p.nextSequence();
        if (retirement == 0 || !p.engine.unassign(p.deck, retirement, p.intended.generation)) return false;
    }
    p.token.fetch_add(1, std::memory_order_acq_rel); // revoke before accepting late completion
    p.intended = std::move(next);
    p.unloading = false;
    p.extent = p.acknowledgedExtent = 0;
    p.rate = 0;
    p.seekReceipt = 0;
    p.retirementReceipt = retirement;
    p.controlStats.error = 0;
    p.controlStats.ready = false;
    p.controlStats.preparing = true;
    p.phase = Impl::Phase::Retiring;
    // No wait, join, decoder close/open or file access. pump consumes the old
    // structural receipt AND concrete worker reply before scheduling reopen.
    return true;
}
bool WorkerDeck::replaceReader(std::shared_ptr<const PcmReaderFactory> factory, uint64_t identity, uint64_t generation, uint64_t ms, double speed, bool progressive) {
    if(!factory || (progressive && (ms != 0 || speed != 1)))return false;
    if(!replace("/original-descriptor",identity,generation,ms,speed))return false;
    impl_->intended.path.clear(); impl_->intended.factory=std::move(factory);
    impl_->intended.progressive=progressive;
    return true;
}
void WorkerDeck::fenceSeek() {
    auto& p=*impl_;
    if(p.pendingState==Impl::Pending::Filling)p.token.fetch_add(1,std::memory_order_acq_rel);
    else if(p.pendingState==Impl::Pending::Ready){p.discardUnborrowed(p.pending);p.pendingState=Impl::Pending::None;}
}
bool WorkerDeck::setSpeed(double speed) {
    auto& p = *impl_;
    if (p.intended.progressive || !std::isfinite(speed) || speed < transport::minListeningSpeed || speed > transport::maxListeningSpeed ||
        p.unloading || p.phase == Impl::Phase::Retiring || p.phase == Impl::Phase::Failed || p.phase == Impl::Phase::Empty) return false;
    if (speed == p.intended.speed) return true;
    p.intended.speed = speed;
    // Before Live the first window is still being prepared; Live pump refills
    // whenever intent differs from the submitted rate. While Live, revoke an
    // obsolete-speed fill or unpublished ready window (never a submitted one).
    if (p.phase == Impl::Phase::Live) {
        if (p.pendingState == Impl::Pending::Filling) p.token.fetch_add(1, std::memory_order_acq_rel);
        else if (p.pendingState == Impl::Pending::Ready) { p.discardUnborrowed(p.pending); p.pendingState = Impl::Pending::None; }
    }
    return true;
}
double WorkerDeck::speed() const noexcept { return impl_->intended.speed; }
double WorkerDeck::appliedSpeed() const noexcept { return impl_->submittedSpeed; }
bool WorkerDeck::speedSettled(double speed, uint64_t completedStructural) const noexcept {
    const auto& p = *impl_;
    // setSpeed fences obsolete unpublished work, but cannot retract a rate
    // already submitted to the FIFO. Wait for the last rate-bearing window.
    return p.submittedSpeed == speed && p.submittedRateReceipt != 0 && completedStructural >= p.submittedRateReceipt;
}
bool WorkerDeck::retire() {
    auto& p = *impl_;
    uint64_t receipt = p.phase == Impl::Phase::Retiring ? p.retirementReceipt : 0;
    if (p.phase != Impl::Phase::Retiring &&
        (p.current.count != 0 || p.pendingState == Impl::Pending::Submitted)) {
        receipt = p.nextSequence();
        if (receipt == 0 || !p.engine.unassign(p.deck, receipt, p.intended.generation)) return false;
    }
    p.token.fetch_add(1, std::memory_order_acq_rel);
    p.retirementReceipt = receipt;
    p.unloading = true;
    p.controlStats.ready = false;
    p.controlStats.preparing = true;
    p.phase = Impl::Phase::Retiring;
    return true;
}
bool WorkerDeck::retired() const noexcept {
    return impl_->unloading && (!impl_->intended.progressive || !impl_->outstanding) && impl_->engine.completedStructuralSequence() >= impl_->retirementReceipt;
}
uint32_t WorkerDeck::sourceRate() const noexcept { return impl_->rate; }
uint64_t WorkerDeck::generation() const noexcept { return impl_->intended.generation; }
uint64_t WorkerDeck::identity() const noexcept { return impl_->intended.identity; }
uint64_t WorkerDeck::sourceFrames() const noexcept { return impl_->extent; }
uint64_t WorkerDeck::initialSeekSequence() const noexcept { return impl_->seekReceipt; }
bool WorkerDeck::ready(const transport::Snapshot& snapshot) const noexcept {
    const auto& p=*impl_;const auto& d=snapshot.decks[p.deck];
    if(!p.controlStats.ready || p.controlStats.error || p.unloading ||
       d.generation!=p.intended.generation || d.identity!=p.intended.identity ||
       !std::isfinite(d.sourceFrame) || d.sourceFrame<0)return false;
    const bool acknowledged=p.pendingState==Impl::Pending::Submitted && p.engine.completedStructuralSequence()>=p.pendingReceipt;
    const auto& bank=acknowledged ? p.pending : p.current;
    const auto end=acknowledged ? p.extent : p.acknowledgedExtent;
    if(end && d.sourceFrame>=static_cast<double>(end))return true;
    const auto first=static_cast<uint64_t>(d.sourceFrame),second=end?std::min(first+1,end-1):first+1;
    const auto covered=[&](uint64_t f){for(uint32_t i=0;i<bank.count;++i)if(f>=bank.first[i] && f-bank.first[i]<bank.frames[i])return true;return false;};
    return covered(first)&&covered(second);
}
WorkerStats WorkerDeck::stats() const noexcept {
    auto result = impl_->controlStats;
    result.decodedFrames = impl_->decodedFrames.load(std::memory_order_acquire);
    result.decodeCalls = impl_->decodeCalls.load(std::memory_order_acquire);
    result.openDecoders = impl_->openDecoders.load(std::memory_order_acquire);
    result.fillsInFlight = impl_->fillsInFlight.load(std::memory_order_acquire);
    return result;
}
} // namespace soundq::nativeengine
