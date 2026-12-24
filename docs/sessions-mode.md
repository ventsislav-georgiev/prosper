# The Sessions mode

Talk to your Claude and Codex sessions from the launcher. It needs the Agent Island extension to be on.

## Open it

- Type `s` and a space in the launcher.
- Or type `sessions` and press Return on **Sessions**.
- Or give it a key: **Settings → Shortcuts → Open Sessions Mode**. It has no key until you record one. Pressed again,
  the key closes the launcher.

If a quicklink or an extension of yours already uses `s`, it keeps it. The other two ways still work.

macOS dictation works in the field.

## What you can say

`api` and `web` stand for the names or titles of your sessions.

| You type | What happens |
| --- | --- |
| nothing, or `what waits on me` | the sessions that wait for you |
| `what is running`, `what failed`, `what is done` | those sessions |
| `open api` | opens it in Agent Sessions |
| `tell api to run the tests` | sends "run the tests" to it |
| `tell api: run the tests` | the same |
| `tell api and web to rest` | sends to both |
| `tell all to rest` | sends to every session |
| `stop api`, `stop all` | stops them |

`tell api to stop` is a stop too, not a message. When a sentence can mean two things, you get a list to pick from.

## Before anything goes out

A card shows who gets it and the exact words.

- One message to one session goes with Return.
- Several sessions, `all` and every stop ask once more. Return is Cancel there. Use Command-Return or the button.

A stop ends the session. You can resume it from History. A Codex that is attached to its daemon is skipped and keeps
running.

## What comes back

dch sends the message and reports for each session. Prosper only shows what dch says.

- A busy Claude session queues the message and reads it when it gets there.
- A session that waits for your answer is skipped. dch does not type over the question.
- **Not confirmed** means dch gave no result for that session. The message may have arrived or not. Look at the
  session before you send it again. Prosper does not try again by itself.

You can close the launcher while a message is on its way. If something did not go well, the result waits and is shown
the next time you open the Sessions mode. It goes when you type or close. At most the last three such results wait, and
they are gone when Prosper quits. If all went well, nothing waits.

## Good to know

If a Codex session ends and a new one starts under the same name and title, Prosper cannot tell them apart. The message
then goes to the new one.
