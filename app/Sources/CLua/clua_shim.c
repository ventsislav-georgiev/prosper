#include <limits.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "clua_shim.h"
#include "clua_stack.h"
#include "lstate.h"  /* #1126: L->allowhook */
#include "ldebug.h"  /* #1145: luaG_runerror */
#include "lstring.h" /* #3572: luaS_hash */
#include "ltable.h"  /* #3552: luaH_realasize */

/* R1154-1: every top-level call passes no message handler (msgh 0). A handler would run on every error with the memory
** cap and the budget still on. Lua 5.4.9 allocates nothing after the unwind (luaD_seterrorobj copies the error value;
** luaD_errerr makes "error in error handling" before its throw); a handler must not be added here without re-checking
** that, or without switching the cap off before the error object is set. */
int clua_pcall(lua_State *L, int nargs, int nresults, int msgh) {
    return lua_pcall(L, nargs, nresults, msgh);
}

void clua_pop(lua_State *L, int n) {
    lua_pop(L, n);
}

void clua_pushcfunction(lua_State *L, lua_CFunction f) {
    lua_pushcfunction(L, f);
}

const char *clua_tostring(lua_State *L, int idx) {
    return lua_tostring(L, idx);
}

int clua_isfunction(lua_State *L, int idx) {
    return lua_isfunction(L, idx);
}

int clua_isnil(lua_State *L, int idx) {
    return lua_isnil(L, idx);
}

int clua_upvalueindex(int i) {
    return lua_upvalueindex(i);
}

/* R1145-1 (#1166): the counter of a state made by clua_newstate; NULL for any other (luaL_newstate's ud is not one). */
static clua_mem *counter_of(lua_State *L) {
    return G(L)->frealloc == clua_mem_alloc ? (clua_mem *)G(L)->ud : NULL;
}

/* #3523: the stop flag and the clock. Release and acquire: what the stopping thread wrote before is seen after. */
struct clua_stop { _Atomic(int) on; };

clua_stop *clua_stop_new(void) {
    clua_stop *s = (clua_stop *)malloc(sizeof *s);
    if (s != NULL)
        atomic_init(&s->on, 0);
    return s;
}

void clua_stop_free(clua_stop *s) { free(s); }
void clua_stop_set(clua_stop *s, int on) { atomic_store_explicit(&s->on, on, memory_order_release); }
int clua_stop_get(const clua_stop *s) { return atomic_load_explicit(&s->on, memory_order_acquire); }
static uint64_t clock_of(const clua_mem *m) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + m->skew; }
uint64_t clua_clock_now(lua_State *L) {
    clua_mem *m = counter_of(L);
    return m != NULL ? clock_of(m) : 0;
}

static const char *end_words(clua_mem *m) {
    switch (m != NULL ? m->reason : CLUA_END_BUDGET) {
    case CLUA_END_STOP: return "stopped by the host";
    case CLUA_END_CLOCK: return "time limit exceeded";
    default: return "execution budget exceeded";
    }
}

/* #1126: the per-call instruction budget. ldebug.c counts every thread against the main thread's
** count, so arming the main thread arms the whole state. Both hooks run inside a host call, on the
** thread that call runs on (the extension's lane or the main thread), and touch only L's own state. */
static void budget_spent(lua_State *L, lua_Debug *ar) {
    (void)ar;
    /* luaD_hook turned hooks off for this thread and the raise skips its restore: turn them back on, so a
       message handler run by the raise and the close handlers of a coroutine it ends are counted too. */
    L->allowhook = 1;
    lua_pushstring(L, end_words(counter_of(L)));
    lua_error(L); /* longjmp, does not return */
}

/* Sticky: from now on every instruction in any thread raises again, so a pcall cannot go on. The first cause stays. */
static void end_call(lua_State *main, clua_mem *m, int reason) {
    if (m != NULL && lua_gethook(main) != budget_spent)
        m->reason = reason;
    lua_sethook(main, budget_spent, LUA_MASKCOUNT, 1);
}

/* #3523: 1 if a watched call is over, by what ended it before or by a look at the flag and the clock now. Never raises. */
static int watch_over(clua_mem *m) {
    if (m->stop == NULL && m->deadline == 0)
        return 0;
    if (lua_gethook(m->main) == budget_spent)
        return 1;
    if (m->stop != NULL && clua_stop_get(m->stop))
        end_call(m->main, m, CLUA_END_STOP);
    else if (m->deadline != 0 && (m->waits > 0 ? m->waitstart : clock_of(m)) >= m->deadline)
        end_call(m->main, m, CLUA_END_CLOCK);
    else
        return 0;
    return 1;
}

