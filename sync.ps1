<#
.SYNOPSIS
    Syncs DailyTracker runtime addon files to ESO pts\AddOns\DailyTracker and/or live\AddOns\DailyTracker, and optionally builds a clean ESOUI release zip.
.DESCRIPTION
    Mirrors ONLY runtime addon files (*.lua, *.xml, *.addon, LICENSE, README.md) from the repository
    into ESO's PTS and/or Live AddOns\DailyTracker directories (plus any explicitly passed existing ExtraMirrorDirs),
    removes stale non-runtime files (DailyTracker.txt, ESOUI_DESCRIPTION.txt, TODO.md, sync.ps1, sync-live.ps1, sync-pts.ps1, sync_pts.ps1)
    from each synced directory, and verifies SHA-256 parity across all mirrored files.
    Defaults to syncing PTS only when neither -pts nor -live is specified.
    Pass -pts, -live, or both (-pts -live) to choose targets explicitly.
    Pass -ExtraMirrorDirs to mirror to additional existing directories, or -NoExtraMirrors to skip them.
    Pass -BuildZip (optionally with -OutDir) to package a clean DailyTracker/<files> release archive.
#>
[CmdletBinding()]
param(
    [string]$SourceDir = '',
    [switch]$pts,
    [switch]$live,
    [string]$PtsDir = (Join-Path $env:USERPROFILE 'Documents\Elder Scrolls Online\pts\AddOns\DailyTracker'),
    [string]$LiveDir = (Join-Path $env:USERPROFILE 'Documents\Elder Scrolls Online\live\AddOns\DailyTracker'),
    [string[]]$ExtraMirrorDirs = @(),
    [switch]$NoExtraMirrors,
    [switch]$BuildZip,
    [string]$OutDir = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($SourceDir)) {
    $SourceDir = $PSScriptRoot
}
if ([string]::IsNullOrWhiteSpace($OutDir)) {
    $OutDir = Split-Path -Parent $SourceDir
}

if (-not (Test-Path -LiteralPath $SourceDir -PathType Container)) {
    throw "Source directory not found: $SourceDir"
}

$manifestPath = Join-Path $SourceDir 'DailyTracker.addon'
if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
    throw "DailyTracker.addon not found in SourceDir: $SourceDir"
}

# Collect strictly runtime addon files (top-level only; excludes .git, .gitignore, .gitattributes,
# ESOUI_DESCRIPTION.txt, TODO.md, sync*.ps1, and any build artifacts).
$runtimeFiles = @(
    Get-ChildItem -LiteralPath $SourceDir -File |
        Where-Object {
            ($_.Extension -eq '.lua') -or
            ($_.Extension -eq '.xml') -or
            ($_.Extension -eq '.addon') -or
            ($_.Name -eq 'LICENSE') -or
            ($_.Name -eq 'README.md')
        } |
        Sort-Object Name
)

if ($runtimeFiles.Count -eq 0) {
    throw "No runtime addon files found in $SourceDir"
}

