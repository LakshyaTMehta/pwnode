// The node: a pw_filter with no ports at start; ports are added and removed
// while it runs (see node.h for the threads and the freeing rules).
//
// The realtime thread finds ports through `ports`, a fixed table of atomic
// pointers, never through anything that is resized. Around every cycle it
// bumps `epoch` (odd: inside a cycle). Removing a port clears its entry, then
// waits until the epoch it saw while odd has moved on: from then on no cycle
// can hold the port, and PipeWire may free it.
#include "node.h"
#include "midi.h"
#include "video.h"
#include "links.h"
#include "volume.h"
#include <string.h>
#include <errno.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <pipewire/pipewire.h>
#include <pipewire/filter.h>
#include <spa/pod/builder.h>

#define MAX_PORTS 64
#define WAIT_LIMIT_NS 1000000000L // a cycle stuck longer than this: give up, leak

struct port {
    enum pwn_kind kind;
    enum pwn_dir dir;
    void *user;
    uint64_t midi_state; // MIDI 1.0 -> UMP conversion, across cycles
    struct pwn_midi1_out *m1; // an output sending MIDI 1.0 bytes (else NULL)
    struct pwn_video_port video; // a video port's agreed format
    char name[64]; // for logging
};

struct pwn_node {
    struct pw_thread_loop *loop;
    struct pw_filter *filter;
    struct pwn_callbacks cb;
    void *user; // the cycle callback's
    int debug;
    // volume (options.volume): `vol` on the main loop thread, `gain` (its
    // product, as f32 bits) for the realtime thread
    int has_volume;
    struct pwn_volume vol;
    atomic_uint gain;
    _Atomic(struct port *) ports[MAX_PORTS];
    atomic_uint_fast64_t epoch;
    atomic_uint rate;
    struct spa_source *tick; // a driver's (options.driver_hz), on the main loop
    struct pwn_links *links; // options.track_links: who is linked (links.c)
    uint32_t node_id; // ours in the registry; SPA_ID_INVALID until known
};

// A link into or out of us came or went (main loop thread).
static void on_links_changed(void *data) {
    struct pwn_node *n = data;
    if (n->cb.links_changed) n->cb.links_changed(n->user);
}

// A driver's tick (main loop thread): a graph cycle, when we are driving.
static void on_tick(void *data, uint64_t expirations) {
    (void)expirations;
    struct pwn_node *n = data;
    if (n->filter && pw_filter_is_driving(n->filter)) pw_filter_trigger_process(n->filter);
}

static float gain_get(struct pwn_node *n) {
    unsigned bits = atomic_load_explicit(&n->gain, memory_order_relaxed);
    float g;
    memcpy(&g, &bits, sizeof g);
    return g;
}

static void gain_set(struct pwn_node *n, float g) {
    unsigned bits;
    memcpy(&bits, &g, sizeof bits);
    atomic_store_explicit(&n->gain, bits, memory_order_relaxed);
}

// Tells PipeWire (and so wpctl, pavucontrol, apps) the volume as it is now.
// On the main loop thread, lock held.
static void volume_publish(struct pwn_node *n) {
    uint8_t buf[1024];
    struct spa_pod_builder b = SPA_POD_BUILDER_INIT(buf, sizeof buf);
    const struct spa_pod *params[4];
    uint32_t count = pwn_volume_params(&b, params, &n->vol);
    pw_filter_update_params(n->filter, NULL, params, count);
}

// A param set from outside: a volume slider writes the node's Props; a video
// port's format is agreed on with its peer.
static void on_param_changed(void *data, void *port_data, uint32_t id, const struct spa_pod *param) {
    struct pwn_node *n = data;
    struct port *p = port_data;
    if (p != NULL && p->kind == PWN_VIDEO && id == SPA_PARAM_Format) {
        pwn_video_param(n->filter, p, &p->video, param, p->name, n->debug);
        return;
    }
    if (port_data != NULL || id != SPA_PARAM_Props || !n->has_volume) return;
    if (!pwn_volume_parse(param, &n->vol)) return;
    gain_set(n, pwn_volume_gain(&n->vol));
    volume_publish(n);
    if (n->debug)
        fprintf(stderr, "node: volume %.3f x %.3f%s\n", n->vol.volume, n->vol.channel, n->vol.mute ? " (muted)" : "");
}