/* L may be a coroutine; it inherited this hook from the thread that created it, perhaps in an earlier call: what is
** watched now is read from the counter, never from which hook is set. */
static void budget_hook(lua_State *L, lua_Debug *ar) {
    clua_mem *m = counter_of(L);
    lua_State *main = G(L)->mainthread;
    if (m != NULL && !watch_over(m) && m->left > 0) { /* only a step of a watched call: the budget goes on */
        int next = m->left < CLUA_WATCH_STEP ? m->left : CLUA_WATCH_STEP;
        m->left -= next;
        lua_sethook(main, budget_hook, LUA_MASKCOUNT, next);
        return;
    }
    end_call(main, m, CLUA_END_BUDGET);
    budget_spent(L, ar);
}

/* #1154: one budget per outermost call. A call made from inside a host call finds the hook set and leaves it, so it
** runs on the outer count, and a spent budget stays spent; only the call that armed the budget removes it. */
int clua_budget_arm(lua_State *L, int count) {
    clua_mem *m = counter_of(L);
    if (lua_gethook(L) != NULL)
        return 0;
    if (count < 1)
        count = 1; /* 0 or less would never fire */
    lua_sethook(L, budget_hook, LUA_MASKCOUNT, count);
    if (m != NULL) {
        m->work = 0; /* #1145: the library-work limit goes with the budget (the one reset: each call its own limit) */
        m->worklimit = (size_t)count * CLUA_WORK_PER_INSTRUCTION;
        m->worknext = m->worklimit;
        m->reason = CLUA_END_BUDGET;
    }
    return 1;
}

int clua_budget_disarm(lua_State *L, int armed) {
    clua_mem *m = counter_of(L);
    int spent = lua_gethook(L) == budget_spent;
    if (armed) {
        lua_sethook(L, NULL, 0, 0);
        if (m != NULL) {
            m->worklimit = 0; /* nothing is charged outside an armed call */
            m->worknext = 0;
            m->left = 0;
            m->stop = NULL;
            m->deadline = 0;
            m->waits = 0;
        }
    }
    return spent;
}

/* #3523: split the armed count into steps; together they are the budget to the instruction. */
void clua_watch(lua_State *L, clua_stop *stop, uint64_t deadline) {
    clua_mem *m = counter_of(L);
    int count = lua_gethookcount(L);
    if (m == NULL || lua_gethook(L) != budget_hook || (stop == NULL && deadline == 0))
        return;
    m->stop = stop;
    m->deadline = deadline;
    if (count > CLUA_WATCH_STEP) {
        m->left = count - CLUA_WATCH_STEP;
        lua_sethook(L, budget_hook, LUA_MASKCOUNT, CLUA_WATCH_STEP);
    }
    if (m->worknext > CLUA_WATCH_WORK)
        m->worknext = CLUA_WATCH_WORK;
}

int clua_watch_look(lua_State *L) {
    clua_mem *m = counter_of(L);
    return m != NULL && watch_over(m);
}

int clua_end_reason(lua_State *L) {
    clua_mem *m = counter_of(L);
    return m != NULL ? m->reason : CLUA_END_BUDGET;
}

void clua_wait_begin(lua_State *L) {
    clua_mem *m = counter_of(L);
    if (m == NULL || m->deadline == 0 || m->waits == INT_MAX)
        return;
    if (m->waits++ == 0)
        m->waitstart = clock_of(m);
}

void clua_wait_end(lua_State *L) {
    clua_mem *m = counter_of(L);
    uint64_t waited;
    if (m == NULL || m->waits == 0 || --m->waits > 0)
        return;
    waited = clock_of(m) - m->waitstart;
    m->deadline = waited > UINT64_MAX - m->deadline ? UINT64_MAX : m->deadline + waited;
}

