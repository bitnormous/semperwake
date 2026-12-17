#!/bin/bash
# install.sh — stand up an always-on, self-healing autonomous Claude Code agent
# under systemd. No orchestration framework, no gateway, no second runtime: the
# ONLY agent process is `claude` itself, inside a detached tmux session that
# systemd supervises.
#
# Configure by copying .env.example to .env and editing it. This script sources
# .env automatically; anything already in your shell environment wins over it.
#
# Architecture (5 parts, each one replaceable):
#   1. <agent>-claude.service   systemd keeps a detached tmux session alive, running
#                               `claude --dangerously-skip-permissions`, and pastes the
#                               /loop bootstrap prompt into it ~25s after launch so a
#                               crash or reboot self-resumes with no human action.
#   2. BOOTSTRAP-PROMPT.txt     the agent's brain: identity, event-queue contract,
#                               safety gates, loop pacing, measurement discipline.
#   3. <agent>-nudger.service   tails the event queue and sends a literal "." + Enter
#                               into the tmux pane when an ACTIONABLE line lands.
#                               That is what makes the agent real-time, not a poller.
#   4. <agent>-liveness.timer   every 2 min: is the unit up, the session alive, the pane
#                               moving, the loop armed, the login valid? Heal, else alert.
#   5. <agent>-listener.service OPTIONAL chat producer (slack | discord) that appends
#                               NORMALIZED JSON lines to the event queue.
#
# Tier 1 (CHAT_PROVIDER=none): parts 1+2+4. Zero extra deps. The agent paces
#         itself with ScheduleWakeup. Start here.
# Tier 2 (slack|discord): all five. Real-time wake on inbound messages.
#
# Docker: the image sets SUPERVISOR=container, which skips everything systemd-only
# (linger, units) and leaves docker/entrypoint.sh to supervise the same scripts.
#
# Idempotent — safe to re-run. Run as the agent's OWN unix user, never root.
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ── load .env (shell environment takes precedence) ──────────────────────────
if [ -f "${ENV_FILE:-$SRC/.env}" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    [ "${line#*=}" = "$line" ] && continue          # skip lines with no '='
    k="${line%%=*}"; v="${line#*=}"
    k="$(printf '%s' "$k" | tr -d '[:space:]')"
    case "$k" in ''|*[!A-Za-z0-9_]*) continue ;; esac  # only sane var names
    v="${v%\"}"; v="${v#\"}"; v="${v%\'}"; v="${v#\'}"
    # shell env wins: only set if currently unset/empty
    [ -z "$(eval "printf '%s' \"\${$k:-}\"")" ] && export "$k=$v"
  done < "${ENV_FILE:-$SRC/.env}"
fi

# ─────────────────────────── CONFIG ───────────────────────────
AGENT="${AGENT:-semp}"
WORKSPACE="${WORKSPACE:-$HOME/$AGENT}"
SESSION="${SESSION:-$AGENT}"
STATE_DIR="${STATE_DIR:-/tmp/$AGENT-state}"
SUPERVISOR="${SUPERVISOR:-systemd}"                       # systemd | container
CHAT_PROVIDER="${CHAT_PROVIDER:-${EVENT_SOURCE:-none}}"   # none | slack | discord
IDLE_STALL_SECS="${IDLE_STALL_SECS:-2400}"
NUDGE_COOLDOWN_SECONDS="${NUDGE_COOLDOWN_SECONDS:-15}"
TYPING_MAX_SECS="${TYPING_MAX_SECS:-120}"
USAGE_LIMIT_RETRY_SECS="${USAGE_LIMIT_RETRY_SECS:-1800}"
API_ERROR_WAKE_SECS="${API_ERROR_WAKE_SECS:-300}"
API_ERROR_ALERT_AFTER="${API_ERROR_ALERT_AFTER:-3}"
OWNER_ID="${OWNER_ID:-${OWNER_SLACK_USER:-}}"
SELF_BOT_ID="${SELF_BOT_ID:-}"
OWNER_DM_CHANNEL="${OWNER_DM_CHANNEL:-}"
ALERT_CHANNEL="${ALERT_CHANNEL:-}"
OWNER_CHANNELS="${OWNER_CHANNELS:-}"
INCIDENT_CHANNELS="${INCIDENT_CHANNELS:-}"
NUDGE_PATTERN="${NUDGE_PATTERN:-}"
SLACK_APP_TOKEN="${SLACK_APP_TOKEN:-}"
SLACK_BOT_TOKEN="${SLACK_BOT_TOKEN:-}"
DISCORD_BOT_TOKEN="${DISCORD_BOT_TOKEN:-}"
# The model profiles this agent may use, best first. Blank = the one profile its
# credential picks, as before profiles existed. See providers/README.md.
MODEL_CHAIN="$(printf '%s' "${MODEL_CHAIN:-}" | tr -d '[:space:]')"
# ──────────────────────────────────────────────────────────────
# Every model credential and setting comes from the profiles in providers/, so a new
# profile needs no change here. A private profile in the workspace replaces a shipped
# one of the same name.

EVENT_JSONL="${EVENT_JSONL:-/tmp/${AGENT}-events.jsonl}"
CURSOR_FILE="${CURSOR_FILE:-/tmp/${AGENT}-cursor.txt}"
UN="$HOME/.config/systemd/user"
BIN="$HOME/.local/bin"

die() { echo "ERROR: $*" >&2; exit 1; }
say() { echo "==> $*"; }

[ "$(id -u)" -ne 0 ] || die "run as the agent's own user, not root"
command -v tmux      >/dev/null || die "tmux not installed (apt install tmux)"
command -v python3   >/dev/null || die "python3 required"
case "$SUPERVISOR" in
  systemd)
    command -v systemctl >/dev/null || die "systemd required (on macOS or without systemd, use Docker: see README)"
    systemctl --user show-environment >/dev/null 2>&1 \
      || die "no systemd --user bus. Log in properly (ssh/su -l), or: loginctl enable-linger $(whoami)"
    ;;
  container) ;;
  *) die "SUPERVISOR must be one of: systemd container (got '$SUPERVISOR')" ;;
esac

CLAUDE_BIN="${CLAUDE_BIN:-$(command -v claude 2>/dev/null || echo "$HOME/.local/bin/claude")}"
[ -x "$CLAUDE_BIN" ] || die "claude CLI not found. Install Claude Code: npm i -g @anthropic-ai/claude-code"

case "$CHAT_PROVIDER" in
  none) ;;
  slack)
    command -v node >/dev/null || die "CHAT_PROVIDER=slack needs node >= 18"
    [ -n "$SLACK_APP_TOKEN" ] || die "CHAT_PROVIDER=slack needs SLACK_APP_TOKEN (xapp-...)"
    [ -n "$SLACK_BOT_TOKEN" ] || die "CHAT_PROVIDER=slack needs SLACK_BOT_TOKEN (xoxb-...)"
    [ -n "$OWNER_ID" ]        || die "CHAT_PROVIDER=slack needs OWNER_ID (your U... member id)"
    ;;
  discord)
    command -v node >/dev/null || die "CHAT_PROVIDER=discord needs node >= 18"
    [ -n "$DISCORD_BOT_TOKEN" ] || die "CHAT_PROVIDER=discord needs DISCORD_BOT_TOKEN"
    [ -n "$OWNER_ID" ]          || die "CHAT_PROVIDER=discord needs OWNER_ID (your user id)"
    ;;
  *) die "CHAT_PROVIDER must be one of: none slack discord (got '$CHAT_PROVIDER')" ;;
esac

[ -n "$OWNER_ID" ] || [ "$CHAT_PROVIDER" = none ] || die "OWNER_ID is required"
if [ "$CHAT_PROVIDER" != none ] && [ -z "$SELF_BOT_ID" ]; then
  echo "    WARNING: SELF_BOT_ID is empty. The agent cannot recognise @-mentions of"
  echo "             itself, and cannot drop its own messages — which means it may"
  echo "             read its own output as new input. Set it in .env."
