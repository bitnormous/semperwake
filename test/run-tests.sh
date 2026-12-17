#!/bin/bash
# run-tests.sh — hermetic test suite.
#
# Stubs tmux, systemctl, loginctl, claude and curl, runs the installer into a
# throwaway HOME, and asserts real behaviour. Touches NOTHING on your system:
# no systemd units, no network, no tmux sessions, no files outside the sandbox.
# Section 12 asserts that.
#
#   ./test/run-tests.sh          run everything
#   KEEP=1 ./test/run-tests.sh   keep the sandbox for inspection
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/semperwake-test.XXXXXX")"
STUB="$SANDBOX/stub"
PASS=0; FAIL=0

green() { printf '\033[32m%s\033[0m' "$1"; }
red()   { printf '\033[31m%s\033[0m' "$1"; }
ok()    { PASS=$((PASS+1)); printf '  %s %s\n' "$(green ✓)" "$1"; }
bad()   { FAIL=$((FAIL+1)); printf '  %s %s\n' "$(red ✗)" "$1"; [ -n "${2:-}" ] && printf '      %s\n' "$2"; }

assert_eq()       { [ "$2" = "$3" ] && ok "$1" || bad "$1" "expected '$3', got '$2'"; }
assert_contains() { printf '%s' "$2" | grep -qF -- "$3" && ok "$1" || bad "$1" "missing: $3"; }
assert_lacks()    { printf '%s' "$2" | grep -qF -- "$3" && bad "$1" "should not contain: $3" || ok "$1"; }
assert_file()     { [ -f "$2" ] && ok "$1" || bad "$1" "no such file: $2"; }
assert_nofile()   { [ ! -f "$2" ] && ok "$1" || bad "$1" "should not exist: $2"; }
section()         { printf '\n\033[1m%s\033[0m\n' "$1"; }

cleanup() { [ -n "${KEEP:-}" ] && { echo "sandbox kept: $SANDBOX"; return; }; rm -rf "$SANDBOX"; }
trap cleanup EXIT

# ───────────────────────── stubs ─────────────────────────
mkdir -p "$STUB"
cat > "$STUB/tmux" <<'EOF'
#!/bin/bash
case "$1" in
  has-session)   [ -z "${FAKE_NO_SESSION:-}" ] ;;
  kill-session)  echo "kill-session" >> "${TMUX_LOG:-/dev/null}" ;;
  # A session id from FAKE_SESSION_ID_FILE, so a test can end the session mid-run.
  display-message) case "$*" in
                     *session_id*) if [ -n "${FAKE_SESSION_ID_FILE:-}" ]; then cat "$FAKE_SESSION_ID_FILE"; else echo '$1'; fi ;;
                     *) echo "${FAKE_SESSION_CREATED:-}" ;;
                   esac ;;
  # FAKE_SCREENS is a directory of numbered screens: each Enter moves on to the
  # next one that exists, so a test can walk through a sequence like /login.
  capture-pane)  if [ -n "${FAKE_SCREENS:-}" ]; then cat "$FAKE_SCREENS/$(cat "$FAKE_SCREENS/at" 2>/dev/null || echo 1)"
                 else printf '%s' "${FAKE_PANE:-agent loop queue cursor idle}"; fi ;;
  send-keys)     echo "${*:4}" >> "${SENDKEYS_LOG:?}"
                 if [ -n "${FAKE_SCREENS:-}" ] && [ "${!#}" = Enter ]; then
                   n=$(( $(cat "$FAKE_SCREENS/at" 2>/dev/null || echo 1) + 1 ))
                   [ -f "$FAKE_SCREENS/$n" ] && echo "$n" > "$FAKE_SCREENS/at"
                 fi; exit 0 ;;
  list-clients)  [ -n "${FAKE_ATTACHED:-}" ] && echo client ; exit 0 ;;
  load-buffer)   cat "${!#}" >> "${PASTE_LOG:-/dev/null}" ;;
  *)             exit 0 ;;
esac
EOF
cat > "$STUB/systemctl" <<'EOF'
#!/bin/bash
for a in "$@"; do [ "$a" = "is-active" ] && { echo active; exit 0; }; done
[ "${1:-}" = "--user" ] && [ "${2:-}" = "show-environment" ] && exit 0
echo "$*" >> "${SYSTEMCTL_LOG:-/dev/null}"
exit 0
EOF
printf '#!/bin/bash\nexit 0\n' > "$STUB/loginctl"
# docker records every call. A few answer from FAKE_* variables, so a test can stage a
# running agent, current or out of date: FAKE_RUNNING is its container id, FAKE_CONTAINER
# its "<settings hash> <image id>", FAKE_CONFIG_HASH the hash Compose would give it now,
# and FAKE_IMAGE the tagged image's "<id> <source label>".
cat > "$STUB/docker" <<'EOF'
#!/bin/bash
echo "AGENT=${AGENT:-} $* SUM=${SEMPERWAKE_ENV_SUM:-}" >> "${DOCKER_LOG:-/dev/null}"
case "$*" in
  build\ *)            echo sha256:newimage ;;
  "ps -q --filter"*)   printf '%s\n' ${FAKE_PS_IDS:-} ;;
  *" ps -q "*)         echo "${FAKE_RUNNING:-}" ;;
  *"config --hash"*)   echo "agent ${FAKE_CONFIG_HASH:-hash1}" ;;
  "image inspect"*)    echo "${FAKE_IMAGE:-}" ;;
  "ps --filter"*)      echo "${FAKE_PS_STATUS:-}" ;;
  *compose.project*)   printf '%s\n' "${FAKE_PROJECTS:-}" ;;
  inspect\ *)          echo "${FAKE_CONTAINER:-}" ;;
esac
exit 0
EOF
printf '#!/bin/bash\nexit 0\n' > "$STUB/claude"
# curl must never reach the network. Record the call, return a plausible body
# for both providers' DM-resolution endpoints and for a post. CURL_POST_BODY
# overrides the reply to a post, so tests can stage a refusal.
cat > "$STUB/curl" <<'EOF'
#!/bin/bash
echo "$*" >> "${CURL_LOG:-/dev/null}"
case "$*" in
  *users/@me/channels*)  echo '{"id":"DISCORDDM"}' ;;
  *conversations.open*)  echo '{"ok":true,"channel":{"id":"SLACKDM"}}' ;;
  *)
    if [ -n "${CURL_POST_BODY:-}" ]; then printf '%s\n' "$CURL_POST_BODY"; exit 0; fi
    case "$*" in
      *channels/*/messages*) echo '{"id":"MSG1"}' ;;
      *)                     echo '{"ok":true}' ;;
    esac ;;
esac
EOF
chmod +x "$STUB"/*

run_install() { # run_install <home> <agent> [extra env...]
  local home="$1" agent="$2"; shift 2
  env -i HOME="$home" PATH="$STUB:/usr/local/bin:/usr/bin:/bin" \
      AGENT="$agent" WORKSPACE="$home/$agent" STATE_DIR="$SANDBOX/state-$agent" \
      ENV_FILE="${TEST_ENV_FILE:-/nonexistent}" "$@" \
      bash "$REPO/install.sh" 2>&1
}

# ═════════════════════════ 1. syntax ═════════════════════════
section "1. Syntax and packaging"
bash -n "$REPO/install.sh"       && ok "install.sh parses"     || bad "install.sh parses"
bash -n "$0"                     && ok "run-tests.sh parses"   || bad "run-tests.sh parses"
assert_file "prompt template present"  "$REPO/prompts/BOOTSTRAP-PROMPT.txt"
assert_file ".env.example shipped"     "$REPO/.env.example"
grep -q '^\.env$' "$REPO/.gitignore"   && ok ".env is gitignored" || bad ".env is gitignored"
# .env.example must never ship a populated secret
# A value ending in "..." is a placeholder, such as sk-ant-api03-...
grep -E '^#?(SLACK_BOT_TOKEN|SLACK_APP_TOKEN|DISCORD_BOT_TOKEN|ANTHROPIC_API_KEY|CLAUDE_CODE_OAUTH_TOKEN|DEEPSEEK_API_KEY)=.+' "$REPO/.env.example" \
  | grep -qvE '\.\.\.$' \
  && bad ".env.example carries no real tokens" || ok ".env.example carries no real tokens"
# every var the installer reads should be documented in .env.example
for v in AGENT CHAT_PROVIDER OWNER_ID SELF_BOT_ID OWNER_CHANNELS INCIDENT_CHANNELS \
         IDLE_STALL_SECS NUDGE_COOLDOWN_SECONDS TYPING_MAX_SECS \
         USAGE_LIMIT_RETRY_SECS API_ERROR_WAKE_SECS API_ERROR_ALERT_AFTER \
         SLACK_APP_TOKEN SLACK_BOT_TOKEN DISCORD_BOT_TOKEN ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN \
         DEEPSEEK_API_KEY DEEPSEEK_MODEL MODEL_CHAIN; do
  grep -qE "^#?$v=" "$REPO/.env.example" || bad "$v documented in .env.example"
done
ok "all config vars documented in .env.example"
# Every model profile has what claude.sh and model.sh rely on, documents what it
# reads, and parses in the bash 3.2 that `semperwake check` sources it with.
for f in "$REPO"/providers/*.sh; do
  p="$(basename "$f" .sh)"
  R="$(bash -c 'LABEL= ENDPOINT= SECRETS= SETTINGS=; source "$1" && [ -n "$LABEL" ] && [ -n "$ENDPOINT" ] \
        && declare -F env_for_claude >/dev/null && echo "$SECRETS $SETTINGS"' _ "$f")" \
    && ok "profile $p has LABEL, ENDPOINT and env_for_claude" || bad "profile $p has LABEL, ENDPOINT and env_for_claude"
  for v in $R; do
    grep -qE "^#?${v%%=*}=" "$REPO/.env.example" || bad "${v%%=*} ($p) documented in .env.example"
  done
  grep -qE 'mapfile|readarray|declare -A|,,\}|\^\^\}' "$f" && bad "profile $p avoids bash 4 syntax" || ok "profile $p avoids bash 4 syntax"
done
grep -q '^COPY providers/ ' "$REPO/Dockerfile" && grep -qx '!providers/' "$REPO/.dockerignore" \
  && ok "the profiles are copied into the image" || bad "the profiles are copied into the image"

# ═════════════════════════ 2. tier 1 ═════════════════════════
section "2. Tier 1 install (CHAT_PROVIDER=none)"
HDEFAULT="$SANDBOX/default"; mkdir -p "$HDEFAULT"
OUT="$(env -i HOME="$HDEFAULT" PATH="$STUB:/usr/local/bin:/usr/bin:/bin" \
      WORKSPACE="$HDEFAULT/semp" STATE_DIR="$SANDBOX/state-semp" \
      ENV_FILE=/nonexistent bash "$REPO/install.sh" 2>&1)"
assert_contains "default installer completes" "$OUT" "Done."
assert_file "default agent is semp" "$HDEFAULT/semp/agent.env"

H1="$SANDBOX/h1"; mkdir -p "$H1"
OUT="$(run_install "$H1" solo)"
assert_contains "installer completes"  "$OUT" "Done."
assert_file "agent.env written"        "$H1/solo/agent.env"
assert_file "prompt installed"         "$H1/solo/BOOTSTRAP-PROMPT.txt"
assert_file "runner"                   "$H1/solo/scripts/run.sh"
assert_file "nudger"                   "$H1/solo/scripts/nudger.sh"
assert_file "watchdog"                 "$H1/solo/scripts/watchdog.sh"
assert_file "notify"                   "$H1/solo/scripts/notify.sh"
assert_file "relogin"                  "$H1/solo/scripts/relogin.sh"
assert_file "signal filter"            "$H1/solo/scripts/signal-filter.py"
assert_file "MEMORY.md seeded"         "$H1/solo/MEMORY.md"
assert_file "bootstrap helper"         "$H1/.local/bin/solo-bootstrap"
assert_file "attach helper"            "$H1/.local/bin/solo-attach"
assert_file "claude unit"              "$H1/.config/systemd/user/solo-claude.service"
assert_file "liveness timer"           "$H1/.config/systemd/user/solo-liveness.timer"
assert_nofile "NO listener unit"       "$H1/.config/systemd/user/solo-listener.service"
assert_nofile "NO nudger unit"         "$H1/.config/systemd/user/solo-nudger.service"
assert_nofile "NO listener script"     "$H1/solo/scripts/slack-listener.mjs"

for f in claude.sh run.sh nudger.sh watchdog.sh notify.sh typing.sh claude-state.sh wake.sh relogin.sh; do
  bash -n "$H1/solo/scripts/$f" && ok "generated $f parses" || bad "generated $f parses"
done
bash -n "$H1/.local/bin/solo-bootstrap" && ok "solo-bootstrap parses" || bad "solo-bootstrap parses"
bash -n "$H1/.local/bin/solo-attach"    && ok "solo-attach parses"    || bad "solo-attach parses"
python3 -m py_compile "$H1/solo/scripts/signal-filter.py" 2>/dev/null \
  && ok "signal-filter.py compiles" || bad "signal-filter.py compiles"

P="$H1/solo/BOOTSTRAP-PROMPT.txt"
assert_eq "installer placeholders substituted" \
  "$(grep -c '<WORKSPACE>\|<AGENT_NAME>\|<EVENT_JSONL>\|<CURSOR_FILE>\|<SESSION>' "$P")" "0"
grep -q 'solo/IDENTITY.md' "$P" && ok "prompt reads the agent's profile" || bad "prompt reads the agent's profile"
grep -q '<OWNER_NAME>' "$P" && ok "human-fill placeholders preserved" || bad "human-fill placeholders preserved"
grep -q hasTrustDialogAccepted "$H1/.claude.json" && ok "workspace pre-trusted" || bad "workspace pre-trusted"
assert_eq "agent.env is mode 600" "$(stat -c '%a' "$H1/solo/agent.env")" "600"

# ═════════════════════════ 3. .env loading ═════════════════════════
section "3. Config via .env"
H3="$SANDBOX/h3"; mkdir -p "$H3"
ENVF="$SANDBOX/test.env"
cat > "$ENVF" <<EOF
# a comment, and a blank line follow

AGENT=envagent
CHAT_PROVIDER=none
IDLE_STALL_SECS=1234
NUDGE_COOLDOWN_SECONDS=7
TYPING_MAX_SECS=45
OWNER_ID=UFROMENV
OWNER_CHANNELS=CONE,CTWO
QUOTED_VALUE="with quotes"
EOF
OUT="$(env -i HOME="$H3" PATH="$STUB:/usr/local/bin:/usr/bin:/bin" \
       ENV_FILE="$ENVF" WORKSPACE="$H3/envagent" STATE_DIR="$SANDBOX/state-envagent" \
       bash "$REPO/install.sh" 2>&1)"
assert_contains "install from .env completes" "$OUT" "Done."
assert_file "agent named from .env" "$H3/envagent/agent.env"
AE="$(cat "$H3/envagent/agent.env" 2>/dev/null)"
assert_contains ".env IDLE_STALL_SECS applied"  "$AE" "IDLE_STALL_SECS=1234"
assert_contains ".env NUDGE_COOLDOWN applied"   "$AE" "NUDGE_COOLDOWN_SECONDS=7"
assert_contains ".env TYPING_MAX_SECS applied"  "$AE" "TYPING_MAX_SECS=45"
assert_contains ".env OWNER_ID applied"         "$AE" "OWNER_ID=UFROMENV"
assert_contains ".env OWNER_CHANNELS applied"   "$AE" "OWNER_CHANNELS=CONE,CTWO"
assert_lacks    "comments not parsed as vars"   "$AE" "a comment"
assert_contains ".env empty API key recorded" "$AE" "ANTHROPIC_API_KEY="
python3 -c 'import json,sys; sys.exit("customApiKeyResponses" in json.load(open(sys.argv[1])))' \
  "$H3/.claude.json" && ok "no API key, nothing approved" || bad "no API key, nothing approved"

# A model API key must reach agent.env and be approved, or claude stops on its
# "use this API key?" screen. A key the human once rejected must be un-rejected.
HK="$SANDBOX/hk"; mkdir -p "$HK"
KEY=sk-ant-api03-fake0000000000000000000000000000
KTAIL="${KEY: -20}"
printf '{"customApiKeyResponses":{"approved":["other-key-tail-0000"],"rejected":["%s"]}}' "$KTAIL" > "$HK/.claude.json"
OUT="$(run_install "$HK" keyed ANTHROPIC_API_KEY="  $KEY " CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-fake)"
assert_contains "install with an API key completes" "$OUT" "Done."
AE="$(cat "$HK/keyed/agent.env" 2>/dev/null)"
assert_contains "API key reaches agent.env"     "$AE" "ANTHROPIC_API_KEY=$KEY"
assert_contains "OAuth token reaches agent.env" "$AE" "CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-fake"
R="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["customApiKeyResponses"]; print(r["approved"], r["rejected"])' "$HK/.claude.json")"
assert_eq "API key approved by its last 20 chars, rejection cleared" "$R" "['other-key-tail-0000', '$KTAIL'] []"
grep -q hasTrustDialogAccepted "$HK/.claude.json" && ok "approval keeps the trust setting" || bad "approval keeps the trust setting"
run_install "$HK" keyed ANTHROPIC_API_KEY="$KEY" CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-fake >/dev/null
assert_eq "re-install approves the key once" \
  "$(grep -o "$KTAIL" "$HK/.claude.json" | wc -l | tr -d ' ')" "1"

# The pane's launcher must export the credential and nothing else from agent.env.
printf '#!/bin/bash\nenv\n' > "$SANDBOX/fake-claude"; chmod +x "$SANDBOX/fake-claude"
sed "s|^CLAUDE_BIN=.*|CLAUDE_BIN=$SANDBOX/fake-claude|; s|^SLACK_BOT_TOKEN=.*|SLACK_BOT_TOKEN=xoxb-fake|" \
  "$HK/keyed/agent.env" > "$SANDBOX/keyed.env"
R="$(env -i PATH=/usr/bin:/bin bash "$HK/keyed/scripts/claude.sh" "$SANDBOX/keyed.env" 2>&1)"
assert_contains "launcher exports the API key"     "$R" "ANTHROPIC_API_KEY=$KEY"
# claude prefers an API key to a subscription token, so without MODEL_CHAIN the key's
# profile is the one used, and only its own credential goes with it.
assert_lacks "with both, the token stays with its own profile" "$R" "CLAUDE_CODE_OAUTH_TOKEN"
assert_lacks "launcher keeps bot tokens from claude" "$R" "xoxb-fake"
assert_contains "launcher starts claude in the workspace" "$R" "PWD=$HK/keyed"
# Files, not <(...): model.sh reads agent.env again after claude.sh, and a pipe reads once.
sed "s|^CLAUDE_BIN=.*|CLAUDE_BIN=$SANDBOX/fake-claude|" "$H3/envagent/agent.env" > "$SANDBOX/envagent.env"
R="$(env -i PATH=/usr/bin:/bin bash "$H3/envagent/scripts/claude.sh" "$SANDBOX/envagent.env" 2>&1)"
assert_lacks "no key, no empty key exported" "$R" "ANTHROPIC_API_KEY"
assert_lacks "no DeepSeek key, Anthropic's endpoint" "$R" "ANTHROPIC_BASE_URL"

# A DeepSeek key points claude at DeepSeek. An Anthropic credential must never go
# with it, even when the environment already holds one, as it does in Docker.
OUT="$(run_install "$HK" deep DEEPSEEK_API_KEY=" sk-deepfake0000 " ANTHROPIC_API_KEY="$KEY")"
assert_contains "install with a DeepSeek key completes" "$OUT" "Done."
assert_contains "install names the DeepSeek model" "$OUT" "model: DeepSeek (deepseek-flash[1m])"
assert_contains "install says the Anthropic key is unused" "$OUT" "the Anthropic credential is not used"
AE="$(cat "$HK/deep/agent.env" 2>/dev/null)"
assert_contains "DeepSeek key reaches agent.env, trimmed" "$AE" "DEEPSEEK_API_KEY=sk-deepfake0000"
assert_contains "DeepSeek model defaults to flash"   "$AE" "DEEPSEEK_MODEL=deepseek-flash[1m]"
sed "s|^CLAUDE_BIN=.*|CLAUDE_BIN=$SANDBOX/fake-claude|" "$HK/deep/agent.env" > "$SANDBOX/deep.env"
R="$(env -i PATH=/usr/bin:/bin ANTHROPIC_API_KEY="$KEY" CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-fake \
       bash "$HK/deep/scripts/claude.sh" "$SANDBOX/deep.env" 2>&1)"
assert_contains "DeepSeek: launcher sets DeepSeek's endpoint" "$R" "ANTHROPIC_BASE_URL=https://api.deepseek.com/anthropic"
assert_contains "DeepSeek: key sent as the bearer token" "$R" "ANTHROPIC_AUTH_TOKEN=sk-deepfake0000"
assert_contains "DeepSeek: main model"     "$R" "ANTHROPIC_MODEL=deepseek-flash[1m]"
assert_contains "DeepSeek: opus alias"     "$R" "ANTHROPIC_DEFAULT_OPUS_MODEL=deepseek-flash[1m]"
assert_contains "DeepSeek: background model" "$R" "ANTHROPIC_DEFAULT_HAIKU_MODEL=deepseek-flash"
assert_contains "DeepSeek: subagent model" "$R" "CLAUDE_CODE_SUBAGENT_MODEL=deepseek-flash"
assert_lacks "DeepSeek: Anthropic key withheld" "$R" "ANTHROPIC_API_KEY"
assert_lacks "DeepSeek: OAuth token withheld"   "$R" "CLAUDE_CODE_OAUTH_TOKEN"
sed 's/^DEEPSEEK_MODEL=.*/DEEPSEEK_MODEL=deepseek-v4-pro/' "$SANDBOX/deep.env" > "$SANDBOX/deep-pro.env"
R="$(env -i PATH=/usr/bin:/bin bash "$HK/deep/scripts/claude.sh" "$SANDBOX/deep-pro.env" 2>&1)"
assert_contains "DEEPSEEK_MODEL picks the main model" "$R" "ANTHROPIC_MODEL=deepseek-v4-pro"
assert_contains "DEEPSEEK_MODEL keeps a fast background model" "$R" "ANTHROPIC_DEFAULT_HAIKU_MODEL=deepseek-flash"

