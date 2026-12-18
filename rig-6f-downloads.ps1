# NEXORA - Stage 6F.2 interrupted-downloads rig (Windows runner)
#
# Installed-app proof for interrupted / mutated / oversized update
# downloads plus the download-side 6F.7 concurrency cases. The app
# under test is a rehearsal build of R1 2.3.0 whose updater endpoint
# is overlaid to a loopback server (rig-6f-server.py) and whose
# signing key is the rehearsal key; the package served is the genuine
# rehearsal R2 2.3.1 setup exe, mutated per scenario by the server.
# Production endpoint/key are never involved. Mechanisms are labelled
# per scenario in summary.json: server-induced transfer failures are
# genuine socket/HTTP failures in the installed app, but they are NOT
# a real internet outage; planted .part files are simulated crash
# residue; post-download tampering proves revalidation, not the
# download path. Nothing here installs (the one Restart now click, in s15, is the
# C3 apply-of-old refusal: the fresh offer has moved to 2.3.2, so
# the apply must refuse and install nothing); the running version
# must stay 2.3.0 throughout. s15 is the C3 supersede acceptance:
# staged+deferred 2.3.1 preserved byte-identical under a 2.3.2
# offer (superseded_by marker, card available not ready), intact
# after the oversized replacement fails (status failed), apply of
# the old version refused under the differing fresh offer, then a
# valid retry stages genuine signed 2.3.2 atomically.
#
# Scenarios collect pass/fail and continue where safe; a setup
# failure is fatal. Exit 0 only if every scenario passed.
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$SetupExe,
  [Parameter(Mandatory = $true)][string]$R2Package,
  [Parameter(Mandatory = $true)][string]$R2LatestJson,
  [Parameter(Mandatory = $true)][string]$R3Package,
  [Parameter(Mandatory = $true)][string]$R3Sig,
  [Parameter(Mandatory = $true)][string]$ServerScript,
  [string]$EvidenceDir = (Join-Path $env:RUNNER_TEMP '6f-downloads-evidence')
)
$ErrorActionPreference = 'Stop'
$ev = $EvidenceDir
New-Item -ItemType Directory -Force $ev | Out-Null
$notes = Join-Path $ev 'notes.txt'
$script:scenarios = @()
$script:summary = [ordered]@{
  rig = 'stage6f2-downloads'; running_version_expected = '2.3.0'
  started_at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
  result = 'running'; error = $null; scenarios = @(); hashes = [ordered]@{}
  observations = @()
}
function Note($msg) {
  $line = "[$(Get-Date -Format HH:mm:ss)] $msg"
  Write-Host $line
  Add-Content $notes $line
}
function Observe($msg) {
  Note "OBSERVATION: $msg"
  $script:summary.observations += $msg
}
function Assert($cond, $msg) { if (-not $cond) { throw $msg } }
function Scenario($name, $mechanism, $body) {
  $t0 = Get-Date
  Note "=== SCENARIO $name START ($mechanism) ==="
  try {
    & $body
    $secs = [math]::Round(((Get-Date) - $t0).TotalSeconds, 1)
    $script:scenarios += [ordered]@{ name = $name; mechanism = $mechanism; status = 'pass'; seconds = $secs }
    Note "=== SCENARIO $name PASS (${secs}s) ==="
  } catch {
    $secs = [math]::Round(((Get-Date) - $t0).TotalSeconds, 1)
    $script:scenarios += [ordered]@{ name = $name; mechanism = $mechanism; status = 'fail'; seconds = $secs; error = "$($_.Exception.Message)" }
    Note "=== SCENARIO $name FAIL (${secs}s): $($_.Exception.Message) ==="
    try { Save-Shot "fail-$name.png" } catch {}
    try { Save-StateCopy "state-fail-$name.json" } catch {}
    try { Dump-Tree "uia-fail-$name.txt" } catch {}
  }
}

# ---------- paths ----------
$exe = Join-Path $env:LOCALAPPDATA 'NEXORA Browser\nexora-browser.exe'
$appData = Join-Path $env:APPDATA 'nexora-browser'
$settingsPath = Join-Path $appData 'settings.json'
$profilesDir = Join-Path $appData 'profiles'
$stagingDir = Join-Path $appData 'update-staging'
$stateFile = Join-Path $stagingDir 'state.json'
$controlFile = Join-Path $ev 'server-control.json'
$serverLog = Join-Path $ev 'server-log.jsonl'
$script:serverProc = $null
$script:profileHash = $null
$script:r2Sha = $null
$script:r3Sha = $null

# ---------- process / window helpers (6E rig pattern) ----------
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class Win32 {
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int X, int Y);
  [DllImport("user32.dll")] public static extern void mouse_event(uint flags, uint dx, uint dy, uint data, UIntPtr extra);
}
'@
function Force-Stop-App($why) {
  $p = Get-Process 'nexora-browser' -ErrorAction SilentlyContinue
  if ($p) { $p | Stop-Process -Force -ErrorAction SilentlyContinue; Note "app force-stopped ($why)" }
  Get-Process 'msedgewebview2' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
  Start-Sleep 2
}
function Quit-App-Normal($label) {
  $p = Get-Process 'nexora-browser' -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
  if (-not $p) { throw "${label}: no app window to quit" }
  $p.CloseMainWindow() | Out-Null
  $deadline = (Get-Date).AddSeconds(90)
  while ((Get-Date) -lt $deadline) {
    if (-not (Get-Process 'nexora-browser' -ErrorAction SilentlyContinue)) {
      Note "${label}: app exited on ordinary quit"
      Start-Sleep 2
      return
    }
    Start-Sleep 2
  }
  Save-Shot "fail-quit-$label.png"
  throw "${label}: app did not exit within 90s of an ordinary quit"
}
function Activate-App {
  for ($i = 0; $i -lt 30; $i++) {
    $p = Get-Process 'nexora-browser' -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
    if ($p) {
      [Win32]::ShowWindow($p.MainWindowHandle, 3) | Out-Null
      [Win32]::SetForegroundWindow($p.MainWindowHandle) | Out-Null
      Start-Sleep 1
      return $true
    }
    Start-Sleep 1
  }
  return $false
}
function Save-Shot($name) {
  try {
    $bounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $bmp = New-Object System.Drawing.Bitmap $bounds.Width, $bounds.Height
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen($bounds.Location, [System.Drawing.Point]::Empty, $bounds.Size)
    $bmp.Save((Join-Path $ev $name), [System.Drawing.Imaging.ImageFormat]::Png)
    $g.Dispose(); $bmp.Dispose()
    Note "screenshot saved: $name"
  } catch { Note "screenshot failed ($name): $($_.Exception.Message)" }
}
function Get-Health {
  try {
    $h = Invoke-RestMethod 'http://127.0.0.1:40325/health' -TimeoutSec 3
    if ($h.ok) { return $h }
  } catch {}
  return $null
}
function Wait-Health($seconds) {
  $deadline = (Get-Date).AddSeconds($seconds)
  while ((Get-Date) -lt $deadline) {
    $h = Get-Health
    if ($h) { return $h }
    Start-Sleep 2
  }
  return $null
}
function Get-ExeVersion {
  if (-not (Test-Path $exe)) { return $null }
  try {
    $v = (Get-Item $exe).VersionInfo.FileVersion
    if (-not $v) { return $null }
    $parts = @($v.Trim() -split '\.')
    while ($parts.Count -lt 3) { $parts += '0' }
    return ($parts[0..2] -join '.')
  } catch { return $null }
}
function Assert-StillR1($label) {
  $fv = Get-ExeVersion
  Assert ($fv -eq '2.3.0') "${label}: exe FileVersion is $fv, expected 2.3.0 (nothing may install in 6F.2)"
  $h = Get-Health
  if ($h) { Assert ($h.version -eq '2.3.0') "${label}: health version $($h.version), expected 2.3.0" }
}

