#include "soundq_transport_device.h"

#include <assert.h>
#include <stddef.h>
#include <stdio.h>

_Static_assert(SQ_TRANSPORT_MIXER_PFL == 5, "PFL opcode");
_Static_assert(SQ_TRANSPORT_TERMINAL_ON_AIR_A_NATURAL_END == 4, "discrete EOF outcome");
_Static_assert(sizeof(sq_transport_close_outcome_v1) == 192 &&
               offsetof(sq_transport_close_outcome_v1, slots) == 64 &&
               offsetof(sq_transport_close_outcome_v1, mixer) == 160, "legacy close ABI");
_Static_assert(SQ_TRANSPORT_ROUTE_UNAVAILABLE == 12, "route result");
_Static_assert(SQ_TRANSPORT_ROUTE_NONE == 0 && SQ_TRANSPORT_ROUTE_STEREO == 1 &&
               SQ_TRANSPORT_ROUTE_MASTER_12_PHONES_34 == 2, "route layouts");
_Static_assert(sizeof(sq_transport_route_state_v1) == 16 &&
               _Alignof(sq_transport_route_state_v1) == 8, "route ABI");
_Static_assert(offsetof(sq_transport_route_state_v1, output_stream_epoch) == 0 &&
               offsetof(sq_transport_route_state_v1, layout) == 8 &&
               offsetof(sq_transport_route_state_v1, reserved) == 12, "route ABI offsets");
_Static_assert(sizeof(sq_transport_snapshot_v1) == 176 && sizeof(sq_transport_snapshot_v2) == 528,
               "legacy ABI");
_Static_assert(sizeof(sq_transport_mixer_command_v1) == 56 &&
               sizeof(sq_transport_mixer_receipt_v1) == 32, "incumbent mixer ABI");

int main(void) {
  sq_transport_result (*open_v1)(sq_transport_device *, uint64_t, const char *) =
      sq_transport_open_headphones_v1;
  sq_transport_result (*read_v1)(sq_transport_device *, uint64_t, sq_transport_route_state_v1 *) =
      sq_transport_route_read_v1;
  struct {
    sq_transport_route_state_v1 route;
    uint64_t canary;
  } state = {{99, 99, 99}, 0xfeedfacebdULL};
  sq_transport_device *host = NULL;
  assert(sq_transport_create(39, 48000, 240, &host) == SQ_TRANSPORT_OK && host);
  assert(open_v1(host, 39, NULL) == SQ_TRANSPORT_INVALID); // no HAL open
  assert(read_v1(host, 40, &state.route) == SQ_TRANSPORT_WRONG_OWNER);
  assert(!state.route.output_stream_epoch && !state.route.layout && !state.route.reserved);
  assert(read_v1(host, 39, &state.route) == SQ_TRANSPORT_OK);
  assert(!state.route.output_stream_epoch && !state.route.layout && !state.route.reserved);
  assert(state.canary == 0xfeedfacebdULL);
  sq_transport_snapshot_v1 old = {0};
  assert(sq_transport_snapshot(host, 39, &old) == SQ_TRANSPORT_OK && old.output_stream_epoch);
  sq_transport_mixer_command_v1 cue = {old.output_stream_epoch, {{7, 1}, {0, 0}}, 1, SQ_TRANSPORT_MIXER_PFL, 0};
  uint64_t sequence = UINT64_MAX;
  assert(sq_transport_mixer_submit_v1(host, 39, &cue, &sequence) == SQ_TRANSPORT_ROUTE_UNAVAILABLE);
  assert(sequence == 0);
  struct { sq_transport_close_outcome_v1 terminal; uint64_t canary; } close = {{0}, 0xfeedfacebdULL};
  assert(sq_transport_close_v1(&host, 39, old.output_stream_epoch, &close.terminal) == SQ_TRANSPORT_OK && !host);
  assert(close.terminal.drained == 1 && close.terminal.terminal_state == SQ_TRANSPORT_TERMINAL_NO_RENDER);
  assert(close.canary == 0xfeedfacebdULL);
  puts("PFL C11 imports, offsets, canary and old calls on production dylib; HAL unopened");
}
