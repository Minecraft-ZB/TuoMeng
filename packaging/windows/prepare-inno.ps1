# Only provision the ephemeral GitHub Windows runner. Both files are
# release-pinned, including the translation not installed by the 6.x wizard.
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or !$env:RUNNER_TEMP) { throw 'Run this step in GitHub Actions only.' }
$compiler = Join-Path $env:RUNNER_TEMP 'tuomeng-iscc'
$setup = Join-Path $env:RUNNER_TEMP 'innosetup-6.7.4.exe'
$language = Join-Path $compiler 'Languages\ChineseSimplified.isl'
function Get-VerifiedInnoFile([string]$Url,[string]$Path,[string]$Digest) {
  Invoke-WebRequest -Uri $Url -OutFile $Path -MaximumRetryCount 3
  if ((Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash -ne $Digest) {
    throw 'Inno Setup release checksum mismatch.'
  }
}
Get-VerifiedInnoFile 'https://github.com/jrsoftware/issrc/releases/download/is-6_7_4/innosetup-6.7.4.exe' $setup 'a549929319f9120716677c685535ca4671e4b937b5fdc87e2585f32d8eb30e8c'
$install = Start-Process -FilePath $setup -ArgumentList @('/VERYSILENT','/SUPPRESSMSGBOXES','/NORESTART','/SP-','/CURRENTUSER',('/DIR="' + $compiler + '"')) -WindowStyle Hidden -Wait -PassThru
if ($install.ExitCode -ne 0 -or !(Test-Path -LiteralPath (Join-Path $compiler 'ISCC.exe'))) {
  throw 'Inno Setup did not finish installing on the build runner.'
}
New-Item -ItemType Directory -Path (Split-Path -Parent $language) -Force | Out-Null
Get-VerifiedInnoFile 'https://raw.githubusercontent.com/jrsoftware/issrc/is-6_7_4/Files/Languages/Unofficial/ChineseSimplified.isl' $language '7D544B9BB1D142CFA11F2E5D3CC8ABE2E55F8E066C5124E3772675AA236E1278'
$compiler | Out-File -FilePath $env:GITHUB_PATH -Append -Encoding utf8
# Fail immediately on script/language incompatibility, before compiling Flutter.
$probe = Join-Path $env:RUNNER_TEMP 'tuomeng-packaging-check'
$source = Join-Path $probe 'source'
New-Item -ItemType Directory -Path $source -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $compiler 'ISCC.exe') -Destination (Join-Path $source 'tuomeng.exe')
& (Join-Path $compiler 'ISCC.exe') '/Q' '/DAppVersion=0.0.1' "/DSourceDir=$source" "/DOutputDir=$probe" '/DAppExeName=tuomeng.exe' (Join-Path $PSScriptRoot 'tuomeng.iss')
if ($LASTEXITCODE -ne 0) { throw 'Chinese installer smoke build failed.' }
