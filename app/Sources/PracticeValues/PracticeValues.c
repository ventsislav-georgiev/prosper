// #3554: see the header. Three rules hold for all of it:
// - A value lies in pages asked from the kernel, whole in one page. It is written by an ordinary `volatile` store, and only
//   after the kernel was asked; it is read through the kernel, so that a bad address is an answer, not a crash.
// - What the program itself wrote is kept a second time, scrambled. Only the program's own steps write that copy. A value that
//   differs from it was changed from outside.
// - Everything here may be changed from outside, this bookkeeping too. So nothing from memory is used as an index, a size or
//   the number of rounds of a loop, and the addresses are kept scrambled as well: a search for one finds the pointers of step 8.
#include "PracticeValues.h"

#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

enum { PAGE = 16384, SPACE = 4 * PAGE, CELLS = 8 };

typedef struct { uint64_t key, hidden; } Known;
typedef struct { Known at, value; } Cell;
typedef struct {
    Known pages, pages_again;   // two, so that a changed one never gives back memory of somebody else
    Cell cells[CELLS];
    uint64_t last;              // the time of the last second or move
    uint32_t count, running, happened, done;
} Step;
static Step steps[PRACTICE_STEPS];

// ---------------------------------------------------------------- the scrambled copy
// key - value: with an odd key it is never the value itself, and it falls when the value rises, so "went up" drops it.
// A value of 4 bytes stands in both halves, so neither half is ever the value.
static const uint64_t BOTH = 0x100000001ull;
static void new_keys(Cell *c, bool wide) {
    arc4random_buf(&c->at.key, sizeof c->at.key);
    c->at.key |= 1;
    if (wide) { arc4random_buf(&c->value.key, sizeof c->value.key); c->value.key |= 1; }
    else c->value.key = BOTH * ((arc4random() & 0x3fffffffu) | 0x40000001u);
}
static void hide8(Known *k, uint64_t value) { k->hidden = k->key - value; }
static uint64_t show8(const Known *k) { return k->key - k->hidden; }
static void hide4(Known *k, uint32_t value) { k->hidden = BOTH * (uint32_t)((uint32_t)k->key - value); }
static uint32_t show4(const Known *k) { return (uint32_t)k->key - (uint32_t)k->hidden; }

// ---------------------------------------------------------------- memory, asked of the kernel first
static bool peek(uint64_t at, void *to, size_t size) {
    mach_vm_size_t got = 0;
    return mach_vm_read_overwrite(mach_task_self(), at, size, (mach_vm_address_t)to, &got) == KERN_SUCCESS && got == size;
}
// The copy on the stack is wiped: it would be one more hit of a search.
static bool peek4(uint64_t at, uint32_t *to) {
    volatile uint32_t raw = 0;
    bool there = peek(at, (void *)&raw, sizeof raw);
    *to = raw;
    raw = 0;
    return there;
}
static bool peek8(uint64_t at, uint64_t *to) {
    volatile uint64_t raw = 0;
    bool there = peek(at, (void *)&raw, sizeof raw);
    *to = raw;
    raw = 0;
    return there;
}

/// Whether the program may store there: in the step's own pages, on a multiple of the size, and the kernel says it can be written.
static bool ours(const Step *s, uint64_t at, uint64_t size) {
    uint64_t pages = show8(&s->pages);
    if (at < pages || at - pages > SPACE - size || at % size != 0) return false;
    mach_vm_address_t start = at;
    mach_vm_size_t length = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object = MACH_PORT_NULL;
    kern_return_t rc = mach_vm_region(mach_task_self(), &start, &length, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &count, &object);
    return rc == KERN_SUCCESS && start <= at && (info.protection & VM_PROT_WRITE);
}
static bool poke4(const Step *s, uint64_t at, uint32_t value) {
    if (!ours(s, at, 4)) return false;
    *(volatile uint32_t *)at = value;
    return true;
}
static bool poke8(const Step *s, uint64_t at, uint64_t value) {
    if (!ours(s, at, 8)) return false;
    *(volatile uint64_t *)at = value;
    return true;
}

