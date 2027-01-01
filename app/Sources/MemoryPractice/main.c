// #3049: the practice program of the Process Memory Lab. It holds a few values that another program may find and change
// in its memory, and it changes them itself on command: one line on standard input, one answer line on standard output.
// C, not Swift: a `volatile` value lies at one address and every read and write really touches the memory.
//
//   list                    every value: name, type, size, address ("chain" is reached from `base` over two pointers)
//   say NAME                what it reads now
//   set NAME VALUE          whole numbers in base 10; a float or double; for `text` the rest of the line (63 bytes)
//   add NAME VALUE          a sum that does not fit is refused
//   rise NAME MS | stop     +1 every MS milliseconds, one value at a time
//   region PAGES            once: every 8 bytes hold REGION_MARK plus their own offset
//   hide K | lock K | drop K | page K    page K: no access, read only, given back; what the kernel says of it now
//   share                   one page at two addresses, both read-write
//   twin                    one page at two addresses, the first read-write, the second to read and run
//   second                  first: a page to read and run; then: a second address of it, the same; from then on: a number that
//                           this program itself stores at the second one, 8 bytes behind its start
//   second PATH             the first page of this file of the parent, mapped shared at two addresses, both read-write
//   file PATH               once: maps the first page of this file of the parent, shared, read-write; where it lies
//   write NUMBER            an ordinary store of 8 bytes at the start of that page
//   lay KIND WHAT           #3570: new memory that nobody has touched, and its bytes: `fresh` PAGES (mach_vm_allocate), `own` PATH or
//                           `shared` PATH (the whole file of the parent, mapped for itself or shared), `program` 0 (data of this program)
//   put ADDRESS NUMBER | get ADDRESS | back ADDRESS   there: a store of 8 bytes, a load, the page written back to its file
//   answer                  what the function `answer` returns, and where its code lies
//   library                 opens a library of the system that lies in a file of its own; where a function of it lies
//   room                    one page at ROOM_AT, the same address in every start; what its first 8 bytes hold now
//   again                   an exec of this program's own file: same pid, all values new, the room made anew. Answered by the
//                           `ready` line of the new start
//   load                    opens a small library of the system that it does not have before
//   thread                 one more thread, which only waits; its number
//   copy | program         a fork that calls `answer`, or a new program that runs into a breakpoint of its own; how it ended
//   own | catch             a breakpoint of its own, which it takes itself; or: from now on any breakpoint ends it with code 55
//   taken | hold            with --ask-port: takes the answer, says whose port came; holds that program until this one ends
//   lesson N                starts step N of the practice program (1 to 9, PracticeValues), also again
//   press N BUTTON          a button of that step: spend, hit, rest, nothing, heat, fuel, check, move, move-five, round
//   done N                  looks at it: yes or no, and what happened. Steps 4 and 8 go on only when they are looked at.
//                           All three end with where its values lie now, in the order of practice_place
//   quit
//
// `beat` belongs to a second thread, which adds 1 every 50 ms. The program ends on `quit`, when standard input ends, and
// in any case after --limit seconds (120), by the kernel's alarm. It writes no file but the one of `file`, and opens no window and
// no network.
// With --hand-port it sends its own task port, once, to the port its parent put in the third registered slot
// (mach_ports_register, SERVICE_SLOT) before the start, so nobody has to ask macOS for it. Never to the first slot:
// launchd's bootstrap port lies there. Without the switch nothing is handed out.
// #3421: with --ask-port QUESTION ANSWER (the numbers of the two messages) it sends a question there instead, as Process
// Lab's clean-up process will (MachMarkPorts.swift), and may be answered with the port of another practice program.
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <locale.h>
#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/ucontext.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include "PracticeValues.h"

#define REGION_MARK 0x5052414300000000ull
#define ROOM_MARK 0x524f4f4d00000000ull
#define ROOM_AT 0x300000000000ull   // far from where the system puts programs, libraries and heaps
enum { TEXT_SIZE = 64, MOST_PAGES = 524288 /* 8 GiB of 16 KiB pages */, MOST_LIMIT = 3600, MOST_MS = 60000 };

// ---------------------------------------------------------------- the values
typedef struct { int64_t unused[3]; int32_t value; } Last;
typedef struct { int64_t unused[2]; Last *last; } Middle;

static volatile int8_t i8 = 11;
static volatile int16_t i16 = 1111;
static volatile int32_t i32 = 111111;
static volatile int64_t i64 = 1111111111111;
static volatile float real4 = 1.5f;
static volatile double real8 = 2.25;
static volatile char text[TEXT_SIZE] = "practice";
static volatile uint64_t beat = 0;
static Middle *volatile base;

typedef enum { WHOLE, REAL, TEXT } Kind;
typedef struct { const char *name, *type; Kind kind; unsigned size; volatile void *at; } Value;   // at NULL: over `base`
static const Value values[] = {
    {"i8", "int8", WHOLE, 1, &i8}, {"i16", "int16", WHOLE, 2, &i16}, {"i32", "int32", WHOLE, 4, &i32},
    {"i64", "int64", WHOLE, 8, &i64}, {"float", "float", REAL, 4, &real4}, {"double", "double", REAL, 8, &real8},
    {"text", "utf8", TEXT, TEXT_SIZE, text}, {"chain", "int32", WHOLE, 4, NULL}, {"beat", "int64", WHOLE, 8, &beat},
};
enum { VALUES = sizeof values / sizeof *values };