/* #1145, #3523: the charged work passed worknext. Over the limit the budget is spent; else a watched call looks at its
** flag and clock and the next look is set. 1 if the call is over. Never raises: the allocator calls it too. */
static int work_over(clua_mem *m) {
    if (m->work > m->worklimit) {
        end_call(m->main, m, CLUA_END_BUDGET);
        return 1;
    }
    if (watch_over(m))
        return 1; /* worknext stays passed, so the next charge that may raise does */
    m->worknext = m->worklimit - m->work > CLUA_WATCH_WORK ? m->work + CLUA_WATCH_WORK : m->worklimit;
    return 0;
}

/* #1145: library work. The raise happens inside a library function or a comparison instruction (both may raise
** there already) and leaves the budget spent exactly as budget_hook does. */
void clua_work(lua_State *L, size_t count, size_t weight) {
    clua_mem *m = counter_of(L);
    size_t units;
    if (m == NULL)
        return; /* a state not made by clua_newstate (luaL_newstate in ExtensionLuaSuiteTests): no counter */
    if (m->worklimit == 0 || !m->enforce)
        return; /* no armed call, or a host function is running (it must never raise) */
    units = weight != 0 && count > SIZE_MAX / weight ? SIZE_MAX : count * weight;
    /* #3536: work of this size would not hear the stop or the clock until it is done, so a watched call does not begin
       it. Charged nothing, and an error like any other: the script may catch it. A call that is over ends below. */
    if (units > CLUA_WATCH_ONE && (m->stop != NULL || m->deadline != 0) && !watch_over(m))
        luaG_runerror(L, "one call is too large");
    m->work = units > SIZE_MAX - m->work ? SIZE_MAX : m->work + units;
    if (m->work > m->worknext && work_over(m))
        luaG_runerror(L, "%s", end_words(m));
}

/* #1166: the counter whose cap was last turned on on this OS thread (the state whose Lua runs here), for charges
** made where no lua_State is at hand. Set by clua_mem_enforce and host_call's restore; cleared when that cap goes off
** again (clua_mem_enforce(L, 0)) and by clua_close. */
static _Thread_local clua_mem *thread_counter;
/* #3572: the state whose host function wants its walks charged too (clua_host_chains), else NULL. */
static _Thread_local clua_mem *host_counter;

void clua_host_chains(lua_State *L, int on) {
    host_counter = on ? counter_of(L) : NULL;
}

void clua_work_nostate(size_t count, size_t weight) {
    clua_mem *m = host_counter != NULL ? host_counter : thread_counter;
    size_t units;
    if (m == NULL || m->worklimit == 0 || (!m->enforce && m != host_counter))
        return; /* no armed call, or a host function is running */
    units = weight != 0 && count > SIZE_MAX / weight ? SIZE_MAX : count * weight;
    m->work = units > SIZE_MAX - m->work ? SIZE_MAX : m->work + units;
    if (m->work > m->worknext)
        work_over(m); /* the allocator's way: never raise here */
}

/* #3552: the charge of a host function that walks a table. clua_work does nothing there (a raise would unwind through
** Swift frames), so this one answers, and host_call or the next instruction raises once the host function is back. */
int clua_host_work(lua_State *L, size_t units) {
    clua_mem *m = counter_of(L);
    if (m == NULL || m->worklimit == 0)
        return 0;
    m->work = units > SIZE_MAX - m->work ? SIZE_MAX : m->work + units;
    return m->work > m->worknext && work_over(m);
}

void clua_host_refuse(lua_State *L, int why) {
    clua_mem *m = counter_of(L);
    if (m != NULL)
        m->hostrefused = why;
}

size_t clua_table_slots(lua_State *L, int idx) {
    const Table *t;
    if (lua_type(L, idx) != LUA_TTABLE)
        return 0;
    t = (const Table *)lua_topointer(L, idx);
    return (size_t)luaH_realasize(t) + (size_t)sizenode(t);
}

size_t clua_table_next(lua_State *L, int idx, size_t place) {
    Table *t;
    size_t asize, all;
    if (lua_type(L, idx) != LUA_TTABLE)
        return 0;
    t = (Table *)(uintptr_t)lua_topointer(L, idx);
    asize = luaH_realasize(t);
    all = asize + (size_t)sizenode(t);
    for (; place < all; place++) {
        StkId top = L->top.p;
        if (place < asize) {
            if (isempty(&t->array[place]))
                continue;
            setivalue(s2v(top), (lua_Integer)place + 1);
            setobj2s(L, top + 1, &t->array[place]);
        } else {
            Node *n = gnode(t, place - asize);
            if (isempty(gval(n)))
                continue;
            getnodekey(L, s2v(top), n);
            setobj2s(L, top + 1, gval(n));
        }
        L->top.p = top + 2;
        return place + 1;
    }
    return 0;
}