static bool get4(const Cell *c, uint32_t *to) { return peek4(show8(&c->at), to); }
static bool get8(const Cell *c, uint64_t *to) { return peek8(show8(&c->at), to); }
/// The program's own change: the value and what is known of it.
static bool put4(const Step *s, Cell *c, uint32_t value) {
    if (!poke4(s, show8(&c->at), value)) return false;
    hide4(&c->value, value);
    return true;
}
static bool put8(const Step *s, Cell *c, uint64_t value) {
    if (!poke8(s, show8(&c->at), value)) return false;
    hide8(&c->value, value);
    return true;
}
static bool changed4(const Cell *c, uint32_t now) { return now != show4(&c->value); }

static bool make4(const Step *s, Cell *c, uint64_t at, uint32_t value) {
    new_keys(c, false);
    hide8(&c->at, at);
    return put4(s, c, value);
}
static bool make8(const Step *s, Cell *c, uint64_t at, uint64_t value) {
    new_keys(c, true);
    hide8(&c->at, at);
    return put8(s, c, value);
}

static uint32_t float_bits(float f) { uint32_t b; memcpy(&b, &f, sizeof b); return b; }
static uint64_t double_bits(double d) { uint64_t b; memcpy(&b, &d, sizeof b); return b; }
static float to_float(uint32_t b) { float f; memcpy(&f, &b, sizeof f); return f; }
static double to_double(uint64_t b) { double d; memcpy(&d, &b, sizeof d); return d; }
static int32_t to_whole(uint32_t b) { int32_t w; memcpy(&w, &b, sizeof w); return w; }

// ---------------------------------------------------------------- the steps
// Coins and key are no small round numbers: 250 and 50 lie in the memory of the system's libraries too, dozens and hundreds of times.
enum { POINTS = 100, POINTS_ASKED = 1000, SPENT = 7, BAR_MOST = 400, BAR_ASKED = 5000, AIR = 60, AIR_TIMES = 10, AIR_MS = 1000,
       MIDDLE_ASKED = 99, COINS = 184250, COINS_ASKED = 9000, KEY = 731900, KEY_ASKED = 777, MOVES = 5, MOVE_MS = 2000,
       FIGURE = 64, ENERGY_AT = 8, ROUND_AT = 12, GROUP_AT = 16, FILLER_AT = 20, FILLERS = 5 };
static const char CLOSED[32] = "closed", OPENED[8] = "opened";
static const uint16_t CLOSED_WIDE[8] = u"closed";
static const char *const NAMES[4] = {"Ada", "Bo", "Cleo", "Dan"};
static const float ENERGIES[4] = {92.5f, 81.25f, 97.75f, 88.5f};

// Each number in a stretch of its own, so that no wide search for "near each other" takes them for the three.
static uint32_t single(int i) { return i < PRACTICE_SINGLES / 3 ? 12 : i < PRACTICE_SINGLES / 3 * 2 ? 30 : 7; }

/// A free place for `size` bytes, on a multiple of `unit`, somewhere in `room` bytes.
static uint64_t somewhere(uint64_t from, uint32_t room, uint32_t size, uint32_t unit) {
    return from + (uint64_t)arc4random_uniform((room - size) / unit + 1) * unit;
}