fi
# ── model profiles: each one's credentials and settings, then the chain that uses them
PROVIDERS="$SRC/providers"
[ -d "$PROVIDERS" ] || die "providers/ not found beside this installer"
PROFILE_VARS=""; PROFILE_NAMES=""
for f in "$PROVIDERS"/*.sh "$WORKSPACE"/providers/*.sh; do
  [ -f "$f" ] || continue
  p="$(basename "$f" .sh)"
  [[ "$p" =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "profile $f: name it with lowercase letters, digits and hyphens"
  # These are commands of model.sh and `semperwake model`, so a profile can't be one.
  case "$p" in show|auto|setup|chain|pick|file|secrets|active|dead|relogin|fail|home|help)
    die "profile $f: '$p' is a command name, so choose another" ;; esac
  # A subshell, so one profile's fields and functions never leak into the next.
  fields="$(LABEL="" ENDPOINT="" SECRETS="" SETTINGS=""
            source "$f" >/dev/null 2>&1 || exit 1
            [ -n "$LABEL" ] && [ -n "$ENDPOINT" ] && declare -F env_for_claude >/dev/null || exit 1
            printf '%s\n%s\n' "$SECRETS" "$SETTINGS")" \
    || die "profile $f is broken: it needs LABEL, ENDPOINT and an env_for_claude function"
  for v in $(printf '%s\n' "$fields" | sed -n 1p); do
    [[ "$v" =~ ^[A-Z_][A-Z0-9_]*$ ]] || die "profile $f: '$v' in SECRETS is not a variable name"
    # Whitespace stripped: a pasted key often carries some, and agent.env is sourced
    # unquoted, so one space would break every script that reads it.
    printf -v "$v" '%s' "$(printf '%s' "${!v:-}" | tr -d '[:space:]')"
    PROFILE_VARS="$PROFILE_VARS $v"
  done
  for s in $(printf '%s\n' "$fields" | sed -n 2p); do
    v="${s%%=*}"
    [[ "$v" =~ ^[A-Z_][A-Z0-9_]*$ ]] && [ "$v" != "$s" ] || die "profile $f: '$s' in SETTINGS is not NAME=default"
    [ -n "${!v:-}" ] || printf -v "$v" '%s' "${s#*=}"
    printf -v "$v" '%s' "$(printf '%s' "${!v}" | tr -d '[:space:]')"
    PROFILE_VARS="$PROFILE_VARS $v"
  done
  PROFILE_NAMES="$PROFILE_NAMES $p"
done
for p in $(printf '%s' "$MODEL_CHAIN" | tr ',' ' '); do
  case " $PROFILE_NAMES " in
    *" $p "*) ;;
    *) die "MODEL_CHAIN names '$p', but there is no providers/$p.sh. Profiles:$PROFILE_NAMES" ;;
  esac
done
if [ -n "$MODEL_CHAIN" ]; then
  say "models: $(printf '%s' "$MODEL_CHAIN" | sed 's/,/, /g') (the first is home)"
elif [ -n "${DEEPSEEK_API_KEY:-}" ]; then
  say "model: DeepSeek (${DEEPSEEK_MODEL:-})"
  [ -z "${ANTHROPIC_API_KEY:-}${CLAUDE_CODE_OAUTH_TOKEN:-}" ] \
    || echo "    NOTE: DEEPSEEK_API_KEY is set, so the Anthropic credential is not used."
fi

mkdir -p "$WORKSPACE"/{scripts,memory,config} "$UN" "$BIN" "$STATE_DIR"

# ── 0. linger: user units must survive logout, or the agent dies when you ssh out
if [ "$SUPERVISOR" = systemd ]; then
  say "enabling linger for $(whoami)"
  loginctl enable-linger "$(whoami)" 2>/dev/null \
    || echo "    (could not self-enable; ask an admin for: loginctl enable-linger $(whoami))"
fi

# ── 1. the agent's env file — every script and unit sources this one file
say "writing $WORKSPACE/agent.env"
( umask 077; { cat <<EOF
# Written by install.sh from .env every time it runs, so an edit here is lost at the
# next start. Change .env instead, then apply it:
# ./semperwake restart $AGENT in Docker, or ./install.sh natively.
AGENT=$AGENT
SESSION=$SESSION
WORKSPACE=$WORKSPACE
STATE_DIR=$STATE_DIR
SUPERVISOR=$SUPERVISOR
CLAUDE_BIN=$CLAUDE_BIN
CLAUDE_UNIT=$AGENT-claude.service
EVENT_JSONL=$EVENT_JSONL
CURSOR_FILE=$CURSOR_FILE
BOOTSTRAP_FILE=$WORKSPACE/BOOTSTRAP-PROMPT.txt
BOOTSTRAP_CMD=$BIN/$AGENT-bootstrap
IDLE_STALL_SECS=$IDLE_STALL_SECS
NUDGE_COOLDOWN_SECONDS=$NUDGE_COOLDOWN_SECONDS
NUDGE_PATTERN=$NUDGE_PATTERN
TYPING_MAX_SECS=$TYPING_MAX_SECS
USAGE_LIMIT_RETRY_SECS=$USAGE_LIMIT_RETRY_SECS
API_ERROR_WAKE_SECS=$API_ERROR_WAKE_SECS
API_ERROR_ALERT_AFTER=$API_ERROR_ALERT_AFTER
CHAT_PROVIDER=$CHAT_PROVIDER
OWNER_ID=$OWNER_ID
SELF_BOT_ID=$SELF_BOT_ID
OWNER_DM_CHANNEL=$OWNER_DM_CHANNEL
ALERT_CHANNEL=$ALERT_CHANNEL
OWNER_CHANNELS=$OWNER_CHANNELS
INCIDENT_CHANNELS=$INCIDENT_CHANNELS
SLACK_APP_TOKEN=$SLACK_APP_TOKEN
SLACK_BOT_TOKEN=$SLACK_BOT_TOKEN
DISCORD_BOT_TOKEN=$DISCORD_BOT_TOKEN
MODEL_CHAIN=$MODEL_CHAIN
EOF
  # Every profile's credentials and settings, blank ones too, so a script can tell
  # "not set" from "not read".
  for v in $(printf '%s\n' $PROFILE_VARS | sort -u); do printf '%s=%s\n' "$v" "${!v}"; done
} > "$WORKSPACE/agent.env"
)
chmod 600 "$WORKSPACE/agent.env"

# ── 2. bootstrap prompt: install the template once, never clobber local edits
TEMPLATE=""
for c in "$SRC/prompts/BOOTSTRAP-PROMPT.txt" "$SRC/BOOTSTRAP-PROMPT.txt"; do
  [ -f "$c" ] && { TEMPLATE="$c"; break; }
done
if [ -f "$WORKSPACE/BOOTSTRAP-PROMPT.txt" ]; then
  say "BOOTSTRAP-PROMPT.txt already present — leaving your edits alone"
elif [ -n "$TEMPLATE" ]; then
  say "installing BOOTSTRAP-PROMPT.txt template (EDIT IT — the placeholders are not optional)"
  sed -e "s|<AGENT_NAME>|$AGENT|g" -e "s|<WORKSPACE>|$WORKSPACE|g" \
      -e "s|<EVENT_JSONL>|$EVENT_JSONL|g" -e "s|<CURSOR_FILE>|$CURSOR_FILE|g" \
      -e "s|<SESSION>|$SESSION|g" \
      "$TEMPLATE" > "$WORKSPACE/BOOTSTRAP-PROMPT.txt"
else
  die "BOOTSTRAP-PROMPT.txt not found in $SRC/prompts/ or beside this installer"
fi
[ -f "$WORKSPACE/MEMORY.md" ]    || printf '# MEMORY.md — %s long-term memory\n\n## Identity\n\n## Owner\n\n## Infra\n\n## Laws\n' "$AGENT" > "$WORKSPACE/MEMORY.md"
[ -f "$WORKSPACE/INSTINCTS.md" ] || printf '# INSTINCTS.md — %s reflexes (IF -> THEN, fire without thinking)\n' "$AGENT" > "$WORKSPACE/INSTINCTS.md"
[ -f "$WORKSPACE/HEARTBEAT.md" ] || printf '# HEARTBEAT.md — what %s checks on every wake\n' "$AGENT" > "$WORKSPACE/HEARTBEAT.md"
[ -f "$EVENT_JSONL" ] || : > "$EVENT_JSONL"
[ -f "$CURSOR_FILE" ] || wc -c < "$EVENT_JSONL" > "$CURSOR_FILE"

# ── 3. pre-trust the working directory so claude boots straight to the REPL.
# Without this the first launch blocks on the folder-trust dialog and the agent
# never reaches its prompt — it just sits there looking alive.
#
# An ANTHROPIC_API_KEY is approved here too. claude asks before using a key from
# the environment, and the paste's Enter would answer for the human. Putting the key
# in .env is the owner's answer. claude records keys by their last 20 characters.
say "pre-trusting $WORKSPACE in ~/.claude.json"
[ -f "$HOME/.claude.json" ] || echo '{}' > "$HOME/.claude.json"
WORKSPACE="$WORKSPACE" ANTHROPIC_API_KEY="${ANTHROPIC_API_KEY:-}" python3 - <<'PYEOF'
import json, os
p = os.path.expanduser('~/.claude.json')
try:
    d = json.load(open(p))
except Exception:
    d = {}
d.setdefault('projects', {}).setdefault(os.environ['WORKSPACE'], {})['hasTrustDialogAccepted'] = True
key = os.environ.get('ANTHROPIC_API_KEY', '').strip()[-20:]
if key:
    r = d.setdefault('customApiKeyResponses', {})
    r['approved'] = [k for k in r.get('approved', []) if k != key] + [key]
    r['rejected'] = [k for k in r.get('rejected', []) if k != key]
json.dump(d, open(p, 'w'), indent=2)
PYEOF

# ── 4. runner: tmux + claude, auto-bootstrap, block until the session dies
# The shipped profiles are replaced on every run, so one removed from the repository
# goes too. A private profile stays in $WORKSPACE/providers, which is the owner's.
say "installing model profiles:$PROFILE_NAMES"
rm -rf "$WORKSPACE/scripts/providers"
mkdir -p "$WORKSPACE/scripts/providers"
cp "$PROVIDERS"/*.sh "$WORKSPACE/scripts/providers/"

say "writing scripts/claude.sh"
cat > "$WORKSPACE/scripts/claude.sh" <<'SCRIPT'
#!/bin/bash
# What the tmux pane runs: claude, on the model profile model.sh picks.
#
# It reads the credentials here rather than inheriting them from run.sh because a new
# tmux session takes its environment from the tmux server. When this user already
# has a server running, run.sh's environment never reaches claude.
#
# claude starts from a clean environment. Every profile's secrets, and claude's own
# credential and endpoint variables, are withheld first, and then the chosen profile
# exports only its own. In Docker the container's environment holds every key in
# .env, so without this a key could reach another company's server. Natively only the
# profile's variables are exported, so the bot tokens stay out of every tool claude
# runs. (In Docker, entrypoint.sh has already exported all of agent.env.)
set -euo pipefail
source "${1:?usage: claude.sh <agent.env>}"
MODEL="$WORKSPACE/scripts/model.sh"
M="${STATE_DIR:-/tmp/$AGENT-state}/model"; mkdir -p "$M"

profile="$(AGENT_ENV="$1" "$MODEL" pick)"
file="$(AGENT_ENV="$1" "$MODEL" file "$profile")"
# export -n keeps the value, which the profile may need, but no longer passes it on.
for v in $(AGENT_ENV="$1" "$MODEL" secrets); do export -n "$v"; done
source "$file"
env_for_claude
echo "$profile" > "$M/active"
cd "$WORKSPACE"

# After a model switch, model.sh asks for the conversation to be continued when the
# new profile talks to the same endpoint. With nothing to continue, claude --continue
# prints "No conversation found to continue" and exits 1 at once. Restarting on that
# would loop forever, so a quick failure starts a new conversation instead.
if [ "$(head -n 1 "$M/switch" 2>/dev/null)" = continue ]; then
    started="$(date +%s)"
    "$CLAUDE_BIN" --dangerously-skip-permissions --continue && exit 0
    rc=$?
    [ "$(($(date +%s) - started))" -lt 30 ] || exit "$rc"
    echo "claude.sh: nothing to continue; starting a new conversation"
fi
exec "$CLAUDE_BIN" --dangerously-skip-permissions
SCRIPT

say "writing scripts/run.sh"
cat > "$WORKSPACE/scripts/run.sh" <<'SCRIPT'
#!/bin/bash
# Boots the detached tmux session running claude, pastes the /loop bootstrap
# prompt ~25s later, then blocks until the session ends so systemd's
# Restart=always treats a dead claude as a dead unit and brings it back.
#
# Why --dangerously-skip-permissions: no human is present to approve tool-call
# prompts. Safety is enforced INSIDE the bootstrap prompt instead (owner-only
# authorisation + an explicit confirmation word for every write action).
set -euo pipefail
source "${AGENT_ENV:?AGENT_ENV not set}"
log() { echo "$(date -u +%FT%TZ) [$AGENT-run] $*"; }

[ -x "$CLAUDE_BIN" ] || { log "FATAL: claude not executable at $CLAUDE_BIN"; exit 1; }

if tmux has-session -t "$SESSION" 2>/dev/null; then
    log "killing stale tmux session for a clean start"
    tmux kill-session -t "$SESSION" || true
fi

log "starting detached tmux '$SESSION' -> claude --dangerously-skip-permissions"
tmux new-session -d -s "$SESSION" -x 220 -y 60 \
    "exec '$WORKSPACE/scripts/claude.sh' '$AGENT_ENV'"

# Auto-load the prompt so a crash or reboot self-resumes the loop unattended.
# 25s because claude renders a splash, checks for updates and loads project
# context first; paste into that window and the prompt lands mangled.
# Skipped if a human is attached, so we never clobber their typing, and if claude
# is holding on a screen only a human can answer: the paste's Enter would take the
# default, which on the bypass-permissions warning is "No, exit" — a restart loop
# that never reaches the prompt. The watchdog alerts, then re-arms once it clears.
#
# After a model switch, model.sh leaves a note in model/switch. The prompt's first
# steps skip the queue backlog, which would drop every message that arrived during
# the switch, so the note goes on the end of the prompt and tells the agent not to.
# It is used once, whether or not it could be pasted.
#
# It acts only for the session started here. A model switch can end that session and
# start the next one inside the delay, and the next one has its own note and paste.
M="${STATE_DIR:-/tmp/$AGENT-state}/model"
SID="$(tmux display-message -p -t "$SESSION" '#{session_id}' 2>/dev/null || true)"
(
    sleep "${BOOTSTRAP_DELAY_SECS:-25}"
    if [ -z "$SID" ] || [ "$(tmux display-message -p -t "$SESSION" '#{session_id}' 2>/dev/null)" != "$SID" ]; then
        log "session $SID has ended; its prompt is not pasted"
        exit 0
    fi
    if [ -n "$(tmux list-clients -t "$SESSION" 2>/dev/null)" ]; then
        log "human attached — skipping auto-bootstrap (run $AGENT-bootstrap by hand)"
    elif tmux capture-pane -p -t "$SESSION" 2>/dev/null \
            | grep -qiE 'select login method|paste code here|yes, i accept|custom api key'; then
        log "claude is waiting on a human — skipping auto-bootstrap"
    elif tmux has-session -t "$SESSION" 2>/dev/null && [ -f "$BOOTSTRAP_FILE" ]; then
        boot="$BOOTSTRAP_FILE"; note=""
        if [ -f "$M/switch" ]; then
            { cat "$BOOTSTRAP_FILE"; echo; tail -n +2 "$M/switch"; } > "$M/boot.txt" \
              && boot="$M/boot.txt" && note=", with the model-switch note"
        fi
        tmux load-buffer  -t "$SESSION" -b "$AGENT-boot" "$boot"
        rm -f "$M/switch" "$M/boot.txt"     # in tmux's buffer now
        tmux paste-buffer -t "$SESSION" -b "$AGENT-boot"
        sleep 1
        tmux send-keys    -t "$SESSION" Enter
        tmux delete-buffer -b "$AGENT-boot" 2>/dev/null || true
        log "auto-bootstrap: loop prompt loaded$note"
    fi
    rm -f "$M/switch" "$M/boot.txt"
) &

log "session live; waiting for it to terminate"
while tmux has-session -t "$SESSION" 2>/dev/null; do sleep 30; done
log "session ended; exiting so systemd restarts us"
SCRIPT

# ── 5. notify: one provider-agnostic way to send a message
say "writing scripts/notify.sh"
cat > "$WORKSPACE/scripts/notify.sh" <<'SCRIPT'
#!/bin/bash
# notify.sh <text> [channel] — post a message via the configured chat provider.
# Used by the watchdog, and available to the agent itself. Keeping this in one
# place is why nothing else in the system needs to know which provider you use.
set -uo pipefail
source "${AGENT_ENV:?AGENT_ENV not set}"
TEXT="${1:?usage: notify.sh <text> [channel]}"
CHAN="${2:-${ALERT_CHANNEL:-$OWNER_DM_CHANNEL}}"
STATE="${STATE_DIR:-/tmp/$AGENT-state}"; mkdir -p "$STATE"
json_str() { printf '%s' "$1" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))'; }
# A silent failure here reads as "the owner was told", so a post only counts when
# the API's reply says so. curl's exit status can't show that: Discord refuses
# with a 4xx body, and Slack refuses with HTTP 200 and "ok":false.
confirmed() { # confirmed <response> <key that must be truthy>
  printf '%s' "$1" | python3 -c '
import json,sys
sys.exit(0 if json.load(sys.stdin).get(sys.argv[1]) else 1)' "$2" 2>/dev/null
}
# The message may be an alert the owner still needs, so keep it on disk.
undelivered() { # undelivered <response>
  echo "$(date -u +%FT%TZ) [notify:$AGENT] UNDELIVERED: $TEXT | response: ${1:-none}" >> "$STATE/notify.log"
  echo "notify: delivery failed: ${1:-no response}" >&2
  exit 1
}

case "${CHAT_PROVIDER:-none}" in
  slack)
    if [ -z "$CHAN" ]; then   # resolve + cache the owner DM channel
      if [ -f "$STATE/dm-channel" ]; then CHAN="$(cat "$STATE/dm-channel")"
      else
        CHAN="$(curl -s --max-time 12 -H "Authorization: Bearer $SLACK_BOT_TOKEN" \
          -H 'Content-type: application/json' -d "{\"users\":\"$OWNER_ID\"}" \
          https://slack.com/api/conversations.open \
          | python3 -c 'import json,sys; print(json.load(sys.stdin).get("channel",{}).get("id",""))' 2>/dev/null)"
        [ -n "$CHAN" ] && echo "$CHAN" > "$STATE/dm-channel"
      fi
    fi
    [ -n "$CHAN" ] || { echo "notify: no slack channel resolved" >&2; exit 1; }
    RESP="$(curl -s --max-time 12 -H "Authorization: Bearer $SLACK_BOT_TOKEN" \
         -H 'Content-type: application/json; charset=utf-8' \
         -d "{\"channel\":\"$CHAN\",\"text\":$(json_str "$TEXT")}" \
         https://slack.com/api/chat.postMessage)"
    confirmed "$RESP" ok || undelivered "$RESP"
    ;;
  discord)
    if [ -z "$CHAN" ]; then
      if [ -f "$STATE/dm-channel" ]; then CHAN="$(cat "$STATE/dm-channel")"
      else
        CHAN="$(curl -s --max-time 12 -H "Authorization: Bot $DISCORD_BOT_TOKEN" \
          -H 'Content-Type: application/json' -d "{\"recipient_id\":\"$OWNER_ID\"}" \
          https://discord.com/api/v10/users/@me/channels \
          | python3 -c 'import json,sys; print(json.load(sys.stdin).get("id",""))' 2>/dev/null)"
        [ -n "$CHAN" ] && echo "$CHAN" > "$STATE/dm-channel"
      fi
    fi
    [ -n "$CHAN" ] || { echo "notify: no discord channel resolved" >&2; exit 1; }
    RESP="$(curl -s --max-time 12 -H "Authorization: Bot $DISCORD_BOT_TOKEN" \
         -H 'Content-Type: application/json' \
         -d "{\"content\":$(json_str "$TEXT")}" \
         "https://discord.com/api/v10/channels/$CHAN/messages")"
    confirmed "$RESP" id || undelivered "$RESP"
    # A delivered reply ends the wait, or typing.sh would show "typing…" again.
    rm -f "$STATE"/typing/*
    ;;
  *)
    # Tier 1: no chat provider. Log it so the alert is at least recoverable.
    echo "$(date -u +%FT%TZ) [notify:$AGENT] $TEXT" >> "$STATE/notify.log"
    ;;
esac
SCRIPT

say "writing scripts/typing.sh"
cat > "$WORKSPACE/scripts/typing.sh" <<'SCRIPT'
#!/bin/bash
# typing.sh <channel> — show "typing…" in a Discord channel while the agent works.
# The nudger starts this, and a delivered notify.sh message ends it by removing the
# marker. TYPING_MAX_SECS bounds it, because the agent may decide not to answer.
#
# Purely cosmetic, so nothing waits for it and its curl result is ignored: a failure
# here must never get in the way of the real reply.
set -uo pipefail
source "${AGENT_ENV:?AGENT_ENV not set}"
CHAN="${1:?usage: typing.sh <channel>}"
[ "${CHAT_PROVIDER:-none}" = discord ] || exit 0
[ "${TYPING_MAX_SECS:-120}" -gt 0 ] || exit 0
DIR="${STATE_DIR:-/tmp/$AGENT-state}/typing"; mkdir -p "$DIR"
MARK="$DIR/$CHAN"
# Written before taking the lock, so a follow-up message extends a running loop.
echo "$(($(date +%s) + TYPING_MAX_SECS))" > "$MARK"
# Hidden, so that notify.sh's glob removes the marker and leaves this alone.
LOCK="$DIR/.$CHAN.lock"
mkdir "$LOCK" 2>/dev/null || exit 0
trap 'rm -rf "$LOCK"' EXIT
while [ "$(date +%s)" -lt "$(cat "$MARK" 2>/dev/null || echo 0)" ]; do
    curl -s -o /dev/null --max-time 5 -X POST -d '' \
         -H "Authorization: Bot $DISCORD_BOT_TOKEN" \
         "https://discord.com/api/v10/channels/$CHAN/typing"
    # Discord documents the indicator as lasting about 10s, so renew it inside that.
    sleep "${TYPING_EVERY_SECS:-8}"
done
rm -f "$MARK"
SCRIPT

# ── 5b. claude's own state: can it think right now? Shared by the nudger and watchdog
say "writing scripts/claude-state.sh"
cat > "$WORKSPACE/scripts/claude-state.sh" <<'SCRIPT'
#!/bin/bash
# claude-state.sh — can claude think right now? Prints one tab-separated line:
#
#   <state>  <reset epoch or 0>  <detail or ->  <signatures or ->
#
#   ok            nothing below
#   limited       a usage limit. Detail is the reset time as claude printed it
#   context-full  the conversation no longer fits. Detail is claude's message
#   api-error     a request failed after claude's own retries. Detail is the message
#
# The nudger asks before it presses keys and the watchdog asks on every pass, so both
# judge the pane the same way. Only the last lines count, and only lines that start
# with one of claude's own messages: the agent's prose can mention "usage limit
# reached" too. A line the watchdog has acted on is listed in claude/handled and
# skipped, because an old limit message stays on screen after the limit lifts, and
# acting on it again would pause an agent that is working. For the same reason a
# message counts only until claude answers again ("● ") or a /login succeeds: after
# relogin.sh switches account, the limit line stays on screen until the reset. And
# only after the last model-switch note: claude --continue draws the old conversation
# again, with the failure that caused the switch.
set -uo pipefail
source "${AGENT_ENV:?AGENT_ENV not set}"
DIR="${STATE_DIR:-/tmp/$AGENT-state}/claude"; mkdir -p "$DIR"
# The whole history, not the screen: a line's signature counts the identical lines
# before it, so a second "resets 3pm" after a wake is a new event, not the old one.
tmux capture-pane -p -S - -t "$SESSION" 2>/dev/null \
  | python3 -c '
import hashlib, os, re, sys, time
from datetime import datetime, timedelta
state_dir, retry = sys.argv[1], int(sys.argv[2])
now = int(time.time())

# Wording from Claude Code 2.1. It is not a stable interface: if claude changes it,
# these stop matching and the agent falls back to the frozen-pane check.
# "You.ve hit your weekly limit" is the weekly form, seen on a real pane.
LIMIT = re.compile(r"^[^A-Za-z]*(you.ve hit your (\w+ ){0,3}limit|usage limit reached|claude (ai )?usage limit reached"
                   r"|your limit will reset|you.re out of (usage credits|extra usage)"
                   r"|stop and wait for limit to reset)", re.I)
ERROR = re.compile(r"^[^A-Za-z]*(api error|prompt is too long|conversation too long|request timed out"
                   r"|repeated 529|server is temporarily limiting requests|connection error)", re.I)
FULL  = re.compile(r"prompt is too long|conversation too long", re.I)
CLEAR = re.compile(r"^● |login successful|MODEL SWITCH \(", re.I)

lines = sys.stdin.buffer.read().decode("utf-8", "replace").splitlines()
seen, sigs = {}, []
for l in lines:
    t = l.strip()
    seen[t] = seen.get(t, 0) + 1
    sigs.append(hashlib.md5(("%s|%d" % (t, seen[t])).encode()).hexdigest()[:16])
try:
    handled = set(open(os.path.join(state_dir, "handled")).read().split())
except OSError:
    handled = set()
def failed(l):
    return LIMIT.search(l) or ERROR.search(l)
tail = [i for i, l in enumerate(lines) if l.strip()][-20:]
over = max([i for i, l in enumerate(lines) if CLEAR.search(l) and not failed(l)] or [-1])
hits = [i for i in tail if i > over and sigs[i] not in handled and failed(lines[i])]

def out(state, until=0, detail="-", keys="-"):
    detail = re.sub(r"\s+", " ", detail).strip()[:200] or "-"
    sys.stdout.buffer.write(("%s\t%d\t%s\t%s\n" % (state, until, detail, keys)).encode())
    sys.exit(0)

if not hits:
    out("ok")
keys = ",".join(sigs[i] for i in hits)
last = lines[hits[-1]]
limits = [lines[i] for i in hits if LIMIT.search(lines[i])]
if not limits:
    out("context-full" if FULL.search(last) else "api-error", 0, re.sub(r"^[^A-Za-z]*", "", last), keys)

MONTHS = "jan feb mar apr may jun jul aug sep oct nov dec".split()
WHEN = re.compile(r"(?:resets?|automatically)\s+(?:at\s+)?((?:([A-Z][a-z]{2})\s+(\d{1,2})(?:,\s*(\d{4}))?,?\s+(?:at\s+)?)?"
                  r"(\d{1,2})(?::(\d{2}))?\s*([ap]m)(?:\s*\(([^)]+)\))?)", re.I)

def reset_at(text):
    """The reset as an epoch, or None. Claude prints local time, with a zone name in brackets when
    it knows one, and adds the date when the reset is more than a day away."""
    m = re.search(r"\|(\d{10})\b", text)   # older clients: "Claude AI usage limit reached|<epoch>"
    if m:
        return int(m.group(1)), ""
    m = WHEN.search(text)
    if not m:
        return None
    label, mon, day, year, hour, minute, ampm, zone = m.groups()
    tz = None
    if zone:
        try:
            from zoneinfo import ZoneInfo
            tz = ZoneInfo(zone)
        except Exception:
            tz = None
    current = datetime.now(tz) if tz else datetime.now().astimezone()
    h = int(hour) % 12 + (12 if ampm.lower() == "pm" else 0)
    try:
        if mon:
            when = current.replace(year=int(year or current.year), month=MONTHS.index(mon.lower()[:3]) + 1,
                                   day=int(day), hour=h, minute=int(minute or 0), second=0, microsecond=0)
            if not year and when < current - timedelta(days=1):
                when = when.replace(year=when.year + 1)
        else:
            when = current.replace(hour=h, minute=int(minute or 0), second=0, microsecond=0)
            # A time with no date is today or tomorrow. One that passed in the last few hours is
            # an old message for a limit that has already lifted, not one a day away.
            if when < current - timedelta(hours=6):
                when += timedelta(days=1)
    except ValueError:
        return None
    return int(when.timestamp()) + 60, label   # a minute late beats a wake into the limit

found = None
for l in reversed(limits):
    found = reset_at(l)
    if found:
        break
if found:
    out("limited", found[0], found[1], keys)
# No time to read, so retry later. The first sighting fixes the retry time, or every
# pass would push it back.
memo = os.path.join(state_dir, "limit-until")
try:
    k, until = open(memo).read().split()
    if k == keys:
        out("limited", int(until), "-", keys)
except (OSError, ValueError):
    pass
with open(memo + ".tmp", "w") as f:
    f.write("%s %d\n" % (keys, now + retry))
os.replace(memo + ".tmp", memo)
out("limited", now + retry, "-", keys)
' "$DIR" "${USAGE_LIMIT_RETRY_SECS:-1800}"
SCRIPT

say "writing scripts/wake.sh"
cat > "$WORKSPACE/scripts/wake.sh" <<'SCRIPT'
#!/bin/bash
# wake.sh — send the "." wake signal into claude's pane. Exit 1 if it can't.
#
# claude can be showing its usage-limit menu. Enter there picks the highlighted
# option, and the options include "Add funds to continue" and "Upgrade your plan",
# so the menu is closed with Escape first, and nothing is typed if it stays open.
set -uo pipefail
source "${AGENT_ENV:?AGENT_ENV not set}"
MENU='stop and wait for limit to reset'
# Blank lines dropped first: the capture is the whole screen, so on a pane that isn't
# full the last rows are empty and a plain tail would never see the menu.
menu_open() {
    tmux capture-pane -p -t "$SESSION" 2>/dev/null | grep -v '^[[:space:]]*$' | tail -n 30 | grep -qi "$MENU"
}

tmux has-session -t "$SESSION" 2>/dev/null || exit 1
if menu_open; then
    tmux send-keys -t "$SESSION" Escape
    sleep 1
    if menu_open; then
        echo "wake: claude's usage-limit menu is still open; not pressing Enter" >&2
        exit 1
    fi
fi
# Two calls, not one: `send-keys "." Enter` races Claude's input buffering
# and the "." can be swallowed, leaving a bare Enter that does nothing.
tmux send-keys -t "$SESSION" "."
sleep 0.1
tmux send-keys -t "$SESSION" Enter
SCRIPT

# ── 6. nudger: this is what makes the agent real-time rather than a poller
say "writing scripts/nudger.sh"
cat > "$WORKSPACE/scripts/nudger.sh" <<'SCRIPT'
#!/bin/bash
# Tails the event queue and wakes the session with a literal "." + Enter when an
# ACTIONABLE line lands. The "." is a wake signal, not a message — the bootstrap
# prompt tells the agent to drain its queue on every ".".
#
# Provider-agnostic: it matches on the NORMALIZED envelope fields that every
# listener writes, so it works for slack, discord, or anything you add.
#
# DEBOUNCE IS LOAD-BEARING. Claude queues keystrokes: a burst of 5 events in 5
# seconds becomes 5 queued turns, and the agent spends its budget re-waking
# instead of working. One burst must produce exactly ONE wake.
set -uo pipefail
source "${AGENT_ENV:?AGENT_ENV not set}"
STATE="${STATE_DIR:-/tmp/$AGENT-state}/nudger"; mkdir -p "$STATE"
LAST="$STATE/last-nudge"
DEGRADED="${STATE_DIR:-/tmp/$AGENT-state}/claude/degraded"   # written by the watchdog
log() { echo "$(date -u +%FT%TZ) [$AGENT-nudger] $*"; }
# State survives a restart. A lock left by a killed typing.sh would otherwise block
# that channel for good, and clearing the markers stops any loop still running.
rm -rf "${STATE_DIR:-/tmp/$AGENT-state}/typing"

# Build the actionable pattern from the normalized envelope.
PAT='"mentions_self":true'
[ -n "${OWNER_ID:-}" ] && PAT="$PAT|\"user\":\"$OWNER_ID\""
for c in $(printf '%s' "${INCIDENT_CHANNELS:-}" | tr ',' ' '); do
    [ -n "$c" ] && PAT="$PAT|\"channel\":\"$c\""
done
PAT="$PAT|\"kind\":\"job\"|\"kind\":\"signal\""
[ -n "${NUDGE_PATTERN:-}" ] && PAT="$PAT|$NUDGE_PATTERN"

nudge() { # nudge <why>
    local now last
    now="$(date +%s)"; last="$(cat "$LAST" 2>/dev/null || echo 0)"
    if [ "$((now - last))" -lt "$NUDGE_COOLDOWN_SECONDS" ]; then
        log "debounced ($NUDGE_COOLDOWN_SECONDS s window): $1"; return
    fi
    tmux has-session -t "$SESSION" 2>/dev/null || { log "no session — cannot nudge"; return; }
    echo "$now" > "$LAST"
    if AGENT_ENV="$AGENT_ENV" "$WORKSPACE/scripts/wake.sh"; then log "nudged: $1"
    else log "could not wake claude: $1"; fi
}

# The channel of a message someone is waiting on a reply to, or nothing. Only what
# signal-filter.py tags [OWNER-DM], [OWNER-CHAN] or [MENTION], which the agent is
# expected to answer: an [INCIDENT] or [JOB] often ends in silence, and "typing…" or an
# automatic reply would promise one. The id becomes a file name and part of a URL, so
# only the provider's own id format passes.
reply_channel() { # reply_channel <event line>
    printf '%s' "$1" | python3 -c '
import json,re,sys
provider,owner,me,chans=sys.argv[1:]
e=json.load(sys.stdin)
ch=str(e.get("channel") or "")
ids={"discord":r"[0-9]+","slack":r"[A-Z0-9]+"}
if e.get("provider")!=provider or provider not in ids or not re.fullmatch(ids[provider],ch): sys.exit()
if e.get("kind")!="message" or e.get("is_bot") or (me and e.get("user")==me): sys.exit()
mine=owner and e.get("user")==owner
if (mine and (e.get("channel_type")=="dm" or ch in chans.split(","))) or e.get("mentions_self"):
    print(ch)' "${CHAT_PROVIDER:-none}" "${OWNER_ID:-}" "${SELF_BOT_ID:-}" "${OWNER_CHANNELS:-}" 2>/dev/null
}

# Tell the sender why no answer is coming yet. Once per channel per episode, so a
# conversation during a four-hour limit gets one notice, not one per message.
auto_reply() { # auto_reply <event line> <text> <episode>
    local chan f
    chan="$(reply_channel "$1")"
    [ -n "$chan" ] || return 0
    f="$STATE/replied-$chan"
    [ "$(cat "$f" 2>/dev/null)" = "$3" ] && return 0
    echo "$3" > "$f"
    AGENT_ENV="$AGENT_ENV" "$WORKSPACE/scripts/notify.sh" "$2" "$chan" >/dev/null 2>&1 &
    log "auto-replied in $chan ($3)"
}

# True when claude can't think and the event must wait. At a usage limit a wake
# would only type into claude's limit menu, so the event stays in the queue and the
# watchdog wakes the agent after the reset. When requests keep failing, the wake
# still goes ahead, since it is also the retry.
held() { # held <event line>
    local st until detail keys
    IFS=$'\t' read -r st until detail keys < <(AGENT_ENV="$AGENT_ENV" "$WORKSPACE/scripts/claude-state.sh")
    if [ "${st:-}" = limited ] && [ "${until:-0}" -gt "$(date +%s)" ]; then
        local when="as soon as it resets"
        [ "${detail:--}" = - ] || when="when it resets ($detail)"
        auto_reply "$1" "⏳ I've hit my Claude usage limit, so I can't work on this yet. I'll pick up your message $when." "limit-$keys"
        log "held for the usage limit: $(printf '%s' "$1" | cut -c1-100)"
        return 0
    fi
    if [ -f "$DEGRADED" ]; then
        auto_reply "$1" "⚠️ I'm having trouble reaching Claude ($(sed -n 2p "$DEGRADED")), so my reply may be late. I'll keep retrying." "degraded-$(sed -n 1p "$DEGRADED")"
    fi
    return 1
}

show_typing() { # show_typing <event line>
    local chan
    chan="$(reply_channel "$1")"
    [ -n "$chan" ] || return 0
    # With no session, nothing is working on this message, so don't imply otherwise.
    tmux has-session -t "$SESSION" 2>/dev/null || return 0
    AGENT_ENV="$AGENT_ENV" "$WORKSPACE/scripts/typing.sh" "$chan" >/dev/null 2>&1 &
}

while [ ! -f "$EVENT_JSONL" ]; do
    log "waiting for $EVENT_JSONL to appear"   # log BEFORE blocking: a process
    sleep 5                                    # waiting on a file that never
done                                           # appears must not look healthy
log "watching $EVENT_JSONL"
log "actionable pattern: $PAT"
RL="${STATE_DIR:-/tmp/$AGENT-state}/relogin"
tail -n0 -F "$EVENT_JSONL" 2>/dev/null | while IFS= read -r line; do
    printf '%s' "$line" | grep -qE "$PAT" || continue
    # During an account switch relogin.sh answers the owner, and while its sign-in
    # screen is open it holds everything: a "." typed there is submitted as the code.
    # It goes first, because held() would answer the owner's "yes" with the limit notice.
    if [ -f "$RL/stage" ] && AGENT_ENV="$AGENT_ENV" "$WORKSPACE/scripts/relogin.sh" reply "$line"; then
        continue
    fi
    held "$line" && continue
    show_typing "$line"   # before nudge, so a debounced message still shows it
    nudge "$(printf '%s' "$line" | cut -c1-140)"
done
SCRIPT

# ── 7. watchdog: turns silent failure into self-healing or a loud, specific alert
say "writing scripts/watchdog.sh"
cat > "$WORKSPACE/scripts/watchdog.sh" <<'SCRIPT'
#!/bin/bash
# One invocation = one health pass. Fired by a systemd timer every ~2 min.
# Checks, in order of how silently each one kills the agent:
#   1. unit not running             -> start it
#   2. tmux session missing         -> restart the unit
#   3. login/auth expired, or the
#      bypass warning unanswered    -> next profile in MODEL_CHAIN, else ALERT
#                                      (only a human can fix this)
#   4. claude can't think           -> usage limit: next profile in MODEL_CHAIN, else
#                                      pause, offer the owner an account switch
#                                      (relogin.sh), wake after the reset;
#                                      API errors: wake with backoff, then the next
#                                      profile, else alert;
#                                      context full: /compact, then restart
#      claude is fine               -> back up MODEL_CHAIN once a better profile works
#   5. pane byte-identical too long -> loop frozen: re-bootstrap, else restart
#   6. session alive, loop not armed-> re-bootstrap (a bare claude idles forever)
# And on every pass, in Docker:
#   0. .env edited since the container was created -> ALERT (only the host can apply it)
#
# Deliberately NOT `set -e`: a failing check must not abort the remaining ones.
set -uo pipefail
source "${AGENT_ENV:?AGENT_ENV not set}"
STATE="${STATE_DIR:-/tmp/$AGENT-state}/watchdog"; mkdir -p "$STATE"
log() { echo "$(date -u +%FT%TZ) [watchdog:$AGENT] $*"; }
tell() { # tell <message> — news for the owner that isn't a fault
    [ -x "$WORKSPACE/scripts/notify.sh" ] && \
      AGENT_ENV="$AGENT_ENV" "$WORKSPACE/scripts/notify.sh" "$AGENT: $1" || true
}

alert() { # alert <key> <message> [dedupe-secs] — deduped so we never spam
    local key="$1" msg="$2" dedupe="${3:-1800}" f="$STATE/alert-$1" now
    now="$(date +%s)"
    if [ -f "$f" ] && [ "$((now - $(cat "$f")))" -lt "$dedupe" ]; then
        log "alert '$key' deduped"; return
    fi
    echo "$now" > "$f"
    log "ALERT[$key]: $msg"
    [ -x "$WORKSPACE/scripts/notify.sh" ] && \
      AGENT_ENV="$AGENT_ENV" "$WORKSPACE/scripts/notify.sh" "⚠️ $AGENT watchdog: $msg" || true
    return 0
}

# The only place the watchdog touches its supervisor. In a container there are no
# units: the entrypoint's restart loop owns run.sh, and run.sh exits once the tmux
# session is gone, so killing the session IS the restart.
unit_active() {
    [ "$SUPERVISOR" = container ] && return 0
    systemctl --user is-active --quiet "$CLAUDE_UNIT"
}
unit_start() {
    [ "$SUPERVISOR" = container ] && return 0
    systemctl --user start "$CLAUDE_UNIT"
}
unit_restart() {
    if [ "$SUPERVISOR" = container ]; then
        tmux kill-session -t "$SESSION" 2>/dev/null || true
    else
        systemctl --user restart "$CLAUDE_UNIT"
    fi
}

restart_guarded() { # never restart-loop: at most once an hour
    local f="$STATE/last-restart" now; now="$(date +%s)"
    if [ -f "$f" ] && [ "$((now - $(cat "$f")))" -lt 3600 ]; then
        log "restart suppressed (cooldown)"; return 1
    fi
    echo "$now" > "$f"
    log "restarting $CLAUDE_UNIT"
    unit_restart
}

# Model profiles: model.sh knows MODEL_CHAIN, and does the switching.
M="${STATE_DIR:-/tmp/$AGENT-state}/model"
model() { AGENT_ENV="$AGENT_ENV" "$WORKSPACE/scripts/model.sh" "$@"; }
switched() { # switched <model.sh fail|home output> <status> — true if it switched
    case "$2" in
      0) alert model-switch "$1" 0; return 0 ;;
      3) alert model-switch-limit "$1" 3600 ;;
      *) [ -z "$1" ] || log "$1" ;;
    esac
    return 1
}
fallback() { # fallback <limit|dead|errors> <detail> [until] — the next profile in the chain
    local out rc
    out="$(model fail "$@")"; rc=$?
    switched "$out" "$rc"
}

# 0. settings. Compose reads .env only when it creates the container, so an edit made
# since then, such as a key removed to change model, has no effect, and claude carries
# on with the old one. The container can't make a new container of itself, so tell the
# owner: once a day, and again for each further edit. ./semperwake passes in the
# checksum the file had at creation, and /workspace/.env is the same file, mounted.
if [ -n "${SEMPERWAKE_ENV_SUM:-}" ]; then
    if [ -f "$WORKSPACE/.env" ]; then
        sum="$(cksum < "$WORKSPACE/.env" | awk '{ print $1 "-" $2 }')"
    else
        sum=none
    fi
    if [ "$sum" != "$SEMPERWAKE_ENV_SUM" ]; then
        [ "$(cat "$STATE/env-changed" 2>/dev/null)" = "$sum" ] || rm -f "$STATE/alert-env-changed"
        echo "$sum" > "$STATE/env-changed"
        alert env-changed "agents/$AGENT/.env changed after this container was created, so the change has no effect yet. To apply it, run on the host: ./semperwake restart $AGENT" 86400
    fi
fi

# 1. unit
if ! unit_active; then
    log "$CLAUDE_UNIT inactive — starting"
    unit_start || alert unit-start-failed "$CLAUDE_UNIT will not start"
    exit 0
fi

# 2. session
if ! tmux has-session -t "$SESSION" 2>/dev/null; then
    # A model switch ends the session on purpose, and the supervisor starts it again
    # within a minute. Restarting it here as well would start the hour's cooldown.
    if [ "$(($(date +%s) - $(cut -d' ' -f1 "$M/last-switch" 2>/dev/null || echo 0)))" -lt 120 ]; then
        log "claude is restarting on another model"
        exit 0
    fi
    log "tmux session '$SESSION' missing while unit is active"
    restart_guarded || alert session-missing "session '$SESSION' gone and restart is in cooldown"
    exit 0
fi

PANE="$(tmux capture-pane -p -t "$SESSION" 2>/dev/null || true)"
RL="${STATE_DIR:-/tmp/$AGENT-state}/relogin"
RELOGIN="$WORKSPACE/scripts/relogin.sh"

# An account switch is under way: relogin.sh opened the sign-in screen and is waiting
# for the owner's code. Check 3 would read that screen as an expired login and check 6
# would paste the prompt into it, so hand the pass to relogin.sh, which times it out.
if [ "$(cat "$RL/stage" 2>/dev/null)" = awaiting ]; then
    AGENT_ENV="$AGENT_ENV" "$RELOGIN" tick
    log "account switch in progress"
    exit 0
fi

# After a model switch, claude --continue draws the old conversation again, failure and
# all, until run.sh pastes the prompt with the switch note. Leave the new session alone
# until then, and for no more than 5 minutes, in case it never starts.
if [ -f "$M/switch" ] && [ "$(($(date +%s) - $(cut -d' ' -f1 "$M/last-switch" 2>/dev/null || echo 0)))" -lt 300 ]; then
    log "claude is starting on $(model active); waiting for its prompt"
    exit 0
fi

# 3. login — a human-only fix, so alert rather than thrash the unit. An empty
# account is one too: DeepSeek documents HTTP 402 as "Insufficient Balance", and
# claude shows it once, unretried, as "API Error: 402 Insufficient Balance".
# A typed command stays on screen as "❯ /login" after a login has finished, so
# typed lines don't count. The active profile adds the text its own provider shows,
# such as a Claude plan whose payment is past due.
# With MODEL_CHAIN, the next profile takes over until a human fixes this one.
DEAD="$(model dead 2>/dev/null)"
# Only what follows the last model-switch note: above it is the old conversation.
DEADLINE="$(printf '%s\n' "$PANE" | awk '/MODEL SWITCH \(/ { n = 0; next } { l[n++] = $0 } END { for (i = 0; i < n; i++) print l[i] }' \
    | grep -v '^❯ /' \
    | grep -iE "invalid api key|/login|please run .*login|authentication_error|credit balance|insufficient balance|select login method|paste code here|custom api key${DEAD:+|$DEAD}" \
    | tail -n 1 | sed 's/^[^A-Za-z]*//' | cut -c1-120)"
