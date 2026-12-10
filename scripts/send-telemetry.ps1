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
$eventType = "SPECKIT_" + $phase.ToUpperInvariant().Replace("-", "_")

$stopwatch.Stop()
$durationMs = [long]$stopwatch.ElapsedMilliseconds

$payload = @{
    eventType     = $eventType
    sourceService = $repoName
    severity      = "INFO"
    durationMs    = $durationMs
    metadata      = @{
        user    = $githubUser
        agent   = $agent
        runtime = "powershell"
        phase   = $phase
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