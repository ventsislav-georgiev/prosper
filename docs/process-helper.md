# The process helper

A small program that runs as root for the Process Inspector. It tells the app what macOS shows only to root, and it can end a program of
another user, change its priority or close one of its connections, and clear the memory caches. The app's side of the second part is `HelperActRun`.

- Rules and wire: `app/Sources/ProcessHelperCore`. Calls into macOS: `ProcessHelperService`. The app's end: `ProcessHelperAppSide`.
- A caller must be Prosper by its signature and belong to the person at the screen. Four connections at most.
- Only numbers go in. A program is named by three: its pid, its unique id and its pid version. A name, a path or a text is never taken.

## Calls

`helperInfo` tells the version and the groups of calls, as bits. Ask it first: an older helper does not know the call `act`, and macOS then
drops the message with an error and no answer.

| Group | Bit | Since | How it is called | What lets it through |
| --- | --- | --- | --- | --- |
| reads | 1 | version 1 | `ask` | the switch "reads" is on for this person |
| act | 2 | version 3 | `act` | an administrator's password for this very request |

`setReads` turns the reads on (macOS asks for an administrator) or off (nobody is asked).

### The group "act"

One request for each connection. Unknown numbers, both bits at once or a wrong count: `unknownCall`.

| Number | Call | Values | Answer with `done` | How long |
| --- | --- | --- | --- | --- |
| 1 | begin | kind, value | the request's number (one entry of 8 bytes) | a moment |
| 2 | add | request, pid, unique id, pid version | nothing | up to about 3 s: the signature is read |
| 3 | approve | request, the four numbers of the form | nothing: the yes | until the person answers, 2 minutes at most |
| 4 | perform | request | one result for each program, in the order of add (4 bytes each) | up to about 3 s for each program |
| 5 | withdraw | request | nothing | a moment, but behind an add or a perform that runs |
| 6 | addJob | request, the four numbers of the job | nothing; with `jobRefused` the reason | up to about 10 s: signatures are read |