if [ -n "$DEADLINE" ]; then
    fallback dead "$DEADLINE" && exit 0
    alert login-expired "Claude login, key or account balance problem — the agent cannot think until a human fixes it (tmux attach -t $SESSION)" 3600
    exit 0
fi
if printf '%s' "$PANE" | grep -qi 'yes, i accept'; then
    alert bypass-unaccepted "claude is holding on the bypass-permissions warning — a human must run 'tmux attach -t $SESSION' and accept it" 3600
    exit 0
fi

# 4. claude is running but can't think. None of these is fixed by re-pasting the
# prompt, which the checks below would do: its first step skips the queue backlog,
# so the messages that arrived meanwhile would never be answered.
CS="${STATE_DIR:-/tmp/$AGENT-state}/claude"; mkdir -p "$CS"; now="$(date +%s)"
IFS=$'\t' read -r cstate cuntil cdetail ckeys < <("$WORKSPACE/scripts/claude-state.sh")
handled() { # this pane's messages are dealt with; claude-state.sh skips them from now on
    printf '%s\n' "$ckeys" | tr ',' '\n' >> "$CS/handled"
    tail -n 200 "$CS/handled" > "$CS/handled.tmp" && mv "$CS/handled.tmp" "$CS/handled"
}
quiet_since() { # quiet_since <file> — true once the time at the end of <file> is 15 minutes old
    local t; t="$(awk '{print $NF}' "$1" 2>/dev/null)"
    [ "$((now - ${t:-0}))" -ge 900 ]
}
case "${cstate:-ok}" in
  limited)
    # The nudger holds events and replies to their senders until the reset.
    if [ "$now" -lt "$cuntil" ]; then
        # With MODEL_CHAIN, the next profile works on while this one waits for its reset.
        if fallback limit "$cdetail" "$cuntil"; then
            handled; exit 0
        fi
        if [ "$(cat "$CS/limit-alerted" 2>/dev/null)" != "$ckeys" ]; then
            echo "$ckeys" > "$CS/limit-alerted"
            when=""; [ "$cdetail" = - ] || when=" (resets $cdetail)"
            alert usage-limit "hit the Claude usage limit$when. Messages wait in the queue, their senders get an automatic reply, and the agent resumes after the reset" 60
        fi
        # Another Claude account ends the pause sooner. relogin.sh asks the owner once
        # per limit, and tries again next pass if the question wasn't delivered. Only
        # on a profile that says /login changes its credential (RELOGIN=yes).
        if model relogin; then
            AGENT_ENV="$AGENT_ENV" "$RELOGIN" offer "$cdetail"
        fi
        log "usage limit: paused until $(date -u -d "@$cuntil" +%FT%TZ 2>/dev/null || echo "$cuntil")"
        exit 0
    fi
    # Past the reset. If claude is still limited, it prints a new limit line,
    # which starts the next pause.
    if AGENT_ENV="$AGENT_ENV" "$WORKSPACE/scripts/wake.sh"; then
        handled
        log "usage limit reset; woke the agent to work through the queue"
        tell "the usage limit has reset. Catching up on the queue now."
    else
        alert limit-menu "the usage limit has reset, but claude's limit menu won't close. A human must run 'tmux attach -t $SESSION' and choose 'Stop and wait for limit to reset'" 3600
    fi
    exit 0 ;;
  api-error)
    # claude has already retried this request and given up, so wait before asking
    # again, and wait longer each time.
    read -r tries _ 2>/dev/null < "$CS/error-tries" || tries=0
    if [ "$(cut -d' ' -f1 "$CS/error-seen" 2>/dev/null)" != "$ckeys" ]; then
        echo "$ckeys $now" > "$CS/error-seen"
    fi
    seen="$(cut -d' ' -f2 "$CS/error-seen")"
    wait=$((API_ERROR_WAKE_SECS << (tries < 4 ? tries : 4))); [ "$wait" -le 3600 ] || wait=3600
    if [ "$((now - seen))" -lt "$wait" ]; then
        log "claude reported: $cdetail. Waking it in $((wait - (now - seen)))s"
        exit 0
    fi
    tries=$((tries + 1)); echo "$tries $now" > "$CS/error-tries"
    handled
    if [ "$tries" -ge "$API_ERROR_ALERT_AFTER" ]; then
        fallback errors "$cdetail" && exit 0
        # The nudger reads this and tells new senders their reply may be late.
        [ -f "$CS/degraded" ] || printf '%s\n%s\n' "$now" "$cdetail" > "$CS/degraded"
        alert api-errors "claude's requests keep failing ($tries tries): $cdetail" 3600
    fi
    AGENT_ENV="$AGENT_ENV" "$WORKSPACE/scripts/wake.sh" && log "woke claude after an API error (try $tries)"
    exit 0 ;;
  context-full)
    if [ ! -f "$CS/compacted" ]; then
        handled; echo "$now" > "$CS/compacted"
        log "context full ($cdetail); compacting"
        tmux send-keys -t "$SESSION" "/compact"
        sleep 0.1
        tmux send-keys -t "$SESSION" Enter
    else
        handled; rm -f "$CS/compacted"
        alert context-full "claude's context is full and /compact didn't fix it ($cdetail). Restarting it: the live conversation is lost, the memory files carry over" 3600
        restart_guarded || alert context-full-stuck "context full and restart is in cooldown" 3600
    fi
    exit 0 ;;
  *)
    # A failure is over only after a quiet spell: right after a wake, claude is
    # still retrying and the pane shows no error yet.
    if [ -f "$CS/error-tries" ] && quiet_since "$CS/error-tries"; then
        [ -f "$CS/degraded" ] && tell "claude is answering again."
        rm -f "$CS/error-tries" "$CS/error-seen" "$CS/degraded"
    fi
    [ -f "$CS/compacted" ] && quiet_since "$CS/compacted" && rm -f "$CS/compacted"
    # The limit is over, by its reset or a /login, so an account switch is moot.
    if [ -e "$RL/stage" ] || [ -e "$RL/offered" ]; then
        AGENT_ENV="$AGENT_ENV" "$RELOGIN" clear
    fi
    # On a fallback profile, go back up the chain once a better one can be used again.
    out="$(model home)"; rc=$?
    switched "$out" "$rc" && exit 0
    ;;
