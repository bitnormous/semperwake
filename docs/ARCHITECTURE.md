# Architecture

Why each piece exists, and what breaks without it.

The design constraint that shapes everything: **Claude Code is an interactive REPL, not a daemon.**
It expects a terminal, a human, and a conversation. Everything here is about making that into a
supervised service without wrapping it in a framework that then becomes its own thing to maintain
and debug.

---

## 1. The supervised session

```
systemd (Restart=always)
  └── run.sh                     blocks until the session dies
        └── tmux session         detached, 220x60
              └── claude.sh          exports the model credential (or DeepSeek's endpoint) from agent.env
                    └── claude --dangerously-skip-permissions
```

**Why does `claude.sh` read the credential itself?** A new tmux session takes its environment from
the tmux server, not from the command that created it. If the agent's user already has a tmux
server running, a key exported by `run.sh` never reaches `claude`. Reading `agent.env` inside the
pane works either way, and exporting only `ANTHROPIC_API_KEY` and `CLAUDE_CODE_OAUTH_TOKEN` keeps
the bot tokens out of `claude`'s environment on a native install.

**How does DeepSeek fit?** With `DEEPSEEK_API_KEY` set, `claude.sh` sets `ANTHROPIC_BASE_URL` to
DeepSeek's Anthropic-compatible endpoint and passes the key as `ANTHROPIC_AUTH_TOKEN`, with the model
settings from DeepSeek's Claude Code guide. It unsets both Anthropic credentials rather than skipping
them, because in Docker the container's environment already holds them. `ANTHROPIC_AUTH_TOKEN`
outranks a stored Claude login, so `claude` sends only the DeepSeek key. Nothing else changes: the
same `claude` runs under the same supervision.

**Why tmux at all?** Claude Code needs a TTY. More usefully, tmux gives you three things no
`nohup`/`&` approach does:

- `tmux attach` — a human can drop into a live agent mid-thought and type at it
- `tmux capture-pane` — the watchdog can *read what the agent is doing* and judge it
- `tmux send-keys` — anything on the box can wake the agent with a keystroke

That last one is the whole event model. It's a strange interface for an API-era system, and it's
remarkably robust: there is no socket to go stale, no port to collide, no queue to drain.

**Why does `run.sh` block instead of exiting?** So systemd supervises the real thing. If the runner
forked tmux and exited, systemd would mark the unit "done" and never notice `claude` dying. The
runner polls `tmux has-session` every 30s and exits when the session is gone, at which point
`Restart=always` brings the whole thing back.

```bash
while tmux has-session -t "$SESSION" 2>/dev/null; do sleep 30; done
```

30s is coarse enough not to burn CPU, tight enough that systemd notices within one restart cycle.