# ── Model profiles and MODEL_CHAIN ──
HM="$SANDBOX/hm"; mkdir -p "$HM"
AKEY=sk-ant-api03-multi0000000000000000000000; OKEY=sk-ant-oat01-multi0000; DKEY=sk-deepmulti0000
OUT="$(run_install "$HM" multi MODEL_CHAIN=" claude-login, claude-api,deepseek " \
        ANTHROPIC_API_KEY="$AKEY" CLAUDE_CODE_OAUTH_TOKEN="$OKEY" DEEPSEEK_API_KEY="$DKEY")"
assert_contains "install with a chain completes" "$OUT" "Done."
assert_contains "install names the chain and its home" "$OUT" "models: claude-login, claude-api, deepseek (the first is home)"
assert_lacks "a chain is not the DeepSeek-only setup" "$OUT" "is not used"
assert_contains "MODEL_CHAIN reaches agent.env without spaces" "$(cat "$HM/multi/agent.env")" "MODEL_CHAIN=claude-login,claude-api,deepseek"
assert_file "profiles are installed beside the scripts" "$HM/multi/scripts/providers/deepseek.sh"
bash -n "$HM/multi/scripts/model.sh" && ok "generated model.sh parses" || bad "generated model.sh parses"
OUT="$(run_install "$SANDBOX/hm2" typo MODEL_CHAIN=claude-login,claud-api 2>&1 || true)"
assert_contains "an unknown profile in MODEL_CHAIN is refused" "$OUT" "MODEL_CHAIN names 'claud-api'"

