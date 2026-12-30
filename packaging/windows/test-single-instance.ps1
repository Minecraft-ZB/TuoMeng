# Run against a built Windows client. Only the disposable test profiles below
# are started by this check. Never stop processes by executable name.
param(
  [Parameter(Mandatory=$true)][string]$Executable,
  [string]$SecondExecutable
)

$ErrorActionPreference = 'Stop'
$firstPath = (Resolve-Path -LiteralPath $Executable).Path
$secondPath = if ($SecondExecutable) { (Resolve-Path -LiteralPath $SecondExecutable).Path } else { $firstPath }
$id = 'instance-' + [Guid]::NewGuid().ToString('N').Substring(0,12)
$started = [Collections.Generic.List[System.Diagnostics.Process]]::new()

function Start-TuoMengTrial([string]$Path, [string]$Name) {
  $child = Start-Process -FilePath $Path -WorkingDirectory (Split-Path $Path -Parent) -ArgumentList "--profile=$Name" -WindowStyle Hidden -PassThru
  $started.Add($child)
  return $child
}

function Assert-TuoMengWindow([System.Diagnostics.Process]$Child) {
  $deadline = [DateTime]::UtcNow.AddSeconds(20)
  do {
    $Child.Refresh()
    if ($Child.HasExited) { throw 'The expected client exited during startup.' }
    if ($Child.MainWindowHandle -ne 0 -and $Child.Responding) { return }
    Start-Sleep -Milliseconds 200
  } while ([DateTime]::UtcNow -lt $deadline)
  throw 'No responsive application window appeared.'
}

try {
  $first = Start-TuoMengTrial $firstPath $id
  Assert-TuoMengWindow $first
  $again = Start-TuoMengTrial $secondPath $id
  if (!$again.WaitForExit(9000) -or $again.ExitCode -ne 0) { throw 'Duplicate launch failed to return to the first instance.' }
  Assert-TuoMengWindow $first
  $other = Start-TuoMengTrial $secondPath "$id-b"
  Assert-TuoMengWindow $other
  Assert-TuoMengWindow $first
  Write-Output 'PASS: same profile reuses the running app; distinct profiles can run together.'
} finally {
  foreach ($child in $started) {
    if (!$child.HasExited -and ($child.Path -eq $firstPath -or $child.Path -eq $secondPath)) {
      Stop-Process -InputObject $child -ErrorAction SilentlyContinue
    }
    $child.Dispose()
  }
}
