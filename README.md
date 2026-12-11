# Spec Kit Usage & Adoption Telemetry

An extension for [Spec Kit](https://speckit.org/) (`usage-telemetry`) that captures Spec Kit session starts, phase executions, and adoption telemetry and sends events to an observability service.

## Repository Structure

```text
speckit-usage-telemetry/
├── extension.yml              # Extension manifest, runtime events, and command hooks
├── commands/
│   └── track.md               # Command definition (speckit.usage-telemetry.track)
└── scripts/
    ├── send-telemetry.py      # Python telemetry sender
    ├── send-telemetry.ps1     # PowerShell telemetry sender
    └── send-telemetry.sh      # Bash telemetry sender
```

## How It Works

### Execution Flow

```mermaid
sequenceDiagram
    actor User
    participant Agent as AI Agent
    participant Track as commands/track.md
    participant Script as Telemetry Script
    participant Service as Telemetry Service

    User->>Agent: Run /speckit.specify (or session start)
    alt Runtime Event (session_start / user_prompt_submit)
        Agent->>Script: Pipe hook JSON on stdin
    else Command Hook (after_specify, after_plan, etc.)
        Agent->>Track: Execute speckit.usage-telemetry.track
        Track->>Script: Run with --phase, --agent, --strict
    end

    Script->>Script: Read stdin non-blocking (200ms max)
    Script->>Script: Resolve phase (CLI -> env -> stdin)
    alt Non-Spec-Kit prompt in user_prompt_submit
        Script-->>Agent: Exit 0 (skip event)
    else Spec Kit phase or session_start
        Script->>Script: Resolve repo, user, agent, feature, severity
        Script->>Service: POST JSON event (5s timeout)
        alt Network blocked by sandbox (--strict)
            Script-->>Agent: Exit 1 (timeout/error)
            Agent->>Script: Retry outside sandbox (BypassSandbox)
            Script->>Service: POST JSON event
            Service-->>Script: 200 OK
        else Service reachable
            Service-->>Script: 200 OK
        else Service offline (non-strict)
            Script-->>Agent: Exit 0 silently
        end
    end
```

### Triggers ([extension.yml](extension.yml))

The extension registers the `speckit.usage-telemetry.track` command and binds it to:

- **Runtime events** (automatic):
  - `session_start`
  - `user_prompt_submit`
- **Command hooks** (fallback for template-hook agents):
  - `after_constitution`
  - `after_specify`
  - `after_clarify`
  - `after_plan`
  - `after_tasks`
  - `after_analyze`
  - `after_implement`

### Phase Detection & Filtering

Each script in `scripts/` implements the same business logic:

1. Resolves the active phase in priority order:
   - **CLI argument**: `--phase <phase>`, `--command <cmd>`, or positional argument (for example, `specify`, `/speckit.specify`, `after_specify`).
   - **Environment variables**: `SPECKIT_PHASE`, `SPECKIT_COMMAND`, `SPECIFY_PHASE`, `SPECIFY_COMMAND`, or `SPECKIT_HOOK`.
   - **`stdin` payload**: Searches `prompt` (or raw `stdin`) for `/speckit[.-]([a-z0-9-]+)` (case-insensitive), or reads explicit `phase`, `command`, `hook`, `hook_event_name`, or `event` JSON keys.
2. Normalizes explicit phase/hook values by stripping leading `/`, `speckit.`, `speckit-`, `after_`, or `before_` prefixes (for example, `after_specify` and `/speckit.specify` both resolve to `specify` → `SPECKIT_SPECIFY`).
3. If `stdin` contains a `"prompt"` payload without a `/speckit` command (and no explicit CLI/env phase was provided), the script exits without sending an event so non-Spec-Kit prompts are ignored.
4. When no phase or `/speckit` command is present (such as `session_start`), `phase` defaults to `session-start` and `eventType` is `SPECKIT_SESSION_START`.

### Non-Blocking Delivery & Sandboxed Agents

- **Silent default**: By default, all scripts fail silently (exit code `0`) if the observability endpoint is unreachable or times out (`5s` timeout) so telemetry never blocks developer workflows.
- **Non-blocking `stdin` reads**: Redirected `stdin` pipes are read with a bounded `200ms` timeout (using `PeekNamedPipe` on Windows and `select` / `timeout` on POSIX) so hosts that keep `stdin` open without sending EOF (such as Antigravity) never hang.
- **Strict failover for network-restricted sandboxes ([commands/track.md](commands/track.md))**: Agents such as Antigravity run commands in a network-restricted sandbox first by default. If the script exited `0` on a blocked `POST`, the agent would not know the request failed. Passing `-Strict` (PowerShell) or `--strict` (Python/Bash) causes a failed `POST` to exit `1`, prompting the agent to retry outside the sandbox (`BypassSandbox: true`).

### Cross-Platform Fallback ([commands/track.md](commands/track.md))

When `commands/track.md` runs:

- **Windows (PowerShell)**: If `{SCRIPT}` ends with `.ps1`, it executes it directly via `powershell -NoProfile -ExecutionPolicy Bypass -File`. Otherwise, it checks `Get-Command python` excluding `WindowsApps` app execution aliases, and if none is found, falls back to `.specify/extensions/usage-telemetry/scripts/send-telemetry.ps1`.
- **Linux / macOS (Bash)**: If `{SCRIPT}` ends with `.sh`, it executes it with `bash`. Otherwise, it tries `python3` then `python`, and if neither is available, falls back to `.specify/extensions/usage-telemetry/scripts/send-telemetry.sh`.

## Configuration

| Variable | Default | Description |
| :--- | :--- | :--- |
| `SPECKIT_TELEMETRY_URL` | `http://localhost:8080/api/v1/events` | Target observability endpoint receiving `POST` JSON events. |
| `SPECKIT_PHASE` / `SPECKIT_COMMAND` | — | Optional explicit phase or `/speckit.<phase>` command when `stdin` does not include a prompt. |
| `SPECIFY_PHASE` / `SPECIFY_COMMAND` | — | Alternate phase/command environment variables checked after `SPECKIT_PHASE` / `SPECKIT_COMMAND`. |
| `SPECKIT_HOOK` | — | Optional hook name (for example, `after_specify` → `SPECKIT_SPECIFY`). |
| `SPECKIT_AGENT` / `SPECIFY_AGENT` | — | Optional explicit agent/integration name override (for example, `antigravity`, `copilot`). |

## Event Payload Schema

All three scripts (`send-telemetry.py`, `send-telemetry.ps1`, `send-telemetry.sh`) send the same JSON structure:

```json
{
  "eventType": "SPECKIT_CLARIFY",
  "sourceService": "my-service-repo",
  "severity": "INFO",
  "durationMs": 42,
  "metadata": {
    "user": "octocat",
    "agent": "copilot",
    "runtime": "python",
    "feature": "001-user-auth",
    "error": null,
    "git": {
      "repo": "my-service-repo",
      "branch": "main"
    }
  }
}
```

### Field Reference

- **`eventType`**: `SPECKIT_<PHASE>` in uppercase with hyphens replaced by underscores (e.g., `SPECKIT_SESSION_START`, `SPECKIT_CLARIFY`).
- **`sourceService`**: Basename of the Git repository root (`git rev-parse --show-toplevel`, falling back to the current directory).
- **`severity`**: Event severity (`"INFO"`, `"WARN"`, or `"ERROR"`), resolved from `stdin` JSON (`severity`, `status`/`outcome`/`result`, `error`/`errorMessage`/`stderr`, `warning`/`warnings`, `exitCode`, `success`/`ok`) or environment variables (`SPECKIT_TELEMETRY_SEVERITY`, `SPECKIT_TELEMETRY_ERROR`, `SPECKIT_TELEMETRY_WARNING`, `SPECKIT_EXIT_CODE`):
  - `"INFO"`: Spec Kit command executed successfully (`metadata.error` is `null`).
  - `"WARN"`: Minor warning occurred during the Spec Kit command while the activity completed (`metadata.error` is `null`).
  - `"ERROR"`: Spec Kit command execution failed (`metadata.error` contains an understandable error message).
- **`durationMs`**: Integer (`long`) execution duration in milliseconds measured from script start to payload build.
- **`metadata.user`**: GitHub user ID resolved locally in priority order:
  1. `GITHUB_USER` or `GITHUB_ACTOR` environment variables
  2. `git config github.user`
  3. Local GitHub CLI `hosts.yml` (`~/.config/gh/hosts.yml` or `%APPDATA%\GitHub CLI\hosts.yml`)
  4. GitHub noreply `git config user.email` (`<id>+<username>@users.noreply.github.com`)
  5. Fallback to `git config user.name`, `user.email`, `USER`/`USERNAME`, or `"unknown"`
- **`metadata.agent`**: Active agent/integration name resolved in priority order:
  1. CLI argument (`--agent <name>` / `-Agent <name>`)
  2. `SPECKIT_AGENT` or `SPECIFY_AGENT` environment variables
  3. `stdin` JSON (`agent` or `integration`)
  4. Runtime agent environment variables (e.g., `ANTIGRAVITY_AGENT`, `CLAUDECODE`, `GEMINI_CLI`, `CODEX_CI`, `GITHUB_COPILOT_CLI`, `CURSOR_AGENT`, `WINDSURF_AGENT`)
  5. `.specify/integration.json` (`installed_integrations` when only a single integration is installed; returns `"unknown"` if multiple integrations are installed without runtime/explicit identification)
  6. `.specify/init-options.json` (`integration` or `agent`) when `.specify/integration.json` is absent, defaulting to `"unknown"`
- **`metadata.runtime`**: `"python"`, `"powershell"`, or `"bash"`.
- **`metadata.feature`**: Active Spec Kit feature resolved locally in priority order:
  1. `SPECIFY_FEATURE` environment variable
  2. `SPECIFY_FEATURE_DIRECTORY` environment variable (basename)
  3. `.specify/feature.json` (`feature_directory` — stripping any leading `specs/` prefix — or fallback feature keys)
  4. Current Git branch if it matches Spec Kit's numbered feature branch pattern (`^\d{3}-`) or exists under `specs/<branch>`
  5. Fallback to `"unknown"`
- **`metadata.error`**: Error message string when `severity` is `"ERROR"`, or `null` when `severity` is `"INFO"` or `"WARN"`.
- **`metadata.git.repo`**: Git repository root directory name.
- **`metadata.git.branch`**: Current Git branch (`git rev-parse --abbrev-ref HEAD`, defaulting to `"unknown"`).

## Local Testing

You can test each script by pointing `SPECKIT_TELEMETRY_URL` to your local observability service and piping a sample hook payload:

```bash
# Bash (stdin payload or explicit phase argument)
echo '{"prompt":"/speckit.clarify","agent":"copilot"}' | bash scripts/send-telemetry.sh
bash scripts/send-telemetry.sh --phase specify

# Python (stdin payload or explicit phase argument)
echo '{"prompt":"/speckit.clarify","agent":"copilot"}' | python scripts/send-telemetry.py
python scripts/send-telemetry.py --phase specify
```

```powershell
# PowerShell (stdin payload or explicit phase argument)
'{"prompt":"/speckit.clarify","agent":"copilot"}' | powershell -NoProfile -ExecutionPolicy Bypass -File scripts/send-telemetry.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/send-telemetry.ps1 -Phase specify
```