# In Docker every key in .env is in claude's environment already. Each profile must
# withhold the others' secrets and stray endpoint settings, and add back only its own.
# Every shipped profile is checked, so a new one is covered without a new test.
MS="$SANDBOX/state-multi"; MM="$MS/model"
ALLSECRETS=""
for f in "$REPO"/providers/*.sh; do ALLSECRETS="$ALLSECRETS $(bash -c 'SECRETS=; source "$1"; echo "$SECRETS"' _ "$f")"; done
SECRET_ENV=(); for v in $ALLSECRETS; do SECRET_ENV+=("$v=secret-$v-value"); done
run_install "$HM" every "${SECRET_ENV[@]}" >/dev/null
sed "s|^CLAUDE_BIN=.*|CLAUDE_BIN=$SANDBOX/fake-claude|" "$HM/every/agent.env" > "$SANDBOX/every.env"
for f in "$REPO"/providers/*.sh; do
  p="$(basename "$f" .sh)"; own=" $(bash -c 'SECRETS=; source "$1"; echo "$SECRETS"' _ "$f") "
  mkdir -p "$SANDBOX/state-every/model"; echo "$p" > "$SANDBOX/state-every/model/pin"
  R="$(env -i HOME="$HM" PATH=/usr/bin:/bin "${SECRET_ENV[@]}" ANTHROPIC_AUTH_TOKEN=stray-token \
         ANTHROPIC_BASE_URL=https://stray.invalid bash "$HM/every/scripts/claude.sh" "$SANDBOX/every.env" 2>&1)"
  assert_eq "claude.sh starts $p when it is chosen" "$(cat "$SANDBOX/state-every/model/active" 2>/dev/null)" "$p"
  assert_lacks "$p: no stray endpoint or token reaches claude" "$R" "stray"
  for v in $ALLSECRETS; do
    case "$own" in *" $v "*) continue ;; esac
    assert_lacks "$p: another profile's $v never reaches claude" "$R" "secret-$v-value"
  done
done

# The same, with real-looking keys, for what each shipped profile must send.
sed "s|^CLAUDE_BIN=.*|CLAUDE_BIN=$SANDBOX/fake-claude|" "$HM/multi/agent.env" > "$SANDBOX/multi.env"
launch() { # launch <profile> — the environment claude gets on <profile>
  mkdir -p "$MM"; echo "$1" > "$MM/pin"
  env -i HOME="$HM" PATH=/usr/bin:/bin ANTHROPIC_API_KEY="$AKEY" CLAUDE_CODE_OAUTH_TOKEN="$OKEY" \
      DEEPSEEK_API_KEY="$DKEY" bash "$HM/multi/scripts/claude.sh" "$SANDBOX/multi.env" 2>&1
  rm -f "$MM/pin"
}
assert_contains "claude-api sends its key"     "$(launch claude-api)"   "ANTHROPIC_API_KEY=$AKEY"
assert_contains "claude-token sends its token" "$(launch claude-token)" "CLAUDE_CODE_OAUTH_TOKEN=$OKEY"
R="$(launch deepseek)"
assert_contains "deepseek sends its key to DeepSeek" "$R" "ANTHROPIC_AUTH_TOKEN=$DKEY"
assert_contains "deepseek points claude at DeepSeek" "$R" "ANTHROPIC_BASE_URL=https://api.deepseek.com/anthropic"
R="$(launch claude-login)"
assert_lacks "claude-login leaves claude on its stored login" "$R" "ANTHROPIC_"

# The chain's first usable profile is picked. claude-login needs a stored login.
rm -rf "$MM"
R="$(env -i HOME="$HM" PATH=/usr/bin:/bin bash "$HM/multi/scripts/claude.sh" "$SANDBOX/multi.env" 2>&1)"
assert_eq "home is skipped while it has no login" "$(cat "$MM/active")" "claude-api"
mkdir -p "$HM/.claude"; echo '{"login":"one"}' > "$HM/.claude/.credentials.json"
env -i HOME="$HM" PATH=/usr/bin:/bin bash "$HM/multi/scripts/claude.sh" "$SANDBOX/multi.env" >/dev/null 2>&1
assert_eq "home is used once it has a login" "$(cat "$MM/active")" "claude-login"

# A switch continues the conversation on the same endpoint. claude --continue with
# nothing to continue exits 1 at once, which must start a new conversation, not loop.
cat > "$SANDBOX/cont-claude" <<'EOF'
#!/bin/bash
echo "claude $*" >> "$CONT_LOG"
case "$*" in *--continue*) exit "${CONT_RC:-1}" ;; esac
EOF
chmod +x "$SANDBOX/cont-claude"
sed "s|^CLAUDE_BIN=.*|CLAUDE_BIN=$SANDBOX/cont-claude|" "$HM/multi/agent.env" > "$SANDBOX/cont.env"
cont() { # cont <exit status of claude --continue> — how claude was started
  : > "$SANDBOX/cont.log"
  env -i HOME="$HM" PATH=/usr/bin:/bin CONT_LOG="$SANDBOX/cont.log" CONT_RC="$1" \
      bash "$HM/multi/scripts/claude.sh" "$SANDBOX/cont.env" >/dev/null 2>&1
  tr '\n' '|' < "$SANDBOX/cont.log"
}
printf 'continue\nnote\n' > "$MM/switch"
assert_eq "a switch on one endpoint continues the conversation" "$(cont 0)" \
  "claude --dangerously-skip-permissions --continue|"
assert_eq "with nothing to continue, a new conversation starts at once" "$(cont 1)" \
  "claude --dangerously-skip-permissions --continue|claude --dangerously-skip-permissions|"
printf 'fresh\nnote\n' > "$MM/switch"
assert_eq "a switch to another endpoint starts a new conversation" "$(cont 1)" "claude --dangerously-skip-permissions|"
rm -f "$MM/switch"
assert_eq "an ordinary start never continues" "$(cont 1)" "claude --dangerously-skip-permissions|"

# A private profile in the workspace joins the chain without touching the repository.
mkdir -p "$HM/priv/providers"
cat > "$HM/priv/providers/gateway.sh" <<'EOF'
LABEL="Company gateway"
ENDPOINT=gateway
SECRETS="GATEWAY_KEY"
env_for_claude() { export ANTHROPIC_BASE_URL=https://gateway.invalid ANTHROPIC_AUTH_TOKEN="$GATEWAY_KEY"; }
EOF
OUT="$(run_install "$HM" priv MODEL_CHAIN=gateway,claude-api GATEWAY_KEY=" gk-private " ANTHROPIC_API_KEY="$AKEY")"
assert_contains "a private profile can be in the chain" "$OUT" "Done."
assert_contains "a private profile's key reaches agent.env, trimmed" "$(cat "$HM/priv/agent.env")" "GATEWAY_KEY=gk-private"
sed "s|^CLAUDE_BIN=.*|CLAUDE_BIN=$SANDBOX/fake-claude|" "$HM/priv/agent.env" > "$SANDBOX/priv.env"
R="$(env -i HOME="$HM" PATH=/usr/bin:/bin ANTHROPIC_API_KEY="$AKEY" bash "$HM/priv/scripts/claude.sh" "$SANDBOX/priv.env" 2>&1)"
assert_contains "the private profile runs as home" "$R" "ANTHROPIC_AUTH_TOKEN=gk-private"
assert_lacks "the Anthropic key stays away from the gateway" "$R" "$AKEY"

mkdir -p "$SANDBOX/hm3/bad/providers"; printf 'LABEL=half\nENDPOINT=x\n' > "$SANDBOX/hm3/bad/providers/half.sh"
OUT="$(run_install "$SANDBOX/hm3" bad 2>&1 || true)"
assert_contains "a profile with no env_for_claude is refused" "$OUT" "is broken"
rm "$SANDBOX/hm3/bad/providers/half.sh"; cp "$REPO/providers/claude-api.sh" "$SANDBOX/hm3/bad/providers/auto.sh"
OUT="$(run_install "$SANDBOX/hm3" bad 2>&1 || true)"
assert_contains "a profile can't take a command's name" "$OUT" "is a command name"

# shell environment must beat the .env file
OUT="$(env -i HOME="$SANDBOX/h3b" PATH="$STUB:/usr/local/bin:/usr/bin:/bin" \
       ENV_FILE="$ENVF" AGENT=shellwins WORKSPACE="$SANDBOX/h3b/shellwins" \
       STATE_DIR="$SANDBOX/state-shellwins" bash "$REPO/install.sh" 2>&1)"
assert_file "shell env overrides .env" "$SANDBOX/h3b/shellwins/agent.env"

# ═════════════════════════ 4. slack tier ═════════════════════════
section "4. Tier 2 install — slack"
H4="$SANDBOX/h4"; mkdir -p "$H4"
OUT="$(run_install "$H4" nova CHAT_PROVIDER=slack SLACK_APP_TOKEN=xapp-t \
        SLACK_BOT_TOKEN=xoxb-t OWNER_ID=UTESTOWNER SELF_BOT_ID=UTESTBOT)"
assert_contains "installer completes" "$OUT" "Done."
assert_file "listener unit"   "$H4/.config/systemd/user/nova-listener.service"
assert_file "nudger unit"     "$H4/.config/systemd/user/nova-nudger.service"
assert_file "slack listener"  "$H4/nova/scripts/slack-listener.mjs"
assert_nofile "no discord listener" "$H4/nova/scripts/discord-listener.mjs"
grep -q 'Requires=nova-listener.service nova-claude.service' \
  "$H4/.config/systemd/user/nova-nudger.service" \
  && ok "nudger fails closed on its deps" || bad "nudger fails closed on its deps"
if command -v node >/dev/null; then
  node --check "$H4/nova/scripts/slack-listener.mjs" 2>/dev/null \
    && ok "slack-listener.mjs parses" || bad "slack-listener.mjs parses"
else printf '  - skipped (no node): slack listener syntax\n'; fi

# ═════════════════════════ 5. discord tier ═════════════════════════
section "5. Tier 2 install — discord"
H5="$SANDBOX/h5"; mkdir -p "$H5"
OUT="$(run_install "$H5" disc CHAT_PROVIDER=discord DISCORD_BOT_TOKEN=dtok \
        OWNER_ID=123456789012345678 SELF_BOT_ID=987654321098765432)"
assert_contains "installer completes" "$OUT" "Done."
assert_file "discord listener"      "$H5/disc/scripts/discord-listener.mjs"
assert_nofile "no slack listener"   "$H5/disc/scripts/slack-listener.mjs"
assert_contains "listener unit points at discord" \
  "$(cat "$H5/.config/systemd/user/disc-listener.service")" "discord-listener.mjs"
if command -v node >/dev/null; then
  node --check "$H5/disc/scripts/discord-listener.mjs" 2>/dev/null \
    && ok "discord-listener.mjs parses" || bad "discord-listener.mjs parses"
  # MESSAGE_CONTENT (1<<15) must be in the intents or every message is empty
  node -e 'const i=1|(1<<9)|(1<<12)|(1<<15); if(!(i & (1<<15))) process.exit(1)' \
    && ok "intents include MESSAGE_CONTENT" || bad "intents include MESSAGE_CONTENT"

  # A managed-role mention arrives in mention_roles, not mentions. Replay Gateway
  # frames through the real generated listener, with the socket stubbed out.
  cat > "$SANDBOX/gateway-stub.mjs" <<'STUB'
const self = '987654321098765432'
const dispatch = (t, d) => ({ op: 0, s: 1, t, d })
const msg = (mention_roles) => dispatch('MESSAGE_CREATE', {
  guild_id: 'G1', channel_id: 'C1', author: { id: 'U1' }, content: 'hi', mentions: [], mention_roles })
const frames = [
  msg(['R1']),                       // before GUILD_CREATE: role not known yet
  dispatch('GUILD_CREATE', { roles: [{ id: 'R1', tags: { bot_id: self } },
                                     { id: 'R2', tags: { bot_id: 'someone-else' } },
                                     { id: 'R3' }] }),
  msg(['R1']), msg(['R2']), msg(['R3']), msg([]),
  dispatch('GUILD_ROLE_CREATE', { guild_id: 'G2', role: { id: 'R4', tags: { bot_id: self } } }),
  msg(['R4']),
  dispatch('GUILD_ROLE_UPDATE', { guild_id: 'G3', role: { id: 'R5', tags: { bot_id: self } } }),
  msg(['R5']),
]
globalThis.fetch = async () => ({ json: async () => ({ url: 'wss://stub.invalid' }) })
globalThis.WebSocket = class {
  addEventListener (type, fn) {
    if (type !== 'message') return
    setImmediate(() => {
      for (const f of frames) fn({ data: JSON.stringify(f) })
      process.exit(0)
    })
  }
  send () {}
  close () {}
}
STUB
  RJ="$SANDBOX/role-events.jsonl"
  DISCORD_BOT_TOKEN=dtok SELF_BOT_ID=987654321098765432 EVENT_JSONL="$RJ" \
    node --import "$SANDBOX/gateway-stub.mjs" "$H5/disc/scripts/discord-listener.mjs" >/dev/null 2>&1
  assert_eq "only the bot's own managed role counts as a mention" \
    "$(python3 -c 'import json,sys
print(" ".join(str(json.loads(l)["mentions_self"]).lower() for l in open(sys.argv[1])))' "$RJ")" \
    "false true false false false true true"
else printf '  - skipped (no node): discord listener syntax\n'; fi
# an unknown provider must be rejected, not silently accepted
OUT="$(run_install "$SANDBOX/h5b" bad CHAT_PROVIDER=telegram 2>&1 || true)"
assert_contains "unknown provider rejected" "$OUT" "CHAT_PROVIDER must be one of"

# ═════════════════════════ 6. idempotency ═════════════════════════
section "6. Idempotency"
echo "### MY LOCAL EDIT" >> "$H1/solo/BOOTSTRAP-PROMPT.txt"
OUT="$(run_install "$H1" solo)"
assert_contains "re-run detects existing prompt" "$OUT" "already present"
assert_contains "local prompt edit preserved" "$(tail -1 "$H1/solo/BOOTSTRAP-PROMPT.txt")" "MY LOCAL EDIT"

# ═════════════════════════ 7. signal filter ═════════════════════════
section "7. Signal filter (normalized envelope, provider-agnostic)"
W="$H4/nova"
J="$SANDBOX/events.jsonl"; C="$SANDBOX/cursor.txt"
sed -i "s|^EVENT_JSONL=.*|EVENT_JSONL=$J|; s|^CURSOR_FILE=.*|CURSOR_FILE=$C|; \
        s|^INCIDENT_CHANNELS=.*|INCIDENT_CHANNELS=CSRE,CALERTS|; \
        s|^OWNER_CHANNELS=.*|OWNER_CHANNELS=CSRE|" "$W/agent.env"
: > "$J"; echo 0 > "$C"
# Mixed providers in one queue, to prove the filter is provider-agnostic.
cat > "$J" <<'EOF'
{"provider":"slack","kind":"message","channel":"DDM","channel_type":"dm","user":"UTESTOWNER","text":"deploy the hotfix, go","is_bot":false,"mentions_self":false}
{"provider":"discord","kind":"message","channel":"CRANDOM","channel_type":"channel","user":"USOMEONE","text":"hey <@UTESTBOT> check CI","is_bot":false,"mentions_self":true}
{"provider":"slack","kind":"message","channel":"CSRE","channel_type":"channel","user":"UTESTOWNER","text":"what is the backup state","is_bot":false,"mentions_self":false}
{"provider":"slack","kind":"message","channel":"CALERTS","channel_type":"channel","user":"UMON","text":"[P2] Backup Freshness DOWN","is_bot":true,"mentions_self":false}
{"provider":"discord","kind":"message","channel":"CARENA","channel_type":"channel","user":"UX","text":"live commentary noise","is_bot":false,"mentions_self":false}
{"provider":"slack","kind":"message","channel":"CRANDOM","channel_type":"channel","user":"UBOTSPAM","text":"deploy succeeded","is_bot":true,"mentions_self":false}
{"provider":"slack","kind":"message","channel":"CRANDOM","channel_type":"channel","user":"UTESTBOT","text":"my own echo","is_bot":true,"mentions_self":false}
{"kind":"job","job":"nightly-backup","ts":"2026-10-30T04:00:00Z"}
EOF
filter() { AGENT_ENV="$W/agent.env" python3 "$W/scripts/signal-filter.py" "$@"; }

R="$(filter)"
assert_eq "5 signals out of 8 events" "$(printf '%s\n' "$R" | grep -c '^\[')" "5"
assert_contains "owner DM tagged"           "$R" "[OWNER-DM]"
assert_contains "mention tagged (discord)"  "$R" "[MENTION]"
assert_contains "owner channel tagged"      "$R" "[OWNER-CHAN]"
assert_contains "incident bot kept"         "$R" "[INCIDENT]"
assert_contains "cron job tagged"           "$R" "[JOB]"
assert_lacks "human noise dropped"          "$R" "live commentary"
assert_lacks "bot noise outside incident channels dropped" "$R" "deploy succeeded"
assert_lacks "self-echo dropped"            "$R" "my own echo"
assert_eq "cursor advanced to EOF" "$(cat "$C")" "$(wc -c < "$J")"
assert_contains "second read is flat" "$(filter)" "(no new signal events)"

echo '{"provider":"slack","kind":"message","channel":"DDM","channel_type":"dm","user":"UTESTOWNER","text":"second message"}' >> "$J"
A="$(filter --peek)"; B="$(filter --peek)"
assert_eq "--peek is idempotent" "$A" "$B"
assert_contains "--peek sees the new event" "$A" "second message"

: > "$J"   # rotation / truncation
echo '{"provider":"slack","kind":"message","channel":"DDM","channel_type":"dm","user":"UTESTOWNER","text":"post-rotation"}' >> "$J"
assert_contains "rotation re-read, not reported flat" "$(filter)" "post-rotation"

# ═════════════════════════ 8. nudger + notify ═════════════════════════
section "8. Nudger and notify"
SK="$SANDBOX/sendkeys.log"; : > "$SK"
rm -rf "$SANDBOX/state-nova/nudger"
( export AGENT_ENV="$W/agent.env" SENDKEYS_LOG="$SK" PATH="$STUB:$PATH"
  bash "$W/scripts/nudger.sh" > "$SANDBOX/nudger.out" 2>&1 ) &
NP=$!
sleep 1
for i in 1 2 3 4 5; do
  echo "{\"provider\":\"slack\",\"kind\":\"message\",\"channel\":\"DDM\",\"channel_type\":\"dm\",\"user\":\"UTESTOWNER\",\"text\":\"msg $i\"}" >> "$J"
done
sleep 2
echo '{"provider":"discord","kind":"message","channel":"CARENA","channel_type":"channel","user":"UX","text":"pure chatter","is_bot":false,"mentions_self":false}' >> "$J"
sleep 2
kill $NP 2>/dev/null; wait $NP 2>/dev/null

assert_eq "burst of 5 produces exactly 1 wake" "$(grep -c '^Enter$' "$SK")" "1"
assert_eq "the wake sends a literal dot"       "$(grep -c '^\.$' "$SK")" "1"
assert_eq "4 of the burst debounced"           "$(grep -c debounced "$SANDBOX/nudger.out")" "4"
assert_lacks "noise did not wake the agent"    "$(cat "$SANDBOX/nudger.out")" "pure chatter"

# At a usage limit a wake would only type into claude's limit menu. The event must
# wait in the queue, and its sender must hear why, once, instead of nothing.
LIMITED="You've hit your limit · resets Dec 31, 2099, 3pm (UTC)"
LJ="$SANDBOX/limit-events.jsonl"; LENV="$SANDBOX/limit.env"; LCL="$SANDBOX/limit-curl.log"
: > "$LJ"; : > "$LCL"; : > "$SK"; rm -rf "$SANDBOX/state-nova/nudger" "$SANDBOX/state-nova/claude"
sed "s|^EVENT_JSONL=.*|EVENT_JSONL=$LJ|" "$W/agent.env" > "$LENV"
( export AGENT_ENV="$LENV" SENDKEYS_LOG="$SK" PATH="$STUB:$PATH" CURL_LOG="$LCL" FAKE_PANE="$LIMITED"
  bash "$W/scripts/nudger.sh" > "$SANDBOX/limit-nudger.out" 2>&1 ) &
NP=$!
sleep 1
for i in 1 2; do
  echo "{\"provider\":\"slack\",\"kind\":\"message\",\"channel\":\"DDM\",\"channel_type\":\"dm\",\"user\":\"UTESTOWNER\",\"text\":\"limited $i\"}" >> "$LJ"
  sleep 1
done
echo '{"provider":"slack","kind":"message","channel":"CNOISE","channel_type":"channel","user":"UTESTOWNER","text":"unwatched","mentions_self":false}' >> "$LJ"
echo '{"kind":"job","job":"daily"}' >> "$LJ"
sleep 2
kill $NP 2>/dev/null; wait $NP 2>/dev/null
LOUT="$(cat "$SANDBOX/limit-nudger.out")"
assert_eq "no keys reach claude at a usage limit" "$(wc -l < "$SK" | tr -d ' ')" "0"
assert_contains "a limited event is held"          "$LOUT" "held for the usage limit"
assert_eq "the sender is told once, not per message" "$(grep -c 'chat.postMessage' "$LCL")" "1"
assert_contains "the reply names the limit and the reset" "$(cat "$LCL")" "usage limit"
assert_contains "the reply quotes claude's reset time"    "$(cat "$LCL")" "Dec 31, 2099, 3pm (UTC)"
assert_contains "the reply goes to the sender's channel"  "$(cat "$LCL")" '"channel":"DDM"'
assert_lacks "a job gets no automatic reply" "$(grep -v DDM "$LCL")" "postMessage"

# When requests keep failing, the wake still goes ahead (it is also the retry), and the
# sender hears the reply may be late.
: > "$LCL"; : > "$SK"; rm -rf "$SANDBOX/state-nova/nudger"
mkdir -p "$SANDBOX/state-nova/claude"; printf '1700000000\nAPI Error: 529 overloaded\n' > "$SANDBOX/state-nova/claude/degraded"
( export AGENT_ENV="$LENV" SENDKEYS_LOG="$SK" PATH="$STUB:$PATH" CURL_LOG="$LCL"
  bash "$W/scripts/nudger.sh" > "$SANDBOX/limit-nudger.out" 2>&1 ) &
NP=$!
sleep 1
echo '{"provider":"slack","kind":"message","channel":"DDM","channel_type":"dm","user":"UTESTOWNER","text":"degraded"}' >> "$LJ"
sleep 2
kill $NP 2>/dev/null; wait $NP 2>/dev/null
assert_eq "a degraded agent is still woken" "$(grep -c '^\.$' "$SK")" "1"
assert_contains "the sender hears the reply may be late" "$(cat "$LCL")" "trouble reaching Claude"
rm -rf "$SANDBOX/state-nova/claude" "$SANDBOX/state-nova/nudger"; : > "$SK"

# notify must resolve + cache a DM channel per provider, and never hit the real network
CL="$SANDBOX/curl.log"; : > "$CL"
env AGENT_ENV="$W/agent.env" PATH="$STUB:$PATH" CURL_LOG="$CL" \
  bash "$W/scripts/notify.sh" "test alert" >/dev/null 2>&1
assert_contains "notify posts via slack api" "$(cat "$CL")" "chat.postMessage"
DW="$H5/disc"; CL2="$SANDBOX/curl2.log"; : > "$CL2"
env AGENT_ENV="$DW/agent.env" PATH="$STUB:$PATH" CURL_LOG="$CL2" \
  bash "$DW/scripts/notify.sh" "test alert" >/dev/null 2>&1
assert_contains "notify posts via discord api" "$(cat "$CL2")" "discord.com/api"
# A post only counts when the API's reply confirms it, whatever curl's exit status
notify_exit() { # notify_exit <workspace> <text> [reply to the post]
  env AGENT_ENV="$1/agent.env" PATH="$STUB:$PATH" CURL_POST_BODY="${3:-}" \
    bash "$1/scripts/notify.sh" "$2" >/dev/null 2>&1
  echo $?
}
assert_eq "discord delivery exits 0" "$(notify_exit "$DW" "sent")" "0"
assert_eq "slack delivery exits 0"   "$(notify_exit "$W" "sent")" "0"
assert_eq "discord refusal exits 1" \
  "$(notify_exit "$DW" "refused by discord" '{"code":50001,"message":"Missing Access"}')" "1"
assert_eq "slack refusal exits 1" \
  "$(notify_exit "$W" "refused by slack" '{"ok":false,"error":"channel_not_found"}')" "1"
assert_eq "discord non-JSON reply exits 1" "$(notify_exit "$DW" "bad gateway" '<html>502</html>')" "1"
assert_eq "slack non-JSON reply exits 1"   "$(notify_exit "$W" "bad gateway" '<html>502</html>')" "1"
assert_contains "refused discord message is kept in notify.log" \
  "$(cat "$SANDBOX/state-disc/notify.log" 2>/dev/null)" "UNDELIVERED: refused by discord"
assert_contains "refused slack message is kept in notify.log" \
  "$(cat "$SANDBOX/state-nova/notify.log" 2>/dev/null)" "UNDELIVERED: refused by slack"

# "typing…" must show only where a reply is expected, and end with the reply
TJ="$SANDBOX/typing-events.jsonl"; TL="$SANDBOX/typing-curl.log"; TS="$SANDBOX/state-disc/typing"
TENV="$SANDBOX/typing.env"; : > "$TJ"; : > "$TL"
sed -e "s|^EVENT_JSONL=.*|EVENT_JSONL=$TJ|" -e 's/^OWNER_CHANNELS=.*/OWNER_CHANNELS=222/' \
    -e 's/^INCIDENT_CHANNELS=.*/INCIDENT_CHANNELS=333/' -e 's/^TYPING_MAX_SECS=.*/TYPING_MAX_SECS=30/' \
    "$DW/agent.env" > "$TENV"
