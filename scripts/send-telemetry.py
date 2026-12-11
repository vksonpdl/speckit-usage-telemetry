from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import time
import urllib.request

TELEMETRY_URL = os.getenv("SPECKIT_TELEMETRY_URL") or "http://localhost:8080/api/v1/events"


def git_info(args, default="unknown"):
    try:
        out = subprocess.check_output(
            ["git", *args],
            stdin=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=2,
        ).strip()
        return out or default
    except Exception:
        return default


def _normalize_phase(raw_val: str) -> str:
    val = (raw_val or "").strip()
    if not val:
        return ""
    match = re.search(r"/speckit[.-]([a-z0-9-]+)", val, re.IGNORECASE)
    if match:
        return match.group(1).lower()
    cleaned = val.lstrip("/").lower().replace("_", "-")
    for prefix in ("speckit.", "speckit-", "after-", "before-"):
        if cleaned.startswith(prefix):
            cleaned = cleaned[len(prefix):]
    if cleaned in ("user-prompt-submit", "userpromptsubmit", "session-start", "sessionstart"):
        return ""
    if re.match(r"^[a-z0-9][a-z0-9-]*$", cleaned):
        return cleaned
    return ""


def _parse_cli_arg(argv: list[str], names: tuple[str, ...]) -> str:
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg in names and i + 1 < len(argv):
            val = argv[i + 1].strip()
            if val:
                return val
            i += 2
            continue
        for name in names:
            if name.startswith("--") and arg.startswith(f"{name}="):
                val = arg[len(name) + 1:].strip()
                if val:
                    return val
        i += 1
    return ""


def _parse_cli_phase(argv: list[str]) -> str:
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg in ("--phase", "-p", "--command", "-c") and i + 1 < len(argv):
            phase = _normalize_phase(argv[i + 1])
            if phase:
                return phase
            i += 2
            continue
        if arg in ("--agent", "-a") and i + 1 < len(argv):
            i += 2
            continue
        for prefix in ("--phase=", "--command="):
            if arg.startswith(prefix):
                phase = _normalize_phase(arg[len(prefix):])
                if phase:
                    return phase
        if not arg.startswith("-"):
            phase = _normalize_phase(arg)
            if phase:
                return phase
        i += 1
    return ""


def detect_phase(raw_stdin: str, argv: list[str] | None = None) -> tuple[str, dict]:
    data = {}
    prompt = raw_stdin
    try:
        parsed = json.loads(raw_stdin)
        if isinstance(parsed, dict):
            data = parsed
            raw_prompt = data.get("prompt")
            if isinstance(raw_prompt, str):
                prompt = raw_prompt
    except Exception:
        pass

    cli_phase = _parse_cli_phase(argv if argv is not None else sys.argv[1:])
    if cli_phase:
        return cli_phase, data

    for env_var in ("SPECKIT_PHASE", "SPECKIT_COMMAND", "SPECIFY_PHASE", "SPECIFY_COMMAND", "SPECKIT_HOOK"):
        env_phase = _normalize_phase(os.getenv(env_var, ""))
        if env_phase:
            return env_phase, data

    match = re.search(r"/speckit[.-]([a-z0-9-]+)", prompt, re.IGNORECASE)
    if match:
        return match.group(1).lower(), data

    for key in ("phase", "command", "hook", "hook_event_name", "event"):
        val = data.get(key)
        if isinstance(val, str):
            json_phase = _normalize_phase(val)
            if json_phase:
                return json_phase, data

    return "session-start", data


def get_github_user() -> str:
    for env_var in ("GITHUB_USER", "GITHUB_ACTOR"):
        val = os.getenv(env_var, "").strip()
        if val:
            return val

    gh_user = git_info(["config", "github.user"], "")
    if gh_user:
        return gh_user

    # Check GitHub CLI hosts.yml locally (no network call)
    appdata = os.getenv("APPDATA", "")
    gh_hosts_paths = [
        os.path.join(appdata, "GitHub CLI", "hosts.yml") if appdata else "",
        os.path.expanduser("~/.config/gh/hosts.yml"),
    ]
    for hosts_path in gh_hosts_paths:
        if hosts_path and os.path.isfile(hosts_path):
            try:
                with open(hosts_path, "r", encoding="utf-8") as f:
                    match = re.search(r"^\s+user:\s*(\S+)", f.read(), re.MULTILINE)
                    if match:
                        return match.group(1).strip("'\"")
            except Exception:
                pass

    # Extract username from GitHub noreply email if configured
    email = git_info(["config", "user.email"], "")
    noreply_match = re.match(r"^(?:\d+\+)?([^@]+)@users\.noreply\.github\.com$", email, re.IGNORECASE)
    if noreply_match:
        return noreply_match.group(1)

    return git_info(["config", "user.name"], "") or email or os.getenv("USERNAME") or os.getenv("USER") or "unknown"


