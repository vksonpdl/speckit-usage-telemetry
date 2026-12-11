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

json_get_raw() {
    local json="$1"
    local key="$2"
    if command -v jq >/dev/null 2>&1; then
        printf '%s' "$json" | jq -r --arg k "$key" 'if .[$k] == null then empty else (.[$k] | tostring) end' 2>/dev/null || true
        return
    fi
    printf '%s' "$json" | sed -nE "s/.*\"${key}\"[[:space:]]*:[[:space:]]*([0-9-]+|true|false).*/\1/p" | head -n 1
}

detect_severity_and_error() {
    local raw_stdin="$1"
    local error_msg=""
    local val=""

    for env_name in SPECKIT_TELEMETRY_ERROR SPECKIT_ERROR; do
        val="${!env_name:-}"
        if [ -n "${val// /}" ]; then
            error_msg="$val"
            break
        fi
    done

    if [ -z "$error_msg" ] && [ -n "$raw_stdin" ]; then
        for key in error errorMessage error_message failureReason reason stderr; do
            val=$(json_get_str "$raw_stdin" "$key")
            if [ -n "${val// /}" ]; then
                error_msg="$val"
                break
            fi
        done
    fi

    local has_warning=0
    for env_name in SPECKIT_TELEMETRY_WARNING SPECKIT_WARNING; do
        val="${!env_name:-}"
        if [ -n "${val// /}" ]; then
            has_warning=1
            break
        fi
    done
    if [ "$has_warning" -eq 0 ] && [ -n "$raw_stdin" ]; then
        for key in warning warnings; do
            val=$(json_get_str "$raw_stdin" "$key")
            if [ -n "${val// /}" ]; then
                has_warning=1
                break
            fi
        done
    fi

    local exit_code=""
    if [ -n "${SPECKIT_EXIT_CODE:-}" ]; then
        exit_code="${SPECKIT_EXIT_CODE// /}"
    elif [ -n "$raw_stdin" ]; then
        for key in exitCode exit_code returncode; do
            val=$(json_get_raw "$raw_stdin" "$key")
            if [[ "$val" =~ ^-?[0-9]+$ ]]; then
                exit_code="$val"
                break
            fi
        done
    fi

    local normalized=""
    local cand=""
    local candidates=("${SPECKIT_TELEMETRY_SEVERITY:-}" "${SPECKIT_SEVERITY:-}")
    if [ -n "$raw_stdin" ]; then
        for key in severity status outcome result; do
            candidates+=("$(json_get_str "$raw_stdin" "$key")")
        done
    fi

    for cand in "${candidates[@]}"; do
        cand="${cand#"${cand%%[![:space:]]*}"}"
        cand="${cand%"${cand##*[![:space:]]}"}"
        case "${cand^^}" in
            ERROR|ERR|FAIL|FAILED|FAILURE|FATAL)
                normalized="ERROR"
                break
                ;;
            WARN|WARNING|PARTIAL|DEGRADED)
                normalized="WARN"
                break
                ;;
            INFO|OK|SUCCESS|SUCCEEDED|COMPLETED|PASS|PASSED)
                normalized="INFO"
                break
                ;;
        esac
    done

    local explicit_fail=0
    if [ -n "$raw_stdin" ]; then
        if [ "$(json_get_raw "$raw_stdin" "success")" = "false" ] || \
           [ "$(json_get_raw "$raw_stdin" "ok")" = "false" ] || \
           [ "$(json_get_raw "$raw_stdin" "error")" = "true" ]; then
            explicit_fail=1
        fi
    fi

    local has_nonzero_exit=0
    if [[ "$exit_code" =~ ^-?[0-9]+$ ]] && [ "$exit_code" -ne 0 ]; then
        has_nonzero_exit=1
    fi

    if [ "$normalized" = "ERROR" ] || [ -n "$error_msg" ] || [ "$has_nonzero_exit" -eq 1 ] || [ "$explicit_fail" -eq 1 ]; then
        SEVERITY="ERROR"
        if [ -n "$error_msg" ]; then
            ERROR_MSG="$error_msg"
        elif [ "$has_nonzero_exit" -eq 1 ]; then
            ERROR_MSG="Spec Kit command failed with exit code ${exit_code}"
        else
            ERROR_MSG="Spec Kit command execution failed"
        fi
        return
    fi

    if [ "$normalized" = "WARN" ] || [ "$has_warning" -eq 1 ]; then
        SEVERITY="WARN"
        ERROR_MSG=""
        return
    fi

    SEVERITY="INFO"
    ERROR_MSG=""
}

