#include <pthread.h>
#include "clua_shim.h"
#include "clua_stack.h"
#include "lstate.h"

/* #3544: how low the stack of the running system thread may get. In a file of its own: Lua's files ask the system for
** POSIX names only (lprefix.h), and these two are not among them. */
static const char *stack_quarter(void) {
    pthread_t self = pthread_self();
    size_t size = pthread_get_stacksize_np(self);
    return (const char *)pthread_get_stackaddr_np(self) - size + size / 4;
}

/* Called whenever the host enters Lua (luaD_rawrunprotected): a state may be used on another thread each time. */
void luaE_setcstack(lua_State *L) {
    G(L)->cstackfloor = stack_quarter() + LUAI_CSTACKLEAF;
}

size_t clua_stack_left(void) {
    const char *here = (const char *)__builtin_frame_address(0);
    const char *quarter = stack_quarter();
    return here > quarter ? (size_t)(here - quarter) : 0;
}

size_t clua_json_depth(const char *s, size_t len) {
    size_t depth = 0, deepest = 0, i;
    int text = 0;
    for (i = 0; i < len; i++) {
        char c = s[i];
        if (text) {
            if (c == '\\')
                i++; /* what it escapes; past the end the loop is over */
            else if (c == '"')
                text = 0;
        } else if (c == '"') {
            text = 1;
        } else if (c == '[' || c == '{') {
            if (++depth > deepest)
                deepest = depth;
        } else if ((c == ']' || c == '}') && depth > 0) {
            depth--;
        }
    }
    return deepest;
}
