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
#include <stdbool.h>
#include <stdint.h>

enum pwn_kind { PWN_AUDIO, PWN_VIDEO, PWN_MIDI };
enum pwn_dir { PWN_IN, PWN_OUT };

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

// The graph's rate in Hz as of the last cycle; 0 before the first.
uint32_t pwn_graph_rate(struct pwn_node *n);