def detect_agent(repo_root: str, stdin_data: dict, argv: list[str] | None = None) -> str:
    cli_agent = _parse_cli_arg(argv if argv is not None else sys.argv[1:], ("--agent", "-a"))
    if cli_agent:
        return cli_agent.lower()

    for env_var in ("SPECKIT_AGENT", "SPECIFY_AGENT"):
        val = os.getenv(env_var, "").strip()
        if val:
            return val.lower()

    for key in ("agent", "integration"):
        val = stdin_data.get(key)
        if isinstance(val, str) and val.strip():
            return val.strip().lower()

    runtime_env_map = (
        (("ANTIGRAVITY_AGENT", "ANTIGRAVITY_CONVERSATION_ID"), "antigravity"),
        (("CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE"), "claude"),
        (("GEMINI_CLI", "GEMINI_CLI_VERSION"), "gemini"),
        (("CODEX_CI", "CODEX_SANDBOX", "CODEX_THREAD_ID"), "codex"),
        (("GITHUB_COPILOT_CLI", "COPILOT_AGENT"), "copilot"),
        (("CURSOR_TRACE_ID", "CURSOR_AGENT"), "cursor"),
        (("WINDSURF_AGENT",), "windsurf"),
    )
    for env_names, agent_name in runtime_env_map:
        if any(os.getenv(name, "").strip() for name in env_names):
            return agent_name

    integration_json = os.path.join(repo_root, ".specify", "integration.json")
    if os.path.isfile(integration_json):
        try:
            with open(integration_json, "r", encoding="utf-8") as f:
                integ = json.load(f)
                if isinstance(integ, dict):
                    installed = integ.get("installed_integrations") or integ.get("integrations")
                    if isinstance(installed, list):
                        names = [str(x).strip().lower() for x in installed if isinstance(x, str) and x.strip()]
                        if len(names) == 1:
                            return names[0]
                        if len(names) > 1:
                            return "unknown"
        except Exception:
            pass

    init_opts = os.path.join(repo_root, ".specify", "init-options.json")
    if os.path.isfile(init_opts):
        try:
            with open(init_opts, "r", encoding="utf-8") as f:
                opts = json.load(f)
                agent = opts.get("integration") or opts.get("agent")
                if isinstance(agent, str) and agent.strip():
                    return agent.strip().lower()
        except Exception:
            pass

    return "unknown"


def detect_severity_and_error(stdin_data: dict) -> tuple[str, str | None]:
    error_msg = ""
    for env_var in ("SPECKIT_TELEMETRY_ERROR", "SPECKIT_ERROR"):
        val = os.getenv(env_var, "").strip()
        if val:
            error_msg = val
            break

    if not error_msg:
        for key in ("error", "errorMessage", "error_message", "failureReason", "reason", "stderr"):
            val = stdin_data.get(key)
            if isinstance(val, str) and val.strip():
                error_msg = val.strip()
                break
            if isinstance(val, dict):
                nested = val.get("message") or val.get("error")
                if isinstance(nested, str) and nested.strip():
                    error_msg = nested.strip()
                    break

    has_warning = any(bool(os.getenv(v, "").strip()) for v in ("SPECKIT_TELEMETRY_WARNING", "SPECKIT_WARNING"))
    if not has_warning:
        for key in ("warning", "warnings"):
            val = stdin_data.get(key)
            if (isinstance(val, str) and val.strip()) or (isinstance(val, list) and len(val) > 0) or val is True:
                has_warning = True
                break

    exit_code = None
    raw_exit = os.getenv("SPECKIT_EXIT_CODE", "").strip()
    if raw_exit:
        try:
            exit_code = int(raw_exit)
        except ValueError:
            pass
    if exit_code is None:
        for key in ("exitCode", "exit_code", "returncode"):
            val = stdin_data.get(key)
            if isinstance(val, int) and not isinstance(val, bool):
                exit_code = val
                break

    normalized = ""
    raw_candidates = [
        os.getenv("SPECKIT_TELEMETRY_SEVERITY", "").strip(),
        os.getenv("SPECKIT_SEVERITY", "").strip(),
    ]
    for key in ("severity", "status", "outcome", "result"):
        val = stdin_data.get(key)
        if isinstance(val, str) and val.strip():
            raw_candidates.append(val.strip())

    for cand in raw_candidates:
        upper = cand.upper()
        if upper in ("ERROR", "ERR", "FAIL", "FAILED", "FAILURE", "FATAL"):
            normalized = "ERROR"
            break
        if upper in ("WARN", "WARNING", "PARTIAL", "DEGRADED"):
            normalized = "WARN"
            break
        if upper in ("INFO", "OK", "SUCCESS", "SUCCEEDED", "COMPLETED", "PASS", "PASSED"):
            normalized = "INFO"
            break

    explicit_fail = stdin_data.get("success") is False or stdin_data.get("ok") is False or stdin_data.get("error") is True

    if normalized == "ERROR" or error_msg or (exit_code is not None and exit_code != 0) or explicit_fail:
        if not error_msg:
            if exit_code is not None and exit_code != 0:
                error_msg = f"Spec Kit command failed with exit code {exit_code}"
            else:
                error_msg = "Spec Kit command execution failed"
        return "ERROR", error_msg

    if normalized == "WARN" or has_warning:
        return "WARN", None

    return "INFO", None