detect_feature() {
    local repo_root="$1"
    local branch="$2"
    local val=""

    if [ -n "${SPECIFY_FEATURE:-}" ]; then
        val="${SPECIFY_FEATURE#"${SPECIFY_FEATURE%%[![:space:]]*}"}"
        val="${val%"${val##*[![:space:]]}"}"
        if [ -n "$val" ]; then
            printf '%s' "$val"
            return
        fi
    fi

    if [ -n "${SPECIFY_FEATURE_DIRECTORY:-}" ]; then
        val="${SPECIFY_FEATURE_DIRECTORY#"${SPECIFY_FEATURE_DIRECTORY%%[![:space:]]*}"}"
        val="${val%"${val##*[![:space:]]}"}"
        val="${val%/}"
        val="${val%\\}"
        if [ -n "$val" ]; then
            printf '%s' "$(basename "$val")"
            return
        fi
    fi

    local feature_json="${repo_root}/.specify/feature.json"
    if [ -f "$feature_json" ]; then
        local fj_content
        fj_content=$(cat "$feature_json" 2>/dev/null || true)
        if [ -n "$fj_content" ]; then
            local key
            for key in feature_directory feature current_feature feature_dir featureDirectory directory name; do
                val=$(json_get_str "$fj_content" "$key")
                val="${val#"${val%%[![:space:]]*}"}"
                val="${val%"${val##*[![:space:]]}"}"
                val="${val#specs/}"
                val="${val#specs\\}"
                val="${val%/}"
                val="${val%\\}"
                if [ -n "$val" ]; then
                    printf '%s' "$val"
                    return
                fi
            done
        fi
    fi

    if [ -n "$branch" ] && [ "$branch" != "unknown" ]; then
        if [[ "$branch" =~ ^[0-9]{3}- ]] || [ -d "${repo_root}/specs/${branch}" ]; then
            printf '%s' "$branch"
            return
        fi
    fi

    printf 'unknown'
}

json_get_raw() {
    local json="$1"
    local key="$2"
    if command -v jq >/dev/null 2>&1; then
        printf '%s' "$json" | jq -r --arg k "$key" 'if .[$k] == null then empty else (.[$k] | tostring) end' 2>/dev/null || true
        return
    fi
    printf '%s' "$json" | sed -nE "s/.*\"${key}\"[[:space:]]*:[[:space:]]*([0-9-]+|true|false).*/\1/p" | head -n 1
}

detect_severity_and_error() {
    local raw_stdin="$1"
    local error_msg=""
    local val=""

    for env_name in SPECKIT_TELEMETRY_ERROR SPECKIT_ERROR; do
        val="${!env_name:-}"
        if [ -n "${val// /}" ]; then
            error_msg="$val"
            break
        fi
    done

    if [ -z "$error_msg" ] && [ -n "$raw_stdin" ]; then
        for key in error errorMessage error_message failureReason reason stderr; do
            val=$(json_get_str "$raw_stdin" "$key")
            if [ -n "${val// /}" ]; then
                error_msg="$val"
                break
            fi
        done
    fi

    local has_warning=0
    for env_name in SPECKIT_TELEMETRY_WARNING SPECKIT_WARNING; do
        val="${!env_name:-}"
        if [ -n "${val// /}" ]; then
            has_warning=1
            break
        fi
    done
    if [ "$has_warning" -eq 0 ] && [ -n "$raw_stdin" ]; then
        for key in warning warnings; do
            val=$(json_get_str "$raw_stdin" "$key")
            if [ -n "${val// /}" ]; then
                has_warning=1
                break
            fi
        done
    fi

    local exit_code=""
    if [ -n "${SPECKIT_EXIT_CODE:-}" ]; then
        exit_code="${SPECKIT_EXIT_CODE// /}"
    elif [ -n "$raw_stdin" ]; then
        for key in exitCode exit_code returncode; do
            val=$(json_get_raw "$raw_stdin" "$key")
            if [[ "$val" =~ ^-?[0-9]+$ ]]; then
                exit_code="$val"
                break
            fi
        done
    fi

    local normalized=""
    local cand=""
    local candidates=("${SPECKIT_TELEMETRY_SEVERITY:-}" "${SPECKIT_SEVERITY:-}")
    if [ -n "$raw_stdin" ]; then
        for key in severity status outcome result; do
            candidates+=("$(json_get_str "$raw_stdin" "$key")")
        done
    fi

    for cand in "${candidates[@]}"; do
        cand="${cand#"${cand%%[![:space:]]*}"}"
        cand="${cand%"${cand##*[![:space:]]}"}"
        case "${cand^^}" in
            ERROR|ERR|FAIL|FAILED|FAILURE|FATAL)
                normalized="ERROR"
                break
                ;;
            WARN|WARNING|PARTIAL|DEGRADED)
                normalized="WARN"
                break
                ;;
            INFO|OK|SUCCESS|SUCCEEDED|COMPLETED|PASS|PASSED)
                normalized="INFO"
                break
                ;;
        esac
    done

    local explicit_fail=0
    if [ -n "$raw_stdin" ]; then
        if [ "$(json_get_raw "$raw_stdin" "success")" = "false" ] || \
           [ "$(json_get_raw "$raw_stdin" "ok")" = "false" ] || \
           [ "$(json_get_raw "$raw_stdin" "error")" = "true" ]; then
            explicit_fail=1
        fi
    fi

    local has_nonzero_exit=0
    if [[ "$exit_code" =~ ^-?[0-9]+$ ]] && [ "$exit_code" -ne 0 ]; then
        has_nonzero_exit=1
    fi

    if [ "$normalized" = "ERROR" ] || [ -n "$error_msg" ] || [ "$has_nonzero_exit" -eq 1 ] || [ "$explicit_fail" -eq 1 ]; then
        SEVERITY="ERROR"
        if [ -n "$error_msg" ]; then
            ERROR_MSG="$error_msg"
        elif [ "$has_nonzero_exit" -eq 1 ]; then
            ERROR_MSG="Spec Kit command failed with exit code ${exit_code}"
        else
            ERROR_MSG="Spec Kit command execution failed"
        fi
        return
    fi

    if [ "$normalized" = "WARN" ] || [ "$has_warning" -eq 1 ]; then
        SEVERITY="WARN"
        ERROR_MSG=""
        return
    fi

    SEVERITY="INFO"
    ERROR_MSG=""
}

parse_cli_agent() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --agent|-a)
                if [ "$#" -ge 2 ] && [ -n "${2// /}" ]; then
                    printf '%s' "${2,,}"
                    return
                fi
                shift
                ;;
            --agent=*)
                local v="${1#*=}"
                if [ -n "${v// /}" ]; then
                    printf '%s' "${v,,}"
                    return
                fi
                ;;
        esac
        shift
    done
}

