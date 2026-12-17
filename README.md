# semperwake

[![test](https://github.com/bitnormous/semperwake/actions/workflows/test.yml/badge.svg)](https://github.com/bitnormous/semperwake/actions/workflows/test.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

**Always awake.** Turn Claude Code into an autonomous agent that survives crashes, reboots and your
SSH session closing, and that wakes the instant someone messages it.

No orchestration framework. No gateway. No second agent runtime. Claude Code runs in a detached tmux
session under Docker or systemd, and semperwake adds the small pieces that make it *reliable* rather
than merely *running*.

```
claude  +  a supervisor  +  tmux  +  one very good prompt  =  an agent that works while you sleep
```

Extracted from a production SRE agent that has run continuously for months, handling real incidents.
Every design decision here exists because its absence caused a specific, documented failure.

## What you get

- **An agent that stays up.** It restarts after a crash or reboot and picks its work back up without
  you.
- **Real-time wakes.** A chat message or job wakes it immediately, so it only needs an occasional
  safety-net wake instead of constant polling.
- **Named agents.** Each has its own folder, memory, login and queue, and you can run several at once.
- **Watchdog alerts.** It repairs what it can, and tells you specifically what it can't.
- **Account switch at a usage limit.** If Claude's usage limit stops the agent, it asks you in chat
  whether to switch account. Reply **yes** and it sends a sign-in link, then you reply with the code.
- **Several models, with fallback.** List the models an agent may use, best first. When one hits a
  limit or stops working, the agent moves to the next and comes back later. Switch by hand with one
  command, and add a model by writing one small file.
- **Memory across restarts.** Plain Markdown files that you can read and edit.

**Contents:** [Quickstart](#quickstart) · [Commands](#commands) ·
[Build your own agent](#build-your-own-agent) · [Model access](#model-access) ·
[Connect chat](#connect-chat) ·
[Projects and jobs](#give-an-agent-projects-and-jobs) ·
[Install without Docker](#install-without-docker) · [Configuration](#configuration) ·
[How it works](#how-it-works) · [Safety](#safety--read-this-part) ·
[Troubleshooting](#troubleshooting) · [Failure modes](#the-failure-modes) ·
[Repository layout](#repository-layout) · [Tests](#tests) · [Uninstall](#uninstall)

---

## Quickstart

This takes you from a fresh clone to a running agent with Docker.

### Before you start

- [Docker](https://docs.docker.com/get-started/get-docker/) with Compose 2.24 or later
- A [Claude Code](https://claude.com/claude-code) account, an Anthropic API key from
  [console.anthropic.com](https://console.anthropic.com), or a DeepSeek API key from
  [platform.deepseek.com](https://platform.deepseek.com)

This has been tested on macOS. Linux should also work, and Windows would need WSL2. You don't need
Node, Python or tmux on your machine, because they're in the image.

### 1. Create an agent

```bash
git clone https://github.com/bitnormous/semperwake.git
cd semperwake
./semperwake new alpha --owner "Your Name"
```

This creates `agents/alpha/` with everything the agent needs. The folder name is the agent's name,
and it can contain lowercase letters, digits and hyphens.

### 2. Give it a job

Open `agents/alpha/BOOTSTRAP-PROMPT.txt` and replace the three sections marked with placeholders.
If you left out `--owner`, also replace every `<OWNER_NAME>`.

| Placeholder | What to write |
|---|---|
| `<ONE PARAGRAPH: ...>` | The agent's role, and what it must leave to others |
| `<FILL IN: your routing rules ...>` | Where it should report, and when to stay quiet |
| `<FILL IN: your own hard laws ...>` | Rules it must never break, such as "never push to main" |

The agent won't start with a placeholder left in, because an unfilled prompt has no safety rules.
[docs/PROMPT-GUIDE.md](docs/PROMPT-GUIDE.md) explains how to write each section.

Then describe the agent in `agents/alpha/IDENTITY.md` and `SOUL.md`.

### 3. Check it

```bash
./semperwake check alpha
```

`check` lists everything that would stop the agent working, all at once. A warning about the image
or login is expected at this point.

### 4. Log in once

An agent needs a way to reach the model: your Claude login, or an API key. To use a key, add it to
`agents/alpha/.env` now, before `login`. [Model access](#model-access) has the details.

```bash
ANTHROPIC_API_KEY=sk-ant-...
```

Or let semperwake ask you. It asks for the provider, then for Anthropic whether to use an API key or
a Claude subscription, then for the keys and any fallback models, and saves them in `.env`:

```bash
./semperwake model alpha setup
```

Then run:

```bash
./semperwake login alpha
```

Your computer's Claude login doesn't carry into the container, so each agent logs in once. The first
run builds the image, which takes several minutes.

1. **With a Claude login:** open the URL it prints in your browser, sign in, and paste the code
   back. **With an API key:** it asks whether to use the key instead. Choose **Yes**.
2. Choose **Yes, I accept** on the Bypass Permissions warning. Read it first: it's the reason for
   the [Safety](#safety--read-this-part) section.
3. Type `/exit`.

### 5. Start it

```bash
./semperwake up alpha
./semperwake logs alpha
```

Allow about 30 seconds for the agent to load its prompt. To watch it think, run
`./semperwake attach alpha`, and press `Ctrl-B` then `d` to leave without stopping it.

From here it keeps running in the background, and it comes back after a reboot whenever Docker
starts.

---

## Commands

| Command | What it does |
|---|---|
| `./semperwake new <name> [--owner NAME] [--provider none\|slack\|discord]` | Create an agent, or add what an existing folder is missing. It never overwrites your files |
| `./semperwake check <name>` | List everything that would stop the agent working |
| `./semperwake login <name>` | Log in to Claude and accept the permissions warning |
| `./semperwake up <name>` | Run `check`, then start the agent. On a running agent, apply what changed since it started, and leave it alone if nothing did |
| `./semperwake down <name>` | Stop it, keeping its login and memory |
| `./semperwake restart <name>` | Start it again in a new container, with this checkout's code and the current `.env` and `compose.yaml` |
| `./semperwake status <name>` | Show whether it's running, its provider, and whether it's out of date |
| `./semperwake attach <name>` | Watch it think (detach with `Ctrl-B` then `d`) |
| `./semperwake logs <name>` | Follow its logs and watchdog alerts |
| `./semperwake job <name> <job>` | Run a section of its `JOBS.md` now |
| `./semperwake model <name>` | Show which model it runs on and why. In a terminal, it then offers a menu to switch |
| `./semperwake model <name> <profile\|auto>` | Switch to a model profile and stay there, or follow its chain again |
| `./semperwake model <name> setup` | Choose its models and enter their keys, step by step |
| `./semperwake model <name> chain <profile,...>` | Set its chain of models without the questions |
| `./semperwake list` | Show every agent and whether it's running |

A restart starts a new Claude session, so the agent loses its live conversation. What it wrote to
its memory files stays.

### Applying changes

A container keeps the `.env` and image it was created with, so most changes reach an agent only in a
new container. The commands make one when they need to:

| Change | How it reaches the agent |
|---|---|
| A key or chain from `model <name> setup` or `chain` | Automatically: a running agent restarts to use it |
| `model <name> <profile>` after `.env` changed | Automatically: the agent restarts on the new `.env` and the chosen profile |
| `.env` edited by hand, the agent's or the shared one, or `compose.yaml` | `up` or `restart`. Until then the watchdog sends `ALERT[env-changed]`, and `status` and `list` mark the agent out of date |
| Code: `install.sh`, `providers/`, `prompts/`, `docker/`, the `Dockerfile`, or `AGENT_UID` | `up` or `restart`, which build the image from this checkout first. Other running agents stay on the old image until their own `restart`, and the build names them |
| A profile in `agents/<name>/providers/` | `restart` |

`up` and `restart` skip the build when the image was built from this exact code. They refuse to build
from a checkout with merge conflict markers, or one whose scripts don't parse, and leave the agent
running on its current image. The watchdog sees only the agent's own `.env`, so `status` is the place
to check after editing the shared one.

---

## Build your own agent

Each agent is a folder in `agents/`, and the full guide is in
**[agents/README.md](agents/README.md)**.

| File | What it's for |
|---|---|
| `IDENTITY.md` | Name, role and voice |
| `SOUL.md` | Principles, and what the agent owns |
| `BOOTSTRAP-PROMPT.txt` | Instructions and safety rules. This is the most important file |
| `MEMORY.md` | Facts it should always know. The agent adds to this |
| `INSTINCTS.md` | IF→THEN reflexes. The agent adds to this |
| `HEARTBEAT.md` | What to check on every wake |
| `JOBS.md` | Procedures it can run on request |
| `.env` | Model key, chat provider, owner and tokens for this agent |
| `compose.yaml` | Optional project mounts and other Docker settings |

Two things people skip, and then wonder why the agent is useless:

1. **Fill in the prompt properly.** It decides who the agent is, how it reports and who may
   authorise a write.
2. **Write `MEMORY.md` and `INSTINCTS.md`.** An agent with no memory re-derives its own rules on
   every restart and gets them wrong differently each time. Memory is what makes it the *same* agent
   tomorrow.

Everything in `agents/` except `README.md` and `example/` is gitignored, because agents hold private
notes and tokens. To version an agent, give its folder its own private repository.

---

## Model access

Each agent reaches a model in one of four ways. Use one per agent, or several with
[switching and fallback](#switch-models-and-fall-back).

| Method | Billed to | How to set it up |
|---|---|---|
| Claude login | Your Claude plan | `./semperwake login <name>`, then sign in in the browser |
| `ANTHROPIC_API_KEY` | Your Anthropic API account, per token | A key from [console.anthropic.com](https://console.anthropic.com) in the agent's `.env` |
| `CLAUDE_CODE_OAUTH_TOKEN` | Your Claude plan | A long-lived token from `claude setup-token` in the agent's `.env` |
| `DEEPSEEK_API_KEY` | Your DeepSeek account, per token | A key from [platform.deepseek.com](https://platform.deepseek.com) in the agent's `.env`. See [Run on DeepSeek](#run-on-deepseek) |

Every method still needs `./semperwake login <name>` once, because only a human may accept the
Bypass Permissions warning.

To use several, switch between them with one command, and fall back automatically, see
[Switch models and fall back](#switch-models-and-fall-back).

### Use an API key

Add the key to the agent's own `.env`:

```bash
# agents/alpha/.env
CHAT_PROVIDER=none
ANTHROPIC_API_KEY=sk-ant-api03-...
```

`claude` normally asks before it uses a key it finds in the environment, and an unattended agent has
nobody to answer. So the installer approves the key in `~/.claude.json` every time the agent
starts. A key that's set but unapproved would stop the agent at that question, and the watchdog
would raise `ALERT[login-expired]`.

`check` confirms it can see the key without printing it:

```bash
$ ./semperwake check alpha
==> checking alpha
  ok    prompt is filled in
  ok    no chat provider: the agent paces itself and reports to a log
  ok    ANTHROPIC_API_KEY is set
  ok    Docker is running and the image is built
  warn  permissions warning not accepted. Run: ./semperwake login alpha

alpha is ready.
```

Run `./semperwake login alpha`, choose **Yes** to use the key and **Yes, I accept** on the warning,
type `/exit`, and start the agent with `./semperwake up alpha`.

To confirm the running `claude` received the key, count it in that process's environment. This
prints `1`:

```bash
AGENT=alpha docker compose exec -T agent sh -c \
  'tr "\0" "\n" < /proc/$(tmux display -p -t alpha "#{pane_pid}")/environ | grep -c "^ANTHROPIC_API_KEY=."'
```

### Share one key between agents

A key in the shared `.env` at the repository root reaches every agent that doesn't set its own:

```bash
# .env at the repository root
ANTHROPIC_API_KEY=sk-ant-api03-...
```

An agent's own `.env` wins, even when its value is blank. That's why `new` writes the line commented
out: an empty `ANTHROPIC_API_KEY=` would hide the shared key. Give an agent its own key by setting
the line in its `.env`, so you can revoke one agent's key without touching the others.

### Change or remove a key

| To | Do this |
|---|---|
| Rotate the key | Replace the value in `.env`, then run `./semperwake restart <name>`. The new key is approved on start |
| Go back to a Claude login | Delete the line, run `./semperwake login <name>` if the agent never signed in, then `./semperwake restart <name>` |
| Fix a rejected or revoked key | The pane shows `Invalid API key` and the watchdog raises `ALERT[login-expired]`. Put a working key in `.env`, then restart |

Quotes and surrounding spaces in the value are removed, so a pasted key works as-is. `check` warns
if the value doesn't start with `sk-ant-`, which usually means another kind of key was pasted.

### Use a subscription token

On a Claude plan, `claude setup-token` creates a long-lived token, so the agent doesn't depend on a
login stored in its volume. Run it on any computer with Claude Code and a browser, then add the
token to the agent's `.env`:

```bash
# agents/alpha/.env
CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-...
```

### Run on DeepSeek

DeepSeek serves an Anthropic-compatible API, so `claude` itself can run on DeepSeek's models. The
agent, its tools and its supervision are unchanged; only the model behind it differs. Add the key to
the agent's `.env`:

```bash
# agents/alpha/.env
DEEPSEEK_API_KEY=sk-...
DEEPSEEK_MODEL=deepseek-flash[1m]     # optional; deepseek-v4-pro[1m] for the stronger model
```

`scripts/claude.sh` then starts `claude` with DeepSeek's endpoint, the key as its bearer token, and
the model settings from DeepSeek's Claude Code guide. Background tasks and subagents use
`deepseek-flash`.

| What changes | Why |
|---|---|
| No Anthropic credential reaches `claude` | `ANTHROPIC_API_KEY` and `CLAUDE_CODE_OAUTH_TOKEN` are unset, even when Docker already put them in the environment, and the DeepSeek key outranks a stored Claude login. `check` warns if one is still set |
| No browser sign-in or key question | `claude` takes the token without asking. `./semperwake login <name>` is still needed once, for the Bypass Permissions warning |
| `ALERT[login-expired]` also means an empty balance | DeepSeek answers `402 Insufficient Balance`, which only a top-up fixes. A bad key shows `401 Authentication Fails` |
| No usage-limit pause | DeepSeek bills per token instead. A `429` is handled like any other API error |

`check` confirms the switch without printing the key:

```bash
$ ./semperwake check alpha
  ok    DEEPSEEK_API_KEY is set: the agent runs on DeepSeek
```

To go back to Claude, delete the `DEEPSEEK_API_KEY` line and run `./semperwake restart <name>`. To
keep DeepSeek as a fallback instead, list both in `MODEL_CHAIN`, as in
[Switch models and fall back](#switch-models-and-fall-back). With a chain, a Claude credential and
the DeepSeek key can both be set, and each reaches `claude` only while its own profile is in use.
Anthropic doesn't support running Claude Code on other companies' models, and DeepSeek ignores some
of what `claude` sends, such as prompt caching hints and MCP server fields. Watch a new DeepSeek agent
for a day before you rely on it.

### Without Docker

The native install reads the same settings from the repository's `.env`. Run `claude` once with the
key loaded, to accept the warning, before you install. The install starts the agent straight away:

```bash
cp .env.example .env
$EDITOR .env                  # set AGENT, and ANTHROPIC_API_KEY=sk-ant-...

# Once: choose Yes to use the key (the default is No), then "Yes, I accept", then /exit.
# The subshell loads the key for this one command only.
(set -a; . ./.env; exec claude --dangerously-skip-permissions)

./install.sh
```

The key goes into `~/<agent>/agent.env`, which is mode 600. To change it, edit `.env`, run
`./install.sh` again and then `semp-attach restart`.

### Switch models and fall back

An agent can list the models it may use, best first. You switch between them with one command, and
when one stops working the watchdog moves the agent to the next and brings it back later. There is
no proxy or other new process: a switch restarts `claude` with different settings.

**Profiles.** Each way of running `claude` is a profile, one short file in
[providers/](providers/README.md):

| Profile | Credential | Billed to |
|---|---|---|
| `claude-login` | The login from `./semperwake login <name>`, or the account switch over chat | Your Claude plan |
| `claude-token` | `CLAUDE_CODE_OAUTH_TOKEN`, which can be a second Claude account | Your Claude plan |
| `claude-api` | `ANTHROPIC_API_KEY` | Your Anthropic API account, per token |
| `deepseek` | `DEEPSEEK_API_KEY`, and optionally `DEEPSEEK_MODEL` | Your DeepSeek account, per token |

**Set it up from the CLI.** `setup` asks for the provider first. For Anthropic it then asks whether
to use an API key or a Claude subscription, and for a subscription whether to use the stored login
or a token. Then it asks for the key, hidden as you type, and offers to add a fallback:

```
$ ./semperwake model alpha setup
Which provider should alpha use first?
  1) Anthropic (Claude)
  2) DeepSeek
> 1
How should alpha use Anthropic (Claude)?
  1) API key, billed to your Anthropic API account, per token
  2) Claude subscription, billed to your Claude plan
> 2
Which Claude subscription?
  1) Claude login: sign in once in a browser, with ./semperwake login
  2) Claude subscription token: a long-lived token from 'claude setup-token', which can be another account
> 1
claude-login: Claude login, billed to your Claude plan

Add a fallback for when the models above can't be used? Pick a provider, or press Enter to finish.
  1) Anthropic (Claude)
  2) DeepSeek
> 2
deepseek: DeepSeek, billed to your DeepSeek account, per token
Paste DEEPSEEK_API_KEY, or press Enter to skip:
  DEEPSEEK_API_KEY saved
DEEPSEEK_MODEL [deepseek-flash[1m]]:
...
==> MODEL_CHAIN=claude-login,deepseek saved in agents/alpha/.env
```

It writes `MODEL_CHAIN` and the keys into `agents/alpha/.env`. If the agent is running, it then
restarts it in a new container, which is the only way a new key reaches it. You can also write them
by hand, and then run `./semperwake restart alpha`:

```bash
# agents/alpha/.env
MODEL_CHAIN=claude-login,claude-api,deepseek
ANTHROPIC_API_KEY=sk-ant-api03-...
DEEPSEEK_API_KEY=sk-...
```

The first profile is home, and the rest are fallbacks in order. Listing a per-token profile is your
consent to spend on it. Without `MODEL_CHAIN`, the chain is the one credential that is set, so
existing agents don't change. `check` reports each profile in the chain and any key it still needs.

**Switch by hand.**

| To | Command |
|---|---|
| See what the agent runs on, and why | `./semperwake model <name>`. In a terminal it then offers a numbered menu to switch |
| Switch, and stay there | `./semperwake model <name> deepseek` |
| Follow the chain again | `./semperwake model <name> auto` |
| Change the chain without the questions | `./semperwake model <name> chain claude-login,deepseek` |
| Use another Claude account | `./semperwake login <name>`, then `./semperwake model <name> claude-login` |

```
$ ./semperwake model alpha
alpha runs on deepseek (DeepSeek).
Last switch, 2026-12-15 15:02 UTC: claude-login to deepseek, because claude-login hit its usage limit, which resets 6pm (UTC).

Chain, best first:
  claude-login   Claude login               benched: hit its usage limit, which resets 6pm (UTC), until 2026-12-15 18:01 UTC
  deepseek       DeepSeek                   in use
```

A switch restarts `claude`. In Docker, tested with fake keys, the new session started 50 to 60
seconds after the switch, and its prompt was pasted about 25 seconds after that. Meanwhile
`./semperwake model <name>` says it is restarting on the new profile. Between profiles on the same
endpoint, such as the three Claude ones, the conversation continues with `claude --continue`. A switch to another
endpoint starts a new conversation from the memory files, because another provider may refuse the
history. Either way the prompt pasted after the restart tells the agent to answer the messages that
arrived meanwhile instead of skipping them. Natively, use `<agent>-attach model [profile|auto]`.

**Fall back.** The watchdog moves to the next profile in the chain that has its credential set:

| When the profile in use | It is used again |
|---|---|
| Hits a usage limit | After the reset time Claude printed |
| Has its key, balance or payment refused, such as `payment is past due` | When you change that credential, such as with `./semperwake login` |
| Keeps failing its requests, `API_ERROR_ALERT_AFTER` times in a row | After 30 minutes, then 1, 2 and 4 hours, and at most 6 |

It alerts on every switch, goes back up the chain only between turns, and switches at most 4 times an
hour. It never switches while a human is attached or while a profile you chose by hand is in use.
When the whole chain is down, it pauses and alerts as it always did. The account switch over chat is
offered only on `claude-login`, because `/login` changes only the stored login that profile uses.

A continued conversation shows its old failure again, so the watchdog judges a new profile only
after the prompt with the switch note is pasted, and only on what follows the note. Without that, a
refused key was blamed on each profile in turn, and a test agent ran through its whole chain in two
minutes.

**A clean environment.** `scripts/claude.sh` starts `claude` without any profile's secret, and
without `ANTHROPIC_AUTH_TOKEN` or `ANTHROPIC_BASE_URL`, and then adds back only the active profile's
settings. So a key only ever reaches its own provider. To reach a gateway through those two
variables, write a profile for it.

**Add a model.** Write `providers/<name>.sh` and document its settings in `.env.example`. Nothing
else changes: the installer, `claude.sh`, `model.sh`, `check`, `setup` and the watchdog all read
every profile. The provider must serve an Anthropic-compatible API, because that is what `claude`
speaks:

```bash
# providers/example-gateway.sh
LABEL="Example gateway"
PROVIDER="Example gateway"           # the first question in setup
METHOD="API key"                     # the second, when a provider has several
BILLED="your Example account, per token"
ENDPOINT=example                     # a switch within one endpoint keeps the conversation
SECRETS="EXAMPLE_API_KEY"            # required, and never given to another profile
SETTINGS="EXAMPLE_MODEL=example-large"
DEAD='invalid key|out of credit'     # text that only a human can fix
env_for_claude() {
    export ANTHROPIC_BASE_URL=https://api.example.invalid/anthropic
    export ANTHROPIC_AUTH_TOKEN="$EXAMPLE_API_KEY"
    export ANTHROPIC_MODEL="$EXAMPLE_MODEL"
}
```

[providers/README.md](providers/README.md) lists every field. The tests check each shipped profile's
fields, and that no other profile's secret reaches `claude`. A private endpoint goes in
`agents/<name>/providers/` instead, which is never committed.

**Why not a proxy?** A local proxy could switch models on every request without restarting
`claude`. But it would be one more process to supervise and one place holding every key, which this
project avoids. A switch costs one restart instead.

---

## Connect chat

Without a chat provider, an agent paces itself and writes its reports to
`agents/<name>/.run/state/notify.log`. **Start here**, and add chat once the agent is working.

| `CHAT_PROVIDER` | Status | How it connects |
|---|---|---|
| `none` | ✅ shipped | No chat integration |
| `slack` | ✅ shipped | Socket Mode: no public URL or inbound firewall rule |
| `discord` | ✅ shipped | Gateway WebSocket: the same, plus auto-resume |
| `teams` | 🚧 wanted | Needs an Azure app registration; [PRs welcome](CONTRIBUTING.md) |
| `matrix` / `telegram` / `irc` | 🚧 wanted | Each is one small listener |

An agent connects to one provider at a time. To add one, pass `--provider` to `new`, or set
`CHAT_PROVIDER` in the agent's `.env` and copy in the settings below:

```bash
./semperwake new alpha --provider discord
```

Give each agent its own bot, so two agents never answer the same message. These settings go in
`agents/<name>/.env`:

| Setting | What it's for |
|---|---|
| `OWNER_ID` | **Your** Slack or Discord user ID. Only this person can authorise writes |
| `SELF_BOT_ID` | The bot's own user ID. Without it, the agent can read its own replies as new messages |
| `OWNER_CHANNELS` | Comma-separated channel IDs where your messages count as instructions |
| `INCIDENT_CHANNELS` | Comma-separated channel IDs carrying alerts for the agent to triage |
| `ALERT_CHANNEL` | Where watchdog alerts and reports go. Blank means your DM |

### Discord

1. Create an app at [discord.com/developers/applications](https://discord.com/developers/applications).
2. Under **Bot**, choose **Reset Token**, and save it as `DISCORD_BOT_TOKEN`.
3. Under **Privileged Gateway Intents**, enable **Message Content Intent**. Without it, every message
   arrives empty.
4. Under **OAuth2 → URL Generator**, select the `bot` scope and the **View Channels**, **Send
   Messages** and **Read Message History** permissions. Use the URL to invite the bot.
5. Turn on Developer Mode in Discord, then right-click to copy your user ID and the bot's.

### Slack

1. Create an app at [api.slack.com/apps](https://api.slack.com/apps).
2. Enable **Socket Mode** and generate an app-level token with `connections:write`. Save it as
   `SLACK_APP_TOKEN` (`xapp-...`).
3. Under **OAuth & Permissions**, add the bot scopes `chat:write`, `channels:history`,
   `groups:history`, `im:history`, `im:write`, `users:read` and `reactions:write`. Install the app,
   and save the token as `SLACK_BOT_TOKEN` (`xoxb-...`).
4. Under **Event Subscriptions**, subscribe to `message.channels`, `message.groups`, `message.im` and
   `app_mention`.
5. Invite the bot to every channel it should watch. A bot that isn't in a channel receives nothing.

When you're done, run `./semperwake check <name>` and then `./semperwake restart <name>`.

### Add another provider or event source

The filter, nudger and watchdog read one normalized format, so they don't change per platform. A new
platform is one listener that appends JSON lines to the queue, plus a `notify.sh` path if the agent
must send messages through it.

```json
{"ts":"2026-10-30T09:11:30Z","provider":"discord","kind":"message",
 "channel":"1234","channel_type":"dm","user":"5678","text":"deploy the hotfix, go",
 "thread":"","is_bot":false,"mentions_self":false,"raw":{}}
```

Producers don't have to be chat. Cron jobs, GitHub webhooks and log tailers can add `"kind":"job"` or
`"kind":"signal"` lines to the same queue. The full contract is in
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

---

## Give an agent projects and jobs

### Projects

An agent can only reach its own folder. To add a project, create `agents/alpha/compose.yaml`:

```yaml
services:
  agent:
    volumes:
      - ~/code/my-app:/projects/my-app       # read and write
      - ~/code/docs:/projects/docs:ro        # read only
```

Tell the agent about those paths in `MEMORY.md`, then run `./semperwake restart alpha`. This file
accepts anything Docker Compose does, such as ports, memory limits or extra environment variables.

### Jobs

Add a section to `agents/alpha/JOBS.md`:

```markdown
## daily-summary

Summarize what changed since the last run and report it with `scripts/notify.sh`.
```

Run it with `./semperwake job alpha daily-summary`. To schedule it, add that command to your host's
crontab using the full path:

```cron
0 8 * * * /path/to/semperwake/semperwake job alpha daily-summary
```

The command fails if the agent isn't running, so a missed job shows up in cron's output.

---

## Install without Docker

Use this when the agent's job is to operate a Linux host itself: its services, logs and deploys. A
container can't reach those, by design.

You need Linux with systemd user units, `tmux`, `python3` and
[Claude Code](https://claude.com/claude-code), plus Node 18 or later for Slack or Discord. Run these
as a **dedicated, least-privileged Unix user**, not root:

```bash
git clone https://github.com/bitnormous/semperwake.git
cd semperwake

# 1. Log in, accept the warning, then /exit. With an API key, see
#    "Without Docker" under Model access instead.
claude --dangerously-skip-permissions

# 2. Configure.
cp .env.example .env
$EDITOR .env                  # set AGENT, and CHAT_PROVIDER if you want chat

# 3. Install.
./install.sh

# 4. Fill in the prompt, then arm the agent.
$EDITOR "$HOME/semp/BOOTSTRAP-PROMPT.txt"
semp-bootstrap
```

Everything is named after your `AGENT` value, which is `semp` above.

```bash
semp-attach status     # what's up, and which provider
semp-attach            # watch it think (detach: Ctrl-B then d)
semp-attach logs       # follow the journal
semp-attach restart    # restart it
semp-bootstrap         # re-arm the loop by hand
```

The native install does not support macOS, because it depends on systemd user units. `launchd`
equivalents are welcome as a PR.

### Docker or native

| | Docker | Native |
|---|---|---|
| **Runs on** | Anywhere Docker runs | Linux with systemd |
| **Can reach** | Only what you mount or give it credentials for | Whatever its Unix user can |
| **Keeps it alive** | A restart loop per process in `docker/entrypoint.sh`, and `restart: unless-stopped` | `Restart=always` on each unit |
| **Survives logout** | Yes, through the Docker daemon | Yes, through `loginctl enable-linger` |
| **Working directory** | `agents/<name>/` | `~/<agent>/` |
| **Logs** | `./semperwake logs <name>` | `<agent>-attach logs` |
| **Claude login** | A named volume per agent, or a key in `agents/<name>/.env` | `~/.claude`, or a key in `.env` |
| **Event queue** | `agents/<name>/.run/` | `/tmp`, which is cleared on reboot |
| **Wake on jobs without chat** | Yes | No: the nudger needs a chat provider |

---

## Configuration

With Docker, settings come from `agents/<name>/.env`, and then from an optional shared `.env` at the
repository root. An agent's own value wins, even if it's blank, so delete a line to fall back to the
shared one. [.env.example](.env.example) documents every model, chat and pacing option.

| Setting | Default | What it does |
|---|---|---|
| `ANTHROPIC_API_KEY` | blank | An Anthropic API key, for the `claude-api` profile. Without `MODEL_CHAIN`, blank means use the stored Claude login. See [Model access](#model-access) |
| `CLAUDE_CODE_OAUTH_TOKEN` | blank | A Claude plan token from `claude setup-token`, for the `claude-token` profile |
| `DEEPSEEK_API_KEY` | blank | A DeepSeek API key, for the `deepseek` profile. Without `MODEL_CHAIN`, setting it runs `claude` on DeepSeek. See [Run on DeepSeek](#run-on-deepseek) |
| `DEEPSEEK_MODEL` | `deepseek-flash[1m]` | The DeepSeek model for the agent's own work, such as `deepseek-v4-pro[1m]` |
| `MODEL_CHAIN` | blank | Model profiles the agent may use, best first, such as `claude-login,claude-api,deepseek`. Blank means the one credential above that is set. See [Switch models and fall back](#switch-models-and-fall-back) |
| `CHAT_PROVIDER` | `none` | `none`, `slack` or `discord` |
| `IDLE_STALL_SECS` | `2400` | How long an unchanged screen counts as frozen. **Must stay above** the agent's longest idle wake, which is 600s in the shipped prompt |
| `NUDGE_COOLDOWN_SECONDS` | `15` | One burst of events causes one wake within this window |
| `NUDGE_PATTERN` | blank | Extra regex for queue lines worth waking for |
| `TYPING_MAX_SECS` | `120` | Discord only: the longest the bot shows "typing…" for one message. `0` turns it off |
| `USAGE_LIMIT_RETRY_SECS` | `1800` | At a usage limit with no reset time on screen, how long to wait before trying again |
| `API_ERROR_WAKE_SECS` | `300` | Wait after a failed request before waking the agent to retry. Doubles each time, up to an hour |
| `API_ERROR_ALERT_AFTER` | `3` | Failed retries before you're alerted and new senders hear their reply may be late |

These apply to Docker only:

| Setting | Default | What it does |
|---|---|---|
| `WATCHDOG_BOOT_SECS` | `90` | Delay before the first watchdog pass |
| `WATCHDOG_EVERY_SECS` | `120` | Time between watchdog passes |
| `BOOTSTRAP_DELAY_SECS` | `25` | Delay before pasting the prompt into a new session. The watchdog allows 60s, so keep it below that |
| `RELOGIN_TIMEOUT_SECS` | `1800` | How long a usage-limit sign-in link waits for your code before the sign-in screen is closed |
| `PROMPT_POLL_SECS` | `10` | How often to look for a filled-in prompt |
| `AGENT_UID` | `1000` | Container user ID, for Linux hosts. Set it in the shell or the root `.env`, then `./semperwake restart <name>` rebuilds the image |

Compose sets `WORKSPACE`, `STATE_DIR`, `EVENT_JSONL` and `CURSOR_FILE` itself, so they can't move an
agent's state out of its folder.

Claude Code doesn't update itself in the container. To upgrade, change `CLAUDE_CODE_VERSION` in the
`Dockerfile`, then run `./semperwake restart <name>` for each agent. The first one builds the image.

---

## How it works

Five parts, each independently replaceable. The names below are the native install's. In Docker,
`docker/entrypoint.sh` runs the same scripts.

| | Part | Job |
|---|---|---|
| **1** | `<agent>-claude.service` | Keeps a detached tmux session alive running `claude --dangerously-skip-permissions`, and **pastes the `/loop` prompt into it about 25s after launch**, so a crash or reboot resumes with no human action. |
| **2** | `BOOTSTRAP-PROMPT.txt` | **The actual product.** Identity, event contract, safety gates, loop pacing and measurement discipline. Everything else is plumbing for this file. |
| **3** | `<agent>-nudger.service` | Tails the queue and sends a literal `.` + Enter into the pane when an actionable line lands. **This is what makes the agent real-time instead of a poller.** |
| **4** | `<agent>-liveness.timer` | Every 2 minutes: unit up? session alive? login valid? usage limit hit? pane moving? loop armed? It self-heals, or alerts loudly and specifically. When the model in use stops working, `model.sh` moves to the next one in `MODEL_CHAIN`. At a usage limit, `relogin.sh` offers you an account switch over chat. |
| **5** | `<agent>-listener.service` | *Optional* chat producer. Swap freely. |

```
  slack / discord / cron / webhooks / your own producer
          │  append normalized JSON lines
          ▼
     event queue (JSONL) ──────────────────┐
          │                                │ tail -F
          │ signal-filter.py               ▼
          │ (firehose → tagged signal)  nudger ── "." + Enter ──┐
          │                                                      │
          ▼                                                      ▼
   ┌─────────────────────────────────────────────────────────────────┐
   │  tmux session "<agent>"  →  claude  ←── /loop BOOTSTRAP-PROMPT  │
   └─────────────────────────────────────────────────────────────────┘
          ▲                                       ▲
          │ restart on exit                       │ every 2 min: heal or alert
     supervisor                               watchdog
```

The `.` is a **wake signal, not a message.** The prompt tells the agent that any bare `.` means
*drain your queue and take a turn*. This avoids a fixed-interval polling loop and lets events wake
the agent promptly.

Full rationale: **[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)**

---

## Safety — read this part

`--dangerously-skip-permissions` is used because no human is present to approve tool-call prompts.
The prompt supplies behavioural policy, but **it is not a security boundary**. A prompt can be
ignored or talked around, so the real limits must come from what the agent can actually reach.

The shipped prompt requires all three of these for every write action:

1. the request **originates from the owner** (`OWNER_ID`, a verified identity and not a relayed
   claim);
2. the owner used an **explicit confirmation word**: "go", "do it", "ship", "merge it", "deploy",
   "ok", "yes" or "confirmed";
3. the agent **restates the exact action** before executing it.

Authorisation is per-batch and doesn't extend to the next batch. Building a PR is not merging a PR.
You can tighten this list in your prompt, for example by removing "ok" and "yes".

For real enforcement:

- **Limit what it can reach.** In Docker, the container is the boundary: a non-root user with all
  capabilities dropped. Natively, run it as a dedicated Unix user.
- **Limit what it holds.** Give it a narrow token per integration, never your personal passwords. An
  agent with no publishing token can't publish, whatever its prompt says.
- **Mount as little as possible**, and read only where you can.
- **Never mount the Docker socket or your home directory.** Either one removes the boundary.
- **Remember the network is open.** The container doesn't restrict outbound traffic, so anything the
  agent can read, it could send elsewhere.

Claude Code's plan terms and limits apply to your agent. Check that always-on use fits your plan, or
[use an API key](#use-an-api-key). A key is a credential like any other: give each agent its own, so
you can revoke one without stopping the rest.

---

## Troubleshooting

Start with `./semperwake check <name>`, and then `./semperwake logs <name>`.

| What you see | Cause | Fix |
|---|---|---|
| `waiting: fill in every placeholder` in the logs | The prompt still has placeholders | Finish the prompt. The agent starts by itself when you save it |
| `ALERT[login-expired]` | Claude is logged out, or the key is invalid or unapproved | Run `./semperwake login <name>`, or fix `ANTHROPIC_API_KEY`, then `./semperwake restart <name>` |
| `check` warns `ANTHROPIC_API_KEY does not start with sk-ant-` | Another kind of key was pasted | Copy an API key from console.anthropic.com, then restart |
| `ALERT[login-expired]` with `MODEL_CHAIN` set | Every profile in the chain is refused or out of credit. Each earlier `ALERT[model-switch]` says why | Fix one of them: `./semperwake model <name>` shows each profile's reason. After fixing a key in `.env`, run `./semperwake restart <name>` |
| `ALERT[model-switch]` | The model in use hit a limit or stopped working, and the agent moved to the next one in its chain | Nothing, unless the reason is one only you can fix, such as a refused key. It moves back once that profile works again |
| `ALERT[model-switch-limit]` | It switched models 4 times in an hour, so it stays where it is | Run `./semperwake model <name>` to see why. Usually one credential is failing. Fix it, or choose a profile by hand |
| `model <name> <profile>` says `can't be used: … is not set` | The profile's key isn't in `.env` | Run `./semperwake model <name> setup`, or add the key to `.env` |
| `ALERT[login-expired]` on a DeepSeek agent | The pane shows `401 Authentication Fails` for a bad key, or `402 Insufficient Balance` | Fix `DEEPSEEK_API_KEY` or top up at platform.deepseek.com, then `./semperwake restart <name>` |
| `ALERT[bypass-unaccepted]` | The permissions warning hasn't been accepted | Run `./semperwake attach <name>` and choose **Yes, I accept**. The watchdog re-arms it within about 2 minutes |
| `ALERT[usage-limit]` | Claude's usage limit is reached | Nothing. Senders get an automatic reply, messages wait in the queue, and the agent resumes after the reset time in the alert. To resume sooner, see the next row |
| `want to switch to another Claude account?` in chat, after `ALERT[usage-limit]` | The agent offers to switch account | Reply **yes**, open the link, sign in with another account, and reply with the code the page shows. Reply **no** to wait for the reset. A later **yes** still works until then |
| `ALERT[limit-menu]` | Claude's limit menu didn't close after the reset | Run `./semperwake attach <name>` and choose **Stop and wait for limit to reset** |
| `ALERT[api-errors]` | Requests keep failing after Claude's own retries | Usually an outage that passes. The watchdog keeps retrying, with longer waits each time. Check status.anthropic.com |
| `ALERT[context-full]` | The conversation outgrew the context, and `/compact` didn't help | The agent was restarted. Its memory files carry over, but messages that arrived during the restart are skipped |
| The agent is up but idle | The prompt didn't load | Run `AGENT=<name> docker compose exec agent <name>-bootstrap`, or restart it |
| Discord messages arrive empty | Message Content Intent is off | Enable it in the Discord developer portal |
| The agent replies to itself | `SELF_BOT_ID` is empty or wrong | Set it to the bot's user ID, then restart |
| The agent ignores you in a channel | The bot isn't in the channel, or it isn't listed | Invite the bot, and add the ID to `OWNER_CHANNELS` |
| A `.env` or `compose.yaml` change had no effect, or `ALERT[env-changed]` | The container still has the old settings | Run `./semperwake restart <name>`. Editing `agent.env` instead does nothing lasting: it's written from `.env` on every start |
| `merge conflict markers in …` from `up` or `restart` | The checkout is mid-merge | Resolve the conflict. The agent keeps running on its current image meanwhile |
| No alerts appear in chat | There's no provider, or no channel | With `CHAT_PROVIDER=none`, read `.run/state/notify.log` |
| `notify: delivery failed` | Slack or Discord refused the message | `grep UNDELIVERED agents/<name>/.run/state/notify.log` shows the message and the API's reply |
| The agent ignores `@` mentions of its Discord role | `SELF_BOT_ID` is empty or wrong | Set it to the bot's user ID, then restart |
| `Permission denied` on Linux | The container's user doesn't own `agents/` | Set `AGENT_UID=$(id -u)` in the root `.env`, then run `./semperwake restart <name>`, which rebuilds the image for it |
| The wrong agent responds to `docker compose` | `AGENT` wasn't set | Use `./semperwake`, or prefix commands with `AGENT=<name>` |
| An agent keeps restarting | It's crashing on start | Find the first error with `./semperwake logs <name>` |

---

## The failure modes

This is the part worth reading even if you never run the code. Every item cost real downtime, and
each one ships as code rather than as advice.

**A restarted session with no prompt is a bare `claude` that idles forever**, and every instrument
reports it healthy. `systemctl status` says active. `tmux has-session` says yes. The process list
looks perfect. It just sits there. Hence the auto-paste, and a watchdog that checks whether the loop
is *armed* rather than whether the process exists.

**A first-run screen can turn the auto-paste into a restart loop.** The bypass warning defaults to
`No, exit`, so the paste's Enter quits Claude, and a logged-out picker has no error text for a
watchdog to match. The pane is read before anything is typed, and screens that need a human raise an
alert.

**`loginctl enable-linger` is mandatory on a native install.** Without it every user unit dies the
moment you log out of SSH: the classic "it worked until I closed my laptop".

**Nudge debounce is load-bearing.** Claude queues keystrokes, so 5 events in 5 seconds becomes 5
queued turns and the agent burns its budget re-waking instead of working. One burst must produce
exactly one wake.

**`tmux send-keys "." Enter` as a single call races Claude's input buffering.** The `.` gets
swallowed and you're left with a bare Enter that does nothing at all.

**A process blocked on a file that never appears is indistinguishable from a healthy one.** The
nudger logs *before* it blocks for exactly this reason. A production agent silently lost its entire
wake path for about six weeks this way: the "waiting" state produced no output, so every check read
green.

**Reading the raw queue makes an agent conclude "all quiet" and miss the one message that mattered.**
A busy queue is mostly firehose. `signal-filter.py` is the only sanctioned read path. It tags, drops
the agent's own echoes, advances a cursor, and treats a truncated file as rotation rather than as an
empty queue.

**The frozen-pane threshold must exceed the agent's longest idle wake interval**, or your watchdog
cheerfully restarts a perfectly healthy sleeping agent every few minutes.

**A key in the environment isn't a key `claude` will use.** `claude` asks before it trusts an
`ANTHROPIC_API_KEY`, and the question defaults to `No`, so the paste's Enter would reject the key. The installer approves the key
you put in `.env`, and the watchdog treats the question as a screen only a human can answer.

**A new tmux session doesn't inherit its caller's environment** once a tmux server is running. A key
exported by the runner never reached `claude` whenever the agent's user already had tmux open, so
the pane reads the key from `agent.env` itself.

**An unpaid Claude plan looks like a healthy agent.** `claude` keeps running, but every turn fails
with `payment is past due`, and no login check matched that wording. Each model profile now lists
the text its provider shows when only a human can fix it, and the watchdog matches it.

**An expired login is a human-only fix.** The watchdog alerts instead of restarting, because
restarting can't fix credentials, and thrashing the unit buries the one message that explains the
silence.

More, including the measurement errors that make an agent *confidently wrong* about its own
infrastructure: **[docs/FAILURE-MODES.md](docs/FAILURE-MODES.md)**

---

## Repository layout

```
semperwake                     create, check and run agents with Docker
agents/README.md               the guide to building an agent
agents/example/                the profile that `new` copies
agents/<name>/                 your agents (gitignored)
compose.yaml, Dockerfile       the Docker install
docker/entrypoint.sh           starts and restarts the scripts in place of systemd
install.sh                     idempotent installer; generates the runtime scripts
prompts/BOOTSTRAP-PROMPT.txt   the agent's brain (template: you must edit it)
providers/                     model profiles: one file per way of running claude
.env.example                   model, chat and pacing options, documented
docs/ARCHITECTURE.md           the five parts, the producer contract, why each exists
docs/FAILURE-MODES.md          the full catalogue of what goes wrong
docs/PROMPT-GUIDE.md           how to write a bootstrap prompt that holds up
test/run-tests.sh              hermetic test suite: stubs every binary, touches nothing real
CLAUDE.md                      how to work on this repository, for AI coding agents
```

`install.sh` generates each agent's runtime files. In Docker it runs on every start and writes them
to `agents/<name>/`. Natively it writes them to `~/<agent>/`, plus these:

```
~/.local/bin/<agent>-{bootstrap,attach}
~/.config/systemd/user/<agent>-*.{service,timer}
```

The generated files in the working directory are:

```
agent.env                     single source of truth; every script sources it
scripts/claude.sh             what the pane runs: claude with only the active profile's credential
scripts/model.sh              which model profile claude runs on; switching and fallback
scripts/providers/            the shipped model profiles, replaced on every install
scripts/run.sh                tmux + claude + auto-bootstrap
scripts/nudger.sh             debounced wake on actionable events
scripts/watchdog.sh           liveness checks
scripts/notify.sh             provider-agnostic "send a message"
scripts/typing.sh             Discord "typing…" until the agent replies
scripts/claude-state.sh       can claude think? ok, usage limit, API error or full context
scripts/wake.sh               the "." wake, safe to send into claude's usage-limit menu
scripts/relogin.sh            account switch over chat at a usage limit
providers/                    your own model profiles for this agent, if any (never replaced)
scripts/signal-filter.py      firehose → tagged signal
scripts/<provider>-listener.mjs   installed only for Slack or Discord
```

---

## Tests

```bash
./test/run-tests.sh
```

The suite is hermetic. It stubs `tmux`, `systemctl`, `loginctl`, `claude`, `curl` and `docker`, runs
everything in a throwaway `HOME`, and asserts real behaviour:

- the no-chat, Slack and Discord tiers, and `.env` loading and precedence
- model credentials: reaching `agent.env`, API key approval, and what the launcher exports
- model profiles: that no profile's secret reaches `claude` under another, fallback, return home,
  hand-picked profiles, the hourly limit, and the switch note pasted exactly once
- `semperwake model`: `setup`'s questions, the menu, `chain`, and adding a new profile
- signal-filter tagging across mixed providers, and cursor semantics under rotation
- nudge debounce under burst, notify routing per provider, and the Discord typing indicator
- every watchdog path, including alert dedupe
- usage limits, API errors and a full context: held wakes, automatic replies, backoff and resume
- container supervision and the `semperwake` command

It never touches your systemd, your network or your real agent, and section 12 asserts that.

The suite needs GNU tools, so on macOS, run it inside the image:

```bash
docker build -t semperwake:local .
docker run --rm -v "$PWD":/src:ro --entrypoint bash semperwake:local \
  -c 'cp -r /src /tmp/repo && cd /tmp/repo && ./test/run-tests.sh'
```

---

## Uninstall

### Docker

```bash
./semperwake down alpha                 # stop the agent
docker volume rm semperwake-alpha_home  # delete its Claude login
rm -rf agents/alpha                     # delete its memory, prompt and tokens
docker rmi semperwake:local             # delete the image, once no agent uses it
```

Back up the agent's folder first if you might want it again.

### Native

```bash
systemctl --user disable --now semp-claude semp-nudger semp-listener semp-liveness.timer
rm -f ~/.config/systemd/user/semp-*.service ~/.config/systemd/user/semp-*.timer
rm -f ~/.local/bin/semp-bootstrap ~/.local/bin/semp-attach
systemctl --user daemon-reload
tmux kill-session -t semp 2>/dev/null || true
```

This stops the agent but deliberately keeps `$HOME/semp`, with its memory, prompt and state. Remove
that directory, its event and cursor files, and its state directory only after you've backed up
anything you need. Substitute your `AGENT` value for `semp` throughout.

---

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). The two most valuable PRs are **a new entry in
[docs/FAILURE-MODES.md](docs/FAILURE-MODES.md)**, describing a way an always-on agent silently died
on you and the mechanical check that would have caught it, and **a new chat provider**, which is one
listener and a row in the table above.

## License

MIT — see [LICENSE](LICENSE).
