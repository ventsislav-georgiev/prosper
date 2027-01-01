#ifndef CLUA_STACK_H
#define CLUA_STACK_H

#include <stddef.h>

/* #3544: what the running system thread's stack has left above its last quarter; 0 inside it. For host functions that go
** deep by themselves: Lua looks at the stack at each of its own calls (lstate.h, cstacklow), not at theirs. */
size_t clua_stack_left(void);

/* The stack one level of JSON takes at most: 1,140 bytes measured where Foundation reads an object (macOS 27), less where it
** writes one and in LuaRuntime's own two walks, a debug build included (LuaStackTests measures them). And some room. */
#define CLUA_STACK_JSON_LEVEL 1280

/* How deep the arrays and objects of a JSON text stand in each other. Never less than what a reader meets before it is
** done or finds a fault. */
size_t clua_json_depth(const char *s, size_t len);

/* For clua_host_refuse (clua_shim.h has 1 and 2): the stack does not hold what was asked for: "C stack overflow". */
#define CLUA_REFUSED_STACK 3
/* #3576: a JSON text the host function takes nests deeper, or is longer, than it reads. */
#define CLUA_REFUSED_JSON_DEPTH 4
#define CLUA_REFUSED_JSON_BYTES 5

#endif