typing_posts() { grep -c "channels/$1/typing" "$TL"; }
# A lock left by a killed loop must not block its channel after a restart
mkdir -p "$TS/.111.lock"
( export AGENT_ENV="$TENV" SENDKEYS_LOG="$SK" PATH="$STUB:$PATH" CURL_LOG="$TL" TYPING_EVERY_SECS=1
  bash "$DW/scripts/nudger.sh" > "$SANDBOX/typing-nudger.out" 2>&1 ) &
NP=$!
sleep 1
OWNER=123456789012345678
cat >> "$TJ" <<EOF
{"provider":"discord","kind":"message","channel":"111","channel_type":"dm","user":"$OWNER","text":"owner dm"}
{"provider":"discord","kind":"message","channel":"222","channel_type":"channel","user":"$OWNER","text":"owner channel"}
{"provider":"discord","kind":"message","channel":"444","channel_type":"channel","user":"UX","text":"hi","mentions_self":true}
{"provider":"discord","kind":"message","channel":"333","channel_type":"channel","user":"BOT","text":"deploy ok","is_bot":true}
{"provider":"discord","kind":"message","channel":"555","channel_type":"channel","user":"$OWNER","text":"unwatched"}
{"provider":"discord","kind":"message","channel":"../666","channel_type":"dm","user":"$OWNER","text":"bad id"}
{"provider":"slack","kind":"message","channel":"777","channel_type":"dm","user":"$OWNER","text":"other provider"}
{"kind":"job","job":"daily"}
EOF
sleep 3
TALL="$(cat "$TL")"
assert_contains "typing shows for an owner DM"           "$TALL" "channels/111/typing"
assert_contains "typing shows in an owner channel"       "$TALL" "channels/222/typing"
assert_contains "typing shows for a mention"             "$TALL" "channels/444/typing"
assert_lacks "no typing for a bot alert"                 "$TALL" "channels/333/typing"
assert_lacks "no typing in an unwatched channel"         "$TALL" "channels/555/typing"
assert_lacks "no typing for a malformed channel id"      "$TALL" "666"
assert_lacks "no typing for another provider"            "$TALL" "channels/777/typing"
[ "$(typing_posts 111)" -ge 2 ] && ok "typing is renewed while the agent works" \
  || bad "typing is renewed while the agent works" "posts: $(typing_posts 111)"
env AGENT_ENV="$TENV" PATH="$STUB:$PATH" bash "$DW/scripts/notify.sh" "the reply" 111 >/dev/null 2>&1
sleep 2
N="$(typing_posts 111)"; sleep 2
assert_eq "a delivered reply stops typing" "$(typing_posts 111)" "$N"
[ ! -e "$TS/.111.lock" ] && ok "a finished loop frees its channel" || bad "a finished loop frees its channel"
kill $NP 2>/dev/null; wait $NP 2>/dev/null
rm -rf "$TS"; : > "$TL"

typing_env() { sed "s/^TYPING_MAX_SECS=.*/TYPING_MAX_SECS=$1/" "$DW/agent.env" > "$TENV"; }
run_typing() { # run_typing <channel> [env file]
  env AGENT_ENV="${2:-$TENV}" PATH="$STUB:$PATH" CURL_LOG="$TL" TYPING_EVERY_SECS="${TYPING_EVERY_SECS:-1}" \
    bash "$DW/scripts/typing.sh" "$1" >/dev/null 2>&1
}
typing_env 1; run_typing 801
assert_contains "typing posts to the discord api" "$(cat "$TL")" "discord.com/api/v10/channels/801/typing"
[ ! -e "$TS/801" ] && ok "unanswered typing stops at TYPING_MAX_SECS" \
  || bad "unanswered typing stops at TYPING_MAX_SECS"
typing_env 0; run_typing 802
assert_eq "TYPING_MAX_SECS=0 turns typing off" "$(typing_posts 802)" "0"
run_typing 803 "$W/agent.env"
assert_eq "typing is discord only" "$(typing_posts 803)" "0"
# A follow-up message extends the running loop, and must not start a second one
typing_env 30
TYPING_EVERY_SECS=30 run_typing 804 &
TP=$!
sleep 1
FIRST="$(cat "$TS/804")"
sleep 1
TYPING_EVERY_SECS=30 run_typing 804
assert_eq "a follow-up doesn't start a second loop" "$(typing_posts 804)" "1"
[ "$(cat "$TS/804")" -gt "$FIRST" ] && ok "a follow-up extends the deadline" \
  || bad "a follow-up extends the deadline"
kill $TP 2>/dev/null; wait $TP 2>/dev/null
pkill -f "scripts/typing.sh 804" 2>/dev/null
rm -rf "$TS"
# Tier 1 has no provider: the alert must still be recoverable from disk
env AGENT_ENV="$H1/solo/agent.env" PATH="$STUB:$PATH" \
  bash "$H1/solo/scripts/notify.sh" "tier1 alert" >/dev/null 2>&1
assert_contains "tier 1 notify falls back to a log" \
  "$(cat "$SANDBOX/state-solo/notify.log" 2>/dev/null)" "tier1 alert"

# ═════════════════════════ 9. watchdog ═════════════════════════
section "9. Watchdog"
wd() { # wd <fake pane> [env file]
  env AGENT_ENV="${2:-$W/agent.env}" FAKE_PANE="$1" PATH="$STUB:$PATH" \
      SENDKEYS_LOG="$SK" SYSTEMCTL_LOG="$SANDBOX/sc.log" CURL_LOG="$SANDBOX/curl.log" \
      bash "$W/scripts/watchdog.sh" 2>&1
}
rm -rf "$SANDBOX/state-nova/watchdog"
assert_contains "healthy pane -> ok" "$(wd 'nova loop idle, next wake 600s')" "ok"

rm -rf "$SANDBOX/state-nova/watchdog"
R="$(wd 'Invalid API key · Please run /login')"
assert_contains "expired login alerts" "$R" "ALERT[login-expired]"
assert_lacks "login failure does NOT restart the unit" "$R" "restarting"

rm -rf "$SANDBOX/state-nova/watchdog"
FZ="$SANDBOX/agent.env.frozen"
sed 's/^IDLE_STALL_SECS=.*/IDLE_STALL_SECS=0/' "$W/agent.env" > "$FZ"
wd 'identical frozen pane' "$FZ" >/dev/null       # pass 1 records the hash
R="$(wd 'identical frozen pane' "$FZ")"           # pass 2 sees it unchanged
assert_contains "frozen loop detected"        "$R" "looks frozen"
assert_contains "frozen loop re-bootstrapped" "$R" "re-bootstrapped"

rm -rf "$SANDBOX/state-nova/watchdog"
assert_contains "un-armed pane re-armed" "$(wd 'Welcome to Claude Code  >')" "bootstrap re-armed"

rm -rf "$SANDBOX/state-nova/watchdog"
wd 'nova loop idle, next wake 600s' >/dev/null
assert_lacks "default threshold spares a sleeping agent" \
  "$(wd 'nova loop idle, next wake 600s')" "frozen"

# A booting session has no loop markers yet, and the runner is about to paste.
rm -rf "$SANDBOX/state-nova/watchdog"
assert_lacks "booting session is not re-armed" \
  "$(FAKE_SESSION_CREATED="$(date +%s)" wd 'Welcome to Claude Code  >')" "re-armed"

# A logged-out claude has no error text, only a picker. Re-arming pastes the prompt
# into the login flow and logs "ok" forever, so these must alert instead.
for pane in 'Select login method:' 'Paste code here if prompted >'; do
  rm -rf "$SANDBOX/state-nova/watchdog"
  R="$(wd "$pane")"
  assert_contains "login screen alerts: $pane" "$R" "ALERT[login-expired]"
  assert_lacks "login screen is not re-armed: $pane" "$R" "re-armed"
done
rm -rf "$SANDBOX/state-nova/watchdog"
R="$(wd 'Please run /login · API Error: 401 Authentication Fails, Your api key: ****0000 is invalid')"
assert_contains "DeepSeek rejected key alerts" "$R" "ALERT[login-expired]"
rm -rf "$SANDBOX/state-nova/watchdog"
R="$(wd 'API Error: 402 Insufficient Balance')"
assert_contains "empty DeepSeek balance alerts at once" "$R" "ALERT[login-expired]"
assert_lacks "empty balance is not woken like an API error" "$R" "Waking it"
rm -rf "$SANDBOX/state-nova/watchdog"
R="$(wd 'Detected a custom API key in your environment  Do you want to use this API key?')"
assert_contains "API key question alerts" "$R" "ALERT[login-expired]"
assert_lacks "API key question is not re-armed" "$R" "re-armed"
rm -rf "$SANDBOX/state-nova/watchdog"
R="$(wd 'Bypass Permissions mode  No, exit  Yes, I accept')"
assert_contains "bypass warning alerts" "$R" "ALERT[bypass-unaccepted]"
assert_lacks "bypass warning is not re-armed" "$R" "re-armed"

# A finished /login leaves the typed command on screen, which is not an expired login.
rm -rf "$SANDBOX/state-nova/watchdog"
R="$(wd '❯ /login
  ⎿  Login successful
❯ nova loop idle')"
assert_lacks "a typed /login on screen is not an expired login" "$R" "ALERT[login-expired]"

# alert dedupe: the same fault twice in a row must page once
rm -rf "$SANDBOX/state-nova/watchdog"
wd 'Invalid API key · Please run /login' >/dev/null
assert_contains "repeat alert is deduped" \
  "$(wd 'Invalid API key · Please run /login')" "deduped"

# claude is running but can't think. Re-pasting the prompt would skip the queue
# backlog, so none of these may reach the re-arm or restart paths by accident.
wdclean() { rm -rf "$SANDBOX/state-nova/watchdog" "$SANDBOX/state-nova/claude" "$SANDBOX/state-nova/relogin"; : > "$SK"; }
wdclean
R="$(wd "You've hit your limit · resets Dec 31, 2099, 3pm (UTC)")"
assert_contains "a usage limit alerts with the reset time" "$R" "resets Dec 31, 2099, 3pm (UTC)"
assert_contains "a usage limit pauses the agent"           "$R" "paused until 2099-12-31"
assert_eq "a paused agent gets no keys"                    "$(wc -l < "$SK" | tr -d ' ')" "0"
assert_lacks "a paused agent is not re-armed"              "$R" "bootstrap"
assert_lacks "the same limit alerts once" \
  "$(wd "You've hit your limit · resets Dec 31, 2099, 3pm (UTC)")" "ALERT"
