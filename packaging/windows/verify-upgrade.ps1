# Run only on the disposable Windows runner. Never install on a contributor's machine.
param([Parameter(Mandatory)][string]$Version)
$ErrorActionPreference = 'Stop'
if (!$IsWindows -or $env:GITHUB_ACTIONS -ne 'true' -or $env:TUOMENG_EPHEMERAL_RUNNER -ne 'github-hosted') {
  throw 'Upgrade verification requires a disposable GitHub-hosted Windows runner'
}
$old = '0.3.10'
$probe = Join-Path $env:RUNNER_TEMP 'DreamLink previous install'
$baseline = Join-Path $env:RUNNER_TEMP 'baseline-setup.exe'
$setup = (Resolve-Path "updates-staging/windows-ci/TuoMeng-$Version-windows-x64-setup.exe").Path
$runtime = (Resolve-Path 'apps/client/build/windows/x64/runner/Release').Path
function Get-Registration {
  Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*B7A3F91C-4E6D-4A28-9C51-7F2E8D1B6A04*' -ErrorAction SilentlyContinue
}
function Install-VerifiedSetup([string]$File, [string]$Expected, [string]$Extra = '') {
  $run = Start-Process -FilePath $File -ArgumentList "/VERYSILENT /SUPPRESSMSGBOXES /NORESTART $Extra" -WindowStyle Hidden -Wait -PassThru
  if ($run.ExitCode -ne 0) { throw "Setup $Expected failed: $($run.ExitCode)" }
  $reg = @(Get-Registration)
  if ($reg.Count -ne 1 -or $reg[0].DisplayVersion -ne $Expected -or
      $reg[0].InstallLocation.TrimEnd('\') -ne $probe -or !(Test-Path "$probe\tuomeng.exe")) {
    throw "Unexpected install registration for $Expected"
  }
}
if ((Test-Path $probe) -or (Get-Registration)) { throw 'Runner is not clean' }
Invoke-WebRequest "https://github.com/Minecraft-ZB/TuoMeng/releases/download/$old/TuoMeng-$old-windows-x64-setup.exe" -OutFile $baseline -MaximumRetryCount 2
if ((Get-FileHash $baseline -Algorithm SHA256).Hash -ne '91f4648f40dc4386096955f84c3f7176f59272002cab6855d6528f22cee9e522') {
  throw 'Unexpected baseline setup hash'
}
Install-VerifiedSetup $baseline $old ('/DIR="' + $probe + '"')
Install-VerifiedSetup $setup $Version
$checked = 0
foreach ($file in Get-ChildItem -LiteralPath $runtime -File -Recurse) {
  $relative = [IO.Path]::GetRelativePath($runtime, $file.FullName)
  if ((Get-FileHash -LiteralPath $file.FullName).Hash -ne (Get-FileHash -LiteralPath (Join-Path $probe $relative)).Hash) {
    throw "Mismatch after upgrade: $relative"
  }
  $checked++
}
if (!$checked) { throw 'Missing runtime inventory' }
Write-Host "Verified $old -> $Version in place, including $checked runtime files."