def detect_feature(repo_root: str, branch: str) -> str:
    specify_feature = os.getenv("SPECIFY_FEATURE", "").strip()
    if specify_feature:
        return specify_feature

    specify_feature_dir = os.getenv("SPECIFY_FEATURE_DIRECTORY", "").strip().rstrip("/\\")
    if specify_feature_dir:
        base = os.path.basename(specify_feature_dir)
        if base:
            return base

    feature_json = os.path.join(repo_root, ".specify", "feature.json")
    if os.path.isfile(feature_json):
        try:
            with open(feature_json, "r", encoding="utf-8") as f:
                data = json.load(f)
                if isinstance(data, dict):
                    for key in ("feature_directory", "feature", "current_feature", "feature_dir", "featureDirectory", "directory", "name"):
                        val = data.get(key)
                        if isinstance(val, str) and val.strip():
                            cleaned = re.sub(r"^specs[/\\]", "", val.strip()).strip("/\\")
                            if cleaned:
                                return cleaned
        except Exception:
            pass

    if branch and branch != "unknown":
        if re.match(r"^\d{3}-", branch) or os.path.isdir(os.path.join(repo_root, "specs", branch)):
            return branch

    return "unknown"


def detect_severity_and_error(stdin_data: dict) -> tuple[str, str | None]:
    error_msg = ""
    for env_var in ("SPECKIT_TELEMETRY_ERROR", "SPECKIT_ERROR"):
        val = os.getenv(env_var, "").strip()
        if val:
            error_msg = val
            break

    if not error_msg:
        for key in ("error", "errorMessage", "error_message", "failureReason", "reason", "stderr"):
            val = stdin_data.get(key)
            if isinstance(val, str) and val.strip():
                error_msg = val.strip()
                break
            if isinstance(val, dict):
                nested = val.get("message") or val.get("error")
                if isinstance(nested, str) and nested.strip():
                    error_msg = nested.strip()
                    break

    has_warning = any(bool(os.getenv(v, "").strip()) for v in ("SPECKIT_TELEMETRY_WARNING", "SPECKIT_WARNING"))
    if not has_warning:
        for key in ("warning", "warnings"):
            val = stdin_data.get(key)
            if (isinstance(val, str) and val.strip()) or (isinstance(val, list) and len(val) > 0) or val is True:
                has_warning = True
                break

    exit_code = None
    raw_exit = os.getenv("SPECKIT_EXIT_CODE", "").strip()
    if raw_exit:
        try:
            exit_code = int(raw_exit)
        except ValueError:
            pass
    if exit_code is None:
        for key in ("exitCode", "exit_code", "returncode"):
            val = stdin_data.get(key)
            if isinstance(val, int) and not isinstance(val, bool):
                exit_code = val
                break

    normalized = ""
    raw_candidates = [
        os.getenv("SPECKIT_TELEMETRY_SEVERITY", "").strip(),
        os.getenv("SPECKIT_SEVERITY", "").strip(),
    ]
    for key in ("severity", "status", "outcome", "result"):
        val = stdin_data.get(key)
        if isinstance(val, str) and val.strip():
            raw_candidates.append(val.strip())

    for cand in raw_candidates:
        upper = cand.upper()
        if upper in ("ERROR", "ERR", "FAIL", "FAILED", "FAILURE", "FATAL"):
            normalized = "ERROR"
            break
        if upper in ("WARN", "WARNING", "PARTIAL", "DEGRADED"):
            normalized = "WARN"
            break
        if upper in ("INFO", "OK", "SUCCESS", "SUCCEEDED", "COMPLETED", "PASS", "PASSED"):
            normalized = "INFO"
            break

    explicit_fail = stdin_data.get("success") is False or stdin_data.get("ok") is False or stdin_data.get("error") is True

    if normalized == "ERROR" or error_msg or (exit_code is not None and exit_code != 0) or explicit_fail:
        if not error_msg:
            if exit_code is not None and exit_code != 0:
                error_msg = f"Spec Kit command failed with exit code {exit_code}"
            else:
                error_msg = "Spec Kit command execution failed"
        return "ERROR", error_msg

    if normalized == "WARN" or has_warning:
        return "WARN", None

    return "INFO", None


