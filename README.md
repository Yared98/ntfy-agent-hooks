# ntfy-agent-hooks

Push a phone notification through [ntfy](https://ntfy.sh) when an AI coding agent finishes a turn, fails, or is waiting for you. Agent-agnostic, with no install step besides copying one script:

- **Windows**: `ntfy-hook.ps1` (PowerShell 5.1, no external modules; also runs under `pwsh` 7 on any OS)
- **macOS / Linux / Git Bash**: `ntfy-hook.sh` (POSIX `sh`, requires `curl` and `jq`, `python3`, or `python`)

## Supported Agents

| Agent | Hook config location | Events handled |
|---|---|---|
| Claude Code (`claude`) | `~/.claude/settings.json` | `Stop` (done), `Notification` (`permission_prompt`, `agent_needs_input`, `elicitation_dialog` -> attention) |
| Cursor (`cursor`) | `~/.cursor/hooks.json` | `stop` (`completed` -> done, `error` -> error) |
| Grok Build (`grok`) | `~/.grok/hooks/*.json` | `Stop` (done), `StopFailure` (error), `Notification` (attention) |
| Antigravity (`agy`) | `~/.gemini/config/hooks.json` | `Stop` (`ERROR`, `MAX_INVOCATIONS`, `MAX_FORCED_INVOCATIONS`, `MAX_TOKEN_BUDGET_EXCEEDED` -> error; else done) |
| Gemini CLI (`gemini`) | `~/.gemini/settings.json` | `AfterAgent` (done), `Notification` (attention) |
| Codex (`codex`) | `~/.codex/hooks.json` | `Stop` (done), `PermissionRequest` (attention) |

See [examples/](examples/) for ready-to-use hook snippets for each agent.

## Quick Start

1. Copy `ntfy-hook.ps1` (Windows) or `ntfy-hook.sh` (macOS/Linux) to your home directory (e.g. `C:\Users\YOUR_USER\ntfy-hook.ps1` or `~/ntfy-hook.sh`).
2. Copy `config.example.json` to `~/.ntfy-agent-hooks.json` (`%USERPROFILE%\.ntfy-agent-hooks.json` on Windows) and set your `topic` (and `server` / `token` if using a private ntfy server):

```json
{
  "server": "https://ntfy.sh",
  "topic": "my-agents",
  "token": "tk_example",
  "idle_seconds": 120,
  "priority": { "done": 3, "attention": 4, "error": 4 },
  "agents": ["claude", "cursor", "grok", "agy", "gemini", "codex"]
}
```

3. Add the hook entry from `examples/<agent>.json` to your agent's hook configuration file.

## Configuration

Config file path: `NTFY_AGENT_CONFIG` if set, otherwise `~/.ntfy-agent-hooks.json`. Environment variables override file values:

| Key | Env var | Default |
|---|---|---|
| `server` | `NTFY_AGENT_SERVER` | `https://ntfy.sh` |
| `topic` | `NTFY_AGENT_TOPIC` | *(required)* |
| `token` | `NTFY_AGENT_TOKEN` | *(none)* |
| `idle_seconds` | `NTFY_AGENT_IDLE` | `120` |
| `priority` | — | `{"done":3,"attention":4,"error":4}` |
| `agents` | — | all agents |
| `include_title` | `NTFY_AGENT_INCLUDE_TITLE` (`1`/`0`) | `false` |

`token` may also be `"file:<path>"` to read the token from a file (trimmed).

`include_title: true` appends the conversation title to the body (`my-project · Fix login bug`, at most 80
characters). Claude Code is supported (the title comes from the session transcript); other agents only if
their hook payload carries a `conversation_title` or `session_title` field. Off by default, since the title
is conversation content sent to your ntfy server.

## Scripted runs

Headless runs fire the same hooks as your own sessions (for example a tool that polls `claude -p "/usage"`), and the hook cannot tell them apart. Silence them with either:

- `NTFY_AGENT_SKIP=1` in the environment of that run (the hook exits without sending), or
- for Claude Code, `claude -p ... --settings '{"disableAllHooks": true}'`, which turns off every hook for that run.

## Idle Gate & De-duplication

- **Idle gate**: skips notifications if keyboard/mouse idle time is below `idle_seconds` (default `120`). Set `idle_seconds: 0` to disable.
- **De-duplication**: skips identical `(agent, session, kind)` notifications within 15 seconds using a state file in the temp directory (`ntfy-agent-hooks.state`).

## Manual Mode

Any script or agent can invoke the hook directly without stdin:

```sh
sh ~/ntfy-hook.sh claude --kind attention --text "Waiting for approval"
```

```powershell
powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Users\YOUR_USER\ntfy-hook.ps1" claude -Kind attention -Text "Waiting for approval"
```

## Privacy & Safety

- Always exits `0` and never writes to stdout.
- Never sends prompt text, agent output, tool input/output, file contents, commands, or e-mail — only the agent display name, status, project folder base name (or `--text` in manual mode, truncated to 200 chars). With `include_title` on, also the conversation title.
- HTTP timeout is 3 seconds with no retries.

## Tests

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests/run.ps1
```

```sh
sh tests/run.sh
```
