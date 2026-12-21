// Video ports' side (video.c), for node.c. Not part of the API Zig sees (node.h).
#pragma once
#include <stdint.h>
#include "node.h"

struct spa_pod;
struct spa_pod_builder;
struct pw_filter;

// A video port's agreed format (enum pwn_video_format; UNKNOWN until agreed).
struct pwn_video_port {
    int format;
    uint32_t width, height;
};

// What an input port takes: raw video in any of pwnode's formats, any size and rate.
const struct spa_pod *pwn_video_format(struct spa_pod_builder *b);

// A port's format was agreed on (or dropped: param NULL): remember it in `v`
// and ask for the buffers we can read (plain or mapped memory, 1-4 blocks).
// Main loop thread. `debug`: log it, as "name: format WxH".
void pwn_video_param(struct pw_filter *filter, void *port, struct pwn_video_port *v,
                     const struct spa_pod *param, const char *name, int debug);

// One cycle of an input port: its newest frame, if one came, to cb->video_in.
void pwn_video_in(void *port, const struct pwn_video_port *v, const struct pwn_callbacks *cb,
                  void *user, uint64_t nsec);