__attribute__((noinline, used)) static int answer(void) { return 42; }
static int (*volatile ask_answer)(void) = answer;   // volatile, so the result is never worked out by the compiler

// ---------------------------------------------------------------- own memory, asked of the kernel: a bad address is an error, not a crash
static bool peek(mach_vm_address_t at, void *to, mach_vm_size_t size) {
    mach_vm_size_t got = 0;
    return mach_vm_read_overwrite(mach_task_self(), at, size, (mach_vm_address_t)to, &got) == KERN_SUCCESS && got == size;
}

/// The protection at `at`, or -1 when nothing is there.
static int protection(mach_vm_address_t at) {
    mach_vm_address_t start = at;
    mach_vm_size_t size = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object = MACH_PORT_NULL;
    kern_return_t rc = mach_vm_region(mach_task_self(), &start, &size, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &count, &object);
    return rc != KERN_SUCCESS || start > at ? -1 : info.protection;
}

/// Where the value lies now, 0 when the chain leads nowhere: another program may have changed its pointers.
static mach_vm_address_t place(const Value *v) {
    if (v->at) return (mach_vm_address_t)v->at;
    Last *last = NULL;
    if (!peek((mach_vm_address_t)base + offsetof(Middle, last), &last, sizeof last)) return 0;
    mach_vm_address_t at = (mach_vm_address_t)last + offsetof(Last, value);
    char probe[4];
    return peek(at, probe, sizeof probe) ? at : 0;
}

typedef union { int64_t whole; double real; char text[TEXT_SIZE + 1]; } Content;

static bool load(const Value *v, Content *c) {
    char raw[TEXT_SIZE];
    mach_vm_address_t at = place(v);
    if (!at || !peek(at, raw, v->size)) return false;
    memset(c, 0, sizeof *c);
    if (v->kind == TEXT) { memcpy(c->text, raw, TEXT_SIZE); return true; }
    if (v->kind == REAL) {
        float f;
        if (v->size == 4) { memcpy(&f, raw, 4); c->real = f; } else memcpy(&c->real, raw, 8);
        return true;
    }
    int8_t b; int16_t h; int32_t w;
    switch (v->size) {
    case 1: memcpy(&b, raw, 1); c->whole = b; break;
    case 2: memcpy(&h, raw, 2); c->whole = h; break;
    case 4: memcpy(&w, raw, 4); c->whole = w; break;
    default: memcpy(&c->whole, raw, 8);
    }
    return true;
}

/// An ordinary store by this program's own code, as a watchpoint would see it.
static bool store(const Value *v, const Content *c) {
    mach_vm_address_t at = place(v);
    if (!at) return false;
    int now = protection(at);
    if (now < 0 || !(now & VM_PROT_WRITE)) return false;
    if (v->kind == TEXT) for (int i = 0; i < TEXT_SIZE; i++) ((volatile char *)at)[i] = c->text[i];
    else if (v->kind == REAL && v->size == 4) *(volatile float *)at = (float)c->real;
    else if (v->kind == REAL) *(volatile double *)at = c->real;
    else if (v->size == 1) *(volatile int8_t *)at = (int8_t)c->whole;
    else if (v->size == 2) *(volatile int16_t *)at = (int16_t)c->whole;
    else if (v->size == 4) *(volatile int32_t *)at = (int32_t)c->whole;
    else *(volatile int64_t *)at = c->whole;
    return true;
}

// ---------------------------------------------------------------- answers
/// One line. An answer nobody takes ends the program: the parent is gone.
__attribute__((format(printf, 1, 2))) static void say(const char *format, ...) {
    va_list list;
    va_start(list, format);
    vprintf(format, list);
    va_end(list);
    putchar('\n');
    if (fflush(stdout) != 0) exit(0);
}

static void say_value(const Value *v) {
    Content c;
    if (!load(v, &c)) { say("error %s cannot be read", v->name); return; }
    if (v->kind == WHOLE) { say("ok %s %lld", v->name, (long long)c.whole); return; }
    if (v->kind == REAL) { say("ok %s %.*g", v->name, v->size == 4 ? 9 : 17, c.real); return; }
    for (char *p = c.text; *p; p++) if ((unsigned char)*p < 32 || *p == 127) *p = '?';   // an answer stays one line
    say("ok %s %s", v->name, c.text);
}

static void say_list(void) {
    char line[1024];
    size_t used = 0;
    for (int i = 0; i < VALUES; i++) {
        const Value *v = &values[i];
        int n = snprintf(line + used, sizeof line - used, " | %s %s %u 0x%llx", v->name, v->type, v->size, place(v));
        if (n < 0 || (size_t)n >= sizeof line - used) { say("error the list is too long"); return; }
        used += (size_t)n;
    }
    say("ok%s | base pointer 8 0x%llx +0x%zx +0x%zx", line + 2, (mach_vm_address_t)&base, offsetof(Middle, last), offsetof(Last, value));
}