// Every port going `dir` for this cycle.
static void ports_cycle(struct pwn_node *n, enum pwn_dir dir, uint32_t frames, uint32_t rate, uint64_t nsec) {
    for (int i = 0; i < MAX_PORTS; i++) {
        struct port *p = atomic_load(&n->ports[i]);
        if (p == NULL || p->dir != dir) continue;
        if (p->kind == PWN_VIDEO) { // inputs only (pwn_add_port)
            pwn_video_in(p, &p->video, &n->cb, p->user, nsec);
            continue;
        }
        if (p->kind == PWN_MIDI) {
            if (dir == PWN_IN) pwn_midi_in(p, &n->cb, p->user, rate, nsec, &p->midi_state, n->debug);
            else pwn_midi_out(p, &n->cb, p->user, p->m1);
            continue;
        }
        float *buf = pw_filter_get_dsp_buffer(p, frames);
        if (buf == NULL) continue;
        if (dir == PWN_IN) {
            n->cb.audio_in(p->user, buf, frames, rate, nsec);
            continue;
        }
        n->cb.audio_out(p->user, buf, frames, rate, nsec);
        if (n->has_volume) {
            float g = gain_get(n);
            if (g != 1.0f)
                for (uint32_t k = 0; k < frames; k++) buf[k] *= g;
        }
    }
}

// A graph cycle: inputs into their streams, then the processor (if any), then
// outputs from theirs. So a processor's output leaves in the cycle its input
// came in: no added latency.
static void on_process(void *data, struct spa_io_position *position) {
    struct pwn_node *n = data;
    atomic_fetch_add(&n->epoch, 1); // odd: in a cycle
    if (position != NULL) {
        uint32_t frames = position->clock.duration;
        uint32_t rate = position->clock.rate.denom;
        uint64_t nsec = position->clock.nsec;
        atomic_store_explicit(&n->rate, rate, memory_order_relaxed);
        ports_cycle(n, PWN_IN, frames, rate, nsec);
        if (n->cb.cycle) n->cb.cycle(n->user, frames, rate, nsec);
        ports_cycle(n, PWN_OUT, frames, rate, nsec);
    }
    atomic_fetch_add(&n->epoch, 1); // even: between cycles
}

static void on_state_changed(void *data, enum pw_filter_state old, enum pw_filter_state state,
                             const char *error) {
    struct pwn_node *n = data;
    // our id in the registry, once PipeWire has given the node one (pwn_peer)
    n->node_id = pw_filter_get_node_id(n->filter);
    if (state == PW_FILTER_STATE_ERROR || (n->debug && state != old))
        fprintf(stderr, "node: %s%s%s\n", pw_filter_state_as_string(state), error ? ": " : "",
                error ? error : "");
}

static const struct pw_filter_events events = {
    PW_VERSION_FILTER_EVENTS,
    .state_changed = on_state_changed,
    .param_changed = on_param_changed,
    .process = on_process,
};

// Returns once no cycle that might have seen a cleared entry is still running.
static int wait_cycle(struct pwn_node *n) {
    uint64_t e = atomic_load(&n->epoch);
    if ((e & 1) == 0) return 0; // between cycles: any later one sees the cleared entry
    struct timespec step = { 0, 50000 }; // 50 µs
    for (long waited = 0; waited < WAIT_LIMIT_NS; waited += step.tv_nsec) {
        nanosleep(&step, NULL);
        if (atomic_load(&n->epoch) != e) return 0;
    }
    return -ETIMEDOUT;
}

