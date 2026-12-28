param(
  [int]$OldPid,
  [string]$WorkDir,
  [string]$TargetDir,
  [string]$ExeName,
  [string]$StageDir
)
$ErrorActionPreference = 'Stop'
if ((Split-Path -Parent $WorkDir) -ne $TargetDir -or
    (Split-Path -Leaf $WorkDir) -notlike '.flyx-install-*' -or
    (Split-Path -Leaf $StageDir) -notlike 'flyxmesh-update-*' -or
    $StageDir -ne $PSScriptRoot -or
    [IO.Path]::GetFileName($ExeName) -ne $ExeName) { exit 1 }

$new = [IO.Path]::Combine($WorkDir, 'new')
$old = [IO.Path]::Combine($WorkDir, 'previous')
$program = [IO.Path]::Combine($TargetDir, $ExeName)
if (-not [IO.File]::Exists([IO.Path]::Combine($new, $ExeName)) -or [IO.Directory]::Exists($old)) { exit 1 }

$changes = New-Object System.Collections.ArrayList
$keepWork = $false
$started = $false
try {
  for ($i = 0; $i -lt 120; $i++) {
    if (-not (Get-Process -Id $OldPid -ErrorAction SilentlyContinue)) { break }
    Start-Sleep -Milliseconds 250
  }
  if ($i -eq 120) { exit 1 }

  try {
    # Only staged files participate. Never replace the entire cores folder.
    $files = @(Get-ChildItem -LiteralPath $new -Recurse -File -Force)
    foreach ($file in $files) {
      $relative = $file.FullName.Substring($new.Length + 1)
      $dest = [IO.Path]::Combine($TargetDir, $relative)
      $backup = [IO.Path]::Combine($old, $relative)
      $parent = [IO.Path]::GetDirectoryName($dest)
      [void][IO.Directory]::CreateDirectory($parent)
      [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($backup))
      if ($parent -ne $TargetDir -and ([IO.File]::GetAttributes($parent) -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Unexpected link in application directory'
      }
      $existed = [IO.File]::Exists($dest)
      for ($attempt = 0; $attempt -lt 20; $attempt++) {
        try {
          if ($existed) {
            [IO.File]::Replace($file.FullName, $dest, $backup, $true)
          } else {
            [IO.File]::Move($file.FullName, $dest)
          }
          break
        } catch {
          if ($attempt -eq 19) { throw }
          Start-Sleep -Milliseconds 300
        }
      }
      [void]$changes.Add(@{ Existed=$existed; Dest=$dest; Backup=$backup; Source=$file.FullName })
    }
    Start-Process -FilePath $program -ArgumentList '--wait-restart' -WorkingDirectory $TargetDir
    $started = $true
  } catch {
    for ($i = $changes.Count - 1; $i -ge 0; $i--) {
      $item = $changes[$i]
      try {
        if ($item.Existed) {
          [IO.File]::Replace($item.Backup, $item.Dest, $item.Source, $true)
        } else {
          [IO.File]::Delete($item.Dest)
        }
      } catch {
        $keepWork = $true
      }
    }
    if (-not $keepWork) {
      Start-Process -FilePath $program -ArgumentList '--wait-restart' -WorkingDirectory $TargetDir
    }
  }
} finally {
  if (-not $keepWork) {
    Remove-Item -LiteralPath $WorkDir -Recurse -Force -ErrorAction SilentlyContinue
  }
  Remove-Item -LiteralPath $StageDir -Recurse -Force -ErrorAction SilentlyContinue
}
if (-not $started) { exit 1 }