// ---------------------------------------------------------------- numbers from a line
static bool whole(const char *s, int64_t low, int64_t high, int64_t *to) {
    if (!s || !(*s == '-' || (*s >= '0' && *s <= '9'))) return false;
    char *end;
    errno = 0;
    long long n = strtoll(s, &end, 10);
    if (errno || end == s || *end || n < low || n > high) return false;
    *to = n;
    return true;
}
static int64_t highest(const Value *v) { return INT64_MAX >> (64 - 8 * v->size); }

static bool parse(const Value *v, const char *s, Content *to) {
    memset(to, 0, sizeof *to);
    if (v->kind == WHOLE) return whole(s, -highest(v) - 1, highest(v), &to->whole);
    if (v->kind == TEXT) {
        size_t n = strlen(s);
        if (n >= TEXT_SIZE || mbstowcs(NULL, s, 0) == (size_t)-1) return false;   // too long, or not UTF-8
        memcpy(to->text, s, n);
        return true;
    }
    char *end;
    errno = 0;
    to->real = v->size == 4 ? strtof(s, &end) : strtod(s, &end);
    return end != s && !*end && !(errno == ERANGE && (to->real > 1 || to->real < -1));   // too large; "inf" itself is fine
}

static bool add(const Value *v, const Content *by) {
    Content c;
    if (v->kind == TEXT || !load(v, &c)) return false;
    if (v->kind == REAL) c.real += by->real;
    else if (__builtin_add_overflow(c.whole, by->whole, &c.whole) || c.whole > highest(v) || c.whole < -highest(v) - 1) return false;
    return store(v, &c);
}

// ---------------------------------------------------------------- the region
static mach_vm_address_t region = 0;
static int64_t region_pages = 0;

static void make_region(const char *count) {
    int64_t n;
    if (region) { say("error there is a region already"); return; }
    if (!whole(count, 1, MOST_PAGES, &n)) { say("error a region has 1 to %d pages", MOST_PAGES); return; }
    mach_vm_size_t size = (mach_vm_size_t)n * vm_page_size;
    kern_return_t rc = mach_vm_allocate(mach_task_self(), &region, size, VM_FLAGS_ANYWHERE);
    if (rc != KERN_SUCCESS) { region = 0; say("error no memory (%d)", rc); return; }
    for (mach_vm_size_t at = 0; at < size; at += 8) *(volatile uint64_t *)(region + at) = REGION_MARK + at;
    region_pages = n;
    say("ok region %lld pages 0x%llx", (long long)n, region);
}

/// `hide`, `lock` and `drop` change a page; all four answer with what the kernel says of it afterwards.
static void page(const char *command, const char *which) {
    static unsigned char gone[MOST_PAGES];   // the place of a page given back may serve something else by now
    int64_t k;
    if (!whole(which, 0, region_pages - 1, &k)) { say("error no such page"); return; }
    mach_vm_address_t at = region + (mach_vm_address_t)k * vm_page_size;
    if (strcmp(command, "page") != 0) {
        if (gone[k]) { say("error page %lld is gone", (long long)k); return; }
        kern_return_t rc;
        if (!strcmp(command, "drop")) { rc = mach_vm_deallocate(mach_task_self(), at, vm_page_size); gone[k] = rc == KERN_SUCCESS; }
        else rc = mach_vm_protect(mach_task_self(), at, vm_page_size, FALSE, strcmp(command, "hide") ? VM_PROT_READ : VM_PROT_NONE);
        if (rc != KERN_SUCCESS) { say("error page %lld stays as it is (%d)", (long long)k, rc); return; }
    }
    int now = protection(at);
    const char *state = now < 0 ? "gone" : gone[k] ? "reused" : now & VM_PROT_WRITE ? "read-write" : now & VM_PROT_READ ? "read-only" : "no-access";
    uint64_t first = 0;
    if (!gone[k] && peek(at, &first, sizeof first)) say("ok page %lld 0x%llx %s 0x%llx", (long long)k, at, state, first);
    else say("ok page %lld 0x%llx %s unread", (long long)k, at, state);
}

// ---------------------------------------------------------------- the room, and a new start in the same process
static mach_vm_address_t room = 0;

static bool make_room(void) {
    if (room) return true;
    mach_vm_address_t at = ROOM_AT;
    if (mach_vm_allocate(mach_task_self(), &at, vm_page_size, VM_FLAGS_FIXED) != KERN_SUCCESS) return false;
    *(volatile uint64_t *)at = ROOM_MARK;
    room = at;
    return true;
}

static void say_room(void) {
    uint64_t first = 0;
    if (!make_room() || !peek(room, &first, sizeof first)) say("error no room");
    else say("ok room 0x%llx 0x%llx", room, first);
}

static int64_t limit = 120;