struct pwn_node *pwn_start(const struct pwn_options *o) {
    struct pwn_node *n = calloc(1, sizeof *n);
    if (n == NULL) return NULL;
    n->cb = o->callbacks;
    n->user = o->user;
    n->node_id = SPA_ID_INVALID;
    const char *dbg = o->debug_env ? getenv(o->debug_env) : NULL;
    n->debug = dbg && dbg[0] && dbg[0] != '0';
    pw_init(NULL, NULL);
    n->loop = pw_thread_loop_new(o->name, NULL);
    if (n->loop == NULL) goto fail;
    pw_thread_loop_lock(n->loop);
    int video = o->media_type && strcmp(o->media_type, "Video") == 0;
    struct pw_properties *props = pw_properties_new(
        PW_KEY_MEDIA_TYPE, video ? "Video" : "Audio",
        PW_KEY_MEDIA_CATEGORY, video ? "Capture" : "Filter",
        PW_KEY_MEDIA_ROLE, video ? "Camera" : "DSP",
        PW_KEY_NODE_NAME, o->name,
        PW_KEY_NODE_DESCRIPTION, o->description ? o->description : o->name,
        "node.autoconnect", "false",   // linked by hand
        "node.dont-fallback", "true", // never to the default device
        NULL);
    if (props && o->media_class) pw_properties_set(props, PW_KEY_MEDIA_CLASS, o->media_class);
    if (props && o->driver_hz) {
        // the graph's driver: everything linked to us follows our tick
        pw_properties_set(props, PW_KEY_NODE_DRIVER, "true");
        pw_properties_set(props, PW_KEY_PRIORITY_DRIVER, "200000");
    }
    n->filter = props ? pw_filter_new_simple(pw_thread_loop_get_loop(n->loop), o->name, props, &events, n) : NULL;
    enum pw_filter_flags flags = PW_FILTER_FLAG_RT_PROCESS | (o->driver_hz ? PW_FILTER_FLAG_DRIVER : 0);
    int res = n->filter ? pw_filter_connect(n->filter, flags, NULL, 0) : -1;
    if (res >= 0 && o->driver_hz) {
        struct pw_loop *l = pw_thread_loop_get_loop(n->loop);
        n->tick = pw_loop_add_timer(l, on_tick, n);
        struct timespec first = { 0, 1 }, every = { 0, (long)(1000000000ull / o->driver_hz) };
        if (n->tick == NULL || pw_loop_update_timer(l, n->tick, &first, &every, false) < 0) res = -1;
    }
    if (res >= 0 && o->track_links) {
        n->links = pwn_links_start(pw_filter_get_core(n->filter), &n->node_id, on_links_changed, n);
        if (n->links == NULL) res = -1;
    }
    if (res >= 0 && o->volume) {
        // after connecting: set before, the session manager never sees it
        // (wpctl says 0.00 and ignores set-volume)
        n->has_volume = 1;
        n->vol = (struct pwn_volume){ .volume = 1.0f, .channel = 1.0f, .mute = false };
        gain_set(n, 1.0f);
        volume_publish(n);
    }
    pw_thread_loop_unlock(n->loop);
    if (res < 0 || pw_thread_loop_start(n->loop) < 0) goto fail;
    return n;
fail:
    pwn_links_stop(n->links);
    if (n->loop) {
        if (n->filter) pw_filter_destroy(n->filter);
        pw_thread_loop_destroy(n->loop);
    }
    free(n);
    return NULL;
}