# ---------- UIA helpers (6E rig pattern: enumeration, never name search) ----------
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
$AE = [System.Windows.Automation.AutomationElement]
function All-Elements($root) {
  return @($root.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition))
}
function Get-Root {
  $best = $null; $bestCount = -1
  $procs = Get-Process 'nexora-browser' -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 }
  foreach ($p in $procs) {
    try {
      $r = $AE::FromHandle($p.MainWindowHandle)
      if (-not $r) { continue }
      $c = (All-Elements $r).Count
      if ($c -gt $bestCount) { $best = $r; $bestCount = $c }
    } catch {}
  }
  return $best
}
function Find-ByName($root, $name) {
  $hits = @()
  if (-not $root) { return $hits }
  try { if ($root.Current.Name -eq $name) { $hits += $root } } catch {}
  foreach ($el in (All-Elements $root)) {
    try { if ($el.Current.Name -eq $name) { $hits += $el } } catch {}
  }
  return $hits
}
function Find-ByNameLike($pattern) {
  $root = Get-Root
  $hits = @()
  if (-not $root) { return $hits }
  foreach ($el in (All-Elements $root)) {
    try { if ($el.Current.Name -and $el.Current.Name -match $pattern) { $hits += $el.Current.Name } } catch {}
  }
  return ,$hits
}
function Dump-Tree($file) {
  $root = Get-Root
  if (-not $root) { Add-Content (Join-Path $ev $file) 'no app window'; return }
  $lines = @()
  foreach ($el in (All-Elements $root)) {
    try { $lines += "$($el.Current.ControlType.ProgrammaticName) | $($el.Current.Name)" } catch {}
    if ($lines.Count -gt 3000) { break }
  }
  $lines | Set-Content (Join-Path $ev $file)
  Note "UIA tree dumped: $file ($($lines.Count) elements)"
}
function Invoke-Element($el) {
  $pat = $null
  try { if ($el.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref]$pat)) { $pat.Invoke(); return $true } } catch {}
  try { if ($el.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$pat)) { $pat.Select(); return $true } } catch {}
  try { if ($el.TryGetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern, [ref]$pat)) { $pat.Expand(); return $true } } catch {}
  try { if ($el.TryGetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern, [ref]$pat)) { $pat.Toggle(); return $true } } catch {}
  try { if ($el.TryGetCurrentPattern([System.Windows.Automation.LegacyIAccessiblePattern]::Pattern, [ref]$pat)) { $pat.DoDefaultAction(); return $true } } catch {}
  try {
    $r = $el.Current.BoundingRectangle
    if ($r.Width -gt 0 -and $r.Height -gt 0) {
      [Win32]::SetCursorPos([int]($r.X + $r.Width / 2), [int]($r.Y + $r.Height / 2)) | Out-Null
      Start-Sleep -Milliseconds 300
      [Win32]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)
      [Win32]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)
      return $true
    }
  } catch {}
  return $false
}
function Wait-Element($name, $timeoutSec) {
  $deadline = (Get-Date).AddSeconds($timeoutSec)
  while ((Get-Date) -lt $deadline) {
    $root = Get-Root
    if ($root) {
      $els = Find-ByName $root $name
      if ($els.Count -gt 0) { return $els[0] }
    }
    Start-Sleep 2
  }
  return $null
}
function Test-TextPresent($name) {
  $root = Get-Root
  if (-not $root) { return $false }
  return ((Find-ByName $root $name).Count -gt 0)
}
function Click-Button($name, $timeoutSec) {
  $deadline = (Get-Date).AddSeconds($timeoutSec)
  while ((Get-Date) -lt $deadline) {
    $root = Get-Root
    if ($root) {
      foreach ($el in (All-Elements $root)) {
        try {
          if ($el.Current.Name -eq $name -and $el.Current.ControlType -eq [System.Windows.Automation.ControlType]::Button) {
            if (Invoke-Element $el) { Note "clicked button: $name"; Start-Sleep 2; return $true }
          }
        } catch {}
      }
      $els = Find-ByName $root $name
      if ($els.Count -gt 0 -and (Invoke-Element $els[0])) { Note "clicked: $name"; Start-Sleep 2; return $true }
    }
    Start-Sleep 2
  }
  Dump-Tree "uia-missing-$($name -replace '[^A-Za-z0-9]','_').txt"
  Save-Shot "fail-missing-$($name -replace '[^A-Za-z0-9]','_').png"
  throw "UI element not found: $name"
}
function Click-ButtonAfterText($text, $buttonName, $timeoutSec) {
  $deadline = (Get-Date).AddSeconds($timeoutSec)
  while ((Get-Date) -lt $deadline) {
    $root = Get-Root
    if ($root) {
      $seen = $false
      foreach ($el in (All-Elements $root)) {
        try {
          if ($el.Current.Name -eq $text) { $seen = $true; continue }
          if ($seen -and $el.Current.Name -eq $buttonName -and $el.Current.ControlType -eq [System.Windows.Automation.ControlType]::Button) {
            if (Invoke-Element $el) { Note "clicked button after '$text': $buttonName"; Start-Sleep 2; return $true }
          }
        } catch {}
      }
    }
    Start-Sleep 2
  }
  throw "modal button not found: '$buttonName' after '$text'"
}
function Wait-Gate($budgetSeconds) {
  $deadline = (Get-Date).AddSeconds($budgetSeconds)
  $wizSeen = $false
  while ((Get-Date) -lt $deadline) {
    $root = Get-Root
    if ($root) {
      $byName = @{}
      try { if ($root.Current.Name) { $byName[$root.Current.Name] = $root } } catch {}
      foreach ($el in (All-Elements $root)) {
        try { if ($el.Current.Name) { $byName[$el.Current.Name] = $el } } catch {}
      }
      if ($byName.ContainsKey('Welcome to NEXORA Browser')) {
        $wiz = $byName['Welcome to NEXORA Browser']
        if (-not $wizSeen) { Note 'onboarding wizard found - dismissing'; $wizSeen = $true }
        $btn = $null
        foreach ($el in (All-Elements $wiz)) {
          try { if ($el.Current.Name -eq 'Skip') { $btn = $el; break } } catch {}
        }
        if (-not $btn) {
          foreach ($el in (All-Elements $wiz)) {
            try { if ($el.Current.Name -eq 'Next') { $btn = $el; break } } catch {}
          }
        }
        if ($btn -and (Invoke-Element $btn)) { Note 'onboarding button clicked'; Start-Sleep 2 }
      }
      if ($byName.ContainsKey('Settings')) { Note 'first-run gate lifted (Settings reachable)'; return $true }
    }
    Start-Sleep 3
  }
  return $false
}
function Dismiss-WhatsNew {
  if (Test-TextPresent "What$([char]0x2019)s new") {
    Note "What's new dialog present - closing"
    try { Click-ButtonAfterText "What$([char]0x2019)s new" 'Close' 30 | Out-Null } catch { Note "What's new close failed: $($_.Exception.Message)" }
    Start-Sleep 2
  }
}
function Dismiss-UpdatePromptIfPresent($label) {
  foreach ($v in @('2.3.1', '2.3.2')) {
    $title = "NEXORA Browser $v is available"
    if (Test-TextPresent $title) {
      Note "${label}: background update prompt is up ($v) - answering Later"
      Save-Shot "ui-prompt-$label.png"
      Click-ButtonAfterText $title 'Later' 60 | Out-Null
      Start-Sleep 3
      return $true
    }
  }
  return $false
}
function Open-UpdatesCard($label) {
  if (-not (Activate-App)) { throw "${label}: could not activate the app window" }
  Dismiss-WhatsNew
  Dismiss-UpdatePromptIfPresent $label | Out-Null
  Click-Button 'Settings' 90 | Out-Null
  Click-Button 'Updates' 90 | Out-Null
  $el = Wait-Element 'Update status' 90
  if (-not $el) { Dump-Tree "uia-updates-open-fail-$label.txt"; Save-Shot "fail-updates-open-$label.png"; throw "${label}: Updates card did not open" }
  Note "${label}: Settings -> Updates open"
}
function Refresh-UpdatesCard {
  try {
    Click-Button 'About' 30 | Out-Null
    Click-Button 'Updates' 30 | Out-Null
    Wait-Element 'Update status' 30 | Out-Null
  } catch { Note "updates card refresh failed: $($_.Exception.Message)" }
}
function Wait-UiAnyText($texts, $timeoutSec, $label) {
  $deadline = (Get-Date).AddSeconds($timeoutSec)
  while ((Get-Date) -lt $deadline) {
    foreach ($t in $texts) { if (Test-TextPresent $t) { Note "${label}: UI shows '$t'"; return $t } }
    Start-Sleep 2
  }
  return $null
}
function Wait-Until($label, $timeoutSec, $condition) {
  $deadline = (Get-Date).AddSeconds($timeoutSec)
  while ((Get-Date) -lt $deadline) {
    if (& $condition) { return $true }
    Start-Sleep 2
  }
  Note "${label}: timed out after ${timeoutSec}s"
  return $false
}