static bool fill(int step, Step *s, uint64_t pages) {
    Cell *c = s->cells;
    uint64_t one = somewhere(pages, PAGE, 16, 16), two = somewhere(pages + PAGE, PAGE, 16, 16);
    switch (step) {
    case 1: return make4(s, &c[0], one, POINTS) && make4(s, &c[1], two, POINTS);
    case 2: return make4(s, &c[0], one, 150 + arc4random_uniform(101));
    case 3: return make4(s, &c[0], one, float_bits(72.5f)) && make8(s, &c[1], two, double_bits(41.25));
    case 4: return make4(s, &c[0], one, AIR);
    case 5: {
        for (int i = 0; i < 3; i++) if (!make4(s, &c[i], one + 4 * (uint64_t)i, i == 0 ? 12 : i == 1 ? 30 : 7)) return false;
        uint64_t singles = somewhere(pages + PAGE, PAGE, PRACTICE_SINGLES * PRACTICE_SINGLE_STRIDE, 16);
        if (!make4(s, &c[3], singles, single(0))) return false;
        for (int i = 1; i < PRACTICE_SINGLES; i++) if (!poke4(s, singles + (uint64_t)i * PRACTICE_SINGLE_STRIDE, single(i))) return false;
        return true;
    }
    case 6: {
        uint64_t text = somewhere(pages, PAGE, 32, 32), wide = somewhere(pages + PAGE, PAGE, 64, 64), word;
        for (int i = 0; i < 4; i++) {
            memcpy(&word, CLOSED + 8 * i, 8);
            if (!make8(s, &c[i], text + 8 * (uint64_t)i, word)) return false;
        }
        for (int i = 0; i < 2; i++) {
            memcpy(&word, CLOSED_WIDE + 4 * i, 8);
            if (!make8(s, &c[4 + i], wide + 8 * (uint64_t)i, word)) return false;
        }
        return true;
    }
    case 7: return make4(s, &c[0], one, COINS) && make4(s, &c[1], two, COINS);
    case 8: {
        uint64_t key = somewhere(pages + 2 * PAGE, PAGE, 16, 16);
        return make4(s, &c[2], key, KEY) && make8(s, &c[1], two, key) && make8(s, &c[0], one, two);
    }
    default:
        for (int i = 0; i < 4; i++) {
            uint64_t figure = somewhere(pages + (uint64_t)i * (PAGE / 4), PAGE / 4, FIGURE, FIGURE);
            if (!poke8(s, figure, (uint64_t)NAMES[i]) || !make4(s, &c[i], figure + ENERGY_AT, float_bits(ENERGIES[i]))
                || !poke4(s, figure + ROUND_AT, arc4random()) || !make4(s, &c[4 + i], figure + GROUP_AT, i < 2 ? 1 : 2)) return false;
            for (int k = 0; k < FILLERS; k++) if (!poke4(s, figure + FILLER_AT + 4 * (uint64_t)k, arc4random())) return false;
        }
        return true;
    }
}

// ---------------------------------------------------------------- what happened: each reads what is there now and changes no value
static PracticeHappened judge_points(const Step *s) {
    uint32_t v, shown;
    if (!get4(&s->cells[0], &v) || !get4(&s->cells[1], &shown)) return PracticeHappenedBroken;
    if (changed4(&s->cells[0], v)) return v == POINTS_ASKED ? PracticeHappenedRight : PracticeHappenedWrongValue;
    return changed4(&s->cells[1], shown) ? PracticeHappenedOnlyCopy : PracticeHappenedNothing;
}

static PracticeHappened judge_number(const Cell *c, uint32_t asked) {
    uint32_t v;
    if (!get4(c, &v)) return PracticeHappenedBroken;
    return !changed4(c, v) ? PracticeHappenedNothing : v == asked ? PracticeHappenedRight : PracticeHappenedWrongValue;
}

static bool is_500(double d) { return d >= 499.99 && d <= 500.01; }   // false for "not a number"

static PracticeHappened judge_decimals(const Step *s) {
    uint32_t heat;
    uint64_t fuel;
    if (!get4(&s->cells[0], &heat) || !get8(&s->cells[1], &fuel)) return PracticeHappenedBroken;
    bool heat_changed = changed4(&s->cells[0], heat), fuel_changed = fuel != show8(&s->cells[1].value);
    if (!heat_changed && !fuel_changed) return PracticeHappenedNothing;
    if ((heat_changed && !is_500(to_float(heat))) || (fuel_changed && !is_500(to_double(fuel)))) return PracticeHappenedWrongValue;
    return heat_changed && fuel_changed ? PracticeHappenedRight : PracticeHappenedOneOfTwo;
}

