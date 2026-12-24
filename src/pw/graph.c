// The whole graph: PipeWire's registry, every node, port and link with its
// properties. Nodes and links are also bound, for their full properties (a
// node's node.autoconnect isn't in the registry's) and their state, kept as
// the extra properties pwn.state and pwn.error. A list of objects on the heap,
// changed only on the graph's main loop thread, read under its lock.
#include "graph.h"
#include <errno.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <pipewire/pipewire.h>

#define LINK_TIMEOUT_S 5
#define MAX_PROPS 256

struct obj {
    struct spa_list link;
    struct pwn_graph *g;
    uint32_t id;
    int type; // enum pwn_graph_type
    struct pw_properties *props;
    struct pw_proxy *proxy; // nodes and links: bound for their info; else NULL
    struct spa_hook proxy_listener, object_listener;
};

// A link being made: the daemon's answer, for pwn_graph_link
struct making {
    struct pwn_graph *g;
    struct pw_proxy *proxy;
    struct spa_hook listener;
    uint32_t id; // the new link's, once bound
    int res;     // 0 while waiting; 1 bound; < 0 failed
};

// A link made without linger: it lives as long as its proxy, until stop
struct kept {
    struct spa_list link;
    struct pw_proxy *proxy;
};

struct pwn_graph {
    struct pw_thread_loop *loop;
    struct pw_context *context;
    struct pw_core *core;
    struct pw_registry *registry;
    struct spa_hook core_listener, registry_listener;
    struct spa_list objects, kept;
    void (*changed)(void *user);
    void *user;
    int sync_seq;
    bool ready, connected;
};

static void notify(struct pwn_graph *g) {
    if (g->ready && g->changed) g->changed(g->user);
}

static struct obj *find(struct pwn_graph *g, uint32_t id) {
    struct obj *o;
    spa_list_for_each(o, &g->objects, link)
        if (o->id == id) return o;
    return NULL;
}

// A bound node's or link's info: its full properties, and its state
static void set_state(struct obj *o, const char *state, const char *error) {
    pw_properties_set(o->props, "pwn.state", state);
    pw_properties_set(o->props, "pwn.error", error);
}

static void on_node_info(void *data, const struct pw_node_info *info) {
    struct obj *o = data;
    if (info->change_mask & PW_NODE_CHANGE_MASK_PROPS && info->props)
        pw_properties_update(o->props, info->props);
    if (info->change_mask & PW_NODE_CHANGE_MASK_STATE)
        set_state(o, pw_node_state_as_string(info->state), info->error);
    notify(o->g);
}

static void on_link_info(void *data, const struct pw_link_info *info) {
    struct obj *o = data;
    if (info->change_mask & PW_LINK_CHANGE_MASK_PROPS && info->props)
        pw_properties_update(o->props, info->props);
    if (info->change_mask & PW_LINK_CHANGE_MASK_STATE)
        set_state(o, pw_link_state_as_string(info->state), info->error);
    notify(o->g);
}

static const struct pw_node_events node_events = { PW_VERSION_NODE_EVENTS, .info = on_node_info };
static const struct pw_link_events link_events = { PW_VERSION_LINK_EVENTS, .info = on_link_info };

static void obj_free(struct obj *o) {
    spa_list_remove(&o->link);
    if (o->proxy) {
        spa_hook_remove(&o->object_listener);
        pw_proxy_destroy(o->proxy);
    }
    pw_properties_free(o->props);
    free(o);
}

static void on_global(void *data, uint32_t id, uint32_t permissions, const char *type,
                      uint32_t version, const struct spa_dict *props) {
    (void)permissions; (void)version;
    struct pwn_graph *g = data;
    int t;
    if (strcmp(type, PW_TYPE_INTERFACE_Node) == 0) t = PWN_GRAPH_NODE;
    else if (strcmp(type, PW_TYPE_INTERFACE_Port) == 0) t = PWN_GRAPH_PORT;
    else if (strcmp(type, PW_TYPE_INTERFACE_Link) == 0) t = PWN_GRAPH_LINK;
    else return;

    struct obj *o = calloc(1, sizeof *o);
    if (o == NULL) return;
    o->g = g;
    o->id = id;
    o->type = t;
    o->props = props ? pw_properties_new_dict(props) : pw_properties_new(NULL, NULL);
    if (o->props == NULL) {
        free(o);
        return;
    }
    if (t == PWN_GRAPH_NODE) {
        o->proxy = pw_registry_bind(g->registry, id, PW_TYPE_INTERFACE_Node, PW_VERSION_NODE, 0);
        if (o->proxy) pw_node_add_listener((struct pw_node *)o->proxy, &o->object_listener, &node_events, o);
    } else if (t == PWN_GRAPH_LINK) {
        o->proxy = pw_registry_bind(g->registry, id, PW_TYPE_INTERFACE_Link, PW_VERSION_LINK, 0);
        if (o->proxy) pw_link_add_listener((struct pw_link *)o->proxy, &o->object_listener, &link_events, o);
    }
    spa_list_append(&g->objects, &o->link);
    notify(g);
}

