# Security policy

JoinerCode runs agent processes with your user's permissions, holds a socket that controls them, and
accepts connections from paired phones. Please report problems in any of those areas privately.

## Reporting a vulnerability

Use GitHub's private vulnerability reporting:
[Report a vulnerability](https://github.com/michaeljoiner/JoinerCode/security/advisories/new).
Please don't open a public issue.

Include what an attacker can do, the steps or a proof of concept, and the commit you tested. You should
hear back within a week. Once a fix is ready, we'll publish an advisory and credit you unless you'd rather
stay anonymous.

## Scope

In scope:

- the daemon socket and its peer checks
- the phone gateway, pairing and the Noise handshake
- push payload sealing
- MCP tool access and per-session tokens
- hooks and settings that JoinerCode injects into agents
- the build Mac (ssh) runner
- anything that leaks credentials, account tokens or terminal contents

Out of scope:

- what an agent you started chooses to do with the permissions you gave it
- vulnerabilities in the agent CLIs themselves (report those to their vendors), Tailscale or Ghostty
- issues that need an attacker who already controls your user account on the Mac

## Supported versions

There are no releases yet. Fixes go to the `main` branch.
