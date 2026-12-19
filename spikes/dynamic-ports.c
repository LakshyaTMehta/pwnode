// Spike: can a connected pw_filter add and remove ports while it runs?
//
// Starts node "pwnode-test" with no ports, then reads commands on stdin:
//   audio-in NAME | midi-in NAME | midi-out NAME   add a port (MIDI = UMP)
//   rm NAME                                        remove it
//   stats                                          cycles (and MIDI events) per port since last stats
// Run by dynamic-ports.sh.
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <pipewire/pipewire.h>
#include <pipewire/filter.h>
#include <spa/control/control.h>
#include <spa/pod/builder.h>
#include <spa/pod/iter.h>

#define MAX 32
enum kind { AUDIO_IN, MIDI_IN, MIDI_OUT };

struct slot {
    _Atomic(void *) port; // NULL: free
    enum kind kind;
    char name[64];
    atomic_ulong cycles, events;
};

static struct pw_thread_loop *loop;
static struct pw_filter *filter;
static struct slot slots[MAX];

static void on_process(void *data, struct spa_io_position *position) {
    (void)data;
    uint32_t n = position ? position->clock.duration : 0;
    for (int i = 0; i < MAX; i++) {
        void *p = atomic_load(&slots[i].port);
        if (p == NULL) continue;
        struct slot *s = &slots[i];
        if (s->kind == AUDIO_IN) {
            if (pw_filter_get_dsp_buffer(p, n)) atomic_fetch_add(&s->cycles, 1);
            continue;
        }
        struct pw_buffer *b = pw_filter_dequeue_buffer(p);
        if (b == NULL) continue;
        struct spa_data *d = &b->buffer->datas[0];
        if (s->kind == MIDI_IN) {
            struct spa_pod *pod = spa_pod_from_data(d->data, d->maxsize, d->chunk->offset, d->chunk->size);
            if (pod && spa_pod_is_sequence(pod)) {
                struct spa_pod_control *c;
                SPA_POD_SEQUENCE_FOREACH((struct spa_pod_sequence *)pod, c) {
                    if (c->type == SPA_CONTROL_UMP) atomic_fetch_add(&s->events, 1);
                }
            }
        } else { // MIDI_OUT: an empty sequence each cycle
            struct spa_pod_builder bld = SPA_POD_BUILDER_INIT(d->data, d->maxsize);
            struct spa_pod_frame f;
            spa_pod_builder_push_sequence(&bld, &f, 0);
            spa_pod_builder_pop(&bld, &f);
            d->chunk->offset = 0;
            d->chunk->size = bld.state.offset;
        }
        atomic_fetch_add(&s->cycles, 1);
        pw_filter_queue_buffer(p, b);
    }
}

static void on_state_changed(void *data, enum pw_filter_state old, enum pw_filter_state state, const char *error) {
    (void)data; (void)old;
    fprintf(stderr, "[node: %s%s%s]\n", pw_filter_state_as_string(state), error ? ": " : "", error ? error : "");
}

static const struct pw_filter_events events = {
    PW_VERSION_FILTER_EVENTS,
    .state_changed = on_state_changed,
    .process = on_process,
};

static void add(enum kind kind, const char *name) {
    int i = 0;
    while (i < MAX && atomic_load(&slots[i].port) != NULL) i++;
    if (i == MAX) { puts("full"); return; }
    const char *fmt = kind == AUDIO_IN ? "32 bit float mono audio" : "32 bit raw UMP";
    pw_thread_loop_lock(loop);
    void *p = pw_filter_add_port(filter, kind == MIDI_OUT ? PW_DIRECTION_OUTPUT : PW_DIRECTION_INPUT,
                                 PW_FILTER_PORT_FLAG_MAP_BUFFERS, 0,
                                 pw_properties_new(PW_KEY_FORMAT_DSP, fmt, PW_KEY_PORT_NAME, name, NULL), NULL, 0);
    pw_thread_loop_unlock(loop);
    if (p == NULL) { printf("add %s: failed\n", name); return; }
    slots[i].kind = kind;
    snprintf(slots[i].name, sizeof slots[i].name, "%s", name);
    atomic_store(&slots[i].cycles, 0);
    atomic_store(&slots[i].events, 0);
    atomic_store(&slots[i].port, p);
    printf("added %s\n", name);
}

static void rm(const char *name) {
    for (int i = 0; i < MAX; i++) {
        void *p = atomic_load(&slots[i].port);
        if (p == NULL || strcmp(slots[i].name, name) != 0) continue;
        atomic_store(&slots[i].port, NULL);
        pw_thread_loop_lock(loop);
        int res = pw_filter_remove_port(p);
        pw_thread_loop_unlock(loop);
        printf("removed %s: %d\n", name, res);
        return;
    }
    printf("rm %s: no such port\n", name);
}

static void stats(void) {
    for (int i = 0; i < MAX; i++) {
        if (atomic_load(&slots[i].port) == NULL) continue;
        printf("  %-10s cycles %lu  ump events %lu\n", slots[i].name,
               atomic_exchange(&slots[i].cycles, 0), atomic_exchange(&slots[i].events, 0));
    }
}

int main(void) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    pw_init(NULL, NULL);
    loop = pw_thread_loop_new("pwnode-test", NULL);
    pw_thread_loop_lock(loop);
    filter = pw_filter_new_simple(pw_thread_loop_get_loop(loop), "pwnode-test",
        pw_properties_new(PW_KEY_MEDIA_TYPE, "Audio", PW_KEY_MEDIA_CATEGORY, "Filter",
                          PW_KEY_MEDIA_ROLE, "DSP", PW_KEY_NODE_NAME, "pwnode-test",
                          "node.autoconnect", "false", "node.dont-fallback", "true", NULL),
        &events, NULL);
    int res = pw_filter_connect(filter, PW_FILTER_FLAG_RT_PROCESS, NULL, 0);
    pw_thread_loop_unlock(loop);
    if (res < 0 || pw_thread_loop_start(loop) < 0) { fprintf(stderr, "start failed\n"); return 1; }
    puts("ready");

    char line[128], name[64];
    while (fgets(line, sizeof line, stdin)) {
        if (sscanf(line, "audio-in %63s", name) == 1) add(AUDIO_IN, name);
        else if (sscanf(line, "midi-in %63s", name) == 1) add(MIDI_IN, name);
        else if (sscanf(line, "midi-out %63s", name) == 1) add(MIDI_OUT, name);
        else if (sscanf(line, "rm %63s", name) == 1) rm(name);
        else if (strncmp(line, "stats", 5) == 0) stats();
    }
    pw_thread_loop_lock(loop);
    pw_filter_destroy(filter);
    pw_thread_loop_unlock(loop);
    pw_thread_loop_stop(loop);
    return 0;
}
