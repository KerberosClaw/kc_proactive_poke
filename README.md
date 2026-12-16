# proactive-poke — the assistant that mostly decides *not* to text you

[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)
[![Python 3.11+](https://img.shields.io/badge/Python-3.11+-blue.svg)](https://www.python.org/)
[![Tests](https://img.shields.io/badge/tests-340%2B%20local%20checks-brightgreen.svg)](tests/)
[![No dependencies](https://img.shields.io/badge/dependencies-none-lightgrey.svg)](#what-youll-need)

[正體中文](README_zh.md)

Every AI assistant on the market is impeccably polite: say nothing, and it lies there
waiting for you to insert a coin. Useful — but also a bit like owning a dog that only
barks when you ring your own doorbell.

This project does the opposite. It lets a long-running AI persona **stop waiting for you
to speak first**: on a schedule, it thinks it over and decides whether there's anything
worth reaching out about. If there is, it messages you.

Not a timed ping, and not a canned "hey, you there?" (we tried that one; it felt exactly
like being left on read, and it was retired quickly). It reads your notes, your calendar,
your location, and your recent conversation — and then, **most of the time, decides to say
nothing.**

> The value here isn't "an AI that texts you". A cron job and one line of shell does that.
> The value is in **the times it decides not to speak.**

Full design and trade-offs: **[`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md)** (five diagrams).

---

## Shape

```mermaid
flowchart LR
    SCHED["scheduler"] --> GATHER["gather"]
    SRC["nine sources<br/>all local files"] --> GATHER
    GATHER --> PROMPT["build prompt"]
    PROMPT --> MODEL["decision model<br/>no tools · text only"]
    MODEL --> FS{"starts with POKE: ?"}
    FS -->|no| DROP["stays quiet<br/>this round"]
    FS -->|yes| SEND["send"]
    SEND --> CHAT["chat app"]
```

There's a second, push-driven path — the **event sidecar** — because some things are gone
if you miss them. "He just arrived somewhere" is not worth mentioning at the next
scheduled tick; by then he's left.

## Three ideas that matter (all of them learned the hard way)

**1. The decision model has no tools.** It can only emit text. If its output doesn't start
with `POKE:`, the whole thing is dropped — model drift, forgot the marker, blew the length
limit, all treated the same.

The first version wasn't built this way. It was "return a sentinel when there's nothing to
say, otherwise send". That's fail-open: the model only has to drift once for something
strange to land on a real person's phone. With a positive marker instead, any surprise the
model produces degrades into "it didn't speak this round". **Better to miss one than to
send a real person something strange.**

**2. Sources decide *what* to say; the core decides *how*.** One module per source,
declaring its own config schema and the angle it offers. **Adding a source = drop in a
module + add a config line.** Zero core changes.

It didn't used to work like that. Adding a source touched nine places — and missing two of
them **produced no error at all**. A source would be wired up for weeks while the list in
the prompt still named the old ones, so the model never once used it. No error, no failing
test; just a quietly missing ingredient.

**3. "Nothing today" and "this broke" have to look different.** To the model both are
empty. One means "nothing happened", the other means "this source is down".

Conflate them and the only way you'll ever notice a broken source is someone eventually
thinking *"huh, it hasn't mentioned my location in a while."* That isn't monitoring. That's
luck.

## What you'll need

- macOS (scheduling via launchd) + Python 3.11+, **zero third-party packages**
- An LLM CLI that takes `-p` (defaults to Claude Code; swap it with one env var)
- One executable that sends a message — receives `<emoji> <text>`, returns 0 on success.
  See [`examples/notify-example.sh`](examples/notify-example.sh). Changing chat app =
  change that one script.

**The clock is fixed to UTC+8.** Day boundaries, quiet hours (03:00–06:00 by default), daily
limits and the time shown in the prompt all use the UTC+8 offset hard-coded in
`poke_tick.py`, not your system timezone. If you live elsewhere, convert your quiet hours to
UTC+8 before setting `quiet_start_h` / `quiet_end_h` under `pacing` in the config;
[`docs/TRAVEL_QUIET_HOURS.md`](docs/TRAVEL_QUIET_HOURS.md) (in Chinese) walks through the
conversion.

## Quick start

```bash
mkdir -p ~/.config/proactive-poke
cp poke_corpus_config.example.json ~/.config/proactive-poke/config.json
$EDITOR ~/.config/proactive-poke/config.json   # your paths; delete sources you don't have
$EDITOR poke_system_prompt.md                  # 🔴 this is the real work — see below

POKE_NOTIFY_CMD=/path/to/your/notify \
PERSONA_PROJECT_DIR=/path/to/your/agent/transcripts \
POKE_CORPUS_CONFIG=~/.config/proactive-poke/config.json \
bash install.sh
```

Try the commands below before installing a scheduler. Neither sends messages.
`--dry` skips evaluation and delivery markers but calls the configured model once.
That model sees your source material. A model failure can write to or trim
`delivery_failures.log`. See the [security notice](#security-notice).

```bash
POKE_CORPUS_CONFIG=... python3 poke_tick.py --dry --force
python3 persona_corpus.py --list     # health of every source right now
```

## 🔴 The slow part isn't installing it — it's that persona prompt

`poke_system_prompt.md` works out of the box, but it's deliberately bland: like a job
posting, every word is correct and the whole thing has no pulse. **Rewriting it is the
point.**

And the hard part isn't obvious. You have to write two rules that pull in opposite
directions: *don't be so sparing that you never speak*, and *don't manufacture a topic just
to hit a number*. Write only the first and it turns chatty; only the second and it can go
a whole day without a word. The line between them can't be stated as a rule — you can only
creep toward it, one example at a time.

The file header explains how. Leave the output-format section alone; that's the safety
skeleton, not style.

**If you already have a persona you've grown** — say, one carried across sessions with
something like [kc_agent_persona_pack](https://github.com/KerberosClaw/kc_agent_persona_pack)
— there's a faster route: **hand it this file and ask it to fill itself in.**

It knows its own voice better than you can articulate it. The parts you can't put into
words but recognise instantly when they're wrong — how it opens, when it shuts up, which
jokes it can catch and which it can't — it describes those more accurately than you will.
You review; it writes.

## The decision model's output contract

Read this before you edit the persona prompt, swap models, or swap CLIs. These are the only
rules the code uses to decide whether to send, and each one is pinned in
[`tests/run_poketest14.sh`](tests/run_poketest14.sh):

- After trimming leading and trailing whitespace, the output must **start with exactly
  `POKE:`** (case-sensitive, ASCII colon). A leading word, quote, bold marker or code fence
  means it doesn't.
- **Only the `POKE:` line is used.** Every following line is discarded: not sent, not
  logged, not parsed. Put the message on the same line as `POKE:`; if that line is empty,
  nothing is sent.
- Runs of whitespace collapse to one space and control characters are removed. Anything
  over 300 characters is dropped whole, not truncated.
- Any other output (`<<NO_POKE>>`, empty output, whitespace only) means "stay quiet this
  round". It counts as a completed evaluation, not a failure.
- Only a non-zero exit, a timeout or a missing executable counts as a failure: nothing is
  sent, and it feeds the circuit breaker (5 in a row pauses it for 6 hours).

So if you want the model to reason first, or to emit a multi-line structured result, the
`POKE:` line has to come first. Put it anywhere else and every round silently becomes "stay
quiet"; the only signal is the once-a-day 🟡 alert after 10 hours without a message. The
event path (`poke_event.py`) follows the same rules.

## The nine bundled sources are examples, not a spec

They reflect one particular person's note-taking habits — daily notes, notes about people,
fields tagged "to fill in", a social posting schedule, location, calendar, conversation
tail. **Your notes look different, and that's fine.** Delete what doesn't apply and write
your own, following the shape of any module in [`poke_sources/`](poke_sources/).

Look at it another way and those nine are the best documentation this interface has:
rather than reading a spec, you get nine worked examples that actually run.

## What all these files do

```
poke_tick.py              scheduled entry: gates → gather → model → fail-safe → send
poke_event.py             event entry: woken by the sidecar, speaks only to what just happened
poke_corpus.py            core: config validation / layout / budget / health
poke_io.py                file reading: the safety discipline lives here and only here
poke_sources/             one module per source
persona_corpus.py         read-only dump of the current context, for humans or the persona
inbound_sync_hook.py      replay what was sent back into the live persona so it isn't lost
install.sh / uninstall.sh install / one-command rollback
examples/                 the shape each source should emit; a sample notify script
tests/                    340+ regression checks
docs/ARCHITECTURE.md      full design
docs/adr/                 four decision records
docs/TRAVEL_QUIET_HOURS.md shifting quiet hours while the user travels
scripts/leak_scan.py      pre-publish leak scan (self-tests before it trusts itself)
.github/workflows/        CI: runs the suite and the leak scan on every push
```

## Tests

```bash
for f in tests/run_poketest*.sh; do bash "$f"; done
```

340+ checks, all local mocks: no network, no real data, **no messages sent**. That last one
isn't boilerplate — this thing messages a real human, so a test suite that actually sent
would turn one full run into a harassment campaign. The install and uninstall tests also
use a stand-in `launchctl`, so a job you've already installed keeps running.

## Security notice

This thing reads your notes and messages you. Worth being explicit about what it touches.

**It makes no network calls and holds no credentials.** The gathering layer only ever reads
local files. Anything that needs the network or a key runs *outside* this project and writes
a file — see [`docs/adr/001-external-capability-meta-channel.md`](docs/adr/001-external-capability-meta-channel.md)
for why that boundary exists and why the obvious shortcut is rejected.

**The decision model runs with no tools** (`--tools "" --strict-mcp-config`). It cannot read
files, run commands, or reach any MCP server. Its only output is one line of text, and if
that line doesn't start with `POKE:` it is discarded.

**Your data goes to whichever LLM you point it at.** The sources you configure are read from
disk and placed in the prompt. If you wire up a hosted model, that content leaves your
machine — decide accordingly which sources you enable. Nothing is sent anywhere else.

**Credentials for sending live in your own notify script**, not here. This project only knows
a path to an executable.

**The event sidecar is the only component that may hold a key**, and it starts the downstream
process with a cleared environment; the downstream side asserts on boot that no credential
variables reached it. See [`docs/adr/002-event-judge.md`](docs/adr/002-event-judge.md).

**Found a problem?** Open an issue. If it's sensitive, say so in the issue without the
details and we'll take it from there.

## Licence

MIT
