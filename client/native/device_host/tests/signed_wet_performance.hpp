// Optional argv fixture is a previously verified pair of canonical WAVs and
// five decoded role banks. Ordinary CTest synthesizes its own files instead.
extern "C" void sq_ffi_test_hold_file_source_read(unsigned, uint64_t, uint64_t);
extern "C" unsigned sq_ffi_test_entered_file_read();
void wet_performance(const std::string &tmp, const std::string &mode, const char *sealed) {
  constexpr uint32_t first = 8000, count = 16384;
  const uint32_t length = sealed ? 144000 : 9 * SQ_TRANSPORT_FILE_PAGE_FRAMES;
  const unsigned slot = mode.back() == 'A' ? a : b, peer = 1 - slot;
  std::string dir = tmp + "/wet-performance-XXXXXX";
  assert(mkdtemp(dir.data()));
  const std::string root = sealed ? sealed : dir;
  const std::array<std::string, 2> paths =
      sealed ? std::array<std::string, 2>{root + "/A/source.wav", root + "/B/source.wav"}
             : std::array<std::string, 2>{dir + "/a.wav", dir + "/b.wav"};
  std::array<std::vector<int16_t>, 2> raw;
  for (unsigned i : {a, b}) {
    if (!sealed)
      wav(paths[i], i, rate, false, length);
    auto *fp = fopen(paths[i].c_str(), "rb");
    assert(fp && fseek(fp, 44, SEEK_SET) == 0);
    raw[i].resize(2 * length);
    assert(fread(raw[i].data(), sizeof(int16_t), 2 * length, fp) == 2 * length && fgetc(fp) == EOF &&
           fclose(fp) == 0);
  }
  const std::array<const char *, 5> roles{"vocals", "melody", "bass", "kick", "perc"};
  using Bank = std::array<std::vector<float>, 5>;
  const auto loadBank = [&](unsigned origin) {
    Bank bank;
    for (unsigned i = 0; i < 5; ++i) {
      auto &v = bank[i];
      v.resize(2 * count);
      if (sealed) {
        const auto path = root + "/oracle/" + mode.back() + "/" + roles[i] + ".f32";
        auto *fp = fopen(path.c_str(), "rb");
        assert(fp && fseek(fp, 8 * origin, SEEK_SET) == 0);
        assert(fread(v.data(), sizeof(float), v.size(), fp) == v.size() && fclose(fp) == 0);
      } else
        for (unsigned j = 0; j < v.size(); ++j)
          v[j] = float(3 + i + (j % 113)) / 4096.f;
    }
    return bank;
  };
  const auto bank = loadBank(first);
  constexpr unsigned far = 120000;
  const auto farBank = mode.rfind("stem_range_", 0) == 0 ? loadBank(far) : Bank{};
  Fixture f(paths, rate, {1, 1}, true, 256);
  f.length = length;
  f.start();
  for (unsigned i : {a, b}) {
    f.stage(i);
    f.commit(i);
    f.callback(1);
    f.control(i, SQ_TRANSPORT_SEEK_PAUSED, 12000);
    f.callback(1);
    f.control(i, SQ_TRANSPORT_PLAY);
    f.callback(1);
  }
  const auto pfl_seq = f.submit(f.strip(pfl, slot, 1));
  f.callback(1);
  f.outcome(pfl_seq);
  const auto state = [&] { return f.poll().slots[slot]; };
  uint64_t binding = 0;
  const auto scope = [&] { return wet_scope(f, slot == a ? binding : 0, slot == b ? binding : 0); };
  const auto stem = [&](uint32_t op, bool distant = false) {
    const auto key = scope().slots[slot];
    sq_transport_stem_command_v1 c{
        f.epoch, key.source, key.generation, key.assignment, key.traversal, binding, slot, op, 0, 0, 0, 0,
        {},      0};
    if (op == SQ_TRANSPORT_STEM_BIND) {
      c.source_frames = length;
      c.first_frame = distant ? far : first;
      c.frames = count;
      for (unsigned i = 0; i < bank.size(); ++i)
        c.samples[i] = (distant ? farBank : bank)[i].data();
    }
    if (op == SQ_TRANSPORT_STEM_GAIN)
      c.channel = 2;
    uint64_t seq = 0;
    assert(sq_transport_stem_submit_v1(f.host, owner, &c, &seq) == SQ_TRANSPORT_OK && seq == ++f.last);
    Receipt r{};
    assert(sq_transport_stem_read_v1(f.host, owner, seq, &r) == SQ_TRANSPORT_BUSY);
    f.callback(1);
    assert(sq_transport_stem_read_v1(f.host, owner, seq, &r) == SQ_TRANSPORT_OK && r.sequence == seq &&
           r.completed_structural_sequence == seq && r.result == SQ_TRANSPORT_MIXER_APPLIED);
    if (op == SQ_TRANSPORT_STEM_BIND)
      binding = seq;
  };
  stem(SQ_TRANSPORT_STEM_BIND);
  const auto grant = enable(f, scope());
  stem(SQ_TRANSPORT_STEM_GAIN);
  f.callback(240);
  f.callback(240);
  // Check returned master and PFL independently of the grant/selection flags.
  const auto samples = [&](unsigned n, double pos, double other, double speed, bool cut, double lo = -1,
                           double hi = -1) {
    bool distinguished[2]{};
    for (unsigned j = 0; j < n; ++j) {
      for (unsigned ch = 0; ch < 2; ++ch) {
        const auto index = static_cast<unsigned>(pos);
        const double frac = pos - index;
        double v =
            speed == 0
                ? 0.
                : (raw[slot][2 * index + ch] * (1 - frac) + raw[slot][2 * (index + 1) + ch] * frac) / 32768.;
        if (cut) {
          assert(index >= first && index < first + count && frac == 0);
          const auto delta = bank[2][2 * (index - first) + ch];
          distinguished[ch] |= std::abs(delta) > 1e-8;
          v -= delta;
        }
        Fixture::exact(sq_ffi_test_raw_sample(4 * j + ch),
                       v + raw[peer][2 * static_cast<unsigned>(other) + ch] / 32768.);
        Fixture::exact(sq_ffi_test_raw_sample(4 * j + ch + 2), v);
      }
      pos += speed;
      other += 1;
      if (hi >= 0 && pos >= hi)
        pos = lo + std::fmod(pos - hi, hi - lo);
    }
    assert(!cut || (distinguished[0] && distinguished[1]));
    const auto s = f.poll();
    assert(s.slots[slot].transport.source_frame == pos && s.slots[peer].transport.source_frame == other);
    for (auto i : {a, b})
      assert(s.slots[i].file.missing_pcm_frames == 0);
  };
  const auto step = [&](unsigned n, bool wet) {
    const auto s = f.poll();
    f.callback(n);
    samples(n, s.slots[slot].transport.source_frame, s.slots[peer].transport.source_frame, 1, wet);
  };
  step(97, true);
  const auto selected = sq_ffi_test_wet_selected_end(f.host);
  assert(selected);
  const auto stale = [&] {
    assert(sq_transport_wet_current_v1(f.host, owner, f.epoch, grant) == SQ_TRANSPORT_STALE_SOURCE &&
           sq_ffi_test_wet_selected_end(f.host) == selected);
  };
  const auto peer_pos = [&] { return f.poll().slots[peer].transport.source_frame; };
  if (mode.rfind("stem_top_", 0) == 0) {
    const auto s = f.poll();
    double pos = s.slots[slot].transport.source_frame;
    double other = s.slots[peer].transport.source_frame;
    sq_transport_command_v1 grab{ids[slot], f.generations[slot], 1, 1, 0, 0, SQ_TRANSPORT_TOP_BEGIN, 0};
    uint64_t seq = 0;
    assert(sq_transport_control_v2(f.host, owner, slot, &grab, &seq) == SQ_TRANSPORT_OK && seq == ++f.last);
    f.callback(128);
    for (unsigned i = 0; i < 128; ++i) {
      const double speed = 1. - double(i + 1) / 128.;
      const auto ix = static_cast<unsigned>(pos);
      const double frac = pos - ix;
      for (unsigned ch = 0; ch < 2; ++ch) {
        const double v =
            speed == 0 ? 0.
                       : (raw[slot][2 * ix + ch] * (1 - frac) + raw[slot][2 * (ix + 1) + ch] * frac) / 32768.;
        Fixture::exact(sq_ffi_test_raw_sample(4 * i + ch),
                       v * speed + raw[peer][2 * static_cast<unsigned>(other) + ch] / 32768.);
        Fixture::exact(sq_ffi_test_raw_sample(4 * i + ch + 2), v);
      }
      pos += speed;
      other += 1;
    }
    const auto after = f.poll();
    assert(after.slots[slot].transport.source_frame == pos &&
           after.slots[peer].transport.source_frame == other &&
           after.slots[slot].transport.top_gesture == 1 &&
           after.slots[slot].transport.traversal_revision == seq);
    stale();
  } else if (mode.rfind("stem_rim_", 0) == 0) {
    const auto s = f.poll();
    sq_transport_command_v1 c{ids[slot], f.generations[slot], 1, 1, 0, 1.25, SQ_TRANSPORT_RIM_STEP, 0};
    uint64_t seq = 0;
    assert(sq_transport_control_v2(f.host, owner, slot, &c, &seq) == SQ_TRANSPORT_OK && seq == ++f.last);
    f.callback(97);
    samples(97, s.slots[slot].transport.source_frame, s.slots[peer].transport.source_frame, 1.25, false);
    stale();
    assert(state().transport.rim_gesture == 1 && state().transport.completed_structural_sequence == seq);
  } else if (mode.rfind("stem_cue_", 0) == 0) {
    const auto press = [&](bool audition) {
      auto t = state().transport;
      sq_transport_hotcue_command_v1 c{f.epoch, ids[slot], f.generations[slot],   t.traversal_revision,
                                       12100,   slot,      SQ_TRANSPORT_CUE_PRESS};
      const double other = peer_pos();
      uint64_t seq = 0;
      assert(sq_transport_cue_submit_v2(f.host, owner, &c, &seq) == SQ_TRANSPORT_OK && seq == ++f.last);
      f.callback(97);
      samples(97, c.target_frame, other, 1, false);
      sq_transport_hotcue_receipt_v1 r{};
      assert(sq_transport_cue_read_v1(f.host, owner, slot, &r) == SQ_TRANSPORT_OK && r.sequence == seq &&
             r.traversal_revision == seq && r.result == SQ_TRANSPORT_HOTCUE_APPLIED &&
             r.reserved == unsigned(audition));
      return c;
    };
    press(false);
    stale();
    f.control(slot, SQ_TRANSPORT_PAUSE);
    f.callback(1);
    auto held = press(true);
    held.traversal_revision = state().transport.traversal_revision;
    stem(SQ_TRANSPORT_STEM_BIND); // fresh, covered, but only auditioning
    const auto held_scope = scope();
    uint64_t denied = 99;
    const auto arm = sq_transport_wet_enable_v1(f.host, owner, &held_scope, &denied);
    if (arm != SQ_TRANSPORT_BAD_STATE || denied)
      fprintf(stderr, "held CUE wet arm: result=%u token=%llu\n", arm,
              static_cast<unsigned long long>(denied));
    assert(arm == SQ_TRANSPORT_BAD_STATE && denied == 0);
    sq_transport_command_v1 grab{ids[slot], f.generations[slot], 1, 1, 0, 0, SQ_TRANSPORT_TOP_BEGIN, 0};
    uint64_t seq = 99;
    assert(sq_transport_control_v2(f.host, owner, slot, &grab, &seq) == SQ_TRANSPORT_JOG_CUE_CONFLICT &&
           !seq);
    held.reserved = SQ_TRANSPORT_CUE_RELEASE;
    const auto other = peer_pos();
    assert(sq_transport_cue_submit_v2(f.host, owner, &held, &seq) == SQ_TRANSPORT_OK && seq == ++f.last);
    f.callback(17);
    samples(17, held.target_frame, other, 0, false);
    sq_transport_hotcue_receipt_v1 r{};
    assert(sq_transport_cue_read_v1(f.host, owner, slot, &r) == SQ_TRANSPORT_OK && r.sequence == seq &&
           r.result == SQ_TRANSPORT_HOTCUE_APPLIED && !state().transport.playing);
  } else {
    auto s = state();
    sq_transport_loop_command_v1 c{
        f.epoch, ids[slot], f.generations[slot], s.transport.traversal_revision, SQ_TRANSPORT_LOOP_RANGE,
        slot};
    uint64_t seq = 99;
    const auto submit = [&](double lo, double hi) {
      return sq_transport_loop_range_submit_v1(f.host, owner, &c, lo, hi, &seq);
    };
    if (!sealed)
      assert(submit(0, length) == SQ_TRANSPORT_LOOP_RANGE_UNAVAILABLE && !seq); // exceeds the PCM pool
    assert(submit(0, length + 1) == SQ_TRANSPORT_LOOP_RANGE_UNAVAILABLE && !seq);
    constexpr double lo = far, hi = lo + 31;
    assert(s.file.window_end_frame < lo);
    sq_ffi_test_hold_file_source_read(2, ids[slot], f.generations[slot]);
    assert(submit(lo, hi) == SQ_TRANSPORT_BUSY && !seq);
    const auto wait = [](auto fn) {
      const auto end = std::chrono::steady_clock::now() + std::chrono::seconds(3);
      while (!fn()) {
        assert(std::chrono::steady_clock::now() < end);
        std::this_thread::sleep_for(std::chrono::milliseconds(1));
      }
    };
    wait([] { return sq_ffi_test_entered_file_read() == 2; });
    step(97, true);
    const auto before = sq_ffi_test_wet_selected_end(f.host);
    assert(before > selected && state().transport.accepted_structural_sequence == f.last);
    sq_ffi_test_hold_file_source_read(0, 0, 0);
    wait([&] {
      auto got = submit(lo, hi);
      if (got == SQ_TRANSPORT_OK)
        return true;
      assert(got == SQ_TRANSPORT_BUSY && !seq);
      return false;
    });
    assert(seq == ++f.last);
    const auto other = peer_pos();
    assert(sq_ffi_test_hold_signed(97, 3) == 0);
    auto held = state();
    assert(held.transport.traversal_revision == seq && held.transport.completed_structural_sequence < seq &&
           held.file.window_first_frame == s.file.window_first_frame &&
           held.file.window_end_frame == s.file.window_end_frame);
    sq_transport_loop_receipt_v1 r{};
    assert(sq_transport_loop_read_v1(f.host, owner, slot, &r) == SQ_TRANSPORT_OK && !r.sequence);
    sq_ffi_test_finish_block();
    samples(97, lo, other, 1, false, lo, hi);
    assert(sq_transport_loop_read_v1(f.host, owner, slot, &r) == SQ_TRANSPORT_OK && r.sequence == seq &&
           r.traversal_revision == seq && r.result == SQ_TRANSPORT_LOOP_APPLIED && r.loop_in_frame == lo &&
           r.loop_out_frame == hi);
    assert(sq_transport_wet_current_v1(f.host, owner, f.epoch, grant) == SQ_TRANSPORT_STALE_SOURCE &&
           sq_ffi_test_wet_selected_end(f.host) == before);
    stem(SQ_TRANSPORT_STEM_BIND, true); // even fresh and fully covered, a loop is not straight playback
    enable(f, scope(), SQ_TRANSPORT_BAD_STATE);
  }
  assert(sq_transport_close(&f.host, owner) == SQ_TRANSPORT_OK && !f.host);
  if (!sealed)
    for (const auto &p : paths)
      assert(unlink(p.c_str()) == 0);
  assert(rmdir(dir.c_str()) == 0);
  printf("PASS %s: %s source, stereo master and PFL, exact callback frontiers\n", mode.c_str(),
         sealed ? "sealed" : "synthetic");
}