static void on_global_remove(void *data, uint32_t id) {
    struct pwn_graph *g = data;
    struct obj *o = find(g, id);
    if (o == NULL) return;
    obj_free(o);
    notify(g);
}

static const struct pw_registry_events registry_events = {
    PW_VERSION_REGISTRY_EVENTS,
    .global = on_global,
    .global_remove = on_global_remove,
};

static void on_core_done(void *data, uint32_t id, int seq) {
    struct pwn_graph *g = data;
    if (id == PW_ID_CORE && seq == g->sync_seq) pw_thread_loop_signal(g->loop, false);
}

static void on_core_error(void *data, uint32_t id, int seq, int res, const char *message) {
    (void)seq; (void)message;
    struct pwn_graph *g = data;
    if (id == PW_ID_CORE && res == -EPIPE) {
        g->connected = false;
        pw_thread_loop_signal(g->loop, false);
        notify(g);
    }
}

static const struct pw_core_events core_events = {
    PW_VERSION_CORE_EVENTS,
    .done = on_core_done,
    .error = on_core_error,
};

struct pwn_graph *pwn_graph_start(const char *remote, void (*changed)(void *user), void *user) {
    pw_init(NULL, NULL);
    struct pwn_graph *g = calloc(1, sizeof *g);
    if (g == NULL) return NULL;
    spa_list_init(&g->objects);
    spa_list_init(&g->kept);
    g->changed = changed;
    g->user = user;

    g->loop = pw_thread_loop_new("pwn-graph", NULL);
    if (g->loop == NULL) goto fail;
    g->context = pw_context_new(pw_thread_loop_get_loop(g->loop), NULL, 0);
    if (g->context == NULL) goto fail;
    if (pw_thread_loop_start(g->loop) < 0) goto fail;

    pw_thread_loop_lock(g->loop);
    struct pw_properties *p = remote ? pw_properties_new(PW_KEY_REMOTE_NAME, remote, NULL) : NULL;
    g->core = pw_context_connect(g->context, p, 0);
    if (g->core == NULL) {
        pw_thread_loop_unlock(g->loop);
        goto fail;
    }
    g->connected = true;
    pw_core_add_listener(g->core, &g->core_listener, &core_events, g);
    g->registry = pw_core_get_registry(g->core, PW_VERSION_REGISTRY, 0);
    pw_registry_add_listener(g->registry, &g->registry_listener, &registry_events, g);

    // Two round trips: the first brings every global (and binds the nodes and
    // links), the second their info
    for (int i = 0; i < 2 && g->connected; i++) {
        g->sync_seq = pw_core_sync(g->core, PW_ID_CORE, g->sync_seq);
        pw_thread_loop_timed_wait(g->loop, LINK_TIMEOUT_S);
    }
    g->ready = g->connected;
    pw_thread_loop_unlock(g->loop);
    if (!g->ready) goto fail;
    return g;

fail:
    pwn_graph_stop(g);
    return NULL;
}

void pwn_graph_stop(struct pwn_graph *g) {
    if (g == NULL) return;
    if (g->loop) pw_thread_loop_lock(g->loop);
    g->changed = NULL;
    struct obj *o, *t;
    spa_list_for_each_safe(o, t, &g->objects, link) obj_free(o);
    struct kept *k, *kt;
    spa_list_for_each_safe(k, kt, &g->kept, link) {
        spa_list_remove(&k->link);
        pw_proxy_destroy(k->proxy);
        free(k);
    }
    if (g->registry) {
        spa_hook_remove(&g->registry_listener);
        pw_proxy_destroy((struct pw_proxy *)g->registry);
    }
    if (g->core) {
        spa_hook_remove(&g->core_listener);
        pw_core_disconnect(g->core);
    }
    if (g->loop) {
        pw_thread_loop_unlock(g->loop);
        pw_thread_loop_stop(g->loop);
    }
    if (g->context) pw_context_destroy(g->context);
    if (g->loop) pw_thread_loop_destroy(g->loop);
    free(g);
}

