# The memory tool of Process Lab

`ProsperMemoryTool` is the only program of Prosper that may read or change the memory of another program. Prosper starts
it as a child, one for each program a person opens, and talks to it over a pipe. No bundle has it yet: `bundle.sh` takes
it along only with `PROSPER_MEMORY_TOOL=1`, and nothing sets that. Without it Process Lab is not in the list of extensions.

The practice program (`Contents/MacOS/ProcessLabPractice`) goes into the bundle with the tool and never without it: hardened and with
no right at all. Prosper never starts that file, and started from there it ends at once: it is only the source of a copy that is
signed anew on the Mac. It is the one program of Prosper that `LabBrakes.never` leaves out, because a person practises Pause on it.

## How the two prove each other

`StagePeer` has the whole order. In short:

1. The tool looks at its parent first: the process that started it, the same user, signed as `eu.illegible.prosper` with the
   tool's own team. Before macOS 15.4 it cannot tell who started it, and ends.
2. Prosper then looks at the tool: the pid it started, the same user, signed as `ProsperMemoryTool` with Prosper's own team
   (`PortKeeper.systemSigned`). The tool hears of no program before that.
3. After each read both look again whether the other end is still the same process.

A build without a team (self-signed, ad hoc) trusts nobody, so there Process Lab opens nothing.

## The copy that is practised on (#3558)

The program in the bundle is hardened, so macOS lets no program read its memory. At a press of Practice, and never otherwise, Prosper writes its bytes
into `~/Library/Application Support/Prosper/Process Lab/Practice`, signs them there for nobody and without the hardened mark, reads that
back, and starts the copy through macOS. It is never a child of Prosper: macOS would answer its questions with what Prosper may do. Only the
process that macOS names, at exactly the path of the copy, is offered for opening, and the tool asks for it as for any other program. Nothing
trusts "this is our copy". Switched off, the copy is taken away unless it runs.

A limit: every step of ours opens the folders one below the other and follows no link, but `codesign` takes a path. In the moment between
writing and signing, another program of the same person could put a link there, and `codesign` would sign again what it leads to. That was
accepted: it opens nothing and starts nothing. Should Prosper ever have a way to start a program without its own permissions, `codesign` goes that way.

## What is checked where

| Where | What |
| --- | --- |
| `nested-entitlements.sh sign` | gives the tool its one right, `com.apple.security.cs.debugger` |
| `nested-entitlements.sh check` | that right and no other; no other program has it; no word of a debug build; the seal |
| `bundle.sh`, `check_memory_tool` | after the last signature: the rule of step 2, word for word, and the hardened runtime |
| `release.yml`, before Apple gets it | once more: the name, the hardened runtime, exactly the one right |
| `scripts/ci/nested_entitlements_test.py` | all of these on made-up programs, and that nothing sets the switch |

## Started as only reading (#3559)

