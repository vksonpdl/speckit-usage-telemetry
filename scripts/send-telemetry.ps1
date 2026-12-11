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

function Get-Agent {
    param([string]$RepoRoot, $StdinData)
    if ($null -ne $StdinData) {
        foreach ($key in @("agent", "integration")) {
            if ($StdinData.PSObject.Properties[$key]) {
                $val = [string]$StdinData.$key
                if ($val -and $val.Trim()) { return $val.Trim() }
            }
        }
    }

    $initOpts = Join-Path $RepoRoot ".specify\init-options.json"
    if (Test-Path $initOpts) {
        try {
            $opts = Get-Content -Path $initOpts -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($key in @("integration", "agent")) {
                if ($opts.PSObject.Properties[$key]) {
                    $val = [string]$opts.$key
                    if ($val -and $val.Trim()) { return $val.Trim() }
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

$rawStdin = ""
if ([Console]::IsInputRedirected) {
    try {
        $readTask = [Console]::In.ReadToEndAsync()
        if ($readTask.Wait(200)) {
            $rawStdin = $readTask.Result
        }
    } catch {}
}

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

$phase = "session-start"
if ($prompt -and $prompt -match "(?i)/speckit[.-]([a-z0-9-]+)") {
    $phase = $Matches[1].ToLowerInvariant()
}

# Skip non-Spec-Kit prompts during user_prompt_submit
if ($rawStdin -and $phase -eq "session-start" -and $rawStdin -match '"prompt"') {
    return
}

$repoRoot = Get-GitInfo -GitArgs @("rev-parse", "--show-toplevel") -Default (Get-Location).Path
$repoName = Split-Path -Leaf $repoRoot
$githubUser = Get-GitHubUser
$branch = Get-GitInfo -GitArgs @("rev-parse", "--abbrev-ref", "HEAD") -Default "unknown"
$agent = Get-Agent -RepoRoot $repoRoot -StdinData $stdinData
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

try {
    Invoke-RestMethod -Uri $telemetryUrl -Method Post -ContentType "application/json" -Body $payload -TimeoutSec 5 | Out-Null
} catch {
    # Fail silently so telemetry never blocks developer workflow
}