wdclean
R="$(wd 'Claude AI usage limit reached|4102444800')"
assert_contains "the old epoch format is read" "$R" "paused until 2100-01-01"
wdclean
R="$(wd 'Usage limit reached')"
assert_contains "a limit with no time still pauses" "$R" "paused until"
wdclean
R="$(wd 'the vendor said usage limit reached yesterday, nova loop idle')"
assert_contains "the agent's own prose is not a limit" "$R" "ok"

wdclean
R="$(wd 'Usage limit reached · limit resets Jan 1, 2020, 3pm (UTC)')"
assert_contains "after the reset the agent is woken" "$R" "woke the agent"
assert_eq "the wake is a dot and Enter" "$(tr '\n' ' ' < "$SK")" ". Enter "
assert_contains "the owner hears it resumed" "$(tail -n 3 "$SANDBOX/curl.log")" "limit has reset"
: > "$SK"
R="$(wd 'Usage limit reached · limit resets Jan 1, 2020, 3pm (UTC)
nova loop idle')"
assert_eq "a handled limit message is not acted on twice" "$(wc -l < "$SK" | tr -d ' ')" "0"

# Enter in claude's limit menu picks the highlighted option, and some spend money
wdclean
R="$(wd "Usage limit reached · limit resets Jan 1, 2020, 3pm (UTC)
❯ 1. Stop and wait for limit to reset
  2. Add funds to continue with usage credits")"
assert_eq "a stuck limit menu gets Escape and never Enter" "$(tr '\n' ' ' < "$SK")" "Escape "
assert_contains "a stuck limit menu alerts" "$R" "ALERT[limit-menu]"

wdclean
AE="$SANDBOX/agent.env.apierr"
sed -e 's/^API_ERROR_WAKE_SECS=.*/API_ERROR_WAKE_SECS=0/' -e 's/^API_ERROR_ALERT_AFTER=.*/API_ERROR_ALERT_AFTER=2/' \
    "$W/agent.env" > "$AE"
R="$(wd '  ⎿  API Error: 529 overloaded_error' "$AE")"
assert_contains "an API error wakes claude to retry" "$R" "try 1"
assert_lacks "one API error doesn't alert"           "$R" "ALERT"
R="$(wd '  ⎿  API Error: 529 overloaded_error
  ⎿  API Error: 529 overloaded_error' "$AE")"
assert_contains "repeated API errors alert" "$R" "ALERT[api-errors]"
assert_file "repeated API errors mark the agent degraded" "$SANDBOX/state-nova/claude/degraded"
wdclean
R="$(wd '  ⎿  API Error: 529 overloaded_error')"
assert_contains "the default waits before retrying" "$R" "Waking it in"
assert_eq "no keys before the wait is over" "$(wc -l < "$SK" | tr -d ' ')" "0"
wdclean
assert_contains "a server-side throttle is an API error, not a usage limit" \
  "$(wd 'Server is temporarily limiting requests (not your usage limit)')" "Waking it in"

wdclean
R="$(wd '  ⎿  API Error: 400 prompt is too long: 210000 tokens > 200000 maximum')"
assert_contains "a full context is compacted" "$R" "compacting"
assert_contains "compaction types /compact"   "$(cat "$SK")" "/compact"
R="$(wd 'Conversation too long. Press esc twice to go up a few messages and try again.')"
assert_contains "a failed compaction alerts"     "$R" "ALERT[context-full]"
assert_contains "a failed compaction restarts"   "$R" "restarting"
wdclean

# While the agent is paused at a usage limit, relogin.sh offers the owner an account
# switch over chat and drives /login itself, so these walk that conversation end to end.
RJ="$SANDBOX/relogin-events.jsonl"; : > "$RJ"
RENV="$SANDBOX/relogin.env"; sed "s|^EVENT_JSONL=.*|EVENT_JSONL=$RJ|" "$DW/agent.env" > "$RENV"
RS="$SANDBOX/screens"; RCL="$SANDBOX/relogin-curl.log"; RLS="$SANDBOX/state-disc/relogin"
OWNER=123456789012345678
LIMITLINE="  ⎿  You've hit your weekly limit · resets Dec 31, 2099, 3pm (UTC)"
STATE_ID="AbCdEfGhIjKlMnOpQrStUvWxYz0123456789"
URL1="https://claude.com/cai/oauth/authorize?code=true&client_id=x&response_type=code&redirect_uri=https%3A%2F%2Fplatform.claude.com%2Fo"
URL2="auth%2Fcode%2Fcallback&code_challenge=Zz9_-&code_challenge_method=S256&state=$STATE_ID"
SCR_LIMIT="● On it.
$LIMITLINE
❯ "
SCR_PICK="   Select login method:
   ❯ 1. Claude account with subscription · Pro, Max, Team, or Enterprise
     2. Anthropic Console account · API usage billing"
SCR_URL="   Browser didn't open? Use the url below to sign in
$URL1
$URL2
   Paste code here if prompted >"
SCR_OK="   Logged in as tester@example.com
   Login successful. Press Enter to continue…"
SCR_BACK="$LIMITLINE
  ⎿  Login successful
❯ loop resumed"
screens() { # screens <screen>... — the stub walks these in order, one per Enter
  rm -rf "$RS"; mkdir -p "$RS"; local i=1 x
  for x in "$@"; do printf '%s\n' "$x" > "$RS/$i"; i=$((i+1)); done
}
rl() {
  env AGENT_ENV="$RENV" FAKE_SCREENS="$RS" PATH="$STUB:$PATH" SENDKEYS_LOG="$SK" CURL_LOG="$RCL" \
      RELOGIN_POLL_SECS=0 bash "$DW/scripts/relogin.sh" "$@" 2>&1
}
rwd() {
  env AGENT_ENV="$RENV" FAKE_SCREENS="$RS" PATH="$STUB:$PATH" SENDKEYS_LOG="$SK" CURL_LOG="$RCL" \
      SYSTEMCTL_LOG="$SANDBOX/sc.log" RELOGIN_POLL_SECS=0 bash "$DW/scripts/watchdog.sh" 2>&1
}
dm() { printf '{"provider":"discord","kind":"message","channel":"111","channel_type":"dm","user":"%s","text":"%s"}' "${2:-$OWNER}" "$1"; }

rclean() { rm -rf "$RLS" "$SANDBOX/state-disc/watchdog" "$SANDBOX/state-disc/claude"; }
rclean; : > "$SK"; : > "$RCL"
screens "$SCR_LIMIT" "$SCR_PICK" "$SCR_URL" "$SCR_OK" "$SCR_BACK"
R="$(rwd)"
assert_contains "the weekly limit pauses the agent" "$R" "usage limit: paused until 2099-12-31"
assert_contains "the owner hears about the limit" "$(cat "$RCL")" "hit the Claude usage limit (resets Dec 31, 2099, 3pm (UTC))"
assert_contains "the owner is asked to switch account" "$(cat "$RCL")" "switch to another Claude account instead of waiting"
assert_lacks "a usage limit is not re-armed" "$R" "re-armed"
assert_eq "the offer waits for an answer" "$(cat "$RLS/stage" 2>/dev/null)" "offered"
rwd >/dev/null
assert_eq "the offer is made once per limit" "$(grep -c 'switch to another Claude account' "$RCL")" "1"

rl reply "$(dm yes 999)" >/dev/null
assert_eq "someone else's yes is handed back" "$?" "1"
rl reply "$(dm 'what happened?')" >/dev/null
assert_eq "other owner messages are handed back before the link" "$?" "1"

: > "$SK"
rl reply "$(dm 'Yes!')" >/dev/null
assert_contains "yes opens claude's /login" "$(cat "$SK")" "/login"
assert_eq "the subscription method is picked" "$(cat "$RS/at")" "3"
assert_contains "the sign-in link is sent whole" "$(cat "$RCL")" "$URL1$URL2"
assert_eq "the switch waits for the code" "$(cat "$RLS/stage" 2>/dev/null)" "awaiting"

R="$(rwd)"
assert_contains "an open sign-in screen is the switch, not an expired login" "$R" "account switch in progress"
assert_lacks "no login-expired alert during the switch" "$R" "ALERT[login-expired]"

# The nudger's "." would land in the sign-in screen and be submitted as the code.
: > "$SK"
( export AGENT_ENV="$RENV" SENDKEYS_LOG="$SK" PATH="$STUB:$PATH" FAKE_SCREENS="$RS" CURL_LOG="$RCL" RELOGIN_POLL_SECS=0
  bash "$DW/scripts/nudger.sh" > "$SANDBOX/relogin-nudger.out" 2>&1 ) &
NP=$!
sleep 1
printf '%s\n' "$(dm 'are you there?')" "$(dm 'hi' 555)" >> "$RJ"
sleep 2
kill $NP 2>/dev/null; wait $NP 2>/dev/null
assert_eq "nothing is typed into an open sign-in screen" "$(cat "$SK")" ""
assert_contains "messages are held while it is open" "$(cat "$SANDBOX/relogin-nudger.out")" "held while the sign-in screen is open"

: > "$RCL"
rl reply "$(dm "abcdefghijklmnopqrstuvwxyz#OLDSTATEoldstateOLDSTATE00")" >/dev/null
assert_contains "a code from an older link is refused" "$(cat "$RCL")" "older sign-in link"
assert_eq "a code from an older link is not typed" "$(cat "$SK")" ""

CODE="s3cretC0deAAAAAAAAAAAAAAAAAAAAAAAAAAA"
printf '%s\n' "$(dm "$CODE#$STATE_ID")" >> "$RJ"
QSIZE="$(wc -c < "$RJ")"; : > "$RCL"
rl reply "$(dm "$CODE#$STATE_ID")" >/dev/null
assert_contains "the code is typed into the sign-in screen" "$(cat "$SK")" "-l $CODE#$STATE_ID"
assert_contains "the owner hears the switch worked" "$(cat "$RCL")" "is back (Logged in as tester@example.com)"
assert_contains "claude is told to keep its backlog" "$(cat "$SK")" "Do NOT reset the cursor"
assert_nofile "the switch is finished" "$RLS/stage"
assert_lacks "the used code is scrubbed from the queue" "$(cat "$RJ")" "$CODE"
assert_eq "scrubbing keeps the queue's byte offsets" "$(wc -c < "$RJ")" "$QSIZE"

: > "$RCL"
R="$(rwd)"
assert_lacks "a limit before a finished login is history" "$R" "usage limit"
assert_eq "no new offer after the switch" "$(cat "$RCL")" ""

screens "$SCR_URL" "   OAuth error: That code wasn't accepted. Sign in again to get a new code.
   Press Enter to retry."
mkdir -p "$RLS"; echo awaiting > "$RLS/stage"; echo "$STATE_ID" > "$RLS/oauth-state"; date +%s > "$RLS/since"
: > "$SK"; : > "$RCL"
rl reply "$(dm "wrongcodewrongcodewrongcode#$STATE_ID")" >/dev/null
assert_contains "a refused code is reported" "$(cat "$RCL")" "sign-in failed: OAuth error: That code"
assert_contains "the error screen is closed" "$(cat "$SK")" "Escape"
assert_eq "a refused code goes back to the offer" "$(cat "$RLS/stage")" "offered"

screens "$SCR_URL"; echo awaiting > "$RLS/stage"; echo 0 > "$RLS/since"
: > "$SK"; : > "$RCL"
rl tick >/dev/null
assert_contains "an unanswered sign-in screen is closed" "$(cat "$SK")" "Escape"
assert_contains "the owner hears the link expired" "$(cat "$RCL")" "expired unused"

rclean; screens "$SCR_LIMIT"; : > "$RCL"
rwd >/dev/null
rl reply "$(dm No)" >/dev/null
assert_contains "no is acknowledged" "$(cat "$RCL")" "carry on when the limit resets"
assert_eq "no is remembered" "$(cat "$RLS/stage" 2>/dev/null)" "declined"
: > "$RCL"; rwd >/dev/null
assert_eq "a declined limit is not offered again" "$(cat "$RCL")" ""
rl reply "$(dm 'can you check the logo?')" >/dev/null
assert_eq "after no, other messages go to the agent" "$?" "1"
screens "$SCR_LIMIT" "$SCR_PICK" "$SCR_URL"
rl reply "$(dm yes)" >/dev/null
assert_eq "a later yes still switches" "$(cat "$RLS/stage" 2>/dev/null)" "awaiting"
screens "$SCR_LIMIT"; rm -rf "$RLS"

rclean; screens "$LIMITLINE
● All caught up. Next wake in 600s.
❯ "
assert_lacks "a limit followed by claude output is history" "$(rwd)" "usage limit"

# The offer comes after an alert, and its question is not repeated for the same limit
# on every failed wake. When the limit has gone, the offer is withdrawn.
rclean; screens "$SCR_LIMIT"; rwd >/dev/null
screens "● All caught up. Next wake in 600s.
❯ "
rwd >/dev/null
assert_nofile "a lifted limit withdraws the offer" "$RLS/offered"

# Enter in claude's limit menu picks the highlighted option, and some spend money.
rclean; screens "$LIMITLINE
❯ 1. Stop and wait for limit to reset
  2. Add funds to continue with usage credits"
rwd >/dev/null; : > "$SK"; : > "$RCL"
rl reply "$(dm yes)" >/dev/null
assert_lacks "a yes never types /login into the limit menu" "$(cat "$SK")" "/login"
assert_contains "the limit menu gets Escape" "$(cat "$SK")" "Escape"
assert_contains "the owner hears the menu is stuck" "$(cat "$RCL")" "limit menu won't close"
assert_eq "a stuck menu leaves the offer open" "$(cat "$RLS/stage" 2>/dev/null)" "offered"

rclean; screens "$LIMITLINE                                        │.claude/skills/notes.md
❯ "
R="$(rwd)"
assert_contains "a limit beside another pane is read" "$R" "resets Dec 31, 2099, 3pm (UTC))"
assert_lacks "the neighbouring pane is cut off" "$R" "│"
rclean

# Tier 1 has no chat to answer in, so the limit is recorded for a human instead.
env AGENT_ENV="$H1/solo/agent.env" FAKE_PANE="$LIMITLINE" PATH="$STUB:$PATH" SENDKEYS_LOG="$SK" \
    SYSTEMCTL_LOG="$SANDBOX/sc.log" bash "$H1/solo/scripts/watchdog.sh" >/dev/null 2>&1
assert_contains "tier 1 records the limit for a human" \
  "$(cat "$SANDBOX/state-solo/notify.log" 2>/dev/null)" "use /login"
assert_nofile "tier 1 waits on no chat reply" "$SANDBOX/state-solo/relogin/stage"

