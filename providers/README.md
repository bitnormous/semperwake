# Model profiles

Each file here is one way of running `claude`: the endpoint it talks to, the credential it needs and
the models it uses. `MODEL_CHAIN` in an agent's `.env` lists the profiles that agent may use, best
first. See "Switch models and fall back" in the [README](../README.md).

| Profile | Credential | Billed to |
|---|---|---|
| `claude-login` | The login from `./semperwake login <name>`, or the account switch over chat | Your Claude plan |
| `claude-token` | `CLAUDE_CODE_OAUTH_TOKEN` | Your Claude plan |
| `claude-api` | `ANTHROPIC_API_KEY` | Your Anthropic API account, per token |
| `deepseek` | `DEEPSEEK_API_KEY`, and optionally `DEEPSEEK_MODEL` | Your DeepSeek account, per token |

## Fields

A profile is a bash file that only assigns variables and defines functions. It is sourced on the
host by `./semperwake check` as well, so it must also parse in macOS's bash 3.2.

| Field | Required | Meaning |
|---|---|---|
| `LABEL` | yes | A name for people, shown by `semperwake model` and in alerts |
| `BILLED` | no | Who pays for it, shown by `semperwake model <name> setup` |
| `PROVIDER` | no | The company behind it, the first choice in `setup`. Defaults to `LABEL` |
| `METHOD` | no | How it is paid for, such as `API key` or `Claude subscription`, the second choice in `setup` when a provider offers more than one. Defaults to `LABEL` |
| `ABOUT` | no | One line on where its credential comes from, shown when `setup` asks which one |
| `ENDPOINT` | yes | The API it talks to. A switch between two profiles with the same endpoint continues the conversation; a switch to another endpoint starts a new one from the memory files |
| `SECRETS` | yes, may be empty | Space-separated variables the profile needs, all set. They are never given to another profile |
| `SETTINGS` | no | Space-separated `NAME=default` pairs, for optional settings |
| `DEAD` | no | An extended regex, matched without case, for text `claude` shows when only a human can fix this profile: a refused key, an empty balance, an unpaid plan |
| `env_for_claude` | yes | A function that exports what `claude` needs. It runs after every profile's secrets have been withheld |
| `ready` | no | A function that fails, printing why, when the profile can't be used for another reason |
| `RELOGIN` | no | `yes` if `/login` changes this profile's credential, so the watchdog may offer the account switch over chat at a usage limit |
| `credential_id` | no | A function printing something that changes when a human fixes the credential, beyond the values of `SECRETS` |

## Adding one

1. Write `providers/<name>.sh`. Names use lowercase letters, digits and hyphens.
2. Document its `SECRETS` and `SETTINGS` in `.env.example`.

The installer writes every profile's variables into `agent.env`. `claude.sh`, `model.sh`, `check`
and the watchdog read every profile, so nothing else changes. The tests check each profile's fields
and that no other profile's secret reaches `claude`.

A private endpoint, such as a company gateway, goes in `agents/<name>/providers/<profile>.sh`
instead. That folder is never committed, and a profile there replaces a shipped one with the same
name.
