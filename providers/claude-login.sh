# claude-login — the Claude login stored by `./semperwake login <name>`, or by the
# account switch over chat (relogin.sh). Billed to your Claude plan.
#
# A profile is sourced by bash, so keep it to assignments and functions. See
# providers/README.md for every field.
LABEL="Claude login"
PROVIDER="Anthropic (Claude)"
METHOD="Claude subscription"
ABOUT="sign in once in a browser, with ./semperwake login"
BILLED="your Claude plan"
ENDPOINT=anthropic
SECRETS=""
SETTINGS=""
# Seen on a real pane while the watchdog reported "ok":
#   Claude Code can't use your Claude subscription … payment is past due
DEAD="can.t use your claude subscription|payment is past due"
# /login replaces the stored login this profile uses, so the account switch over chat
# (relogin.sh) can end its usage limit. No other profile reads that login.
RELOGIN=yes

ready() {
    [ -s "${HOME:-}/.claude/.credentials.json" ] && return 0
    echo "no stored Claude login: run ./semperwake login"
    return 1
}

# A new login rewrites this file, which tells model.sh the owner has fixed it.
credential_id() { cat "${HOME:-}/.claude/.credentials.json" 2>/dev/null; }

# Nothing to add: with every other credential withheld, claude uses the stored login.
env_for_claude() { :; }