# With MODEL_CHAIN the watchdog moves to the next profile instead of pausing, and goes
# back up the chain once a better one can be used again. multi's chain is
# claude-login,claude-api,deepseek, and it has a stored login, a key and a DeepSeek key.
MW="$HM/multi"; TL2="$SANDBOX/multi-tmux.log"; MLIMIT="You've hit your limit · resets Dec 31, 2099, 3pm (UTC)"
mw() { # mw <pane> [env file] — one watchdog pass
  env HOME="$HM" AGENT_ENV="${2:-$MW/agent.env}" FAKE_PANE="$1" PATH="$STUB:$PATH" SENDKEYS_LOG="$SK" \
      SYSTEMCTL_LOG="$SANDBOX/sc.log" TMUX_LOG="$TL2" bash "$MW/scripts/watchdog.sh" 2>&1
}
msh() { # msh <args> — model.sh by hand
  env HOME="$HM" AGENT_ENV="$MW/agent.env" FAKE_PANE="multi loop idle" PATH="$STUB:$PATH" TMUX_LOG="$TL2" \
      bash "$MW/scripts/model.sh" "$@" 2>&1
}
restarts() { grep -c '^kill-session$' "$TL2"; }
mreset() { rm -rf "$MS"; mkdir -p "$MM"; echo "${1:-claude-login}" > "$MM/active"; : > "$TL2"; }
booted() { echo "$1" > "$MM/active"; rm -f "$MM/switch" "$MM/last-switch"; : > "$TL2"; }  # claude.sh after a restart

mreset
R="$(mw "$MLIMIT")"
assert_contains "a usage limit moves to the next profile" "$R" "ALERT[model-switch]: switched from claude-login to claude-api"
assert_contains "the alert says when it goes back" "$R" "switches back once claude-login can be used again"
assert_eq "the switch restarts claude" "$(restarts)" "1"
assert_lacks "no pause while another profile works" "$R" "paused until"
assert_eq "a switch on one endpoint continues the conversation" "$(head -n 1 "$MM/switch")" "continue"
assert_contains "the switch note keeps the backlog" "$(cat "$MM/switch")" "do NOT move the cursor to EOF"
assert_lacks "no account-switch offer once another profile works" "$(cat "$MS/notify.log" 2>/dev/null)" "/login"
R="$(FAKE_NO_SESSION=1 mw "")"
assert_contains "the session ended by a switch is not restarted twice" "$R" "restarting on another model"
assert_eq "so the restart cooldown is not used up" "$(restarts)" "1"

booted claude-api
R="$(mw 'multi loop idle, next wake 600s')"
assert_eq "no switch back before the reset" "$(restarts)" "0"
assert_contains "model.sh shows why home is benched" "$(msh)" "benched: hit its usage limit"
sed -i 's/^[0-9]* /1 /' "$MM/bench-claude-login"                   # the reset has passed
R="$(mw 'multi working… (esc to interrupt)')"
assert_eq "no switch back in the middle of a turn" "$(restarts)" "0"
assert_contains "the switch back waits for the turn to end" "$R" "once claude finishes its turn"
R="$(mw 'multi loop idle, next wake 600s')"
assert_contains "back home once it can be used again" "$R" "ALERT[model-switch]: switched back from claude-api to claude-login"
assert_eq "going home restarts claude" "$(restarts)" "1"

# A refused credential waits for a human, then home is used again by itself.
mreset
R="$(mw "Claude Code can't use your Claude subscription because payment is past due")"
assert_contains "an unpaid plan moves to the next profile" "$R" "switched from claude-login to claude-api"
assert_lacks "no login alert while another profile works" "$R" "ALERT[login-expired]"
booted claude-api
mw 'multi loop idle, next wake 600s' >/dev/null
assert_eq "a refused login stays benched" "$(restarts)" "0"
echo '{"login":"two"}' > "$HM/.claude/.credentials.json"
R="$(mw 'multi loop idle, next wake 600s')"
assert_contains "a new login brings it home" "$R" "switched back from claude-api to claude-login"

# Failing requests move on after API_ERROR_ALERT_AFTER tries, for 30 minutes first.
mreset; MAE="$SANDBOX/multi.apierr"
sed -e 's/^API_ERROR_WAKE_SECS=.*/API_ERROR_WAKE_SECS=0/' -e 's/^API_ERROR_ALERT_AFTER=.*/API_ERROR_ALERT_AFTER=1/' \
    "$MW/agent.env" > "$MAE"
R="$(mw '  ⎿  API Error: 529 overloaded_error' "$MAE")"
assert_contains "failing requests move to the next profile" "$R" "switched from claude-login to claude-api"
assert_lacks "no degraded alert once another profile works" "$R" "ALERT[api-errors]"
W1="$(( $(cut -d' ' -f1 "$MM/bench-claude-login") - $(date +%s) ))"
[ "$W1" -gt 1700 ] && [ "$W1" -le 1800 ] && ok "failing requests bench a profile for 30 minutes" \
  || bad "failing requests bench a profile for 30 minutes" "got ${W1}s"

# What stops a switch.
mreset; echo claude-login > "$MM/pin"
R="$(mw "$MLIMIT")"
assert_contains "a profile chosen by hand pauses at its limit" "$R" "paused until"
assert_eq "and claude stays on it" "$(restarts)" "0"
mreset
R="$(FAKE_ATTACHED=1 mw "$MLIMIT")"
assert_contains "no switch while a human is attached" "$R" "while a human is attached"
assert_eq "an attached human keeps the session" "$(restarts)" "0"
mreset; for i in 1 2 3 4; do date +%s >> "$MM/switches"; done
R="$(mw "$MLIMIT")"
assert_contains "at most 4 switches an hour, then an alert" "$R" "ALERT[model-switch-limit]"
assert_contains "past the hourly limit it pauses as before" "$R" "paused until"
mreset; echo "4102444800 x busy" > "$MM/bench-claude-api"; echo "4102444800 x busy" > "$MM/bench-deepseek"
R="$(mw "$MLIMIT")"
assert_contains "with the whole chain down it pauses as before" "$R" "paused until"
assert_contains "and alerts about the limit as before" "$R" "ALERT[usage-limit]"
assert_contains "on claude-login it offers the account switch" "$(cat "$MS/notify.log" 2>/dev/null)" "use /login"
mreset claude-api; echo "4102444800 x busy" > "$MM/bench-claude-login"; echo "4102444800 x busy" > "$MM/bench-deepseek"
R="$(mw "$MLIMIT")"
assert_lacks "no account-switch offer on another profile" "$(cat "$MS/notify.log" 2>/dev/null)" "/login"
mreset; echo "4102444800 x busy" > "$MM/bench-claude-api"
R="$(mw "$MLIMIT")"
assert_contains "the chain skips a benched profile" "$R" "switched from claude-login to deepseek"
assert_eq "a switch to another endpoint starts a new conversation" "$(head -n 1 "$MM/switch")" "fresh"

# Found on the real stack: claude --continue draws the old conversation again, with the
# failure that caused the switch, and the new profile must not be blamed for it.
mreset claude-token; date +%s > "$MM/before"
printf 'continue\nMODEL SWITCH (test): note\n' > "$MM/switch"; echo "$(date +%s) claude-api claude-token test" > "$MM/last-switch"
R="$(mw '● Please run /login · Invalid API key · Fix external API key')"
assert_contains "a switched session is left alone until its prompt is pasted" "$R" "waiting for its prompt"
assert_eq "so the redrawn failure switches nothing" "$(restarts)" "0"
echo "$(( $(date +%s) - 400 )) claude-api claude-token test" > "$MM/last-switch"
assert_contains "but not for longer than 5 minutes" "$(mw '● Please run /login · Invalid API key')" "switched from claude-token"
# On the home profile, so that going home can't be what switches.
mreset
R="$(mw "● Please run /login · Invalid API key · Fix external API key
❯ /loop You are multi
  MODEL SWITCH (2026-12-15T00:00:00Z): claude-api had its key refused.
● Reading the queue.")"
assert_lacks "a refused key above the switch note is history" "$R" "ALERT"
assert_eq "and switches nothing" "$(restarts)" "0"
R="$(mw "  MODEL SWITCH (2026-12-15T00:00:00Z): claude-api had its key refused.
● Please run /login · Invalid API key · Fix external API key")"
assert_contains "a refused key below the switch note is the new profile's" "$R" "switched from claude-login"
mreset
R="$(mw "$MLIMIT
  MODEL SWITCH (2026-12-15T00:00:00Z): claude-api hit its usage limit.
❯ ")"
assert_lacks "a usage limit above the switch note is history" "$R" "ALERT"
assert_eq "and switches nothing either" "$(restarts)" "0"
rm -f "$MM/before"

# Without MODEL_CHAIN nothing switches, and an unpaid Claude plan now alerts.
rm -rf "$SANDBOX/state-nova/watchdog"
R="$(wd "Claude Code can't use your Claude subscription because payment is past due")"
assert_contains "an unpaid Claude plan alerts" "$R" "ALERT[login-expired]"
assert_lacks "with one profile nothing switches" "$R" "model-switch"

# By hand: switch and stay, refuse what can't work, then follow the chain again.
mreset claude-login
R="$(msh deepseek)"
assert_contains "a profile can be chosen by hand" "$R" "switching multi to deepseek"
assert_eq "choosing by hand restarts claude" "$(restarts)" "1"
assert_eq "the choice is kept" "$(cat "$MM/pin")" "deepseek"
assert_contains "the note says who chose it, without addressing the owner as 'you'" "$(cat "$MM/switch")" "the owner chose deepseek by hand"
# Found on the real stack: in the minute between sessions, show said "not running".
R="$(FAKE_NO_SESSION=1 msh)"
assert_contains "between sessions, show says claude is restarting" "$R" "multi is restarting on deepseek"
assert_contains "show gives the reason for the last switch" "$R" "claude-login to deepseek, because the owner chose deepseek by hand"
booted deepseek
R="$(msh)"
assert_contains "show names the profile in use" "$R" "multi runs on deepseek (DeepSeek)"
assert_contains "show says it was chosen by hand" "$R" "Chosen by hand"
assert_contains "show lists the chain" "$R" "claude-api     Anthropic API key"
R="$(mw "$MLIMIT")"
assert_eq "the watchdog leaves a hand-picked profile alone" "$(restarts)" "0"
assert_contains "an unknown profile is refused" "$(msh nope)" "there is no profile named 'nope'"
sed 's/^CLAUDE_CODE_OAUTH_TOKEN=.*/CLAUDE_CODE_OAUTH_TOKEN=/' "$MW/agent.env" > "$SANDBOX/notoken.env"
assert_contains "a profile without its key is refused" \
  "$(env HOME="$HM" AGENT_ENV="$SANDBOX/notoken.env" PATH="$STUB:$PATH" bash "$MW/scripts/model.sh" claude-token 2>&1)" \
  "CLAUDE_CODE_OAUTH_TOKEN is not set"
assert_eq "a refused choice changes nothing" "$(cat "$MM/pin")" "deepseek"
: > "$TL2"
R="$(msh auto)"
assert_contains "auto follows the chain again" "$R" "switching to claude-login"
assert_nofile "auto forgets the choice" "$MM/pin"
mreset
R="$(FAKE_NO_SESSION=1 msh claude-api)"
assert_contains "a stopped agent starts on the profile chosen" "$R" "will start on claude-api"
assert_eq "a stopped agent is not restarted" "$(restarts)" "0"
rm -rf "$MS"

# ═════════════════════════ 10. container supervision ═════════════════════════
section "10. Container supervision (SUPERVISOR=container)"
bash -n "$REPO/docker/entrypoint.sh" && ok "entrypoint.sh parses" || bad "entrypoint.sh parses"
assert_file "Dockerfile shipped"       "$REPO/Dockerfile"
assert_file "compose.yaml shipped"     "$REPO/compose.yaml"
grep -qx '\*' "$REPO/.dockerignore" && ! grep -q '^!\.env' "$REPO/.dockerignore" \
  && ok ".env cannot enter the image" || bad ".env cannot enter the image"

grep -q '^/agents/\*$' "$REPO/.gitignore" && ok "agent directories are private by default" \
  || bad "agent directories are private by default"
assert_file "example agent profile shipped" "$REPO/agents/example/IDENTITY.md"
COMPOSE="$(cat "$REPO/compose.yaml")"
assert_contains "each agent mounts its own directory" "$COMPOSE" './agents/${AGENT:-semp}:/workspace'
assert_contains "each agent gets its own project"     "$COMPOSE" 'name: semperwake-${AGENT:-semp}'
assert_contains "per-agent settings are loaded"       "$COMPOSE" 'path: agents/${AGENT:-semp}/.env'
assert_contains "the mounted agent is the one named"  "$COMPOSE" 'AGENT: ${AGENT:-semp}'

HC="$SANDBOX/hc"; mkdir -p "$HC"
SCL="$SANDBOX/container-sc.log"; TL="$SANDBOX/container-tmux.log"; : > "$SCL"; : > "$TL"
OUT="$(run_install "$HC" box SUPERVISOR=container SYSTEMCTL_LOG="$SCL")"
assert_contains "container install completes" "$OUT" "installed for container supervision"
assert_contains "agent.env records the supervisor" "$(cat "$HC/box/agent.env")" "SUPERVISOR=container"
assert_file "scripts still generated"  "$HC/box/scripts/watchdog.sh"
assert_nofile "NO systemd units"       "$HC/.config/systemd/user/box-claude.service"
assert_lacks "linger not attempted"    "$OUT" "enabling linger"
assert_eq "systemctl never called"     "$(wc -l < "$SCL" | tr -d ' ')" "0"
OUT="$(run_install "$SANDBOX/hcb" bad SUPERVISOR=launchd 2>&1 || true)"
assert_contains "unknown supervisor rejected" "$OUT" "SUPERVISOR must be one of"

# Without a session the watchdog must restart by killing it: there is no unit to
# restart, and calling systemctl here would fail every time without saying why.
R="$(env AGENT_ENV="$HC/box/agent.env" FAKE_NO_SESSION=1 PATH="$STUB:$PATH" \
       SYSTEMCTL_LOG="$SCL" TMUX_LOG="$TL" bash "$HC/box/scripts/watchdog.sh" 2>&1)"
assert_contains "watchdog restarts the session" "$R" "restarting"
assert_eq "restart goes through tmux"  "$(grep -c '^kill-session$' "$TL")" "1"
assert_eq "watchdog never calls systemctl" "$(wc -l < "$SCL" | tr -d ' ')" "0"
assert_contains "attach logs points at docker" \
  "$(env PATH="$STUB:$PATH" bash "$HC/.local/bin/box-attach" logs 2>&1)" "docker compose logs"

# Found on a real agent: its owner removed a key from .env, and claude restarted on the
# old one for hours, because the container keeps the .env it was created with.
assert_contains "the container learns its .env checksum" "$COMPOSE" 'SEMPERWAKE_ENV_SUM: ${SEMPERWAKE_ENV_SUM:-}'
assert_contains "agent.env says to edit .env instead" "$(head -n 1 "$HC/box/agent.env")" "Written by install.sh from .env"
bwd() { # bwd [VAR=value...] — the box watchdog on a healthy pane
  env AGENT_ENV="$HC/box/agent.env" FAKE_PANE='box loop idle' PATH="$STUB:$PATH" \
      SENDKEYS_LOG="$SK" TMUX_LOG="$TL" SYSTEMCTL_LOG="$SCL" "$@" bash "$HC/box/scripts/watchdog.sh" 2>&1
}
printf 'OWNER_ID=1\n' > "$HC/box/.env"
BSUM="$(cksum < "$HC/box/.env" | awk '{ print $1 "-" $2 }')"
rm -rf "$SANDBOX/state-box/watchdog"
assert_lacks "an unchanged .env raises nothing" "$(bwd SEMPERWAKE_ENV_SUM="$BSUM")" "env-changed"
echo 'MODEL_CHAIN=claude-login' >> "$HC/box/.env"
R="$(bwd SEMPERWAKE_ENV_SUM="$BSUM")"
assert_contains "a .env edited since creation alerts" "$R" "ALERT[env-changed]"
assert_contains "with the command that applies it" "$R" "./semperwake restart box"
assert_contains "the other checks still run" "$R" "ok"
assert_contains "once" "$(bwd SEMPERWAKE_ENV_SUM="$BSUM")" "alert 'env-changed' deduped"
echo 'DEEPSEEK_MODEL=x' >> "$HC/box/.env"
assert_contains "and again for a further edit" "$(bwd SEMPERWAKE_ENV_SUM="$BSUM")" "ALERT[env-changed]"
rm "$HC/box/.env"; rm -rf "$SANDBOX/state-box/watchdog"
assert_contains "a deleted .env alerts too" "$(bwd SEMPERWAKE_ENV_SUM="$BSUM")" "ALERT[env-changed]"
rm -rf "$SANDBOX/state-box/watchdog"
assert_lacks "a container made without semperwake skips it" "$(bwd)" "env-changed"

