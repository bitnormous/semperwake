# claude-api — an Anthropic API key from console.anthropic.com, billed per token.
# The installer approves the key in ~/.claude.json, or claude would stop to ask.
LABEL="Anthropic API key"
PROVIDER="Anthropic (Claude)"
METHOD="API key"
ABOUT="a key from console.anthropic.com"
BILLED="your Anthropic API account, per token"
ENDPOINT=anthropic
SECRETS="ANTHROPIC_API_KEY"
SETTINGS=""
# The watchdog's shared login check already covers "Invalid API key" and an empty
# credit balance.
DEAD=""

# Exported only when set, as claude.sh did before profiles existed.
env_for_claude() {
    [ -z "${ANTHROPIC_API_KEY:-}" ] || export ANTHROPIC_API_KEY
}
