<#
.SYNOPSIS
  Builds one required Inno Setup EXE installer and SHA256SUMS.txt in an empty directory,
  then verifies artifact open-source hygiene with scripts/hygiene-check.mjs.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File packaging/windows/package-windows.ps1 `
    -Version 0.1.0 `
    -SourceDir apps/client/build/windows/x64/runner/Release `
    -OutputDir updates-staging/windows-dist
#>
[CmdletBinding()]
param(
  [string]$Version = "0.1.0",
  [string]$SourceDir = "",
  [string]$OutputDir = "",
  [switch]$SkipHygieneCheck
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if ($Version -notmatch '^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$') {
  throw "Invalid -Version '$Version'. Expected SemVer (e.g. 0.1.0 or 0.1.1-beta.1)."
}

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
if ([string]::IsNullOrWhiteSpace($SourceDir)) {
  $SourceDir = Join-Path $repoRoot "apps\client\build\windows\x64\runner\Release"
}
if ([string]::IsNullOrWhiteSpace($OutputDir)) {
  $OutputDir = Join-Path $repoRoot "updates-staging\windows-dist"
}

if (-not (Test-Path -LiteralPath $SourceDir -PathType Container)) {
  throw "Flutter Windows Release directory not found: $SourceDir"
}

$absSourceDir = (Resolve-Path -LiteralPath $SourceDir).Path
New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null
$absOutputDir = (Resolve-Path -LiteralPath $OutputDir).Path

$appExeName = "tuomeng.exe"
if (-not (Test-Path -LiteralPath (Join-Path $absSourceDir $appExeName) -PathType Leaf)) {
  throw "Expected $appExeName in the Flutter Windows Release directory."
}

# Do not delete or reuse an earlier build. Inno recursively includes files under SourceDir.
if (Get-ChildItem -LiteralPath $absOutputDir -Force | Select-Object -First 1) {
  throw "OutputDir must be empty. Choose a fresh directory for this Windows build."
}
if ($absOutputDir.StartsWith(($absSourceDir.TrimEnd('\') + '\'), [StringComparison]::OrdinalIgnoreCase)) {
  throw "OutputDir must be outside the Flutter Windows Release directory."
}
if (Get-ChildItem -LiteralPath $absSourceDir -File -Recurse -Filter "*-windows-*.zip" | Select-Object -First 1) {
  throw "Remove stale Windows archives from the Flutter Windows Release directory before packaging."
}
if ($env:GITHUB_ACTIONS -eq 'true' -and (Test-Path -LiteralPath (Join-Path $absSourceDir 'tuomeng-endpoint.txt'))) {
  throw "Public builds must not include the private service endpoint file."
}

function Find-InnoSetupCompiler {
  $candidates = @()
  $cmd = Get-Command "iscc" -ErrorAction SilentlyContinue
  if ($null -ne $cmd -and -not [string]::IsNullOrWhiteSpace($cmd.Source)) {
    $candidates += $cmd.Source
  }
  if (-not [string]::IsNullOrWhiteSpace(${env:ProgramFiles(x86)})) {
    $candidates += (Join-Path ${env:ProgramFiles(x86)} "Inno Setup 6\ISCC.exe")
  }
  if (-not [string]::IsNullOrWhiteSpace($env:ProgramFiles)) {
    $candidates += (Join-Path $env:ProgramFiles "Inno Setup 6\ISCC.exe")
  }
  if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
    $candidates += (Join-Path $env:LOCALAPPDATA "Programs\Inno Setup 6\ISCC.exe")
  }
  foreach ($candidate in $candidates) {
    if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) { continue }
    # PATH may still point to an older installation after a runner upgrade.
    $language = Join-Path (Split-Path -Parent $candidate) "Languages\ChineseSimplified.isl"
    if (Test-Path -LiteralPath $language -PathType Leaf) {
      return $candidate
    }
  }
  return $null
}

$isccPath = Find-InnoSetupCompiler
$issPath = Join-Path $PSScriptRoot "tuomeng.iss"

if ($null -eq $isccPath) {
  throw "Inno Setup compiler with Languages\ChineseSimplified.isl is required. Use the matching 6.7.4 translation from Files/Languages/Unofficial."
}

Write-Host "[package-windows] Compiling Inno Setup installer via ISCC..."
& $isccPath `
  "/DAppVersion=$Version" `
  "/DSourceDir=$absSourceDir" `
  "/DOutputDir=$absOutputDir" `
  "/DAppExeName=$appExeName" `
  $issPath
if ($LASTEXITCODE -ne 0) {
  throw "ISCC failed with exit code $LASTEXITCODE"
}

$setupExeName = "TuoMeng-$Version-windows-x64-setup.exe"
$setupExePath = Join-Path $absOutputDir $setupExeName
$outputFiles = @(Get-ChildItem -LiteralPath $absOutputDir -Force)
if ($outputFiles.Count -ne 1 -or $outputFiles[0].PSIsContainer -or
    $outputFiles[0].Name -cne $setupExeName -or $outputFiles[0].Length -eq 0) {
  throw "Expected exactly one nonempty installer: $setupExeName"
}

$sumsPath = Join-Path $absOutputDir "SHA256SUMS.txt"
$hash = (Get-FileHash -LiteralPath $setupExePath -Algorithm SHA256).Hash.ToLowerInvariant()
[System.IO.File]::WriteAllText($sumsPath, "$hash  $setupExeName`n", (New-Object System.Text.UTF8Encoding($false)))
Write-Host "[package-windows] Created $setupExeName and SHA256SUMS.txt"

# Run Shift Left hygiene check on output artifacts
if (-not $SkipHygieneCheck) {
  $hygieneScript = Join-Path $repoRoot "scripts\hygiene-check.mjs"
  $nodeCmd = Get-Command "node" -ErrorAction SilentlyContinue
  if ($null -eq $nodeCmd) {
    throw "Node.js is required to run scripts/hygiene-check.mjs"
  }
  Write-Host "[package-windows] Running open-source hygiene check on output directory..."
  & $nodeCmd.Source $hygieneScript --dir $absOutputDir
  if ($LASTEXITCODE -ne 0) {
    throw "Artifact hygiene check failed with exit code $LASTEXITCODE"
  }
}

Write-Host "[package-windows] Done."
