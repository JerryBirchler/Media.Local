<#
.SYNOPSIS
    Dumps every secret in one Infisical environment to a self-describing JSON file.

.DESCRIPTION
    `infisical export --format=json` returns an array of secret-metadata objects (key, value,
    workspace, secretPath, version, ...). This flattens that down to a plain { "KEY": "value" }
    object under a Secrets property -- easy to read, diff, and hand-edit -- and wraps it with the
    Domain/ProjectId/Environment/ClientId this run itself already used to reach Infisical, so the
    file is a self-describing reference of where it came from, not just an opaque secret dump.
    ClientSecret is never included. Written to -OutputPath.

    On failure to reach Infisical, the existing -OutputPath is left untouched rather than being
    overwritten with a partial/empty result.

    -ClientId / -ClientSecret (optional) authenticate via Universal Auth for this one invocation
    only -- the same technique this repo's other Infisical scripts (Expand-AppSettings.ps1,
    Media.Docker's Expand-Templates.ps1) already use. `infisical export` has no
    --client-id/--client-secret of its own (only --token), so this runs
    `infisical login --method=universal-auth --plain` once to mint a token, then passes that
    token straight to `export --token=...`. Nothing here reads or writes a persisted login
    session file or OS keyring. Omit both to fall back to an already-persisted CLI session
    instead.

.EXAMPLE
    .\Export-InfisicalSecrets.ps1 -Domain http://192.168.8.32:8088 -ProjectId 838fbf0f-4227-4524-afd6-db4235d49247 `
        -Env local -OutputPath .\secrets.local.json -ClientId <id> -ClientSecret <secret>
#>
param(
    [Parameter(Mandatory)] [string]$Domain,
    [Parameter(Mandatory)] [string]$ProjectId,
    [Parameter(Mandatory)] [string]$Env,
    [Parameter(Mandatory)] [string]$OutputPath,
    [string]$ClientId,
    [string]$ClientSecret
)

$ErrorActionPreference = "Stop"

# Bare "infisical" resolves ambiguously on Windows (Get-Command finds infisical.ps1, infisical.cmd,
# and the extensionless native binary itself, all installed side by side by npm) -- calling ".cmd"
# explicitly there sidesteps that, while WSL2/Linux only ever has the bare, extensionless name.
# $IsWindows doesn't exist in Windows PowerShell 5.1 (only PowerShell 7+), so it silently reads as
# $null/falsy there and picks the wrong branch -- $env:OS is a real Windows-set env var present in
# both PowerShell editions, so it works on 5.1 too.
$infisicalCmd = if ($env:OS -eq "Windows_NT") { "infisical.cmd" } else { "infisical" }

$exportArgs = @("--domain=$Domain", "--projectId=$ProjectId", "--env=$Env", "--format=json")

if ($ClientId -and $ClientSecret) {
    Write-Host "Authenticating via Universal Auth for this run only (no login session used)."
    $token = & $infisicalCmd login --method=universal-auth --client-id=$ClientId --client-secret=$ClientSecret --domain=$Domain --plain --silent
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($token)) {
        throw "Universal Auth login failed (exit $LASTEXITCODE); leaving '$OutputPath' untouched."
    }
    $exportArgs += "--token=$token"
}

$json = & $infisicalCmd export @exportArgs
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($json)) {
    throw "infisical export failed (exit $LASTEXITCODE) or returned no secrets; leaving '$OutputPath' untouched."
}

$secrets = $json | ConvertFrom-Json

$flat = [ordered]@{}
foreach ($secret in ($secrets | Sort-Object -Property key)) {
    $flat[$secret.key] = [string]$secret.value
}

$output = [ordered]@{
    Domain        = $Domain
    ProjectId     = $ProjectId
    Environment   = $Env
    ClientId      = $ClientId
    ExportedAtUtc = (Get-Date).ToUniversalTime().ToString("o")
    Secrets       = $flat
}

$output | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $OutputPath
Write-Host "Wrote $($flat.Count) secret(s) from env '$Env' to $OutputPath"