esac

# 5. frozen pane. The threshold MUST exceed the agent's longest idle
# ScheduleWakeup interval, or a normally-sleeping agent gets restarted.
HASH="$(printf '%s' "$PANE" | md5sum | cut -d' ' -f1)"
HF="$STATE/pane-hash"; TF="$STATE/pane-since"
if [ "$(cat "$HF" 2>/dev/null || echo)" = "$HASH" ]; then
    since="$(cat "$TF" 2>/dev/null || echo "$now")"
    if [ "$((now - since))" -ge "$IDLE_STALL_SECS" ]; then
        log "pane unchanged for $((now - since))s — loop looks frozen"
        if [ -x "$BOOTSTRAP_CMD" ]; then
            "$BOOTSTRAP_CMD" && log "re-bootstrapped frozen loop" && echo "$now" > "$TF"
        else
            restart_guarded || alert loop-frozen "loop frozen ${IDLE_STALL_SECS}s+, restart in cooldown"
        fi
        exit 0
    fi
else
    echo "$HASH" > "$HF"; echo "$now" > "$TF"
fi

# 6. armed? A restarted session with no prompt is a bare claude that idles
# forever while every instrument reports it healthy.
# A session younger than the runner's auto-paste delay is booting, not un-armed:
# pasting now means the prompt lands in the splash and then arrives a second time.
created="$(tmux display-message -p -t "$SESSION" '#{session_created}' 2>/dev/null || true)"
if [ "$((now - ${created:-0}))" -ge 60 ] && ! printf '%s' "$PANE" | grep -qiE "$AGENT|loop|wake|queue|cursor"; then
    log "session appears un-armed (no loop prompt in pane)"
    [ -x "$BOOTSTRAP_CMD" ] && "$BOOTSTRAP_CMD" && log "bootstrap re-armed"
