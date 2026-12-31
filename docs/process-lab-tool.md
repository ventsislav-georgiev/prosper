# The memory tool of Process Lab

`ProsperMemoryTool` is the only program of Prosper that may read or change the memory of another program. Prosper starts
it as a child, one for each program a person opens, and talks to it over a pipe. No bundle has it yet: `bundle.sh` takes
it along only with `PROSPER_MEMORY_TOOL=1`, and nothing sets that. Without it Process Lab is not in the list of extensions.

## How the two prove each other

`StagePeer` has the whole order. In short:

1. The tool looks at its parent first: the process that started it, the same user, signed as `eu.illegible.prosper` with the
   tool's own team. Before macOS 15.4 it cannot tell who started it, and ends.
2. Prosper then looks at the tool: the pid it started, the same user, signed as `ProsperMemoryTool` with Prosper's own team
   (`PortKeeper.systemSigned`). The tool hears of no program before that.
3. After each read both look again whether the other end is still the same process.

A build without a team (self-signed, ad hoc) trusts nobody, so there Process Lab opens nothing.

## What is checked where

| Where | What |
| --- | --- |
| `nested-entitlements.sh sign` | gives the tool its one right, `com.apple.security.cs.debugger` |
| `nested-entitlements.sh check` | that right and no other; no other program has it; no word of a debug build; the seal |
| `bundle.sh`, `check_memory_tool` | after the last signature: the rule of step 2, word for word, and the hardened runtime |
| `release.yml`, before Apple gets it | once more: the name, the hardened runtime, exactly the one right |
| `scripts/ci/nested_entitlements_test.py` | all of these on made-up programs, and that nothing sets the switch |

## Pausing the program (#3451)

With the yes for changing, the tool can make the program stand still (`LabCall.pause`) and let it go on (`goOn`). It holds one pause at
a time, and a token of the kernel for it: with the end of the tool, also a crash, the kernel gives that back and the program goes on.
The tool never pauses what is in `LabBrakes`. Whoever adds a program to Prosper adds it there; a row compares it with `Package.swift`.

## The map of pointers (#3467)

`LabCall.mapStart` makes a map of the pointers of the opened program (`PointerMapJob`), never beside a search: whichever comes second is
refused. `cancel` ends either. The map stays open in the tool (`LabMap`), which will also search it: Prosper hears numbers, never a path. Its
file loses its name as soon as it is open, so it goes with the tool, also in a crash. What a crash leaves before that is taken away at the
next start, once it is a minute old. Nothing in Prosper asks for a map yet.

## Whether the person pressed (#3425, #3475)

A click, or a Tab and Space, counts at once only when the event says that a device made it and no other program could have changed it on
its way: no foreign active event tap for the mouse, or for the keys, since the question opened (`LabTaps`: enabled, not listen-only,
neither Prosper's nor of macOS). If one was there, if the list changed meanwhile or if macOS gives no list, macOS asks for Touch ID or
the password instead; nothing is refused.

Limits, which nothing here sees:

- A program can move the pointer under a real click, so that the click lands elsewhere.
- A virtual device (a driver, or a program with the right to make one) sends events that look like those of a real one.
- A program that holds a keyboard or mouse for itself through IOKit is not in the list of event taps, so this check does not see it.
- A tap that was there before the question, switched off, and is on for less than a tenth of a second between two looks: macOS tells of
  taps that are added or removed, not of ones that are switched.
- After a no to macOS only a press by the hand counts. With such a tap there is none, so the question has to be refused and asked anew.

## One question at a time

The question is a window of the tool, so two tools could ask at the same place. `ProcessLabTurns` gives one tool the turn. The
next one waits until the process before it is gone; one that hangs is ended after about four seconds.

## The list before the switch

In this order. The switch is set only when every line is done.

1. These planted faults are killed (`scripts/mutants/lists`): #3053 m11 and m12, #3210, #3390, #3392, #3396, #3397, #3401,
   #3407, #3411, #3418, #3419, #3400, #3416, #3420, #3421, #3422, #3425, #3426, #3432, #3433, #3434, #3438, #3439, #3451, #3467, #3363 and #3475.
2. #3420 has landed (done), with its row that starts a real program.
3. #3210's last round, R1 to R3, and who pressed the button of the question (#3425: P3, whether a program can make up a click or key
   of the person) are settled. R2 of #3210 by hand: a program below a session's master, one whose parent has ended, one from `open`.
   Before an agent may cause a question (#3073): the session's master is on the wire, and the tool ends with the session.
   #3434: the sheet for several results refuses when the results have changed meanwhile (R1), and its rows of R2.
   By hand: the lists of #3392, #3400, #3407, #3425 and #3438.
4. A real release build of the tool has neither word of a debug build, and the debug build beside it has both.
5. The looks after the last signature and before Apple gets it are there (done, #3363).
6. The security session has read the whole and said yes; it also reads the entry that sets the switch.
7. The step that sets the switch sets it for `bundle.sh` in `release.yml`, takes the `if` around the look there away, so that a
   missing tool is an error, and changes the row that forbids the switch.
8. A signed beta shows that both ends prove each other, before anybody opens a program with it.
9. Before the clean-up program is in a bundle (#3211): R2 of #3432 and the conditions of #3211, #3433 and #3439.
