// pwnode's PipeWire side (node.c): one pw_filter whose ports come and go
// while it runs. The parts that are C macros (SPA pods) or callback tables,
// behind a small API; Node.zig is the only caller.
//
// Threads:
//   - the caller's (control) thread: pwn_start, pwn_add_port, pwn_remove_port, pwn_stop.
//     One at a time: they are not safe to call concurrently.
//   - PipeWire's realtime thread: the callbacks, once per graph cycle per port.
//     They must not block or allocate.
//
// Freeing: pwn_remove_port returns only once the realtime thread can no longer
// reach the port (it unpublishes it, then waits out a cycle in progress). After
// that the port's `user` data may be freed. If the wait times out the port is
// left in place and -ETIMEDOUT returned: the caller must then NOT free `user`.
#pragma once
#include "graph.h" // the whole graph (Graph.zig), for Zig through this header
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum pwn_kind { PWN_AUDIO, PWN_VIDEO, PWN_MIDI };
enum pwn_dir { PWN_IN, PWN_OUT };

// Raw video formats a video input takes.
enum pwn_video_format {
    PWN_VIDEO_UNKNOWN = 0, PWN_VIDEO_I420, PWN_VIDEO_NV12, PWN_VIDEO_YUY2, PWN_VIDEO_UYVY,
    PWN_VIDEO_RGB, PWN_VIDEO_BGRX, PWN_VIDEO_RGBX
};

// One frame as PipeWire hands it over, valid only during the callback: one
// block holding every plane (a v4l2 camera) or one block per plane (a
// GStreamer feeder). stride: bytes per row of the block's (first) plane; 0 = packed.
struct pwn_video_frame {
    int format; // enum pwn_video_format
    uint32_t width, height;
    uint32_t blocks; // 1-4
    const uint8_t *data[4];
    uint32_t size[4];
    int32_t stride[4];
};

struct pwn_callbacks {
    // in: this cycle's `n` samples at `rate` Hz, the cycle starting at `nsec`
    // (CLOCK_MONOTONIC). Linked sources are mixed; unlinked: silence.
    void (*audio_in)(void *user, const float *samples, uint32_t n, uint32_t rate, uint64_t nsec);
    // out: fill all `n` samples (silence if there is nothing to play).
    void (*audio_out)(void *user, float *samples, uint32_t n, uint32_t rate, uint64_t nsec);
    // in: one UMP message (1-4 words) at `nsec`.
    void (*midi_in)(void *user, const uint32_t *words, uint32_t n, uint64_t nsec);
    // out: the next message to send into `words` (room for `max`): its length
    // in words, 0 when there is none. Called until 0 or the buffer is full.
    uint32_t (*midi_out)(void *user, uint32_t *words, uint32_t max);
    // in: a frame arrived (this cycle's; at most one per cycle). Copy what you need.
    void (*video_in)(void *user, const struct pwn_video_frame *frame, uint64_t nsec);
    // NULL, or (with options.track_links) a link into or out of the node came
    // or went, with the node's `user`. Main loop thread: may call pwn_peer.
    void (*links_changed)(void *user);
    // NULL, or once per cycle after every input and before any output, with the
    // node's `user` (pwn_options): a processor turning this cycle's inputs into
    // its outputs with no added latency. Realtime: no blocking, no allocating.
    void (*cycle)(void *user, uint32_t n, uint32_t rate, uint64_t nsec);
};

struct pwn_options {
    const char *name;        // node.name and the thread's name
    const char *description; // node.description; NULL: the name
    const char *debug_env;   // NULL, or an env var that turns on logging
    const char *media_class; // NULL, or e.g. "Audio/Source" (apps can then pick it as a mic)
    void *user;              // for callbacks.cycle
    bool volume;             // a volume (wpctl, apps' sliders) scaling the audio outputs
    // NULL or "Audio": media.type Audio, an audio filter; "Video": a video node
    // (media.category Capture, media.role Camera)
    const char *media_type;
    // 0: a follower, in whatever graph its links put it. Else a driver ticking
    // this many times a second: each tick every input takes its newest frame
    // (cam-hub: many cameras, none of them clocking the others).
    uint32_t driver_hz;
    // Follow who is linked to the ports (pwn_peer, callbacks.links_changed):
    // PipeWire's registry, ~200 KB of tables.
    bool track_links;
    struct pwn_callbacks callbacks;
};

struct pwn_node;

// Creates the node (no ports, unlinked) and starts PipeWire's thread. NULL on failure.
struct pwn_node *pwn_start(const struct pwn_options *o);

// Adds a port named `name` ("<node>:<name>"); its callbacks get `user`.
// midi1 (MIDI outputs): the port sends MIDI 1.0 bytes instead of UMP, for peers
// that take only those (PipeWire's RTP-MIDI sink drops UMP).
// Returns the port's id (>= 0) or a negative errno.
int pwn_add_port(struct pwn_node *n, enum pwn_kind kind, enum pwn_dir dir, const char *name, int midi1, void *user);

// Removes port `id` and its links. 0: the realtime thread is done with it.
int pwn_remove_port(struct pwn_node *n, int id);

// Removes every port, destroys the node and stops PipeWire's thread. 0: the
// realtime thread is done with every port's `user`.
int pwn_stop(struct pwn_node *n);

// Waits out a cycle in progress: after it, no cycle still sees what was
// changed before it (e.g. a processor cleared). 0, or -ETIMEDOUT.
int pwn_sync(struct pwn_node *n);

// The name of a node linked into our input port named `port` (its node.name),
// into buf (NUL-terminated); 0, or -1 when nothing is linked there, it isn't
// known yet, or options.track_links is off. Any thread.
int pwn_peer(struct pwn_node *n, const char *port, char *buf, size_t len);

// The graph's rate in Hz as of the last cycle; 0 before the first.
uint32_t pwn_graph_rate(struct pwn_node *n);