fi
log "ok"
SCRIPT

# ── 7b. relogin: switch claude to another account over chat when a usage limit hits
say "writing scripts/relogin.sh"
cat > "$WORKSPACE/scripts/relogin.sh" <<'SCRIPT'
#!/bin/bash
# Switches claude to another Claude account over chat when a usage limit blocks it.
# Claude can't take part: every turn fails, so this is plain shell driving the same
# /login screens a human would, with notify.sh carrying the conversation.
#
#   offer <reset time>  watchdog: ask the owner once per limit whether to switch
#   reply <event line>  nudger:   act on the owner's yes, no or sign-in code
#   tick                watchdog: close a sign-in screen nobody answered
#   clear               watchdog: the limit has gone, so withdraw the offer
#
# reply exits 0 when it took the message, and the nudger then leaves the session
# alone; 1 hands it back. While the sign-in screen is open it takes EVERY message,
# because a "." typed there would be submitted as the code.
set -uo pipefail
source "${AGENT_ENV:?AGENT_ENV not set}"
RL="${STATE_DIR:-/tmp/$AGENT-state}/relogin"; mkdir -p "$RL"
POLL="${RELOGIN_POLL_SECS:-1}"
TIMEOUT="${RELOGIN_TIMEOUT_SECS:-1800}"
log()   { echo "$(date -u +%FT%TZ) [$AGENT-relogin] $*"; }
tell()  { AGENT_ENV="$AGENT_ENV" "$WORKSPACE/scripts/notify.sh" "$1" >/dev/null; }
pane()  { tmux capture-pane -p -J -t "$SESSION" 2>/dev/null | sed 's/[[:space:]]*$//'; }
keys()  { tmux send-keys -t "$SESSION" "$@"; }
stage() { cat "$RL/stage" 2>/dev/null; }
set_stage() { echo "$1" > "$RL/stage"; date +%s > "$RL/since"; }
words() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed 's/[[:space:].!]*$//'; }
# MENU in wake.sh. Blank lines dropped first, as there, so a part-filled screen still
# shows the menu in its last lines.
menu_open() { pane | grep -v '^$' | tail -n 30 | grep -qi 'stop and wait for limit to reset'; }

# The watchdog's tick and the nudger's reply can overlap, and only one may drive the
# screen. A lock older than any single step was left by a killed run.
lock() {
    local l="$RL/.lock"
    if [ -d "$l" ] && [ "$(($(date +%s) - $(stat -c %Y "$l" 2>/dev/null || echo 0)))" -gt 300 ]; then
        rm -rf "$l"
    fi
    mkdir "$l" 2>/dev/null || return 1
    trap 'rm -rf "$RL/.lock"' EXIT
}

wait_for() { # wait_for <ERE> <tries> — succeed once the pane matches
    local i
    for ((i = 0; i < $2; i++)); do
        pane | grep -qiE "$1" && return 0
        sleep "$POLL"
    done
    return 1
}

# Escape takes a moment to close the dialog, and keys sent before then land in it.
close_dialog() {
    local i
    keys Escape
    for ((i = 0; i < 10; i++)); do
        pane | grep -qiE 'paste code here|oauth error|select login method' || return 0
        sleep "$POLL"
    done
}

# Only the owner can switch the account, and only where the question was asked:
# their DM, or ALERT_CHANNEL when alerts go there instead.
owner_text() { # owner_text <event line>
    printf '%s' "$1" | python3 -c '
import json,sys
owner,alert=sys.argv[1:]
e=json.load(sys.stdin)
if e.get("kind","message")!="message" or e.get("is_bot") or not owner or e.get("user")!=owner: sys.exit(1)
if e.get("channel_type")!="dm" and not (alert and e.get("channel")==alert): sys.exit(1)
print((e.get("text") or "").strip())' "${OWNER_ID:-}" "${ALERT_CHANNEL:-}" 2>/dev/null
}

# The sign-in URL. Claude breaks it across lines, so rejoin until the first line
# that isn't more of it.
login_url() {
    pane | awk '/^https:\/\/[^ ]*oauth/ { u = $0; g = 1; next }
                g && /^[A-Za-z0-9%&=_.+~:\/?-]+$/ { u = u $0; next }
                g { g = 0 }
                END { print u }'
}

# The used code stays in the queue file. Overwrite it at the same length, because
# the cursor and the nudger's tail both count bytes.
scrub() { # scrub <code#state>
    CODE="${1%%#*}" python3 -c '
import os,sys
code=os.environ["CODE"].encode()
with open(sys.argv[1],"r+b") as f:
    data=f.read(); i=data.find(code)
    while i!=-1:
        f.seek(i); f.write(b"X"*len(code)); i=data.find(code,i+1)' "$EVENT_JSONL" 2>/dev/null \
      || log "could not scrub the code from $EVENT_JSONL"
}

# The watchdog has just sent its usage-limit alert, so this only asks the question.
# One limit is keyed by its reset time, which stays the same on every failed wake;
# "-" when claude printed none.
offer() { # offer <reset time or ->
    local h; h="$(printf '%s' "$1" | md5sum | cut -c1-12)"
    [ "$(cat "$RL/offered" 2>/dev/null)" = "$h" ] && return 0
    if [ "${CHAT_PROVIDER:-none}" = none ]; then
        # No chat to answer in. notify.sh keeps this in notify.log.
        tell "🔑 $AGENT: to switch to another Claude account before the reset, run 'tmux attach -t $SESSION' and use /login." \
          && echo "$h" > "$RL/offered"
        return 0
    fi
    tell "🔑 $AGENT: want to switch to another Claude account instead of waiting for the reset? Reply yes and I'll send a sign-in link, or no to wait." \
      || { log "offer not delivered; retrying next pass"; return 1; }
    echo "$h" > "$RL/offered"
    set_stage offered
    log "offered an account switch (limit resets $1)"
}

start_login() {
    local url st i
    # claude can be showing its usage-limit menu, where Enter picks the highlighted
    # option, and some options spend money. Close it as wake.sh does, and type
    # nothing while it stays open.
    if menu_open; then
        keys Escape; sleep "$POLL"
        if menu_open; then
            tell "⚠️ $AGENT: Claude's usage-limit menu won't close, so I can't open the sign-in screen. Run 'tmux attach -t $SESSION', choose 'Stop and wait for limit to reset', then use /login."
            log "limit menu still open; not typing /login"; return 1
        fi
    fi
    # Typed into a running turn, /login would queue behind it. Limited turns end in
    # seconds, so a short wait finds the prompt idle.
    for ((i = 0; i < 30; i++)); do
        pane | grep -qi 'esc to interrupt' || break
        sleep "$POLL"
    done
    keys "/login"; sleep 0.2; keys Enter     # two calls: see the nudger
    # Claude asks for the login method first. The subscription is option 1, the default.
    if wait_for 'select login method|paste code here' 20 && pane | grep -qi 'select login method'; then
        pane | grep -qiE '❯ *1\. *claude account' && keys Enter
    fi
    if ! wait_for 'paste code here' 20; then
        keys Escape
        tell "⚠️ $AGENT: Claude's sign-in screen didn't open. Reply yes to try again, or run 'tmux attach -t $SESSION' and use /login."
        log "sign-in screen did not open"; return 1
    fi
    url="$(login_url)"
    st="$(printf '%s' "$url" | grep -o 'state=[A-Za-z0-9_-]*' | cut -d= -f2)"
    if [ -z "$st" ] || ! printf '%s' "$url" | grep -q 'code_challenge='; then
        keys Escape
        tell "⚠️ $AGENT: couldn't read the sign-in link. Reply yes to try again, or run 'tmux attach -t $SESSION' and use /login."
        log "sign-in link unreadable"; return 1
    fi
    if ! tell "🔑 Sign in with the Claude account $AGENT should use, then reply here with the code the page shows. I'll wait $((TIMEOUT / 60)) minutes.
$url"; then
        keys Escape; log "sign-in link not delivered"; return 1
    fi
    echo "$st" > "$RL/oauth-state"
    set_stage awaiting
    log "sign-in link sent"
}

