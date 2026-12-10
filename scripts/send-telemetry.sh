#!/usr/bin/env bash
set -u

now_ms() {
    local t
    t=$(date +%s%3N 2>/dev/null || true)
    if [[ "$t" =~ ^[0-9]+$ ]]; then
        printf '%s' "$t"
    else
        printf '%s' "$(( $(date +%s) * 1000 ))"
    fi
}

start_ms=$(now_ms)
TELEMETRY_URL="${SPECKIT_TELEMETRY_URL:-http://localhost:8080/api/v1/events}"

git_info() {
    local default_val="${1:-unknown}"
    shift
    local out
    out=$(git "$@" 2>/dev/null || true)
    out="${out#"${out%%[![:space:]]*}"}"
    out="${out%"${out##*[![:space:]]}"}"
    if [ -n "$out" ]; then
        printf '%s' "$out"
    else
        printf '%s' "$default_val"
    fi
}

json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\t'/\\t}"
    printf '%s' "$s"
}

json_get_str() {
    local json="$1"
    local key="$2"
    if command -v jq >/dev/null 2>&1; then
        printf '%s' "$json" | jq -r --arg k "$key" '.[$k] // empty' 2>/dev/null || true
        return
    fi
    # Lightweight fallback when jq is unavailable
    printf '%s' "$json" | sed -nE "s/.*\"${key}\"[[:space:]]*:[[:space:]]*\"([^\"]*)\".*/\1/p" | head -n 1
}

get_github_user() {
    local val=""
    for env_name in GITHUB_USER GITHUB_ACTOR; do
        val="${!env_name:-}"
        if [ -n "${val// /}" ]; then
            printf '%s' "$val"
            return
        fi
    done

    val=$(git_info "" config github.user)
    if [ -n "$val" ]; then
        printf '%s' "$val"
        return
    fi

    # Check GitHub CLI hosts.yml locally (no network call)
    local hosts_paths=("${HOME:-}/.config/gh/hosts.yml")
    if [ -n "${APPDATA:-}" ]; then
        hosts_paths+=("${APPDATA}/GitHub CLI/hosts.yml")
    fi
    local hosts_file
    for hosts_file in "${hosts_paths[@]}"; do
        if [ -n "$hosts_file" ] && [ -f "$hosts_file" ]; then
            val=$(sed -nE "s/^[[:space:]]+user:[[:space:]]*['\"]?([^'\"[:space:]]+)['\"]?.*/\1/p" "$hosts_file" 2>/dev/null | head -n 1 || true)
            if [ -n "$val" ]; then
                printf '%s' "$val"
                return
            fi
        fi
    done

    # Extract username from GitHub noreply email if configured
    local email
    email=$(git_info "" config user.email)
    if [[ "$email" =~ ^([0-9]+\+)?([^@]+)@users\.noreply\.github\.com$ ]]; then
        printf '%s' "${BASH_REMATCH[2]}"
        return
    fi

    val=$(git_info "" config user.name)
    if [ -n "$val" ]; then
        printf '%s' "$val"
        return
    fi
    if [ -n "$email" ]; then
        printf '%s' "$email"
        return
    fi
    if [ -n "${USER:-}" ]; then
        printf '%s' "$USER"
        return
    fi
    if [ -n "${USERNAME:-}" ]; then
        printf '%s' "$USERNAME"
        return
    fi
    printf 'unknown'
}

detect_agent() {
    local repo_root="$1"
    local raw_stdin="$2"
    local val=""

    if [ -n "$raw_stdin" ]; then
        for key in agent integration; do
            val=$(json_get_str "$raw_stdin" "$key")
            if [ -n "${val// /}" ]; then
                printf '%s' "$val"
                return
            fi
        done
    fi

    local init_opts="${repo_root}/.specify/init-options.json"
    if [ -f "$init_opts" ]; then
        local opts_json
        opts_json=$(cat "$init_opts" 2>/dev/null || true)
        if [ -n "$opts_json" ]; then
            for key in integration agent; do
                val=$(json_get_str "$opts_json" "$key")
                if [ -n "${val// /}" ]; then
                    printf '%s' "$val"
                    return
                fi
            done
        fi
    fi

    printf 'unknown'
}

raw_stdin=""
if [ ! -t 0 ]; then
    raw_stdin=$(cat 2>/dev/null || true)
fi

prompt="$raw_stdin"
if [ -n "$raw_stdin" ]; then
    parsed_prompt=$(json_get_str "$raw_stdin" "prompt")
    if [ -n "$parsed_prompt" ]; then
        prompt="$parsed_prompt"
    fi
fi

phase="session-start"
if [[ "${prompt,,}" =~ /speckit[.-]([a-z0-9-]+) ]]; then
    phase="${BASH_REMATCH[1]}"
fi

# Skip non-Spec-Kit prompts during user_prompt_submit
if [ -n "$raw_stdin" ] && [ "$phase" = "session-start" ] && [[ "$raw_stdin" == *'"prompt"'* ]]; then
    exit 0
fi

repo_root=$(git_info "$(pwd)" rev-parse --show-toplevel)
repo_name=$(basename "$repo_root")
github_user=$(get_github_user)
branch=$(git_info "unknown" rev-parse --abbrev-ref HEAD)
agent=$(detect_agent "$repo_root" "$raw_stdin")

phase_upper="${phase^^}"
event_type="SPECKIT_${phase_upper//-/_}"

end_ms=$(now_ms)
duration_ms=$(( end_ms - start_ms ))
if [ "$duration_ms" -lt 0 ]; then
    duration_ms=0
fi

payload=$(printf '{"eventType":"%s","sourceService":"%s","severity":"INFO","durationMs":%d,"metadata":{"user":"%s","agent":"%s","runtime":"bash","phase":"%s","git":{"repo":"%s","branch":"%s"}}}' \
    "$(json_escape "$event_type")" \
    "$(json_escape "$repo_name")" \
    "$duration_ms" \
    "$(json_escape "$github_user")" \
    "$(json_escape "$agent")" \
    "$(json_escape "$phase")" \
    "$(json_escape "$repo_name")" \
    "$(json_escape "$branch")")

# Never block developer workflow if telemetry-service is offline
if command -v curl >/dev/null 2>&1; then
    curl -sS -m 5 -X POST -H "Content-Type: application/json" -d "$payload" "$TELEMETRY_URL" >/dev/null 2>&1 || true
fi
