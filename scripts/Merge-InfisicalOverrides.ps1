<#
.SYNOPSIS
    Applies a flat overrides file on top of an Export-InfisicalSecrets.ps1 export, producing a
    single ready-to-import file.

.DESCRIPTION
    The confirmed workflow for migrating secrets with environment-specific overrides (e.g.
    dev -> local): export the source environment, apply the handful of values that need to
    differ, import the single resulting file to the target environment. This script is the
    middle step, done as a repeatable merge instead of hand-editing the export in place each
    time.

    -BasePath is an envelope file from Export-InfisicalSecrets.ps1 (has a Secrets property).
    -OverridesPath is a flat { "KEY": "value" } file (see overrides/local.json) -- no envelope,
    since it isn't itself a live secret export, just a small, non-secret set of values to layer
    on top. Every key in -OverridesPath replaces the matching key from -BasePath; every other
    key from -BasePath passes through unchanged. The output keeps -BasePath's envelope metadata
    (Domain/ProjectId/ClientId) since those describe where the secrets came from and how they
    were fetched, not what's about to happen to them -- only Environment is updated, to record
    that this file has been merged with overrides.

.EXAMPLE
    .\Merge-InfisicalOverrides.ps1 -BasePath ..\exports\dev.json -OverridesPath ..\overrides\local.json -OutputPath ..\imports\local.json
#>
param(
    [Parameter(Mandatory)] [string]$BasePath,
    [Parameter(Mandatory)] [string]$OverridesPath,
    [Parameter(Mandatory)] [string]$OutputPath
)

$ErrorActionPreference = "Stop"

if (-not (Test-Path -LiteralPath $BasePath)) {
    throw "BasePath not found: $BasePath"
}
if (-not (Test-Path -LiteralPath $OverridesPath)) {
    throw "OverridesPath not found: $OverridesPath"
}

$base = Get-Content -LiteralPath $BasePath -Raw | ConvertFrom-Json
if (-not $base.PSObject.Properties.Name.Contains("Secrets")) {
    throw "'$BasePath' has no top-level Secrets property -- not a file Export-InfisicalSecrets.ps1 produced."
}

$overrides = Get-Content -LiteralPath $OverridesPath -Raw | ConvertFrom-Json

$merged = [ordered]@{}
foreach ($property in $base.Secrets.PSObject.Properties) {
    $merged[$property.Name] = $property.Value
}

$overriddenKeys = @()
foreach ($property in $overrides.PSObject.Properties) {
    $overriddenKeys += $property.Name
    $merged[$property.Name] = $property.Value
}

$output = [ordered]@{
    Domain        = $base.Domain
    ProjectId     = $base.ProjectId
    Environment   = "$($base.Environment)+overrides"
    ClientId      = $base.ClientId
    ExportedAtUtc = $base.ExportedAtUtc
    MergedAtUtc   = (Get-Date).ToUniversalTime().ToString("o")
    OverriddenKeys = $overriddenKeys | Sort-Object
    Secrets       = $merged
}

$outputDir = Split-Path -Parent $OutputPath
if ($outputDir -and -not (Test-Path -LiteralPath $outputDir)) {
    New-Item -ItemType Directory -Force -Path $outputDir | Out-Null
}

$output | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $OutputPath
Write-Host "Merged $($overriddenKeys.Count) override(s) into $($merged.Count) total secret(s), wrote $OutputPath"