size_t clua_table_count(lua_State *L, int idx) {
    const Table *t;
    size_t i, n = 0, asize;
    if (lua_type(L, idx) != LUA_TTABLE)
        return 0;
    t = (const Table *)lua_topointer(L, idx);
    asize = luaH_realasize(t);
    for (i = 0; i < asize; i++)
        n += !isempty(&t->array[i]);
    for (i = 0; i < (size_t)sizenode(t); i++)
        n += !isempty(gval(gnode(t, i)));
    return n;
}

size_t clua_json_bytes(const char *s, size_t len) {
    size_t sum = len, i; /* at most 6 * len, and len is a live string: cannot wrap */
    for (i = 0; i < len; i++) {
        unsigned char c = (unsigned char)s[i];
        int two = (c == 34) | (c == 47) | (c == 92) | (c == 8) | (c == 9) | (c == 10) | (c == 12) | (c == 13);
        int six = (c < 32) & !two; /* written as \u00XX */
        sum += (size_t)(two + 5 * six);
    }
    return sum;
}

int clua_json_flatten(char *s, size_t len, unsigned char *objects, size_t *count, size_t *room) {
    enum { OPEN, COMMA, KEY, COLON, VALUE } last = VALUE; /* what came before, blanks left out */
    unsigned char kinds[CLUA_JSON_DEPTH + 1]; /* 1: this level is an object; level 0 is the text itself */
    size_t depth = 0, i, n = 0, sum = 0, longest = 0;
    int object = 0; /* kinds[depth] */
    kinds[0] = 0;
    for (i = 0; i < len; i++) {
        int first = object && last <= COMMA; /* only a key may stand here */
        switch (s[i]) {
        case ' ': case '\t': case '\n': case '\r':
            break;
        case '"': {
            size_t from = ++i, less = 0;
            for (; i < len && s[i] != '"'; i++) {
                if (s[i] == '\\') {
                    i++;
                    less += i < len && s[i] == 'u' ? 5 : 1;
                }
            }
            if (i >= len)
                return 0;
            if (i - from > less && i - from - less > longest)
                longest = i - from - less;
            last = first ? KEY : VALUE;
            break;
        }
        case '{': case '[':
            if (first || depth == CLUA_JSON_DEPTH)
                return 0;
            object = kinds[++depth] = s[i] == '{';
            s[i] = '[';
            sum += sizeof(Table);
            last = OPEN;
            break;
        case '}': case ']':
            if (depth == 0 || object != (s[i] == '}') || (object && (last == KEY || last == COLON))) /* a comma may: {"a":1,} is read */
                return 0;
            s[i] = ']';
            objects[n++] = (unsigned char)object; /* each has two bytes of the text at least: n stays within len / 2 */
            object = kinds[--depth];
            last = VALUE;
            break;
        case ',':
            if (object && last != VALUE)
                return 0;
            sum += object ? sizeof(Node) : sizeof(TValue);
            last = COMMA;
            break;
        case ':':
            if (!object || last != KEY)
                return 0;
            s[i] = ',';
            last = COLON;
            break;
        default: /* a part of a number, true, false or null, or nothing of JSON: Foundation sees which */
            if (first)
                return 0;
            last = VALUE;
        }
    }
    *count = n;
    *room = sum + longest; /* of the texts only one: Lua keeps equal ones once, long ones too now and then (luaS_new) */
    return depth == 0;
}

unsigned int clua_text_hash(lua_State *L, const char *s, size_t len) {
    return luaS_hash(s, len, G(L)->seed);
}

/* #1126: setmetatable without finalizers, which would run outside the per-call budget. */
int clua_sandbox_setmetatable(lua_State *L) {
    int t = lua_type(L, 2);
    luaL_checktype(L, 1, LUA_TTABLE);
    luaL_argexpected(L, t == LUA_TNIL || t == LUA_TTABLE, 2, "nil or table");
    if (t == LUA_TTABLE) {
        lua_pushliteral(L, "__gc");
        if (lua_rawget(L, 2) != LUA_TNIL) /* raw, as luaC_checkfinalizer (lgc.c) looks; false counts */
            return luaL_argerror(L, 2, "__gc is not available");
    }
    if (luaL_getmetafield(L, 1, "__metatable") != LUA_TNIL)
        return luaL_error(L, "cannot change a protected metatable");
    lua_settop(L, 2);
    lua_setmetatable(L, 1);
    return 1;
}