int pwn_add_port(struct pwn_node *n, enum pwn_kind kind, enum pwn_dir dir, const char *name, int midi1, void *user) {
    if (kind == PWN_VIDEO && dir == PWN_OUT) return -ENOTSUP; // video outputs: not yet
    int id = 0;
    while (id < MAX_PORTS && atomic_load(&n->ports[id]) != NULL) id++;
    if (id == MAX_PORTS) return -ENOSPC;
    // MIDI: a control port. "32 bit raw UMP" is what makes it MIDI 2.0 (PipeWire
    // then lists it as "8 bit raw midi"); the format param asks for UMP too.
    // midi1 (outputs only): plain MIDI 1.0 bytes instead.
    midi1 = midi1 && kind == PWN_MIDI && dir == PWN_OUT;
    struct pwn_midi1_out *m1 = NULL;
    if (midi1 && (m1 = calloc(1, sizeof *m1)) == NULL) return -ENOMEM;
    uint8_t buf[1024];
    struct spa_pod_builder b = SPA_POD_BUILDER_INIT(buf, sizeof buf);
    const struct spa_pod *params[1];
    uint32_t n_params = 0;
    if (kind == PWN_MIDI) params[n_params++] = pwn_midi_format(&b, midi1);
    if (kind == PWN_VIDEO) params[n_params++] = pwn_video_format(&b);
    // video ports have no DSP format: theirs is agreed on with the peer
    const char *dsp = kind == PWN_VIDEO ? NULL
        : kind != PWN_MIDI ? "32 bit float mono audio" : midi1 ? "8 bit raw midi" : "32 bit raw UMP";
    pw_thread_loop_lock(n->loop);
    struct port *p = pw_filter_add_port(
        n->filter, dir == PWN_IN ? PW_DIRECTION_INPUT : PW_DIRECTION_OUTPUT,
        PW_FILTER_PORT_FLAG_MAP_BUFFERS, sizeof(struct port),
        dsp ? pw_properties_new(PW_KEY_FORMAT_DSP, dsp, PW_KEY_PORT_NAME, name, NULL)
            : pw_properties_new(PW_KEY_PORT_NAME, name, NULL),
        params, n_params);
    if (p != NULL) {
        // filled in before the loop runs again: a video format may be agreed on
        // (on_param_changed) as soon as it does
        p->m1 = m1;
        p->kind = kind;
        p->dir = dir;
        p->user = user;
        p->midi_state = 0;
        p->video = (struct pwn_video_port){ .format = PWN_VIDEO_UNKNOWN };
        snprintf(p->name, sizeof p->name, "%s", name);
    }
    pw_thread_loop_unlock(n->loop);
    if (p == NULL) {
        free(m1);
        return errno ? -errno : -EIO;
    }
    atomic_store(&n->ports[id], p); // published: the next cycle sees it, filled in
    if (n->debug) fprintf(stderr, "node: + port %d %s\n", id, name);
    return id;
}

int pwn_remove_port(struct pwn_node *n, int id) {
    if (id < 0 || id >= MAX_PORTS) return -EINVAL;
    struct port *p = atomic_exchange(&n->ports[id], NULL);
    if (p == NULL) return -ENOENT;
    if (wait_cycle(n) < 0) {
        fprintf(stderr, "node: port %d: a graph cycle is stuck; leaving the port in place\n", id);
        return -ETIMEDOUT;
    }
    struct pwn_midi1_out *m1 = p->m1; // p goes with the port
    pw_thread_loop_lock(n->loop);
    pw_filter_remove_port(p);
    pw_thread_loop_unlock(n->loop);
    free(m1);
    if (n->debug) fprintf(stderr, "node: - port %d\n", id);
    return 0;
}

int pwn_stop(struct pwn_node *n) {
    for (int i = 0; i < MAX_PORTS; i++) atomic_store(&n->ports[i], NULL);
    int res = wait_cycle(n);
    if (res < 0) {
        fprintf(stderr, "node: a graph cycle is stuck; leaving the node in place\n");
        return res;
    }
    pw_thread_loop_lock(n->loop);
    if (n->tick) pw_loop_destroy_source(pw_thread_loop_get_loop(n->loop), n->tick);
    pwn_links_stop(n->links);
    pw_filter_destroy(n->filter);
    pw_thread_loop_unlock(n->loop);
    pw_thread_loop_stop(n->loop);
    pw_thread_loop_destroy(n->loop);
    free(n);
    return 0;
}

uint32_t pwn_graph_rate(struct pwn_node *n) {
    return atomic_load_explicit(&n->rate, memory_order_relaxed);
}

int pwn_sync(struct pwn_node *n) {
    return wait_cycle(n);
}

int pwn_peer(struct pwn_node *n, const char *port, char *buf, size_t len) {
    if (n->links == NULL) return -1;
    pw_thread_loop_lock(n->loop); // recursive: fine from links_changed too
    int res = pwn_links_peer(n->links, n->node_id, port, buf, len);
    pw_thread_loop_unlock(n->loop);
    return res;
}
