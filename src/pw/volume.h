// A node's volume (volume.c), for node.c: the Props param that wpctl,
// pavucontrol and apps' sliders read and write. It scales the node's audio
// outputs only. Not part of the API Zig sees (node.h).
#pragma once
#include <stdbool.h>
#include <stdint.h>

struct spa_pod;
struct spa_pod_builder;

struct pwn_volume {
    float volume;   // master, linear (1.0: as is)
    float channel;  // channelVolumes[0]: the one channel (mono), linear
    bool mute;
};

// The PropInfo params (what can be set) and the current Props, into `params`
// (room for 4). Returns how many.
uint32_t pwn_volume_params(struct spa_pod_builder *b, const struct spa_pod **params, const struct pwn_volume *v);

// Applies what a Props param sets (any of volume, mute, channelVolumes).
// Returns true if something changed.
bool pwn_volume_parse(const struct spa_pod *param, struct pwn_volume *v);

// The gain to apply: volume x channel, 0 when muted.
float pwn_volume_gain(const struct pwn_volume *v);