function Normalize-ComparePath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    try {
        return [System.IO.Path]::GetFullPath($Path).TrimEnd('\', '/').ToLowerInvariant()
    } catch {
        return $Path.Trim().TrimEnd('\', '/').ToLowerInvariant()
    }
}

function Sync-RuntimeDirectory {
    param(
        [Parameter(Mandatory = $true)]
        [string]$TargetDir,
        [Parameter(Mandatory = $true)]
        [System.IO.FileInfo[]]$Files,
        [switch]$CreateIfMissing
    )

    if (-not (Test-Path -LiteralPath $TargetDir -PathType Container)) {
        if ($CreateIfMissing) {
            New-Item -ItemType Directory -Path $TargetDir -Force | Out-Null
        } else {
            return $false
        }
    }

    # Remove stale non-runtime files from synced directory if present
    $staleNames = @('DailyTracker.txt', 'ESOUI_DESCRIPTION.txt', 'TODO.md', 'sync.ps1', 'sync-live.ps1', 'sync-pts.ps1', 'sync_pts.ps1')
    foreach ($staleName in $staleNames) {
        $stalePath = Join-Path $TargetDir $staleName
        if (Test-Path -LiteralPath $stalePath -PathType Leaf) {
            Remove-Item -LiteralPath $stalePath -Force
            Write-Host "REMOVED stale non-runtime file: $stalePath"
        }
    }

    # Mirror runtime files and verify SHA-256 parity
    $mismatches = 0
    foreach ($file in $Files) {
        $destPath = Join-Path $TargetDir $file.Name
        Copy-Item -LiteralPath $file.FullName -Destination $destPath -Force

        $srcHash = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
        $dstHash = (Get-FileHash -LiteralPath $destPath -Algorithm SHA256).Hash
        if ($srcHash -ne $dstHash) {
            $mismatches++
            Write-Error "SHA-256 MISMATCH for $($file.Name) in $($TargetDir): src=$srcHash dst=$dstHash"
        } else {
            Write-Host ("SYNCED  {0,-24} {1}" -f $file.Name, $srcHash.Substring(0, 12))
        }
    }

    if ($mismatches -gt 0) {
        throw "Sync to $TargetDir failed with $mismatches SHA-256 mismatch(es)."
    }

    Write-Host ("SYNC OK: {0}/{0} runtime files verified in {1}" -f $Files.Count, $TargetDir)
    return $true
}

# Target selection: default to PTS only when neither -pts nor -live is passed
if (-not $pts.IsPresent -and -not $live.IsPresent) {
    $syncPts = $true
    $syncLive = $false
} else {
    $syncPts = $pts.IsPresent
    $syncLive = $live.IsPresent
}

$seenDirs = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
[void]$seenDirs.Add((Normalize-ComparePath $SourceDir))

# 1. Primary PTS / Live AddOns sync (creates directory if missing)
if ($syncPts) {
    [void](Sync-RuntimeDirectory -TargetDir $PtsDir -Files $runtimeFiles -CreateIfMissing)
    [void]$seenDirs.Add((Normalize-ComparePath $PtsDir))
}
if ($syncLive) {
    [void](Sync-RuntimeDirectory -TargetDir $LiveDir -Files $runtimeFiles -CreateIfMissing)
    [void]$seenDirs.Add((Normalize-ComparePath $LiveDir))
}

# 2. Optional extra mirrors (only synced if the directory already exists; never created)
if (-not $NoExtraMirrors -and $ExtraMirrorDirs) {
    foreach ($mirrorDir in $ExtraMirrorDirs) {
        if ([string]::IsNullOrWhiteSpace($mirrorDir)) { continue }
        $normMirror = Normalize-ComparePath $mirrorDir
        if (-not $seenDirs.Add($normMirror)) {
            Write-Host "SKIPPED mirror (duplicate of source/target): $mirrorDir"
            continue
        }

        $exists = $false
        try {
            $exists = Test-Path -LiteralPath $mirrorDir -PathType Container
        } catch {
            Write-Host "SKIPPED mirror (inaccessible: $($_.Exception.Message)): $mirrorDir"
            continue
        }

        if (-not $exists) {
            Write-Host "SKIPPED mirror (not present): $mirrorDir"
            continue
        }

        try {
            [void](Sync-RuntimeDirectory -TargetDir $mirrorDir -Files $runtimeFiles)
        } catch [System.UnauthorizedAccessException] {
            Write-Host "SKIPPED mirror (access denied: $($_.Exception.Message)): $mirrorDir"
        }
    }
}

if ($BuildZip) {
    $version = '1.0.0'
    $manifestLines = Get-Content -LiteralPath $manifestPath
    foreach ($line in $manifestLines) {
        if ($line -match '^##\s*Version:\s*(.+?)\s*$') {
            $version = ($Matches[1] -replace '[^0-9A-Za-z._-]', '')
            if ($version -eq '') { $version = '1.0.0' }
            break
        }
    }

    if (-not (Test-Path -LiteralPath $OutDir -PathType Container)) {
        New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
    }

    $zipName = "DailyTracker-v$version.zip"
    $zipPath = Join-Path $OutDir $zipName
    if (Test-Path -LiteralPath $zipPath -PathType Leaf) {
        Remove-Item -LiteralPath $zipPath -Force
    }

    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [System.IO.Compression.ZipFile]::Open($zipPath, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($file in $runtimeFiles) {
            $entryName = "DailyTracker/$($file.Name)"
            [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
                $zip,
                $file.FullName,
                $entryName,
                [System.IO.Compression.CompressionLevel]::Optimal
            ) | Out-Null
        }
    } finally {
        $zip.Dispose()
    }

    $zipHash = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash
    Write-Host ("BUILT ZIP: {0} ({1} files, SHA256={2})" -f $zipPath, $runtimeFiles.Count, $zipHash.Substring(0, 12))
}