/* #1126: the collector stays the host's; a script may only read it. Other options do nothing. */
int clua_sandbox_collectgarbage(lua_State *L) {
    const char *opt = luaL_optstring(L, 1, "collect");
    if (strcmp(opt, "count") == 0)
        lua_pushnumber(L, (lua_Number)lua_gc(L, LUA_GCCOUNT) + (lua_Number)lua_gc(L, LUA_GCCOUNTB) / 1024);
    else if (strcmp(opt, "isrunning") == 0)
        lua_pushboolean(L, lua_gc(L, LUA_GCISRUNNING));
    else
        lua_pushinteger(L, 0);
    return 1;
}

/* #1127: the per-runtime memory cap. One clua_mem per state, reached through lua_getallocf. The allocator runs on the
** thread that makes the Lua API call (the runtime's own queue) and on the thread that closes the state; nothing else
** reads or writes these fields. 'enforce' is set by the host only around protected calls (clua_pcall, lua_load), so a
** refusal always becomes a Lua error there and never reaches the panic function. */
static clua_mem *mem_of(lua_State *L) {
    void *ud;
    lua_getallocf(L, &ud);
    return (clua_mem *)ud;
}

static void mem_lower(clua_mem *m, size_t by) {
    m->used = by < m->used ? m->used - by : 0; /* sizes come from Lua: never wrap below zero */
}

void *clua_mem_alloc(void *ud, void *ptr, size_t osize, size_t nsize) {
    clua_mem *m = (clua_mem *)ud;
    size_t old = ptr != NULL ? osize : 0; /* with ptr NULL, osize is a type tag, not a size (lua_Alloc, lmem.c) */
    void *p;
    if (nsize == 0) {
        free(ptr);
        mem_lower(m, old);
        return NULL;
    }
    if (nsize > old) {
        size_t grow = nsize - old;
        size_t room = m->cap > m->used ? m->cap - m->used : 0;
        if (grow > SIZE_MAX - m->used || (m->enforce && grow > room)) {
            m->refused = 1;
            return NULL; /* Lua: "not enough memory" for this call */
        }
    }
    p = realloc(ptr, nsize); /* a shrink is never refused */
    if (p == NULL)
        return NULL;
    if (nsize > old) {
        m->used += nsize - old; /* checked above: cannot wrap */
        if (m->used > m->peak)
            m->peak = m->used;
        /* #1145: a large growth is library work (a copy). An allocator cannot raise: the allocation stands, and once
           over the limit the budget is spent, so the next instruction of any thread raises (lua_sethook is safe
           from anywhere). */
        if (m->enforce && m->worklimit != 0 && nsize >= CLUA_WORK_ALLOC_MIN) {
            size_t units = nsize / CLUA_WORK_ALLOC_BYTES;
            m->work = units > SIZE_MAX - m->work ? SIZE_MAX : m->work + units;
            if (m->work > m->worknext)
                work_over(m);
        }
    } else {
        mem_lower(m, old - nsize);
    }
    return p;
}

/* What luaL_newstate's panic does (print, then Lua aborts); only a real out-of-memory outside a call reaches it. */
static int clua_panic(lua_State *L) {
    const char *msg = lua_type(L, -1) == LUA_TSTRING ? lua_tostring(L, -1) : "error object is not a string";
    lua_writestringerror("PANIC: unprotected error in call to Lua API (%s)\n", msg);
    return 0;
}

lua_State *clua_newstate(size_t cap) {
    clua_mem *m = (clua_mem *)calloc(1, sizeof *m);
    lua_State *L;
    if (m == NULL)
        return NULL;
    m->cap = cap;
    L = lua_newstate(clua_mem_alloc, m);
    if (L == NULL) {
        free(m);
        return NULL;
    }
    m->main = L;
    lua_atpanic(L, clua_panic); /* warnings stay off: no warnf, so warn() does nothing */
    return L;
}

void clua_close(lua_State *L) {
    clua_mem *m = mem_of(L);
    m->enforce = 0;
    if (thread_counter == m)
        thread_counter = NULL; /* #1166 */
    if (host_counter == m)
        host_counter = NULL; /* #3576: left set only by a raise through the host function (no memory) */
    lua_close(L);
    free(m);
}