/// Its own file and nothing else. It comes back only when the exec failed.
static void again(void) {
    char path[4096], seconds[16];
    uint32_t size = sizeof path;
    if (_NSGetExecutablePath(path, &size) != 0) { say("error the path is too long"); return; }
    snprintf(seconds, sizeof seconds, "%lld", (long long)limit);
    char *const words[] = {path, "--limit", seconds, "--room", NULL};
    execv(path, words);
    say("error no new start (%d)", errno);
}

static void share_page(bool runs) {
    mach_vm_address_t one = 0, two = 0;
    vm_prot_t now = 0, most = 0;
    kern_return_t rc = mach_vm_allocate(mach_task_self(), &one, vm_page_size, VM_FLAGS_ANYWHERE);
    if (rc == KERN_SUCCESS) *(volatile uint64_t *)one = REGION_MARK;
    if (rc == KERN_SUCCESS) rc = mach_vm_remap(mach_task_self(), &two, vm_page_size, 0, VM_FLAGS_ANYWHERE, mach_task_self(), one, FALSE, &now, &most, VM_INHERIT_SHARE);
    if (rc == KERN_SUCCESS && runs) rc = mach_vm_protect(mach_task_self(), two, vm_page_size, FALSE, VM_PROT_READ | VM_PROT_EXECUTE);
    if (rc == KERN_SUCCESS) say("ok %s 0x%llx 0x%llx", runs ? "twin" : "share", one, two); else say("error no memory (%d)", rc);
}

// ---------------------------------------------------------------- memory nobody has touched (#3570)
enum { MOST_LAID = 8, QUIET = 16 * 16384 };
static struct { mach_vm_address_t at; mach_vm_size_t size; } laid[MOST_LAID];
static int laid_count = 0;
/// Not zero, so it lies in the data part of the file. Nothing here reads or writes it but `put` and `get`.
__attribute__((aligned(16384))) static volatile uint64_t quiet[QUIET / 8] = {REGION_MARK};

