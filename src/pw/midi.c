// MIDI ports: a buffer per cycle holding a control sequence (spa_pod_sequence),
// each control a message at a sample offset within the cycle. We ask for UMP
// controls (SPA_FORMAT_CONTROL_types). PipeWire doesn't convert them for every
// peer (its RTP-MIDI sink skips UMP), so an output can send MIDI 1.0 bytes
// instead (midi1). MIDI 1.0 bytes reaching an input are converted here.
#include "midi.h"
#include <stdio.h>
#include <string.h>
#include <pipewire/pipewire.h>
#include <pipewire/filter.h>
#include <spa/control/control.h>
#include <spa/control/ump-utils.h>
#include <spa/param/format.h>
#include <spa/pod/builder.h>
#include <spa/pod/iter.h>

const struct spa_pod *pwn_midi_format(struct spa_pod_builder *b, int midi1) {
    return spa_pod_builder_add_object(b,
        SPA_TYPE_OBJECT_Format, SPA_PARAM_EnumFormat,
        SPA_FORMAT_mediaType, SPA_POD_Id(SPA_MEDIA_TYPE_application),
        SPA_FORMAT_mediaSubtype, SPA_POD_Id(SPA_MEDIA_SUBTYPE_control),
        SPA_FORMAT_CONTROL_types, SPA_POD_CHOICE_FLAGS_Int(1u << (midi1 ? SPA_CONTROL_Midi : SPA_CONTROL_UMP)));
}

static void ump_in(const struct pwn_callbacks *cb, void *user, const uint32_t *words, size_t n_words,
                   uint64_t t) {
    while (n_words > 0) {
        size_t len = spa_ump_message_size(words[0] >> 28);
        if (len > n_words) return; // a cut message
        cb->midi_in(user, words, (uint32_t)len, t);
        words += len;
        n_words -= len;
    }
}

void pwn_midi_in(void *port, const struct pwn_callbacks *cb, void *user, uint32_t rate, uint64_t nsec,
                 uint64_t *state, int debug) {
    struct pw_buffer *b = pw_filter_dequeue_buffer(port);
    if (b == NULL) return;
    struct spa_data *d = &b->buffer->datas[0];
    struct spa_pod *pod = d->data ? spa_pod_from_data(d->data, d->maxsize, d->chunk->offset, d->chunk->size) : NULL;
    if (pod != NULL && spa_pod_is_sequence(pod)) {
        struct spa_pod_control *c;
        SPA_POD_SEQUENCE_FOREACH((struct spa_pod_sequence *)pod, c) {
            uint64_t t = rate ? nsec + (uint64_t)c->offset * 1000000000ull / rate : nsec;
            if (c->type == SPA_CONTROL_UMP) {
                ump_in(cb, user, SPA_POD_BODY(&c->value), SPA_POD_BODY_SIZE(&c->value) / 4, t);
            } else if (c->type == SPA_CONTROL_Midi) {
                if (debug) fprintf(stderr, "node: MIDI 1.0 bytes arrived; converting\n");
                uint8_t *m = SPA_POD_BODY(&c->value);
                size_t size = SPA_POD_BODY_SIZE(&c->value);
                uint32_t ump[4];
                while (size > 0) {
                    size_t before = size;
                    int got = spa_ump_from_midi(&m, &size, ump, sizeof ump, 0, state);
                    if (got < 0 || size == before) break; // nothing consumed: stop, never spin
                    if (got > 0) ump_in(cb, user, ump, got / 4, t);
                }
            }
        }
    }
    pw_filter_queue_buffer(port, b);
}

// A whole SysEx (m1->sysex) into the sequence, if it fits in `max` bytes;
// else it waits for the next cycle's buffer (m1->ready).
static void midi1_flush(struct spa_pod_builder *bld, struct pwn_midi1_out *m1, uint32_t max) {
    if (64 + m1->len + 16 > max) { // can never fit, even alone: dropped
        m1->len = 0;
        m1->ready = 0;
        return;
    }
    if (bld->state.offset + 64 + m1->len > max) {
        m1->ready = 1;
        return;
    }
    spa_pod_builder_control(bld, 0, SPA_CONTROL_Midi);
    spa_pod_builder_bytes(bld, m1->sysex, (uint32_t)m1->len);
    m1->len = 0;
    m1->ready = 0;
}

// One UMP message as MIDI 1.0 bytes, into the sequence: a SysEx collects in
// m1->sysex until its last packet, then goes out whole (F0 .. F7).
static void midi1_out(struct spa_pod_builder *bld, struct pwn_midi1_out *m1, uint32_t max,
                      const uint32_t *words, uint32_t n) {
    const uint32_t *u = words;
    size_t left = (size_t)n * 4;
    uint8_t bytes[16];
    int got = spa_ump_to_midi(&u, &left, bytes, sizeof bytes, &m1->state);
    if (got <= 0) return; // nothing MIDI 1.0 can say (UMP-only messages)
    if ((words[0] >> 28) != 0x3) { // not a SysEx: as it is
        spa_pod_builder_control(bld, 0, SPA_CONTROL_Midi);
        spa_pod_builder_bytes(bld, bytes, (uint32_t)got);
        return;
    }
    if (bytes[0] == 0xf0) { // a SysEx starts (or is all in this packet)
        m1->len = 0;
        m1->overflow = 0;
    }
    if (m1->len + (size_t)got > sizeof m1->sysex) m1->overflow = 1;
    else {
        memcpy(m1->sysex + m1->len, bytes, (size_t)got);
        m1->len += (size_t)got;
    }
    if (bytes[got - 1] != 0xf7) return; // more to come
    if (m1->overflow || m1->len == 0 || m1->sysex[0] != 0xf0) { // too long, or its start was lost
        m1->len = 0;
        m1->overflow = 0;
        return;
    }
    midi1_flush(bld, m1, max);
}

void pwn_midi_out(void *port, const struct pwn_callbacks *cb, void *user, struct pwn_midi1_out *m1) {
    struct pw_buffer *b = pw_filter_dequeue_buffer(port);
    if (b == NULL) return;
    struct spa_data *d = &b->buffer->datas[0];
    if (d->data == NULL) {
        pw_filter_queue_buffer(port, b);
        return;
    }
    struct spa_pod_builder bld = SPA_POD_BUILDER_INIT(d->data, d->maxsize);
    struct spa_pod_frame f;
    spa_pod_builder_push_sequence(&bld, &f, 0);
    if (m1 && m1->ready) midi1_flush(&bld, m1, d->maxsize); // last cycle's, didn't fit then
    uint32_t words[4];
    // room for one more control: its header, a bytes pod and 4 words, and the
    // sequence's end; a SysEx waiting for room stops it (order is kept)
    while (bld.state.offset + 64 <= d->maxsize && !(m1 && m1->ready)) {
        uint32_t n = cb->midi_out(user, words, 4);
        if (n == 0) break;
        if (m1) {
            midi1_out(&bld, m1, d->maxsize, words, n);
            continue;
        }
        spa_pod_builder_control(&bld, 0, SPA_CONTROL_UMP); // offset 0: the cycle's start
        spa_pod_builder_bytes(&bld, words, n * 4);
    }
    spa_pod_builder_pop(&bld, &f);
    d->chunk->offset = 0;
    d->chunk->size = bld.state.offset;
    d->chunk->stride = 1;
    pw_filter_queue_buffer(port, b);
}