clua_mem *clua_mem_of(lua_State *L) {
    return mem_of(L);
}

int clua_mem_enforce(lua_State *L, int on) {
    clua_mem *m = mem_of(L);
    int was = m->enforce;
    m->enforce = on;
    if (on)
        thread_counter = m; /* #1166 */
    else if (thread_counter == m)
        thread_counter = NULL; /* #1166: set only while its Lua runs, so a state closed elsewhere is never read */
    return was;
}

void clua_mem_settle(lua_State *L) {
    clua_mem *m = mem_of(L);
    if (m->refused) {
        m->refused = 0;
        lua_gc(L, LUA_GCCOLLECT); /* the refused call's garbage goes now, not at some later step */
    }
}

/* Host functions run with the cap off: a refusal inside one would unwind through Swift frames. Their pushes are
** counted, and a host call that leaves the runtime over its cap fails here, in C, once the host code has returned.
** This relies on f never raising a Lua error: a raise would skip the restore below and leave the cap off for the rest
** of that call (LuaRuntime.pcall still restores it when the call ends). True today: f is LuaRuntime's trampoline, the
** Swift host functions return a count and never call lua_error or luaL_error, a call back into the runtime goes
** through LuaRuntime.pcall (protected), and their pushes run uncapped, so only a real malloc failure could raise. */
static int host_call(lua_State *L) {
    clua_mem *m = mem_of(L);
    lua_CFunction f = lua_tocfunction(L, lua_upvalueindex(3));
    int was = m->enforce;
    int waits = m->waits;
    int refusedbefore = m->hostrefused; /* #3552: of the host function this call was made from, if any */
    int refused;
    int over;
    int n;
    m->enforce = 0;
    m->hostrefused = 0;
    n = f(L);
    refused = m->hostrefused;
    m->hostrefused = refusedbefore;
    while (m->waits > waits)
        clua_wait_end(L); /* #3523: a host function that left its wait open does not stop the clock for good */
    m->enforce = was;
    if (was)
        thread_counter = m; /* #1166: a call into another runtime made by f pointed it there */
    over = was && (m->used > m->cap || refused == CLUA_REFUSED_MEMORY);
    if (over)
        m->refused = 1;
    if (was && watch_over(m)) { /* #3523: stopped or out of time while the host worked: the script goes no further */
        lua_pushstring(L, end_words(m));
        return lua_error(L);
    }
    if (over) {
        lua_pushliteral(L, "not enough memory");
        return lua_error(L);
    }
    if (was && refused == CLUA_REFUSED_STACK) {
        lua_pushliteral(L, "C stack overflow"); /* #3544: as Lua says it */
        return lua_error(L);
    }
    if (was && (refused == CLUA_REFUSED_JSON_DEPTH || refused == CLUA_REFUSED_JSON_BYTES)) { /* #3576 */
        lua_pushstring(L, refused == CLUA_REFUSED_JSON_DEPTH ? "JSON nested too deep for this call" : "JSON too long for this call: at most 1 MB");
        return lua_error(L);
    }
    if (was && refused == CLUA_REFUSED_VALUES) {
        lua_pushfstring(L, "too many values for JSON: at most %d, and a table counts each time it is used", CLUA_JSON_VALUES);
        return lua_error(L);
    }
    return n;
}

void clua_pushhostfunction(lua_State *L, lua_CFunction f) {
    lua_pushcfunction(L, f);
    lua_pushcclosure(L, host_call, 3);
}

/* R1127-3: the host reads and writes globals raw, so no metamethod of the globals table runs outside a call. */
int clua_rawgetglobal(lua_State *L, const char *name) {
    int t;
    lua_rawgeti(L, LUA_REGISTRYINDEX, LUA_RIDX_GLOBALS);
    lua_pushstring(L, name);
    t = lua_rawget(L, -2);
    lua_remove(L, -2);
    return t;
}

void clua_rawsetglobal(lua_State *L, const char *name) {
    lua_rawgeti(L, LUA_REGISTRYINDEX, LUA_RIDX_GLOBALS);
    lua_pushstring(L, name);
    lua_rotate(L, -3, -1); /* value, G, name -> G, name, value */
    lua_rawset(L, -3);
    lua_pop(L, 1);
}