static void lay(const char *kind, const char *what) {
    if (laid_count == MOST_LAID) { say("error no more than %d", MOST_LAID); return; }
    mach_vm_address_t at = 0;
    mach_vm_size_t size = 0;
    if (!strcmp(kind, "fresh")) {
        int64_t n;
        if (!whole(what, 1, MOST_PAGES, &n)) { say("error 1 to %d pages", MOST_PAGES); return; }
        size = (mach_vm_size_t)n * vm_page_size;
        if (mach_vm_allocate(mach_task_self(), &at, size, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) { say("error no memory"); return; }
    } else if (!strcmp(kind, "program")) {
        at = (mach_vm_address_t)quiet;
        size = sizeof quiet;
    } else if (!strcmp(kind, "own") || !strcmp(kind, "shared")) {
        int file = open(what, O_RDWR | O_NOFOLLOW | O_CLOEXEC);
        off_t end = file < 0 ? 0 : lseek(file, 0, SEEK_END);
        void *map = end < 8 ? MAP_FAILED : mmap(NULL, (size_t)end, PROT_READ | PROT_WRITE, *kind == 'o' ? MAP_PRIVATE : MAP_SHARED, file, 0);
        if (file >= 0) close(file);
        if (map == MAP_FAILED) { say("error no file"); return; }
        at = (mach_vm_address_t)map;
        size = (mach_vm_size_t)end;
    } else { say("error no such kind"); return; }
    laid[laid_count].at = at;
    laid[laid_count++].size = size;
    say("ok lay %llu 0x%llx", size, at);
}

static void at_laid(const char *command, const char *where, const char *number) {
    char *end;
    mach_vm_address_t at = strtoull(where, &end, 16);
    int64_t n;
    bool mine = false;
    for (int i = 0; i < laid_count; i++) mine |= at >= laid[i].at && at - laid[i].at <= laid[i].size - 8;
    if (!mine || *end || at % 8 || !whole(number, INT64_MIN, INT64_MAX, &n)) { say("error not there"); return; }
    if (*command == 'p') *(volatile int64_t *)at = n;
    void *page = (void *)(at & ~(mach_vm_address_t)(vm_page_size - 1));
    if (*command == 'b') say(msync(page, vm_page_size, MS_SYNC) ? "error not written back (%d)" : "ok back", errno);
    else say("ok %s %lld", command, (long long)*(volatile int64_t *)at);
}

// ---------------------------------------------------------------- a shared file
static mach_vm_address_t file_page = 0;

static void map_file(const char *path) {
    if (file_page) { say("error there is a file already"); return; }
    int file = open(path, O_RDWR | O_NOFOLLOW | O_CLOEXEC);
    void *at = file < 0 ? MAP_FAILED : mmap(NULL, vm_page_size, PROT_READ | PROT_WRITE, MAP_SHARED, file, 0);
    int why = errno;
    if (file >= 0) close(file);
    if (at == MAP_FAILED) { say("error no file (%d)", why); return; }
    file_page = (mach_vm_address_t)at;
    say("ok file 0x%llx", file_page);
}

static void write_file(const char *number) {
    int64_t n;
    if (!whole(number, INT64_MIN, INT64_MAX, &n)) { say("error a whole number is written"); return; }
    int now = file_page ? protection(file_page) : -1;
    if (now < 0 || !(now & VM_PROT_WRITE)) { say("error the page of the file stays as it is"); return; }
    *(volatile int64_t *)file_page = n;
    say("ok write %lld", (long long)n);
}

// ---------------------------------------------------------------- a second address that comes later
static void second_address(void) {
    static mach_vm_address_t one = 0, two = 0;
    static uint64_t number = REGION_MARK;
    const vm_prot_t runs = VM_PROT_READ | VM_PROT_EXECUTE;
    kern_return_t rc;
    if (!one) {
        mach_vm_address_t at = 0;
        rc = mach_vm_allocate(mach_task_self(), &at, vm_page_size, VM_FLAGS_ANYWHERE);
        if (rc == KERN_SUCCESS) { *(volatile uint64_t *)at = number; rc = mach_vm_protect(mach_task_self(), at, vm_page_size, FALSE, runs); }
        if (rc == KERN_SUCCESS) { one = at; say("ok second 0x%llx", one); return; }
    } else if (!two) {
        mach_vm_address_t at = 0;
        vm_prot_t now = 0, most = 0;
        rc = mach_vm_remap(mach_task_self(), &at, vm_page_size, 0, VM_FLAGS_ANYWHERE, mach_task_self(), one, FALSE, &now, &most, VM_INHERIT_SHARE);
        if (rc == KERN_SUCCESS) rc = mach_vm_protect(mach_task_self(), at, vm_page_size, FALSE, runs);
        if (rc == KERN_SUCCESS) { two = at; say("ok second 0x%llx", two); return; }
    } else {
        rc = mach_vm_protect(mach_task_self(), two, vm_page_size, FALSE, VM_PROT_READ | VM_PROT_WRITE);
        if (rc == KERN_SUCCESS) { *(volatile uint64_t *)(two + 8) = ++number; rc = mach_vm_protect(mach_task_self(), two, vm_page_size, FALSE, runs); }
        if (rc == KERN_SUCCESS) { say("ok second 0x%llx", number); return; }
    }
    say("error no memory (%d)", rc);
}

static void map_twice(const char *path) {
    int file = open(path, O_RDWR | O_NOFOLLOW | O_CLOEXEC);
    void *at[2] = {MAP_FAILED, MAP_FAILED};
    for (int i = 0; file >= 0 && i < 2; i++) at[i] = mmap(NULL, vm_page_size, PROT_READ | PROT_WRITE, MAP_SHARED, file, 0);
    int why = errno;
    if (file >= 0) close(file);
    if (at[0] == MAP_FAILED || at[1] == MAP_FAILED) say("error no file (%d)", why);
    else say("ok second 0x%llx 0x%llx", (mach_vm_address_t)at[0], (mach_vm_address_t)at[1]);
}

// ---------------------------------------------------------------- the asking side
static int64_t question_number = 0, answer_number = 0;   // told at the start, so that they stand in one place only
static mach_port_t asked = MACH_PORT_NULL, given = MACH_PORT_NULL, held = MACH_PORT_NULL;

/// The port the parent registered before the start, or none.
static mach_port_t service_port(void) {
    mach_port_array_t ports = NULL;
    mach_msg_type_number_t n = 0;
    if (mach_ports_lookup(mach_task_self(), &ports, &n) != KERN_SUCCESS || n <= SERVICE_SLOT) return MACH_PORT_NULL;
    return ports[SERVICE_SLOT] == bootstrap_port ? MACH_PORT_NULL : ports[SERVICE_SLOT];
}

static bool ask_port(void) {
    mach_port_t service = service_port();
    if (service == MACH_PORT_NULL || mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &asked) != KERN_SUCCESS) return false;
    mach_msg_header_t m = {.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND_ONCE), .msgh_size = sizeof m,
                           .msgh_remote_port = service, .msgh_local_port = asked, .msgh_id = (mach_msg_id_t)question_number};
    return mach_msg(&m, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof m, 0, MACH_PORT_NULL, 500, MACH_PORT_NULL) == MACH_MSG_SUCCESS;
}

static void take_port(void) {
    struct { mach_msg_header_t head; mach_msg_body_t body; mach_msg_port_descriptor_t port; mach_msg_max_trailer_t trailer; } m;
    memset(&m, 0, sizeof m);
    int pid = 0;
    if (asked == MACH_PORT_NULL || given != MACH_PORT_NULL) say("error nothing was asked");
    else if (mach_msg(&m.head, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, sizeof m, asked, 5000, MACH_PORT_NULL) != MACH_MSG_SUCCESS) say("error no answer");
    else if (m.head.msgh_id != answer_number || m.body.msgh_descriptor_count != 1 || pid_for_task(m.port.name, &pid) != KERN_SUCCESS) say("error a wrong answer %d", m.head.msgh_id);
    else { given = m.port.name; say("ok taken %d", pid); }
}

static void hold_given(void) {
    if (given == MACH_PORT_NULL || held != MACH_PORT_NULL) { say("error nothing to hold"); return; }
    kern_return_t rc = task_suspend2(given, &held);
    if (rc == KERN_SUCCESS) say("ok hold"); else say("error not held (%d)", rc);
}