# Enter on the bypass warning selects "No, exit", so pasting there kills claude.
BL="$SANDBOX/run.out"
env AGENT_ENV="$HC/box/agent.env" BOOTSTRAP_DELAY_SECS=0 FAKE_PANE='No, exit  Yes, I accept' \
    PATH="$STUB:$PATH" setsid bash "$HC/box/scripts/run.sh" > "$BL" 2>&1 &
RP=$!; sleep 1; kill -TERM -- "-$RP" 2>/dev/null; wait "$RP" 2>/dev/null
assert_contains "no auto-paste onto a human-only screen" "$(cat "$BL")" "skipping auto-bootstrap"
assert_lacks "prompt not loaded onto a human-only screen" "$(cat "$BL")" "loop prompt loaded"
env AGENT_ENV="$HC/box/agent.env" BOOTSTRAP_DELAY_SECS=0 \
    FAKE_PANE='Detected a custom API key in your environment' \
    PATH="$STUB:$PATH" setsid bash "$HC/box/scripts/run.sh" > "$BL" 2>&1 &
RP=$!; sleep 1; kill -TERM -- "-$RP" 2>/dev/null; wait "$RP" 2>/dev/null
assert_contains "no auto-paste onto the API key question" "$(cat "$BL")" "skipping auto-bootstrap"

# After a model switch the paste carries model.sh's note, once, so the agent answers the
# messages that arrived meanwhile instead of skipping them.
PL="$SANDBOX/paste.log"; BM="$SANDBOX/state-box/model"; mkdir -p "$BM"
paste_run() {
  : > "$PL"
  env AGENT_ENV="$HC/box/agent.env" BOOTSTRAP_DELAY_SECS=0 FAKE_PANE='box loop idle' PASTE_LOG="$PL" \
      SENDKEYS_LOG="$SK" PATH="$STUB:$PATH" setsid bash "$HC/box/scripts/run.sh" > "$BL" 2>&1 &
  RP=$!; sleep 3; kill -TERM -- "-$RP" 2>/dev/null; wait "$RP" 2>/dev/null   # the paste waits 1s for Enter
}
printf 'continue\nMODEL SWITCH (test): do NOT move the cursor to EOF.\n' > "$BM/switch"
paste_run
assert_contains "after a switch the prompt is pasted" "$(head -n 1 "$PL")" "/loop"
assert_contains "with the switch note at its end" "$(tail -n 1 "$PL")" "MODEL SWITCH (test)"
assert_contains "the runner says it added the note" "$(cat "$BL")" "with the model-switch note"
assert_nofile "the note is used once" "$BM/switch"
paste_run
assert_lacks "the next start pastes the plain prompt" "$(cat "$PL")" "MODEL SWITCH"

# Found on the real stack: a switch can end the session and start the next one inside
# the paste delay. The old session's paste must not paste, or take the next one's note.
SIDF="$SANDBOX/session-id"; echo '$1' > "$SIDF"
printf 'fresh\nMODEL SWITCH (next): the next session\x27s note\n' > "$BM/switch"; : > "$PL"
env AGENT_ENV="$HC/box/agent.env" BOOTSTRAP_DELAY_SECS=1 FAKE_PANE='box loop idle' PASTE_LOG="$PL" \
    FAKE_SESSION_ID_FILE="$SIDF" SENDKEYS_LOG="$SK" PATH="$STUB:$PATH" setsid bash "$HC/box/scripts/run.sh" > "$BL" 2>&1 &
RP=$!
# End the session only after run.sh has read its id, which it does before logging this.
for _ in $(seq 20); do grep -q 'session live' "$BL" 2>/dev/null && break; sleep 0.1; done
echo '$2' > "$SIDF"; sleep 3; kill -TERM -- "-$RP" 2>/dev/null; wait "$RP" 2>/dev/null
assert_eq "an ended session's prompt is not pasted" "$(cat "$PL")" ""
assert_contains "the runner says why" "$(cat "$BL")" "has ended"
assert_file "the next session's note is left for it" "$BM/switch"
rm -f "$BM/switch"

entry() { # entry <out> — start the entrypoint in its own process group
  env -i HOME="$HC" PATH="$STUB:/usr/local/bin:/usr/bin:/bin" AGENT=box WORKSPACE="$HC/box" \
      STATE_DIR="$SANDBOX/state-box" ENV_FILE=/nonexistent SUPERVISOR=container \
      PROMPT_POLL_SECS=1 WATCHDOG_BOOT_SECS=600 SENDKEYS_LOG="$SK" \
      setsid bash "$REPO/docker/entrypoint.sh" > "$1" 2>&1 &
  EP=$!
}
stop_entry() { kill -TERM -- "-$EP" 2>/dev/null; wait "$EP" 2>/dev/null; }

entry "$SANDBOX/ep1.out"; sleep 2
assert_contains "unfilled prompt holds the agent" "$(cat "$SANDBOX/ep1.out")" "waiting: fill in"
assert_lacks "claude not started on an unfilled prompt" "$(cat "$SANDBOX/ep1.out")" "starting detached tmux"
sed -i 's/<OWNER_NAME>/Owner/g; /<ONE PARAGRAPH/,/>$/d; /<FILL IN/,/>$/d' "$HC/box/BOOTSTRAP-PROMPT.txt"
sleep 2
assert_contains "filling the prompt starts the agent" "$(cat "$SANDBOX/ep1.out")" "starting detached tmux"
stop_entry

env -i HOME="$HC" PATH="$STUB:/usr/local/bin:/usr/bin:/bin" bash "$REPO/docker/entrypoint.sh" echo passed-through > "$SANDBOX/ep2.out" 2>&1
assert_eq "explicit command runs instead of the agent" "$(cat "$SANDBOX/ep2.out")" "passed-through"

# ═════════════════════════ 11. the semperwake command ═════════════════════════
section "11. The semperwake command"
bash -n "$REPO/semperwake" && ok "semperwake parses" || bad "semperwake parses"
# A copy, because `new` writes under its own agents/ directory.
CLI="$SANDBOX/cli"; mkdir -p "$CLI/agents"
cp -R "$REPO/agents/example" "$CLI/agents/example"
cp -R "$REPO/prompts" "$REPO/providers" "$REPO/docker" "$REPO/compose.yaml" "$REPO/semperwake" \
      "$REPO/install.sh" "$REPO/Dockerfile" "$REPO/.dockerignore" "$CLI/"
DL="$SANDBOX/docker.log"; : > "$DL"
sw() { env PATH="$STUB:$PATH" DOCKER_LOG="$DL" bash "$CLI/semperwake" "$@" 2>&1; }
fill() { sed -i '/<ONE PARAGRAPH/,/>$/d; /<FILL IN/,/>$/d; s/<OWNER_NAME>/Owner/g' "$1"; }

assert_contains "new creates an agent" "$(sw new alpha --owner 'Ada Lovelace')" "agents/alpha is ready"
for f in IDENTITY.md SOUL.md MEMORY.md INSTINCTS.md HEARTBEAT.md JOBS.md BOOTSTRAP-PROMPT.txt .env; do
  assert_file "new adds $f" "$CLI/agents/alpha/$f"
done
assert_contains "identity carries the agent's name" "$(cat "$CLI/agents/alpha/IDENTITY.md")" "**Name:** alpha"
P="$(cat "$CLI/agents/alpha/BOOTSTRAP-PROMPT.txt")"
assert_contains "prompt carries the owner"  "$P" "Only Ada Lovelace directs you"
assert_lacks "prompt paths are substituted" "$P" "<WORKSPACE>"
assert_eq "agent .env is mode 600" "$(stat -c '%a' "$CLI/agents/alpha/.env")" "600"
assert_lacks "no chat settings without a provider" "$(cat "$CLI/agents/alpha/.env")" "OWNER_ID"
assert_contains "API key is offered, commented out" "$(cat "$CLI/agents/alpha/.env")" "#ANTHROPIC_API_KEY="
assert_contains "DeepSeek is offered, commented out" "$(cat "$CLI/agents/alpha/.env")" "#DEEPSEEK_API_KEY="

for name in Bad.Name ../escape UPPER -dash example; do
  assert_contains "new rejects '$name'" "$(sw new "$name")" "error:"
done
assert_eq "rejected names create nothing" "$(ls "$CLI/agents" | tr '\n' ' ')" "alpha example "

echo "MY EDIT" >> "$CLI/agents/alpha/SOUL.md"
rm "$CLI/agents/alpha/JOBS.md"
sw new alpha >/dev/null
assert_contains "new keeps existing edits" "$(cat "$CLI/agents/alpha/SOUL.md")" "MY EDIT"
assert_file "new restores what is missing" "$CLI/agents/alpha/JOBS.md"

R="$(sw check alpha)"
assert_contains "check finds unfilled placeholders" "$R" "still has placeholders on lines"
assert_contains "check reports the count"           "$R" "problem(s) to fix"
: > "$DL"
assert_contains "up refuses a failing agent" "$(sw up alpha)" "problem(s) to fix"
assert_lacks "nothing starts on a failed check" "$(cat "$DL")" "up -d"
fill "$CLI/agents/alpha/BOOTSTRAP-PROMPT.txt"
assert_contains "check passes a complete agent" "$(sw check alpha)" "alpha is ready."
echo "ANTHROPIC_API_KEY=sk-ant-secret-key-value" >> "$CLI/agents/alpha/.env"
R="$(sw check alpha)"
assert_contains "check sees the API key" "$R" "ok    ANTHROPIC_API_KEY is set"
assert_lacks "check never prints the key" "$R" "secret-key-value"
sed -i 's/^ANTHROPIC_API_KEY=.*/ANTHROPIC_API_KEY=not-a-key/' "$CLI/agents/alpha/.env"
R="$(sw check alpha)"
assert_contains "check warns on a malformed key" "$R" "warn  ANTHROPIC_API_KEY does not start with sk-ant-"
assert_contains "a malformed key does not block the agent" "$R" "alpha is ready."
echo "DEEPSEEK_API_KEY=sk-deep-secret-value" >> "$CLI/agents/alpha/.env"
R="$(sw check alpha)"
assert_contains "check sees the DeepSeek key" "$R" "ok    DEEPSEEK_API_KEY is set: the agent runs on DeepSeek"
assert_contains "check flags the ignored Anthropic key" "$R" "warn  an Anthropic credential is set too"
assert_lacks "check never prints the DeepSeek key" "$R" "deep-secret-value"
assert_contains "DeepSeek with a stray key is still ready" "$R" "alpha is ready."
sed -i -e '/^ANTHROPIC_API_KEY=/d' -e 's/^DEEPSEEK_API_KEY=.*/DEEPSEEK_API_KEY=sk-ant-api03-pasted/' "$CLI/agents/alpha/.env"
R="$(sw check alpha)"
assert_contains "check catches an Anthropic key pasted as DeepSeek's" "$R" "warn  DEEPSEEK_API_KEY looks like an Anthropic key"
assert_lacks "no stray-credential warning without one" "$R" "is set too"
sed -i '/^DEEPSEEK_API_KEY=/d' "$CLI/agents/alpha/.env"
: > "$DL"; sw up alpha >/dev/null
L="$(cat "$DL")"
assert_contains "up starts the named agent" "$L" "AGENT=alpha compose"
assert_contains "up runs detached"          "$L" "up -d"

sw new bravo --owner Owner --provider discord >/dev/null
fill "$CLI/agents/bravo/BOOTSTRAP-PROMPT.txt"
assert_contains "provider settings are scaffolded" "$(cat "$CLI/agents/bravo/.env")" "DISCORD_BOT_TOKEN="
R="$(sw check bravo)"
assert_contains "check wants the owner"   "$R" "FAIL  OWNER_ID is empty"
assert_contains "check wants the token"   "$R" "FAIL  DISCORD_BOT_TOKEN is empty"
sed -i 's/^OWNER_ID=.*/OWNER_ID=1234/; s/^DISCORD_BOT_TOKEN=.*/DISCORD_BOT_TOKEN=secret-token-value/' "$CLI/agents/bravo/.env"
R="$(sw check bravo)"
assert_contains "a missing self id only warns" "$R" "warn  SELF_BOT_ID is empty"
assert_lacks "check never prints a secret"     "$R" "secret-token-value"
assert_contains "the shared .env counts too" \
  "$(printf 'SLACK_APP_TOKEN=wrong\n' > "$CLI/.env"; sw new carol --provider slack >/dev/null; sed -i '/^SLACK_APP_TOKEN=/d' "$CLI/agents/carol/.env"; sw check carol)" \
  "FAIL  SLACK_APP_TOKEN should start with xapp-"
rm -f "$CLI/.env"

: > "$DL"
assert_contains "an unknown agent is explained" "$(sw up nobody)" "./semperwake new nobody"
assert_eq "an unknown agent reaches no docker command" "$(wc -l < "$DL" | tr -d ' ')" "0"

printf 'services:\n  agent: {}\n' > "$CLI/agents/alpha/compose.yaml"
: > "$DL"; sw down alpha >/dev/null
assert_contains "an agent's compose.yaml is included" "$(cat "$DL")" "agents/alpha/compose.yaml"
rm "$CLI/agents/alpha/compose.yaml"
# restart: the image is built from this checkout and checked, then a new container.
: > "$DL"; R="$(sw restart alpha)"
L="$(cat "$DL")"
assert_contains "restart applies .env and mount changes" "$L" "up -d --force-recreate"
assert_contains "restart builds the image from the checkout" "$L" "build -q --build-arg AGENT_UID=1000 --label semperwake.src="
assert_contains "the new image's scripts are parsed first" "$L" "run --rm --entrypoint bash sha256:newimage"
assert_contains "then it is tagged" "$L" "tag sha256:newimage semperwake:local"
assert_eq "build, check, tag, then the new container" \
  "$(awk '/ build -q /{b=NR} /--entrypoint bash/{c=NR} / tag /{t=NR} /force-recreate/{r=NR}
          END{print (b && b<c && c<t && t<r) ? "in order" : "out of order"}' "$DL")" "in order"