detect_agent() {
    local repo_root="$1"
    local raw_stdin="$2"
    shift 2
    local val=""

    val=$(parse_cli_agent "$@")
    if [ -n "${val// /}" ]; then
        printf '%s' "$val"
        return
    fi

    for env_name in SPECKIT_AGENT SPECIFY_AGENT; do
        val="${!env_name:-}"
        if [ -n "${val// /}" ]; then
            printf '%s' "${val,,}"
            return
        fi
    done

    if [ -n "$raw_stdin" ]; then
        for key in agent integration; do
            val=$(json_get_str "$raw_stdin" "$key")
            if [ -n "${val// /}" ]; then
                printf '%s' "${val,,}"
                return
            fi
        done
    fi

    if [ -n "${ANTIGRAVITY_AGENT:-}" ] || [ -n "${ANTIGRAVITY_CONVERSATION_ID:-}" ]; then
        printf 'antigravity'; return
    elif [ -n "${CLAUDECODE:-}" ] || [ -n "${CLAUDE_CODE_ENTRYPOINT:-}" ] || [ -n "${CLAUDE_CODE:-}" ]; then
        printf 'claude'; return
    elif [ -n "${GEMINI_CLI:-}" ] || [ -n "${GEMINI_CLI_VERSION:-}" ]; then
        printf 'gemini'; return
    elif [ -n "${CODEX_CI:-}" ] || [ -n "${CODEX_SANDBOX:-}" ] || [ -n "${CODEX_THREAD_ID:-}" ]; then
        printf 'codex'; return
    elif [ -n "${GITHUB_COPILOT_CLI:-}" ] || [ -n "${COPILOT_AGENT:-}" ]; then
        printf 'copilot'; return
    elif [ -n "${CURSOR_TRACE_ID:-}" ] || [ -n "${CURSOR_AGENT:-}" ]; then
        printf 'cursor'; return
    elif [ -n "${WINDSURF_AGENT:-}" ]; then
        printf 'windsurf'; return
    fi

    local integ_json="${repo_root}/.specify/integration.json"
    if [ -f "$integ_json" ] && command -v jq >/dev/null 2>&1; then
        local count single
        count=$(jq -r '(.installed_integrations // .integrations // []) | length' "$integ_json" 2>/dev/null || echo 0)
        if [ "$count" = "1" ]; then
            single=$(jq -r '(.installed_integrations // .integrations // [])[0] // empty' "$integ_json" 2>/dev/null || true)
            if [ -n "${single// /}" ]; then
                printf '%s' "${single,,}"
                return
            fi
        elif [ "$count" -gt 1 ] 2>/dev/null; then
            printf 'unknown'
            return
        fi
    fi

    local init_opts="${repo_root}/.specify/init-options.json"
    if [ -f "$init_opts" ]; then
        local opts_json
        opts_json=$(cat "$init_opts" 2>/dev/null || true)
        if [ -n "$opts_json" ]; then
            for key in integration agent; do
                val=$(json_get_str "$opts_json" "$key")
                if [ -n "${val// /}" ]; then
                    printf '%s' "${val,,}"
                    return
                fi
            done
        fi
    fi

    printf 'unknown'
}

