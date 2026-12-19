// MIDI ports' side of a graph cycle (midi.c), for node.c. Not part of the
// API Zig sees (node.h).
#pragma once
#include <stdint.h>
#include "node.h"

struct spa_pod;
struct spa_pod_builder;

// The port's format: control data, as UMP (MIDI 2.0).
const struct spa_pod *pwn_midi_format(struct spa_pod_builder *b);

// One cycle of an input port: every message in its buffer goes to
// cb->midi_in, converted to UMP if it came as MIDI 1.0 bytes. `state` is
// the port's conversion state, kept across cycles (a SysEx can span controls).
void pwn_midi_in(void *port, const struct pwn_callbacks *cb, void *user, uint32_t rate, uint64_t nsec,
                 uint64_t *state, int debug);

// One cycle of an output port: messages from cb->midi_out until it has
// none or the buffer is full.
void pwn_midi_out(void *port, const struct pwn_callbacks *cb, void *user);