# ---------- staging state ----------
function Read-State {
  if (-not (Test-Path $stateFile)) { return $null }
  try { return (Get-Content $stateFile -Raw | ConvertFrom-Json) } catch { return $null }
}
function Save-StateCopy($name) {
  if (Test-Path $stateFile) { Copy-Item $stateFile (Join-Path $ev $name) -Force }
  if (Test-Path $stagingDir) {
    Get-ChildItem $stagingDir | Select-Object Name, Length | Out-String | Set-Content (Join-Path $ev "$name.dir.txt")
  }
}
function Get-StagedPackagePath($state) {
  if (-not $state -or -not $state.staged) { return $null }
  $file = $state.staged.file
  if (-not $file) { $file = 'package.bin' }
  return (Join-Path $stagingDir $file)
}
function Assert-StagedValid($label, $version) {
  $s = Read-State
  Assert ($s -and $s.staged) "${label}: nothing staged in state.json"
  Assert ($s.staged.version -eq $version) "${label}: staged version $($s.staged.version), expected $version"
  $pkg = Get-StagedPackagePath $s
  Assert (Test-Path $pkg) "${label}: staged package file missing: $pkg"
  $item = Get-Item $pkg
  Assert ($item.Length -eq [int64]$s.staged.size) "${label}: staged size $($item.Length) != recorded $($s.staged.size)"
  $sha = (Get-FileHash $pkg -Algorithm SHA256).Hash.ToLower()
  Assert ($sha -eq $s.staged.sha256) "${label}: staged sha256 $sha != recorded $($s.staged.sha256)"
  Note "${label}: staged $version verified on disk ($($item.Length) bytes, sha256 $sha)"
  return $s
}
function Assert-NothingStaged($label) {
  $s = Read-State
  Assert (-not ($s -and $s.staged)) "${label}: a package is staged ($($s.staged.version)) but none may be ready"
  $pkgs = @()
  if (Test-Path $stagingDir) { $pkgs = @(Get-ChildItem $stagingDir -Filter 'package*.bin' -ErrorAction SilentlyContinue) }
  Note "${label}: nothing staged in state.json; package files on disk: $($pkgs.Count)$(if ($pkgs.Count) { ' (' + (($pkgs | Select-Object -ExpandProperty Name) -join ', ') + ')' })"
  return $s
}
function Assert-ProfileIntact($label) {
  $f = Find-ProfileFile 'S6F Control'
  Assert ($f) "${label}: control profile file missing (profiles must never be deleted for recovery)"
  $sha = (Get-FileHash $f -Algorithm SHA256).Hash.ToLower()
  Assert ($sha -eq $script:profileHash) "${label}: control profile changed ($sha != baseline $($script:profileHash))"
}

