// Included by mixer_transport.cpp. Offline signed stereo only, no MIDI or device.
extern "C" void sq_ffi_test_hold_file_source_read(unsigned, uint64_t, uint64_t);
extern "C" unsigned sq_ffi_test_entered_file_read();

void music_jumps(const std::array<std::string, 2> &paths) {
  using Clock = std::chrono::steady_clock;
  constexpr unsigned n = 128;
  std::array<std::vector<int16_t>, 2> pcm;
  // Two independent arpeggios, bass pulses and a decaying kick. Keep the
  // unclipped source integers as the oracle, not a second mixer invocation.
  auto generate = [&](unsigned frames) {
    for (auto slot : {a, b}) {
      wav(paths[slot], slot, rate, false, frames);
      auto *file = fopen(paths[slot].c_str(), "rb+");
      assert(file && fseek(file, 44, SEEK_SET) == 0);
      auto &v = pcm[slot];
      v.resize(frames * 2);
      constexpr int notes[] = {0, 3, 7, 10, 12, 7, 3, 5};
      const unsigned beat = slot == a ? 24000 : 22500;
      for (unsigned i = 0; i < frames; ++i) {
        const double t = double(i % beat) / rate, u = double(i % (beat / 2)) / rate;
        const double root = slot == a ? 110 : 146.83;
        const double pitch = root * std::exp2(notes[(2 * i / beat) % 8] / 12.);
        for (unsigned ch = 0; ch < 2; ++ch) {
          const double value = 3900 * std::exp(-16*t) * std::sin(tau * (80-40*t) * t)
              + 1800 * std::sin(tau * root * t) * std::exp(-4*t)
              + 4500 * std::sin(tau * (2+ch) * pitch * u) * std::exp(-8*u);
          v[2*i+ch] = static_cast<int16_t>(std::lround(value));
        }
      }
      assert(fwrite(v.data(), 2, v.size(), file) == v.size());
      assert(fclose(file) == 0);
    }
  };
  auto load = [&](Fixture &f) {
    f.start();
    for (auto slot : {a, b}) {
      f.stage(slot);
      f.commit(slot);
      assert(sq_ffi_test_callback(1) == 0);
      assert(f.poll().slots[slot].file.phase == SQ_TRANSPORT_FILE_READY);
    }
  };
  auto intent = [](Fixture &f, unsigned slot, unsigned op) {
    const auto t = f.poll().slots[slot].transport;
    sq_transport_play_pause_command_v1 c{f.epoch, ids[slot], f.generations[slot], t.traversal_revision, op, slot};
    uint64_t seq = 0;
    assert(sq_transport_play_pause_submit_v1(f.host, owner, &c, &seq) == SQ_TRANSPORT_OK && seq == ++f.last);
    f.playing[slot] = op == SQ_TRANSPORT_PLAY;
  };
  auto check = [&](Fixture &f) {
    for (unsigned j = 0; j < n; ++j) {
      for (unsigned ch = 0; ch < 2; ++ch) {
        double expected = 0;
        for (auto slot : {a, b}) if (f.playing[slot]) {
          const auto i = static_cast<unsigned>(f.cursors[slot]);
          assert(i < f.length);
          const auto x = pcm[slot][2*i+ch];
          const auto y = pcm[slot][2*std::min(i+1, f.length-1)+ch];
          expected += (x + (y-x)*(f.cursors[slot]-i)) / 32768.;
        }
        Fixture::exact(sq_ffi_test_sample(2*j+ch), expected);
      }
      for (auto slot : {a, b}) if (f.playing[slot]) ++f.cursors[slot];
    }
    const auto state = f.poll();
    for (auto slot : {a, b}) {
      const auto &deck = state.slots[slot];
      const auto &t = deck.transport;
      assert(t.source_id == ids[slot] && t.generation == f.generations[slot]);
      assert(t.source_frame == f.cursors[slot] && !deck.file.missing_pcm_frames);
      assert(t.playing == (f.playing[slot] && f.cursors[slot] < f.length));
      assert(!t.device_result && !t.native_error && !deck.file.decoder_status);
    }
  };
  auto render = [&](Fixture &f) { assert(sq_ffi_test_callback(n) == 0); check(f); };
  // Native end event and explicit successor command, not Queue policy or UI.
  generate(rate);
  {
    Fixture f(paths);
    f.length = rate;
    load(f);
    intent(f, a, SQ_TRANSPORT_PLAY);
    for (unsigned i = 0; i < rate; i += n) render(f);
    const auto t = f.poll().slots[a].transport;
    assert(t.natural_end_count == 1 && t.natural_end_source_id == ids[a] &&
        t.natural_end_generation == f.generations[a] && t.natural_end_output_stream_epoch == f.epoch &&
        t.natural_end_traversal_revision == t.traversal_revision);
    f.playing[a] = false;
    intent(f, b, SQ_TRANSPORT_PLAY);
    for (unsigned i = 0; i < 32; ++i) render(f);
    printf("stereo A EOF %.0f -> explicit B %.0f exact\n", t.source_frame, f.cursors[b]);
  }
  generate(8*rate);
  for (auto slot : {a, b}) {
    Fixture f(paths);
    f.length = 8*rate;
    load(f);
    for (auto s : {a, b}) { intent(f, s, SQ_TRANSPORT_PLAY); render(f); }
    auto receipt = [&] {
      sq_transport_hotcue_receipt_v1 out{};
      assert(sq_transport_hotcue_read_v1(f.host, owner, slot, &out) == SQ_TRANSPORT_OK);
      return out;
    };
    for (unsigned trial = 0; trial < 4; ++trial) {
      if (trial == 3) { intent(f, slot, SQ_TRANSPORT_PAUSE); render(f); }
      const double target = trial == 2 ? 23999.75 : 239999.25;
      auto before = f.poll();
      if (before.slots[slot].transport.accepted_structural_sequence >
          before.slots[slot].transport.completed_structural_sequence) {
        render(f);
        before = f.poll();
      }
      const auto &t = before.slots[slot].transport;
      const auto peer = slot == a ? b : a;
      const sq_transport_hotcue_command_v1 c{f.epoch, ids[slot], f.generations[slot], t.traversal_revision, target, slot, 0};
      uint64_t seq = UINT64_MAX;
      assert(sq_transport_hotcue_submit_v1(f.host, owner, &c, &seq) == SQ_TRANSPORT_HOTCUE_TARGET_UNAVAILABLE && !seq);
      auto window = [&](unsigned action) {
        seq = UINT64_MAX;
        const auto status = sq_transport_hotcue_window_v1(f.host, owner, &c, trial+1, action, &seq);
        assert((seq != 0) == (action == SQ_TRANSPORT_HOTCUE_COMMIT && status == SQ_TRANSPORT_OK));
        return status;
      };
      const auto stop = Clock::now() + std::chrono::seconds(2);
      if (!trial) {
        sq_ffi_test_hold_file_source_read(2, ids[slot], f.generations[slot]);
        assert(window(SQ_TRANSPORT_HOTCUE_PREPARE) == SQ_TRANSPORT_BUSY);
        while (sq_ffi_test_entered_file_read() != 2) { assert(Clock::now() < stop); std::this_thread::yield(); }
        for (unsigned i = 0; i < 8; ++i) render(f);
        assert(window(SQ_TRANSPORT_HOTCUE_COMMIT) == SQ_TRANSPORT_BUSY);
        assert(window(SQ_TRANSPORT_HOTCUE_CANCEL) == SQ_TRANSPORT_OK);
        sq_ffi_test_hold_file_source_read(0, 0, 0);
        assert(window(SQ_TRANSPORT_HOTCUE_COMMIT) == SQ_TRANSPORT_BAD_STATE);
        render(f);
        assert(!receipt().sequence && f.poll().slots[slot].transport.traversal_revision == t.traversal_revision);
        printf("slot %u delayed read: busy, cancelled, stale commit refused; both continued\n", slot);
        continue;
      }
      while (window(SQ_TRANSPORT_HOTCUE_PREPARE) == SQ_TRANSPORT_BUSY) {
        assert(Clock::now() < stop);
        // Crossing a page boundary can queue an ordinary covering-window
        // publication. The decoder cannot progress by PREPARE retries alone.
        const auto state = f.poll().slots[slot].transport;
        if (state.accepted_structural_sequence > state.completed_structural_sequence) {
          printf("drain refill %llu\n", (unsigned long long)state.accepted_structural_sequence);
          render(f);
        } else std::this_thread::yield();
      }
      assert(window(SQ_TRANSPORT_HOTCUE_PREPARE) == SQ_TRANSPORT_HOTCUE_PREPARED);
      const auto prepared = f.poll().slots[slot].file;
      render(f); // Private readiness alone must not move either voice.
      assert(f.poll().slots[slot].file.window_first_frame == prepared.window_first_frame);
      const auto prior = receipt().sequence;
      f.last = f.poll().slots[slot].transport.completed_structural_sequence;
      assert(window(SQ_TRANSPORT_HOTCUE_COMMIT) == SQ_TRANSPORT_OK && seq == ++f.last);
      assert(sq_ffi_test_hold_signed(n, 3) == 0); // published snapshot, ACK withheld
      const auto held = receipt();
      const auto pending = f.poll().slots[slot];
      sq_ffi_test_finish_block();
      assert(pending.transport.traversal_revision == seq && pending.transport.completed_structural_sequence < seq);
      assert(pending.file.window_first_frame == prepared.window_first_frame &&
          pending.file.window_end_frame == prepared.window_end_frame);
      assert(held.sequence == prior && held.completed_structural_sequence < seq);
      f.cursors[slot] = target;
      check(f);
      const auto done = receipt();
      assert(done.result == SQ_TRANSPORT_HOTCUE_APPLIED && done.sequence == seq && done.traversal_revision == seq);
      assert(done.command.slot == slot && done.command.source_id == ids[slot] && done.command.generation == c.generation &&
          done.command.output_stream_epoch == f.epoch && done.command.traversal_revision == c.traversal_revision &&
          done.command.target_frame == target && done.completed_structural_sequence >= seq);
      for (unsigned i = 0; i < 8; ++i) render(f);
      assert(f.poll().slots[peer].transport.traversal_revision == before.slots[peer].transport.traversal_revision);
      if (trial == 3) {
        assert(f.cursors[slot] == target);
        intent(f, slot, SQ_TRANSPORT_PLAY);
        render(f);
      }
      printf("slot %u target %.2f playing=%u held frontier %llu -> applied %llu peer %.2f exact\n", slot, target, t.playing,
          (unsigned long long)held.completed_structural_sequence, (unsigned long long)seq, f.cursors[peer]);
    }
  }
}
