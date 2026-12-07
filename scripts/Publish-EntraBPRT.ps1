# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 J. Ammann & A. Tuor
# AI Disclosure: 0rwx.com AI:W (https://0rwx.com)

<#
.SYNOPSIS
    Validates, tests, packages, and publishes the EntraBPRT module to the PowerShell Gallery.

.DESCRIPTION
    Performs an end-to-end release pipeline for EntraBPRT:
      1. Validates EntraBPRT/EntraBPRT.psd1 with Test-ModuleManifest and verifies every FileList entry.
      2. Runs tests/EntraBPRT.Tests.ps1 (unless -SkipTests is specified).
      3. Stages only the manifest-declared module files into dist/staging/EntraBPRT/ (avoiding stray files).
      4. Builds release artifacts in dist/:
           - EntraBPRT.<version>.nupkg  (PowerShell Gallery NuGet package, via PSResourceGet)
           - EntraBPRT-<version>.zip    (Azure Automation manual upload archive)
      5. Unless -PackageOnly is set, publishes the package to the target repository (default: PSGallery)
         using Microsoft.PowerShell.PSResourceGet (Publish-PSResource) with automatic fallback to
         PowerShellGet (Publish-Module).

    Supports -WhatIf and -Confirm for safe dry-runs before pushing to PSGallery.

.PARAMETER ApiKey
    PowerShell Gallery (or NuGet feed) API key. If omitted, reads $env:PSGALLERY_API_KEY.
    Not required when -PackageOnly is specified.

.PARAMETER Repository
    Target PowerShell repository name (default: 'PSGallery').

.PARAMETER OutputPath
    Output directory for staged files and release artifacts (default: '<repo>/dist').

.PARAMETER PackageOnly
    Validate, test, stage, and build dist/ release artifacts (.nupkg and .zip) without publishing.

.PARAMETER SkipTests
    Skip running tests/EntraBPRT.Tests.ps1 before packaging.

.PARAMETER Force
    Overwrite existing release artifacts in -OutputPath.

.EXAMPLE
    # Dry-run: run tests, build .nupkg + .zip in ./dist, do NOT upload
    ./scripts/Publish-EntraBPRT.ps1 -PackageOnly

.EXAMPLE
    # Preview the PSGallery publish step without uploading
    $env:PSGALLERY_API_KEY = '<your-api-key>'
    ./scripts/Publish-EntraBPRT.ps1 -WhatIf

.EXAMPLE
    # Publish to PowerShell Gallery using $env:PSGALLERY_API_KEY
    ./scripts/Publish-EntraBPRT.ps1

.EXAMPLE
    # Publish to a private repository with an explicit API key
    ./scripts/Publish-EntraBPRT.ps1 -Repository 'InternalFeed' -ApiKey $myKey