**Why `--dangerously-skip-permissions`?** There is no human to approve tool-call prompts. Without
it the agent stops at the first `Bash` call and waits forever, looking alive. See
[Safety](#safety-lives-in-the-prompt).

### The auto-paste

`run.sh` backgrounds a subshell that waits 25 seconds, then pastes the bootstrap prompt into the
session:

```bash
tmux load-buffer  -t "$SESSION" -b boot "$BOOTSTRAP_FILE"
tmux paste-buffer -t "$SESSION" -b boot
sleep 1
tmux send-keys    -t "$SESSION" Enter
```

**Why 25 seconds and not zero?** Claude Code renders a splash, checks for updates, and loads project
context. Paste into that window and your prompt lands in a half-initialised input buffer, mangled or
dropped. 25s is empirical headroom.

**Why `load-buffer` + `paste-buffer` rather than `send-keys "$PROMPT"`?** The prompt is multi-line.
`send-keys` would submit it line by line — forty separate turns, each one a fragment. A tmux buffer
paste arrives as one bracketed-paste block and stays a single input.

**Why paste at all, instead of `claude -p "$PROMPT"`?** Because `-p` is one-shot: it answers and
exits. This needs a persistent REPL that keeps its context across wakes. The paste is how you hand a
starting instruction to a session that then lives on its own.

**Why skip it when a human is attached?** Pasting into someone's half-typed command is rude and
destructive:

```bash
if [ -n "$(tmux list-clients -t "$SESSION" 2>/dev/null)" ]; then
    log "human attached — skipping auto-bootstrap"
```

---

## 2. The prompt is the product

Everything else is plumbing. `prompts/BOOTSTRAP-PROMPT.txt` is the agent.

It opens with `/loop`, which puts Claude Code into a self-pacing mode where it schedules its own next
wake via `ScheduleWakeup` instead of ending the turn and idling.

Its sections, in the order they matter:

| Section | Why it's there |
|---|---|
| **Canonical files** | What to read on every cold start to be the same agent it was yesterday |
| **Event source** | The queue path, the cursor protocol, and an explicit ban on reading the queue raw |
| **How you report** | The installed `notify.sh` command and explicit routing rules — so it never improvises an escalation path mid-incident |
| **Safety posture** | Read freely; three conditions for any write |
| **Loop pacing** | What `.` means, how long to sleep, the per-iteration time cap |
| **Measurement discipline** | The errors that make an agent *confidently wrong* |
| **Cost discipline** | Terseness, and a hard stop after 3 consecutive failures |
| **Attached human** | Typed terminal input is authoritative; no confirmation gate |

See [PROMPT-GUIDE.md](PROMPT-GUIDE.md) for how to fill it in without defeating the point.

---

## 3. The nudger — why the agent is real-time

Without it, an autonomous agent has exactly one option: poll. Wake every 60s, check the queue, go
back to sleep. That's a token bill for sleeping, and still up to 60s of latency.

The nudger closes that: it tails the event queue and, when an actionable line lands, types a single
`.` into the pane. The prompt defines `.` as *drain your queue and take a turn*. Latency drops to
roughly the time tmux takes to deliver a keystroke, and an idle agent costs nothing.

Three details are load-bearing:

**Debounce.** Claude queues keystrokes. Five events in five seconds becomes five queued turns, and
the agent spends its budget re-waking instead of working. One burst must produce exactly one wake:

```bash
if [ "$((now - last))" -lt "$NUDGE_COOLDOWN_SECONDS" ]; then
    log "debounced"; return
fi
```

**Two send-keys calls, not one.** `send-keys "." Enter` races Claude's input buffering; the `.` gets
swallowed and a bare Enter does nothing at all — a wake that silently isn't one.

```bash
tmux send-keys -t "$SESSION" "."
sleep 0.1
tmux send-keys -t "$SESSION" Enter
```

**Log before you block.** The nudger waits for its queue file to exist. A process blocked on a file
that never appears is indistinguishable from a healthy one, so it announces the wait *first*:

```bash
while [ ! -f "$EVENT_JSONL" ]; do
    log "waiting for $EVENT_JSONL to appear"
    sleep 5
done
```

A production agent lost its wake path for about six weeks to exactly this: the blocking happened
before the first log line, so "silently broken" and "quietly healthy" produced identical output.

**Discord "typing…".** When a message the agent is expected to answer wakes it, the nudger also
starts `scripts/typing.sh` for that channel. These are the messages `signal-filter.py` tags
`[OWNER-DM]`, `[OWNER-CHAN]` or `[MENTION]`. `[INCIDENT]` and `[JOB]` often end in silence, and
"typing…" would promise a reply. The indicator stops when `notify.sh` delivers a reply, or after
`TYPING_MAX_SECS`. It's cosmetic, so nothing waits for it and its failures are ignored.

**Delivered means confirmed.** `notify.sh` exits 1 unless the provider's reply confirms the post, and
writes the refused message to `notify.log` as `UNDELIVERED`. curl's exit status can't show a refusal:
Discord refuses with a 4xx body, and Slack with HTTP 200 and `"ok":false`.

---

## 4. The watchdog — the ways an agent dies quietly

Runs every 2 minutes. Checks are ordered by *how silently* each failure kills the agent.

| Check | Symptom | Response |
|---|---|---|
| Unit inactive | nothing running | `systemctl start` |
| tmux session missing while unit active | runner alive, session gone | restart (cooldown-guarded) |
| Login/credential error, the API key question, or the profile's own `DEAD` text, in pane | agent can't think | next profile in `MODEL_CHAIN`, else **alert a human — do not restart** |
| Usage limit from the newest turn | agent can't think until the reset, pane still moving | next profile in `MODEL_CHAIN`, else alert once, **offer the owner an account switch**, pause, wake after the reset |
| API error after `claude`'s own retries | turn ended, loop not rescheduled | wake with backoff; after `API_ERROR_ALERT_AFTER`, next profile in `MODEL_CHAIN`, else alert |
| All of the above clear, on a fallback profile | a better profile may work again | switch back up the chain, between turns |
| Context full | every request fails | `/compact`, then a guarded restart |
| Pane byte-identical too long | loop frozen | re-paste prompt, else restart |
| Pane has no loop markers | bare `claude`, no prompt | re-paste prompt |
| Docker only, every pass: the mounted `.env` differs from the one the container was created with | the edit has no effect | **alert a human**: only the host can create a new container |

**The frozen-pane check is why the watchdog reads the pane at all.** A frozen loop has a live process, a
live session, and an active unit. The only external evidence is that the pane stops changing:

```bash
HASH="$(printf '%s' "$PANE" | md5sum | cut -d' ' -f1)"
```

The threshold (`IDLE_STALL_SECS`, default 2400) **must exceed the agent's longest idle wake interval**
(600s in the shipped prompt). Get this backwards and the watchdog restarts a perfectly healthy
sleeping agent every few minutes — a self-inflicted outage that looks exactly like instability.

**Why does an expired login alert instead of restarting?** Restarting cannot fix credentials. It
produces a restart loop that buries the one message explaining the silence. Some failures are
human-only, and a watchdog that can't tell the difference makes them worse.

**When `claude` can't think, nothing types the prompt again.** A usage limit, a failed request and a
full context all leave a live session whose pane can look frozen or un-armed. Re-pasting the prompt
fixes none of them, and its first step skips the queue backlog, so `scripts/claude-state.sh` checks
for them first. At a usage limit the nudger stops pressing keys, because Enter in `claude`'s limit
menu picks whatever option is highlighted. It leaves events in the queue and sends each waiting
sender one message saying why. The watchdog wakes the agent a minute after the reset time `claude`
printed, using `scripts/wake.sh`, which closes the menu with Escape first and won't press Enter if it
stays open. After repeated API errors, new senders hear that their reply may be late.
A limit message counts only until `claude` answers again (`● `) or a `/login` succeeds, because
it stays on screen after either.

**Why offer an account switch at a usage limit?** Another Claude account ends the pause at once, and
`claude` can't help switch it, because every turn fails. So `relogin.sh`, plain shell, does it over
chat:

1. The watchdog sees the limit through `claude-state.sh`, alerts, and pauses the agent. Then
   `relogin.sh offer` asks the owner, once per limit, whether to switch account.
2. The owner replies **yes**. The nudger passes that to `relogin.sh reply` before its usage-limit
   hold sees it. `relogin.sh` closes `claude`'s limit menu if one is open, types `/login`, picks the
   subscription method, reads the sign-in link off the screen and sends it.
3. The owner signs in and replies with the code. `relogin.sh` types it in, confirms
   `Login successful`, overwrites the code in the queue, and tells `claude` to answer its backlog
   without resetting the cursor. `Login successful` on screen ends the pause.

While the sign-in screen is open, the nudger types nothing, because its `.` would be submitted as
the code. The watchdog skips its own checks, which would call the screen an expired login. An
unanswered screen closes after `RELOGIN_TIMEOUT_SECS`, so the agent still resumes at the reset by
itself. Only the owner's DM, or `ALERT_CHANNEL`, can answer, and a code must match the link it came
from. Without a chat provider, the offer goes to `notify.log` with instructions for a human.

**Why model profiles?** Each way of running `claude`, such as a Claude login, an Anthropic API key or
DeepSeek, is a file in `providers/` naming its endpoint, its secrets and the text its provider shows
when only a human can help. Everything else reads those files, so adding a model is one file:

| Piece | What it does with the profiles |
|---|---|
| `install.sh` | Checks each profile's fields, writes every profile's secrets and settings into `agent.env`, and copies the shipped profiles into `scripts/providers/` |
| `scripts/claude.sh` | Asks `model.sh pick` for a profile, withholds every profile's secrets, then runs that profile's `env_for_claude` |
| `scripts/model.sh` | Knows `MODEL_CHAIN`, which profiles are usable, which are benched and why, and does every switch |
| `scripts/watchdog.sh` | Matches the active profile's `DEAD` text, and calls `model.sh fail` or `model.sh home` |
| `semperwake model` | Runs `model.sh` in the container, and `setup` builds the chain from each profile's `PROVIDER`, `METHOD` and `SECRETS` |

`model.sh` keeps its state in `STATE_DIR/model/`: the profile `claude` runs on, a pin when a human
chose one, and one bench file per failed profile. A bench holds a time, or `dead` with a hash of the
credential, so a profile with a refused key comes back as soon as the key changes. A switch writes a
note and kills the tmux session, which restarts `claude` under either supervisor. `claude.sh` reads
the note to continue the conversation when the new profile has the same `ENDPOINT`, and `run.sh`
adds it to the pasted prompt, because the prompt's first steps otherwise skip the queue backlog.
`claude --continue` with nothing to continue exits at once, so `claude.sh` starts a new conversation
when that happens, rather than restarting in a loop.

The guards: no automatic switch while a human is attached or a profile is pinned; no switch back in
the middle of a turn (`esc to interrupt` on screen); at most 4 switches an hour; and check 2 leaves a
session ended by a switch alone for two minutes, so it isn't restarted twice.

`claude --continue` draws the old conversation again, including the failure that caused the switch.
So the watchdog leaves a new session alone until its prompt and note are pasted (for at most five
minutes), and from then on reads only what follows the last `MODEL SWITCH (` line. Without that, each
profile was blamed for the one before it, and a test agent ran through its whole chain in two minutes.
`run.sh` pastes only into the session it started, because a switch can end that session inside the
paste delay, and the late paste used to delete the next session's note.

**Why does the installer approve the API key?** `claude` asks before using an `ANTHROPIC_API_KEY`
from its environment, and the question defaults to `No`. Putting the key in `.env` is the owner's
answer, so the installer records it in `~/.claude.json` on every start, by the key's last 20
characters as `claude` does. The bypass-permissions warning is different: it accepts a risk rather
than naming a credential, so a human must always answer it.

**Restart guard.** At most one self-heal per hour:

```bash
if [ -f "$f" ] && [ "$((now - $(cat "$f")))" -lt 3600 ]; then
    log "restart suppressed (cooldown)"; return 1
fi
```

Without it, a crash-on-boot bug becomes an infinite restart loop. Worth knowing: with
`Restart=always`, a service that crash-loops **never reaches `failed`** — `systemctl status` keeps
printing `active (running)` with a fresh pid. The uptime column is the tell, not the state word.

**Alert dedupe.** Keyed per alert type with a 30-minute window, so a persistent fault pages once,
not fifteen times an hour until you mute the channel. An alert you've learned to ignore is worth
less than no alert.

---

## 5. The producer contract

**One line of normalized JSON, appended to a file.** That is the entire interface between the
outside world and the agent.

```json
{
  "ts": "2026-10-30T09:11:30Z",
  "provider": "discord",
  "kind": "message",
  "channel": "1234567890",
  "channel_type": "dm",
  "user": "9876543210",
  "text": "deploy the hotfix, go",
  "thread": "",
  "is_bot": false,
  "mentions_self": false,
  "raw": { }
}
```

| field | meaning |
|---|---|
| `provider` | free-form label; useful in logs, never branched on downstream |
| `kind` | `message`, or `job` / `signal` for non-chat producers |
| `channel_type` | **`dm`** or **`channel`** — normalize your platform's vocabulary into these two |
| `user` | the author's platform id; compared against `OWNER_ID` and `SELF_BOT_ID` |
| `thread` | an opaque reference to the inbound message or thread; retained for consumers that support replies |
| `is_bot` | kept in `INCIDENT_CHANNELS`, dropped everywhere else |
| `mentions_self` | computed by the listener, which is the only component that knows the platform's mention syntax |
| `raw` | the original payload, for when the agent genuinely needs it |

**Why normalize in the listener rather than in the filter?** Because mention syntax, DM detection and
bot flags are the *only* genuinely platform-specific knowledge in the system. Push them into the one
component that already speaks the platform, and the filter, the nudger, the watchdog and the prompt
stay provider-agnostic forever. Adding Teams should not require touching four files.

Producers need not be chat at all. A cron job emitting
`{"kind":"job","job":"nightly-backup","prompt_file":"...","prompt_anchor":"..."}` gets tagged `[JOB]`
and tells the agent to go execute a documented procedure.

### Slack listener (Socket Mode)

No public URL or inbound firewall rule is required. Two details matter:

**Ack before processing.** Slack redelivers after ~3s without an ack, so acking after the disk write
gives you duplicate events under load.

```js
if (m.envelope_id) ws.send(JSON.stringify({ envelope_id: m.envelope_id }))
```

**`debug_reconnects=true`.** Slack recycles Socket Mode connections about every 30 minutes. The flag
gets you a reconnect hint *before* the disconnect, closing the gap where events would be dropped.

### Discord listener (Gateway)

More protocol than Slack, and three parts are easy to get wrong:

**The MESSAGE_CONTENT intent is privileged and off by default.** Without it every message arrives
with an empty `content` field — the agent sees traffic it cannot read, which presents as a parsing
bug rather than a permissions one. The listener requests
`GUILDS | GUILD_MESSAGES | DIRECT_MESSAGES | MESSAGE_CONTENT`.

**Heartbeats are mandatory.** Discord sends `op 10 HELLO` with a `heartbeat_interval`; miss the
interval and the socket closes. The listener starts the heartbeat before identifying.

**Resume beats reconnect.** `READY` carries a `session_id` and a `resume_gateway_url`; using them on
reconnect replays missed events instead of dropping them. `op 9 INVALID_SESSION` means the resume
was refused and a fresh identify is required.

It also validates `SELF_BOT_ID` against the id Discord reports at `READY`, and warns on mismatch —
otherwise mention detection and echo-dropping both silently do nothing, and the agent starts
answering itself.

**A role mention counts as a mention.** Discord gives every bot a managed role with the bot's name,
and people often pick that role from the `@` menu instead of the bot. The message then lists the
role in `mention_roles` and leaves `mentions` empty. The listener learns the bot's own role from
`GUILD_CREATE`, where `tags.bot_id` equals `SELF_BOT_ID`, and keeps it current from
`GUILD_ROLE_CREATE` and `GUILD_ROLE_UPDATE`. Without `SELF_BOT_ID` it can't recognise the role.

### The signal filter

A busy queue is overwhelmingly noise. An agent that reads it raw concludes "all quiet" and misses the
one message that mattered — so `signal-filter.py` is the only sanctioned read path. It:

- tags each event: `[OWNER-DM]`, `[MENTION]`, `[OWNER-CHAN]`, `[INCIDENT]`, `[JOB]`
- drops the agent's own messages, or it answers itself forever
- keeps bot traffic **only** in `INCIDENT_CHANNELS`, dropping it elsewhere
- advances a byte-offset cursor (`--peek` to inspect without advancing)
- treats `cursor > filesize` as rotation and re-reads from zero, rather than reporting a flat queue

That last one is subtle and important: a truncated or rotated file makes a naive cursor read as
"nothing new". **A metric that drops to exactly zero is a rotation suspect, not good news.**

`[OWNER-CHAN]` deserves specific attention — it is the inbound path people forget exists. A
production agent once ignored its owner's message in a shared ops channel for 55 minutes while
posting into that very channel, because it was only watching the DM.

---

## Safety lives in the prompt

With `--dangerously-skip-permissions`, the prompt defines the behavioural gate: owner-verified
origin, an explicit confirmation word, and a restatement of the action before execution. It is not a
security boundary and authorisation never extends past the batch it was given for.

Structural protections worth adding around it:

- **Run the agent as a dedicated unix user** with only the access it needs. This is the real
  boundary; the prompt is policy, the unix user is enforcement.
- Keep secrets in an env file mode `600`, never in the prompt, never echoed into a transcript.
- Give it a scoped token per integration, not your personal one.
- Grant no production write path you wouldn't grant a new hire on day one.

---

## Why not X?

**Why not the Agent SDK / a headless harness?** Those are often the right answer for request/response
work. This is for an agent that *persists* — one that remembers yesterday, holds a long-running
investigation across wakes, and that you can attach to and talk with. Choose the operating model and
pricing that fit your Claude Code plan; this project makes no pricing guarantee.

**Why not a cron job that calls `claude -p`?** No continuity. Every run starts cold, re-reads
everything, and re-derives conclusions it reached an hour ago. The expensive part of an agent isn't
the tokens, it's the context.

**Why not Docker?** It's supported, but it isn't the default. An agent whose job is to operate the
host — systemd, logs, deploys, databases — is on the wrong side of a container boundary. Use Docker
when that boundary is what you want, or when the host has no systemd. `docker/entrypoint.sh` runs the
same generated scripts with a restart loop per process, not one shared exit, because restarting
`claude` costs the agent its live context and a crashed nudger shouldn't. The watchdog has no units
to manage there, so it restarts by killing the tmux session, which makes `run.sh` exit into its loop.

A container keeps the `.env` and image it was created with, so a change to either reaches the agent
only in a new container, and nothing inside the container can make one. The host's `semperwake` does
it at the points that need it: `up` and `restart` build the image when the code changed, and Compose
then recreates the container exactly when its settings or image changed; `model setup` and `chain`
recreate a running agent after writing a key. Nothing runs on the host between commands, so a hand
edit to `.env` is caught from inside instead: `semperwake` passes the file's checksum in at creation,
and the watchdog alerts when the mounted file stops matching it.

**Why not a web dashboard instead of tmux?** `tmux attach` is already a perfect live view that
needs no code, no port, and no auth layer of its own. `tmux capture-pane` is already an API.
