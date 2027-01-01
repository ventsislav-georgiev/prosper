#ifndef CLUA_SHIM_H
#define CLUA_SHIM_H

#include <stdint.h>
#include "lua.h"
#include "lauxlib.h"
#include "lualib.h"

/*
 * Non-macro wrappers around the parts of the Lua 5.4 C API that ship as
 * preprocessor macros (lua_pcall, lua_pop, lua_pushcfunction, lua_upvalueindex,
 * the LUA_MASK* hook constants, …). Swift's C importer does not surface
 * function-like macros, so the Lua runtime wrapper calls these instead.
 * See docs/ADR-002-extensibility.md.
 */

/* lua_pcall(L,n,r,m) -> lua_pcallk(L,n,r,m,0,NULL) */
int          clua_pcall(lua_State *L, int nargs, int nresults, int msgh);
/* lua_pop(L,n) -> lua_settop(L,-(n)-1) */
void         clua_pop(lua_State *L, int n);
/* lua_pushcfunction(L,f) -> lua_pushcclosure(L,f,0) */
void         clua_pushcfunction(lua_State *L, lua_CFunction f);
/* lua_tostring(L,i) -> lua_tolstring(L,i,NULL) */
const char  *clua_tostring(lua_State *L, int idx);
/* lua_isfunction / lua_isnil predicates (return 1/0) */
int          clua_isfunction(lua_State *L, int idx);
int          clua_isnil(lua_State *L, int idx);
/* lua_upvalueindex(i) — pseudo-index for the i-th C-closure upvalue. */
int          clua_upvalueindex(int i);
/* #1126: arm the per-call instruction budget on the main thread before a host call (a count below 1
** is taken as 1), disarm it after; disarm returns 1 if the budget is spent. #1154: arm returns 1 when it armed, 0 when
** a budget is already armed (a call from inside a host call runs on it); disarm removes the hook only when 'armed'. */
int          clua_budget_arm(lua_State *L, int count);
int          clua_budget_disarm(lua_State *L, int armed);
/* #1126: the sandbox's setmetatable (refuses a metatable with __gc) and collectgarbage (count and
** isrunning only; every other option does nothing and returns 0). */
int          clua_sandbox_setmetatable(lua_State *L);
int          clua_sandbox_collectgarbage(lua_State *L);

/* #3523: a flag any thread may set at any time; the thread that runs the state reads it. One atomic, nothing else is
** shared. lua_sethook from another thread would not do: it writes five fields of the state and walks its list of calls,
** both changed by the running thread without a lock (the manual allows it from a signal handler, which interrupts the
** thread that runs the state; a second thread runs beside it). */
typedef struct clua_stop clua_stop;
clua_stop   *clua_stop_new(void); /* NULL if out of memory */
void         clua_stop_free(clua_stop *s);
void         clua_stop_set(clua_stop *s, int on);
int          clua_stop_get(const clua_stop *s);

/* #3523: what ended an armed call before its time (clua_end_reason, read right after clua_budget_disarm). */
#define CLUA_END_BUDGET 0
#define CLUA_END_STOP   1
#define CLUA_END_CLOCK  2
/* Watch a stop flag (or NULL) and a deadline (or 0) for the call clua_budget_arm just armed; the budget stays the same.
** Both are looked at every CLUA_WATCH_STEP instructions, every CLUA_WATCH_WORK units of library work, and when a host
** function returns. Once seen, the call is over as it is when its budget is spent: every further instruction raises. */
void         clua_watch(lua_State *L, clua_stop *stop, uint64_t deadline);
/* Look now: 1 if the call is over. Always 0 when nothing is watched. Never raises. */
int          clua_watch_look(lua_State *L);
int          clua_end_reason(lua_State *L);
/* Nanoseconds of a clock that never goes back and stands still while the Mac sleeps. */
uint64_t     clua_clock_now(lua_State *L);
/* Time between the outermost begin and its end does not count. Nothing happens without a deadline or an open begin. */
void         clua_wait_begin(lua_State *L);
void         clua_wait_end(lua_State *L);
#define CLUA_WATCH_STEP 10000
#define CLUA_WATCH_WORK 1000000
/* #3536: the most units one charge of a watched call may ask for (about 0.1 s); above it clua_work raises "one call is
** too large" before the work begins. table.move: 2.6 million elements; string.format("%q"): 3.2 million bytes. */
#define CLUA_WATCH_ONE  128000000