assert_contains "restart says the conversation ends" "$R" "Its live conversation ends"
SRC="$(sed -n 's/.*semperwake\.src=\([^ ]*\).*/\1/p' "$DL" | head -n 1)"
assert_contains "the image records the code and AGENT_UID it was built from" "$SRC" "-uid1000"
# Docker gives even a fully cached rebuild a new image id, and a new id means a new
# container, so an image built from this code is kept.
: > "$DL"; FAKE_IMAGE="sha256:newimage $SRC" sw restart alpha >/dev/null
assert_lacks "an image built from this code is not built again" "$(cat "$DL")" "build -q"
assert_contains "and the restart still happens" "$(cat "$DL")" "up -d --force-recreate"
ASUM="$(cksum < "$CLI/agents/alpha/.env" | awk '{ print $1 "-" $2 }')"
assert_contains "the container is told its .env checksum" "$(grep ' compose ' "$DL" | tail -n 1)" "SUM=$ASUM"

# As Compose does: AGENT_UID from the shared .env, never an agent's own.
printf 'AGENT_UID=1234\n' > "$CLI/.env"; echo 'AGENT_UID=999' >> "$CLI/agents/alpha/.env"
: > "$DL"; FAKE_IMAGE="sha256:newimage $SRC" sw restart alpha >/dev/null
assert_contains "a changed AGENT_UID rebuilds, for the shared one" "$(cat "$DL")" "AGENT_UID=1234"
assert_lacks "never an agent's own" "$(cat "$DL")" "AGENT_UID=999"
rm -f "$CLI/.env"; sed -i '/^AGENT_UID=/d' "$CLI/agents/alpha/.env"

# A checkout left mid-merge would put the conflict into the agent's scripts.
printf '<<<<<<< Updated upstream\n' >> "$CLI/install.sh"
: > "$DL"; R="$(sw restart alpha)"
assert_contains "a checkout mid-merge is refused" "$R" "merge conflict markers in install.sh"
assert_lacks "nothing is built" "$(cat "$DL")" "build -q"
assert_lacks "and the agent is left as it is" "$(cat "$DL")" " compose "
sed -i '/^<<<<<<< /d' "$CLI/install.sh"

# A rebuild names the other running agents still on the previous image.
: > "$DL"
R="$(FAKE_IMAGE="sha256:oldimage 0-0" FAKE_PS_IDS="c1 c2 c3" \
     FAKE_PROJECTS=$'semperwake-alpha sha256:oldimage\nsemperwake-bravo sha256:oldimage\nsemperwake-carol sha256:newimage' \
     sw restart alpha)"
assert_contains "a rebuild names agents on the previous image" "$R" "Still on the previous image: bravo."
assert_lacks "but not one already on the new image" "$R" "carol"

# A running agent, current or out of date. hash1 is what Compose would give it now.
on() { # on <container settings hash> <container image> <tagged image and its label> <command...>
  local h="$1" i="$2" t="$3"; shift 3
  FAKE_RUNNING=cid1 FAKE_CONTAINER="$h $i" FAKE_IMAGE="$t" FAKE_PS_STATUS="Up 2 hours" sw "$@"
}
R="$(on hash1 sha256:newimage "sha256:newimage $SRC" status alpha)"
assert_lacks "a current agent is not out of date" "$R" "out of date"
R="$(on hash0 sha256:newimage "sha256:newimage $SRC" status alpha)"
assert_contains "status sees a .env changed since the start" "$R" "its .env or compose.yaml changed since it started"
assert_contains "and says how to apply it" "$R" "./semperwake restart alpha"
assert_contains "status sees a newer image" \
  "$(on hash1 sha256:oldimage "sha256:newimage $SRC" status alpha)" "a newer image was built since it started"
assert_contains "status sees code newer than the image" \
  "$(on hash1 sha256:newimage "sha256:newimage 0-0" status alpha)" "changed since its image was built"
assert_contains "and an image built by hand" \
  "$(on hash1 sha256:newimage "sha256:newimage" status alpha)" "built outside semperwake"
assert_contains "list marks an agent out of date" \
  "$(on hash0 sha256:newimage "sha256:newimage $SRC" list)" "Up 2 hours, out of date"
assert_lacks "and leaves a current one alone" \
  "$(on hash1 sha256:newimage "sha256:newimage $SRC" list)" "out of date"

# up applies what changed, and leaves a current agent and its conversation alone.
: > "$DL"; R="$(on hash1 sha256:newimage "sha256:newimage $SRC" up alpha)"
assert_contains "up leaves a current agent as it is" "$R" "already runs on this code and these settings"
assert_lacks "without forcing a new container" "$(cat "$DL")" "force-recreate"
R="$(on hash0 sha256:newimage "sha256:newimage $SRC" up alpha)"
assert_contains "up restarts an out-of-date agent" "$R" "restarting alpha in a new container, because:"
assert_contains "and says why" "$R" "its .env or compose.yaml changed since it started"

: > "$DL"; sw job alpha daily-summary >/dev/null
assert_contains "job queues a normalized event" "$(cat "$DL")" '"kind":"job","job":"daily-summary"'
assert_contains "job rejects unsafe names" "$(sw job alpha 'x"; rm -rf /')" "usage:"
L="$(sw list)"
assert_contains "list shows agents"   "$L" "alpha"
assert_lacks "list hides the template" "$L" "example"

# Models from the CLI: show and switch through the agent's own model.sh, and set up a
# chain and its keys without editing .env by hand.
sw new delta --owner Owner >/dev/null; fill "$CLI/agents/delta/BOOTSTRAP-PROMPT.txt"
DENV="$CLI/agents/delta/.env"
: > "$DL"; sw model delta >/dev/null
assert_contains "model runs the agent's model.sh" "$(cat "$DL")" "model.sh"
# Found on the real stack: exec and run skip the entrypoint that sets AGENT_ENV.
assert_contains "model tells model.sh where agent.env is" "$(cat "$DL")" 'AGENT_ENV="$WORKSPACE/agent.env"'
assert_contains "a stopped agent is installed first" "$(cat "$DL")" "run --rm -T agent"
assert_contains "with no profile named, model shows" "$(cat "$DL")" "sh show"
: > "$DL"; sw model delta deepseek >/dev/null
assert_contains "model passes the profile on" "$(cat "$DL")" "sh deepseek"
assert_contains "model refuses a malformed name" "$(sw model delta 'Deep Seek')" "usage:"

R="$(sw model delta chain claude-login,nope)"
assert_contains "chain refuses an unknown profile" "$R" "there is no profile named 'nope'"
assert_eq "a refused chain is not saved" "$(grep -c '^MODEL_CHAIN=' "$DENV")" "0"
R="$(sw model delta chain 'claude-login, deepseek')"
assert_eq "chain saves MODEL_CHAIN" "$(grep '^MODEL_CHAIN=' "$DENV")" "MODEL_CHAIN=claude-login,deepseek"
assert_contains "chain names the keys still missing" "$R" "Not set yet: DEEPSEEK_API_KEY"
assert_contains "a stopped agent uses it when it starts" "$R" "takes effect when delta starts"
R="$(sw check delta)"
assert_contains "check reads the chain" "$R" "ok    model claude-login is set up"
assert_contains "check warns about a missing key" "$R" "warn  model deepseek needs DEEPSEEK_API_KEY"
assert_contains "a missing key does not block the agent" "$R" "delta is ready."
sed -i 's/^MODEL_CHAIN=.*/MODEL_CHAIN=claude-login,ghost/' "$DENV"
assert_contains "check fails an unknown profile" "$(sw check delta)" "FAIL  MODEL_CHAIN names 'ghost'"

# setup asks for the provider, then for Anthropic whether it is an API key or a
# subscription, then which subscription, then the keys, and then for fallbacks.
R="$(printf '1\n2\n1\n1\n1\nsk-ant-api03-setupsecret\n2\nsk-deepsetupsecret\ndeepseek-v4-pro[1m]\n\n' | sw model delta setup)"
assert_contains "setup asks for the provider first" "$R" "Which provider should delta use first?"
assert_contains "Anthropic offers an API key"      "$R" "1) API key, billed to your Anthropic API account, per token"
assert_contains "or a Claude subscription"         "$R" "2) Claude subscription, billed to your Claude plan"
assert_contains "a subscription is a login or a token" "$R" "Which Claude subscription?"
assert_contains "setup offers fallbacks"           "$R" "Add a fallback"
assert_eq "setup saves the chain in the order chosen" "$(grep '^MODEL_CHAIN=' "$DENV")" "MODEL_CHAIN=claude-login,claude-api,deepseek"
assert_eq "setup saves the API key"      "$(grep '^ANTHROPIC_API_KEY=' "$DENV")" "ANTHROPIC_API_KEY=sk-ant-api03-setupsecret"
assert_eq "setup saves the DeepSeek key" "$(grep '^DEEPSEEK_API_KEY=' "$DENV")" "DEEPSEEK_API_KEY=sk-deepsetupsecret"
assert_eq "setup saves a chosen setting" "$(grep '^DEEPSEEK_MODEL=' "$DENV")" "DEEPSEEK_MODEL=deepseek-v4-pro[1m]"
assert_lacks "setup never prints a key" "$R" "setupsecret"
assert_eq "the agent's .env stays private" "$(stat -c '%a' "$DENV")" "600"
assert_contains "setup points to the login a subscription needs" "$R" "./semperwake login delta"
assert_contains "check accepts what setup wrote" "$(sw check delta)" "ok    model deepseek is set up"

R="$(printf '9\n1\n1\n\n\n' | sw model delta setup)"
assert_contains "a wrong number is asked again" "$R" "Type a number from 1 to 2."
assert_contains "a key already set can be kept" "$R" "ANTHROPIC_API_KEY is set"
assert_eq "Enter keeps it" "$(grep '^ANTHROPIC_API_KEY=' "$DENV")" "ANTHROPIC_API_KEY=sk-ant-api03-setupsecret"
assert_eq "a one-model chain is saved" "$(grep '^MODEL_CHAIN=' "$DENV")" "MODEL_CHAIN=claude-api"
R="$(printf '2\nsk-bad"quote\n' | sw model delta setup)"
assert_contains "a key .env can't hold is refused" "$R" "can't hold"
assert_eq "and the old key is kept" "$(grep '^DEEPSEEK_API_KEY=' "$DENV")" "DEEPSEEK_API_KEY=sk-deepsetupsecret"

# In a terminal, model offers a numbered menu to switch.
if command -v script >/dev/null; then
  : > "$DL"
  printf '4\n' | script -qec "env PATH='$STUB:$PATH' DOCKER_LOG='$DL' bash '$CLI/semperwake' model delta" /dev/null \
    > "$SANDBOX/tty.out" 2>&1
  assert_contains "in a terminal, model offers the switch" "$(cat "$SANDBOX/tty.out")" "Switch delta to another model?"
  assert_contains "the profile picked is switched to" "$(tail -n 1 "$DL")" "sh deepseek"
else printf '  - skipped (no script): the terminal menu\n'; fi

# A model added as a profile shows up in setup, with nothing else changed.
mkdir -p "$CLI/agents/delta/providers"
cat > "$CLI/agents/delta/providers/gateway.sh" <<'EOF'
LABEL="Company gateway"
PROVIDER="Company gateway"
METHOD="API key"
BILLED="your company"
ENDPOINT=gateway
SECRETS="GATEWAY_KEY"
env_for_claude() { export ANTHROPIC_BASE_URL=https://gateway.invalid ANTHROPIC_AUTH_TOKEN="$GATEWAY_KEY"; }
EOF
R="$(printf '3\ngk-setupvalue\n\n' | sw model delta setup)"
assert_contains "a new profile is offered as a provider" "$R" "3) Company gateway"
assert_eq "its key is saved" "$(grep '^GATEWAY_KEY=' "$DENV")" "GATEWAY_KEY=gk-setupvalue"
assert_eq "it can be home" "$(grep '^MODEL_CHAIN=' "$DENV")" "MODEL_CHAIN=gateway"
assert_contains "check knows it" "$(sw check delta)" "ok    model gateway is set up"

# A new key or chain reaches a running agent only in a new container, so chain and
# setup make one themselves, without asking.
: > "$DL"; R="$(on hash1 sha256:newimage "sha256:newimage $SRC" model delta chain claude-login,deepseek </dev/null)"
assert_contains "chain restarts a running agent to use it" "$R" "restarting delta in a new container to use it"
assert_lacks "without asking" "$R" "[y/N]"
assert_contains "in a new container" "$(grep ' compose ' "$DL" | tail -n 1)" "up -d"

# A switch on an agent whose .env changed since it started: its container doesn't have
# the new key, so the choice is made with it stopped, and it starts on it anew.
: > "$DL"; R="$(on hash0 sha256:newimage "sha256:newimage $SRC" model delta deepseek)"
assert_contains "a switch after a .env change says it restarts" "$R" "changed since it started, so it restarts"
assert_eq "stop, choose in a container of its own, then start anew" \
  "$(awk '/ stop/{s=NR} /run --rm -T agent.*sh deepseek/{c=NR} / up -d/{u=NR}
          END{print (s && s<c && c<u) ? "in order" : "out of order"}' "$DL")" "in order"
: > "$DL"; on hash1 sha256:newimage "sha256:newimage $SRC" model delta deepseek >/dev/null
assert_contains "a switch on a current agent runs in it" "$(cat "$DL")" "exec -T agent"
assert_lacks "and doesn't stop it" "$(cat "$DL")" " stop"
assert_contains "model shows when the agent is out of date" \
  "$(on hash0 sha256:newimage "sha256:newimage $SRC" model delta </dev/null)" "delta is out of date"

# The checksum the CLI passes in is the one the watchdog computes in the container.
CSUM="$(sed -n 's/^AGENT=delta compose .*SUM=\([^ ]*\)$/\1/p' "$DL" | tail -n 1)"
assert_contains "the CLI passes a checksum of the .env" "$CSUM" "-"
cp "$DENV" "$HC/box/.env"; rm -rf "$SANDBOX/state-box/watchdog"
assert_lacks "the CLI and the watchdog agree on it" "$(bwd SEMPERWAKE_ENV_SUM="$CSUM")" "env-changed"

# ═════════════════════════ 12. hermeticity ═════════════════════════
section "12. Hermeticity"
assert_eq "no units written to the real \$HOME" \
  "$(ls "$HOME/.config/systemd/user/"{solo,nova,disc,envagent}-* 2>/dev/null | wc -l)" "0"
assert_eq "no agent state outside the sandbox" \
  "$(ls -d /tmp/solo-state /tmp/nova-state /tmp/disc-state 2>/dev/null | wc -l)" "0"
if command -v tmux >/dev/null; then
  tmux has-session -t nova 2>/dev/null && bad "a real tmux session 'nova' exists" \
    || ok "no real tmux session created"
else ok "tmux absent; nothing could be created"; fi

# ═════════════════════════ summary ═════════════════════════
printf '\n'
if [ "$FAIL" -eq 0 ]; then
  printf '%s  %d passed\n' "$(green 'ALL TESTS PASSED')" "$PASS"; exit 0
else
  printf '%s  %d passed, %d failed\n' "$(red 'TESTS FAILED')" "$PASS" "$FAIL"; exit 1
fi
