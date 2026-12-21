// MIDI ports' side of a graph cycle (midi.c), for node.c. Not part of the
// API Zig sees (node.h).
#pragma once
#include <stddef.h>
#include <stdint.h>
#include "node.h"

struct spa_pod;
struct spa_pod_builder;

// An output port sending MIDI 1.0 bytes (pwn_add_port's midi1): a SysEx is
// put back together here from its UMP packets and sent as one message
// (F0 .. F7), so a peer like the RTP-MIDI sink gets it whole.
#define PWN_MIDI1_MAX 16384 // bytes of one SysEx; longer ones are dropped
struct pwn_midi1_out {
    uint8_t sysex[PWN_MIDI1_MAX];
    size_t len; // 0: not inside a SysEx
    int overflow; // this SysEx outgrew sysex[]: dropped at its end
    int ready; // a whole SysEx waits in sysex[] for room in a cycle's buffer
    uint64_t state; // spa_ump_to_midi's
};

// The port's format: control data, as UMP (MIDI 2.0), or MIDI 1.0 bytes.
const struct spa_pod *pwn_midi_format(struct spa_pod_builder *b, int midi1);

// One cycle of an input port: every message in its buffer goes to
// cb->midi_in, converted to UMP if it came as MIDI 1.0 bytes. `state` is
// the port's conversion state, kept across cycles (a SysEx can span controls).
void pwn_midi_in(void *port, const struct pwn_callbacks *cb, void *user, uint32_t rate, uint64_t nsec,
                 uint64_t *state, int debug);

// One cycle of an output port: messages from cb->midi_out until it has
// none or the buffer is full; as MIDI 1.0 bytes if `m1` isn't NULL.
void pwn_midi_out(void *port, const struct pwn_callbacks *cb, void *user, struct pwn_midi1_out *m1);
