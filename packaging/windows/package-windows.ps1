<#
.SYNOPSIS
  Packages the Flutter Windows Release bundle for TuoMeng into a portable ZIP,
  an optional Inno Setup EXE installer (when iscc is available), and SHA256SUMS.txt,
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
  [switch]$RequireInnoSetup,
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

# Detect main executable (prefer tuomeng.exe)
$preferredExe = Join-Path $absSourceDir "tuomeng.exe"
if (Test-Path -LiteralPath $preferredExe -PathType Leaf) {
  $appExeName = "tuomeng.exe"
} else {
  $firstExe = Get-ChildItem -LiteralPath $absSourceDir -Filter "*.exe" -File | Select-Object -First 1
  if ($null -eq $firstExe) {
    throw "No .exe binary found in Windows release directory: $absSourceDir"
  }
  $appExeName = $firstExe.Name
}

Write-Host "[package-windows] Version=$Version AppExe=$appExeName"

$producedFiles = New-Object System.Collections.Generic.List[string]

# 1. Create portable ZIP archive
$portableZipName = "TuoMeng-$Version-windows-x64-portable.zip"
$portableZipPath = Join-Path $absOutputDir $portableZipName
if (Test-Path -LiteralPath $portableZipPath) {
  Remove-Item -LiteralPath $portableZipPath -Force
}

$sourceItems = Get-ChildItem -LiteralPath $absSourceDir
if ($sourceItems.Count -eq 0) {
  throw "SourceDir is empty: $absSourceDir"
}
Compress-Archive -Path (Join-Path $absSourceDir "*") -DestinationPath $portableZipPath -CompressionLevel Optimal -Force
Write-Host "[package-windows] Created portable archive: $portableZipName"
$producedFiles.Add($portableZipPath)

# 2. Locate Inno Setup compiler (ISCC) without hardcoding drive letters
function Find-InnoSetupCompiler {
  $cmd = Get-Command "iscc" -ErrorAction SilentlyContinue
  if ($null -ne $cmd -and -not [string]::IsNullOrWhiteSpace($cmd.Source)) {
    return $cmd.Source
  }
  $candidates = @()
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
    if (Test-Path -LiteralPath $candidate -PathType Leaf) {
      return $candidate
    }
  }
  return $null
}

$isccPath = Find-InnoSetupCompiler
$issPath = Join-Path $PSScriptRoot "tuomeng.iss"

if ($null -ne $isccPath) {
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
  if (-not (Test-Path -LiteralPath $setupExePath -PathType Leaf)) {
    throw "Expected installer was not produced: $setupExePath"
  }
  Write-Host "[package-windows] Created installer: $setupExeName"
  $producedFiles.Add($setupExePath)
} elseif ($RequireInnoSetup) {
  throw "Inno Setup compiler (iscc) was not found, and -RequireInnoSetup was specified."
} else {
  Write-Warning "[package-windows] Inno Setup compiler (iscc) not found; skipped .exe installer build (portable .zip created)."
}

# 3. Generate SHA256SUMS.txt
$sumsPath = Join-Path $absOutputDir "SHA256SUMS.txt"
$sumLines = New-Object System.Collections.Generic.List[string]
foreach ($filePath in $producedFiles) {
  $hash = (Get-FileHash -LiteralPath $filePath -Algorithm SHA256).Hash.ToLowerInvariant()
  $name = Split-Path -Path $filePath -Leaf
  $sumLines.Add("$hash  $name")
}
[System.IO.File]::WriteAllLines($sumsPath, $sumLines, (New-Object System.Text.UTF8Encoding($false)))
Write-Host "[package-windows] Wrote SHA256SUMS.txt ($($sumLines.Count) entries)"

# 4. Run Shift Left hygiene check on output artifacts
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
