# deepseek — DeepSeek's Anthropic-compatible API, billed per token by DeepSeek.
# claude is configured as DeepSeek's Claude Code guide gives it.
LABEL="DeepSeek"
PROVIDER="DeepSeek"
METHOD="API key"
ABOUT="a key from platform.deepseek.com"
BILLED="your DeepSeek account, per token"
ENDPOINT=deepseek
SECRETS="DEEPSEEK_API_KEY"
SETTINGS="DEEPSEEK_MODEL=deepseek-flash[1m]"
# DeepSeek documents HTTP 401 for a bad key and 402 for an empty balance, and claude
# shows them unretried, as "API Error: 402 Insufficient Balance".
DEAD="authentication fails|insufficient balance"

env_for_claude() {
    # ANTHROPIC_AUTH_TOKEN outranks a stored Claude login, so that is never sent to
    # DeepSeek either.
    export ANTHROPIC_BASE_URL=https://api.deepseek.com/anthropic
    export ANTHROPIC_AUTH_TOKEN="$DEEPSEEK_API_KEY"
    export ANTHROPIC_MODEL="$DEEPSEEK_MODEL"
    export ANTHROPIC_DEFAULT_OPUS_MODEL="$DEEPSEEK_MODEL"
    export ANTHROPIC_DEFAULT_SONNET_MODEL="$DEEPSEEK_MODEL"
    export ANTHROPIC_DEFAULT_HAIKU_MODEL=deepseek-flash
    export CLAUDE_CODE_SUBAGENT_MODEL=deepseek-flash
    export CLAUDE_CODE_EFFORT_LEVEL=max
    export CLAUDE_CODE_AUTO_COMPACT_WINDOW=786432
}
