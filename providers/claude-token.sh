# claude-token — a long-lived Claude subscription token from `claude setup-token`,
# which can belong to a different Claude account from the stored login. Billed to
# that account's Claude plan.
LABEL="Claude subscription token"
PROVIDER="Anthropic (Claude)"
METHOD="Claude subscription"
ABOUT="a long-lived token from 'claude setup-token', which can be another account"
BILLED="your Claude plan"
ENDPOINT=anthropic
SECRETS="CLAUDE_CODE_OAUTH_TOKEN"
SETTINGS=""
DEAD="can.t use your claude subscription|payment is past due"

# Exported only when set, as claude.sh did before profiles existed.
env_for_claude() {
    [ -z "${CLAUDE_CODE_OAUTH_TOKEN:-}" ] || export CLAUDE_CODE_OAUTH_TOKEN
}