static void *waiting_thread(void *ready) {
    dispatch_semaphore_signal((dispatch_semaphore_t)ready);
    for (;;) pause();
    return NULL;
}

/// Answers when the thread runs.
static void add_thread(void) {
    pthread_t thread;
    uint64_t number = 0;
    dispatch_semaphore_t ready = dispatch_semaphore_create(0);
    if (pthread_create(&thread, NULL, waiting_thread, ready) != 0 || pthread_threadid_np(thread, &number) != 0) { say("error no thread"); return; }
    dispatch_semaphore_wait(ready, DISPATCH_TIME_FOREVER);
    say("ok thread %llu", number);
}

// ---------------------------------------------------------------- breakpoints (#3433). Each is taken as a signal, so that no crash report is written.
enum { CAUGHT = 55 };
static void end_caught(int number) { (void)number; _exit(CAUGHT); }
static void step_over(int number, siginfo_t *info, void *context) {
    (void)number; (void)info;
    ucontext_t *now = context;
    __darwin_arm_thread_state64_set_pc_fptr(now->uc_mcontext->__ss, (void *)(__darwin_arm_thread_state64_get_pc(now->uc_mcontext->__ss) + 4));
}

/// Waits for a child of its own, which its alarm ends in any case.
static void say_end(const char *what, pid_t child) {
    int how = 0;
    while (waitpid(child, &how, 0) < 0) if (errno != EINTR) { say("error %s (%d)", what, errno); return; }
    if (WIFEXITED(how)) say("ok %s %d", what, WEXITSTATUS(how)); else say("ok %s signal %d", what, WTERMSIG(how));
}

static void copy_self(void) {
    pid_t child = fork();
    if (child == 0) {
        signal(SIGTRAP, end_caught);
        alarm(20);
        _exit(ask_answer());
    }
    if (child < 0) say("error no copy (%d)", errno); else say_end("copy", child);
}

extern char **environ;
static void start_program(void) {
    char path[4096];
    uint32_t size = sizeof path;
    if (_NSGetExecutablePath(path, &size) != 0) { say("error the path is too long"); return; }
    char *const words[] = {path, "--break", NULL};
    pid_t child = 0;
    int rc = posix_spawn(&child, path, NULL, NULL, words, environ);
    if (rc != 0) say("error no program (%d)", rc); else say_end("program", child);
}

static void own_break(void) {
    struct sigaction over = {.sa_sigaction = step_over, .sa_flags = SA_SIGINFO}, before;
    sigaction(SIGTRAP, &over, &before);
    __asm__ volatile("brk #7");
    sigaction(SIGTRAP, &before, NULL);
    say("ok own");
}

static uint64_t clock_now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

// ---------------------------------------------------------------- the steps of the practice program (#3554)
static void say_lesson(const char *what, int step) {
    char places[PRACTICE_PLACES * 20 + 1] = "";
    size_t used = 0;
    for (int i = 0; i < PRACTICE_PLACES; i++) {
        uint64_t at = practice_place(step, i);
        if (at) used += (size_t)snprintf(places + used, sizeof places - used, " 0x%llx", at);   // 19 letters at most
    }
    say("ok %s%s", what, places);
}

static void lesson(const char *command, const char *number, const char *name) {
    static const struct { const char *name; PracticeButton button; } buttons[] = {
        {"spend", PracticeButtonSpend}, {"hit", PracticeButtonHit}, {"rest", PracticeButtonRest}, {"nothing", PracticeButtonNothing},
        {"heat", PracticeButtonHeat}, {"fuel", PracticeButtonFuel}, {"check", PracticeButtonCheck}, {"move", PracticeButtonMove},
        {"move-five", PracticeButtonMoveFive}, {"round", PracticeButtonRound},
    };
    static const char *const happened[] = {"nothing", "right", "wrong-value", "wrong-end", "only-copy", "one-of-two", "other", "not-held", "broken"};
    static bool started[PRACTICE_STEPS];
    const uint64_t now = clock_now() / 1000000;
    int64_t n;
    char what[64];
    if (!whole(number, 1, PRACTICE_STEPS, &n)) { say("error the steps are 1 to %d", PRACTICE_STEPS); return; }
    int step = (int)n;
    if (!strcmp(command, "lesson")) {
        started[step - 1] = practice_start(step, now);
        if (!started[step - 1]) { say("error no memory"); return; }
        snprintf(what, sizeof what, "lesson %d", step);
    } else if (!started[step - 1]) {
        say("error step %d is not started", step);
        return;
    } else if (!strcmp(command, "done")) {
        PracticeLook look = practice_look(step, now);
        snprintf(what, sizeof what, "done %d %s %s", step, look.done ? "yes" : "no", happened[look.happened]);
        memset_s(&look, sizeof look, 0, sizeof look);   // its numbers would be found as well
    } else {
        size_t i = 0;
        while (i < sizeof buttons / sizeof *buttons && strcmp(buttons[i].name, name) != 0) i++;
        if (i == sizeof buttons / sizeof *buttons || !practice_press(step, buttons[i].button, now)) { say("error step %d does not take that", step); return; }
        snprintf(what, sizeof what, "press %d %s", step, buttons[i].name);
    }
    say_lesson(what, step);
}