static PracticeHappened judge_three(const Step *s) {
    uint32_t v[3], copy;
    for (int i = 0; i < 3; i++) if (!get4(&s->cells[i], &v[i])) return PracticeHappenedBroken;
    bool middle = changed4(&s->cells[1], v[1]), beside = changed4(&s->cells[0], v[0]) || changed4(&s->cells[2], v[2]);
    PracticeHappened it = middle ? (v[1] == MIDDLE_ASKED ? PracticeHappenedRight : PracticeHappenedWrongValue)
        : beside ? PracticeHappenedOther : PracticeHappenedNothing;
    memset_s(v, sizeof v, 0, sizeof v);   // the three together, once more
    if (it != PracticeHappenedNothing) return it;
    uint64_t singles = show8(&s->cells[3].at);
    for (int i = 0; i < PRACTICE_SINGLES; i++) {
        if (!peek4(singles + (uint64_t)i * PRACTICE_SINGLE_STRIDE, &copy)) return PracticeHappenedBroken;
        if (copy != single(i)) return PracticeHappenedOnlyCopy;
    }
    return PracticeHappenedNothing;
}

static PracticeHappened judge_text(const Step *s) {
    uint64_t words[4], wide;
    bool changed = false, copy = false;
    for (int i = 0; i < 4; i++) {
        if (!get8(&s->cells[i], &words[i])) return PracticeHappenedBroken;
        if (words[i] != show8(&s->cells[i].value)) changed = true;
    }
    for (int i = 4; i < 6; i++) {
        if (!get8(&s->cells[i], &wide)) return PracticeHappenedBroken;
        if (wide != show8(&s->cells[i].value)) copy = true;
    }
    if (!changed) return copy ? PracticeHappenedOnlyCopy : PracticeHappenedNothing;
    if (memcmp(words, OPENED, 7) == 0) return PracticeHappenedRight;
    return memcmp(words, OPENED, 6) == 0 ? PracticeHappenedWrongEnd : PracticeHappenedWrongValue;
}

static PracticeHappened judge_figures(const Step *s) {
    uint32_t energy, group[4];
    bool other = false;
    for (int i = 0; i < 4; i++) {
        if (!get4(&s->cells[i], &energy) || !get4(&s->cells[4 + i], &group[i])) return PracticeHappenedBroken;
        if (changed4(&s->cells[i], energy) || (i != 2 && changed4(&s->cells[4 + i], group[i]))) other = true;
    }
    if (changed4(&s->cells[6], group[2])) return group[2] == group[0] && group[2] == group[1] ? PracticeHappenedRight : PracticeHappenedWrongValue;
    return other ? PracticeHappenedOther : PracticeHappenedNothing;
}

/// Over both pointers as they stand in memory. False: one of them was changed, or leads nowhere.
static bool follow(const Step *s, uint32_t *key) {
    uint64_t second, at;
    return get8(&s->cells[0], &second) && second == show8(&s->cells[0].value)
        && peek8(second, &at) && at == show8(&s->cells[1].value) && peek4(at, key);
}

static PracticeHappened judge_key(const Step *s) {
    uint32_t v;
    if (!follow(s, &v)) return PracticeHappenedBroken;
    return !changed4(&s->cells[2], v) ? PracticeHappenedNothing : v == KEY_ASKED ? PracticeHappenedRight : PracticeHappenedWrongValue;
}

// ---------------------------------------------------------------- what the program does itself
/// Whether `ms` have gone by. A clock that went back starts the wait anew.
static bool is_due(Step *s, uint64_t now, uint64_t ms) {
    if (now < s->last) s->last = now;
    return now - s->last >= ms;
}