# ---------- local update server ----------
function Set-Mode($mode, $manifestDelay = 0, $dripChunk = 262144, $dripDelay = 0.25) {
  $ctl = [ordered]@{ mode = $mode; manifest_delay_s = $manifestDelay; drip_chunk = $dripChunk; drip_delay_s = $dripDelay }
  ($ctl | ConvertTo-Json) | Set-Content $controlFile
  Note "server mode -> $mode (manifest_delay=${manifestDelay}s drip_chunk=$dripChunk drip_delay=${dripDelay}s)"
}
function Get-ServerHealth {
  try { return Invoke-RestMethod 'http://127.0.0.1:8799/health' -TimeoutSec 3 } catch { return $null }
}
function Start-Server {
  if ($script:serverProc -and -not $script:serverProc.HasExited) { Note 'server already running'; return }
  $python = (Get-Command python -ErrorAction SilentlyContinue).Source
  if (-not $python) { $python = (Get-Command python3).Source }
  # Quote every path: Start-Process joins ArgumentList unquoted and
  # the R3 setup name contains spaces.
  $q = { param($v) '"' + $v + '"' }
  $args = @((& $q $ServerScript), '--port', '8799', '--package', (& $q $R2Package), '--latest-json', (& $q $R2LatestJson), '--package232', (& $q $R3Package), '--sig232', (& $q $R3Sig), '--control', (& $q $controlFile), '--log', (& $q $serverLog))
  $script:serverProc = Start-Process $python -ArgumentList $args -PassThru -WindowStyle Hidden `
    -RedirectStandardOutput (Join-Path $ev 'server-stdout.txt') -RedirectStandardError (Join-Path $ev 'server-stderr.txt')
  $ok = Wait-Until 'server-start' 30 { $null -ne (Get-ServerHealth) }
  Assert $ok 'local update server did not start'
  Note "local update server running (pid $($script:serverProc.Id))"
}
function Stop-Server($why) {
  if ($script:serverProc -and -not $script:serverProc.HasExited) {
    Stop-Process -Id $script:serverProc.Id -Force -ErrorAction SilentlyContinue
    Note "local update server killed ($why) - endpoint connection loss is a genuine socket failure for the app"
  }
  $script:serverProc = $null
  Start-Sleep 2
}
function Get-ServerLogEvents {
  if (-not (Test-Path $serverLog)) { return @() }
  $events = @()
  foreach ($line in (Get-Content $serverLog)) {
    if ($line.Trim()) { try { $events += ($line | ConvertFrom-Json) } catch {} }
  }
  return $events
}

# ---------- card actions ----------
function Click-Check($label) {
  Note "${label}: clicking Check now (app card)"
  try { Click-Button 'Check for application updates' 60 | Out-Null }
  catch { Click-Button 'Check now' 30 | Out-Null }
}
function Check-And-WaitAvailable($label, $version) {
  $texts = @("Version $version is available", "Update $version is ready to install",
             "Update $version is ready. You chose to install it later.", 'Could not check for updates', 'Up to date')
  $pre = @($texts | Where-Object { Test-TextPresent $_ })
  Click-Check $label
  $checking = "Checking for updates$([char]0x2026)"
  $sawChecking = $false
  $deadline = (Get-Date).AddSeconds(180)
  $graceUntil = (Get-Date).AddSeconds(15)
  while ((Get-Date) -lt $deadline) {
    if (Test-TextPresent $checking) { $sawChecking = $true }
    else {
      foreach ($t in $texts) {
        if ((Test-TextPresent $t) -and ($sawChecking -or ($pre -notcontains $t) -or ((Get-Date) -gt $graceUntil))) {
          Note "${label}: check settled, UI shows '$t' (checking observed: $sawChecking)"
          return $t
        }
      }
    }
    Start-Sleep 2
  }
  throw "${label}: check produced no recognisable card state within 180s"
}
function Download-And-WaitFailure($label, $expectedKind) {
  $before = Read-State
  $beforeAt = if ($before -and $before.last_failure) { [int64]$before.last_failure.at } else { 0 }
  Note "${label}: clicking Download update (expecting failure kind=$expectedKind)"
  Click-Button 'Download update' 60 | Out-Null
  $ok = Wait-Until $label 180 {
    $s = Read-State
    return ($s -and $s.last_failure -and $s.last_failure.kind -eq $expectedKind -and [int64]$s.last_failure.at -gt $beforeAt -and -not $s.staged)
  }
  $s = Read-State
  Save-StateCopy "state-$label.json"
  Assert $ok "${label}: expected last_failure kind=$expectedKind with nothing staged; state: staged=$($s.staged.version) last_failure=$($s.last_failure.kind)/$($s.last_failure.version)"
  $ui = Wait-UiAnyText @('Could not check for updates') 60 $label
  Assert $ui "${label}: card did not show the failure state"
  Note "${label}: failure recorded kind=$($s.last_failure.kind) version=$($s.last_failure.version); card shows failure, no ready claim"
  Assert-NothingStaged $label | Out-Null
  Assert-StillR1 $label
  Assert-ProfileIntact $label
  Save-Shot "ui-$label.png"
}
function Download-And-WaitStaged($label, $version) {
  Note "${label}: clicking Download update (expecting staged $version)"
  Click-Button 'Download update' 60 | Out-Null
  $ok = Wait-Until $label 300 {
    $s = Read-State
    return ($s -and $s.staged -and $s.staged.version -eq $version)
  }
  Save-StateCopy "state-$label.json"
  Assert $ok "${label}: $version was not staged within 300s"
  Assert-StagedValid $label $version | Out-Null
  Refresh-UpdatesCard
  $ui = Wait-UiAnyText @("Update $version is ready to install", "Update $version is ready. You chose to install it later.") 120 $label
  Assert $ui "${label}: staged on disk but card never showed ready/deferred"
  Assert-StillR1 $label
  Assert-ProfileIntact $label
  Save-Shot "ui-$label.png"
}
function Relaunch-App($label) {
  Start-Process $exe
  $h = Wait-Health 60
  Assert ($h -and $h.version -eq '2.3.0') "${label}: health after relaunch is $($h.version), expected 2.3.0"
  if (-not (Activate-App)) { throw "${label}: could not activate the app window after relaunch" }
  if (-not (Wait-Gate 600)) { Save-Shot "fail-gate-$label.png"; throw "${label}: main UI did not return after relaunch" }
  Dismiss-WhatsNew
}

# ---------- local API (profile creation; JWT minted in memory) ----------
function ConvertTo-Base64Url([byte[]]$bytes) {
  return [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}
function Get-ApiToken {
  $settings = Get-Content $settingsPath -Raw | ConvertFrom-Json
  $secret = $settings.api_secret
  Assert $secret 'settings.json carries no api_secret; cannot mint an API token'
  $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  $header = ConvertTo-Base64Url ([Text.Encoding]::UTF8.GetBytes('{"alg":"HS256","typ":"JWT"}'))
  $payload = ConvertTo-Base64Url ([Text.Encoding]::UTF8.GetBytes("{`"sub`":`"shardx-api`",`"iat`":$now,`"exp`":$($now + 3600)}"))
  $unsigned = "$header.$payload"
  $hmac = New-Object System.Security.Cryptography.HMACSHA256
  $hmac.Key = [Text.Encoding]::UTF8.GetBytes($secret)
  $sig = ConvertTo-Base64Url ($hmac.ComputeHash([Text.Encoding]::UTF8.GetBytes($unsigned)))
  return "$unsigned.$sig"
}
function Invoke-Api($method, $path, $body) {
  $headers = @{ Authorization = "Bearer $(Get-ApiToken)" }
  $params = @{ Method = $method; Uri = "http://127.0.0.1:40325$path"; Headers = $headers; TimeoutSec = 60 }
  if ($null -ne $body) { $params.Body = ($body | ConvertTo-Json -Depth 30); $params.ContentType = 'application/json' }
  $resp = Invoke-WebRequest @params -SkipHttpErrorCheck
  Assert ($resp.StatusCode -lt 400) "API $method $path failed: HTTP $($resp.StatusCode) $($resp.Content)"
  if ($resp.Content) { return ($resp.Content | ConvertFrom-Json) }
  return $null
}
function Find-ProfileFile($name) {
  if (-not (Test-Path $profilesDir)) { return $null }
  foreach ($f in (Get-ChildItem $profilesDir -Filter '*.json')) {
    try {
      $j = Get-Content $f.FullName -Raw | ConvertFrom-Json
      if ($j.name -eq $name) { return $f.FullName }
    } catch {}
  }
  return $null
}