// ---------------------------------------------------------------- commands
static const Value *rising = NULL;
static uint64_t rise_every = 0, rise_due = 0;   // nanoseconds

/// A value the line may change; answers itself when there is none.
static const Value *changeable(const char *name) {
    for (int i = 0; name && i < VALUES; i++) {
        if (strcmp(values[i].name, name) != 0) continue;
        if (values[i].at == &beat) { say("error beat belongs to the second thread"); return NULL; }
        return &values[i];
    }
    say("error no such value");
    return NULL;
}

/// One line, already without its end. False: quit.
static bool obey(char *line) {
    const char *const wrong = "error no such command";
    char *words[4] = {0}, *rest = NULL;   // rest: all after the second word and one space, for `set text`
    if (!strncmp(line, "set text ", 9)) { words[0] = "set"; words[1] = "text"; rest = line + 9; }
    else {
        char *next = line;
        for (int i = 0; i < 4 && next; i++) words[i] = strsep(&next, " ");
        if (words[3]) { say("%s", wrong); return true; }
        rest = words[2];
    }
    const char *c = words[0];
    int more = rest ? 2 : words[1] ? 1 : 0;

    if (more == 0 && !strcmp(c, "quit")) { say("ok quit"); return false; }
    if (more == 0 && !strcmp(c, "list")) say_list();
    else if (more == 0 && !strcmp(c, "room")) say_room();
    else if (more == 0 && !strcmp(c, "again")) again();
    else if (more == 0 && !strcmp(c, "stop")) { rising = NULL; say("ok stop"); }
    else if (more == 0 && !strcmp(c, "share")) share_page(false);
    else if (more == 0 && !strcmp(c, "twin")) share_page(true);
    else if (more == 0 && !strcmp(c, "thread")) add_thread();
    else if (more == 0 && !strcmp(c, "copy")) copy_self();
    else if (more == 0 && !strcmp(c, "program")) start_program();
    else if (more == 0 && !strcmp(c, "own")) own_break();
    else if (more == 0 && !strcmp(c, "catch")) { signal(SIGTRAP, end_caught); say("ok catch"); }
    else if (more == 0 && !strcmp(c, "taken")) take_port();
    else if (more == 0 && !strcmp(c, "hold")) hold_given();
    else if (more == 0 && !strcmp(c, "answer")) say("ok answer %d 0x%llx", ask_answer(), (mach_vm_address_t)answer);
    else if (more == 0 && !strcmp(c, "load")) {
        const char *const library = "/usr/lib/libbz2.1.0.dylib";
        if (dlopen(library, RTLD_NOLOAD)) say("error it is loaded already");
        else say(dlopen(library, RTLD_NOW) ? "ok load %s" : "error no %s", library);
    }
    else if (more == 0 && !strcmp(c, "library")) {
        // One of the few that the shared cache of all programs does not hold.
        void *library = dlopen("/usr/lib/libobjc-trampolines.dylib", RTLD_NOW), *function = library ? dlsym(library, "_objc_blockTrampolineImpl") : NULL;
        if (function) say("ok library 0x%llx", (mach_vm_address_t)function); else say("error no library");
    }
    else if (more == 0 && !strcmp(c, "second")) second_address();
    else if (more == 1 && !strcmp(c, "second")) map_twice(words[1]);
    else if (more == 1 && !strcmp(c, "file")) map_file(words[1]);
    else if (more == 1 && !strcmp(c, "write")) write_file(words[1]);
    else if (more == 2 && !strcmp(c, "lay")) lay(words[1], rest);
    else if (more == 2 && !strcmp(c, "put")) at_laid(c, words[1], rest);
    else if (more == 1 && (!strcmp(c, "get") || !strcmp(c, "back"))) at_laid(c, words[1], "0");
    else if (more == 1 && !strcmp(c, "region")) make_region(words[1]);
    else if (more == 1 && (!strcmp(c, "lesson") || !strcmp(c, "done"))) lesson(c, words[1], NULL);
    else if (more == 2 && !strcmp(c, "press")) lesson(c, words[1], rest);
    else if (more == 1 && (!strcmp(c, "hide") || !strcmp(c, "lock") || !strcmp(c, "drop") || !strcmp(c, "page"))) page(c, words[1]);
    else if (more == 1 && !strcmp(c, "say")) {
        for (int i = 0; i < VALUES; i++) if (!strcmp(values[i].name, words[1])) { say_value(&values[i]); return true; }
        say("error no such value");
    } else if (more == 2 && (!strcmp(c, "set") || !strcmp(c, "add"))) {
        const Value *v = changeable(words[1]);
        if (!v) return true;
        Content to;
        if (!parse(v, rest, &to)) say("error %s does not take that", v->name);
        else if (!(*c == 's' ? store(v, &to) : add(v, &to))) say("error %s stays as it is", v->name);
        else say_value(v);
    } else if (more == 2 && !strcmp(c, "rise")) {
        const Value *v = changeable(words[1]);
        int64_t ms;
        if (!v) return true;
        if (v->kind != WHOLE || !whole(rest, 1, MOST_MS, &ms)) { say("error a whole number rises every 1 to %d ms", MOST_MS); return true; }
        rising = v;
        rise_every = (uint64_t)ms * 1000000;
        rise_due = clock_now() + rise_every;
        say("ok rise %s %lld", v->name, (long long)ms);
    } else say("%s", wrong);
    return true;
}

