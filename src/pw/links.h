// Who is linked to the node's ports (links.c), for node.c: PipeWire's
// registry, kept as tables of nodes, ports and links. Not part of the API Zig
// sees (node.h has pwn_peer). Main loop thread only (callers hold its lock).
#pragma once
#include <stddef.h>
#include <stdint.h>

struct pw_core;
struct pwn_links;

// Starts following the registry; `changed(user)` runs (main loop thread)
// whenever a link into or out of node `*our_node` comes or goes.
struct pwn_links *pwn_links_start(struct pw_core *core, const uint32_t *our_node,
                                  void (*changed)(void *user), void *user);
void pwn_links_stop(struct pwn_links *l);

// The name of a node linked into our input port `port` (its port.name) into
// buf; 0, or -1 when nothing is linked there (or it isn't known yet).
int pwn_links_peer(struct pwn_links *l, uint32_t our_node, const char *port, char *buf, size_t len);
