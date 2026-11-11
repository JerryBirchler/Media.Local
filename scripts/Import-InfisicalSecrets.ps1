<#
.SYNOPSIS
    Writes every key/value pair from a flat JSON file into one Infisical environment.

.DESCRIPTION
    Reads the Secrets property of the file Export-InfisicalSecrets.ps1 produces and calls
    `infisical secrets set KEY=value ...` once for the whole batch, so migrating a secret set
    from one environment to another (e.g. host to local) is a single round trip instead of
    hand-typing each value.

    The file's own recorded Domain/ProjectId/Environment/ClientId are provenance only -- where
    the secrets came FROM -- and are never used as a default for where this writes TO. The
    target environment is always this script's own -Env, -Domain, -ProjectId, so an import can
    deliberately land in a different environment (or even a different project) than the one the
    file was exported from -- that's the whole point of a dev-to-local migration.

    Existing secrets with the same key are overwritten; anything already in the target
    environment but absent from -InputPath is left alone (this is an upsert, not a mirror/sync).

    -ClientId / -ClientSecret (optional) authenticate via Universal Auth for this one invocation
    only -- same technique as Export-InfisicalSecrets.ps1 and this repo's other Infisical
    scripts. Omit both to fall back to an already-persisted CLI session instead.

.EXAMPLE
    .\Import-InfisicalSecrets.ps1 -Domain http://192.168.8.32:8088 -ProjectId 838fbf0f-4227-4524-afd6-db4235d49247 `
        -Env local -InputPath .\secrets.local.json -ClientId <id> -ClientSecret <secret>
#>
param(
    [Parameter(Mandatory)] [string]$Domain,
    [Parameter(Mandatory)] [string]$ProjectId,
    [Parameter(Mandatory)] [string]$Env,
    [Parameter(Mandatory)] [string]$InputPath,
    [string]$ClientId,
    [string]$ClientSecret
)

$ErrorActionPreference = "Stop"

if (-not (Test-Path -LiteralPath $InputPath)) {
    throw "InputPath not found: $InputPath"
}

$parsed = Get-Content -LiteralPath $InputPath -Raw | ConvertFrom-Json
if (-not $parsed.PSObject.Properties.Name.Contains("Secrets")) {
    throw "'$InputPath' has no top-level Secrets property -- not a file Export-InfisicalSecrets.ps1 produced."
}

$pairs = $parsed.Secrets.PSObject.Properties | ForEach-Object { "$($_.Name)=$($_.Value)" }

if ($pairs.Count -eq 0) {
    Write-Host "No secrets found in $InputPath; nothing to do."
    exit 0
}

# Bare "infisical" resolves ambiguously on Windows (Get-Command finds infisical.ps1, infisical.cmd,
# and the extensionless native binary itself, all installed side by side by npm) -- calling ".cmd"
# explicitly there sidesteps that, while WSL2/Linux only ever has the bare, extensionless name.
# $IsWindows doesn't exist in Windows PowerShell 5.1 (only PowerShell 7+), so it silently reads as
# $null/falsy there and picks the wrong branch -- $env:OS is a real Windows-set env var present in
# both PowerShell editions, so it works on 5.1 too.
$infisicalCmd = if ($env:OS -eq "Windows_NT") { "infisical.cmd" } else { "infisical" }

$setArgs = @($pairs) + @("--domain=$Domain", "--projectId=$ProjectId", "--env=$Env", "--silent")

if ($ClientId -and $ClientSecret) {
    Write-Host "Authenticating via Universal Auth for this run only (no login session used)."
    $token = & $infisicalCmd login --method=universal-auth --client-id=$ClientId --client-secret=$ClientSecret --domain=$Domain --plain --silent
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($token)) {
        throw "Universal Auth login failed (exit $LASTEXITCODE); no secrets were written."
    }
    $setArgs += "--token=$token"
}

& $infisicalCmd secrets set @setArgs
if ($LASTEXITCODE -ne 0) {
    throw "infisical secrets set failed (exit $LASTEXITCODE)."
}

Write-Host "Wrote $($pairs.Count) secret(s) from $InputPath to env '$Env'"
