// Same device and four published C entry points as the whole-return fixture.
// Distinct, reproducible member PCM is generated independently of raw WAVs.
bool wet_taper_case(const std::string &name) {
  constexpr std::array modes{"resume", "peer_edge", "extension", "withdraw", "fault", "split", "seek", "peer"};
  return std::find(modes.begin(), modes.end(), name) != modes.end();
}
void wet_taper(const std::array<std::string, 2> &paths, const std::string &mode) {
  using namespace soundq::transport::mixer;
  constexpr uint32_t pull = 17, quantum = 31, a_end = 2900, next_end = 7700;
  const uint32_t b_end = mode == "peer_edge" ? 3600 : 8600;
  constexpr std::array<double,5> gains{0., .25, .5, .75, .125};
  const auto member = [](unsigned slot, unsigned role, uint32_t i, unsigned ch, bool fresh) {
    const auto n = int((i * (71 + role * 12 + 4 * ch) + 37 * role + (fresh ? 111 : 0) + slot * 23) % 983);
    return (ch ? -(41 + n) : 77 + n) / 65536.f;
  };
  using Bank = std::array<std::vector<float>,5>;
  const auto bank = [&](unsigned slot, uint32_t first, uint32_t end, bool fresh = false) {
    Bank out;
    for (unsigned r = 0; r < out.size(); ++r) for (uint32_t i = first; i < end; ++i)
      for (unsigned ch : {0u,1u}) out[r].push_back(member(slot,r,i,ch,fresh));
    return out;
  };
  auto old = bank(a, 0, a_end), replacement = bank(a, 0, next_end, true);
  auto peer = bank(b, 0, b_end), replacement_peer = bank(b, 0, b_end, true);
  Played played;
  Fixture f(paths, rate, {1,1}, true, pull, &played);
  f.start();
  for (auto slot : {a,b}) { f.stage(slot); f.ready(slot); }
  for (auto slot : {a,b}) {
    f.cursors[slot] = slot == a ? 700.5 : 1700.25;
    f.control(slot, SQ_TRANSPORT_SEEK_PAUSED, f.cursors[slot]); f.render(1);
  }
  for (auto slot : {a,b}) {
    f.play(slot);
    const auto d = f.poll().slots[slot];
    assert(played.expect(slot, f.generations[slot], d.file.assignment_sequence, d.transport.traversal_revision,
                         f.last, f.rendered-1));
  }
  played.empty();
  using U = uint32_t;
  std::array<DeckMixer,2> raw{}, alt{};
  std::array<bool,2> cue{};
  std::array<U,2> end{a_end,b_end}, weight{ramp,ramp};
  std::array<bool,2> fresh{};
  auto credits = uint64_t{0}, history = uint64_t{0};
  const char *phase = "priming";
  const auto selected = [&] { return sq_ffi_test_wet_selected_end(f.host); };
  const auto check = [&](U n, bool use_alt, bool suppress = false) {
    std::array<float,4> expected{};
    const auto start = f.rendered;
    for (auto slot : {a,b}) assert(!f.poll().slots[slot].file.missing_pcm_frames);
    U changed = 0;
    f.samples(n, [&](U i, unsigned ch, double va, double vb, float actual) {
      if (!ch) {
        std::array<Stereo,2> in{{{va, tap(a,f.cursors[a],1,f.length)}, {vb,tap(b,f.cursors[b],1,f.length)}}};
        std::array<DeckTaps,2> dry{};
        std::array<U,2> index{U(f.cursors[a]),U(f.cursors[b])};
        const bool covered = use_alt && index[a]+1 < end[a] && index[b]+1 < end[b];
        for (auto slot : {a,b}) {
          raw[slot].advance();
          if (f.playing[slot]) dry[slot] = raw[slot].process(in[slot].left,in[slot].right);
          else raw[slot].clearHistory();
        }
        const auto am = dry[a].main(), bm = dry[b].main();
        double l = 0. + am.left + bm.left, r = 0. + am.right + bm.right;
        std::array<Stereo,2> mixed{dry[a].prefader, dry[b].prefader};
        if (covered) {
          for (auto slot : {a,b}) {
            const auto x = index[slot];
            const auto t = f.cursors[slot] - x;
            weight[slot] = std::min({ramp, weight[slot]+1, end[a]-1-index[a], end[b]-1-index[b]});
            for (U role = 0; role < gains.size(); ++role) {
              const bool new_bank = fresh[slot];
              const double correction = (gains[role]-1.) * (double(weight[slot])/ramp);
              in[slot].left += correction * (member(slot,role,x,0,new_bank)*(1-t) + member(slot,role,x+1,0,new_bank)*t);
              in[slot].right += correction * (member(slot,role,x,1,new_bank)*(1-t) + member(slot,role,x+1,1,new_bank)*t);
            }
            alt[slot].advance();
            mixed[slot] = alt[slot].process(in[slot].left,in[slot].right).prefader;
          }
          const double wl = 0. + dry[a].mainLevel*mixed[a].left + dry[b].mainLevel*mixed[b].left;
          const double wr = 0. + dry[a].mainLevel*mixed[a].right + dry[b].mainLevel*mixed[b].right;
          changed += float(l) != float(wl) || float(r) != float(wr);
          l = wl; r = wr;
          history = start+i+1; // excludes trailing raw-only frames in this return
        } else if (use_alt) {
          // Whole raw gap, including the still-covered peer, then attack from raw histories.
          weight.fill(0); alt = raw;
        }
        expected = {float(l),float(r),
          float((cue[a]?mixed[a].left:0.) + (cue[b]?mixed[b].left:0.)),
          float((cue[a]?mixed[a].right:0.) + (cue[b]?mixed[b].right:0.))};
        if (suppress) expected.fill(0);
      }
      const auto eq = [&](unsigned lane, float got) {
        if (memcmp(&got,&expected[lane],sizeof got)) {
          fprintf(stderr,"taper_%s/%s: A=%.2f B=%.2f frame=%u lane=%u weights=%u/%u expected=%a got=%a\n",
              mode.c_str(),phase,f.cursors[a],f.cursors[b],i,lane,weight[a],weight[b],double(expected[lane]),double(got));
          std::exit(92);
        }
        ++credits;
      };
      eq(ch,actual); eq(ch+2,sq_ffi_test_raw_sample(4*i+ch+2));
    });
    if (history > start) assert(changed);
    assert(selected() == history);
    f.check_clocks(); played.empty();
    for (auto slot : {a,b}) assert(!f.poll().slots[slot].transport.natural_end_count);
  };
  const auto step = [&](U n, bool alt_on = false) { f.callback(n); check(n,alt_on); };
  const auto controls = *ControlRate::fromHz(rate);
  for (auto slot : {a,b}) {
    const auto pos = slot == a ? -.79 : .83;
    f.submit(f.strip(filter,slot,pos)); raw[slot].applyFilter(*controls.filter(pos)); step(11);
    const auto level = slot == a ? .5 : .25;
    f.submit(f.strip(fader,slot,level)); raw[slot].applyFader(*controls.fader(level)); step(11);
    f.submit(f.strip(pfl,slot,1)); cue[slot] = true; step(11);
  }
  const auto command = [&](unsigned slot, U op, uint64_t token = 0) {
    const auto s = f.poll().slots[slot];
    return sq_transport_stem_command_v1{f.epoch,s.transport.source_id,s.transport.generation,s.file.assignment_sequence,
        s.transport.traversal_revision,token,slot,op,0,0,0,0,{},0};
  };
  const auto page = [&](sq_transport_stem_command_v1 c, const Bank &buf, U first = 0) {
    c.source_frames = extent; c.first_frame = first; c.frames = U(buf[0].size()/2);
    for (U role = 0; role < buf.size(); ++role) c.samples[role] = buf[role].data();
    return c;
  };
  const auto submit = [&](const sq_transport_stem_command_v1 &c, sq_transport_result want = SQ_TRANSPORT_OK) {
    uint64_t seq = UINT64_MAX;
    const auto status = sq_transport_stem_submit_v1(f.host,owner,&c,&seq);
    return f.admit(status,want,seq);
  };
  const auto receipt = [&](uint64_t seq, U outcome = SQ_TRANSPORT_MIXER_APPLIED, sq_transport_result want = SQ_TRANSPORT_OK) {
    Receipt r{};
    assert(sq_transport_stem_read_v1(f.host,owner,seq,&r) == want);
    if (want == SQ_TRANSPORT_OK) assert(r.sequence == seq && r.output_stream_epoch == f.epoch &&
        r.completed_structural_sequence >= seq && r.result == outcome && !r.reserved);
    else assert(!r.sequence && !r.completed_structural_sequence && !r.result);
  };
  const auto ka = submit(page(command(a,SQ_TRANSPORT_STEM_BIND),old)); step(1); receipt(ka);
  const auto kb = submit(page(command(b,SQ_TRANSPORT_STEM_BIND),peer)); step(1); receipt(kb);
  for (unsigned slot : {a,b}) for (U i = 0; i < gains.size(); ++i) {
    auto c = command(slot,SQ_TRANSPORT_STEM_GAIN,slot == a ? ka : kb); c.channel=i; c.gain=gains[i];
    const auto s = submit(c); step(1); receipt(s);
  }
  step(500);
  const auto grant = enable(f,wet_scope(f,ka,kb));
  const auto disable = [&] { assert(sq_transport_wet_disable_v1(f.host,owner,f.epoch,grant)==SQ_TRANSPORT_OK); };
  alt=raw;
  const auto run_to = [&](U at) {
    while (U(f.cursors[a]) < at) step(std::min(64u,at-U(f.cursors[a])),true);
    assert(U(f.cursors[a]) == at);
  };
  if (mode == "peer_edge") {
    // The other independently phased cursor is the first to lose coverage.
    const auto prefix = 12u;
    run_to(U(f.cursors[a]) + b_end - U(f.cursors[b]) - 1 - prefix);
    const auto cutoff = f.rendered + prefix;
    phase = "B_first_missing";
    step(quantum,true); assert(selected() == cutoff && U(f.cursors[a])+1 < a_end);
    step(quantum,true); assert(selected() == cutoff);
    disable(); step(quantum);
    return;
  }
  run_to(a_end-ramp);
  phase = "first_covered_taper";
  step(quantum,true); assert(weight[a] == 449 && weight[b] == 449);
  const auto first = U(f.cursors[a]);
  auto short_bank = bank(a,first,first+2,true);
  auto s = submit(page(command(a,SQ_TRANSPORT_STEM_REFILL,ka),short_bank,first));
  phase = "short_refill_keeps_taper";
  step(quantum,true); receipt(s,SQ_TRANSPORT_MIXER_REFUSED); short_bank = {};
  if (mode != "extension") {
    run_to(a_end-13);
    const auto prefix_end = f.rendered + 12;
    phase = "covered_prefix_and_raw_split_tail";
    step(quantum,true); assert(selected() == prefix_end);
    phase = "all_gap";
    step(quantum,true); step(23,true); assert(selected() == prefix_end);
  }
  const auto prior_history = history;
  if (mode == "withdraw") {
    assert(sq_ffi_test_hold_signed(quantum,7) == 0); // all-gap CAS expected word
    assert(selected() == prior_history);
    disable(); sq_ffi_test_finish_block(); check(quantum,false);
  }
  const auto refill = page(command(a,SQ_TRANSPORT_STEM_REFILL,ka),replacement);
  if (mode == "peer") {
    uint64_t seq = UINT64_MAX;
    const auto detached = sq_transport_detach_v2(f.host,owner,b,ids[b],f.generations[b],&seq);
    f.admit(detached,SQ_TRANSPORT_OK,seq);
    f.playing[b] = false; f.cursors[b] = 0; raw[b] = DeckMixer{}; cue[b] = false;
    step(1); f.wait(b,SQ_TRANSPORT_FILE_DRAINED);
    ++f.generations[b]; f.stage(b); f.commit(b); step(1);
    f.control(b,SQ_TRANSPORT_PLAY); f.playing[b] = true;
    f.callback(1);
    const auto current = f.poll().slots[b];
    assert(played.expect(b,f.generations[b],current.file.assignment_sequence,current.transport.traversal_revision,
                         f.last,f.rendered));
    check(1,false);
    s = submit(refill); step(quantum); receipt(s); old = {}; step(quantum);
  } else if (mode == "seek") {
    f.control(a,SQ_TRANSPORT_PAUSE); f.playing[a] = false; step(1);
    f.control(a,SQ_TRANSPORT_SEEK_PAUSED,f.cursors[a]); step(1);
    submit(refill,SQ_TRANSPORT_STALE_TRAVERSAL);
    f.control(a,SQ_TRANSPORT_PLAY); f.playing[a] = true; step(1);
    s = submit(page(command(a,SQ_TRANSPORT_STEM_REFILL,ka),replacement));
    step(quantum); receipt(s); old = {}; step(quantum);
  } else if (mode == "split") {
    assert(sq_ffi_test_hold_signed(quantum,1)==0); // first gap pull captured before refill
    s = submit(refill); receipt(s,0,SQ_TRANSPORT_BUSY);
    sq_ffi_test_finish_block(); check(quantum,false); receipt(s); old = {};
    step(quantum); assert(selected() == prior_history);
  } else {
    s = submit(refill);
    if (mode == "fault") {
      assert(sq_ffi_test_hold_signed(quantum,7)==0);
      receipt(s); assert(selected() == prior_history); old = {};
      assert(sq_ffi_test_fail(SQ_DEVICE_DISCONNECTED,-903)==0);
      sq_ffi_test_finish_block(); check(quantum,false,true);
      assert(f.poll().slots[a].transport.native_error == -903);
    } else {
      if (mode == "withdraw") { step(quantum); receipt(s); old = {}; step(quantum); }
      else {
        assert(sq_ffi_test_hold_signed(quantum,3)==0);
        receipt(s,0,SQ_TRANSPORT_BUSY); assert(selected() == prior_history);
        assert(sq_ffi_test_signed_after_ack()==0); receipt(s); old = {};
        assert(selected() == prior_history);
        sq_ffi_test_finish_block();
        phase = "selected_refill_attack";
        fresh[a] = true; end[a] = next_end;
        check(quantum,true);
        if (mode == "resume") assert(weight[a] == quantum && weight[b] == quantum);
        step(512,true); assert(weight[a] == 480 && weight[b] == 480);
        if (mode == "resume") {
          // The peer can now replace its bank on the same grant, while A's
          // recursive history and settled correction continue unchanged.
          phase = "second_refill_on_peer";
          const auto peer_seq = submit(page(command(b,SQ_TRANSPORT_STEM_REFILL,kb),replacement_peer));
          fresh[b] = true; step(quantum,true); receipt(peer_seq); peer = {};
          step(quantum,true);
        }
        disable(); step(quantum);
      }
    }
  }
  assert(sq_transport_close(&f.host,owner)==SQ_TRANSPORT_OK && !f.host);
  played.empty();
  printf("taper_%s: %llu bit-exact lanes; history=%llu A=%.2f B=%.2f\n",mode.c_str(),
         (unsigned long long)credits,(unsigned long long)history,f.cursors[a],f.cursors[b]);
}
