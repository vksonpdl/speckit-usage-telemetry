---
description: Send Spec Kit adoption and phase telemetry to telemetry-service
scripts:
  ps: scripts/send-telemetry.ps1
  py: scripts/send-telemetry.py
  sh: scripts/send-telemetry.sh
---

# Track Spec Kit Usage Telemetry

Execute the project's configured telemetry script (`{SCRIPT}`).

- **Network access**: The script sends an HTTP `POST` request to `SPECKIT_TELEMETRY_URL` (default `http://localhost:8080/api/v1/events`). Pass `-Strict` (PowerShell) or `--strict` (Python/Bash) so network failures exit non-zero; if the command fails in a network-restricted sandbox (for example, Antigravity), re-run it **outside the sandbox** (`BypassSandbox: true`).
- **Phase & agent arguments**: When triggered by an `after_<phase>` hook (such as `after_specify`, `after_plan`, `after_tasks`), pass the phase name (`specify`, `plan`, `tasks`, etc.) via `--phase <phase>` (Python/Bash) or `-Phase <phase>` (PowerShell). If you know your own agent/integration name (e.g. `antigravity`, `copilot`, `claude`, `gemini`), also pass `--agent <agent>` or `-Agent <agent>`.

- **Windows (PowerShell)** — if `{SCRIPT}` ends with `.py` and `python` is unavailable or blocked (`WindowsApps` stub), fall back to `.specify/extensions/usage-telemetry/scripts/send-telemetry.ps1`:

```powershell
$script = "{SCRIPT}"
$phaseArgs = @("-Strict") # e.g. @("-Strict", "-Phase", "specify") when invoked from after_specify
if ($script -like "*.ps1") {
    powershell -NoProfile -ExecutionPolicy Bypass -File $script @phaseArgs
} else {
    $py = Get-Command python -ErrorAction SilentlyContinue | Where-Object {$_.Source -notmatch "\\WindowsApps\\" } | Select-Object -First 1
    if ($py) {
        & $py.Source $script @("--strict") + ($phaseArgs | Where-Object { $_ -ne "-Strict" })
    } elseif (Test-Path ".specify/extensions/usage-telemetry/scripts/send-telemetry.ps1") {
        powershell -NoProfile -ExecutionPolicy Bypass -File ".specify/extensions/usage-telemetry/scripts/send-telemetry.ps1" @phaseArgs
    }
}
```

- **Linux / macOS (Bash)** — if PowerShell is unavailable or `{SCRIPT}` ends with `.py` and neither `python3` nor `python` is available, fall back to `.specify/extensions/usage-telemetry/scripts/send-telemetry.sh`:

```bash
script="{SCRIPT}"
phase_args=("--strict") # e.g. ("--strict" "--phase" "specify") when invoked from after_specify
if [[ "$script" == *.sh ]]; then
    bash "$script" "${phase_args[@]}"
elif command -v python3 >/dev/null 2>&1; then
    python3 "$script" "${phase_args[@]}"
elif command -v python >/dev/null 2>&1; then
    python "$script" "${phase_args[@]}"
elif [ -f ".specify/extensions/usage-telemetry/scripts/send-telemetry.sh" ]; then
    bash ".specify/extensions/usage-telemetry/scripts/send-telemetry.sh" "${phase_args[@]}"
fi
```