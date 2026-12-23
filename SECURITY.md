# Security

## Report a vulnerability

Please report it privately. On GitHub, open the repository's **Security** tab and choose **Report a
vulnerability**. Don't open a public issue or pull request until there is a fix.

Say what an attacker needs, what they gain, and how to reproduce it. Leave out real tokens, channel
ids and hostnames. Only the latest `main` is supported.

## What counts

semperwake runs `claude` with permission prompts off, so these matter most:

- a way for anyone but the owner to be tagged as the owner, or to write the event queue
- a way for an agent to reach the host from its container
- a token or key that ends up in a log, a command's arguments, an image layer or another service
- a way for a message to stop the agent or its watchdog without anyone being told

## What doesn't

The prompt is policy, not a boundary. An agent talked into misusing access it was given is a known
limit of the design. The [Safety](README.md#safety--read-this-part) section says how to limit that
access. A prompt change that makes it harder is still welcome.

## If a token leaks

Revoke it first, at Anthropic, DeepSeek, Slack or Discord. Then put the new one in `.env` and run
`./semperwake restart <name>`, or `./install.sh` natively. Deleting a commit doesn't undo a leak.
