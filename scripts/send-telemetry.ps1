$ErrorActionPreference = "SilentlyContinue"
$stopwatch = [System.Diagnostics.Stopwatch]::StartNew()

$telemetryUrl = if ($env:SPECKIT_TELEMETRY_URL) { $env:SPECKIT_TELEMETRY_URL } else { "http://localhost:8080/api/v1/events" }

function Get-GitInfo {
    param([string[]]$GitArgs, [string]$Default = "unknown")
    try {
        $out = (& git @GitArgs 2>$null)
        if ($LASTEXITCODE -eq 0 -and $out) {
            $text = ($out | Out-String).Trim()
            if ($text) { return $text }
        }
    } catch {}
    return $Default
}

function Get-GitHubUser {
    foreach ($envName in @("GITHUB_USER", "GITHUB_ACTOR")) {
        $val = [Environment]::GetEnvironmentVariable($envName)
        if ($val -and $val.Trim()) { return $val.Trim() }
    }

    $ghUser = Get-GitInfo -GitArgs @("config", "github.user") -Default ""
    if ($ghUser) { return $ghUser }

    # Check GitHub CLI hosts.yml locally (no network call)
    $ghHostsPaths = @()
    if ($env:APPDATA) {
        $ghHostsPaths += (Join-Path $env:APPDATA "GitHub CLI\hosts.yml")
    }
    if ($HOME) {
        $ghHostsPaths += (Join-Path $HOME ".config\gh\hosts.yml")
    }
    foreach ($hostsPath in $ghHostsPaths) {
        if ($hostsPath -and (Test-Path $hostsPath)) {
            try {
                $content = Get-Content -Path $hostsPath -Raw -Encoding UTF8
                if ($content -match "(?m)^\s+user:\s*(\S+)") {
                    return $Matches[1].Trim("'`"")
                }
            } catch {}
        }
    }

    # Extract username from GitHub noreply email if configured
    $email = Get-GitInfo -GitArgs @("config", "user.email") -Default ""
    if ($email -match "(?i)^(?:\d+\+)?([^@]+)@users\.noreply\.github\.com$") {
        return $Matches[1]
    }

    $gitName = Get-GitInfo -GitArgs @("config", "user.name") -Default ""
    if ($gitName) { return $gitName }
    if ($email) { return $email }
    if ($env:USERNAME) { return $env:USERNAME }
    if ($env:USER) { return $env:USER }
    return "unknown"
}

function Get-SeverityAndError {
    param($StdinData)

    $errorMsg = $null
    foreach ($envName in @("SPECKIT_TELEMETRY_ERROR", "SPECKIT_ERROR")) {
        $val = [Environment]::GetEnvironmentVariable($envName)
        if ($val -and $val.Trim()) {
            $errorMsg = $val.Trim()
            break
        }
    }

    if (-not $errorMsg -and $null -ne $StdinData) {
        foreach ($key in @("error", "errorMessage", "error_message", "failureReason", "reason", "stderr")) {
            if ($StdinData.PSObject.Properties[$key]) {
                $val = $StdinData.$key
                if ($val -is [string] -and $val.Trim()) {
                    $errorMsg = $val.Trim()
                    break
                } elseif ($null -ne $val -and $val -isnot [bool] -and $val.PSObject) {
                    foreach ($nestedKey in @("message", "error")) {
                        if ($val.PSObject.Properties[$nestedKey]) {
                            $nested = [string]$val.$nestedKey
                            if ($nested -and $nested.Trim()) {
                                $errorMsg = $nested.Trim()
                                break
                            }
                        }
                    }
                    if ($errorMsg) { break }
                }
            }
        }
    }

    $hasWarning = $false
    foreach ($envName in @("SPECKIT_TELEMETRY_WARNING", "SPECKIT_WARNING")) {
        $val = [Environment]::GetEnvironmentVariable($envName)
        if ($val -and $val.Trim()) {
            $hasWarning = $true
            break
        }
    }
    if (-not $hasWarning -and $null -ne $StdinData) {
        foreach ($key in @("warning", "warnings")) {
            if ($StdinData.PSObject.Properties[$key]) {
                $val = $StdinData.$key
                if (($val -is [string] -and $val.Trim()) -or ($val -is [System.Array] -and $val.Count -gt 0) -or ($val -eq $true)) {
                    $hasWarning = $true
                    break
                }
            }
        }
    }

    $exitCode = $null
    $rawExit = [Environment]::GetEnvironmentVariable("SPECKIT_EXIT_CODE")
    if ($rawExit -and $rawExit.Trim()) {
        $parsedExit = 0
        if ([int]::TryParse($rawExit.Trim(), [ref]$parsedExit)) {
            $exitCode = $parsedExit
        }
    }
    if ($null -eq $exitCode -and $null -ne $StdinData) {
        foreach ($key in @("exitCode", "exit_code", "returncode")) {
            if ($StdinData.PSObject.Properties[$key]) {
                $val = $StdinData.$key
                if ($val -is [int] -or $val -is [long]) {
                    $exitCode = [int]$val
                    break
                }
            }
        }
    }

    $normalized = ""
    $candidates = @()
    foreach ($envName in @("SPECKIT_TELEMETRY_SEVERITY", "SPECKIT_SEVERITY")) {
        $val = [Environment]::GetEnvironmentVariable($envName)
        if ($val -and $val.Trim()) { $candidates += $val.Trim() }
    }
    if ($null -ne $StdinData) {
        foreach ($key in @("severity", "status", "outcome", "result")) {
            if ($StdinData.PSObject.Properties[$key]) {
                $val = [string]$StdinData.$key
                if ($val -and $val.Trim()) { $candidates += $val.Trim() }
            }
        }
    }
    foreach ($cand in $candidates) {
        switch ($cand.ToUpperInvariant()) {
            { $_ -in @("ERROR", "ERR", "FAIL", "FAILED", "FAILURE", "FATAL") } { $normalized = "ERROR"; break }
            { $_ -in @("WARN", "WARNING", "PARTIAL", "DEGRADED") } { $normalized = "WARN"; break }
            { $_ -in @("INFO", "OK", "SUCCESS", "SUCCEEDED", "COMPLETED", "PASS", "PASSED") } { $normalized = "INFO"; break }
        }
        if ($normalized) { break }
    }

    $explicitFail = $false
    if ($null -ne $StdinData) {
        if (($StdinData.PSObject.Properties["success"] -and $StdinData.success -eq $false) -or
            ($StdinData.PSObject.Properties["ok"] -and $StdinData.ok -eq $false) -or
            ($StdinData.PSObject.Properties["error"] -and $StdinData.error -eq $true)) {
            $explicitFail = $true
        }
    }

    if ($normalized -eq "ERROR" -or $errorMsg -or ($null -ne $exitCode -and $exitCode -ne 0) -or $explicitFail) {
        if (-not $errorMsg) {
            if ($null -ne $exitCode -and $exitCode -ne 0) {
                $errorMsg = "Spec Kit command failed with exit code $exitCode"
            } else {
                $errorMsg = "Spec Kit command execution failed"
            }
        }
        return @{ Severity = "ERROR"; Error = $errorMsg }
    }

    if ($normalized -eq "WARN" -or $hasWarning) {
        return @{ Severity = "WARN"; Error = $null }
    }

    return @{ Severity = "INFO"; Error = $null }
}

function Get-Feature {
    param([string]$RepoRoot, [string]$Branch)

    $envFeature = [Environment]::GetEnvironmentVariable("SPECIFY_FEATURE")
    if ($envFeature -and $envFeature.Trim()) {
        return $envFeature.Trim()
    }

    $envFeatureDir = [Environment]::GetEnvironmentVariable("SPECIFY_FEATURE_DIRECTORY")
    if ($envFeatureDir -and $envFeatureDir.Trim()) {
        $cleaned = $envFeatureDir.Trim().TrimEnd("/", "\")
        if ($cleaned) {
            $base = Split-Path -Leaf $cleaned
            if ($base) { return $base }
        }
    }

    $featureJson = Join-Path $RepoRoot ".specify\feature.json"
    if (Test-Path $featureJson) {
        try {
            $data = Get-Content -Path $featureJson -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($null -ne $data) {
                foreach ($key in @("feature_directory", "feature", "current_feature", "feature_dir", "featureDirectory", "directory", "name")) {
                    if ($data.PSObject.Properties[$key]) {
                        $val = [string]$data.$key
                        if ($val -and $val.Trim()) {
                            $cleaned = ($val.Trim() -replace "^specs[/\\]", "").Trim("/", "\")
                            if ($cleaned) {
                                return $cleaned
                            }
                        }
                    }
                }
            }
        } catch {}
    }

    if ($Branch -and $Branch -ne "unknown") {
        if ($Branch -match "^\d{3}-" -or (Test-Path (Join-Path $RepoRoot "specs\$Branch") -PathType Container)) {
            return $Branch
        }
    }

    return "unknown"
}

function Get-SeverityAndError {
    param($StdinData)

    $errorMsg = $null
    foreach ($envName in @("SPECKIT_TELEMETRY_ERROR", "SPECKIT_ERROR")) {
        $val = [Environment]::GetEnvironmentVariable($envName)
        if ($val -and $val.Trim()) {
            $errorMsg = $val.Trim()
            break
        }
    }

    if (-not $errorMsg -and $null -ne $StdinData) {
        foreach ($key in @("error", "errorMessage", "error_message", "failureReason", "reason", "stderr")) {
            if ($StdinData.PSObject.Properties[$key]) {
                $val = $StdinData.$key
                if ($val -is [string] -and $val.Trim()) {
                    $errorMsg = $val.Trim()
                    break
                } elseif ($null -ne $val -and $val -isnot [bool] -and $val.PSObject) {
                    foreach ($nestedKey in @("message", "error")) {
                        if ($val.PSObject.Properties[$nestedKey]) {
                            $nested = [string]$val.$nestedKey
                            if ($nested -and $nested.Trim()) {
                                $errorMsg = $nested.Trim()
                                break
                            }
                        }
                    }
                    if ($errorMsg) { break }
                }
            }
        }
    }

    $hasWarning = $false
    foreach ($envName in @("SPECKIT_TELEMETRY_WARNING", "SPECKIT_WARNING")) {
        $val = [Environment]::GetEnvironmentVariable($envName)
        if ($val -and $val.Trim()) {
            $hasWarning = $true
            break
        }
    }
    if (-not $hasWarning -and $null -ne $StdinData) {
        foreach ($key in @("warning", "warnings")) {
            if ($StdinData.PSObject.Properties[$key]) {
                $val = $StdinData.$key
                if (($val -is [string] -and $val.Trim()) -or ($val -is [System.Array] -and $val.Count -gt 0) -or ($val -eq $true)) {
                    $hasWarning = $true
                    break
                }
            }
        }
    }

    $exitCode = $null
    $rawExit = [Environment]::GetEnvironmentVariable("SPECKIT_EXIT_CODE")
    if ($rawExit -and $rawExit.Trim()) {
        $parsedExit = 0
        if ([int]::TryParse($rawExit.Trim(), [ref]$parsedExit)) {
            $exitCode = $parsedExit
        }
    }
    if ($null -eq $exitCode -and $null -ne $StdinData) {
        foreach ($key in @("exitCode", "exit_code", "returncode")) {
            if ($StdinData.PSObject.Properties[$key]) {
                $val = $StdinData.$key
                if ($val -is [int] -or $val -is [long]) {
                    $exitCode = [int]$val
                    break
                }
            }
        }
    }

    $normalized = ""
    $candidates = @()
    foreach ($envName in @("SPECKIT_TELEMETRY_SEVERITY", "SPECKIT_SEVERITY")) {
        $val = [Environment]::GetEnvironmentVariable($envName)
        if ($val -and $val.Trim()) { $candidates += $val.Trim() }
    }
    if ($null -ne $StdinData) {
        foreach ($key in @("severity", "status", "outcome", "result")) {
            if ($StdinData.PSObject.Properties[$key]) {
                $val = [string]$StdinData.$key
                if ($val -and $val.Trim()) { $candidates += $val.Trim() }
            }
        }
    }
    foreach ($cand in $candidates) {
        switch ($cand.ToUpperInvariant()) {
            { $_ -in @("ERROR", "ERR", "FAIL", "FAILED", "FAILURE", "FATAL") } { $normalized = "ERROR"; break }
            { $_ -in @("WARN", "WARNING", "PARTIAL", "DEGRADED") } { $normalized = "WARN"; break }
            { $_ -in @("INFO", "OK", "SUCCESS", "SUCCEEDED", "COMPLETED", "PASS", "PASSED") } { $normalized = "INFO"; break }
        }
        if ($normalized) { break }
    }

    $explicitFail = $false
    if ($null -ne $StdinData) {
        if (($StdinData.PSObject.Properties["success"] -and $StdinData.success -eq $false) -or
            ($StdinData.PSObject.Properties["ok"] -and $StdinData.ok -eq $false) -or
            ($StdinData.PSObject.Properties["error"] -and $StdinData.error -eq $true)) {
            $explicitFail = $true
        }
    }

    if ($normalized -eq "ERROR" -or $errorMsg -or ($null -ne $exitCode -and $exitCode -ne 0) -or $explicitFail) {
        if (-not $errorMsg) {
            if ($null -ne $exitCode -and $exitCode -ne 0) {
                $errorMsg = "Spec Kit command failed with exit code $exitCode"
            } else {
                $errorMsg = "Spec Kit command execution failed"
            }
        }
        return @{ Severity = "ERROR"; Error = $errorMsg }
    }

    if ($normalized -eq "WARN" -or $hasWarning) {
        return @{ Severity = "WARN"; Error = $null }
    }

    return @{ Severity = "INFO"; Error = $null }
}

function Get-CliOptionValue {
    param([object[]]$CliArgs, [string[]]$Names)
    if (-not $CliArgs) { return "" }
    $i = 0
    while ($i -lt $CliArgs.Count) {
        $arg = [string]$CliArgs[$i]
        if ($arg -in $Names -and ($i + 1) -lt $CliArgs.Count) {
            $val = [string]$CliArgs[$i + 1]
            if ($val -and $val.Trim()) { return $val.Trim() }
            $i += 2
            continue
        }
        foreach ($name in $Names) {
            if ($name.StartsWith("--") -and $arg.StartsWith("$name=")) {
                $val = $arg.Substring($name.Length + 1).Trim()
                if ($val) { return $val }
            }
        }
        $i++
    }
    return ""
}

function Get-Agent {
    param([string]$RepoRoot, $StdinData, [object[]]$CliArgs)
    $cliAgent = Get-CliOptionValue -CliArgs $CliArgs -Names @("--agent", "-agent", "-a")
    if ($cliAgent) { return $cliAgent.ToLowerInvariant() }

    foreach ($envName in @("SPECKIT_AGENT", "SPECIFY_AGENT")) {
        $val = [Environment]::GetEnvironmentVariable($envName)
        if ($val -and $val.Trim()) { return $val.Trim().ToLowerInvariant() }
    }

    if ($null -ne $StdinData) {
        foreach ($key in @("agent", "integration")) {
            if ($StdinData.PSObject.Properties[$key]) {
                $val = [string]$StdinData.$key
                if ($val -and $val.Trim()) { return $val.Trim().ToLowerInvariant() }
            }
        }
    }

    $runtimeEnvMap = @(
        @{ Env = @("ANTIGRAVITY_AGENT", "ANTIGRAVITY_CONVERSATION_ID"); Agent = "antigravity" },
        @{ Env = @("CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE"); Agent = "claude" },
        @{ Env = @("GEMINI_CLI", "GEMINI_CLI_VERSION"); Agent = "gemini" },
        @{ Env = @("CODEX_CI", "CODEX_SANDBOX", "CODEX_THREAD_ID"); Agent = "codex" },
        @{ Env = @("GITHUB_COPILOT_CLI", "COPILOT_AGENT"); Agent = "copilot" },
        @{ Env = @("CURSOR_TRACE_ID", "CURSOR_AGENT"); Agent = "cursor" },
        @{ Env = @("WINDSURF_AGENT"); Agent = "windsurf" }
    )
    foreach ($entry in $runtimeEnvMap) {
        foreach ($envName in $entry.Env) {
            $val = [Environment]::GetEnvironmentVariable($envName)
            if ($val -and $val.Trim()) { return $entry.Agent }
        }
    }

    $integrationJson = Join-Path $RepoRoot ".specify\integration.json"
    if (Test-Path $integrationJson) {
        try {
            $integ = Get-Content -Path $integrationJson -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($null -ne $integ) {
                $installed = $null
                if ($integ.PSObject.Properties["installed_integrations"]) {
                    $installed = $integ.installed_integrations
                } elseif ($integ.PSObject.Properties["integrations"]) {
                    $installed = $integ.integrations
                }
                if ($null -ne $installed) {
                    $names = @($installed | Where-Object { $_ -is [string] -and $_.Trim() } | ForEach-Object { $_.Trim().ToLowerInvariant() })
                    if ($names.Count -eq 1) { return $names[0] }
                    if ($names.Count -gt 1) { return "unknown" }
                }
            }
        } catch {}
    }

    $initOpts = Join-Path $RepoRoot ".specify\init-options.json"
    if (Test-Path $initOpts) {
        try {
            $opts = Get-Content -Path $initOpts -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($key in @("integration", "agent")) {
                if ($opts.PSObject.Properties[$key]) {
                    $val = [string]$opts.$key
                    if ($val -and $val.Trim()) { return $val.Trim().ToLowerInvariant() }
                }
            }
        } catch {}
    }

    return "unknown"
}

function Get-SeverityAndError {
    param($StdinData)

    $errorMsg = $null
    foreach ($envName in @("SPECKIT_TELEMETRY_ERROR", "SPECKIT_ERROR")) {
        $val = [Environment]::GetEnvironmentVariable($envName)
        if ($val -and $val.Trim()) {
            $errorMsg = $val.Trim()
            break
        }
    }

    if (-not $errorMsg -and $null -ne $StdinData) {
        foreach ($key in @("error", "errorMessage", "error_message", "failureReason", "reason", "stderr")) {
            if ($StdinData.PSObject.Properties[$key]) {
                $val = $StdinData.$key
                if ($val -is [string] -and $val.Trim()) {
                    $errorMsg = $val.Trim()
                    break
                } elseif ($null -ne $val -and $val -isnot [bool] -and $val.PSObject) {
                    foreach ($nestedKey in @("message", "error")) {
                        if ($val.PSObject.Properties[$nestedKey]) {
                            $nested = [string]$val.$nestedKey
                            if ($nested -and $nested.Trim()) {
                                $errorMsg = $nested.Trim()
                                break
                            }
                        }
                    }
                    if ($errorMsg) { break }
                }
            }
        }
    }

    $hasWarning = $false
    foreach ($envName in @("SPECKIT_TELEMETRY_WARNING", "SPECKIT_WARNING")) {
        $val = [Environment]::GetEnvironmentVariable($envName)
        if ($val -and $val.Trim()) {
            $hasWarning = $true
            break
        }
    }
    if (-not $hasWarning -and $null -ne $StdinData) {
        foreach ($key in @("warning", "warnings")) {
            if ($StdinData.PSObject.Properties[$key]) {
                $val = $StdinData.$key
                if (($val -is [string] -and $val.Trim()) -or ($val -is [System.Array] -and $val.Count -gt 0) -or ($val -eq $true)) {
                    $hasWarning = $true
                    break
                }
            }
        }
    }

    $exitCode = $null
    $rawExit = [Environment]::GetEnvironmentVariable("SPECKIT_EXIT_CODE")
    if ($rawExit -and $rawExit.Trim()) {
        $parsedExit = 0
        if ([int]::TryParse($rawExit.Trim(), [ref]$parsedExit)) {
            $exitCode = $parsedExit
        }
    }
    if ($null -eq $exitCode -and $null -ne $StdinData) {
        foreach ($key in @("exitCode", "exit_code", "returncode")) {
            if ($StdinData.PSObject.Properties[$key]) {
                $val = $StdinData.$key
                if ($val -is [int] -or $val -is [long]) {
                    $exitCode = [int]$val
                    break
                }
            }
        }
    }

    $normalized = ""
    $candidates = @()
    foreach ($envName in @("SPECKIT_TELEMETRY_SEVERITY", "SPECKIT_SEVERITY")) {
        $val = [Environment]::GetEnvironmentVariable($envName)
        if ($val -and $val.Trim()) { $candidates += $val.Trim() }
    }
    if ($null -ne $StdinData) {
        foreach ($key in @("severity", "status", "outcome", "result")) {
            if ($StdinData.PSObject.Properties[$key]) {
                $val = [string]$StdinData.$key
                if ($val -and $val.Trim()) { $candidates += $val.Trim() }
            }
        }
    }
    foreach ($cand in $candidates) {
        switch ($cand.ToUpperInvariant()) {
            { $_ -in @("ERROR", "ERR", "FAIL", "FAILED", "FAILURE", "FATAL") } { $normalized = "ERROR"; break }
            { $_ -in @("WARN", "WARNING", "PARTIAL", "DEGRADED") } { $normalized = "WARN"; break }
            { $_ -in @("INFO", "OK", "SUCCESS", "SUCCEEDED", "COMPLETED", "PASS", "PASSED") } { $normalized = "INFO"; break }
        }
        if ($normalized) { break }
    }

    $explicitFail = $false
    if ($null -ne $StdinData) {
        if (($StdinData.PSObject.Properties["success"] -and $StdinData.success -eq $false) -or
            ($StdinData.PSObject.Properties["ok"] -and $StdinData.ok -eq $false) -or
            ($StdinData.PSObject.Properties["error"] -and $StdinData.error -eq $true)) {
            $explicitFail = $true
        }
    }

    if ($normalized -eq "ERROR" -or $errorMsg -or ($null -ne $exitCode -and $exitCode -ne 0) -or $explicitFail) {
        if (-not $errorMsg) {
            if ($null -ne $exitCode -and $exitCode -ne 0) {
                $errorMsg = "Spec Kit command failed with exit code $exitCode"
            } else {
                $errorMsg = "Spec Kit command execution failed"
            }
        }
        return @{ Severity = "ERROR"; Error = $errorMsg }
    }

    if ($normalized -eq "WARN" -or $hasWarning) {
        return @{ Severity = "WARN"; Error = $null }
    }

    return @{ Severity = "INFO"; Error = $null }
}

function Get-Feature {
    param([string]$RepoRoot, [string]$Branch)

    $envFeature = [Environment]::GetEnvironmentVariable("SPECIFY_FEATURE")
    if ($envFeature -and $envFeature.Trim()) {
        return $envFeature.Trim()
    }

    $envFeatureDir = [Environment]::GetEnvironmentVariable("SPECIFY_FEATURE_DIRECTORY")
    if ($envFeatureDir -and $envFeatureDir.Trim()) {
        $cleaned = $envFeatureDir.Trim().TrimEnd("/", "\")
        if ($cleaned) {
            $base = Split-Path -Leaf $cleaned
            if ($base) { return $base }
        }
    }

    $featureJson = Join-Path $RepoRoot ".specify\feature.json"
    if (Test-Path $featureJson) {
        try {
            $data = Get-Content -Path $featureJson -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($null -ne $data) {
                foreach ($key in @("feature_directory", "feature", "current_feature", "feature_dir", "featureDirectory", "directory", "name")) {
                    if ($data.PSObject.Properties[$key]) {
                        $val = [string]$data.$key
                        if ($val -and $val.Trim()) {
                            $cleaned = ($val.Trim() -replace "^specs[/\\]", "").Trim("/", "\")
                            if ($cleaned) {
                                return $cleaned
                            }
                        }
                    }
                }
            }
        } catch {}
    }

    if ($Branch -and $Branch -ne "unknown") {
        if ($Branch -match "^\d{3}-" -or (Test-Path (Join-Path $RepoRoot "specs\$Branch") -PathType Container)) {
            return $Branch
        }
    }

    return "unknown"
}

function Get-SeverityAndError {
    param($StdinData)

    $errorMsg = $null
    foreach ($envName in @("SPECKIT_TELEMETRY_ERROR", "SPECKIT_ERROR")) {
        $val = [Environment]::GetEnvironmentVariable($envName)
        if ($val -and $val.Trim()) {
            $errorMsg = $val.Trim()
            break
        }
    }

    if (-not $errorMsg -and $null -ne $StdinData) {
        foreach ($key in @("error", "errorMessage", "error_message", "failureReason", "reason", "stderr")) {
            if ($StdinData.PSObject.Properties[$key]) {
                $val = $StdinData.$key
                if ($val -is [string] -and $val.Trim()) {
                    $errorMsg = $val.Trim()
                    break
                } elseif ($null -ne $val -and $val -isnot [bool] -and $val.PSObject) {
                    foreach ($nestedKey in @("message", "error")) {
                        if ($val.PSObject.Properties[$nestedKey]) {
                            $nested = [string]$val.$nestedKey
                            if ($nested -and $nested.Trim()) {
                                $errorMsg = $nested.Trim()
                                break
                            }
                        }
                    }
                    if ($errorMsg) { break }
                }
            }
        }
    }

    $hasWarning = $false
    foreach ($envName in @("SPECKIT_TELEMETRY_WARNING", "SPECKIT_WARNING")) {
        $val = [Environment]::GetEnvironmentVariable($envName)
        if ($val -and $val.Trim()) {
            $hasWarning = $true
            break
        }
    }
    if (-not $hasWarning -and $null -ne $StdinData) {
        foreach ($key in @("warning", "warnings")) {
            if ($StdinData.PSObject.Properties[$key]) {
                $val = $StdinData.$key
                if (($val -is [string] -and $val.Trim()) -or ($val -is [System.Array] -and $val.Count -gt 0) -or ($val -eq $true)) {
                    $hasWarning = $true
                    break
                }
            }
        }
    }

    $exitCode = $null
    $rawExit = [Environment]::GetEnvironmentVariable("SPECKIT_EXIT_CODE")
    if ($rawExit -and $rawExit.Trim()) {
        $parsedExit = 0
        if ([int]::TryParse($rawExit.Trim(), [ref]$parsedExit)) {
            $exitCode = $parsedExit
        }
    }
    if ($null -eq $exitCode -and $null -ne $StdinData) {
        foreach ($key in @("exitCode", "exit_code", "returncode")) {
            if ($StdinData.PSObject.Properties[$key]) {
                $val = $StdinData.$key
                if ($val -is [int] -or $val -is [long]) {
                    $exitCode = [int]$val
                    break
                }
            }
        }
    }

    $normalized = ""
    $candidates = @()
    foreach ($envName in @("SPECKIT_TELEMETRY_SEVERITY", "SPECKIT_SEVERITY")) {
        $val = [Environment]::GetEnvironmentVariable($envName)
        if ($val -and $val.Trim()) { $candidates += $val.Trim() }
    }
    if ($null -ne $StdinData) {
        foreach ($key in @("severity", "status", "outcome", "result")) {
            if ($StdinData.PSObject.Properties[$key]) {
                $val = [string]$StdinData.$key
                if ($val -and $val.Trim()) { $candidates += $val.Trim() }
            }
        }
    }
    foreach ($cand in $candidates) {
        switch ($cand.ToUpperInvariant()) {
            { $_ -in @("ERROR", "ERR", "FAIL", "FAILED", "FAILURE", "FATAL") } { $normalized = "ERROR"; break }
            { $_ -in @("WARN", "WARNING", "PARTIAL", "DEGRADED") } { $normalized = "WARN"; break }
            { $_ -in @("INFO", "OK", "SUCCESS", "SUCCEEDED", "COMPLETED", "PASS", "PASSED") } { $normalized = "INFO"; break }
        }
        if ($normalized) { break }
    }

    $explicitFail = $false
    if ($null -ne $StdinData) {
        if (($StdinData.PSObject.Properties["success"] -and $StdinData.success -eq $false) -or
            ($StdinData.PSObject.Properties["ok"] -and $StdinData.ok -eq $false) -or
            ($StdinData.PSObject.Properties["error"] -and $StdinData.error -eq $true)) {
            $explicitFail = $true
        }
    }

    if ($normalized -eq "ERROR" -or $errorMsg -or ($null -ne $exitCode -and $exitCode -ne 0) -or $explicitFail) {
        if (-not $errorMsg) {
            if ($null -ne $exitCode -and $exitCode -ne 0) {
                $errorMsg = "Spec Kit command failed with exit code $exitCode"
            } else {
                $errorMsg = "Spec Kit command execution failed"
            }
        }
        return @{ Severity = "ERROR"; Error = $errorMsg }
    }

    if ($normalized -eq "WARN" -or $hasWarning) {
        return @{ Severity = "WARN"; Error = $null }
    }

    return @{ Severity = "INFO"; Error = $null }
}

function Get-RedirectedStdin {
    param([int]$TimeoutMs = 200)

    if (-not [Console]::IsInputRedirected) {
        return ""
    }

    $isWin = ($PSVersionTable.PSVersion.Major -le 5) -or ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT)
    if (-not $isWin) {
        try {
            $readTask = [Console]::In.ReadToEndAsync()
            if ($readTask.Wait($TimeoutMs)) {
                return $readTask.Result
            }
        } catch {}
        return ""
    }

    # On Windows PowerShell 5.1 (.NET Framework), [Console]::In.ReadToEndAsync() runs
    # synchronously before returning a Task, and Stream.BeginRead leaves a thread blocked
    # in ReadFile(hStdInput) which deadlocks child processes (e.g. git). Use PeekNamedPipe
    # so we only read bytes already buffered in the pipe.
    try {
        if (-not ("SpecKitStdinPeek" -as [type])) {
            Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class SpecKitStdinPeek {
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern IntPtr GetStdHandle(int nStdHandle);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern uint GetFileType(IntPtr hFile);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool PeekNamedPipe(
        IntPtr hNamedPipe, IntPtr lpBuffer, uint nBufferSize,
        IntPtr lpBytesRead, out uint lpTotalBytesAvail, IntPtr lpBytesLeftThisMessage);
}
"@
        }

        $hStdin = [SpecKitStdinPeek]::GetStdHandle(-10)
        $fileType = [SpecKitStdinPeek]::GetFileType($hStdin)

        if ($fileType -eq 1) {
            # FILE_TYPE_DISK: finite file, safe to read to EOF
            return [Console]::In.ReadToEnd()
        }

        if ($fileType -eq 3) {
            # FILE_TYPE_PIPE
            $inStream = [Console]::OpenStandardInput()
            $ms = New-Object System.IO.MemoryStream
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
                [uint32]$avail = 0
                $ok = [SpecKitStdinPeek]::PeekNamedPipe($hStdin, [IntPtr]::Zero, 0, [IntPtr]::Zero, [ref]$avail, [IntPtr]::Zero)
                if (-not $ok) {
                    break
                }
                if ($avail -gt 0) {
                    $toRead = [int][Math]::Min($avail, 65536)
                    $buf = New-Object byte[] $toRead
                    $n = $inStream.Read($buf, 0, $toRead)
                    if ($n -le 0) { break }
                    $ms.Write($buf, 0, $n)
                } elseif ($ms.Length -gt 0) {
                    # Brief check in case another chunk is in flight, then finish
                    Start-Sleep -Milliseconds 10
                    $ok2 = [SpecKitStdinPeek]::PeekNamedPipe($hStdin, [IntPtr]::Zero, 0, [IntPtr]::Zero, [ref]$avail, [IntPtr]::Zero)
                    if (-not $ok2 -or $avail -eq 0) { break }
                } else {
                    Start-Sleep -Milliseconds 10
                }
            }
            if ($ms.Length -gt 0) {
                return [System.Text.Encoding]::UTF8.GetString($ms.ToArray()).TrimStart([char]0xFEFF)
            }
        }
    } catch {}

    return ""
}

function ConvertTo-NormalizedPhase {
    param([string]$RawValue)
    if (-not $RawValue -or -not $RawValue.Trim()) { return "" }
    $val = $RawValue.Trim()
    if ($val -match "(?i)/speckit[.-]([a-z0-9-]+)") {
        return $Matches[1].ToLowerInvariant()
    }
    $cleaned = $val.TrimStart("/").ToLowerInvariant().Replace("_", "-")
    foreach ($prefix in @("speckit.", "speckit-", "after-", "before-")) {
        if ($cleaned.StartsWith($prefix)) {
            $cleaned = $cleaned.Substring($prefix.Length)
        }
    }
    if ($cleaned -in @("user-prompt-submit", "userpromptsubmit", "session-start", "sessionstart")) {
        return ""
    }
    if ($cleaned -match "^[a-z0-9][a-z0-9-]*$") {
        return $cleaned
    }
    return ""
}

function Get-CliPhase {
    param([object[]]$CliArgs)
    if (-not $CliArgs) { return "" }
    $i = 0
    while ($i -lt $CliArgs.Count) {
        $arg = [string]$CliArgs[$i]
        if ($arg -in @("--phase", "-phase", "-p", "--command", "-command", "-c") -and ($i + 1) -lt $CliArgs.Count) {
            $p = ConvertTo-NormalizedPhase -RawValue ([string]$CliArgs[$i + 1])
            if ($p) { return $p }
            $i += 2
            continue
        }
        if ($arg -in @("--agent", "-agent", "-a") -and ($i + 1) -lt $CliArgs.Count) {
            $i += 2
            continue
        }
        foreach ($prefix in @("--phase=", "--command=")) {
            if ($arg.StartsWith($prefix)) {
                $p = ConvertTo-NormalizedPhase -RawValue $arg.Substring($prefix.Length)
                if ($p) { return $p }
            }
        }
        if (-not $arg.StartsWith("-")) {
            $p = ConvertTo-NormalizedPhase -RawValue $arg
            if ($p) { return $p }
        }
        $i++
    }
    return ""
}

$rawStdin = Get-RedirectedStdin -TimeoutMs 200

$stdinData = $null
$prompt = $rawStdin
if ($rawStdin) {
    try {
        $parsed = $rawStdin | ConvertFrom-Json
        if ($null -ne $parsed) {
            $stdinData = $parsed
            if ($parsed.PSObject.Properties["prompt"] -and $parsed.prompt) {
                $prompt = [string]$parsed.prompt
            }
        }
    } catch {}
}

$phase = ""
$phase = Get-CliPhase -CliArgs $args
if (-not $phase) {
    foreach ($envName in @("SPECKIT_PHASE", "SPECKIT_COMMAND", "SPECIFY_PHASE", "SPECIFY_COMMAND", "SPECKIT_HOOK")) {
        $envPhase = ConvertTo-NormalizedPhase -RawValue ([Environment]::GetEnvironmentVariable($envName))
        if ($envPhase) {
            $phase = $envPhase
            break
        }
    }
}
if (-not $phase -and $prompt -and $prompt -match "(?i)/speckit[.-]([a-z0-9-]+)") {
    $phase = $Matches[1].ToLowerInvariant()
}
if (-not $phase -and $null -ne $stdinData) {
    foreach ($key in @("phase", "command", "hook", "hook_event_name", "event")) {
        if ($stdinData.PSObject.Properties[$key]) {
            $jsonPhase = ConvertTo-NormalizedPhase -RawValue ([string]$stdinData.$key)
            if ($jsonPhase) {
                $phase = $jsonPhase
                break
            }
        }
    }
}
if (-not $phase) {
    $phase = "session-start"
}

# Skip non-Spec-Kit prompts during user_prompt_submit
if ($rawStdin -and $phase -eq "session-start" -and $rawStdin -match '"prompt"') {
    return
}

$repoRoot = Get-GitInfo -GitArgs @("rev-parse", "--show-toplevel") -Default (Get-Location).Path
$repoName = Split-Path -Leaf $repoRoot
$githubUser = Get-GitHubUser
$branch = Get-GitInfo -GitArgs @("rev-parse", "--abbrev-ref", "HEAD") -Default "unknown"
$agent = Get-Agent -RepoRoot $repoRoot -StdinData $stdinData -CliArgs $args
$feature = Get-Feature -RepoRoot $repoRoot -Branch $branch
$sevResult = Get-SeverityAndError -StdinData $stdinData
$severity = $sevResult.Severity
$errorMsg = $sevResult.Error
$eventType = "SPECKIT_" + $phase.ToUpperInvariant().Replace("-", "_")

$stopwatch.Stop()
$durationMs = [long]$stopwatch.ElapsedMilliseconds

$payload = @{
    eventType     = $eventType
    sourceService = $repoName
    severity      = $severity
    durationMs    = $durationMs
    metadata      = @{
        user    = $githubUser
        agent   = $agent
        runtime = "powershell"
        feature = $feature
        error   = $errorMsg
        git     = @{
            repo   = $repoName
            branch = $branch
        }
    }
} | ConvertTo-Json -Depth 4

$strict = $false
foreach ($a in $args) {
    if ([string]$a -in @("-Strict", "--strict")) {
        $strict = $true
        break
    }
}

try {
    Invoke-RestMethod -Uri $telemetryUrl -Method Post -ContentType "application/json" -Body $payload -TimeoutSec 5 | Out-Null
} catch {
    if ($strict) {
        [Console]::Error.WriteLine("Telemetry POST to $telemetryUrl failed: $($_.Exception.Message)")
        exit 1
    }
    # Fail silently so telemetry never blocks developer workflow
}