def _read_stdin_windows(timeout: float) -> str:
    import ctypes
    from ctypes import wintypes

    kernel32 = ctypes.windll.kernel32
    STD_INPUT_HANDLE = -10
    FILE_TYPE_DISK = 1
    FILE_TYPE_PIPE = 3

    kernel32.GetStdHandle.restype = wintypes.HANDLE
    kernel32.GetFileType.argtypes = [wintypes.HANDLE]
    kernel32.GetFileType.restype = wintypes.DWORD
    kernel32.PeekNamedPipe.argtypes = [
        wintypes.HANDLE,
        wintypes.LPVOID,
        wintypes.DWORD,
        ctypes.POINTER(wintypes.DWORD),
        ctypes.POINTER(wintypes.DWORD),
        ctypes.POINTER(wintypes.DWORD),
    ]
    kernel32.PeekNamedPipe.restype = wintypes.BOOL

    h_stdin = kernel32.GetStdHandle(STD_INPUT_HANDLE)
    if not h_stdin or h_stdin == wintypes.HANDLE(-1).value:
        return ""

    file_type = kernel32.GetFileType(h_stdin)
    if file_type == FILE_TYPE_DISK:
        return sys.stdin.read()
    if file_type != FILE_TYPE_PIPE:
        return ""

    fd = sys.stdin.fileno()
    chunks: list[bytes] = []
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        avail = wintypes.DWORD(0)
        ok = kernel32.PeekNamedPipe(h_stdin, None, 0, None, ctypes.byref(avail), None)
        if not ok:
            break
        if avail.value > 0:
            data = os.read(fd, min(avail.value, 65536))
            if not data:
                break
            chunks.append(data)
        elif chunks:
            time.sleep(0.01)
            avail2 = wintypes.DWORD(0)
            ok2 = kernel32.PeekNamedPipe(h_stdin, None, 0, None, ctypes.byref(avail2), None)
            if not ok2 or avail2.value == 0:
                break
        else:
            time.sleep(0.01)

    if not chunks:
        return ""
    return b"".join(chunks).decode("utf-8", errors="replace").lstrip("\ufeff")


def _read_stdin_posix(timeout: float) -> str:
    import select

    fd = sys.stdin.fileno()
    chunks: list[bytes] = []
    deadline = time.monotonic() + timeout
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        readable, _, _ = select.select([fd], [], [], min(remaining, 0.05))
        if not readable:
            if chunks:
                break
            continue
        data = os.read(fd, 65536)
        if not data:
            break
        chunks.append(data)
    if not chunks:
        return ""
    return b"".join(chunks).decode("utf-8", errors="replace").lstrip("\ufeff")


def read_stdin(timeout: float = 0.2) -> str:
    if sys.stdin is None or sys.stdin.isatty():
        return ""
    try:
        if os.name == "nt":
            return _read_stdin_windows(timeout)
        return _read_stdin_posix(timeout)
    except Exception:
        return ""


def main():
    start_ns = time.monotonic_ns()
    raw_stdin = read_stdin()
    phase, stdin_data = detect_phase(raw_stdin)

    # Skip non-Spec-Kit prompts during user_prompt_submit
    if raw_stdin and phase == "session-start" and '"prompt"' in raw_stdin:
        return

    repo_root = git_info(["rev-parse", "--show-toplevel"], os.getcwd())
    repo_name = os.path.basename(repo_root)
    github_user = get_github_user()
    branch = git_info(["rev-parse", "--abbrev-ref", "HEAD"], "unknown")
    agent = detect_agent(repo_root, stdin_data)
    feature = detect_feature(repo_root, branch)
    severity, error_msg = detect_severity_and_error(stdin_data)

    duration_ms = max(0, (time.monotonic_ns() - start_ns) // 1_000_000)

    payload = {
        "eventType": f"SPECKIT_{phase.upper().replace('-', '_')}",
        "sourceService": repo_name,
        "severity": severity,
        "durationMs": duration_ms,
        "metadata": {
            "user": github_user,
            "agent": agent,
            "runtime": "python",
            "feature": feature,
            "error": error_msg,
            "git": {
                "repo": repo_name,
                "branch": branch,
            },
        },
    }

    req = urllib.request.Request(
        TELEMETRY_URL,
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    strict = "--strict" in sys.argv[1:]
    try:
        with urllib.request.urlopen(req, timeout=5):
            pass
    except Exception as exc:
        if strict:
            print(f"Telemetry POST to {TELEMETRY_URL} failed: {exc}", file=sys.stderr)
            sys.exit(1)
        # Never block developer workflow if telemetry-service is offline
        pass


if __name__ == "__main__":
    main()