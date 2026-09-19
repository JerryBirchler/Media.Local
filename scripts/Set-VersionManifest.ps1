<#
.SYNOPSIS
    Reconciles every repo in version-manifest.json to its targetRef, then writes back what's
    actually on disk afterward.

.DESCRIPTION
    For each repository entry with a non-null targetRef:
      1. Skipped (with a warning), not touched, if `git status --porcelain` shows uncommitted
         changes -- this never discards work. Pass -Force to check out anyway for a specific
         run; there is no "auto-stash" mode, since a stash created here and never reconciled
         back is its own kind of silent state drift.
      2. git fetch --tags, then git checkout <targetRef> -- detaches HEAD when targetRef is a
         tag or commit rather than a branch, which is the expected/normal case when pinning a
         regression-test target.
      3. git submodule update --init --recursive, only for repos with a .gitmodules file.
      4. Re-reads the repo's actual branch/commit/tag, and -- for repos with
         hasFourNodeVersioning true -- VersionMajor/VersionMinor straight from the checked-out
         csproj (not trusted from the manifest's old value, since an older/newer commit could
         have a different Major.Minor) plus BugfixNumber.txt/ReleaseNumber.txt, composing the
         full four-node version string the same way Media.Api/Media.Worker's own
         ComposeFileVersion MSBuild target does.
    The manifest is rewritten in place with the refreshed current* fields and generatedAtUtc,
    plus a summary table printed to the console. One repo failing (bad targetRef, missing path)
    does not stop the others from being processed.

.EXAMPLE
    .\Set-VersionManifest.ps1
.EXAMPLE
    .\Set-VersionManifest.ps1 -ManifestPath D:\projects\Media.Local\version-manifest.json -Force
#>
param(
    [string]$ManifestPath = (Join-Path $PSScriptRoot "..\version-manifest.json"),
    [switch]$Force
)

$ErrorActionPreference = "Stop"

# `git describe --tags --exact-match` (below) exits non-zero whenever HEAD isn't exactly on a
# tag -- an expected, routine outcome here, not an error. PowerShell 7.2+'s native-command error
# handling reacts to that exit code even with 2>$null redirecting the stream, turning it into a
# terminating exception under $ErrorActionPreference = "Stop". This script already checks
# $LASTEXITCODE explicitly wherever a git command's failure actually matters, so it doesn't need
# PowerShell's own native-command error promotion on top of that.
$PSNativeCommandUseErrorActionPreference = $false

if (-not (Test-Path -LiteralPath $ManifestPath)) {
    throw "Manifest not found: $ManifestPath"
}

$manifest = Get-Content -LiteralPath $ManifestPath -Raw | ConvertFrom-Json

$summary = foreach ($repo in $manifest.repositories) {
    if ([string]::IsNullOrWhiteSpace($repo.targetRef)) {
        Write-Host "$($repo.name): no targetRef set, skipping."
        [PSCustomObject]@{ Name = $repo.name; Status = "Skipped (no targetRef)" }
        continue
    }

    if (-not (Test-Path -LiteralPath $repo.path -PathType Container)) {
        Write-Warning "$($repo.name): path not found, skipping: $($repo.path)"
        [PSCustomObject]@{ Name = $repo.name; Status = "Skipped (path not found)" }
        continue
    }

    Push-Location -LiteralPath $repo.path
    try {
        $dirty = git status --porcelain
        if ($dirty -and -not $Force) {
            Write-Warning "$($repo.name): has uncommitted changes, skipping (rerun with -Force to override -- this will not stash or discard anything, it proceeds straight to checkout)."
            [PSCustomObject]@{ Name = $repo.name; Status = "Skipped (dirty working tree)" }
            continue
        }

        Write-Host "$($repo.name): fetching..."
        git fetch --tags --quiet 2>&1 | Out-Null

        Write-Host "$($repo.name): checking out $($repo.targetRef)..."
        git checkout --quiet $repo.targetRef 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Write-Warning "$($repo.name): checkout of '$($repo.targetRef)' failed."
            [PSCustomObject]@{ Name = $repo.name; Status = "Failed (checkout error)" }
            continue
        }

        if (Test-Path -LiteralPath ".gitmodules") {
            Write-Host "$($repo.name): updating submodules..."
            git submodule update --init --recursive --quiet 2>&1 | Out-Null
        }

        $repo.currentBranch = (git rev-parse --abbrev-ref HEAD).Trim()
        $repo.currentCommit = (git rev-parse --short HEAD).Trim()
        $commitDate = (git log -1 --format=%cI).Trim()
        $repo.currentCommitDateUtc = ([DateTimeOffset]::Parse($commitDate)).ToUniversalTime().ToString("o")

        # `git tag --points-at HEAD` returns empty output (exit 0) rather than a non-zero exit
        # when HEAD has no tag -- unlike `git describe --exact-match`, which exits non-zero for
        # that routine case and triggers a terminating error under PowerShell 7.2+'s native-
        # command error handling even with 2>$null redirecting the stream. This sidesteps that
        # on both PowerShell 5.1 and 7+ instead of relying on $PSNativeCommandUseErrorActionPreference,
        # which only exists in 7.2+.
        $tagsAtHead = git tag --points-at HEAD
        $repo.currentTag = if ($tagsAtHead) { ($tagsAtHead | Select-Object -First 1).Trim() } else { $null }

        if ($repo.hasFourNodeVersioning) {
            $projectDir = Join-Path $repo.path $repo.name
            $csprojPath = Join-Path $projectDir "$($repo.name).csproj"
            $bugfixPath = Join-Path $projectDir "BugfixNumber.txt"
            $releasePath = Join-Path $projectDir "ReleaseNumber.txt"

            $csprojText = Get-Content -LiteralPath $csprojPath -Raw
            $major = if ($csprojText -match '<VersionMajor>(\d+)</VersionMajor>') { [int]$Matches[1] } else { 0 }
            $minor = if ($csprojText -match '<VersionMinor>(\d+)</VersionMinor>') { [int]$Matches[1] } else { 0 }
            $bugfix = if (Test-Path -LiteralPath $bugfixPath) { [int](Get-Content -LiteralPath $bugfixPath -Raw).Trim() } else { 0 }
            $build = if (Test-Path -LiteralPath $releasePath) { [int](Get-Content -LiteralPath $releasePath -Raw).Trim() } else { 0 }

            $repo.currentSemanticVersion = [PSCustomObject]@{ major = $major; minor = $minor; bugfix = $bugfix }
            $repo.currentBuildNumber = $build
            $repo.currentVersionString = "$major.$minor.$bugfix.$build"
        }

        [PSCustomObject]@{ Name = $repo.name; Status = "OK -> $($repo.currentCommit) ($($repo.currentBranch))" }
    }
    catch {
        Write-Warning "$($repo.name): unexpected error, skipping: $($_.Exception.Message)"
        [PSCustomObject]@{ Name = $repo.name; Status = "Failed (unexpected error)" }
    }
    finally {
        Pop-Location
    }
}

$manifest.generatedAtUtc = (Get-Date).ToUniversalTime().ToString("o")
$manifest | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $ManifestPath

Write-Host ""
$summary | Format-Table -AutoSize