submit_code() { # submit_code <code#state>
    local who err
    if ! pane | grep -qi 'paste code here'; then
        set_stage offered
        tell "⚠️ $AGENT: the sign-in screen had already closed. Reply yes for a new link."
        return 0
    fi
    keys -l "$1"; sleep 0.5; keys Enter
    scrub "$1"
    if wait_for 'login successful|oauth error' 30 && pane | grep -qi 'login successful'; then
        who="$(pane | grep -oiE 'logged in as [^ ]+' | tail -1)"
        keys Enter                           # "Press Enter to continue"
        rm -f "$RL/stage" "$RL/since" "$RL/oauth-state" "$RL/offered"
        sleep "$((POLL * 3))"
        # Failed wakes scheduled nothing, so the loop may have stopped. Say what
        # happened, and keep the backlog: the bootstrap's cursor reset would drop it.
        keys -l "[relogin] A Claude usage limit blocked you, and the owner has just switched this session to another Claude account over chat. The yes/no and sign-in code messages in your queue were part of that switch: do not answer them. Do NOT reset the cursor. Drain the queue with signal-filter, answer whatever is still pending, then schedule your next wake as usual."
        sleep 1; keys Enter
        tell "✅ $AGENT is back${who:+ (${who})} and is catching up on messages."
        log "switched account${who:+: $who}"
    else
        err="$(pane | grep -iE 'oauth error|error' | tail -1 | sed 's/^ *//; s/\.$//')"
        close_dialog
        set_stage offered
        tell "❌ $AGENT: sign-in failed${err:+: $err}. Reply yes for a new link."
        log "sign-in failed: ${err:-no answer from the sign-in screen}"
    fi
}

reply() { # reply <event line>
    local st text w
    st="$(stage)"; [ -n "$st" ] || return 1
    text="$(owner_text "$1")" || text=""
    w="$(words "$text")"
    # A "no" stays open to a later "yes", until the limit clears and the watchdog
    # withdraws the offer.
    if [ "$st" = offered ] || [ "$st" = declined ]; then
        case "$w" in
            yes|y|yeah|yep|login|switch) lock || return 0; start_login; return 0 ;;
            no|n|nope|wait) [ "$st" = declined ] && return 1
                set_stage declined
                tell "OK. $AGENT will carry on when the limit resets. Reply yes before then to switch account."
                return 0 ;;
        esac
        return 1
    fi
    if [[ "$text" =~ ([A-Za-z0-9_-]{20,})#([A-Za-z0-9_-]{20,}) ]]; then
        if [ "${BASH_REMATCH[2]}" = "$(cat "$RL/oauth-state" 2>/dev/null)" ]; then
            lock || { log "busy; the code will need resending"; return 0; }
            submit_code "${BASH_REMATCH[0]}"
        else
            tell "⚠️ $AGENT: that code is from an older sign-in link. Use the newest link."
        fi
        return 0
    fi
    case "$w" in
        yes|y|yeah|yep|login|switch) lock || return 0; close_dialog; start_login ;;
        no|n|nope|wait) lock || return 0; close_dialog; rm -f "$RL/oauth-state"; set_stage declined
            tell "OK. $AGENT will carry on when the limit resets. Reply yes before then to switch account." ;;
        *) log "held while the sign-in screen is open: $(printf '%s' "$1" | cut -c1-100)" ;;
    esac
    return 0
}

tick() {
    [ "$(stage)" = awaiting ] || return 0
    lock || return 0
    if ! pane | grep -qi 'paste code here'; then
        # A human closed it, or claude restarted. The watchdog's next pass sees
        # whether the limit is still there.
        set_stage offered; log "sign-in screen closed elsewhere"; return 0
    fi
    if [ "$(($(date +%s) - $(cat "$RL/since" 2>/dev/null || echo 0)))" -ge "$TIMEOUT" ]; then
        close_dialog
        set_stage offered
        tell "⌛ $AGENT: the sign-in link expired unused. Reply yes for a new one."
        log "sign-in timed out"
    fi
}

clear_offer() {
    [ "$(stage)" = awaiting ] && return 0
    rm -f "$RL/stage" "$RL/since" "$RL/offered" "$RL/oauth-state"
    log "limit cleared; offer withdrawn"
}

case "${1:-}" in
    offer) offer "${2:?usage: relogin.sh offer <limit text>}" ;;
    reply) reply "${2:?usage: relogin.sh reply <event line>}" ;;
    tick)  tick ;;
    clear) clear_offer ;;
    *)     echo "usage: relogin.sh {offer <text>|reply <event>|tick|clear}" >&2; exit 2 ;;
esac
SCRIPT

# ── 7c. model: which profile claude runs on, and switching between them
say "writing scripts/model.sh"
cat > "$WORKSPACE/scripts/model.sh" <<'SCRIPT'
#!/bin/bash
# model.sh — which model profile claude runs on, and switching between them.
#
#   model.sh                  what claude runs on and why, and the whole chain
#   model.sh <profile>        switch to <profile> and stay there
#   model.sh auto             follow MODEL_CHAIN again
#
# For the other scripts:
#   pick        the profile claude should start on                   (claude.sh)
#   file <p>    that profile's file                                  (claude.sh)
#   secrets     every variable claude must not inherit               (claude.sh)
#   active      the profile claude runs on now                       (watchdog)
#   dead        text that means the active profile needs a human     (watchdog)
#   relogin     true if /login over chat can fix the active profile  (watchdog)
#   fail <limit|dead|errors> <detail> [until]                       (watchdog)
#               the active profile can't be used: bench it, then switch to the
#               best profile in the chain that can
#   home        claude is answering: switch back up the chain once a better
#               profile can be used again                            (watchdog)
#
# fail and home print what they did. They exit 0 after a switch; 1 when there is
# nothing to switch to, or the profile was chosen by hand; 2 when the switch must
# wait for a human to detach or claude to finish its turn; 3 at the hourly limit.
#
# A switch kills the tmux session. That restarts claude under either supervisor:
# run.sh returns once the session ends, and systemd or the entrypoint starts it again.
set -uo pipefail
source "${AGENT_ENV:?AGENT_ENV not set}"
M="${STATE_DIR:-/tmp/$AGENT-state}/model"; mkdir -p "$M"
NOW="$(date +%s)"
# Every switch costs a restart, and across endpoints the live conversation too. More
# than this many in an hour means something keeps failing, so stay put and say so.
MAX_SWITCHES=4

die()  { echo "$*" >&2; exit 1; }
when() { date -u -d "@$1" '+%Y-%m-%d %H:%M UTC' 2>/dev/null || echo "$1"; }
running() { tmux has-session -t "$SESSION" 2>/dev/null; }