Whoever makes a tool says what it may do with the program (`LabReach`): `lab` or `onlyReading`. Nothing has a default for it, and the word
goes over the wire in the opening, before the question. One the tool does not know ends it, as any broken word does. Process Lab says
`lab`, and for it nothing is different. The memory windows of the Process Inspector say `onlyReading` (#3561).

With `onlyReading`:

- The question has one yes, "Allow Reading". An answer for changing is a no, before any port is asked for.
- The tool answers five calls: `regions`, `readMany`, `textsStart`, `textsStop` and `texts` (`LabCall.isOnlyReading`). Any other is refused
  as `onlyReading`. It is a list of what is allowed, without a default, so a call that is added later does not compile until it is in it or not.
- No `LabHand` is made. Only that asks for the port that can change the program.
- `stop`, `cancel`, the end of the pipe and the end of the program do the same as in Process Lab, also while texts are looked for.

This is the tool's own code. Its right, `com.apple.security.cs.debugger`, is the same in both, and macOS would allow changing too.

In Prosper the Inspector never has the tool itself. `ProcessLabToolCalls.reader` makes it and hands over a `MemoryReading`, which has five
functions and no word for changing. `ProcessMemoryDesk` has the one program that may be read: it opens nothing while its switch (Tools >
Memory Contents) is off, while Process Lab has a program open, or for a second program. The lab may take the turn from it. The access
ends with the program, the last memory window, a locked screen or another user in front, the switch, the Process Inspector, Prosper, or
ten minutes without a call, which the tool counts. At a lock nothing more is read, and a look for
texts or a save that runs ends too. A save (#3563, `ProcessBytesSave`) asks the same five functions, holds no access, and leaves no part of its file.

### It ends after ten minutes without a call (#3560)

- Each call starts the ten minutes anew, also one that is refused. `cancel` is no call.
- They begin with the opening, so they also run while the tool's question or the one of macOS stands. Then the question of the tool goes and
  the tool ends; a port that macOS still gives after that is given back. A yes does not start them anew.
- They do not run while texts are looked for, and begin anew when the last look ends.
- The last word is `failed(.unused)`, "Access ended after ten minutes without use." Calls without an answer get none.
- They count on `CLOCK_MONOTONIC_RAW`, which goes on while the Mac sleeps and which nobody can set. There is one alarm (`LabAlarm`), a
  timer of the kernel on the same clock. When it rings and a call came meanwhile, it is set for what is left. After sleep the tool looks
  at the clock before it takes a word from the pipe and before it goes on with what was under way, so the alarm may come last.
- If macOS gives no alarm, the tool ends before it asks.

Started for the lab, the tool has no such limit, no alarm, and does not look at that clock.

## The order at the start (#3560)

1. `RLIMIT_CORE` is set to 0, soft and hard (`LabProgram.noCoreFile`), however the tool was started. A crash then leaves no core file with what
   was read. If macOS refuses, the tool ends: `LabProgram.from` gives no program without it, so there is no server and no port.
2. The words of the start, the lifeline and the server.
3. The two prove each other (above), the opening comes, and with `onlyReading` the ten minutes begin.
4. The program is looked at, the person is asked, and only then macOS for the port.

A crash report of macOS is no core file. It has the registers and the call stack, and this does not change it.

## Pausing the program (#3451)

With the yes for changing, the tool can make the program stand still (`LabCall.pause`) and let it go on (`goOn`). It holds one pause at
a time, and a token of the kernel for it: with the end of the tool, also a crash, the kernel gives that back and the program goes on.
The tool never pauses what is in `LabBrakes`. Whoever adds a program to Prosper adds it there; a row compares it with `Package.swift`.

## The map of pointers (#3467)

`LabCall.mapStart` makes a map of the pointers of the opened program (`PointerMapJob`), never beside a search: whichever comes second is
refused. `cancel` ends either. The map stays open in the tool (`LabMap`), which also searches it (below): of what is in the map Prosper hears
numbers only. Its file loses its name as soon as it is open, so it goes with the tool, also in a crash. What a crash leaves before that is taken away at the
next start, once it is a minute old. Nothing in Prosper asks for a map yet.

## The open file of the map or of the paths (#3614)

Prosper can hold the file of a saved start open. It never reads that file and never maps it, and of what is in it Prosper hears numbers only.
One type holds it (`StageFile`): it can look at what the file is, send it and close it, and gives its number to nobody. Only the
model of the saved starts asks for one (#3617), and no script, no agent and no `ctl` has a way to it.

Version 17 of the wire. `handMap(address)` and `handPaths` are answered by `handed(size)`, and the open file goes with the first byte of that frame.
Nothing is made for it, and a map with names that a person gave stays in the tool. Each end looks at the file: open for reading only, a regular file
of this user without a name, as long as was said, 20 GB at most. Both ends read this pipe with `recvmsg` alone (`StagePipe.receiveLoad`), as a plain
read leaves a file that came along open in the reader. A file without a message that needs one, a message without its file, two files at once, or
more than there is room for: all are closed and the pipe has ended. Who sent it is asked before that.

### A saved start goes back (#3615)

Version 18 of the wire. `takeStart(number, address, size)` brings such a file to the next tool, the same way round: the open file goes with the
first byte of the frame. Both ends look at it as above. The tool makes a clone of its own without a name, takes it only when its tables are those of
a map, and refuses a map with names that a person gave, one of another program (the path of the main program in the file against the one macOS
loaded here) and an address in no region of it. Another version of the same program is taken, and the answer says so. It reads the tables for that,
never the pairs. Numbers go from 1 to 16; one that is there already is replaced. All starts together have 20 GB, by the sizes of the files as they
were checked, and 10 GB stay free on the disk. None is taken while a search for paths runs.

`pathsStart` names the starts it compares with. An unknown number is refused (`noStart`), and with none it is the search below. The comparison
(`PointerComparison`) is made in the work of the search, where `cancel` ends it too, never in the call. What it cannot compare is said as news
(`pathsStopped`) with a reason and the number of that start. `pathsFound` says how many libraries a start does not have and how many it has in
another version. Once the end of a search is said, no start is held any more, named or not, however it ended; they also go when the program is closed.
A search that is refused leaves them. No script, no agent and no `ctl` can hand one over.

### A list of paths goes back, and is checked (#3616)

Version 19 of the wire. `takePaths(size)` brings the list of an earlier start to the next tool, the same way round and looked at the same way at both
ends. The tool makes a clone of its own without a name and reads every row of it once. A list of another program is refused (`otherProgram`): the path
of the main program in the file counts, and when no path of the list starts in the main program, only the same build. The list is then followed in the
program as it runs now; a library that is not there, or there twice, is missing and gives no address. The list that was there goes only when the new
one is whole. None is taken while a search for paths or a check runs.

`checkPaths(address)` (`LabCheck`) keeps the paths that lead to that address now, as a new list. It is one of the long jobs and is told as often as the
map (`checkProgress`), then `pathsChecked` says how many there were and are, and how many libraries are missing or of another version. It never asks at
a limit. A cancel, too little free space, the end of the program or a fault of the file end it with `checkStopped`, and the list that was there stays.
An address where nothing can be read is refused (`notInMemory`). No script, no agent and no `ctl` can ask for either.

### The saved starts in the app (#3617)

Version 20 of the wire. The app holds the files (`ProcessLabStarts`, one for each window of the paths) and never reads them: what it has is a
`MemoryStartFile`, which tells its size. At most 4 starts and 20 GB together. They stay when the program ends, and are closed with Forget Starts, with
the window of Process Lab, when the lab is switched off and when Prosper ends. They never have a name on the disk. A start is of the program whose path
macOS gives, never of a name. The same start saved twice replaces the older one.

The way to the tool is `MemoryStartsTool`, apart from `MemoryAsk`, and is there only while the lab's own program is open (`ProcessLabStartsDoor`). An
access that only reads (`owner` is not the lab) gets `onlyReading`. No script, no agent and no `ctl` can ask for any of it.

`letGoStarts` makes the tool forget too: all starts, and the list when it came from one or a check made it of such a list. A list that a search found in
the program as it runs stays. A cancel ends a taking (`takePaths`) as well, also one that still waits for its turn: each call knows how many cancels
there were when it came. The list that was there stays then.

**In the window (#3618).** One line between the options and the map (`ProcessLabStartsLine`), 32 high, with what to do next, each saved start with its
time and address, and the buttons; all of it comes from `ProcessLabStarts.line`. Until the first start is saved there is no line, only Save This Start
beside the map. Cancel ends what runs for the starts and nothing else: the tool has one cancel for whatever runs, so it does not hear of it while a
search for a value, a look for texts or a map runs there (`runsBesidePaths`). A list that it takes all the same is let go, and the cancel of a check is
sent once the other one is refused or over. Ways are checked once in each start. While the line waits for the program to start again and can be seen, the
window of Process Lab reads its list of programs for "Open Again" (`waysWait`), also when that window is covered, and never otherwise. VoiceOver is
told once how a saving, a search or a check ended, never while the window is hidden. The addresses stay in the window.

### A stopped search goes on (#3628)

Version 21 of the wire. What a stopped search has not gone through (`PointerPathsRest`) is a few KB in the tool's memory, beside the map and the list,
and is never written. `pathsFound` says that there is a rest, and how much was done, in thousandths and as a guess. `pathsGoOn` copies the list into a
new file without a name and searches on from there: no path twice and none missing, however often it is stopped. After an end at a limit that limit is
twice as high. What ends this early (no room, a cancel while it copies, other starts) leaves the old list and the rest as they were.

The rest goes with its map, with the next search, with a list that is taken or checked, and with the program; then the answer is `restGone`. A search
with saved starts goes on with the same ones, which the app hands over again, for the tool lets go of them at each end; any others give `otherStarts`.
With Forget Starts the rest of such a search goes as well, for it knows where the value was in each of them, and one that still runs then leaves none
(`letGoStarts(restToo:)`, #3682); the rest of a search without starts stays. At 2^26 paths there is no rest. In the window Go On stands behind the count while there is one; Search begins anew.

`pathsTaken` also says whether the list is of another version of the program, and the line of the starts tells it.

## The paths in it (#3478)

`LabCall.pathsStart` searches that map for the ways to an address (`LabPaths`, `PointerPathsJob`), never beside a search or a map, and never
asks the program for anything. At a limit (paths, size of the file, free space) it stands and asks (`LabNews.pathsAsk`) until
`pathsAnswer` says to go on, with twice as much, or that it is enough. Free space is not lowered: it looks again. No search keeps more
than 2^26 paths. `cancel` ends it, also while it asks, and what was found stays. The file of the paths follows the rules of the map's.

`LabCall.paths` gives a page in this order: the main program first, then fewer steps, then the smaller sum of the offsets. The order is a
list in the tool, 4 MB for a million paths and 16 MB more while it is made; the file stays as it is. Each path is followed when the page
is asked for, with the map's mask, and says where it leads and what is there, or at which step it is broken. Nothing in Prosper asks for
paths yet.

## The texts in the memory (#3514)

`LabCall.textsStart` looks through the memory for texts (`LabTexts`, `MemoryTextsJob`; what a text is stands in `MemoryTextFinder`), never
beside a search, a map or a search for paths. The hits of a search stay. A second start takes the place of the first. `textsStop` ends this
work and no other, so a late one cannot end a search; `cancel` ends it too. It keeps one million texts or 64 MB at most, then it stops,
keeps them and says so.

The tool keeps addresses, lengths and readings only. `LabCall.texts` gives a page of the start with that number, each text read at that
moment: one whose bytes are no text any more says that instead. What is typed in the filter goes to the tool and nowhere else. The session
has both (`ProcessLabSession.findTexts`, `texts`); no window asks for them yet.

A start says which forms it keeps and whose memory it goes through (#3564), at least one of each: UTF-8 or UTF-16, and the memory of the
program's own, libraries, or mapped files and shared memory (`MemoryKinds`). It only ever takes away from what the filter of the pages takes,
and Process Lab asks for all of both. The kinds are told apart by one walk of the map (`MemoryKindWalk`), with no call the walk did not make.

## Whether the person pressed (#3425, #3475, #3483)

A click, or a Tab and Space, counts at once only when the event says that a device made it and no other program could have changed it on
its way: no foreign active event tap for the mouse, or for the keys, since the question opened (`LabTaps`: not listen-only,
neither Prosper's nor of macOS). One that is switched off counts too: macOS tells of taps that are added or removed, not of ones that are
switched. Programs of macOS that run scripts or workflows of the person count as foreign (`LabTaps.runners`). If one was there, if the list changed meanwhile or if macOS gives no list, macOS asks for Touch ID or
the password instead; nothing is refused.

After a no to macOS a press by a program brings nothing back. A press whose events are those of a device is a yes at once, or, where a
tap may have changed it, macOS asks again, once the question has stood for its half second anew. For Space the focus must have come by
a Tab of a device too. The third no to macOS is a no to the question. The line in the window says that another program may change clicks
or keys.

Limits, which nothing here sees:

- A program can move the pointer under a real click, so that the click lands elsewhere.
- A virtual device (a driver, or a program with the right to make one) sends events that look like those of a real one.
- A program that holds a keyboard or mouse for itself through IOKit is not in the list of event taps, so this check does not see it.
- With such a tap nobody can tell a press of the person from one the tap made of another click or key. So after a no it can bring macOS'
  question back, twice at most; only a yes to macOS itself allows something.
- `LabTaps.runners` is a list made by hand. A program of macOS that runs scripts of the person and is not in it counts as one of macOS.

## Several sets of results (#3600)

Version 16 of the wire. The tool holds up to 20 sets of results (`LabSets`), each with pages, a range and searches of its own. Prosper gives each a
number, from 1 on, going up, none twice in the life of a tool; 0 is no set. `scanStart`, `scanNext`, `scanUndo`, `results` and `forget` name theirs,
and so do the five news of a search.

- **The first search makes the set.** A number above all before makes one. One that is not there any more is refused, `setGone`, so a late call wakes
  none. A number is used once it was sent: after a first search that was refused and made no set, Prosper takes the next one.
- **`forget` frees the results**, and the set counts on. **`dropSet` takes the set away**, also while it searches; until that search has ended no other
  one begins. Prosper keeps a `dropSet` for which there is no place until an answer makes one: a set that nobody drops would stay as long as the tool.
- **`cancel` has a number:** 0 ends whatever runs, as before; another one only the search of that set.
- **One search at a time over all sets, and one limit for all.** What the others hold is asked at each write. The search that runs makes room from its
  own older steps only; with none left it ends and says which limit. 100 searches are kept for a set and 160 for all, since each may hold a file open
  and macOS gives a program 256. Each set keeps its last two in any case. Sets that were made with `isSmall` share 5 GB on the disk and 128 MB of memory.
- **Locks:** a search asks for the others under its own lock. So `LabSets` copies its list under its lock, lets go, and only then calls a session.
- **Prosper's side (#3601):** the window's session has one `ProcessLabTab` for each search, with its panel, its rows and the number of its set, and
  one of them is `shown`. News go to the tab whose set they name; those of a set that was sent and is gone are ignored, and a number never sent ends the tool. Each tab counts its searches from 1, so a search is always named with
  its tab. While one searches the others say why they cannot (`ScanPanel.busy`), and `isSearching` asks about all of them. One question for rows is
  open at a time, for the tab on screen; its answer goes to the tab that asked. A tab that goes sends `dropSet`, never `forget`, and any refusal
  of that ends the tool.
- **The life of a tab (#3602):** eight at most, and the last one is not closed. Only the button, the menus and the keys of the window make,
  close, bring back or name one (`ProcessLabTabRow`, #3603); no script, agent or command does. The row is there from the second tab on. The end of a
  search in a tab that is not on screen is told to VoiceOver once, and not while the window is hidden. A new one has the usual fields and comes on screen. The one closed last is kept for 60 seconds (`closed`, `reopen`); it is none of `tabs`, but hears its own news. It goes
  for good, by `dropSet`, when the time is over, when another is closed and before any search begins, and with the program. What the window shows of
  one search is in its tab (`Desk`, `opened`, `top`): the selection, the place and the open results of the table, the note and the range of a
  library. A press counts for the tab it was made in. Shown again, the rows held are there at once and their values are asked for. The name says the
  number and the kind, or what the person gave it; what was typed into a search is in no name or hint (`ProcessLabTabLook`).
- **A script (#3611):** each run that searches has a set of its own, made with `isSmall` by its first search (`ProcessLabScriptSeat`); the number stays in
  the session. It is an owner beside the tabs: while it searches they are grey and say where Stop is, and maps, paths, texts, saving and large writes wait
  or are refused as during any search. While the person does one of these a script is refused at once and never waits in a line. Its news and rows reach
  no tab. Stop cancels at once, and the tabs stay grey until the tool has told the end. With the run its set is dropped, asked again on `busy` until the
  tool has heard it or is gone. Every search, page and step back of a script ends with the tool, also without an answer: all scripts of a window share
  one place there. A script that runs goes on while the screen is locked, unlike the access of Process Inspector that only reads, which ends there.
- **The end of the tool:** a search holds `LabSets` until it is over. Let go of by a search that asks for the others under its own lock, the sets
  would stop that search on the same thread, which waits for the same lock.

## Comparing with an earlier search, and repeating (#3458)

A finished search never changes, so an earlier one is kept by holding on to it. The tool counts them from 1 on and never gives a number
twice; the panel counts the same way, and `scanNext` and `results` name one by its number (0: the last). One that is not kept is refused,
`baseGone`. The limits on disk and memory hold for all kept ones together: of the set that searches the oldest goes first, the first search only when no other is
left, and the news `forgot` says which. All of them go with `forget`, a new first search and the end of the tool.

A repeated search runs in the tool, with 0.4 seconds between two runs, as one step back. The pause is longer after a run that wrote
much: its bytes divided by 50 MB a second (#3483); a cancel is heard in it within 0.4 seconds. The search it compares with stays until the
repeat ends, and one that is gone all the same ends it with that reason (`LabStop.baseGone`, #3496). It ends with a
cancel, with nothing left to search in, at a limit (the last whole run stays), and with the tool; so also when the window closes or another program is opened. A covered window does not end it.

## A search by a formula (#3496)

The rule `formula` goes over the wire as its text (1,000 characters at most), the type of number and the locale, and with nothing else:
`LabRule.makesSense` refuses a second value, "not", percent, letters, a rounding, another subject and a text that is empty or too long. The
tool reads the text anew with the reader of the panel (`ScanFormula`); nothing Prosper worked out goes with it. One it cannot read is
`badRule`, one that asks for `before` in a first search `needsEarlierScan`; nothing is searched then. The decimal mark is a point with every
locale, because a comma stands between two numbers. What a formula says stands in no log: `SizesOnly` gives its length.

## One question at a time

The question is a window of the tool, so two tools could ask at the same place. `ProcessLabTurns` gives one tool the turn. The
next one waits until the process before it is gone; one that hangs is ended after about four seconds.

## The list before the switch

In this order. The switch is set only when every line is done.

1. These planted faults are killed (`scripts/mutants/lists`): #3053 m11 and m12, #3210, #3390, #3392, #3396, #3397, #3401,
   #3407, #3411, #3418, #3419, #3400, #3416, #3420, #3421, #3422, #3425, #3426, #3432, #3433, #3434, #3438, #3439, #3451, #3457, #3458, #3461, #3467, #3468,
   #3472, #3477, #3478, #3363, #3475, #3483, #3484 and #3496.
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