/* #1127: the per-runtime memory cap. A counting lua_Alloc over realloc/free; growth past 'cap' is refused (NULL,
** which Lua turns into "not enough memory" for that call) only while 'enforce' is set. Touch it only on the thread
** that runs the state. */
typedef struct clua_mem {
    size_t used;    /* bytes in live blocks */
    size_t peak;    /* highest 'used' so far */
    size_t cap;     /* growth past this is refused while 'enforce' is set */
    int    enforce; /* set by the host around protected calls only */
    int    refused; /* a growth was refused since the last clua_mem_settle */
    int    hostrefused; /* #3552: CLUA_REFUSED_*: why the running host function gave up; 0: it did not */
    size_t work;      /* #1145: library work charged in the armed call, in units (clua_work) */
    size_t worklimit; /* #1145: units the armed call may charge; 0 when no budget is armed */
    lua_State *main;  /* the state's main thread, for the allocator's charge */
    /* #3523: the armed call's stop flag and clock; all 0 outside an armed call and when the host asked for neither */
    size_t worknext;     /* library work at which to look again (worklimit when nothing is watched) */
    int    left;         /* instructions of the budget beyond the ones the count hook waits for now */
    int    reason;       /* CLUA_END_*: what ended the call; the first cause stays */
    clua_stop *stop;     /* borrowed: the host keeps it alive for as long as the state */
    uint64_t deadline;   /* clua_clock_now() at which the call ends; 0: none */
    int    waits;        /* open clua_wait_begin calls */
    uint64_t waitstart;  /* when the outermost of them began */
    uint64_t skew;       /* added to this state's clock; only test rows set it, so that none of them waits */
} clua_mem;
void        *clua_mem_alloc(void *ud, void *ptr, size_t osize, size_t nsize);
/* lua_newstate with clua_mem_alloc and a fresh counter (cap not enforced); NULL if out of memory. */
lua_State   *clua_newstate(size_t cap);
/* lua_close, then free the counter. */
void         clua_close(lua_State *L);
clua_mem    *clua_mem_of(lua_State *L);
/* Set or clear enforcement; returns the previous setting. */
int          clua_mem_enforce(lua_State *L, int on);
/* After a call: if a growth was refused, collect fully so the refused call's garbage is gone. */
void         clua_mem_settle(lua_State *L);
/* Pops two upvalues for f (pushed by the caller) and pushes a closure that runs f with the cap off and fails
** with "not enough memory" after f returns if the runtime is then over its cap. f reads upvalues 1 and 2. */
void         clua_pushhostfunction(lua_State *L, lua_CFunction f);
/* #1145: work a library C function does inside one instruction, charged in units against a limit of
** budget * CLUA_WORK_PER_INSTRUCTION, armed and cleared with the budget (one per outermost call, every thread).
** One unit is about 1 ns of that work at -O2 on an Apple M4 Pro (measured per site, 0.3-1.5 ns), so a full default
** budget (10M) of library work ends in about 0.5 s and the event-tap budget (500k) in about 25 ms. Weights cover the
** slow case of a site (an element reached through a C metamethod, a quoted control byte), not the common one.
** Weights are units per step; *_BYTES are bytes per unit; *_MIN is the size below which nothing is charged (the
** instruction that does it is counted already). */
#define CLUA_WORK_PER_INSTRUCTION 50
#define CLUA_WORK_MATCH           8     /* one entry into the pattern matcher */
#define CLUA_WORK_SCAN            2     /* one subject character tried by a repetition */
#define CLUA_WORK_CLASS_BYTES     2     /* bytes of a [set] class per unit, per character tested */
#define CLUA_WORK_FIND_BYTES      16    /* bytes of a plain find's needle per unit, per candidate position */
#define CLUA_WORK_REP             2     /* one copy made by string.rep */
#define CLUA_WORK_QUOTE           40    /* one byte quoted by string.format %q */
#define CLUA_WORK_ELEMENT         48    /* one element moved by table.insert/remove/move or joined by concat */
#define CLUA_WORK_COMPARE         24    /* one table.sort comparison */
#define CLUA_WORK_STRING_BYTES    16    /* bytes of a long-string comparison per unit (lvm.c) */
#define CLUA_WORK_STRING_MIN      4096
#define CLUA_WORK_ALLOC_BYTES     64    /* bytes of an allocation per unit (clua_mem_alloc) */
#define CLUA_WORK_ALLOC_MIN       4096
/* #1166 (same unit; the measured ns per step in parentheses) */
#define CLUA_WORK_BYTE            1     /* one byte decoded by utf8.len (0.9-1.1) or hashed as a long-string key (1.2) */
#define CLUA_WORK_SKIP_BYTES      2     /* bytes per unit walked by utf8.offset/codes (0.25-0.3) or by upper, lower,
                                           reverse (0.34-0.38) */
