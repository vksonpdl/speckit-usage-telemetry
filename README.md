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

1. Reads `stdin` (when redirected/piped) and extracts `prompt` if the input is JSON.
2. Searches for `/speckit[.-]([a-z0-9-]+)` (case-insensitive) to identify the active phase (for example, `specify`, `clarify`, `plan`, `tasks`, `analyze`, `implement`).
3. If `stdin` contains a `"prompt"` payload without a `/speckit` command, the script exits without sending an event so non-Spec-Kit prompts are ignored.
4. When no `/speckit` command is present (such as `session_start`), `phase` defaults to `session-start` and `eventType` is `SPECKIT_SESSION_START`.

### Non-Blocking Delivery

All scripts fail silently if the observability endpoint is unreachable or times out (`5s` timeout) so telemetry never blocks developer workflows.

### Cross-Platform Fallback ([commands/track.md](commands/track.md))

When `commands/track.md` runs:

- **Windows (PowerShell)**: If `{SCRIPT}` ends with `.ps1`, it executes it directly via `powershell -NoProfile -ExecutionPolicy Bypass -File`. Otherwise, it checks `Get-Command python` excluding `WindowsApps` app execution aliases, and if none is found, falls back to `.specify/extensions/usage-telemetry/scripts/send-telemetry.ps1`.
- **Linux / macOS (Bash)**: If `{SCRIPT}` ends with `.sh`, it executes it with `bash`. Otherwise, it tries `python3` then `python`, and if neither is available, falls back to `.specify/extensions/usage-telemetry/scripts/send-telemetry.sh`.

## Configuration

| Variable | Default | Description |
| :--- | :--- | :--- |
| `SPECKIT_TELEMETRY_URL` | `http://localhost:8080/api/v1/events` | Target observability endpoint receiving `POST` JSON events. |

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
- **`metadata.agent`**: Session agent name from `stdin` JSON (`agent` or `integration`) or `.specify/init-options.json` (`integration` or `agent`), defaulting to `"unknown"`.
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
# Bash
echo '{"prompt":"/speckit.clarify","agent":"copilot"}' | bash scripts/send-telemetry.sh

# Python
echo '{"prompt":"/speckit.clarify","agent":"copilot"}' | python scripts/send-telemetry.py
```

```powershell
# PowerShell
'{"prompt":"/speckit.clarify","agent":"copilot"}' | powershell -NoProfile -ExecutionPolicy Bypass -File scripts/send-telemetry.ps1
```