void pwn_graph_visit(struct pwn_graph *g,
                     void (*visit)(void *user, int type, uint32_t id, size_t n,
                                   const char *const *keys, const char *const *values),
                     void *user) {
    const char *keys[MAX_PROPS], *values[MAX_PROPS];
    pw_thread_loop_lock(g->loop);
    struct obj *o;
    spa_list_for_each(o, &g->objects, link) {
        size_t n = 0;
        const struct spa_dict_item *it;
        spa_dict_for_each(it, &o->props->dict) {
            if (n == MAX_PROPS) break;
            keys[n] = it->key;
            values[n] = it->value;
            n++;
        }
        visit(user, o->type, o->id, n, keys, values);
    }
    pw_thread_loop_unlock(g->loop);
}

static void on_making_bound(void *data, uint32_t global_id) {
    struct making *m = data;
    m->id = global_id;
    m->res = 1;
    pw_thread_loop_signal(m->g->loop, false);
}

static void on_making_error(void *data, int seq, int res, const char *message) {
    (void)seq; (void)message;
    struct making *m = data;
    m->res = res < 0 ? res : -EIO;
    pw_thread_loop_signal(m->g->loop, false);
}

static const struct pw_proxy_events making_events = {
    PW_VERSION_PROXY_EVENTS,
    .bound = on_making_bound,
    .error = on_making_error,
};

int pwn_graph_link(struct pwn_graph *g, uint32_t out_node, uint32_t out_port,
                   uint32_t in_node, uint32_t in_port, int linger) {
    char on[16], op[16], in[16], ip[16];
    snprintf(on, sizeof on, "%u", out_node);
    snprintf(op, sizeof op, "%u", out_port);
    snprintf(in, sizeof in, "%u", in_node);
    snprintf(ip, sizeof ip, "%u", in_port);
    struct pw_properties *props = pw_properties_new(
        PW_KEY_LINK_OUTPUT_NODE, on, PW_KEY_LINK_OUTPUT_PORT, op,
        PW_KEY_LINK_INPUT_NODE, in, PW_KEY_LINK_INPUT_PORT, ip,
        PW_KEY_OBJECT_LINGER, linger ? "true" : "false", NULL);
    if (props == NULL) return -ENOMEM;

    pw_thread_loop_lock(g->loop);
    if (!g->connected) {
        pw_thread_loop_unlock(g->loop);
        pw_properties_free(props);
        return -EPIPE;
    }
    struct making m = { .g = g };
    m.proxy = pw_core_create_object(g->core, "link-factory", PW_TYPE_INTERFACE_Link,
                                    PW_VERSION_LINK, &props->dict, 0);
    pw_properties_free(props);
    if (m.proxy == NULL) {
        pw_thread_loop_unlock(g->loop);
        return -errno;
    }
    pw_proxy_add_listener(m.proxy, &m.listener, &making_events, &m);
    while (m.res == 0 && g->connected)
        if (pw_thread_loop_timed_wait(g->loop, LINK_TIMEOUT_S) != 0) break;
    int res = m.res == 1 ? (int)m.id : m.res == 0 ? -ETIMEDOUT : m.res;
    spa_hook_remove(&m.listener);
    if (m.res == 1 && !linger) {
        struct kept *k = calloc(1, sizeof *k);
        if (k) {
            k->proxy = m.proxy;
            spa_list_append(&g->kept, &k->link);
            m.proxy = NULL;
        }
    }
    if (m.proxy) pw_proxy_destroy(m.proxy); // a lingering link stays
    pw_thread_loop_unlock(g->loop);
    return res;
}

int pwn_graph_destroy(struct pwn_graph *g, uint32_t id) {
    pw_thread_loop_lock(g->loop);
    int res = g->connected ? pw_registry_destroy(g->registry, id) : -EPIPE;
    pw_thread_loop_unlock(g->loop);
    return res < 0 ? res : 0;
}

int pwn_graph_connected(struct pwn_graph *g) {
    pw_thread_loop_lock(g->loop);
    int c = g->connected;
    pw_thread_loop_unlock(g->loop);
    return c;
}
