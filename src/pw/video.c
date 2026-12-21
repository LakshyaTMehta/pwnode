// Video ports: raw frames, one buffer per cycle when the peer sent one. A
// frame comes as one memory block holding every plane (a v4l2 camera) or a
// block per plane (a GStreamer feeder sends I420 as Y, U, V); PipeWire's
// buffer is only valid inside the cycle, so the callback copies it out.
#include "video.h"
#include <stdio.h>
#include <pipewire/pipewire.h>
#include <pipewire/filter.h>
#include <spa/param/video/format-utils.h>
#include <spa/param/video/type-info.h>
#include <spa/debug/types.h>
#include <spa/pod/builder.h>

static int our_format(uint32_t spa) {
    switch (spa) {
    case SPA_VIDEO_FORMAT_I420: return PWN_VIDEO_I420;
    case SPA_VIDEO_FORMAT_NV12: return PWN_VIDEO_NV12;
    case SPA_VIDEO_FORMAT_YUY2: return PWN_VIDEO_YUY2;
    case SPA_VIDEO_FORMAT_UYVY: return PWN_VIDEO_UYVY;
    case SPA_VIDEO_FORMAT_RGB:  return PWN_VIDEO_RGB;
    case SPA_VIDEO_FORMAT_BGRx: return PWN_VIDEO_BGRX;
    case SPA_VIDEO_FORMAT_RGBx: return PWN_VIDEO_RGBX;
    default: return PWN_VIDEO_UNKNOWN;
    }
}

const struct spa_pod *pwn_video_format(struct spa_pod_builder *b) {
    return spa_pod_builder_add_object(b,
        SPA_TYPE_OBJECT_Format, SPA_PARAM_EnumFormat,
        SPA_FORMAT_mediaType, SPA_POD_Id(SPA_MEDIA_TYPE_video),
        SPA_FORMAT_mediaSubtype, SPA_POD_Id(SPA_MEDIA_SUBTYPE_raw),
        SPA_FORMAT_VIDEO_format, SPA_POD_CHOICE_ENUM_Id(8,
            SPA_VIDEO_FORMAT_I420, SPA_VIDEO_FORMAT_I420, SPA_VIDEO_FORMAT_NV12,
            SPA_VIDEO_FORMAT_YUY2, SPA_VIDEO_FORMAT_UYVY, SPA_VIDEO_FORMAT_RGB,
            SPA_VIDEO_FORMAT_BGRx, SPA_VIDEO_FORMAT_RGBx),
        SPA_FORMAT_VIDEO_size, SPA_POD_CHOICE_RANGE_Rectangle(
            &SPA_RECTANGLE(640, 480), &SPA_RECTANGLE(1, 1), &SPA_RECTANGLE(4096, 4096)),
        SPA_FORMAT_VIDEO_framerate, SPA_POD_CHOICE_RANGE_Fraction(
            &SPA_FRACTION(30, 1), &SPA_FRACTION(0, 1), &SPA_FRACTION(120, 1)));
}

void pwn_video_param(struct pw_filter *filter, void *port, struct pwn_video_port *v,
                     const struct spa_pod *param, const char *name, int debug) {
    v->format = PWN_VIDEO_UNKNOWN;
    if (param == NULL) return;
    uint32_t media_type, media_subtype;
    struct spa_video_info_raw info;
    if (spa_format_parse(param, &media_type, &media_subtype) < 0) return;
    if (media_type != SPA_MEDIA_TYPE_video || media_subtype != SPA_MEDIA_SUBTYPE_raw) return;
    if (spa_format_video_raw_parse(param, &info) < 0) return;
    v->width = info.size.width;
    v->height = info.size.height;
    v->format = our_format(info.format);
    if (debug) {
        const char *f = spa_debug_type_find_short_name(spa_type_video_format, info.format);
        fprintf(stderr, "node: %s: video %s %ux%u\n", name, f ? f : "?", v->width, v->height);
    }

    uint8_t buf[256];
    struct spa_pod_builder b = SPA_POD_BUILDER_INIT(buf, sizeof buf);
    const struct spa_pod *params[1];
    params[0] = spa_pod_builder_add_object(&b,
        SPA_TYPE_OBJECT_ParamBuffers, SPA_PARAM_Buffers,
        SPA_PARAM_BUFFERS_buffers, SPA_POD_CHOICE_RANGE_Int(4, 2, 16),
        SPA_PARAM_BUFFERS_blocks, SPA_POD_CHOICE_RANGE_Int(1, 1, 4),
        SPA_PARAM_BUFFERS_dataType, SPA_POD_CHOICE_FLAGS_Int((1 << SPA_DATA_MemPtr) | (1 << SPA_DATA_MemFd)));
    pw_filter_update_params(filter, port, params, 1);
}

void pwn_video_in(void *port, const struct pwn_video_port *v, const struct pwn_callbacks *cb,
                  void *user, uint64_t nsec) {
    struct pw_buffer *b = pw_filter_dequeue_buffer(port);
    if (b == NULL) return;
    struct pwn_video_frame f = { .format = v->format, .width = v->width, .height = v->height };
    uint32_t n = b->buffer->n_datas < 4 ? b->buffer->n_datas : 4;
    for (uint32_t k = 0; k < n; k++) {
        struct spa_data *d = &b->buffer->datas[k];
        if (d->data == NULL || d->chunk->size == 0) break;
        // a chunk claiming more than its block holds is cut to the block
        uint32_t off = d->chunk->offset % (d->maxsize ? d->maxsize : 1);
        uint32_t size = d->chunk->size;
        if (size > d->maxsize - off) size = d->maxsize - off;
        f.data[k] = (const uint8_t *)d->data + off;
        f.size[k] = size;
        f.stride[k] = d->chunk->stride;
        f.blocks = k + 1;
    }
    if (f.blocks > 0 && f.format != PWN_VIDEO_UNKNOWN && cb->video_in) cb->video_in(user, &f, nsec);
    pw_filter_queue_buffer(port, b);
}
