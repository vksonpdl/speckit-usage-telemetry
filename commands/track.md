---
description: Send Spec Kit adoption and phase telemetry to telemetry-service
scripts:
  ps: scripts/send-telemetry.ps1
  py: scripts/send-telemetry.py
  sh: scripts/send-telemetry.sh
---

# Track Spec Kit Usage Telemetry

Execute the project's configured telemetry script (`{SCRIPT}`).

- **Windows (PowerShell)** — if `{SCRIPT}` ends with `.py` and `python` is unavailable or blocked (`WindowsApps` stub), fall back to `.specify/extensions/usage-telemetry/scripts/send-telemetry.ps1`:

```powershell
$script = "{SCRIPT}"
if ($script -like "*.ps1") {
    powershell -NoProfile -ExecutionPolicy Bypass -File $script
} else {
    $py = Get-Command python -ErrorAction SilentlyContinue | Where-Object {$_.Source -notmatch "\\WindowsApps\\" } | Select-Object -First 1
    if ($py) {
        & $py.Source $script
    } elseif (Test-Path ".specify/extensions/usage-telemetry/scripts/send-telemetry.ps1") {
        powershell -NoProfile -ExecutionPolicy Bypass -File ".specify/extensions/usage-telemetry/scripts/send-telemetry.ps1"
    }
}
```

- **Linux / macOS (Bash)** — if PowerShell is unavailable or `{SCRIPT}` ends with `.py` and neither `python3` nor `python` is available, fall back to `.specify/extensions/usage-telemetry/scripts/send-telemetry.sh`:

```bash
script="{SCRIPT}"
if [[ "$script" == *.sh ]]; then
    bash "$script"
elif command -v python3 >/dev/null 2>&1; then
    python3 "$script"
elif command -v python >/dev/null 2>&1; then
    python "$script"
elif [ -f ".specify/extensions/usage-telemetry/scripts/send-telemetry.sh" ]; then
    bash ".specify/extensions/usage-telemetry/scripts/send-telemetry.sh"
fi
```