/// One second, never several at once: nobody looks while the window cannot be seen.
static PracticeHappened breathe(Step *s, uint64_t now) {
    PracticeHappened it = judge_number(&s->cells[0], AIR);
    if (it == PracticeHappenedBroken || !is_due(s, now, AIR_MS)) return it;
    s->last = now;
    if (it == PracticeHappenedRight) {
        if (s->count < AIR_TIMES) s->count++;
        if (s->count >= AIR_TIMES) s->done = 1;
    } else {
        if (it == PracticeHappenedNothing && s->count > 0) it = PracticeHappenedNotHeld;
        s->count = 0;
    }
    uint32_t bits;
    if (!get4(&s->cells[0], &bits)) return PracticeHappenedBroken;
    int32_t v = to_whole(bits);
    return put4(s, &s->cells[0], v > 0 ? (uint32_t)(v - 1) : AIR) ? it : PracticeHappenedBroken;
}

/// Another multiple of 16 in the same page.
static uint64_t elsewhere(uint64_t page, uint64_t now) {
    const uint32_t places = PAGE / 16;
    return page + (now / 16 % places + 1 + arc4random_uniform(places - 1)) % places * 16;
}

/// The key and the pointer to it get new places, and the key is KEY again: 777 there is written from outside each time. The first
/// pointer changes last, so that the way is whole at every moment.
static bool move_key(Step *s) {
    Cell *c = s->cells, second = c[1], key = c[2];
    uint64_t pages = show8(&s->pages), old_second = show8(&second.at), old_key = show8(&key.at);
    uint64_t new_second = elsewhere(pages + PAGE, old_second), new_key = elsewhere(pages + 2 * PAGE, old_key);
    hide8(&second.at, new_second);
    hide8(&key.at, new_key);
    if (!put4(s, &key, KEY) || !put8(s, &second, new_key) || !put8(s, &c[0], new_second)) return false;
    c[1] = second;
    c[2] = key;
    return poke8(s, old_second, 0) && poke4(s, old_key, 0);
}

static PracticeHappened go_on(Step *s, uint64_t now) {
    PracticeHappened it = judge_key(s);
    if (it == PracticeHappenedBroken) { s->running = 0; return it; }
    if (!s->running || !is_due(s, now, MOVE_MS)) return it;
    s->last = now;
    if (it != PracticeHappenedRight) {
        s->running = 0;
        return it == PracticeHappenedNothing ? PracticeHappenedNotHeld : it;
    }
    if (s->count < MOVES) s->count++;
    if (s->count >= MOVES) { s->running = 0; s->done = 1; return it; }
    if (move_key(s)) return it;
    s->running = 0;
    return PracticeHappenedBroken;
}

static PracticeHappened see(int step, Step *s, uint64_t now) {
    PracticeHappened it;
    uint32_t v;
    switch (step) {
    case 1:
        it = judge_points(s);
        // What is only shown follows the points, whoever changed them.
        if (it != PracticeHappenedBroken && !(get4(&s->cells[0], &v) && put4(s, &s->cells[1], v))) it = PracticeHappenedBroken;
        break;
    case 2: it = judge_number(&s->cells[0], BAR_ASKED); break;
    case 3: it = judge_decimals(s); break;
    case 4: it = breathe(s, now); break;
    case 5: it = judge_three(s); break;
    case 6: it = judge_text(s); break;
    case 7: it = get4(&s->cells[0], &v) && get4(&s->cells[1], &v) ? PracticeHappenedNothing : PracticeHappenedBroken; break;   // only Check compares
    case 8: it = go_on(s, now); break;
    default: it = judge_figures(s);
    }
    if (it == PracticeHappenedRight && step != 4 && step != 8) s->done = 1;
    if (it != PracticeHappenedNothing) s->happened = (uint32_t)it;
    return it;
}

