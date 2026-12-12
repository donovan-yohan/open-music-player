// Included by the signed two-file mixer fixture. Only the hardware endpoint
// is substituted: calls below exercise the public signed producer and Render.
bool wet_return_case(const std::string &name) {
  constexpr std::array cases{"current", "fifo", "snapshot", "split", "cas", "selected", "fault_stereo", "fault_quad", "pfl_blend",
      "fault_late", "solo_peak", "pause_stereo", "pause_quad", "over_cap", "refill", "refill_split", "peer", "traversal", "epoch_split"};
  return std::find(cases.begin(), cases.end(), name) != cases.end();
}
void wet_return(const std::array<std::string, 2> &paths, const std::string &mode) {
  using namespace soundq::transport::mixer;
  constexpr uint32_t pull = 17, split = 31;
  constexpr int native_fault = -721;
  Dl_info image{};
  assert(dladdr(dlsym(RTLD_DEFAULT, "sq_transport_wet_enable_v1"), &image));
  printf("%s: loaded %s\n", mode.c_str(), image.dli_fname);
  fflush(stdout);
  const bool quad = mode != "solo_peak" && mode != "fault_stereo" && mode != "pause_stereo" && mode != "peer" && mode != "traversal";
  const auto member = [&](uint64_t frame, unsigned side, bool refill) {
    // Subtract an opposing member: solo peak exceeds unity, while raw fits.
    if (mode == "solo_peak") return side ? .375f : -1.25f;
    const int v = 300 + static_cast<int>((frame * (side ? 71 : 103) + (refill ? 19 : 0)) % 899);
    return (side ? -v : v) / 8192.f;
  };
  using Bank = std::array<std::vector<float>, 5>;
  const auto bank = [&](uint32_t first, uint32_t n, bool fresh) {
    Bank out;
    for (uint32_t i = first; i < first + n; ++i)
      for (unsigned ch = 0; ch < 2; ++ch)
        for (unsigned role = 0; role < out.size(); ++role)
          out[role].push_back(role ? 0.f : member(i, ch, fresh));
    return out;
  };
  // The original page, deliberately inadequate replacement, and distinct
  // successor remain alive until their exact ACKs; scope exit drains last.
  auto original = bank(0, 6000, false);
  auto one_tap = bank(1, 1, true);
  auto successor = bank(0, 6000, true);
  Fixture f(paths, rate, {1, 1}, quad, pull);
  f.setup();
  if (mode == "solo_peak") {
    f.control(b, SQ_TRANSPORT_PAUSE); f.playing[b] = false; f.render(1);
  }
  const auto control_rate = *ControlRate::fromHz(rate);
  std::array<DeckMixer, 2> raw{};
  DeckMixer tentative;
  std::array<bool, 2> cue{};
  unsigned gain_remaining = 0;
  double gain = 1;
  bool fresh = false;
  bool forked = false;
  uint64_t checked = 0;
  uint32_t blendFrames = 0;
  const char *phase = "prime";
  const auto check_pcm = [&](uint32_t frames, bool wet, uint32_t advanced, bool suppressed = false, uint64_t pending = 0) {
    unsigned distinguishing = 0;
    double peaks[3][2]{};
    std::array<float, 4> expected{};
    f.samples(advanced, [&](uint32_t i, unsigned ch, double va, double vb, float actual) {
      // Fixture::samples invokes both lanes before advancing either cursor.
      // Compute one state transition per stereo pair and save the right lane.
      if (ch == 0) {
        std::array<DeckTaps, 2> in{};
        for (uint32_t slot : {a, b}) {
          raw[slot].advance();
          if (f.playing[slot]) in[slot] = raw[slot].process(slot == a ? va : vb, tap(slot, f.cursors[slot], 1, f.length));
          else raw[slot].clearHistory();
        }
        DeckTaps alt = in[a];
        if (forked && f.playing[a]) {
          if (gain_remaining) gain = --gain_remaining ? gain - 1. / ramp : 0.;
          tentative.advance();
          const auto frame = static_cast<uint64_t>(f.cursors[a]);
          alt = tentative.process(va + (gain-1)*member(frame, 0, fresh),
              tap(a, f.cursors[a], 1, f.length) + (gain-1)*member(frame, 1, fresh));
        }
        const auto ra = in[a].main(), wa = alt.prefader, rb = in[b].main();
        const auto level = in[a].mainLevel; // wet uses the real raw ramp, not another fader
        distinguishing += float(ra.left + rb.left) != float(wa.left*level + rb.left);
        expected = {float(0. + (wet ? wa.left*level : ra.left) + rb.left),
                    float(0. + (wet ? wa.right*level : ra.right) + rb.right),
                    float((cue[a] ? (wet ? wa.left : in[a].prefader.left) : 0.) + (cue[b] ? in[b].prefader.left : 0.)),
                    float((cue[a] ? (wet ? wa.right : in[a].prefader.right) : 0.) + (cue[b] ? in[b].prefader.right : 0.))};
        if (blendFrames) {
          // Fold the selected strip history, not the louder of the two
          // candidates. Master peaks use the rounded stereo return only.
          const double buses[][2] = {{wet ? wa.left*level : ra.left, wet ? wa.right*level : ra.right},
                                     {rb.left, rb.right}, {expected[0], expected[1]}};
          for (unsigned bus = 0; bus < 3; ++bus)
            for (unsigned lane = 0; lane < 2; ++lane)
              peaks[bus][lane] = std::max(peaks[bus][lane], std::abs(buses[bus][lane]));
          const double share = std::min(blendFrames++, 128u) / 256.;
          for (unsigned channel = 0; channel < 2; ++channel)
            expected[channel+2] = float((1-share)*expected[channel+2] + share*expected[channel]);
        }
      }
      const auto eq = [&](unsigned lane, float observed) {
        const auto want = suppressed ? 0.f : expected[lane];
        if (std::memcmp(&want, &observed, sizeof(want))) {
          fprintf(stderr, "%s/%s: frame %u lane %u expected %a got %a\n", mode.c_str(), phase, i, lane,
                  double(want), double(observed));
          std::exit(86);
        }
        ++checked;
      };
      eq(ch, actual);
      if (quad) eq(ch + 2, sq_ffi_test_raw_sample(4*i + ch + 2));
    });
    if (blendFrames) {
      sq_transport_meters_v1 m{};
      assert(sq_transport_read_meters_v1(f.host, owner, &m) == SQ_TRANSPORT_OK);
      assert(m.output_stream_epoch == f.epoch && m.rendered_frames == f.rendered && m.structural_sequence == f.last);
      unsigned bus = 0;
      for (const auto &peak : {m.a, m.b, m.master}) {
        assert(peak.left == peaks[bus][0] && peak.right == peaks[bus][1] && !peak.clip_mask);
        ++bus;
      }
    }
    if (wet) assert(distinguishing);
    for (uint32_t i = advanced; i < frames; ++i)
      for (unsigned lane = 0; lane < f.width; ++lane) {
        Fixture::exact(sq_ffi_test_raw_sample(f.width*i + lane), 0);
        ++checked;
      }
    const auto s = f.poll();
    if (!pending) f.check_clocks();
    for (auto slot : {a, b}) {
      const auto &state = s.slots[slot];
      assert(!state.file.missing_pcm_frames);
      if (pending) {
        const auto &d = state.transport;
        assert(d.output_stream_epoch == f.epoch && d.rendered_frames == f.rendered && d.source_frame == f.cursors[slot]);
        assert(d.accepted_structural_sequence == pending && d.completed_structural_sequence + 1 == pending);
      }
    }
  };
  const auto step = [&](uint32_t n, bool wet = false) { f.callback(n); check_pcm(n, wet, n); };
  const auto mixer = [&](uint32_t slot, uint32_t op, double value, bool wet = false) {
    const auto seq = f.submit(f.strip(op, slot, value));
    if (op == filter) {
      raw[slot].applyFilter(*control_rate.filter(value));
      if (slot == a && forked) tentative.applyFilter(*control_rate.filter(value));
    } else if (op == fader) raw[slot].applyFader(*control_rate.fader(value));
    else cue[slot] = value != 0;
    step(split, wet);
    f.outcome(seq);
  };
  if (quad && mode != "epoch_split") {
    mixer(a, fader, .5); mixer(b, fader, .25);
    mixer(a, filter, -.81); mixer(b, filter, .61);
    mixer(b, pfl, 1);
    for (unsigned i = 0; i < 8; ++i) step(64);
  }
  const auto command = [&](uint32_t op, uint64_t binding = 0) {
    const auto key = wet_scope(f, binding).slots[a];
    return sq_transport_stem_command_v1{f.epoch, key.source, key.generation, key.assignment, key.traversal,
        binding, a, op, 0, 0, 0, 0, {}, 0};
  };
  const auto with_page = [&](sq_transport_stem_command_v1 c, const Bank &mem, uint32_t first = 0) {
    c.source_frames = extent; c.first_frame = first; c.frames = static_cast<uint32_t>(mem[0].size() / 2);
    for (unsigned i = 0; i < mem.size(); ++i) c.samples[i] = mem[i].data();
    return c;
  };
  const auto submit = [&](const sq_transport_stem_command_v1 &c, sq_transport_result want = SQ_TRANSPORT_OK) {
    uint64_t seq = UINT64_MAX;
    const auto got = sq_transport_stem_submit_v1(f.host, owner, &c, &seq);
    return f.admit(got, want, seq);
  };
  const auto result = [&](uint64_t seq, uint32_t want = SQ_TRANSPORT_MIXER_APPLIED,
                          sq_transport_result status = SQ_TRANSPORT_OK) {
    Receipt receipt{};
    assert(sq_transport_stem_read_v1(f.host, owner, seq, &receipt) == status);
    if (status == SQ_TRANSPORT_OK) {
      assert(receipt.sequence == seq && receipt.output_stream_epoch == f.epoch && receipt.result == want);
      assert(receipt.completed_structural_sequence >= seq && !receipt.reserved);
    } else assert(!receipt.sequence && !receipt.completed_structural_sequence && !receipt.result);
  };
  const auto selected = [&] { return sq_ffi_test_wet_selected_end(f.host); };
  const auto binding = submit(with_page(command(SQ_TRANSPORT_STEM_BIND), original));
  const auto unack = wet_scope(f, binding);
  assert(sq_ffi_test_hold_signed(pull, 3) == 0);
  enable(f, unack, SQ_TRANSPORT_BUSY);
  result(binding, 0, SQ_TRANSPORT_BUSY);
  assert(selected() == 0);
  sq_ffi_test_finish_block(); check_pcm(pull, false, pull);
  result(binding);
  // A gain applied to the staged page still cannot reach the output pre-arm.
  auto cut = command(SQ_TRANSPORT_STEM_GAIN, binding);
  cut.gain = 0;
  const auto gain_seq = submit(cut);
  phase = "staged_dry";
  step(split);
  result(gain_seq);
  assert(selected() == 0);
  auto bad = wet_scope(f, binding); ++bad.epoch; enable(f, bad, SQ_TRANSPORT_STALE_EPOCH);
  bad = wet_scope(f, binding); ++bad.slots[b].traversal; enable(f, bad, SQ_TRANSPORT_STALE_TRAVERSAL);
  const auto grant = enable(f, wet_scope(f, binding));
  forked = true; tentative = raw[a];
  gain_remaining = ramp - split;
  for (unsigned i = 0; i < split; ++i) gain -= 1. / ramp;
  phase = "wet_gain";
  if (mode == "pfl_blend") {
    const auto seq = f.blend(f.strip(SQ_TRANSPORT_MIXER_PFL_BLEND, a, .5));
    blendFrames = 1;
    step(split, true); f.outcome(seq);
  }
  for (unsigned i = 0; i < 8; ++i) step(64, true);
  if (quad && mode != "epoch_split") {
    phase = "wet_filter_retarget_and_raw_pfl";
    mixer(a, filter, .87, true);
    mixer(a, pfl, 1, true);
    for (unsigned i = 0; i < 8; ++i) step(64, true);
  }
  assert(selected() == f.rendered);
  auto last_wet = selected();
  const auto current = [&](uint64_t token) { return sq_transport_wet_current_v1(f.host, owner, f.epoch, token); };
  assert(current(grant) == SQ_TRANSPORT_OK);
  assert(sq_transport_wet_disable_v1(f.host, owner + 1, f.epoch, grant) == SQ_TRANSPORT_WRONG_OWNER);
  assert(sq_transport_wet_disable_v1(f.host, owner, f.epoch + 1, grant) == SQ_TRANSPORT_STALE_EPOCH);
  assert(sq_transport_wet_disable_v1(f.host, owner, f.epoch, grant + 1) == SQ_TRANSPORT_STALE_SOURCE);
  const auto disable = [&] { assert(sq_transport_wet_disable_v1(f.host, owner, f.epoch, grant) == SQ_TRANSPORT_OK); };
  phase = "held_return";
  if (mode == "solo_peak") {
    // A signed but paused B did not advance or participate in overlap.
    const auto peak = std::max(sq_ffi_test_sample(0), sq_ffi_test_sample(2));
    assert(peak > 1);
    sq_transport_meters_v1 meters{};
    assert(sq_transport_read_meters_v1(f.host, owner, &meters) == SQ_TRANSPORT_OK);
    assert(meters.a.left > 1 && meters.a.left == meters.master.left && !meters.b.left);
    assert(meters.a.clip_mask == 1 && meters.master.clip_mask == 1);
    printf("paused-peer selected solo sample %.9g\n", double(peak));
    // Now both nonzero summands really would overdrive the tentative bus:
    // return the exact, still in-range Original Mix and retire the grant.
    f.control(b, SQ_TRANSPORT_PLAY); f.playing[b] = true;
    step(split); step(split);
    assert(sq_transport_read_meters_v1(f.host, owner, &meters) == SQ_TRANSPORT_OK);
    assert(meters.a.left < .25 && meters.b.left > 0 && meters.master.left < .5);
  } else if (mode == "current") {
    assert(sq_transport_wet_current_v1(f.host, owner + 1, f.epoch, grant) == SQ_TRANSPORT_WRONG_OWNER);
    assert(sq_transport_wet_current_v1(f.host, owner, f.epoch + 1, grant) == SQ_TRANSPORT_STALE_EPOCH);
    assert(current(0) == SQ_TRANSPORT_INVALID && current(grant + 1) == SQ_TRANSPORT_STALE_SOURCE);
    // Select a real cut between the control query's two order loads, in both parity directions.
    for (unsigned i = 0; i < 2; ++i) {
      assert(sq_ffi_test_hold_signed(split, 7) == 0);
      assert(selected() == last_wet);
      sq_ffi_test_finish_during_wet_query();
      const auto status = current(grant);
      check_pcm(split, true, split);
      last_wet += split;
      assert(selected() == last_wet);
      assert(status == SQ_TRANSPORT_OK && "successful selection must not retire a live grant");
    }
    disable();
    step(split);
  } else if (mode == "over_cap") {
    step(2048, true);
    last_wet = selected();
    // Real rejection between the same two reads: one past the production alternate capacity.
    assert(sq_ffi_test_hold_signed(2049, 5) == 0);
    sq_ffi_test_finish_during_wet_query();
    assert(current(grant) == SQ_TRANSPORT_STALE_SOURCE);
    check_pcm(2049, false, 2049);
  } else if (mode == "epoch_split") {
    assert(sq_ffi_test_hold_signed(split, 1) == 0);
    sq_ffi_test_next_cue_epoch(f.epoch + 1); // captured first pull already loaded the real epoch
    sq_ffi_test_finish_block();
    check_pcm(split, false, split);
    step(split); // real epoch restored; old grant must never re-arm
  } else if (mode == "refill" || mode == "refill_split") {
    auto c = with_page(command(SQ_TRANSPORT_STEM_REFILL, binding), one_tap, uint32_t(f.cursors[a]));
    const auto refused = submit(c);
    step(split, true); result(refused, SQ_TRANSPORT_MIXER_REFUSED);
    one_tap = {};
    last_wet = selected();
    c = with_page(command(SQ_TRANSPORT_STEM_REFILL, binding), successor);
    if (mode == "refill") {
      const auto seq = submit(c);
      assert(sq_ffi_test_hold_signed(split, 3) == 0);
      result(seq, 0, SQ_TRANSPORT_BUSY);
      assert(selected() == last_wet);
      assert(sq_ffi_test_signed_after_ack() == 0);
      result(seq);
      assert(selected() == last_wet);
      original = {}; // exact replaced borrow ends at ACK, before handback
      sq_ffi_test_finish_block();
      fresh = true;
      check_pcm(split, true, split);
      step(split, true);
      last_wet = selected();
      disable(); step(split);
    } else {
      assert(sq_ffi_test_hold_signed(split, 1) == 0);
      const auto seq = submit(c);
      result(seq, 0, SQ_TRANSPORT_BUSY);
      assert(selected() == last_wet);
      sq_ffi_test_finish_block();
      check_pcm(split, false, split); result(seq);
      original = {};
      enable(f, wet_scope(f, binding), SQ_TRANSPORT_BAD_STATE);
      step(split);
    }
  } else if (mode == "peer") {
    uint64_t seq = UINT64_MAX;
    const auto status = sq_transport_detach_v2(f.host, owner, b, ids[b], f.generations[b], &seq);
    f.admit(status, SQ_TRANSPORT_OK, seq);
    f.playing[b] = false; f.cursors[b] = 0;
    step(split);
    f.wait(b, SQ_TRANSPORT_FILE_DRAINED);
    ++f.generations[b]; f.stage(b); f.ready(b); f.play(b);
    step(split);
    enable(f, wet_scope(f, binding), SQ_TRANSPORT_BAD_STATE);
  } else if (mode == "traversal") {
    f.control(a, SQ_TRANSPORT_PAUSE); f.playing[a] = false; step(1);
    auto stale = with_page(command(SQ_TRANSPORT_STEM_REFILL, binding), successor);
    f.control(a, SQ_TRANSPORT_SEEK_PAUSED, f.cursors[a]); step(1);
    submit(stale, SQ_TRANSPORT_STALE_TRAVERSAL);
    f.control(a, SQ_TRANSPORT_PLAY); f.playing[a] = true; step(split);
    enable(f, wet_scope(f, binding), SQ_TRANSPORT_BAD_STATE);
    const auto rebind = submit(with_page(command(SQ_TRANSPORT_STEM_BIND, binding), successor));
    step(split); result(rebind); original = {};
    cut = command(SQ_TRANSPORT_STEM_GAIN, rebind); cut.gain = 0;
    const auto new_grant = enable(f, wet_scope(f, rebind));
    assert(new_grant != grant && current(new_grant) == SQ_TRANSPORT_OK);
    assert(sq_transport_wet_disable_v1(f.host, owner, f.epoch, grant) == SQ_TRANSPORT_STALE_SOURCE);
    assert(submit(cut) != 0);
    fresh = true; tentative = raw[a]; gain = 1; gain_remaining = ramp;
    step(split, true);
    last_wet = selected();
  } else {
    const bool fault = mode == "fault_stereo" || mode == "fault_quad" || mode == "fault_late";
    const bool pause = mode == "pause_stereo" || mode == "pause_quad";
    const bool wins = mode == "selected" || mode == "fault_late";
    const unsigned stage = mode == "fifo" ? 1 : mode == "snapshot" ? 3 : mode == "split" ? 5 :
        wins ? 6 : pause ? 8 : 7;
    const auto n = mode == "fifo" ? pull : wins ? pull + 1 : split;
    const auto before = f.rendered;
    assert(sq_ffi_test_hold_signed(n, stage) == 0);
    assert(selected() == last_wet + (wins ? n : 0));
    if (stage >= 5 && !pause) {
      const auto now = f.poll().slots[a].transport;
      assert(now.rendered_frames == before + n && now.completed_structural_sequence == f.last);
    }
    uint64_t retire = 0;
    std::thread pausing;
    int pause_result = -1;
    if (fault) assert(sq_ffi_test_fail(SQ_DEVICE_DISCONNECTED, native_fault) == 0);
    else if (pause) {
      pausing = std::thread([&] { pause_result = sq_ffi_test_pause_signed(); });
      assert(sq_ffi_test_wait_signed_close_gate() == 0);
    } else {
      disable();
      if (mode == "fifo") {
        retire = submit(command(SQ_TRANSPORT_STEM_RETIRE, binding));
        result(retire, 0, SQ_TRANSPORT_BUSY);
      }
    }
    sq_ffi_test_finish_block();
    if (pause) { pausing.join(); assert(pause_result == SQ_DEVICE_OK); }
    if (wins) last_wet += n;
    const auto consumed = pause ? pull : n;
    check_pcm(n, wins, consumed, quad && (pause || (fault && !wins)), retire);
    assert(selected() == last_wet);
    if (retire) {
      assert(sq_ffi_test_hold_signed(pull, 3) == 0);
      result(retire, 0, SQ_TRANSPORT_BUSY);
      sq_ffi_test_finish_block(); check_pcm(pull, false, pull);
      result(retire); original = {};
    }
    if (fault) {
      const auto s = f.poll().slots[a].transport;
      assert(s.device_result == SQ_DEVICE_DISCONNECTED && s.native_error == native_fault);
    } else if (!pause) step(split);
  }
  assert(selected() == last_wet);
  assert(current(grant) == SQ_TRANSPORT_STALE_SOURCE);
  printf("%s: %llu exact return lanes, selected end %llu, both cursors %.1f/%.1f\n", mode.c_str(),
         static_cast<unsigned long long>(checked), static_cast<unsigned long long>(last_wet), f.cursors[a], f.cursors[b]);
}