#>

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
[OutputType([pscustomobject])]
param(
    [Parameter()]
    [string]$ApiKey = $env:PSGALLERY_API_KEY,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$Repository = 'PSGallery',

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$OutputPath,

    [Parameter()]
    [switch]$PackageOnly,

    [Parameter()]
    [switch]$SkipTests,

    [Parameter()]
    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Path $PSScriptRoot -Parent
$moduleSourceDir = Join-Path -Path $repoRoot -ChildPath 'EntraBPRT'
$manifestPath = Join-Path -Path $moduleSourceDir -ChildPath 'EntraBPRT.psd1'
$testsPath = Join-Path -Path $repoRoot -ChildPath 'tests/EntraBPRT.Tests.ps1'

if ([string]::IsNullOrWhiteSpace($OutputPath)) {
    $OutputPath = Join-Path -Path $repoRoot -ChildPath 'dist'
}

# ------------------------------------------------------------------------------
# 1. Validate module manifest & FileList hygiene
# ------------------------------------------------------------------------------
Write-Host '==> Step 1: Validating module manifest...' -ForegroundColor Cyan
if (-not (Test-Path -LiteralPath $manifestPath)) {
    throw "Module manifest not found at '$manifestPath'."
}

$manifest = Test-ModuleManifest -Path $manifestPath -ErrorAction Stop
$moduleName = $manifest.Name
$moduleVersion = $manifest.Version.ToString()
Write-Host "    Module : $moduleName v$moduleVersion (Author: $($manifest.Author))"

$manifestData = Import-PowerShellDataFile -Path $manifestPath
[string[]]$declaredFiles = if ($manifestData.ContainsKey('FileList') -and $manifestData.FileList) {
    @($manifestData.FileList)
}
else {
    throw 'EntraBPRT.psd1 must declare a non-empty FileList for clean packaging.'
}

foreach ($relPath in $declaredFiles) {
    $full = Join-Path -Path $moduleSourceDir -ChildPath $relPath
    if (-not (Test-Path -LiteralPath $full)) {
        throw "Declared FileList entry missing on disk: '$relPath' ($full)"
    }
}

# Warn if undeclared files exist under EntraBPRT/
$actualRelFiles = @(Get-ChildItem -Path $moduleSourceDir -Recurse -File | ForEach-Object {
        $_.FullName.Substring($moduleSourceDir.Length + 1).Replace('\', '/')
    })
$normalizedDeclared = @($declaredFiles | ForEach-Object { $_.Replace('\', '/') })
$undeclared = @($actualRelFiles | Where-Object { $normalizedDeclared -notcontains $_ })
if ($undeclared.Count -gt 0) {
    Write-Warning ("Undeclared files found in EntraBPRT/ (excluded from staging): " + ($undeclared -join ', '))
}

# ------------------------------------------------------------------------------
# 2. Run test suite
# ------------------------------------------------------------------------------
if (-not $SkipTests) {
    Write-Host '==> Step 2: Running EntraBPRT test suite...' -ForegroundColor Cyan
    if (-not (Test-Path -LiteralPath $testsPath)) {
        throw "Test suite not found at '$testsPath'."
    }
    $psExe = (Get-Process -Id $PID).Path
    & $psExe -NoProfile -File $testsPath
    if ($LASTEXITCODE -ne 0) {
        throw "Test suite failed with exit code $LASTEXITCODE."
    }
}
else {
    Write-Warning 'Skipping test suite (-SkipTests specified).'
}

# ------------------------------------------------------------------------------
# 3. Stage clean module directory & build ZIP + NUPKG artifacts
# ------------------------------------------------------------------------------
Write-Host "==> Step 3: Staging clean module and building artifacts in '$OutputPath'..." -ForegroundColor Cyan

$stagingRoot = Join-Path -Path $OutputPath -ChildPath 'staging'
$stagedModuleDir = Join-Path -Path $stagingRoot -ChildPath $moduleName
$zipPath = Join-Path -Path $OutputPath -ChildPath "$moduleName-$moduleVersion.zip"
$nupkgDir = Join-Path -Path $OutputPath -ChildPath 'nupkg'
$nupkgPath = Join-Path -Path $nupkgDir -ChildPath "$moduleName.$moduleVersion.nupkg"

if ((Test-Path -LiteralPath $zipPath) -or (Test-Path -LiteralPath $nupkgPath)) {
    if (-not $Force) {
        Write-Verbose "Cleaning previous artifacts for $moduleName v$moduleVersion in '$OutputPath'."
    }
}

if (Test-Path -LiteralPath $stagedModuleDir) {
    Remove-Item -LiteralPath $stagedModuleDir -Recurse -Force -WhatIf:$false -Confirm:$false
}
New-Item -ItemType Directory -Path $stagedModuleDir -Force -WhatIf:$false -Confirm:$false | Out-Null
New-Item -ItemType Directory -Path $nupkgDir -Force -WhatIf:$false -Confirm:$false | Out-Null

foreach ($relPath in $normalizedDeclared) {
    $src = Join-Path -Path $moduleSourceDir -ChildPath $relPath
    $dst = Join-Path -Path $stagedModuleDir -ChildPath $relPath
    $dstDir = Split-Path -Path $dst -Parent
    if (-not (Test-Path -LiteralPath $dstDir)) {
        New-Item -ItemType Directory -Path $dstDir -Force -WhatIf:$false -Confirm:$false | Out-Null
    }
    Copy-Item -LiteralPath $src -Destination $dst -Force -WhatIf:$false -Confirm:$false
}

# Validate the staged copy itself
[void](Test-ModuleManifest -Path (Join-Path -Path $stagedModuleDir -ChildPath "$moduleName.psd1") -ErrorAction Stop)

# Create Azure Automation-ready ZIP archive (contains EntraBPRT/<files>)
$prevProgress = $ProgressPreference
try {
    $ProgressPreference = 'SilentlyContinue'
    Compress-Archive -Path $stagedModuleDir -DestinationPath $zipPath -CompressionLevel Optimal -Force
}
finally {
    $ProgressPreference = $prevProgress
}
Write-Host "    ZIP   : $zipPath"

# Create verified NuGet package (.nupkg) offline when PSResourceGet is available
$hasPSResourceGet = $null -ne (Get-Command -Name 'Publish-PSResource' -ErrorAction SilentlyContinue)
$builtNupkg = $null

if ($hasPSResourceGet) {
    if (Test-Path -LiteralPath $nupkgPath) {
        Remove-Item -LiteralPath $nupkgPath -Force -WhatIf:$false -Confirm:$false
    }

    $tempRepoName = "EntraBPRTLocalBuild_$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    $isoRoot = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath $tempRepoName
    $origXdgData = $env:XDG_DATA_HOME
    $origXdgConfig = $env:XDG_CONFIG_HOME
    $usingIsolatedXdg = (-not $IsWindows)

    try {
        if ($usingIsolatedXdg) {
            $env:XDG_DATA_HOME = Join-Path -Path $isoRoot -ChildPath 'data'
            $env:XDG_CONFIG_HOME = Join-Path -Path $isoRoot -ChildPath 'config'
            New-Item -ItemType Directory -Path $env:XDG_DATA_HOME, $env:XDG_CONFIG_HOME -Force -WhatIf:$false -Confirm:$false | Out-Null
        }
        Register-PSResourceRepository -Name $tempRepoName -Uri $nupkgDir -Trusted -WhatIf:$false -Confirm:$false -ErrorAction Stop
        Publish-PSResource -Path $stagedModuleDir -Repository $tempRepoName -SkipDependenciesCheck -Confirm:$false -WhatIf:$false -ErrorAction Stop
        if (Test-Path -LiteralPath $nupkgPath) {
            $builtNupkg = $nupkgPath
            Write-Host "    NUPKG : $builtNupkg"
        }
    }
    finally {
        Unregister-PSResourceRepository -Name $tempRepoName -WhatIf:$false -Confirm:$false -ErrorAction SilentlyContinue
        if ($usingIsolatedXdg) {
            $env:XDG_DATA_HOME = $origXdgData
            $env:XDG_CONFIG_HOME = $origXdgConfig
            if (Test-Path -LiteralPath $isoRoot) {
                Remove-Item -LiteralPath $isoRoot -Recurse -Force -WhatIf:$false -Confirm:$false -ErrorAction SilentlyContinue
            }
        }
    }
}
else {
    Write-Warning 'Microsoft.PowerShell.PSResourceGet is not installed; skipping offline .nupkg build (Publish-Module will be used for publishing).'
}

if ($PackageOnly) {
    Write-Host "`nPackaging complete (-PackageOnly). Review artifacts before publishing." -ForegroundColor Green
    return [pscustomobject]@{
        PSTypeName  = 'EntraBPRT.ReleaseResult'
        Status      = 'Packaged'
        ModuleName  = $moduleName
        Version     = $moduleVersion
        StagedPath  = $stagedModuleDir
        ZipPath     = $zipPath
        NupkgPath   = $builtNupkg
        Repository  = $null
        PublishedBy = $null
    }
}

# ------------------------------------------------------------------------------
# 4. Publish to PowerShell Gallery (or custom repository)
# ------------------------------------------------------------------------------
Write-Host "==> Step 4: Publishing $moduleName v$moduleVersion to '$Repository'..." -ForegroundColor Cyan

if ([string]::IsNullOrWhiteSpace($ApiKey)) {
    throw "No API key supplied. Pass -ApiKey or set `$env:PSGALLERY_API_KEY (or use -PackageOnly to build without publishing)."
}

$publishTarget = "$moduleName v$moduleVersion -> $Repository"
if (-not $PSCmdlet.ShouldProcess($publishTarget, 'Publish module to PowerShell repository')) {
    return [pscustomobject]@{
        PSTypeName  = 'EntraBPRT.ReleaseResult'
        Status      = 'WhatIfSkipped'
        ModuleName  = $moduleName
        Version     = $moduleVersion
        StagedPath  = $stagedModuleDir
        ZipPath     = $zipPath
        NupkgPath   = $builtNupkg
        Repository  = $Repository
        PublishedBy = $null
    }
}

$publishedBy = $null
if ($hasPSResourceGet) {
    $publishedBy = 'Publish-PSResource'
    if ($builtNupkg -and (Test-Path -LiteralPath $builtNupkg)) {
        Publish-PSResource -NupkgPath $builtNupkg -Repository $Repository -ApiKey $ApiKey -SkipDependenciesCheck -Confirm:$false -ErrorAction Stop
    }
    else {
        Publish-PSResource -Path $stagedModuleDir -Repository $Repository -ApiKey $ApiKey -SkipDependenciesCheck -Confirm:$false -ErrorAction Stop
    }
}
elseif ($null -ne (Get-Command -Name 'Publish-Module' -ErrorAction SilentlyContinue)) {
    $publishedBy = 'Publish-Module'
    Publish-Module -Path $stagedModuleDir -Repository $Repository -NuGetApiKey $ApiKey -ErrorAction Stop
}
else {
    throw 'Neither Microsoft.PowerShell.PSResourceGet (Publish-PSResource) nor PowerShellGet (Publish-Module) is installed.'
}

Write-Host "`nPublished $moduleName v$moduleVersion to '$Repository' via $publishedBy." -ForegroundColor Green

[pscustomobject]@{
    PSTypeName  = 'EntraBPRT.ReleaseResult'
    Status      = 'Published'
    ModuleName  = $moduleName
    Version     = $moduleVersion
    StagedPath  = $stagedModuleDir
    ZipPath     = $zipPath
    NupkgPath   = $builtNupkg
    Repository  = $Repository
    PublishedBy = $publishedBy
}