try {
  Note "evidence dir: $ev"
  foreach ($f in @($SetupExe, $R2Package, $R2LatestJson, $R3Package, $R3Sig, $ServerScript)) {
    Assert (Test-Path $f) "input not found: $f"
  }
  $script:summary.hashes['r1_local_setup_sha256'] = (Get-FileHash $SetupExe -Algorithm SHA256).Hash.ToLower()
  $script:r2Sha = (Get-FileHash $R2Package -Algorithm SHA256).Hash.ToLower()
  $script:summary.hashes['r2_package_sha256'] = $script:r2Sha
  Note "R1 (local-endpoint rehearsal build) sha256 $($script:summary.hashes['r1_local_setup_sha256'])"
  Note "R2 package sha256 $script:r2Sha ($((Get-Item $R2Package).Length) bytes)"
  $script:r3Sha = (Get-FileHash $R3Package -Algorithm SHA256).Hash.ToLower()
  $script:summary.hashes['r3_package_sha256'] = $script:r3Sha
  Note "R3 (2.3.2) package sha256 $script:r3Sha ($((Get-Item $R3Package).Length) bytes)"

  # ================= Setup (fatal on failure) =================
  Set-Mode 'none'
  Start-Server
  $p = Start-Process $SetupExe -ArgumentList '/S' -Wait -PassThru
  Note "silent install exit code: $($p.ExitCode)"
  Assert ($p.ExitCode -eq 0) 'silent install of R1 failed'
  Start-Sleep 3
  Assert (Test-Path $exe) "installed exe not found: $exe"
  Assert ((Get-ExeVersion) -eq '2.3.0') "installed FileVersion $(Get-ExeVersion), expected 2.3.0"

  Start-Process $exe
  for ($i = 0; $i -lt 120 -and -not (Test-Path $settingsPath); $i++) { Start-Sleep 1 }
  Assert (Test-Path $settingsPath) 'settings.json was not created on first launch'
  Force-Stop-App 'settings edit (setup)'
  $settings = Get-Content $settingsPath -Raw | ConvertFrom-Json
  $settings.api_enabled = $true
  $settings.minimize_to_tray = $false
  $settings | ConvertTo-Json -Depth 10 | Set-Content $settingsPath
  Note 'settings: api_enabled=true, minimize_to_tray=false (rig-controlled)'

  Relaunch-App 'setup'
  Save-Shot 'ui-00-main-r1.png'
  $fp = (Invoke-Api 'GET' '/fingerprint/new' $null).fingerprint
  Assert ($fp -and $fp.navigator -and $fp.navigator.user_agent) 'GET /fingerprint/new returned no user_agent'
  Invoke-Api 'POST' '/profiles' @{ name = 'S6F Control'; fingerprint = $fp } | Out-Null
  Start-Sleep 3
  $profFile = Find-ProfileFile 'S6F Control'
  Assert $profFile 'S6F Control profile file not stored'
  $script:profileHash = (Get-FileHash $profFile -Algorithm SHA256).Hash.ToLower()
  $script:summary.hashes['profile_baseline_sha256'] = $script:profileHash
  Note "control profile baseline sha256 $script:profileHash"
  Copy-Item $profFile (Join-Path $ev 'profile-s6f-control-baseline.json') -Force

  Open-UpdatesCard 'setup'
  Click-Check 'setup'
  $ui = Wait-UiAnyText @('Up to date') 120 'setup'
  Assert $ui 'setup: with the server offering 2.3.0 the card did not reach Up to date (local endpoint not being read?)'
  Save-Shot 'ui-00-updates-up-to-date.png'
  Note 'setup complete: local endpoint read by the installed app, up to date on 2.3.0'

  # ================= S1 concurrent app checks (6F.7) =================
  Scenario 's01-concurrent-checks' 'installed app: background check (8s timer) overlaps a user Check now against a 12s-delayed manifest; server-side concurrency count' {
    Quit-App-Normal 's01-quit'
    Set-Mode 'good' 12
    Relaunch-App 's01'
    Open-UpdatesCard 's01'
    Click-Check 's01'
    $ok = Wait-Until 's01-staged' 300 {
      $s = Read-State
      return ($s -and $s.staged -and $s.staged.version -eq '2.3.1')
    }
    Dismiss-UpdatePromptIfPresent 's01' | Out-Null
    Assert $ok 's01: 2.3.1 was not staged after concurrent checks'
    $health = Get-ServerHealth
    Note "s01: server manifest_peak=$($health.manifest_peak) manifest_requests=$($health.manifest_requests) package_requests=$($health.package_requests)"
    $script:summary['s01_manifest_peak'] = $health.manifest_peak
    Assert ($health.manifest_peak -ge 2) "s01: manifest requests never overlapped (peak=$($health.manifest_peak)); concurrency not proven"
    $s = Assert-StagedValid 's01' '2.3.1'
    Assert ($s.staged.sha256 -eq $script:r2Sha) 's01: staged package is not byte-identical to genuine R2'
    $pkgs = @(Get-ChildItem $stagingDir -Filter 'package*.bin')
    Assert ($pkgs.Count -eq 1) "s01: expected exactly one staged package file, found $($pkgs.Count)"
    Refresh-UpdatesCard
    $ui = Wait-UiAnyText @('Update 2.3.1 is ready to install', 'Update 2.3.1 is ready. You chose to install it later.') 120 's01'
    Assert $ui 's01: card did not show ready/deferred after concurrent checks'
    Save-StateCopy 'state-s01.json'
    Save-Shot 'ui-s01.png'
    Assert-StillR1 's01'
    Assert-ProfileIntact 's01'
  }

  # ================= S2 network loss during revalidation (6F.7) =================
  Scenario 's02-network-loss-revalidation' 'installed app: update server process killed (connection refused) while a valid staged package is revalidated via Check now; offline path must revalidate staged metadata' {
    $before = Assert-StagedValid 's02-before' '2.3.1'
    if (Test-TextPresent 'Update 2.3.1 is ready to install') {
      Click-Button 'Later' 60 | Out-Null
      $ok = Wait-Until 's02-deferred' 60 { (Read-State).deferred_version -eq '2.3.1' }
      Assert $ok 's02: Later did not persist deferred_version'
      Refresh-UpdatesCard
    }
    Stop-Server 's02 network loss during revalidation'
    Click-Check 's02'
    # The deferred wording is already on the card before the click, so
    # a text wait would prove nothing: give the offline check time to
    # complete, then assert the card still shows the staged offer and
    # no failure was recorded.
    Start-Sleep 20
    Assert (-not (Test-TextPresent 'Could not check for updates')) 's02: offline check surfaced as a failure instead of restoring the staged offer'
    $ui = Wait-UiAnyText @('Update 2.3.1 is ready. You chose to install it later.', 'Update 2.3.1 is ready to install') 60 's02'
    Assert $ui 's02: offline check did not restore the staged offer (card lost the ready update)'
    $st = Read-State
    Assert (-not ($st -and $st.last_failure)) "s02: a failure was recorded during offline revalidation: $($st.last_failure.kind)" 
    $after = Assert-StagedValid 's02-after' '2.3.1'
    Assert ($after.staged.sha256 -eq $before.staged.sha256) 's02: staged package changed across offline revalidation'
    Save-StateCopy 'state-s02.json'
    Save-Shot 'ui-s02.png'
    Assert-StillR1 's02'
    Assert-ProfileIntact 's02'
    Set-Mode 'good'
    Start-Server
  }

  # ================= S3 post-download tamper (revalidation) =================
  Scenario 's03-staged-byte-tamper' 'post-download mutation (labelled): one staged byte flipped on disk; status revalidation must discard as integrity. Proves revalidation, not the download path' {
    $s = Assert-StagedValid 's03-before' '2.3.1'
    $pkg = Get-StagedPackagePath $s
    $bytes = [IO.File]::ReadAllBytes($pkg)
    $bytes[2MB] = $bytes[2MB] -bxor 0xFF
    [IO.File]::WriteAllBytes($pkg, $bytes)
    Note 's03: flipped one byte of the staged package on disk (same size)'
    Refresh-UpdatesCard
    $ok = Wait-Until 's03' 120 {
      $st = Read-State
      return ($st -and -not $st.staged -and $st.last_failure -and $st.last_failure.kind -eq 'integrity')
    }
    Save-StateCopy 'state-s03.json'
    Assert $ok 's03: tampered staged package was not discarded as integrity on revalidation'
    $ui = Wait-UiAnyText @('Could not check for updates') 60 's03'
    Assert $ui 's03: card did not show a failure state after tamper rejection'
    Observe 's03: card failure wording is "Could not check for updates" even though the failure was staged-package integrity (status phase=failed shares the check-failure copy); honest that it failed, imprecise about why'
    Assert-NothingStaged 's03' | Out-Null
    Save-Shot 'ui-s03.png'
    Assert-StillR1 's03'
    Assert-ProfileIntact 's03'
  }

  # ================= S4 retry after failure succeeds =================
  Scenario 's04-retry-after-failure' 'installed app: genuine package re-downloaded after the s03 rejection' {
    Set-Mode 'good'
    $seen = Check-And-WaitAvailable 's04' '2.3.1'
    Assert ($seen -eq 'Version 2.3.1 is available') "s04: expected available state, saw '$seen'"
    Download-And-WaitStaged 's04' '2.3.1'
    $s = Read-State
    Assert ($s.staged.sha256 -eq $script:r2Sha) 's04: re-downloaded package is not byte-identical to genuine R2'
  }

  # ================= S3b recorded-hash mismatch (revalidation) =================
  Scenario 's03b-recorded-hash-mismatch' 'post-download mutation (labelled): recorded sha256 in state.json zeroed; status revalidation must discard as integrity' {
    $s = Read-State
    Assert ($s -and $s.staged) 's03b: precondition failed, nothing staged'
    $s.staged.sha256 = '0' * 64
    ($s | ConvertTo-Json -Depth 30) | Set-Content $stateFile
    Note 's03b: zeroed the recorded staged sha256 in state.json'
    Refresh-UpdatesCard
    $ok = Wait-Until 's03b' 120 {
      $st = Read-State
      return ($st -and -not $st.staged -and $st.last_failure -and $st.last_failure.kind -eq 'integrity')
    }
    Save-StateCopy 'state-s03b.json'
    Assert $ok 's03b: recorded-hash mismatch was not discarded as integrity on revalidation'
    $ui = Wait-UiAnyText @('Could not check for updates') 60 's03b'
    Assert $ui 's03b: card did not show a failure state'
    Assert-NothingStaged 's03b' | Out-Null
    Save-Shot 'ui-s03b.png'
    Assert-StillR1 's03b'
    Assert-ProfileIntact 's03b'
  }

  # ================= download-path rejection scenarios =================
  Scenario 's05-invalid-signature' 'download path: genuine package, corrupted signature in manifest, served by local server to installed app' {
    Set-Mode 'badsig'
    $seen = Check-And-WaitAvailable 's05' '2.3.1'
    Assert ($seen -eq 'Version 2.3.1 is available') "s05: expected available, saw '$seen'"
    Download-And-WaitFailure 's05' 'signature'
  }
  Scenario 's06-mutated-package-download' 'download path: one package byte flipped in transit, genuine signature. NOTE: the updater manifest carries no announced hash, so download-path hash mismatch does not exist as a distinct case; mutated bytes are rejected by signature verification. Hash/integrity mismatch proper is s03/s03b revalidation' {
    Set-Mode 'mutate'
    $seen = Check-And-WaitAvailable 's06' '2.3.1'
    Assert ($seen -eq 'Version 2.3.1 is available') "s06: expected available, saw '$seen'"
    Download-And-WaitFailure 's06' 'signature'
  }
  Scenario 's07-truncated-package' 'download path: complete HTTP response carrying half the package (Content-Length = half), genuine signature' {
    Set-Mode 'truncated-package'
    $seen = Check-And-WaitAvailable 's07' '2.3.1'
    Assert ($seen -eq 'Version 2.3.1 is available') "s07: expected available, saw '$seen'"
    Download-And-WaitFailure 's07' 'signature'
  }
  Scenario 's08-truncated-transfer-cl-high' 'download path: Content-Length = full package, half sent, socket reset (incorrect/unsatisfied Content-Length)' {
    Set-Mode 'truncated-transfer'
    $seen = Check-And-WaitAvailable 's08' '2.3.1'
    Assert ($seen -eq 'Version 2.3.1 is available') "s08: expected available, saw '$seen'"
    Download-And-WaitFailure 's08' 'network'
  }
  Scenario 's09-content-length-low' 'download path: Content-Length = 1 MiB while the full package is written (declared length lies low); client receives a 1 MiB prefix' {
    Set-Mode 'cl-low'
    $seen = Check-And-WaitAvailable 's09' '2.3.1'
    Assert ($seen -eq 'Version 2.3.1 is available') "s09: expected available, saw '$seen'"
    Download-And-WaitFailure 's09' 'signature'
  }

  # ================= S10 connection lost mid-download =================
  Scenario 's10-connection-lost-mid-download' 'installed app: slow-drip download, server process killed mid-transfer (genuine TCP loss to the endpoint; not a real internet outage)' {
    Set-Mode 'drip' 0 262144 0.25
    $seen = Check-And-WaitAvailable 's10' '2.3.1'
    Assert ($seen -eq 'Version 2.3.1 is available') "s10: expected available, saw '$seen'"
    $bytesBefore = (Get-ServerHealth).package_bytes_sent
    Click-Button 'Download update' 60 | Out-Null
    $ok = Wait-Until 's10-dripping' 60 { ((Get-ServerHealth).package_bytes_sent - $bytesBefore) -gt 2MB }
    Assert $ok 's10: download never got under way (server sent <=2MiB)'
    Note "s10: download in flight (server sent >2MiB); killing the server mid-transfer"
    Save-Shot 'ui-s10-downloading.png'
    Stop-Server 's10 connection lost mid-download'
    $ok = Wait-Until 's10' 180 {
      $s = Read-State
      return ($s -and -not $s.staged -and $s.last_failure -and $s.last_failure.kind -eq 'network')
    }
    Save-StateCopy 'state-s10.json'
    Assert $ok 's10: mid-download connection loss was not recorded as a network failure with nothing staged'
    $ui = Wait-UiAnyText @('Could not check for updates') 60 's10'
    Assert $ui 's10: card did not show a failure state after connection loss'
    Assert-NothingStaged 's10' | Out-Null
    Save-Shot 'ui-s10.png'
    Assert-StillR1 's10'
    Assert-ProfileIntact 's10'
    Set-Mode 'good'
    Start-Server
  }

  # ================= S11 app closed mid-download =================
  Scenario 's11-app-closed-mid-download' 'installed app: ordinary quit (window close, minimize_to_tray=false) during a slow-drip download, then relaunch' {
    Set-Mode 'drip' 0 131072 0.3
    $seen = Check-And-WaitAvailable 's11' '2.3.1'
    Assert ($seen -eq 'Version 2.3.1 is available') "s11: expected available, saw '$seen'"
    $bytesBefore = (Get-ServerHealth).package_bytes_sent
    Click-Button 'Download update' 60 | Out-Null
    $ok = Wait-Until 's11-dripping' 60 { ((Get-ServerHealth).package_bytes_sent - $bytesBefore) -gt 1MB }
    Assert $ok 's11: download never got under way (server sent <=1MiB)'
    Save-Shot 'ui-s11-downloading.png'
    Note 's11: download in flight; quitting the app ordinarily mid-download'
    Quit-App-Normal 's11-quit'
    $s = Read-State
    Assert (-not ($s -and $s.staged)) 's11: a package was staged despite the app closing mid-download'
    Save-StateCopy 'state-s11-after-quit.json'
    Assert-StillR1 's11-after-quit'
    Set-Mode 'none'
    Relaunch-App 's11'
    Open-UpdatesCard 's11'
    Assert (-not (Test-TextPresent 'Update 2.3.1 is ready to install')) 's11: card claims a ready update after mid-download quit + relaunch'
    Click-Check 's11'
    $ui = Wait-UiAnyText @('Up to date') 120 's11'
    Assert $ui 's11: card did not reach Up to date after relaunch with no update offered'
    Assert-NothingStaged 's11' | Out-Null
    Save-Shot 'ui-s11.png'
    Assert-StillR1 's11'
    Assert-ProfileIntact 's11'
  }

  # ================= S12 interrupted .part left behind =================
  Scenario 's12-part-left-behind' 'simulated crash residue (labelled): planted package.bin.part + state.json.part + orphan package files while app closed, then relaunch. A real mid-staging-write crash is not inducible on demand; 6B rig phase E + unit tests cover the sweep' {
    Quit-App-Normal 's12-quit'
    New-Item -ItemType Directory -Force $stagingDir | Out-Null
    [IO.File]::WriteAllBytes((Join-Path $stagingDir 'package.bin.part'), (New-Object byte[] 1000))
    [IO.File]::WriteAllBytes((Join-Path $stagingDir 'state.json.part'), (New-Object byte[] 100))
    [IO.File]::WriteAllBytes((Join-Path $stagingDir 'package.bin'), (New-Object byte[] 2000))
    $orphanGen = 'package-' + ('a' * 64) + '.bin'
    [IO.File]::WriteAllBytes((Join-Path $stagingDir $orphanGen), (New-Object byte[] 2000))
    Note 's12: planted .part files, legacy orphan package.bin and a fresh generation orphan'
    Save-StateCopy 'state-s12-planted.json'
    Set-Mode 'none'
    Relaunch-App 's12'
    Open-UpdatesCard 's12'
    Assert (-not (Test-Path (Join-Path $stagingDir 'package.bin.part'))) 's12: package.bin.part was not swept on relaunch'
    Assert (-not (Test-Path (Join-Path $stagingDir 'state.json.part'))) 's12: state.json.part was not swept on relaunch'
    Assert (-not (Test-Path (Join-Path $stagingDir 'package.bin'))) 's12: orphan legacy package.bin was not swept'
    if (Test-Path (Join-Path $stagingDir $orphanGen)) {
      Observe 's12: fresh unreferenced generation orphan remains on disk after relaunch (by design: read-path sweep only removes generation files older than 1h so a concurrent staging commit cannot be deleted; it is unreferenced, never ready, never installed)'
    } else {
      Note 's12: generation orphan was swept'
    }
    $s = Read-State
    Assert (-not ($s -and $s.staged)) 's12: planted residue became a staged/ready package'
    Assert (-not (Test-TextPresent 'Update 2.3.1 is ready to install')) 's12: card claims a ready update from planted residue'
    Click-Check 's12'
    $ui = Wait-UiAnyText @('Up to date') 120 's12'
    Assert $ui 's12: card did not reach Up to date'
    Save-StateCopy 'state-s12.json'
    Save-Shot 'ui-s12.png'
    Assert-StillR1 's12'
    Assert-ProfileIntact 's12'
  }

  # ================= S13 retry after interruption succeeds =================
  Scenario 's13-retry-after-interruption' 'installed app: genuine download after connection-loss, mid-download quit and .part residue scenarios, with no profile deletion' {
    Set-Mode 'good'
    $seen = Check-And-WaitAvailable 's13' '2.3.1'
    Assert ($seen -eq 'Version 2.3.1 is available') "s13: expected available, saw '$seen'"
    Download-And-WaitStaged 's13' '2.3.1'
    $s = Read-State
    Assert ($s.staged.sha256 -eq $script:r2Sha) 's13: retried package is not byte-identical to genuine R2'
    $pkgs = @(Get-ChildItem $stagingDir -Filter 'package*.bin')
    Assert ($pkgs.Count -eq 1) "s13: expected exactly one package file after retry (planted orphan swept by staging), found $($pkgs.Count)"
  }

  # ================= S14 check/download concurrency (6F.7) =================
  Scenario 's14-check-download-concurrency' 'installed app: user Check now overlaps the background check (10s manifest delay); Download update clicked while a slow download is already in flight must be refused or no-op, with exactly one package transfer' {
    Quit-App-Normal 's14-quit'
    # Rig isolation reset between scenarios (labelled): remove the
    # staging area while the app is closed so the background flow
    # starts clean. Profiles/settings are untouched.
    if (Test-Path $stagingDir) { Remove-Item $stagingDir -Recurse -Force }
    Note 's14: staging area reset by the rig while app closed (isolation, not app behaviour)'
    $pkgReqBefore = (Get-ServerHealth).package_requests
    Set-Mode 'drip' 10 262144 0.4
    Relaunch-App 's14'
    Open-UpdatesCard 's14'
    Click-Check 's14'
    $seen = Wait-UiAnyText @('Version 2.3.1 is available', 'Update 2.3.1 is ready to install', 'Update 2.3.1 is ready. You chose to install it later.', 'Could not check for updates') 180 's14'
    Assert $seen 's14: user check produced no card state'
    Note "s14: user check returned '$seen'; clicking Download update while a download may already be in flight"
    if (Test-TextPresent 'Download update') {
      Click-Button 'Download update' 60 | Out-Null
      Start-Sleep 5
      if (Test-TextPresent 'Could not check for updates') {
        Note 's14: second download was refused while one was in flight (card shows failure; native operation lock)'
      } elseif (Test-TextPresent "Downloading update 2.3.1$([char]0x2026)") {
        Note 's14: this click started the download (background download had not yet claimed the operation lock)'
      } else {
        Note 's14: download click outcome not directly labelled in UI; server log + staged result are the evidence'
      }
      Save-Shot 'ui-s14-download-click.png'
    } else {
      Note 's14: no Download button (background flow already staged or is presenting ready); concurrency evidence is the server log'
    }
    $ok = Wait-Until 's14-staged' 300 {
      $s = Read-State
      return ($s -and $s.staged -and $s.staged.version -eq '2.3.1')
    }
    Dismiss-UpdatePromptIfPresent 's14' | Out-Null
    Assert $ok 's14: 2.3.1 was not staged after concurrent check/download'
    $health = Get-ServerHealth
    $pkgDelta = $health.package_requests - $pkgReqBefore
    Note "s14: package_requests delta=$pkgDelta manifest_peak=$($health.manifest_peak)"
    $script:summary['s14_package_requests_delta'] = $pkgDelta
    Assert ($pkgDelta -eq 1) "s14: expected exactly one package transfer, server saw $pkgDelta"
    $s = Assert-StagedValid 's14' '2.3.1'
    Assert ($s.staged.sha256 -eq $script:r2Sha) 's14: staged package is not byte-identical to genuine R2'
    $pkgs = @(Get-ChildItem $stagingDir -Filter 'package*.bin')
    Assert ($pkgs.Count -eq 1) "s14: expected exactly one staged package file, found $($pkgs.Count)"
    Refresh-UpdatesCard
    $ui = Wait-UiAnyText @('Update 2.3.1 is ready to install', 'Update 2.3.1 is ready. You chose to install it later.') 120 's14'
    Assert $ui 's14: card did not settle on ready/deferred after concurrency'
    Save-StateCopy 'state-s14.json'
    Save-Shot 'ui-s14.png'
    Assert-StillR1 's14'
    Assert-ProfileIntact 's14'
  }

  # ================= S15 C3 supersede preservation =================
  Scenario 's15-supersede-preserve-oversized-apply-refused-valid-retry' 'C3: valid 2.3.1 staged+deferred; offer 2.3.2 -> check preserves staged byte-identical with superseded_by marker, card shows 2.3.2 available not ready; oversized download fails -> staged intact, status failed; apply of old 2.3.1 refused under differing fresh 2.3.2 offer; valid retry stages genuine signed 2.3.2 atomically' {
    $before = Assert-StagedValid 's15-before' '2.3.1'
    $beforeSha = $before.staged.sha256
    Assert ($beforeSha -eq $script:r2Sha) 's15: staged 2.3.1 is not the genuine R2 package'
    if (Test-TextPresent 'Update 2.3.1 is ready to install') {
      Click-Button 'Later' 60 | Out-Null
      Wait-Until 's15-deferred' 60 { (Read-State).deferred_version -eq '2.3.1' } | Out-Null
      Refresh-UpdatesCard
    }
    $s = Read-State
    Assert ($s.deferred_version -eq '2.3.1') "s15: 2.3.1 not deferred before the 2.3.2 offer (deferred=$($s.deferred_version))"
    Note 's15: 2.3.1 staged + deferred; offering 2.3.2 (oversized)'
    Set-Mode 'oversized'
    $seen = Check-And-WaitAvailable 's15' '2.3.2'
    Note "s15: check for 2.3.2 returned '$seen'"
    Assert ($seen -eq 'Version 2.3.2 is available') "s15: card does not show 2.3.2 available after the superseding check (shows '$seen')"
    Assert (-not (Test-TextPresent 'Update 2.3.1 is ready to install')) 's15: superseded 2.3.1 still presented as ready'
    Assert (-not (Test-TextPresent 'Update 2.3.1 is ready. You chose to install it later.')) 's15: superseded 2.3.1 still presented as deferred-ready'
    Assert (-not (Test-TextPresent 'Restart now')) 's15: Restart now offered for the superseded package'
    $mid = Read-State
    Save-StateCopy 'state-s15-after-check.json'
    Save-Shot 'ui-s15-after-check.png'
    Assert ($mid -and $mid.staged -and $mid.staged.version -eq '2.3.1' -and $mid.staged.sha256 -eq $beforeSha) `
      's15: staged 2.3.1 was NOT preserved byte-identical across the 2.3.2 check'
    Assert ($mid.superseded_by -eq '2.3.2') "s15: superseded_by marker is '$($mid.superseded_by)', expected '2.3.2'"
    Assert-StagedValid 's15-after-check' '2.3.1' | Out-Null
    Note "s15: after 2.3.2 check staged 2.3.1 preserved byte-identical, superseded_by=$($mid.superseded_by), card shows 2.3.2 available not ready"
    # Oversized replacement download fails; staged intact, status failed.
    Assert (Test-TextPresent 'Download update') 's15: no Download update button for the 2.3.2 offer'
    $bytesBefore = (Get-ServerHealth).package_bytes_sent
    Click-Button 'Download update' 60 | Out-Null
    $ok = Wait-Until 's15' 180 {
      $st = Read-State
      return ($st -and $st.last_failure -and $st.last_failure.kind -eq 'too-large' -and $st.last_failure.version -eq '2.3.2')
    }
    $sent = (Get-ServerHealth).package_bytes_sent - $bytesBefore
    Note "s15: oversized transfer aborted; server had sent $sent bytes of the announced 600 MiB when the client went away"
    $script:summary['s15_oversized_bytes_sent'] = $sent
    Assert $ok 's15: oversized download was not recorded as too-large for 2.3.2'
    Assert ($sent -lt 64MB) "s15: bound did not trip early in the transfer (server sent $sent bytes)"
    $ui = Wait-UiAnyText @('Could not check for updates') 60 's15'
    Assert $ui 's15: card did not show the failed status after the oversized replacement'
    $s = Read-State
    Save-StateCopy 'state-s15-after-oversized.json'
    Save-Shot 'ui-s15-after-oversized.png'
    Assert ($s.staged -and $s.staged.version -eq '2.3.1' -and $s.staged.sha256 -eq $beforeSha) `
      's15: valid staged 2.3.1 was NOT preserved byte-identical across the oversized replacement attempt'
    Assert ($s.superseded_by -eq '2.3.2') "s15: superseded_by marker lost after oversized failure ('$($s.superseded_by)')"
    Assert (-not $s.install_attempt) 's15: install_attempt recorded during oversized failure'
    Assert-StagedValid 's15-after-oversized' '2.3.1' | Out-Null
    Assert-StillR1 's15'
    Assert-ProfileIntact 's15'
    Note 's15: oversized replacement failed (too-large), status failed on card, staged 2.3.1 intact byte-identical'
    # Apply of the old version refused under the differing fresh
    # offer: offer returns to 2.3.1 so the card is ready again,
    # then the endpoint moves to 2.3.2 before Restart now is
    # confirmed; the native apply fresh-check must refuse.
    Set-Mode 'good'
    $seen = Check-And-WaitAvailable 's15-apply-pre' '2.3.1'
    Assert ($seen -in @('Update 2.3.1 is ready to install', 'Update 2.3.1 is ready. You chose to install it later.')) `
      "s15: card not ready/deferred again when the offer returned to 2.3.1 (shows '$seen')"
    $s = Read-State
    Assert (-not $s.superseded_by) "s15: superseded_by marker not cleared when the offer returned to 2.3.1 ('$($s.superseded_by)')"
    Note 's15: offer back to 2.3.1, marker cleared, card ready; now moving the endpoint to 2.3.2 and clicking Restart now'
    Set-Mode 'good232'
    Click-Button 'Restart now' 60 | Out-Null
    $title = 'NEXORA Browser 2.3.1 is available'
    $modal = Wait-UiAnyText @($title) 60 's15-apply'
    Assert $modal 's15: Restart now confirmation modal did not appear'
    Save-Shot 'ui-s15-apply-confirm.png'
    Click-ButtonAfterText $title 'Restart now' 60 | Out-Null
    $toast = $null
    $deadline = (Get-Date).AddSeconds(120)
    while ((Get-Date) -lt $deadline) {
      $hits = Find-ByNameLike "Couldn.t update the launcher|update changed|no longer available"
      if ($hits.Count -gt 0) { $toast = ($hits -join ' | '); break }
      if ((Get-ExeVersion) -ne '2.3.0') { break }
      Start-Sleep 2
    }
    Save-Shot 'ui-s15-apply-refused.png'
    Save-StateCopy 'state-s15-after-apply-refused.json'
    Assert $toast 's15: apply of old 2.3.1 under fresh 2.3.2 offer produced no refusal toast'
    Note "s15: apply of old refused: $toast"
    Assert-StillR1 's15-apply'
    $s = Read-State
    Assert ($s.staged -and $s.staged.version -eq '2.3.1' -and $s.staged.sha256 -eq $beforeSha) `
      's15: staged 2.3.1 not preserved byte-identical after the refused apply'
    Assert ($s.superseded_by -eq '2.3.2') "s15: superseded_by marker after refused apply is '$($s.superseded_by)', expected '2.3.2'"
    Assert (-not $s.install_attempt) 's15: install_attempt recorded although the apply was refused'
    Assert-ProfileIntact 's15-apply'
    Note 's15: apply of old refused under differing fresh offer; nothing installed, staged preserved, marker set, no install_attempt'
    # Valid retry: genuine signed 2.3.2 stages atomically.
    Refresh-UpdatesCard
    $seen = Check-And-WaitAvailable 's15-retry' '2.3.2'
    Assert ($seen -eq 'Version 2.3.2 is available') "s15: retry check does not show 2.3.2 available (shows '$seen')"
    Download-And-WaitStaged 's15-retry' '2.3.2'
    $s = Read-State
    Save-StateCopy 'state-s15-final.json'
    Save-Shot 'ui-s15-final.png'
    Assert ($s.staged.sha256 -eq $script:r3Sha) 's15: staged 2.3.2 is not byte-identical to the genuine signed R3 package'
    Assert (-not $s.superseded_by) "s15: superseded_by marker remains after 2.3.2 staged ('$($s.superseded_by)')"
    Assert (-not $s.install_attempt) 's15: install_attempt recorded although nothing was installed'
    $pkgs = @(Get-ChildItem $stagingDir -Filter 'package*.bin')
    Assert ($pkgs.Count -eq 1) "s15: expected exactly one staged package file after atomic replacement, found $($pkgs.Count)"
    Assert-StillR1 's15-final'
    Assert-ProfileIntact 's15-final'
    Note 's15: valid retry staged genuine 2.3.2 atomically (single package file, marker cleared); still on 2.3.0, nothing installed'
  }

  # ================= S16 recovery =================
  Scenario 's16-recovery-good-download' 'installed app: rig-labelled staging reset while closed, then genuine 2.3.1 download after the supersede scenario, no profile deletion' {
    Quit-App-Normal 's16-quit'
    if (Test-Path $stagingDir) { Remove-Item $stagingDir -Recurse -Force }
    Note 's16: staging area reset by the rig while app closed (isolation, not app behaviour)'
    Set-Mode 'good'
    Relaunch-App 's16'
    Open-UpdatesCard 's16'
    $seen = Check-And-WaitAvailable 's16' '2.3.1'
    if ($seen -eq 'Version 2.3.1 is available') {
      Download-And-WaitStaged 's16' '2.3.1'
    } else {
      Assert ($seen -in @('Update 2.3.1 is ready to install', 'Update 2.3.1 is ready. You chose to install it later.')) "s16: unexpected card state '$seen'"
      Assert-StagedValid 's16' '2.3.1' | Out-Null
      Save-Shot 'ui-s16.png'
    }
    $s = Read-State
    Assert ($s.staged.sha256 -eq $script:r2Sha) 's16: recovered package is not byte-identical to genuine R2'
    Assert-StillR1 's16'
    Assert-ProfileIntact 's16'
    Quit-App-Normal 's16-final-quit'
    Note 's16: recovery complete, ordinary quit clean, still on 2.3.0 (nothing installed in 6F.2/C3)'
  }

  $failed = @($script:scenarios | Where-Object { $_.status -eq 'fail' })
  if ($failed.Count -eq 0) { $script:summary.result = 'pass' }
  else { $script:summary.result = 'fail'; $script:summary.error = "$($failed.Count) scenario(s) failed: $(($failed | ForEach-Object { $_.name }) -join ', ')" }
  Note "6F.2 DOWNLOADS: $($script:scenarios.Count - $failed.Count)/$($script:scenarios.Count) scenarios passed"
} catch {
  $script:summary.result = 'fail'
  $script:summary.error = "$($_.Exception.Message)"
  Note "FATAL: $($_.Exception.Message)"
  try { Save-Shot 'fail-final.png' } catch {}
  try { Dump-Tree 'uia-fail-final.txt' } catch {}
  try { Save-StateCopy 'state-fail-final.json' } catch {}
  Force-Stop-App 'failure cleanup'
} finally {
  try { Stop-Server 'rig end' } catch {}
  $script:summary.scenarios = $script:scenarios
  $script:summary['ended_at'] = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
  ($script:summary | ConvertTo-Json -Depth 12) | Set-Content (Join-Path $ev 'summary.json')
  Note "summary.json written: result=$($script:summary.result)"
}
if ($script:summary.result -ne 'pass') { exit 1 }
exit 0
