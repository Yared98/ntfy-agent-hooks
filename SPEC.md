# ntfy-agent-hooks: specification (phase 1: notify)

Push a phone notification through [ntfy](https://ntfy.sh) when an AI coding agent
finishes a turn, fails, or is waiting for you. Agent-agnostic, no install step besides
copying one script: Windows PowerShell 5.1 (no modules) and POSIX `sh` + `curl`.

Phase 2 (not in this phase): answer from the phone (see "Phase 2" at the end).

## Files

```
ntfy-hook.ps1            Windows PowerShell 5.1 (also runs under pwsh 7 on any OS)
ntfy-hook.sh             POSIX sh; needs curl and (jq or python3) to read JSON
examples/                hook config snippets, one file per agent (see "Agents")
config.example.json
tests/fixtures/*.json    sample hook payloads (one per agent/event), no real data
tests/run.ps1            runs every fixture through ntfy-hook.ps1 in dry-run, asserts
tests/run.sh             same for ntfy-hook.sh
README.md                English; README.pt-BR.md Portuguese (same content)
LICENSE                  MIT, "Copyright (c) 2026 ntfy-agent-hooks contributors"
.github/workflows/test.yml   runs tests/run.ps1 on windows-latest and tests/run.sh on ubuntu-latest
```

## Invocation

`ntfy-hook.ps1 <agent>` / `ntfy-hook.sh <agent>`. The hook payload JSON comes on stdin.
`<agent>`: `claude`, `cursor`, `grok`, `agy`, `gemini`, `codex`.

Manual mode (any script or agent can call it): `ntfy-hook <agent> --kind <done|attention|error> [--text "..."]`
(PowerShell: `-Kind`, `-Text`); stdin is not read in manual mode.

Hard rules for both scripts:
- ALWAYS exit 0 and NEVER write anything to stdout (hooks interpret stdout). Errors go to stderr
  only when `NTFY_AGENT_DEBUG=1`.
- Total run time bounded: HTTP timeout 3 s, no retries.
- Never send prompt text, agent output, tool input/output, file contents, commands or e-mail.
  Only: agent display name, kind, project folder base name (last path component of the cwd),
  and, in manual mode, the `--text` given (truncated to 200 chars).
- Never print the token, not even in debug.
- `NTFY_AGENT_SKIP=1` in the environment: exit at once, nothing sent (opt-out for scripted runs).

## Event mapping (payload → kind, or skip)

| agent  | config location                         | event field                    | mapping |
|--------|-----------------------------------------|--------------------------------|---------|
| claude | `~/.claude/settings.json`               | `hook_event_name`              | `Stop` → done; `Notification` with `notification_type` `permission_prompt`, `agent_needs_input` or `elicitation_dialog` → attention; `idle_prompt` and anything else → skip |
| cursor | `~/.cursor/hooks.json` (Cursor / Grok Build Agents Window) | `hook_event_name` | `stop`: `status` `completed` → done, `error` → error, `aborted` → skip |
| grok   | `~/.grok/hooks/*.json` (Grok Build terminal) | `hook_event_name` or `hookEventName` | `Stop` → done; `StopFailure` → error; `Notification` → attention |
| agy    | `~/.gemini/config/hooks.json` (Antigravity CLI, named hook) | `hookEventName` | `Stop`: `terminationReason` in {`ERROR`,`MAX_INVOCATIONS`,`MAX_FORCED_INVOCATIONS`,`MAX_TOKEN_BUDGET_EXCEEDED`} → error, else done |
| gemini | `~/.gemini/settings.json` (Gemini CLI)  | `hook_event_name`              | `AfterAgent` → done; `Notification` → attention |
| codex  | `~/.codex/hooks.json`                   | `hook_event_name`              | `Stop` → done; `PermissionRequest` → attention |

Event names are compared case-insensitively. Unknown agent or event → skip (exit 0, nothing sent).

Project folder: first non-empty of `cwd`, `workspace_roots[0]`, `workspacePaths[0]`, `workspaceRoots[0]`;
base name only (handle both `\` and `/`). Empty if none.
Session id (used only for de-duplication, never sent): first non-empty of `session_id`, `sessionId`,
`conversation_id`, `conversationId`, `rootConversationId`.

## Idle gate

Do not notify when the user is at the computer. Before sending, read the seconds since the last
keyboard/mouse input; if it is lower than `idle_seconds` (default 120), skip. `idle_seconds: 0`
disables the gate. If idle time cannot be read, send anyway.
- Windows: `GetLastInputInfo` via `Add-Type` (user32.dll) and `[Environment]::TickCount`
  (handle the 32-bit wrap with unsigned arithmetic). If `Add-Type` fails (e.g. Constrained
  Language Mode), treat as unknown.
- macOS: `ioreg -c IOHIDSystem` `HIDIdleTime` (nanoseconds).
- Linux: `xprintidle` (milliseconds) if on PATH; otherwise unknown.
- Test override: env `NTFY_AGENT_IDLE_SECONDS=<n>` replaces the measurement.

## De-duplication

Skip if the same (agent, session, kind) was sent less than 15 s ago. State: one small file in the
temp dir (`ntfy-agent-hooks.state`, lines `<epoch> <sha256 of agent|session|kind>`), pruned of
entries older than 1 h. Missing session → no de-dup.

## Configuration

File: `NTFY_AGENT_CONFIG` if set, else `~/.ntfy-agent-hooks.json` (Windows: `%USERPROFILE%\.ntfy-agent-hooks.json`).
Env vars override file values. Missing server or topic → skip silently.

```json
{
  "server": "https://ntfy.sh",
  "topic": "my-agents",
  "token": "tk_...",
  "idle_seconds": 120,
  "priority": { "done": 3, "attention": 4, "error": 4 },
  "agents": ["claude", "cursor", "grok", "agy", "gemini", "codex"]
}
```

| key | env | default |
|---|---|---|
| server | `NTFY_AGENT_SERVER` | `https://ntfy.sh` |
| topic | `NTFY_AGENT_TOPIC` | (required) |
| token | `NTFY_AGENT_TOKEN` | none (no Authorization header) |
| idle_seconds | `NTFY_AGENT_IDLE` | 120 |
| priority | — | as above |
| agents | — | all; an agent not listed → skip |
| include_title | `NTFY_AGENT_INCLUDE_TITLE` (`1`/`0`) | false |

`token` may also be `"file:<path>"`: the token is read from that file (trimmed).

## Request

`POST <server>/<topic>` with headers:
- `Authorization: Bearer <token>` (only if a token is set)
- `Title: <Agent display name>: <Done|Needs you|Error>` (display names: Claude Code, Cursor, Grok Build, Antigravity, Gemini CLI, Codex)
- `Priority: <n>`
- `Tags: white_check_mark` (done) / `raising_hand` (attention) / `x` (error)
- body (UTF-8): project folder base name; in manual mode `--text` when given, else the folder; if both empty, `(no project)`.
- with `include_title` on (hook mode only), the conversation title is appended: `<folder> · <title>`, or just
  `<title>` without a folder. Source: payload `conversation_title` / `conversationTitle` / `session_title` /
  `sessionTitle`, else the last `{"type":"custom-title","customTitle":...}` record in the last 1 MB of
  `transcript_path` (Claude Code). Whitespace and control characters collapse to one space; at most 80
  characters. No title found → body unchanged.

Header values must be ASCII; if the title would contain non-ASCII, send it RFC 2047 encoded
(`=?UTF-8?B?...?=`), which ntfy accepts.

## Dry run (tests)

`NTFY_AGENT_DRYRUN=<file>`: instead of sending, append one JSON line to that file:
`{"url":"...","title":"...","priority":n,"tags":"...","body":"...","auth":true|false}` (auth = whether
a token would be sent; never the token). Skips keep writing nothing. The idle gate and de-dup still
apply (tests set `NTFY_AGENT_IDLE_SECONDS` and use a fresh `TMP`/`TMPDIR`).

## Tests

`tests/run.ps1` and `tests/run.sh` must cover, with exit code ≠ 0 on any failure:
every mapping row (including each skip case), unknown agent, missing topic, idle gate
(idle below/above threshold, `idle_seconds: 0`), de-dup (second identical event skipped, other kind
sent), manual mode with and without text, text truncation to 200, Windows and POSIX paths for the
project name, `token: "file:..."`, `agents` filter, and that stdout stays empty in every case.

## Phase 2 (later, not now)

Reply from the phone: on `stop`, Cursor/Grok Build accepts `{"followup_message": "..."}` (bounded by
`loop_limit`) and submits it as the next user message. The hook would wait a few minutes on a reply
topic (read-only for the bot), give up as soon as the user touches the computer, and return the
reply. Claude Code `Stop` accepts `{"decision":"block","reason":"..."}` with the same effect.