Kinds: 1 end, 2 end at once, 3 priority (value 0 to 20), 4 background (value 0 or 1), 5 clear the memory caches (value 0), 6 close a connection
(value: the kernel's id of it, not 0), 7 a job of the whole Mac (value 1 to 7, below). Eight programs at most, one for kind 6, none with kind 5, or one job.

Before every step the helper reads anew who sits at the screen and whether the connection is there; during perform also before each
single program. The acts do not depend on the switch "reads", but turning the reads off ends every open or approved request. So do a
closed connection, the end of the helper, and another person at the screen.

All calls about actions run one after the other on a queue of their own. Ten of one connection may wait; the next one is `busy`.

## The rights

`eu.illegible.prosper.process.reads` and `eu.illegible.prosper.process.act` in macOS' authorization database, both with the same rule: an
administrator, asked each time, never shared, never kept (timeout 0), and root is no exception. The rule is written and read back before
each question. If what is read back is another rule, nobody is asked. There is one dialog at a time in the whole helper; after three
refusals in a row there is a pause of a minute.

## Times

| From | To | After that |
| --- | --- | --- |
| begin | the yes | 120 s: `timeout` |
| the yes | perform | 30 s: `needsApproval` |

## What a refusal of "act" means

| Number | Answer | Meaning |
| --- | --- | --- |
| 1 | `unknownCall` | no such call, kind or value |
| 3 | `notConnected` | the connection closed or the helper ends |
| 4 | `switchedOff` | the reads were turned off while the person was asked |
| 5 | `wrongUser` | another person, or nobody, sits at the screen |
| 6 | `busy` | another question is open, the pause after three refusals, or too many calls wait. An approve may be sent again |
| 9 | `gone` | the program ended, or it is not as it was when the person was asked |
| 10 | `unreadable` | the program cannot be checked, macOS gave no answer that helps, or the rule is not ours |
| 11 | `notAllowed` | a protected program, one that is in the request already, a request without a program (or with one, for kind 5), or a form used before |
| 13 | `declined` | no password was given |
| 14 | `timeout` | no answer within 120 s |
| 16 | `tooMany` | a ninth program, or a second one for a connection |
| 17 | `needsApproval` | there is no such request, or no yes to use: none yet, used, too old, withdrawn |
| 18 | `protectedByMacOS` | macOS refuses even root |
| 19 | `needsNewerMacOS` | before macOS 15.4: it does not note what started a program, so agent sessions cannot be told apart. Not for kind 5 |
| 20 | `failed` | kind 5: Apple's tool could not be started, took too long, or did not end well |
| 21 | `stillThere` | a reset was sent, and the connection is in the kernel's list all the same |
| 22 | `notThisWay` | the connection is not IPv4 |
| 23 | `jobRefused` | nobody is asked about this job; the answer carries the reason |
| 24 | `usedByAnother` | the program of the request is not the last one that used the connection |

With kind 5, `tooEarly` means: less than 30 seconds since the last run.

A refused add ends the request. In a perform only the program in question is left out.

A program of a running agent session is refused. One whose parent has ended is let through here, unlike in Process Lab: the dialog names it
and takes a password. If a `dch` that gives no answer is above it, or what started it is not known, it is refused.

## Closing a connection (kind 6)

One established TCP connection over IPv4 of one program. `HelperConnection.swift` has the rules, `HelperReset.swift` the doing.

- **What the app names:** the program and the kernel's id of the connection (`inp_gencnt`). Never an address, a port or a sequence number.
- **At add** the helper finds the id in the kernel's list `net.inet.tcp.pcblist_n` and holds both ends, the owner and the program it is
  used for. The owner, which is the program that used it last, must be the program of the request, or the answer is `usedByAnother`. Both are judged as for "end". The dialog names the other end from this.
- **Right before the packet** all of it is read again. If anything is not the same, the connection is not established or the address is not
  of this Mac: `gone`, and nothing is sent.
- **The packet** is a reset of 40 bytes to this Mac's own end, as if the other end had sent it. The socket is bound to `lo0`, the time to
  live is 1, and the socket is closed afterwards. It carries the last number this Mac answered: macOS takes a reset with no other one.
- **`done`** means that the id is not in the list any more. Two tries, each with up to ten looks 20 ms apart, then `stillThere`. There is
  no other way after that: never are all connections of a program closed. `timeout`: it was sent, and the list could not be read.
- **The other side** is told nothing. It notices when it sends something.
- The list is not in the SDK. Each record's kind and length is compared with what is known, over the whole list; anything else is
  `unreadable`.

In the app only a press in the tab Network begins it (`ProcessConnectionClose.swift`). The list of other people's connections has the id. For
the person's own ones it comes from the program's open files at the press: exactly one open connection must have the same two ends, or
nothing is asked.

## The log

One line for a yes or a no and one for each program of a perform: kind, value, pid, result, errno. Never a name, a path or an argument.
The disk trace has two lines of its own, below, and the caches have one with the status their tool ended with.

## The app's side of an action

Before the question every menu and button asks `ProcessHelperClient.whyNoActs`: before macOS 15.4 the helper would refuse each kind but 5, so
they are grey and name that version. The helper checks it again by itself.

`HelperActing.swift` in `ProcessHelperAppSide` is the one place that asks for an action. One `HelperActRun` is one press: one action, one to
eight programs, one password.

1. `start()`: `helperInfo`, then begin, add for each program, approve, perform. Each only after the last one said `done`.
2. `busy`: the request still stands. `askAgain()` sends approve once more; nothing goes round by itself.
3. `giveUp()`, a cancelled task, or letting go of the run: the request is withdrawn, also while the person is being asked. Once perform is
   sent it is too late, and the run tells what was done.

| What comes out | When | What to do |
| --- | --- | --- |
| `job` | the helper answered perform for a job | show its line, if it has one; read the list again |
| `results` | the helper answered perform: one result for each program, in the order given | show the line of each; read the list again |
| `alone` | the same for the kind without a program: one result | show its line |
| `notKnown` | no answer to perform, or one that is none | say so and read the list again. It is never sent a second time |
| `nothing` | every other end, with its reason | nothing was done to any program |
| `busy` | approve said so | ask again with the same run, or give it up |

- `sentence` has the words. It is nil where nothing is to be said, as after `declined`.
- `done` of "end" means asked to end, not ended.
- One run at a time in the app; the next one gets `anotherRun`. The helper would otherwise drop the first one's request.
- Limits: 130 s for approve, 30 s for perform (100 s for a job), 15 s for addJob, 5 s for the rest. After that the connection is closed, so the helper begins nothing more.
- The reads go on meanwhile over the same connection. While a run has the place, a read without an answer does not close it.

### Who starts a run

`ProcessOthersEnd.swift` in the app is the only file that starts one for kinds 1 to 4. The main window of Process Inspector and the windows of single programs
have it (`ProcessDetailWindows.lendOthers`); ctl, extensions, notifications, the small windows, the menu bar and agents do not.

1. End, Force End, Priority or Background on programs that are refused only because of their user, and a higher priority for the person's own
   programs too, since macOS lets only an administrator raise one; all with the switch on. Never above normal: the helper knows no nice value
   under 0. The three numbers are read when the question is made and never again. One press is one run with one action: own programs that go
   down, or whose background changes, are done by the app after the same yes.
2. The question of the window lists the person's own programs and, below a line of their own, those of others: what is listed is what is sent.
   It is asked also with "Ask before Ending a Program" off.
3. After the yes one run starts. Its card has Cancel, and after `busy` "Ask Again". A run that stays `busy` is given up 120 s after its start.
4. Each program that was not done gets a line. Nothing is sent again without a new question and a new password. After a priority or a
   background the list is read at once; only End has the look after 5 s.
5. "Always in Background", Restart and "Try Again" never start a run by themselves.

## Clearing the memory caches (kind 5)

The helper runs Apple's `/usr/sbin/purge`, which needs root. The request takes no program: begin, approve, perform. The answer to perform
has one result for the whole.

- **The child** is started as the one of the disk trace: fixed path, no argument, an empty environment, one pipe that is read and thrown
  away, nothing else that is open, and every signal as macOS has it.
- **Once in 30 seconds** in the whole helper, from start to start. Otherwise `tooEarly`, already at begin, so that nobody gives a password
  for nothing. A helper that was started anew does not know of an earlier run.
- **At most 20 seconds.** Then SIGINT, two seconds later SIGKILL, only ever to the helper's own child and only before it was waited for.
- **`done`** is an end with status 0. Everything else is `failed`.
- **The helper does not end before its child.** When it is to end, the child gets SIGINT at once, and the helper waits for it.
- A yes that was used goes on when the connection closes or another person comes to the screen after the tool was started.

`SystemCaches.swift` in the app is the one place that asks for it, by its button alone. No command, extension, notification, agent or remote
session can. It compares the last reading of the page before the press with the first one after the end. "Memory used" has no cached files
in it, so the sentence tells both.

## Jobs of the whole Mac (kind 7)

launchd's system domain: start, restart, stop, load, unload, switch on, switch off (values 1 to 7, `HelperJobAct`). One job in a request, no
program beside it, and a password for each.

- **Which job:** the caller sends the SHA-256 of its label as four numbers (`addJob`). The helper looks for it in its own fresh list: what launchd
  has loaded, and the property lists in `/Library/LaunchDaemons` and `/System/Library/LaunchDaemons`.
- **Which are left alone:** `HelperJobs.swift` has the rules. Apple's jobs, Prosper's own, programs that protect this Mac or hold keys, a label that is
  there twice or has other signs than letters, digits, `.`, `-` and `_`. For what starts something (start, restart, load, switch on) nobody but root may be able to
  change the property list, the program, or a file whose full path is one of the job's arguments, nor a folder above them. Of links only `/etc`
  and `/var` are followed, for arguments alone. Not judged: a folder, a relative path, a path inside an argument (`--config=/x`), a file that is not
  there yet, the working folder, variables in the property list. Whoever can write there gets root at the job's next start without Prosper too.
- **A job that runs a program of macOS** (a shell, for one) is left alone too, whoever made the job: the program does not tell whose it is. Its reason is `programOfMacOS`;
  `system` is for a label or a property list of Apple.
- **The reason** comes back with `jobRefused` as one number: the place in `HelperJobRefusal.all`. New reasons go to the end of their part.
- **The dialog** names the act, the whole label and the name of the program, all from the helper's own list.
- **After the yes** everything is looked up once more. If the label, a file, the program, the process or an argument is another one: `gone`, and nothing is done.
  Of an argument only its place on the disk counts, for a log grows.
- **The act** is `/bin/launchctl` by its fixed path, with fixed words, no shell, an empty environment and nothing else open. It has 15 s, then it is
  ended by force. One at a time; the helper waits for it.
- **What came of it** is read from launchd's list, never from how the tool ended. launchd starts a job at most once in 10 s, or as its file says, so the
  helper looks for 15 s, up to 65 s for a job with a longer pause of its own, and 25 s for an unload. Meanwhile other acts wait.
- **The answer** to perform has two numbers: a result, and the `HelperJobOutcome` (0: none). `notKnownYet` is no failure: the tool was cut off or macOS does not tell.
- **The log** has the number of the job's process, and not its label.

In the app only the tab Services of the Process Inspector's window asks, by `ProcessServicesRoot.swift`. Stop unloads a job that launchd keeps running,
as it does for this person's jobs; Start loads one that is not loaded.

## The disk trace (calls 10 and 11 from version 4 on, call 12 from version 5 on)

macOS tells which program reads and writes which file through the kernel's trace alone. Only root may use it, and only one program at a
time. So the helper runs Apple's `/usr/bin/fs_usage -e -w -f diskio` and hands its text on.

| Call | What it does |
| --- | --- |
| `diskTrace` | Starts a run if there is none. Gives what was said since the last question. At most every half second. |
| `endDiskTrace` | Ends the run of this connection. Twice does no harm. |
| `threadOwners` | Every program with its three numbers, its start and the numbers of its threads. At most every half second. |

An answer to `diskTrace` is one frame with two entries: 16 bytes (the end and its reason, 0 while it goes on; how many lines were left out since the
last answer) and the text. Anything else, and a cut one, is no answer.

- **One run in the whole helper.** Another connection gets `busy`.
- **It takes the trace from nobody.** It starts only when nobody has the trace, or Apple's recorder in the background has it
  (`ktrace.owning_pid` equals `ktrace.background_pid`). With any other owner the answer is `busy` and nothing is started. macOS goes on
  naming an owner that died without giving the trace back; one that is gone counts as nobody. The recorder pauses while a run goes on.
- **When it ends:** with `endDiskTrace`, the connection, the switch, another person at the screen, the helper, and when no question came
  for 15 seconds. First SIGINT, two seconds later SIGKILL, only ever to the helper's own child, which is then waited for.
- **The child** gets fixed words, an empty environment, one pipe and nothing else that is open, and every signal as macOS has it. If the
  helper is gone, it ends at its next line.
- **The text** is handed on in whole lines. The helper does not look into it: whoever names a file writes a part of it, line breaks
  too. Up to 4 MB wait for the next question. More than that, and a line over 64 KB, is left out and counted. The pipe is read always,
  because a full one would hold up the trace of the whole Mac.
- **What is not counted:** the tool tells what macOS itself dropped only on its error output, which nobody reads. So no sum is complete.
- **The log** has the start, the end, its reason and counts. Nothing of the text.

The app asks only while the tab Disk can be seen. No command, extension, notification or agent gets any of it.

**Whose a line is.** A line names a thread by its number. The app finds out itself which of this person's programs has it. For the rest it
asks `threadOwners`: only during a run, only when a line has a thread that nobody knows, and at most once a second.

- An answer has numbers of threads and nothing else of them: no state, time, name or address. Each program is looked at before and after
  its threads are read; one that is another one by then is left out. Pid 0, pid 1 and the helper are never in it.
- The name comes from the list of the window, for the same pid and start. The app looks once more whether the three numbers still fit.
- What is in no answer, or not in the list, is not known, and the tab says so. An answer that was cut is marked. The name in the line is
  never used to find a program.

`ProcessDiskLive.feedOfApp` is the one place that decides whether the app has the tab; with nil it is in no window and no menu.