#define CLUA_WORK_ADDCHAR         2     /* one byte of string.format literal text (1.9) or string.pack padding (2.1) */
#define CLUA_WORK_NUMERAL         3     /* one byte of a string read as a number (1.0-2.7, strtod the slow case) */
#define CLUA_WORK_OPTION          5     /* one string.pack/packsize/unpack option (2.3-4.3) */
#define CLUA_WORK_VALUE           5     /* one value of string.byte/char or one byte of utf8.codepoint (2.1-5.0) */
#define CLUA_WORK_UTF8_CHAR       32    /* one argument of utf8.char (29-31) */
/* #1173 (table.unpack charges CLUA_WORK_VALUE per value: 2.7) */
#define CLUA_WORK_VARARG          1     /* one value copied by a vararg expansion (0.9-1.2) */
#define CLUA_WORK_HOP             7     /* #3536: one table of an __index or __newindex chain (7; lvm.c charges every four) */
/* #3542: the empty slots of a table that one call of next (also through pairs) walks over, per unit (0.25-0.3 each);
** up to CLUA_WORK_GONE_FREE in one call are free (ltable.c). */
#define CLUA_WORK_GONE_SLOTS      2
#define CLUA_WORK_GONE_FREE       64
/* #3553: a walk along one chain of a table (keys with one hash) is charged from this many steps on, a unit a step
** (0.6 and more); shorter ones are free (ltable.c). */
#define CLUA_WORK_CHAIN           64
#define CLUA_WORK_NAME            10    /* #3553: one entry looked at for the name in an error text (10; lauxlib.c) */
#define CLUA_WORK_NAME_FREE       64    /* and so many of each table are free */
/* #3553: inside an instruction that can call C functions again and again: raises if the call is over (a spent call
** counts every instruction). Needs lstate.h. */
#define CLUA_WORK_ENDED(L)  { if (l_unlikely(G(L)->mainthread->basehookcount == 1)) clua_work(L, 0, 1); }
/* Charge count * weight units (saturating). Raises "execution budget exceeded" when the armed limit is passed and
** leaves the budget spent; in a watched call one charge above CLUA_WATCH_ONE raises and leaves the budget as it was
** (#3536); does nothing when no budget is armed or the cap is off (state setup, host functions).
** A count of 0 charges nothing and raises only if the limit is passed already (lvm.c, an __index hop). */
void         clua_work(lua_State *L, size_t count, size_t weight);
/* #1166: the same charge where no lua_State is at hand (ltable.c), against the state whose Lua runs on this OS thread.
** It never raises: over the limit the budget is spent, so the next instruction of any thread raises. */
void         clua_work_nostate(size_t count, size_t weight);
/* #3552: a value turned into JSON by the host (LuaRuntime.encodeJSON). The limits are for one walk; a table counts each
** time it is met, so one that holds the same table twice, many levels deep, ends here. The charges are below the real
** cost on purpose: the largest walk takes a fifth of the default budget. */
#define CLUA_JSON_VALUES          1000000 /* entries of all tables of one walk */
#define CLUA_WORK_JSON_VALUE      100     /* one value read, boxed and written */
#define CLUA_WORK_JSON_BYTES      4       /* bytes of text per unit */
/* Charge work of a running host function: 1 if the call is over (budget, stop or clock; the host function then returns
** and the script goes no further), else 0. Never raises. Does nothing when no budget is armed. */
int          clua_host_work(lua_State *L, size_t units);
/* The running host function gave up: its call fails with an error of ours once it has returned, whatever it pushed. */
#define CLUA_REFUSED_VALUES 1 /* more than CLUA_JSON_VALUES */
#define CLUA_REFUSED_MEMORY 2 /* its result would not fit under the memory cap: "not enough memory" */
void         clua_host_refuse(lua_State *L, int why);
/* Places of a table, empty ones included: what one walk over it costs. 0 for anything else. */
size_t       clua_table_slots(lua_State *L, int idx);
/* #3572: a walk over the table at idx by places, not by keys: lua_next searches its key again at each step, so keys on
** one chain cost the square of their number. Pushes key and value of the first filled place from 'place' on (0 begins;
** the caller made room for two) and gives the place to go on from, or pushes nothing and gives 0 at the end. Runs no
** metamethod and never raises. A collection meanwhile may empty places (weak tables), but moves none; a write may. */
size_t       clua_table_next(lua_State *L, int idx, size_t place);
/* The filled places of a table: how many entries such a walk gives. 0 for anything else. */
size_t       clua_table_count(lua_State *L, int idx);
/* The fewest bytes a text can take as JSON, without its quotes. */
size_t       clua_json_bytes(const char *s, size_t len);
/* #3572: the other way, LuaRuntime.pushJSON(text:). The text is charged before it is read, a value when it is built; like the
** two above, below the real cost (reading: 1-28 ns a byte; building: about 100 ns a value). */
#define CLUA_WORK_JSON_READ       4       /* one byte of text */
#define CLUA_WORK_JSON_BUILD      50      /* one value built */
#define CLUA_JSON_DEPTH           512     /* levels read, as in pushJSON(text:); a deeper text counts as malformed */
/* Writes each object of a JSON text as an array of its keys and values, {"a":1} as ["a",1], in place, so that Foundation
** makes no dictionary of it: keys with one hash cost that the square of their number, and no stop is heard meanwhile.
** objects (len / 2 places) gets 1 for an object and 0 for an array, in the order they close, and count how many; room
** the bytes the value takes in Lua at least (tables, elements, entries and the longest text). 0: surely malformed
** or too deep. After 1 the text is JSON exactly if it was before. */
int          clua_json_flatten(char *s, size_t len, unsigned char *objects, size_t *count, size_t *room);
/* While on, this thread's clua_work_nostate charges L also inside a host function: a walk along a long chain then counts.
** Turn it off before the host function returns or calls a script. */
void         clua_host_chains(lua_State *L, int on);
/* The hash a short text has in L; only test rows ask. */
unsigned int clua_text_hash(lua_State *L, const char *s, size_t len);
/* Two strings of la and lb bytes compared by one instruction (lvm.c). */
#define CLUA_WORK_STRINGS(L, la, lb) do { size_t clua_l_ = (la) < (lb) ? (la) : (lb); \
    if (clua_l_ >= CLUA_WORK_STRING_MIN) clua_work((L), clua_l_ / CLUA_WORK_STRING_BYTES, 1); } while (0)

/* R1127-3: lua_getglobal / lua_setglobal, raw (no metamethod of the globals table runs). */
int          clua_rawgetglobal(lua_State *L, const char *name);
void         clua_rawsetglobal(lua_State *L, const char *name);

#endif /* CLUA_SHIM_H */
