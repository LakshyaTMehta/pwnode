// The whole graph (graph.c): every node, port and link PipeWire's registry
// shows, with their properties, and links made and removed. Not a node: its
// own connection to the daemon (a patchbay, a manager). Graph.zig is the caller.
//
// Threads: `changed` runs on the graph's own main loop thread; every other
// function may be called from any thread (each takes the loop's lock).
// Includes no PipeWire headers (Zig translates it, see node.h).
#pragma once
#include <stddef.h>
#include <stdint.h>

enum pwn_graph_type { PWN_GRAPH_NODE, PWN_GRAPH_PORT, PWN_GRAPH_LINK };

struct pwn_graph;

// Connects (remote NULL: the default, PIPEWIRE_REMOTE) and reads the registry
// through once: when it returns, every object already there is known.
// `changed(user)` runs whenever an object comes or goes after that (debounce
// it: a node arriving brings its ports one by one). NULL on failure.
struct pwn_graph *pwn_graph_start(const char *remote, void (*changed)(void *user), void *user);
void pwn_graph_stop(struct pwn_graph *g);

// Calls visit once per known object, lock held (visit must not call back into
// the graph). keys/values: its properties, `n` of them, valid during the call.
void pwn_graph_visit(struct pwn_graph *g,
                     void (*visit)(void *user, int type, uint32_t id, size_t n,
                                   const char *const *keys, const char *const *values),
                     void *user);

// Links output port `out_port` (of node `out_node`) to input port `in_port`
// (of `in_node`). linger: the link outlives this connection (a patchbay's links
// stay when it quits). Waits for the daemon's answer: the new link's id (>= 0)
// or a negative errno (-EEXIST: already linked).
int pwn_graph_link(struct pwn_graph *g, uint32_t out_node, uint32_t out_port,
                   uint32_t in_node, uint32_t in_port, int linger);

// Asks the daemon to destroy object `id` (a link). 0 once sent; it is gone
// when `changed` reports it.
int pwn_graph_destroy(struct pwn_graph *g, uint32_t id);

// False once the connection to the daemon broke (the daemon restarted): stop
// the graph and start a new one.
int pwn_graph_connected(struct pwn_graph *g);
