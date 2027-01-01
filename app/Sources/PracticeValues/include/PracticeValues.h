// #3554: the nine steps of the practice program of Process Lab: their values in memory, their buttons and their rules. The
// practice program shows them in a window; the sample host of the tests (MemoryPractice) gives them out on orders.
//
// No text is made here, no clock is read and nothing runs by itself: the caller hands in the time in milliseconds, and a step
// goes on only while somebody looks at it. One thread at a time.
#ifndef PRACTICE_VALUES_H
#define PRACTICE_VALUES_H

#include <stdbool.h>
#include <stdint.h>

enum { PRACTICE_STEPS = 9, PRACTICE_PLACES = 4, PRACTICE_SINGLES = 600, PRACTICE_SINGLE_STRIDE = 16 };

typedef enum __attribute__((enum_extensibility(closed))) PracticeButton : int32_t {
    PracticeButtonSpend,      // 1: takes 7
    PracticeButtonHit,        // 2: less
    PracticeButtonRest,       // 2: more
    PracticeButtonNothing,    // 2: the same
    PracticeButtonHeat,       // 3
    PracticeButtonFuel,       // 3
    PracticeButtonCheck,      // 7
    PracticeButtonMove,       // 8
    PracticeButtonMoveFive,   // 8: five moves, two seconds apart
    PracticeButtonRound,      // 9
} PracticeButton;

typedef enum __attribute__((enum_extensibility(closed))) PracticeHappened : int32_t {
    PracticeHappenedNothing,
    PracticeHappenedRight,        // changed from outside to what the step asks for; steps 4 and 8 want it several times
    PracticeHappenedWrongValue,   // the right place, another number or text
    PracticeHappenedWrongEnd,     // 6: "opened", but the text goes on behind it
    PracticeHappenedOnlyCopy,     // 1, 5, 6: a copy that means nothing
    PracticeHappenedOneOfTwo,     // 3, 7: only one of the two
    PracticeHappenedOther,        // 5, 9: a neighbour of what was asked for
    PracticeHappenedNotHeld,      // 4, 8: it was not there again in time
    PracticeHappenedBroken,       // the way to the value is broken, or its memory is gone: only a new start helps
} PracticeHappened;

/// What to show. Any number of its type can stand here, "not a number" and endless too.
typedef struct {
    PracticeHappened happened;   // since the last button
    bool done;                   // stays until the step is started again
    int64_t whole[4];   // 1: points. 2: the bar in thousandths. 4: air, times held. 5: the three. 7: coins. 8: key, moves held. 9: groups
    double real[4];     // 3: heat, fuel. 9: energies
    char text[33];      // 6: any bytes, and a zero
} PracticeLook;

/// Starts a step, also again: new pages, a new place in them. False: no such step or no memory.
bool practice_start(int step, uint64_t now);

/// False: the step has no such button, cannot take it now, or its way is broken.
bool practice_press(int step, PracticeButton button, uint64_t now);

PracticeLook practice_look(int step, uint64_t now);

/// For tests only; the practice program never tells a place. 0 when there is none.
/// 1: points, the shown copy. 2: bar. 3: heat, fuel. 4: air. 5: the three, the first of the singles. 6: text, its UTF-16 copy.
/// 7: coins, their second copy. 8: first pointer, second pointer, key. 9: the four figures.
uint64_t practice_place(int step, int which);

#endif