/// Compares the two. When they differ, the old number comes back; when they agree, it counts.
static bool check_coins(Step *s) {
    Cell *c = s->cells;
    uint32_t a, b, old = show4(&c[0].value);
    if (!get4(&c[0], &a) || !get4(&c[1], &b)) return false;
    PracticeHappened it = PracticeHappenedNothing;
    if (a != b) it = changed4(&c[0], a) && changed4(&c[1], b) ? PracticeHappenedWrongValue : PracticeHappenedOneOfTwo;
    else if (changed4(&c[0], a)) it = a == COINS_ASKED ? PracticeHappenedRight : PracticeHappenedWrongValue;
    s->happened = (uint32_t)it;
    if (it == PracticeHappenedRight) s->done = 1;
    uint32_t stays = a == b ? a : old;
    return put4(s, &c[0], stays) && put4(s, &c[1], stays);
}

static bool play_round(Step *s) {
    for (int i = 0; i < 4; i++) {
        uint32_t bits;
        if (!get4(&s->cells[i], &bits)) return false;
        float energy = to_float(bits), less = 1 + 0.25f * (float)arc4random_uniform(13);
        energy = energy > 10 && energy <= 100 ? energy - less : ENERGIES[i];   // also for "not a number"
        if (!put4(s, &s->cells[i], float_bits(energy)) || !poke4(s, show8(&s->cells[i].at) - ENERGY_AT + ROUND_AT, arc4random())) return false;
    }
    return true;
}

static bool act(Step *s, PracticeButton button, uint64_t now) {
    Cell *c = s->cells;
    uint32_t bits;
    uint64_t wide;
    switch (button) {
    case PracticeButtonSpend: {
        if (!get4(&c[0], &bits)) return false;
        int32_t v = to_whole(bits);
        bits = v >= SPENT ? (uint32_t)(v - SPENT) : POINTS;
        return put4(s, &c[0], bits) && put4(s, &c[1], bits);
    }
    case PracticeButtonHit:
    case PracticeButtonRest: {
        if (!get4(&c[0], &bits)) return false;
        int32_t v = to_whole(bits), by = 3 + (int32_t)arc4random_uniform(10);
        v = v < 1 ? 1 : v > BAR_MOST ? BAR_MOST : v;
        v = button == PracticeButtonHit ? v - by : v + by;
        return put4(s, &c[0], (uint32_t)(v < 1 ? 1 : v > BAR_MOST ? BAR_MOST : v));
    }
    case PracticeButtonNothing: return true;
    case PracticeButtonHeat: {
        if (!get4(&c[0], &bits)) return false;
        float f = to_float(bits);
        return put4(s, &c[0], float_bits(f >= 0 && f < 95 ? f + 1.75f : 20.5f));
    }
    case PracticeButtonFuel: {
        if (!get8(&c[1], &wide)) return false;
        double d = to_double(wide);
        return put8(s, &c[1], double_bits(d >= 0 && d < 95 ? d + 2.25 : 10.75));
    }
    case PracticeButtonCheck: return check_coins(s);
    case PracticeButtonMove: return move_key(s);
    case PracticeButtonMoveFive:
        if (!move_key(s)) return false;
        s->running = 1;
        s->count = 0;
        s->last = now;
        return true;
    case PracticeButtonRound: return play_round(s);
    }
    return false;
}

static int step_of(PracticeButton button) {
    switch (button) {
    case PracticeButtonSpend: return 1;
    case PracticeButtonHit: case PracticeButtonRest: case PracticeButtonNothing: return 2;
    case PracticeButtonHeat: case PracticeButtonFuel: return 3;
    case PracticeButtonCheck: return 7;
    case PracticeButtonMove: case PracticeButtonMoveFive: return 8;
    case PracticeButtonRound: return 9;
    }
    return 0;
}

// ---------------------------------------------------------------- for the caller
/// Numbers that the calls before left on the stack would be hits of a search. Called last, by what the caller calls.
__attribute__((noinline)) static void wipe_stack(void) {
    char below[4096];
    memset_s(below, sizeof below, 0, sizeof below);
}

