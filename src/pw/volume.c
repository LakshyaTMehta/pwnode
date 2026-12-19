// A node's volume as PipeWire's Props: `volume` (master), `mute` and
// `channelVolumes` (one, mono), which is what WirePlumber's mixer API (wpctl)
// and pipewire-pulse (pavucontrol, apps) set. Linear amplitudes, as PipeWire
// keeps them; the cubic scale sliders show is theirs.
#include "volume.h"
#include <math.h>
#include <spa/param/audio/raw.h>
#include <spa/param/param.h>
#include <spa/param/props.h>
#include <spa/pod/builder.h>
#include <spa/pod/iter.h>

#define MAX_VOLUME 10.0f // +20 dB, as PipeWire's adapters allow

uint32_t pwn_volume_params(struct spa_pod_builder *b, const struct spa_pod **params, const struct pwn_volume *v) {
    uint32_t n = 0;
    params[n++] = spa_pod_builder_add_object(b,
        SPA_TYPE_OBJECT_PropInfo, SPA_PARAM_PropInfo,
        SPA_PROP_INFO_id, SPA_POD_Id(SPA_PROP_volume),
        SPA_PROP_INFO_description, SPA_POD_String("Volume"),
        SPA_PROP_INFO_type, SPA_POD_CHOICE_RANGE_Float(1.0f, 0.0f, MAX_VOLUME));
    params[n++] = spa_pod_builder_add_object(b,
        SPA_TYPE_OBJECT_PropInfo, SPA_PARAM_PropInfo,
        SPA_PROP_INFO_id, SPA_POD_Id(SPA_PROP_mute),
        SPA_PROP_INFO_description, SPA_POD_String("Mute"),
        SPA_PROP_INFO_type, SPA_POD_CHOICE_Bool(false));
    params[n++] = spa_pod_builder_add_object(b,
        SPA_TYPE_OBJECT_PropInfo, SPA_PARAM_PropInfo,
        SPA_PROP_INFO_id, SPA_POD_Id(SPA_PROP_channelVolumes),
        SPA_PROP_INFO_description, SPA_POD_String("Channel Volumes"),
        SPA_PROP_INFO_type, SPA_POD_CHOICE_RANGE_Float(1.0f, 0.0f, MAX_VOLUME),
        SPA_PROP_INFO_container, SPA_POD_Id(SPA_TYPE_Array));
    float channel = v->channel;
    uint32_t position = SPA_AUDIO_CHANNEL_MONO;
    params[n++] = spa_pod_builder_add_object(b,
        SPA_TYPE_OBJECT_Props, SPA_PARAM_Props,
        SPA_PROP_volume, SPA_POD_Float(v->volume),
        SPA_PROP_mute, SPA_POD_Bool(v->mute),
        SPA_PROP_channelVolumes, SPA_POD_Array(sizeof(float), SPA_TYPE_Float, 1, &channel),
        SPA_PROP_channelMap, SPA_POD_Array(sizeof(uint32_t), SPA_TYPE_Id, 1, &position));
    return n;
}

bool pwn_volume_parse(const struct spa_pod *param, struct pwn_volume *v) {
    if (param == NULL || !spa_pod_is_object_type(param, SPA_TYPE_OBJECT_Props)) return false;
    struct pwn_volume old = *v;
    const struct spa_pod_object *obj = (const struct spa_pod_object *)param;
    const struct spa_pod_prop *prop;
    SPA_POD_OBJECT_FOREACH(obj, prop) {
        switch (prop->key) {
        case SPA_PROP_volume: {
            float f;
            if (spa_pod_get_float(&prop->value, &f) == 0) v->volume = SPA_CLAMPF(f, 0.0f, MAX_VOLUME);
            break;
        }
        case SPA_PROP_mute: {
            bool m;
            if (spa_pod_get_bool(&prop->value, &m) == 0) v->mute = m;
            break;
        }
        case SPA_PROP_channelVolumes: {
            float vols[64];
            uint32_t got = spa_pod_copy_array(&prop->value, SPA_TYPE_Float, vols, 64);
            if (got > 0) v->channel = SPA_CLAMPF(vols[0], 0.0f, MAX_VOLUME);
            break;
        }
        }
    }
    return old.volume != v->volume || old.channel != v->channel || old.mute != v->mute;
}

float pwn_volume_gain(const struct pwn_volume *v) {
    return v->mute ? 0.0f : v->volume * v->channel;
}