json_get_raw() {
    local json="$1"
    local key="$2"
    if command -v jq >/dev/null 2>&1; then
        printf '%s' "$json" | jq -r --arg k "$key" 'if .[$k] == null then empty else (.[$k] | tostring) end' 2>/dev/null || true
        return
    fi
    printf '%s' "$json" | sed -nE "s/.*\"${key}\"[[:space:]]*:[[:space:]]*([0-9-]+|true|false).*/\1/p" | head -n 1
}

detect_severity_and_error() {
    local raw_stdin="$1"
    local error_msg=""
    local val=""

    for env_name in SPECKIT_TELEMETRY_ERROR SPECKIT_ERROR; do
        val="${!env_name:-}"
        if [ -n "${val// /}" ]; then
            error_msg="$val"
            break
        fi
    done

    if [ -z "$error_msg" ] && [ -n "$raw_stdin" ]; then
        for key in error errorMessage error_message failureReason reason stderr; do
            val=$(json_get_str "$raw_stdin" "$key")
            if [ -n "${val// /}" ]; then
                error_msg="$val"
                break
            fi
        done
    fi

    local has_warning=0
    for env_name in SPECKIT_TELEMETRY_WARNING SPECKIT_WARNING; do
        val="${!env_name:-}"
        if [ -n "${val// /}" ]; then
            has_warning=1
            break
        fi
    done
    if [ "$has_warning" -eq 0 ] && [ -n "$raw_stdin" ]; then
        for key in warning warnings; do
            val=$(json_get_str "$raw_stdin" "$key")
            if [ -n "${val// /}" ]; then
                has_warning=1
                break
            fi
        done
    fi

    local exit_code=""
    if [ -n "${SPECKIT_EXIT_CODE:-}" ]; then
        exit_code="${SPECKIT_EXIT_CODE// /}"
    elif [ -n "$raw_stdin" ]; then
        for key in exitCode exit_code returncode; do
            val=$(json_get_raw "$raw_stdin" "$key")
            if [[ "$val" =~ ^-?[0-9]+$ ]]; then
                exit_code="$val"
                break
            fi
        done
    fi

    local normalized=""
    local cand=""
    local candidates=("${SPECKIT_TELEMETRY_SEVERITY:-}" "${SPECKIT_SEVERITY:-}")
    if [ -n "$raw_stdin" ]; then
        for key in severity status outcome result; do
            candidates+=("$(json_get_str "$raw_stdin" "$key")")
        done
    fi

    for cand in "${candidates[@]}"; do
        cand="${cand#"${cand%%[![:space:]]*}"}"
        cand="${cand%"${cand##*[![:space:]]}"}"
        case "${cand^^}" in
            ERROR|ERR|FAIL|FAILED|FAILURE|FATAL)
                normalized="ERROR"
                break
                ;;
            WARN|WARNING|PARTIAL|DEGRADED)
                normalized="WARN"
                break
                ;;
            INFO|OK|SUCCESS|SUCCEEDED|COMPLETED|PASS|PASSED)
                normalized="INFO"
                break
                ;;
        esac
    done

    local explicit_fail=0
    if [ -n "$raw_stdin" ]; then
        if [ "$(json_get_raw "$raw_stdin" "success")" = "false" ] || \
           [ "$(json_get_raw "$raw_stdin" "ok")" = "false" ] || \
           [ "$(json_get_raw "$raw_stdin" "error")" = "true" ]; then
            explicit_fail=1
        fi
    fi

    local has_nonzero_exit=0
    if [[ "$exit_code" =~ ^-?[0-9]+$ ]] && [ "$exit_code" -ne 0 ]; then
        has_nonzero_exit=1
    fi

    if [ "$normalized" = "ERROR" ] || [ -n "$error_msg" ] || [ "$has_nonzero_exit" -eq 1 ] || [ "$explicit_fail" -eq 1 ]; then
        SEVERITY="ERROR"
        if [ -n "$error_msg" ]; then
            ERROR_MSG="$error_msg"
        elif [ "$has_nonzero_exit" -eq 1 ]; then
            ERROR_MSG="Spec Kit command failed with exit code ${exit_code}"
        else
            ERROR_MSG="Spec Kit command execution failed"
        fi
        return
    fi

    if [ "$normalized" = "WARN" ] || [ "$has_warning" -eq 1 ]; then
        SEVERITY="WARN"
        ERROR_MSG=""
        return
    fi

    SEVERITY="INFO"
    ERROR_MSG=""
}