static Step *step_at(int step) { return step >= 1 && step <= PRACTICE_STEPS ? &steps[step - 1] : NULL; }

bool practice_start(int step, uint64_t now) {
    Step *s = step_at(step);
    if (!s) return false;
    uint64_t old = show8(&s->pages);
    if (old != 0 && old == show8(&s->pages_again)) mach_vm_deallocate(mach_task_self(), old, SPACE);
    memset(s, 0, sizeof *s);
    s->last = now;
    mach_vm_address_t pages = 0;
    if (mach_vm_allocate(mach_task_self(), &pages, SPACE, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) return false;
    arc4random_buf(&s->pages.key, sizeof s->pages.key);
    arc4random_buf(&s->pages_again.key, sizeof s->pages_again.key);
    hide8(&s->pages, pages);
    hide8(&s->pages_again, pages);
    bool made = fill(step, s, pages);
    wipe_stack();
    return made;
}

bool practice_press(int step, PracticeButton button, uint64_t now) {
    Step *s = step_at(step);
    if (!s || step_of(button) != step) return false;
    PracticeHappened before = see(step, s, now);   // a change from outside counts before the button goes over it
    if (before == PracticeHappenedBroken || (step == 8 && s->running)) return false;
    s->happened = (uint32_t)before;
    bool acted = act(s, button, now);
    if (!acted) s->happened = PracticeHappenedBroken;
    wipe_stack();
    return acted;
}

static PracticeLook look_at(int step, Step *s, uint64_t now) {
    PracticeLook look;
    memset(&look, 0, sizeof look);
    see(step, s, now);
    look.happened = s->happened <= PracticeHappenedBroken ? (PracticeHappened)s->happened : PracticeHappenedNothing;
    look.done = s->done != 0;
    const Cell *c = s->cells;
    uint32_t bits = 0;
    uint64_t wide = 0;
    switch (step) {
    case 2: {
        int32_t v = get4(&c[0], &bits) ? to_whole(bits) : 0;
        look.whole[0] = (v < 0 ? 0 : v > BAR_MOST ? BAR_MOST : v) * 1000 / BAR_MOST;
        break;
    }
    case 3:
        if (get4(&c[0], &bits)) look.real[0] = to_float(bits);
        if (get8(&c[1], &wide)) look.real[1] = to_double(wide);
        break;
    case 5: for (int i = 0; i < 3; i++) if (get4(&c[i], &bits)) look.whole[i] = to_whole(bits); break;
    case 6: for (int i = 0; i < 4; i++) if (get8(&c[i], &wide)) memcpy(look.text + 8 * i, &wide, 8); break;
    case 8:
        if (follow(s, &bits)) look.whole[0] = to_whole(bits);
        look.whole[1] = s->count;
        break;
    case 9:
        for (int i = 0; i < 4; i++) {
            if (get4(&c[i], &bits)) look.real[i] = to_float(bits);
            if (get4(&c[4 + i], &bits)) look.whole[i] = to_whole(bits);
        }
        break;
    default:
        if (get4(&c[0], &bits)) look.whole[0] = to_whole(bits);
        if (step == 4) look.whole[1] = s->count;
    }
    return look;
}

PracticeLook practice_look(int step, uint64_t now) {
    Step *s = step_at(step);
    if (!s) return (PracticeLook){0};
    PracticeLook look = look_at(step, s, now);
    wipe_stack();
    return look;
}

uint64_t practice_place(int step, int which) {
    const Step *s = step_at(step);
    static const int PLACES[PRACTICE_STEPS] = {2, 1, 2, 1, 2, 2, 2, 3, 4};
    if (!s || which < 0 || which >= PLACES[step - 1]) return 0;
    uint64_t at = show8(&s->cells[step == 5 ? 3 * which : step == 6 ? 4 * which : which].at);
    return step == 9 && at != 0 ? at - ENERGY_AT : at;
}