// ---------------------------------------------------------------- start
static void *second_thread(void *unused) {
    (void)unused;
    for (;;) { usleep(50000); beat = beat + 1; }
    return NULL;
}

/// This program's own task port to the port the parent registered before the start, once (the way of #3017).
static bool hand_port(void) {
    mach_port_t parent = service_port();
    if (parent == MACH_PORT_NULL) return false;
    struct { mach_msg_header_t head; mach_msg_body_t body; mach_msg_port_descriptor_t port; } m;
    memset(&m, 0, sizeof m);
    m.head.msgh_bits = MACH_MSGH_BITS_COMPLEX | MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0);
    m.head.msgh_size = sizeof m;
    m.head.msgh_remote_port = parent;
    m.head.msgh_id = 3049;
    m.body.msgh_descriptor_count = 1;
    m.port.name = mach_task_self();
    m.port.disposition = MACH_MSG_TYPE_COPY_SEND;
    m.port.type = MACH_MSG_PORT_DESCRIPTOR;
    return mach_msg(&m.head, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof m, 0, MACH_PORT_NULL, 500, MACH_PORT_NULL) == MACH_MSG_SUCCESS;
}

int main(int argc, char **argv) {
    // A parent may have blocked or ignored these; an ignored SIGPIPE is caught by say().
    sigset_t alarms;
    sigemptyset(&alarms);
    sigaddset(&alarms, SIGALRM);
    signal(SIGALRM, SIG_DFL);
    sigprocmask(SIG_UNBLOCK, &alarms, NULL);

    bool hand = false, ask = false, wants_room = false;
    alarm((unsigned)limit);
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--hand-port")) hand = true;
        else if (!strcmp(argv[i], "--room")) wants_room = true;
        else if (!strcmp(argv[i], "--ask-port") && i + 2 < argc && whole(argv[i + 1], 1, INT32_MAX, &question_number)
                 && whole(argv[i + 2], 1, INT32_MAX, &answer_number)) { ask = true; i += 2; }
        else if (!strcmp(argv[i], "--break") && argc == 2) { alarm(20); signal(SIGTRAP, end_caught); __asm__ volatile("brk #7"); return 1; }
        else if (!strcmp(argv[i], "--limit") && i + 1 < argc && whole(argv[i + 1], 1, MOST_LIMIT, &limit)) i++;
        else { say("error start with --limit SECONDS (1 to %d), --hand-port, --ask-port QUESTION ANSWER or --room", MOST_LIMIT); return 2; }
    }
    alarm((unsigned)limit);

    setlocale(LC_CTYPE, "en_US.UTF-8");
    Middle *middle = calloc(1, sizeof *middle);
    Last *last = calloc(1, sizeof *last);
    pthread_t thread;
    if (!middle || !last || pthread_create(&thread, NULL, second_thread, NULL) != 0) { say("error no memory"); return 1; }
    last->value = 777;
    middle->last = last;
    base = middle;
    if (wants_room && !make_room()) { say("error no room"); return 1; }
    const char *port = ask ? (ask_port() ? "asked" : "not-taken") : !hand ? "kept" : hand_port() ? "handed" : "not-taken";
    say("ready %d page %lu limit %lld port %s", getpid(), (unsigned long)vm_page_size, (long long)limit, port);

    char line[512], chunk[4096];
    size_t used = 0;
    bool bad = false;   // the line is too long or holds a zero byte
    for (;;) {
        int wait = -1;
        if (rising) {
            uint64_t now = clock_now();
            if (now >= rise_due) {
                const Content one = {.whole = 1};
                if (!add(rising, &one)) rising = NULL;   // at its highest, or the chain is broken: it stays
                rise_due += rise_every;
                if (rise_due < now) rise_due = now + rise_every;   // held for a while: go on from here, no burst
                now = clock_now();
            }
            wait = rise_due > now ? (int)((rise_due - now) / 1000000) + 1 : 0;
        }
        struct pollfd in = {.fd = STDIN_FILENO, .events = POLLIN};
        if (poll(&in, 1, wait) <= 0) continue;
        ssize_t n = read(STDIN_FILENO, chunk, sizeof chunk);
        if (n <= 0) return 0;   // the parent is gone; a line without its end does not count
        for (ssize_t i = 0; i < n; i++) {
            if (chunk[i] != '\n') {
                if (used + 1 < sizeof line && chunk[i] != 0) line[used++] = chunk[i]; else bad = true;
                continue;
            }
            line[used] = 0;
            used = 0;
            if (bad) { bad = false; say("error the line is too long or holds a zero byte"); }
            else if (!obey(line)) return 0;
        }
    }
}