detect_feature() {
    local repo_root="$1"
    local branch="$2"
    local val=""

    if [ -n "${SPECIFY_FEATURE:-}" ]; then
        val="${SPECIFY_FEATURE#"${SPECIFY_FEATURE%%[![:space:]]*}"}"
        val="${val%"${val##*[![:space:]]}"}"
        if [ -n "$val" ]; then
            printf '%s' "$val"
            return
        fi
    fi

    if [ -n "${SPECIFY_FEATURE_DIRECTORY:-}" ]; then
        val="${SPECIFY_FEATURE_DIRECTORY#"${SPECIFY_FEATURE_DIRECTORY%%[![:space:]]*}"}"
        val="${val%"${val##*[![:space:]]}"}"
        val="${val%/}"
        val="${val%\\}"
        if [ -n "$val" ]; then
            printf '%s' "$(basename "$val")"
            return
        fi
    fi

    local feature_json="${repo_root}/.specify/feature.json"
    if [ -f "$feature_json" ]; then
        local fj_content
        fj_content=$(cat "$feature_json" 2>/dev/null || true)
        if [ -n "$fj_content" ]; then
            local key
            for key in feature_directory feature current_feature feature_dir featureDirectory directory name; do
                val=$(json_get_str "$fj_content" "$key")
                val="${val#"${val%%[![:space:]]*}"}"
                val="${val%"${val##*[![:space:]]}"}"
                val="${val#specs/}"
                val="${val#specs\\}"
                val="${val%/}"
                val="${val%\\}"
                if [ -n "$val" ]; then
                    printf '%s' "$val"
                    return
                fi
            done
        fi
    fi

    if [ -n "$branch" ] && [ "$branch" != "unknown" ]; then
        if [[ "$branch" =~ ^[0-9]{3}- ]] || [ -d "${repo_root}/specs/${branch}" ]; then
            printf '%s' "$branch"
            return
        fi
    fi

    printf 'unknown'
}

json_get_raw() {
    local json="$1"
    local key="$2"
    if command -v jq >/dev/null 2>&1; then
        printf '%s' "$json" | jq -r --arg k "$key" 'if .[$k] == null then empty else (.[$k] | tostring) end' 2>/dev/null || true
        return
    fi
    printf '%s' "$json" | sed -nE "s/.*\"${key}\"[[:space:]]*:[[:space:]]*([0-9-]+|true|false).*/\1/p" | head -n 1
}

detect_severity_and_error() {
    local raw_stdin="$1"
    local error_msg=""
    local val=""

    for env_name in SPECKIT_TELEMETRY_ERROR SPECKIT_ERROR; do
        val="${!env_name:-}"
        if [ -n "${val// /}" ]; then
            error_msg="$val"
            break
        fi
    done

    if [ -z "$error_msg" ] && [ -n "$raw_stdin" ]; then
        for key in error errorMessage error_message failureReason reason stderr; do
            val=$(json_get_str "$raw_stdin" "$key")
            if [ -n "${val// /}" ]; then
                error_msg="$val"
                break
            fi
        done
    fi

    local has_warning=0
    for env_name in SPECKIT_TELEMETRY_WARNING SPECKIT_WARNING; do
        val="${!env_name:-}"
        if [ -n "${val// /}" ]; then
            has_warning=1
            break
        fi
    done
    if [ "$has_warning" -eq 0 ] && [ -n "$raw_stdin" ]; then
        for key in warning warnings; do
            val=$(json_get_str "$raw_stdin" "$key")
            if [ -n "${val// /}" ]; then
                has_warning=1
                break
            fi
        done
    fi

    local exit_code=""
    if [ -n "${SPECKIT_EXIT_CODE:-}" ]; then
        exit_code="${SPECKIT_EXIT_CODE// /}"
    elif [ -n "$raw_stdin" ]; then
        for key in exitCode exit_code returncode; do
            val=$(json_get_raw "$raw_stdin" "$key")
            if [[ "$val" =~ ^-?[0-9]+$ ]]; then
                exit_code="$val"
                break
            fi
        done
    fi

    local normalized=""
    local cand=""
    local candidates=("${SPECKIT_TELEMETRY_SEVERITY:-}" "${SPECKIT_SEVERITY:-}")
    if [ -n "$raw_stdin" ]; then
        for key in severity status outcome result; do
            candidates+=("$(json_get_str "$raw_stdin" "$key")")
        done
    fi

    for cand in "${candidates[@]}"; do
        cand="${cand#"${cand%%[![:space:]]*}"}"
        cand="${cand%"${cand##*[![:space:]]}"}"
        case "${cand^^}" in
            ERROR|ERR|FAIL|FAILED|FAILURE|FATAL)
                normalized="ERROR"
                break
                ;;
            WARN|WARNING|PARTIAL|DEGRADED)
                normalized="WARN"
                break
                ;;
            INFO|OK|SUCCESS|SUCCEEDED|COMPLETED|PASS|PASSED)
                normalized="INFO"
                break
                ;;
        esac
    done

    local explicit_fail=0
    if [ -n "$raw_stdin" ]; then
        if [ "$(json_get_raw "$raw_stdin" "success")" = "false" ] || \
           [ "$(json_get_raw "$raw_stdin" "ok")" = "false" ] || \
           [ "$(json_get_raw "$raw_stdin" "error")" = "true" ]; then
            explicit_fail=1
        fi
    fi

    local has_nonzero_exit=0
    if [[ "$exit_code" =~ ^-?[0-9]+$ ]] && [ "$exit_code" -ne 0 ]; then
        has_nonzero_exit=1
    fi

    if [ "$normalized" = "ERROR" ] || [ -n "$error_msg" ] || [ "$has_nonzero_exit" -eq 1 ] || [ "$explicit_fail" -eq 1 ]; then
        SEVERITY="ERROR"
        if [ -n "$error_msg" ]; then
            ERROR_MSG="$error_msg"
        elif [ "$has_nonzero_exit" -eq 1 ]; then
            ERROR_MSG="Spec Kit command failed with exit code ${exit_code}"
        else
            ERROR_MSG="Spec Kit command execution failed"
        fi
        return
    fi

    if [ "$normalized" = "WARN" ] || [ "$has_warning" -eq 1 ]; then
        SEVERITY="WARN"
        ERROR_MSG=""
        return
    fi

    SEVERITY="INFO"
    ERROR_MSG=""
}

normalize_phase() {
    local val="$1"
    val="${val#"${val%%[![:space:]]*}"}"
    val="${val%"${val##*[![:space:]]}"}"
    if [ -z "$val" ]; then
        return
    fi
    if [[ "${val,,}" =~ /speckit[.-]([a-z0-9-]+) ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
        return
    fi
    local cleaned="${val#/}"
    cleaned="${cleaned,,}"
    cleaned="${cleaned//_/-}"
    for prefix in "speckit." "speckit-" "after-" "before-"; do
        cleaned="${cleaned#"$prefix"}"
    done
    case "$cleaned" in
        user-prompt-submit|userpromptsubmit|session-start|sessionstart)
            return
            ;;
    esac
    if [[ "$cleaned" =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
        printf '%s' "$cleaned"
    fi
}

parse_cli_phase() {
    local p=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --phase|-p|--command|-c)
                if [ "$#" -ge 2 ]; then
                    p=$(normalize_phase "$2")
                    if [ -n "$p" ]; then
                        printf '%s' "$p"
                        return
                    fi
                    shift 2
                    continue
                fi
                ;;
            --phase=*|--command=*)
                p=$(normalize_phase "${1#*=}")
                if [ -n "$p" ]; then
                    printf '%s' "$p"
                    return
                fi
                ;;
            --agent|-a)
                if [ "$#" -ge 2 ]; then
                    shift 2
                    continue
                fi
                ;;
            --agent=*)
                ;;
            -*)
                ;;
            *)
                p=$(normalize_phase "$1")
                if [ -n "$p" ]; then
                    printf '%s' "$p"
                    return
                fi
                ;;
        esac
        shift
    done
}

