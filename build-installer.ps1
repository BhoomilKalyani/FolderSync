<#
.SYNOPSIS
    Publishes Folder Sync self-contained and compiles the Windows installer.

.DESCRIPTION
    Produces dist\FolderSyncSetup-<version>.exe. The version comes from <Version> in
    FolderSync.csproj, so bump it there to cut a new release.

    Also writes dist\FolderSyncSetup-<version>.exe.sha256, which the release must carry: the app
    checks a downloaded installer against it before running it.

    Requires: .NET 10 SDK and Inno Setup 6 (winget install JRSoftware.InnoSetup).

    -Stage runs one step at a time, so the release workflow can code-sign between them:
      Publish    dotnet publish into publish\        (then sign FolderSync.exe / FolderSync.dll)
      Installer  compile dist\FolderSyncSetup-*.exe   (then sign the installer)
      Checksum   write the .sha256 - must come AFTER signing, because signing changes the file
      All        all three in order (the default, for local builds)

.EXAMPLE
    .\build-installer.ps1
    .\build-installer.ps1 -Version 1.1.0     # override the version
    .\build-installer.ps1 -Version 1.1.0 -Stage Publish
#>
[CmdletBinding()]
param(
    [string]$Version,
    [string]$Configuration = 'Release',
    [ValidateSet('All', 'Publish', 'Installer', 'Checksum')]
    [string]$Stage = 'All'
)
$doPublish   = $Stage -in 'All', 'Publish'
$doInstaller = $Stage -in 'All', 'Installer'
$doChecksum  = $Stage -in 'All', 'Checksum'

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$publishDir = Join-Path $root 'publish'
$distDir    = Join-Path $root 'dist'

function Find-Tool {
    param([string[]]$Candidates, [string]$Name, [string]$Hint)
    foreach ($c in $Candidates) { if (Test-Path $c) { return $c } }
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    throw "$Name not found. $Hint"
}

if ($doPublish) {
    $dotnet = Find-Tool -Candidates @(
        "$env:ProgramFiles\dotnet\dotnet.exe"
    ) -Name 'dotnet' -Hint 'Install the .NET 10 SDK: winget install Microsoft.DotNet.SDK.10'
}

if ($doInstaller) {
    $iscc = Find-Tool -Candidates @(
        "$env:LOCALAPPDATA\Programs\Inno Setup 6\ISCC.exe",
        "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe",
        "$env:ProgramFiles\Inno Setup 6\ISCC.exe"
    ) -Name 'ISCC' -Hint 'Install Inno Setup: winget install JRSoftware.InnoSetup'
}

# Version: use -Version, else read <Version> from the csproj.
if (-not $Version) {
    $csproj = [xml](Get-Content (Join-Path $root 'FolderSync.csproj'))
    $Version = ($csproj.Project.PropertyGroup.Version | Where-Object { $_ }) | Select-Object -First 1
    if (-not $Version) { throw 'Could not read <Version> from FolderSync.csproj.' }
}

Write-Host "Building Folder Sync $Version (stage: $Stage)" -ForegroundColor Cyan

$exe   = Join-Path $publishDir 'FolderSync.exe'
$setup = Join-Path $distDir "FolderSyncSetup-$Version.exe"

if ($doPublish) {
    # Don't package files that a running instance still holds open.
    Get-Process FolderSync -ErrorAction SilentlyContinue | Stop-Process -Force
    Start-Sleep -Milliseconds 300

    if (Test-Path $publishDir) { Remove-Item -LiteralPath $publishDir -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $publishDir, $distDir | Out-Null

    Write-Host '1/3  Publishing self-contained win-x64...' -ForegroundColor Cyan
    $publishArgs = @(
        'publish', (Join-Path $root 'FolderSync.csproj'),
        '-c', $Configuration,
        '-r', 'win-x64',
        '--self-contained', 'true',
        "-p:Version=$Version",
        '-p:PublishSingleFile=false',
        '-p:DebugType=none',
        '-o', $publishDir
    )
    & $dotnet @publishArgs | Select-Object -Last 3
    if ($LASTEXITCODE -ne 0) { throw "dotnet publish failed ($LASTEXITCODE)." }

    if (-not (Test-Path $exe)) { throw "Publish did not produce $exe" }
    $sizeMb = [math]::Round(((Get-ChildItem $publishDir -Recurse -File | Measure-Object -Sum Length).Sum / 1MB), 1)
    Write-Host "     published $sizeMb MB" -ForegroundColor DarkGray
}

if ($doInstaller) {
    if (-not (Test-Path $exe)) { throw "$exe not found - run with -Stage Publish first." }
    New-Item -ItemType Directory -Force -Path $distDir | Out-Null

    Write-Host '2/3  Compiling installer...' -ForegroundColor Cyan
    & $iscc "/DAppVersion=$Version" "/DSourceDir=$publishDir" (Join-Path $root 'installer\FolderSync.iss') |
        Select-String -Pattern 'Successful|error|warning' | ForEach-Object { "     $($_.Line.Trim())" }
    if ($LASTEXITCODE -ne 0) { throw "ISCC failed ($LASTEXITCODE)." }

    if (-not (Test-Path $setup)) { throw "Installer not found at $setup" }
}

if (-not $doChecksum) {
    Write-Host "Stage $Stage done." -ForegroundColor Green
    return
}

if (-not (Test-Path $setup)) { throw "Installer not found at $setup - run with -Stage Installer first." }
$setupMb = [math]::Round(((Get-Item $setup).Length / 1MB), 1)

# The app refuses to run a downloaded installer unless it matches the SHA-256 published with the
# release, so the checksum file is part of the build. sha256sum's format, ASCII with no BOM.
# Code signing rewrites the installer, so this must run after it has been signed.
Write-Host '3/3  Writing checksum...' -ForegroundColor Cyan
$hash = (Get-FileHash -LiteralPath $setup -Algorithm SHA256).Hash.ToLowerInvariant()
$sumFile = "$setup.sha256"
[IO.File]::WriteAllText($sumFile, "$hash *$(Split-Path $setup -Leaf)`n", [Text.Encoding]::ASCII)

Write-Host ''
Write-Host "Done: $setup  ($setupMb MB)" -ForegroundColor Green
Write-Host "      $sumFile" -ForegroundColor Green
Write-Host "      SHA-256 $hash" -ForegroundColor DarkGray
Write-Host ''
Write-Host 'To release it so other installs get the update notification:' -ForegroundColor Yellow
Write-Host "  1. git tag v$Version && git push origin v$Version"
Write-Host "  2. Create a GitHub release for tag v$Version and attach the setup .exe AND its .sha256 above."
Write-Host "     (Without the .sha256, or GitHub's own digest, the app will not install the update itself.)"