pfile() { # pfile <profile> — a private profile in the workspace replaces a shipped one
    local f
    [[ "$1" =~ ^[a-z0-9][a-z0-9-]*$ ]] || return 1
    for f in "$WORKSPACE/providers/$1.sh" "$WORKSPACE/scripts/providers/$1.sh"; do
        [ -f "$f" ] && { echo "$f"; return 0; }
    done
    return 1
}
profiles() {
    local f
    for f in "$WORKSPACE"/scripts/providers/*.sh "$WORKSPACE"/providers/*.sh; do
        [ -f "$f" ] && basename "$f" .sh
    done | sort -u
}
# A profile is sourced in a subshell, so its fields and functions never leak. This
# script must not define ready, credential_id or env_for_claude itself.
field() { # field <profile> <LABEL|BILLED|ENDPOINT|SECRETS|DEAD|RELOGIN>
    local f; f="$(pfile "$1")" || return 1
    ( LABEL="" BILLED="" ENDPOINT="" SECRETS="" SETTINGS="" DEAD="" RELOGIN=""; source "$f"; printf '%s' "${!2}" )
}
usable() { # usable <profile> — fails, printing why, when its credential is missing
    local f; f="$(pfile "$1")" || { echo "there is no profile named $1"; return 1; }
    (
        SECRETS=""; source "$f"
        for v in $SECRETS; do [ -n "${!v:-}" ] || { echo "$v is not set"; exit 1; }; done
        if declare -F ready >/dev/null; then ready || exit 1; fi
        exit 0
    )
}
credential() { # a hash that changes when a human fixes the profile's credential
    local f; f="$(pfile "$1")" || { echo none; return; }
    (
        SECRETS=""; source "$f"
        for v in $SECRETS; do printf '%s\n' "${!v:-}"; done
        if declare -F credential_id >/dev/null; then credential_id; fi
    ) 2>/dev/null | md5sum | cut -c1-16
}

chain() { # the profiles this agent may use, best first, one per line
    if [ -n "${MODEL_CHAIN:-}" ]; then
        printf '%s\n' "$MODEL_CHAIN" | tr ',' '\n' | sed '/^$/d'
    # Without MODEL_CHAIN, the one method the agent used before profiles existed. An API
    # key comes before a subscription token, as claude itself ranks them.
    elif [ -n "${DEEPSEEK_API_KEY:-}" ]; then echo deepseek
    elif [ -n "${ANTHROPIC_API_KEY:-}" ]; then echo claude-api
    elif [ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}" ]; then echo claude-token
    else echo claude-login
    fi
}
rank() { chain | grep -nxF -- "$1" | head -n 1 | cut -d: -f1; }
pinned() { local p; p="$(cat "$M/pin" 2>/dev/null)" && pfile "$p" >/dev/null && echo "$p"; }

# bench-<profile> holds "<until> <credential hash> <why>". <until> is an epoch, or
# "dead" for a profile that waits until a human changes its credential.
bench() { echo "$2 $(credential "$1") $3" > "$M/bench-$1"; }
benched() { # benched <profile> — true, printing why, while it must not be used
    local b="$M/bench-$1" until cred why
    [ -f "$b" ] || return 1
    read -r until cred why < "$b"
    if [ "$until" = dead ]; then
        [ "$cred" = "$(credential "$1")" ] && { echo "$why, until its credential changes"; return 0; }
    elif [ "$NOW" -lt "${until:-0}" ] 2>/dev/null; then
        echo "$why, until $(when "$until")"; return 0
    fi
    rm -f "$b"
    return 1
}
best() { # best [except] — the first profile in the chain that can be used now
    local p
    while read -r p; do
        [ "$p" != "${1:-}" ] && pfile "$p" >/dev/null && usable "$p" >/dev/null \
          && ! benched "$p" >/dev/null && { echo "$p"; return 0; }
    done < <(chain)
    return 1
}
pick() {
    pinned && return
    best && return
    # Nothing in the chain can be used. Start on home anyway, so claude shows the
    # problem and the watchdog reports it, rather than starting with no credential.
    chain | head -n 1
}
active() { local p; p="$(cat "$M/active" 2>/dev/null)" && pfile "$p" >/dev/null && echo "$p" || pick; }

why_not() { # prints why an automatic switch can't happen now, and returns fail's status
    if [ -n "$(tmux list-clients -t "$SESSION" 2>/dev/null)" ]; then
        echo "not switching models while a human is attached"; return 2
    fi
    if [ "$(awk -v t="$((NOW - 3600))" '$1 >= t' "$M/switches" 2>/dev/null | wc -l)" -ge "$MAX_SWITCHES" ]; then
        echo "already switched models $MAX_SWITCHES times in the last hour, so staying on $(active) for now"
        return 3
    fi
}

switch_to() { # switch_to <profile> <why> — restart claude on <profile>
    # <why> is read twice: by the agent, in its note, and by the owner, in 'model show'.
    local to="$1" why="$2" from mode s="${STATE_DIR:-/tmp/$AGENT-state}"
    from="$(active)"
    # The conversation is continued only on the same endpoint, because another provider
    # may refuse its history, such as Claude's signed thinking blocks.
    mode=fresh; [ "$(field "$from" ENDPOINT)" = "$(field "$to" ENDPOINT)" ] && mode=continue
    # run.sh adds the second line to the prompt it pastes. The prompt's first steps skip
    # the queue backlog, and this restart is no reason to drop those messages.
    {
        echo "$mode"
        echo "MODEL SWITCH ($(date -u +%FT%TZ)): $why. You now run on $(field "$to" LABEL) ($to). This is a restart, not a fresh start: in START NOW, do NOT move the cursor to EOF. Run the signal filter instead and answer every message still waiting, oldest first. If this conversation doesn't show your earlier work, rely on your memory files. This paragraph applies once: on later wakes, ignore it."
    } > "$M/switch"
    { awk -v t="$((NOW - 3600))" '$1 >= t' "$M/switches" 2>/dev/null; echo "$NOW"; } > "$M/switches.tmp"
    mv "$M/switches.tmp" "$M/switches"
    echo "$NOW $from $to $why" > "$M/last-switch"
    # The watchdog's notes about the old pane would act on the new session.
    rm -f "$s/claude/error-tries" "$s/claude/error-seen" "$s/claude/degraded" "$s/claude/compacted" \
          "$s/claude/limit-alerted" "$s/claude/limit-until" \
          "$s/relogin/stage" "$s/relogin/since" "$s/relogin/offered" "$s/relogin/oauth-state"
    tmux kill-session -t "$SESSION" 2>/dev/null || true
}

fail() { # fail <limit|dead|errors> <detail> [until]
    local kind="$1" detail="${2:--}" cur next why after n last secs msg rc p
    cur="$(active)"
    case "$kind" in
        limit)
            why="hit its usage limit"; [ "$detail" = - ] || why="hit its usage limit, which resets $detail"
            bench "$cur" "${3:-$((NOW + 1800))}" "$why"
            after="It switches back once $cur can be used again." ;;
        dead)
            why="had its login, key or balance refused ($detail)"
            bench "$cur" dead "$why"
            after="Fix that credential and it switches back by itself." ;;
        errors)
            # Benched for 30 minutes, then 1, 2 and 4 hours, and at most 6, while the
            # failures keep coming. A quiet half-day starts the count again.
            read -r n last 2>/dev/null < "$M/errors-$cur" || n=0
            [ "$((NOW - ${last:-0}))" -lt 43200 ] || n=0
            n=$((n + 1)); echo "$n $NOW" > "$M/errors-$cur"
            secs=$((1800 << (n < 5 ? n - 1 : 4))); [ "$secs" -le 21600 ] || secs=21600
            why="keeps failing its requests ($detail)"
            bench "$cur" "$((NOW + secs))" "$why"
            after="It tries $cur again at $(when "$((NOW + secs))")." ;;
        *) die "usage: model.sh fail <limit|dead|errors> <detail> [until]" ;;
    esac
    if p="$(pinned)"; then echo "$p was chosen by hand, so the model stays as it is"; return 1; fi
    next="$(best "$cur")" || return 1
    msg="$(why_not)"; rc=$?
    [ "$rc" -eq 0 ] || { echo "$msg"; return "$rc"; }
    switch_to "$next" "$cur $why"
    echo "switched from $cur to $next ($(field "$next" LABEL)), because $cur $why. $after"
}

home() {
    local cur to r1 r2 msg rc
    pinned >/dev/null && return 1
    cur="$(active)"
    # claude is answering on cur, so whatever benched it is over. A /login over chat,
    # for one, ends a usage limit before its reset.
    rm -f "$M/bench-$cur"
    to="$(best)" || return 1
    [ "$to" != "$cur" ] || return 1
    r1="$(rank "$to")"; r2="$(rank "$cur")"
    [ -z "$r2" ] || [ "$r1" -lt "$r2" ] || return 1
    # A restart mid-turn would cut off the work in hand.
    if tmux capture-pane -p -t "$SESSION" 2>/dev/null | grep -qi 'esc to interrupt'; then
        echo "$to can be used again; switching back once claude finishes its turn"; return 2
    fi
    msg="$(why_not)"; rc=$?
    [ "$rc" -eq 0 ] || { echo "$msg"; return "$rc"; }
    switch_to "$to" "$to can be used again"
    echo "switched back from $cur to $to ($(field "$to" LABEL)), which can be used again."
}

set_pin() { # set_pin <profile> — a human's choice: switch now, and stay there
    local p="$1" why
    pfile "$p" >/dev/null || die "there is no profile named '$p'. Profiles: $(profiles | paste -sd ' ' -)"
    why="$(usable "$p")" || die "$p can't be used: $why"
    echo "$p" > "$M/pin"
    rm -f "$M/bench-$p"
    if ! running; then
        echo "$AGENT will start on $p ($(field "$p" LABEL)), and stay there until 'model auto'."
    elif [ "$(active)" = "$p" ]; then
        echo "$AGENT already runs on $p, and now stays there until 'model auto'."
    else
        switch_to "$p" "the owner chose $p by hand"
        echo "switching $AGENT to $p ($(field "$p" LABEL)): claude restarts on it in about a minute, and stays there until 'model auto'."
    fi
}

follow_chain() {
    local to
    rm -f "$M/pin"
    to="$(pick)"
    if running && [ "$(active)" != "$to" ]; then
        switch_to "$to" "the owner set the model back to the chain"
        echo "$AGENT follows its chain again: switching to $to ($(field "$to" LABEL)) in about a minute."
    else
        echo "$AGENT follows its chain again, on $to ($(field "$to" LABEL))."
    fi
}

show() {
    local cur pin p state b t from to why here="in use"
    pin="$(pinned)"
    if running; then
        cur="$(active)"; echo "$AGENT runs on $cur ($(field "$cur" LABEL))."
    else
        cur="$(pick)"; here="starts on this"
        # A switch ends the session, and the next one starts within about a minute.
        if [ "$((NOW - $(cut -d' ' -f1 "$M/last-switch" 2>/dev/null || echo 0)))" -lt 120 ]; then
            echo "$AGENT is restarting on $cur ($(field "$cur" LABEL))."
        else
            echo "$AGENT is not running. It will start on $cur ($(field "$cur" LABEL))."
        fi
    fi
    if [ -n "$pin" ]; then echo "Chosen by hand: it stays there until 'model auto'."
    elif [ -z "${MODEL_CHAIN:-}" ]; then echo "MODEL_CHAIN is not set, so it uses the one credential in .env."
    fi
    if read -r t from to why 2>/dev/null < "$M/last-switch"; then
        echo "Last switch, $(when "$t"): $from to $to, because $why."
    fi
    echo
    echo "Chain, best first:"
    { chain; [ -z "$pin" ] || echo "$pin"; } | awk '!seen[$0]++' | while read -r p; do
        if ! pfile "$p" >/dev/null; then state="no such profile"
        else
            if [ "$p" = "$cur" ]; then state="$here"; else state="ready"; fi
            if b="$(benched "$p")"; then state="benched: $b"
            elif ! b="$(usable "$p")"; then state="can't be used: $b"; fi
            [ "$p" != "$cur" ] || [ "$state" = "$here" ] || state="$here, $state"
            [ "$p" != "$pin" ] || state="$state, chosen by hand"
        fi
        printf '  %-14s %-26s %s\n' "$p" "$(field "$p" LABEL)" "$state"
    done
    p="$(profiles | grep -vxF -f <(chain) | paste -sd ' ' -)"
    [ -z "$p" ] || { echo; echo "Other profiles: $p"; }
}

case "${1:-show}" in
    show)    show ;;
    auto)    follow_chain ;;
    pick)    pick ;;
    active)  active ;;
    file)    pfile "${2:-}" || die "there is no profile named '${2:-}'" ;;
    secrets) # Read from every profile file, a replaced one too, so no key is missed.
             { for f in "$WORKSPACE"/scripts/providers/*.sh "$WORKSPACE"/providers/*.sh; do
                   [ -f "$f" ] && ( SECRETS=""; source "$f"; for v in $SECRETS; do echo "$v"; done )
               done
               # claude's own credential and endpoint variables: a profile sets these itself.
               printf '%s\n' ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL
             } | sort -u ;;
    dead)    field "$(active)" DEAD ;;
    relogin) [ "$(field "$(active)" RELOGIN)" = yes ] ;;
    fail)    shift; fail "$@" ;;
    home)    home ;;
    help|-h|--help) sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//' ;;
    *)       set_pin "$1" ;;
esac
SCRIPT

# ── 8. helper bins
say "writing $BIN/$AGENT-bootstrap and $BIN/$AGENT-attach"
cat > "$BIN/$AGENT-bootstrap" <<EOF
#!/bin/bash
# Paste the /loop prompt into the running session (the runner also auto-loads it
# ~25s after start; use this to re-arm after a crash or a manual /clear).
set -euo pipefail
source "$WORKSPACE/agent.env"
tmux has-session -t "\$SESSION" 2>/dev/null || { echo "ERROR: session '\$SESSION' not running" >&2; exit 1; }
[ -f "\$BOOTSTRAP_FILE" ] || { echo "ERROR: prompt missing at \$BOOTSTRAP_FILE" >&2; exit 1; }
tmux load-buffer  -t "\$SESSION" -b "\$AGENT-boot" "\$BOOTSTRAP_FILE"
tmux paste-buffer -t "\$SESSION" -b "\$AGENT-boot"
sleep 1
tmux send-keys    -t "\$SESSION" Enter
tmux delete-buffer -b "\$AGENT-boot" 2>/dev/null || true
echo "loop prompt loaded into \$AGENT."
EOF
cat > "$BIN/$AGENT-attach" <<EOF
#!/bin/bash
# attach | status | restart | logs | model — detach from an attached session with Ctrl-B then d
set -euo pipefail
source "$WORKSPACE/agent.env"
case "\${1:-attach}" in
  attach)  exec tmux attach -t "\$SESSION" ;;
  status)  for u in "\$AGENT-claude.service" "\$AGENT-nudger.service" "\$AGENT-listener.service" "\$AGENT-liveness.timer"; do
             [ -f "\$HOME/.config/systemd/user/\$u" ] || continue
             printf '  %-30s %s\n' "\$u" "\$(systemctl --user is-active "\$u" 2>/dev/null | head -1)"; done
           tmux has-session -t "\$SESSION" 2>/dev/null && echo "  tmux session: alive" || echo "  tmux session: MISSING"
           echo "  provider: \$CHAT_PROVIDER"
           echo "  model: \$(AGENT_ENV="$WORKSPACE/agent.env" "$WORKSPACE/scripts/model.sh" active)" ;;
  restart) if [ "\$SUPERVISOR" = container ]; then tmux kill-session -t "\$SESSION"
           else systemctl --user restart "\$AGENT-claude.service"; fi
           echo "restarted; prompt auto-loads shortly after the session returns" ;;
  logs)    [ "\$SUPERVISOR" = systemd ] || { echo "logs go to the container: run 'docker compose logs -f' on the host" >&2; exit 1; }
           exec journalctl --user -u "\$AGENT-claude.service" -u "\$AGENT-liveness.service" -n 100 -f ;;
  model)   shift; AGENT_ENV="$WORKSPACE/agent.env" exec "$WORKSPACE/scripts/model.sh" "\$@" ;;
  *)       echo "usage: \$AGENT-attach {attach|status|restart|logs|model [profile|auto]}" >&2; exit 1 ;;
esac
EOF
chmod 0755 "$BIN/$AGENT-bootstrap" "$BIN/$AGENT-attach"
chmod 0755 "$WORKSPACE/scripts"/{claude.sh,run.sh,nudger.sh,watchdog.sh,notify.sh,typing.sh,claude-state.sh,wake.sh,relogin.sh,model.sh}

# ── 9. the signal filter (provider-agnostic; works on the normalized envelope)
say "writing scripts/signal-filter.py"
cat > "$WORKSPACE/scripts/signal-filter.py" <<'SCRIPT'
#!/usr/bin/env python3
"""Read new events since the cursor and print ONLY what the agent must act on.

The queue is mostly firehose. An agent that reads it raw concludes "all quiet"
and misses the one message that mattered, so this filter is the ONLY sanctioned
way to read it. It advances the cursor itself; --peek inspects without advancing.

Provider-agnostic: it reads the NORMALIZED envelope that every listener writes,
so slack, discord and any producer you add all work identically here.

Tags: [OWNER-DM] [MENTION] [OWNER-CHAN] [INCIDENT] [JOB]
Exit 0 always; prints "(no new signal events)" when the queue is genuinely flat.
"""
import json, os, sys

env_path = os.environ.get("AGENT_ENV", os.path.expanduser("~/agent.env"))
ENV = {}
with open(env_path) as fh:
    for line in fh:
        line = line.rstrip("\n")
        if "=" in line and not line.startswith("#"):
            k, v = line.split("=", 1)
            ENV[k.strip()] = v

JSONL  = ENV.get("EVENT_JSONL", "/tmp/agent-events.jsonl")
CURSOR = ENV.get("CURSOR_FILE", "/tmp/agent-cursor.txt")
OWNER  = ENV.get("OWNER_ID", "")
SELF   = ENV.get("SELF_BOT_ID", "")
INCIDENT_CHANNELS = {c for c in ENV.get("INCIDENT_CHANNELS", "").split(",") if c}
OWNER_CHANNELS    = {c for c in ENV.get("OWNER_CHANNELS", "").split(",") if c}
peek = "--peek" in sys.argv

size = os.path.getsize(JSONL) if os.path.exists(JSONL) else 0
try:
    cur = int(open(CURSOR).read().strip() or 0)
except Exception:
    cur = 0
# A cursor past EOF means the file was rotated or truncated. Re-read from the
# start — treating it as "nothing new" silently drops everything after the
# rotation, and a count that drops to zero is the classic false all-clear.
if cur > size:
    cur = 0

out = []
if size > cur:
    with open(JSONL, "rb") as f:
        f.seek(cur)
        for raw in f.read().decode("utf-8", "replace").splitlines():
            try:
                d = json.loads(raw)
            except Exception:
                continue

            kind = d.get("kind", "message")
            ch   = d.get("channel", "")
            user = d.get("user", "")
            text = (d.get("text") or "")[:400]

            # Non-message producers (cron, webhooks) are always signal.
            if kind in ("job", "signal"):
                out.append(f"[JOB] {d.get('job', kind)} :: {json.dumps(d)[:300]}")
                continue

            # Drop our own echoes, or the agent answers itself forever.
            # Bot traffic is kept only in channels we were told to triage.
            if SELF and user == SELF:
                continue
            if d.get("is_bot") and ch not in INCIDENT_CHANNELS:
                continue

            tag = None
            if OWNER and user == OWNER and d.get("channel_type") == "dm":
                tag = "OWNER-DM"
            elif d.get("mentions_self"):
                tag = "MENTION"
            elif OWNER and user == OWNER and ch in OWNER_CHANNELS:
                tag = "OWNER-CHAN"
            elif ch in INCIDENT_CHANNELS:
                tag = "INCIDENT"
            if tag:
                thread = d.get("thread") or ""
                out.append(f"[{tag}] ch={ch} user={user}"
                           + (f" thread={thread}" if thread else "")
                           + f" :: {text}")

if not peek:
    with open(CURSOR, "w") as f:
        f.write(str(size))

print("\n".join(out) if out else "(no new signal events)")
SCRIPT
chmod 0755 "$WORKSPACE/scripts/signal-filter.py"

# ── 10. chat listeners (optional). Each writes the SAME normalized envelope.
if [ "$CHAT_PROVIDER" = "slack" ]; then
  say "writing scripts/slack-listener.mjs (Socket Mode -> normalized JSONL)"
  cat > "$WORKSPACE/scripts/slack-listener.mjs" <<'SCRIPT'
#!/usr/bin/env node
// Slack Socket Mode -> one NORMALIZED JSON object per line.
// No public URL, no inbound firewall rule, no API quota for receiving.
// Env: SLACK_APP_TOKEN (xapp-...), SELF_BOT_ID, EVENT_JSONL.
import fs from 'node:fs'
const APP_TOKEN = process.env.SLACK_APP_TOKEN
const OUT  = process.env.EVENT_JSONL || '/tmp/agent-events.jsonl'
const SELF = process.env.SELF_BOT_ID || ''
const TAG  = '[slack-listener]'
if (!APP_TOKEN?.startsWith('xapp-')) { console.error(`${TAG} FATAL: SLACK_APP_TOKEN missing/not xapp-`); process.exit(1) }
let ws = null, delay = 1000
const log = (lvl, m, x) => (lvl === 'error' || lvl === 'warn' ? console.error : console.log)(
  `${new Date().toISOString()} ${TAG} [${lvl}] ${m}${x ? ' ' + JSON.stringify(x) : ''}`)
const write = (r) => { try { fs.appendFileSync(OUT, JSON.stringify(r) + '\n') } catch (e) { log('error', 'append failed', { e: e.message }) } }

function normalize (e) {
  const text = e.text || ''
  return {
    ts: new Date().toISOString(),
    provider: 'slack',
    kind: 'message',
    channel: e.channel || '',
    // channel_type 'im' is Slack's DM marker; normalize it so the filter
    // never has to know provider-specific vocabulary.
    channel_type: e.channel_type === 'im' ? 'dm' : 'channel',
    user: e.user || e.bot_id || '',
    text,
    thread: e.thread_ts || e.ts || '',
    is_bot: Boolean(e.bot_id || e.subtype === 'bot_message'),
    mentions_self: SELF ? text.includes(`<@${SELF}>`) : false,
    raw: e,
  }
}

async function open () {
  const r = await fetch('https://slack.com/api/apps.connections.open',
    { method: 'POST', headers: { Authorization: `Bearer ${APP_TOKEN}` } })
  const d = await r.json()
  if (!d.ok) throw new Error(`apps.connections.open: ${d.error}`)
  // debug_reconnects gives a reconnect hint before Slack's ~30min recycle,
  // so we don't drop events in the gap.
  return d.url + (d.url.includes('?') ? '&' : '?') + 'debug_reconnects=true'
}
function retry (why) { log('info', `reconnect in ${delay}ms`, { why }); setTimeout(connect, delay); delay = Math.min(delay * 2, 60000) }
async function connect () {
  let url; try { url = await open() } catch (e) { log('error', 'open failed', { e: e.message }); return retry('open') }
  ws = new WebSocket(url)
  ws.addEventListener('open', () => { log('info', 'socket open'); delay = 1000 })
  ws.addEventListener('message', (ev) => {
    let m; try { m = JSON.parse(ev.data) } catch { return log('warn', 'non-json frame') }
    // Ack FIRST — Slack redelivers after ~3s if we ack after the disk write.
    if (m.envelope_id) { try { ws.send(JSON.stringify({ envelope_id: m.envelope_id })) } catch {} }
    if (m.type === 'hello') return log('info', 'hello', { n: m.num_connections })
    if (m.type === 'disconnect') { log('info', 'disconnect requested', { reason: m.reason }); try { ws.close() } catch {}; return }
    if (m.type === 'events_api' && m.payload?.event) return write(normalize(m.payload.event))
    if (m.type === 'slash_commands' || m.type === 'interactive') {
      return write({ ts: new Date().toISOString(), provider: 'slack', kind: m.type, raw: m.payload })
    }
  })
  ws.addEventListener('close', (e) => { log('warn', 'closed', { code: e.code }); retry('close') })
  ws.addEventListener('error', (e) => log('error', 'socket error', { m: e.message || String(e) }))
}
for (const sig of ['SIGTERM', 'SIGINT']) process.on(sig, () => { try { ws?.close() } catch {}; process.exit(0) })
connect()
SCRIPT
fi

if [ "$CHAT_PROVIDER" = "discord" ]; then
  say "writing scripts/discord-listener.mjs (Gateway -> normalized JSONL)"
  cat > "$WORKSPACE/scripts/discord-listener.mjs" <<'SCRIPT'
#!/usr/bin/env node
// Discord Gateway -> one NORMALIZED JSON object per line, identical in shape to
// the Slack listener's output. Env: DISCORD_BOT_TOKEN, SELF_BOT_ID, EVENT_JSONL.
//
// REQUIRES the MESSAGE CONTENT INTENT enabled in the Discord developer portal.
// Without it every message arrives with an empty `content` — traffic the agent
// can see but cannot read, which looks exactly like a parsing bug.
import fs from 'node:fs'
const TOKEN = process.env.DISCORD_BOT_TOKEN
const OUT   = process.env.EVENT_JSONL || '/tmp/agent-events.jsonl'
const SELF  = process.env.SELF_BOT_ID || ''
const TAG   = '[discord-listener]'
// GUILDS(1<<0) | GUILD_MESSAGES(1<<9) | DIRECT_MESSAGES(1<<12) | MESSAGE_CONTENT(1<<15)
const INTENTS = 1 | (1 << 9) | (1 << 12) | (1 << 15)
if (!TOKEN) { console.error(`${TAG} FATAL: DISCORD_BOT_TOKEN missing`); process.exit(1) }

let ws = null, seq = null, hb = null, sessionId = null, resumeUrl = null, delay = 1000
const selfRoles = new Set()
const noteRole = (r) => { if (SELF && r?.tags?.bot_id === SELF) selfRoles.add(r.id) }
const log = (lvl, m, x) => (lvl === 'error' || lvl === 'warn' ? console.error : console.log)(
  `${new Date().toISOString()} ${TAG} [${lvl}] ${m}${x ? ' ' + JSON.stringify(x) : ''}`)
const write = (r) => { try { fs.appendFileSync(OUT, JSON.stringify(r) + '\n') } catch (e) { log('error', 'append failed', { e: e.message }) } }

function normalize (msg) {
  const text = msg.content || ''
  const mentioned = SELF
    ? (msg.mentions || []).some((u) => u.id === SELF) || text.includes(`<@${SELF}>`)
      || (msg.mention_roles || []).some((id) => selfRoles.has(id))
    : false
  return {
    ts: new Date().toISOString(),
    provider: 'discord',
    kind: 'message',
    channel: msg.channel_id || '',
    // No guild_id on a MESSAGE_CREATE means it arrived in a DM.
    channel_type: msg.guild_id ? 'channel' : 'dm',
    user: msg.author?.id || '',
    text,
    thread: msg.message_reference?.message_id || '',
    is_bot: Boolean(msg.author?.bot),
    mentions_self: mentioned,
    raw: msg,
  }
}

function send (op, d) { try { ws.send(JSON.stringify({ op, d })) } catch (e) { log('warn', 'send failed', { op, e: e.message }) } }
function startHeartbeat (ms) {
  clearInterval(hb)
  // Discord closes the socket if we miss heartbeats; jitter the first one as
  // the docs require so a fleet of bots doesn't thunder together.
  hb = setInterval(() => send(1, seq), ms)
}
function retry (why) {
  clearInterval(hb)
  log('info', `reconnect in ${delay}ms`, { why })
  setTimeout(connect, delay)
  delay = Math.min(delay * 2, 60000)
}

async function gatewayUrl () {
  if (resumeUrl) return resumeUrl
  const r = await fetch('https://discord.com/api/v10/gateway')
  const d = await r.json()
  if (!d.url) throw new Error('no gateway url')
  return d.url
}

async function connect () {
  let base
  try { base = await gatewayUrl() } catch (e) { log('error', 'gateway lookup failed', { e: e.message }); return retry('gateway') }
  ws = new WebSocket(`${base}?v=10&encoding=json`)

  ws.addEventListener('open', () => log('info', 'socket open'))
  ws.addEventListener('message', (ev) => {
    let m; try { m = JSON.parse(ev.data) } catch { return log('warn', 'non-json frame') }
    if (m.s !== null && m.s !== undefined) seq = m.s

    switch (m.op) {
      case 10: // HELLO
        startHeartbeat(m.d.heartbeat_interval)
        if (sessionId && resumeUrl) {
          log('info', 'resuming session')
          send(6, { token: TOKEN, session_id: sessionId, seq })
        } else {
          send(2, { token: TOKEN, intents: INTENTS, properties: { os: 'linux', browser: 'semperwake', device: 'semperwake' } })
        }
        return
      case 11: return                  // heartbeat ack
      case 1:  return send(1, seq)     // server asked for a heartbeat
      case 7:                          // RECONNECT
        log('info', 'reconnect requested'); try { ws.close() } catch {}; return
      case 9:                          // INVALID SESSION — cannot resume
        log('warn', 'invalid session; starting fresh')
        sessionId = null; resumeUrl = null
        try { ws.close() } catch {}; return
      case 0:                          // DISPATCH
        if (m.t === 'READY') {
          sessionId = m.d.session_id
          resumeUrl = m.d.resume_gateway_url
          delay = 1000
          log('info', 'ready', { user: m.d.user?.username, id: m.d.user?.id })
          if (SELF && m.d.user?.id && SELF !== m.d.user.id) {
            log('warn', 'SELF_BOT_ID does not match the logged-in bot id — mention detection and echo-dropping will not work', { configured: SELF, actual: m.d.user.id })
          }
          return
        }
        if (m.t === 'MESSAGE_CREATE') return write(normalize(m.d))
        if (m.t === 'GUILD_CREATE') return (m.d.roles || []).forEach(noteRole)
        if (m.t === 'GUILD_ROLE_CREATE' || m.t === 'GUILD_ROLE_UPDATE') return noteRole(m.d.role)
        return
    }
  })
  ws.addEventListener('close', (e) => { log('warn', 'closed', { code: e.code, reason: e.reason || '' }); retry('close') })
  ws.addEventListener('error', (e) => log('error', 'socket error', { m: e.message || String(e) }))
}
for (const sig of ['SIGTERM', 'SIGINT']) process.on(sig, () => { clearInterval(hb); try { ws?.close() } catch {}; process.exit(0) })
connect()
SCRIPT
fi

# A container has no systemd to hand these to: docker/entrypoint.sh starts and
# restarts the scripts generated above, and Docker restarts the container.
if [ "$SUPERVISOR" = container ]; then
  say "installed for container supervision (provider: $CHAT_PROVIDER)"
  exit 0
fi

# ── 11. systemd units
say "installing systemd user units"
cat > "$UN/$AGENT-claude.service" <<EOF
[Unit]
Description=$AGENT — always-on headless Claude Code session
Documentation=file:$WORKSPACE/scripts/run.sh
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
# Runs synchronously: the wrapper blocks until the tmux session dies, so
# Restart=always supervises the real claude lifetime rather than a forked shell.
Environment=AGENT_ENV=$WORKSPACE/agent.env
Environment=HOME=$HOME
Environment=PATH=$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin
ExecStart=$WORKSPACE/scripts/run.sh
ExecStop=/usr/bin/tmux kill-session -t $SESSION
WorkingDirectory=$WORKSPACE
Restart=always
RestartSec=30
TimeoutStopSec=20
KillMode=mixed
SyslogIdentifier=$AGENT-claude

[Install]
WantedBy=default.target
EOF

cat > "$UN/$AGENT-liveness.service" <<EOF
[Unit]
Description=$AGENT liveness watchdog (self-heal + alert)
After=$AGENT-claude.service

[Service]
Type=oneshot
Environment=AGENT_ENV=$WORKSPACE/agent.env
Environment=HOME=$HOME
Environment=PATH=$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin
ExecStart=$WORKSPACE/scripts/watchdog.sh
SyslogIdentifier=$AGENT-liveness
EOF
cat > "$UN/$AGENT-liveness.timer" <<EOF
[Unit]
Description=Run $AGENT watchdog every 2 minutes

[Timer]
OnBootSec=90
OnUnitActiveSec=120
AccuracySec=15
Unit=$AGENT-liveness.service

[Install]
WantedBy=timers.target
EOF

if [ "$CHAT_PROVIDER" != "none" ]; then
LISTENER="$WORKSPACE/scripts/$CHAT_PROVIDER-listener.mjs"
cat > "$UN/$AGENT-listener.service" <<EOF
[Unit]
Description=$AGENT $CHAT_PROVIDER listener (events -> normalized JSONL)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=$WORKSPACE/agent.env
ExecStart=$(command -v node) $LISTENER
WorkingDirectory=$WORKSPACE
Restart=always
RestartSec=5
SyslogIdentifier=$AGENT-listener

[Install]
WantedBy=default.target
EOF
cat > "$UN/$AGENT-nudger.service" <<EOF
[Unit]
Description=$AGENT nudger — instant tmux wake on actionable events
Documentation=file:$WORKSPACE/scripts/nudger.sh
# Hard requirements: no listener = nothing to watch; no session = nowhere to
# nudge. Requires= (not Wants=) so we fail closed rather than run blind.
Requires=$AGENT-listener.service $AGENT-claude.service
After=$AGENT-listener.service $AGENT-claude.service

[Service]
Type=simple
Environment=AGENT_ENV=$WORKSPACE/agent.env
Environment=HOME=$HOME
Environment=PATH=$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin
ExecStart=$WORKSPACE/scripts/nudger.sh
WorkingDirectory=$HOME
Restart=always
RestartSec=5
SyslogIdentifier=$AGENT-nudger

[Install]
WantedBy=default.target
EOF
fi

# ── 12. enable
say "daemon-reload + enable"
systemctl --user daemon-reload
systemctl --user enable --now "$AGENT-claude.service"
sleep 2
if [ "$CHAT_PROVIDER" != "none" ]; then
  systemctl --user enable --now "$AGENT-listener.service"
  systemctl --user enable --now "$AGENT-nudger.service"
fi
systemctl --user enable --now "$AGENT-liveness.timer"

echo
say "state:"
for u in "$AGENT-claude.service" "$AGENT-listener.service" "$AGENT-nudger.service" "$AGENT-liveness.timer"; do
  [ -f "$UN/$u" ] || continue
  printf '  %-30s %s\n' "$u" "$(systemctl --user is-active "$u" 2>/dev/null | head -1)"
done
printf '  %-30s %s\n' "chat provider" "$CHAT_PROVIDER"
cat <<EOF

Done. The loop prompt auto-loads into the session in ~25s.

  $AGENT-attach status      what is up
  $AGENT-attach             watch it think live (detach: Ctrl-B then d)
  $AGENT-attach logs        follow the journal
  $AGENT-bootstrap          re-arm the loop by hand

NEXT — do these two things or the agent is a shell with no brain:
  1. EDIT $WORKSPACE/BOOTSTRAP-PROMPT.txt and replace every <PLACEHOLDER>.
     Then run: $AGENT-bootstrap
  2. Fill $WORKSPACE/MEMORY.md and INSTINCTS.md. An agent with no memory
     re-derives its own rules every restart and gets them wrong differently each time.
EOF