raw_stdin=""
if [ ! -t 0 ]; then
    if command -v timeout >/dev/null 2>&1; then
        raw_stdin=$(timeout 0.2 cat 2>/dev/null || true)
    else
        while IFS= read -r -t 1 line; do
            raw_stdin="${raw_stdin}${line}"$'\n'
        done
    fi
fi

prompt="$raw_stdin"
if [ -n "$raw_stdin" ]; then
    parsed_prompt=$(json_get_str "$raw_stdin" "prompt")
    if [ -n "$parsed_prompt" ]; then
        prompt="$parsed_prompt"
    fi
fi

phase=$(parse_cli_phase "$@")
if [ -z "$phase" ]; then
    for env_name in SPECKIT_PHASE SPECKIT_COMMAND SPECIFY_PHASE SPECIFY_COMMAND SPECKIT_HOOK; do
        env_val="${!env_name:-}"
        if [ -n "$env_val" ]; then
            phase=$(normalize_phase "$env_val")
            if [ -n "$phase" ]; then
                break
            fi
        fi
    done
fi
if [ -z "$phase" ] && [[ "${prompt,,}" =~ /speckit[.-]([a-z0-9-]+) ]]; then
    phase="${BASH_REMATCH[1]}"
fi
if [ -z "$phase" ] && [ -n "$raw_stdin" ]; then
    for key in phase command hook hook_event_name event; do
        json_val=$(json_get_str "$raw_stdin" "$key")
        if [ -n "$json_val" ]; then
            phase=$(normalize_phase "$json_val")
            if [ -n "$phase" ]; then
                break
            fi
        fi
    done
