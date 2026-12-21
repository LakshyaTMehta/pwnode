// The registry as tables: every node (its name), port (whose, its name and
// direction) and link (which ports of which nodes). Fixed tables, no
// allocation after start; an object beyond them is simply not known.
// (From cam-hub's links.c.)
#include "links.h"
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <pipewire/pipewire.h>

#define MAX_OBJECTS 1024

struct node_rec { uint32_t id; char name[64]; };
struct port_rec { uint32_t id; uint32_t node; bool in; char name[64]; };
struct link_rec { uint32_t id; uint32_t out_node; uint32_t in_node; uint32_t in_port; };

struct pwn_links {
    struct pw_registry *registry;
    struct spa_hook listener;
    const uint32_t *our_node;
    void (*changed)(void *user);
    void *user;
    struct node_rec nodes[MAX_OBJECTS];
    struct port_rec ports[MAX_OBJECTS];
    struct link_rec links[MAX_OBJECTS];
};

static uint32_t prop_u32(const struct spa_dict *props, const char *key) {
    const char *v = props ? spa_dict_lookup(props, key) : NULL;
    return v ? (uint32_t)strtoul(v, NULL, 10) : SPA_ID_INVALID;
}

static void copy(char *dst, size_t len, const char *src) {
    snprintf(dst, len, "%s", src ? src : "");
}

// A free slot in `table` (id 0 is the core, never kept), taken for `id_`.
#define TAKE(table, id_, slot)                                                     \
    do {                                                                           \
        for (size_t i_ = 0; i_ < MAX_OBJECTS; i_++)                                \
            if ((table)[i_].id == 0) { (slot) = &(table)[i_]; break; }             \
        if (slot) memset((slot), 0, sizeof *(slot)), (slot)->id = (id_);          \
    } while (0)

static bool ours(struct pwn_links *l, const struct link_rec *k) {
    uint32_t me = *l->our_node;
    return me != SPA_ID_INVALID && (k->in_node == me || k->out_node == me);
}

static void on_global(void *data, uint32_t id, uint32_t permissions, const char *type,
                      uint32_t version, const struct spa_dict *props) {
    (void)permissions; (void)version;
    struct pwn_links *l = data;
    if (strcmp(type, PW_TYPE_INTERFACE_Node) == 0) {
        struct node_rec *slot = NULL;
        TAKE(l->nodes, id, slot);
        if (slot) copy(slot->name, sizeof slot->name, props ? spa_dict_lookup(props, PW_KEY_NODE_NAME) : NULL);
    } else if (strcmp(type, PW_TYPE_INTERFACE_Port) == 0) {
        struct port_rec *slot = NULL;
        TAKE(l->ports, id, slot);
        if (!slot) return;
        const char *dir = props ? spa_dict_lookup(props, PW_KEY_PORT_DIRECTION) : NULL;
        slot->node = prop_u32(props, PW_KEY_NODE_ID);
        slot->in = dir && strcmp(dir, "in") == 0;
        copy(slot->name, sizeof slot->name, props ? spa_dict_lookup(props, PW_KEY_PORT_NAME) : NULL);
    } else if (strcmp(type, PW_TYPE_INTERFACE_Link) == 0) {
        struct link_rec *slot = NULL;
        TAKE(l->links, id, slot);
        if (!slot) return;
        slot->out_node = prop_u32(props, PW_KEY_LINK_OUTPUT_NODE);
        slot->in_node = prop_u32(props, PW_KEY_LINK_INPUT_NODE);
        slot->in_port = prop_u32(props, PW_KEY_LINK_INPUT_PORT);
        if (ours(l, slot) && l->changed) l->changed(l->user);
    }
}

static void on_global_remove(void *data, uint32_t id) {
    struct pwn_links *l = data;
    for (size_t i = 0; i < MAX_OBJECTS; i++) {
        if (l->nodes[i].id == id) l->nodes[i].id = 0;
        if (l->ports[i].id == id) l->ports[i].id = 0;
        if (l->links[i].id == id) {
            bool was_ours = ours(l, &l->links[i]);
            l->links[i].id = 0;
            if (was_ours && l->changed) l->changed(l->user);
        }
    }
}

static const struct pw_registry_events registry_events = {
    PW_VERSION_REGISTRY_EVENTS,
    .global = on_global,
    .global_remove = on_global_remove,
};

struct pwn_links *pwn_links_start(struct pw_core *core, const uint32_t *our_node,
                                  void (*changed)(void *user), void *user) {
    struct pwn_links *l = calloc(1, sizeof *l);
    if (l == NULL) return NULL;
    l->our_node = our_node;
    l->changed = changed;
    l->user = user;
    l->registry = pw_core_get_registry(core, PW_VERSION_REGISTRY, 0);
    if (l->registry == NULL) {
        free(l);
        return NULL;
    }
    pw_registry_add_listener(l->registry, &l->listener, &registry_events, l);
    return l;
}

void pwn_links_stop(struct pwn_links *l) {
    if (l == NULL) return;
    spa_hook_remove(&l->listener);
    pw_proxy_destroy((struct pw_proxy *)l->registry);
    free(l);
}

int pwn_links_peer(struct pwn_links *l, uint32_t our_node, const char *port, char *buf, size_t len) {
    if (l == NULL || our_node == SPA_ID_INVALID || len == 0) return -1;
    for (size_t k = 0; k < MAX_OBJECTS; k++) {
        const struct link_rec *link = &l->links[k];
        if (link->id == 0 || link->in_node != our_node) continue;
        for (size_t p = 0; p < MAX_OBJECTS; p++) {
            const struct port_rec *pr = &l->ports[p];
            if (pr->id != link->in_port || pr->id == 0 || !pr->in || strcmp(pr->name, port) != 0) continue;
            for (size_t n = 0; n < MAX_OBJECTS; n++) {
                if (l->nodes[n].id == link->out_node && l->nodes[n].name[0] != '\0') {
                    copy(buf, len, l->nodes[n].name);
                    return 0;
                }
            }
        }
    }
    return -1;
}