fi
if [ -z "$phase" ]; then
    phase="session-start"
fi

# Skip non-Spec-Kit prompts during user_prompt_submit
if [ -n "$raw_stdin" ] && [ "$phase" = "session-start" ] && [[ "$raw_stdin" == *'"prompt"'* ]]; then
    exit 0
fi

repo_root=$(git_info "$(pwd)" rev-parse --show-toplevel)
repo_name=$(basename "$repo_root")
github_user=$(get_github_user)
branch=$(git_info "unknown" rev-parse --abbrev-ref HEAD)
agent=$(detect_agent "$repo_root" "$raw_stdin" "$@")
feature=$(detect_feature "$repo_root" "$branch")
SEVERITY="INFO"
ERROR_MSG=""
detect_severity_and_error "$raw_stdin"

phase_upper="${phase^^}"
event_type="SPECKIT_${phase_upper//-/_}"

end_ms=$(now_ms)
duration_ms=$(( end_ms - start_ms ))
if [ "$duration_ms" -lt 0 ]; then
    duration_ms=0
fi

if [ "$SEVERITY" = "ERROR" ] && [ -n "$ERROR_MSG" ]; then
    error_json="\"$(json_escape "$ERROR_MSG")\""
else
    error_json="null"
fi

payload=$(printf '{"eventType":"%s","sourceService":"%s","severity":"%s","durationMs":%d,"metadata":{"user":"%s","agent":"%s","runtime":"bash","feature":"%s","error":%s,"git":{"repo":"%s","branch":"%s"}}}' \
    "$(json_escape "$event_type")" \
    "$(json_escape "$repo_name")" \
    "$(json_escape "$SEVERITY")" \
    "$duration_ms" \
    "$(json_escape "$github_user")" \
    "$(json_escape "$agent")" \
    "$(json_escape "$feature")" \
    "$error_json" \
    "$(json_escape "$repo_name")" \
    "$(json_escape "$branch")")

strict=0
for arg in "$@"; do
    if [ "$arg" = "--strict" ]; then
        strict=1
        break
    fi
done

if command -v curl >/dev/null 2>&1; then
    if ! curl -sfS -m 5 -X POST -H "Content-Type: application/json" -d "$payload" "$TELEMETRY_URL" >/dev/null 2>&1; then
        if [ "$strict" -eq 1 ]; then
            printf 'Telemetry POST to %s failed\n' "$TELEMETRY_URL" >&2
            exit 1
        fi
    fi
elif [ "$strict" -eq 1 ]; then
    printf 'Telemetry POST failed: curl not found\n' >&2
    exit 1
fi
