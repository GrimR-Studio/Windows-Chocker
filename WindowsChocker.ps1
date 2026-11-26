#Requires -Version 5.1
<#
.SYNOPSIS
  Window's Chocker — choke unnecessary Windows drag off your machine.
.NOTES
  High Performance power plans force display brightness to 100%.
  v2 preserves / restores brightness and exposes a live slider.
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$Script:LogPath = Join-Path $PSScriptRoot 'chocker.log'
$Script:StatePath = Join-Path $PSScriptRoot 'chocker-state.json'
$Script:Version = '1.0.0'

function Write-ChockerLog {
    param([string]$Message)
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Add-Content -LiteralPath $Script:LogPath -Value $line -Encoding UTF8
}

function Save-State {
    param([hashtable]$State)
    ($State | ConvertTo-Json -Depth 8) | Set-Content -LiteralPath $Script:StatePath -Encoding UTF8
}

function Read-State {
    if (Test-Path -LiteralPath $Script:StatePath) {
        try { return Get-Content -LiteralPath $Script:StatePath -Raw | ConvertFrom-Json } catch { return $null }
    }
    return $null
}

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-DisplayBrightness {
    try {
        $b = Get-CimInstance -Namespace root/WMI -ClassName WmiMonitorBrightness -ErrorAction Stop |
            Select-Object -First 1
        if ($null -ne $b) { return [int]$b.CurrentBrightness }
    } catch {}
    try {
        # Fallback: power plan display brightness (AC)
        $out = powercfg /q SCHEME_CURRENT SUB_VIDEO VIDEONORMALLEVEL 2>&1 | Out-String
        if ($out -match 'Current AC Power Setting Index:\s*0x([0-9a-fA-F]+)') {
            return [Convert]::ToInt32($Matches[1], 16)
        }
    } catch {}
    return -1
}

function Set-DisplayBrightness {
    param([ValidateRange(0, 100)][int]$Percent)

    $ok = $false

    # 1) Power-plan brightness (this is what High Performance overwrote)
    try {
        powercfg /SETACVALUEINDEX SCHEME_CURRENT SUB_VIDEO VIDEONORMALLEVEL $Percent 2>$null | Out-Null
        powercfg /SETDCVALUEINDEX SCHEME_CURRENT SUB_VIDEO VIDEONORMALLEVEL $Percent 2>$null | Out-Null
        # Dimmed level a bit lower than normal
        $dim = [Math]::Max(5, [int]($Percent * 0.55))
        powercfg /SETACVALUEINDEX SCHEME_CURRENT SUB_VIDEO 0xf1fbfde2-a960-4165-9f88-50667911ce96 $dim 2>$null | Out-Null
        powercfg /SETDCVALUEINDEX SCHEME_CURRENT SUB_VIDEO 0xf1fbfde2-a960-4165-9f88-50667911ce96 $dim 2>$null | Out-Null
        powercfg /SETACTIVE SCHEME_CURRENT 2>$null | Out-Null
        $ok = $true
    } catch {}

    # 2) Hardware/WMI brightness (actual panel)
    try {
        $methods = Get-CimInstance -Namespace root/WMI -ClassName WmiMonitorBrightnessMethods -ErrorAction Stop
        foreach ($m in @($methods)) {
            Invoke-CimMethod -InputObject $m -MethodName WmiSetBrightness -Arguments @{
                Timeout      = 1
                Brightness   = [byte]$Percent
            } | Out-Null
            $ok = $true
        }
    } catch {
        # Legacy WMI fallback
        try {
            $w = Get-WmiObject -Namespace root/WMI -Class WmiMonitorBrightnessMethods -ErrorAction Stop
            foreach ($m in @($w)) {
                $m.WmiSetBrightness(1, $Percent) | Out-Null
                $ok = $true
            }
        } catch {}
    }

    if (-not $ok) { throw 'Could not set brightness (no WMI method / powercfg failed).' }
}

function Get-MemoryStats {
    $cs = Get-CimInstance Win32_ComputerSystem
    $os = Get-CimInstance Win32_OperatingSystem
    $totalMB = [math]::Round($cs.TotalPhysicalMemory / 1MB, 0)
    $totalGB = [math]::Round($cs.TotalPhysicalMemory / 1GB, 2)

    # Task Manager-style "Available" = free + standby (reclaimable cache)
    $availMB = $null
    try {
        $availMB = [math]::Round(
            (Get-Counter '\Memory\Available MBytes' -ErrorAction Stop).CounterSamples[0].CookedValue, 0)
    } catch {
        # Fallback: FreePhysicalMemory is stricter (excludes standby → looks "fuller")
        $availMB = [math]::Round($os.FreePhysicalMemory / 1KB, 0)
    }

    $usedMB = [math]::Max(0, $totalMB - $availMB)
    $usedPct = if ($totalMB -gt 0) { [math]::Round(($usedMB / $totalMB) * 100, 0) } else { 0 }
    $strictFreeMB = [math]::Round($os.FreePhysicalMemory / 1KB, 0)

    [pscustomobject]@{
        TotalGB      = $totalGB
        TotalMB      = $totalMB
        AvailableMB  = $availMB
        AvailableGB  = [math]::Round($availMB / 1024, 2)
        UsedMB       = $usedMB
        UsedGB       = [math]::Round($usedMB / 1024, 2)
        UsedPct      = $usedPct
        StrictFreeMB = $strictFreeMB
    }
}

function Get-TopMemoryProcesses {
    param([int]$Count = 8)
    Get-Process -ErrorAction SilentlyContinue |
        Group-Object Name |
        ForEach-Object {
            [pscustomobject]@{
                Name  = $_.Name
                WS_MB = [math]::Round((($_.Group | Measure-Object WorkingSet64 -Sum).Sum / 1MB), 0)
                Count = $_.Count
            }
        } |
        Sort-Object WS_MB -Descending |
        Select-Object -First $Count
}

function Get-SystemSnapshot {
    $mem = Get-MemoryStats
    $proc = Get-CimInstance Win32_Processor | Select-Object -First 1
    [pscustomobject]@{
        Computer    = $env:COMPUTERNAME
        User        = $env:USERNAME
        RAM_FreeGB  = $mem.AvailableGB
        RAM_TotalGB = $mem.TotalGB
        RAM_UsedPct = $mem.UsedPct
        RAM_UsedGB  = $mem.UsedGB
        RAM_AvailMB = $mem.AvailableMB
        RAM_StrictFreeMB = $mem.StrictFreeMB
        TopRAM      = @(Get-TopMemoryProcesses -Count 8)
        CPU         = $proc.Name
        Cores       = $proc.NumberOfLogicalProcessors
        PowerPlan   = ((powercfg /getactivescheme) -replace '.*\((.+)\).*', '$1')
        Admin       = Test-IsAdmin
        Brightness  = Get-DisplayBrightness
    }
}

function Invoke-ReclaimRam {
    $before = Get-MemoryStats
    $notes = New-Object System.Collections.Generic.List[string]

    # Stop Search indexer spikes (session) if possible
    foreach ($svcName in @('WSearch')) {
        $svc = Get-Service -Name $svcName -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -eq 'Running') {
            try {
                if (Test-IsAdmin) {
                    Stop-Service -Name $svcName -Force -ErrorAction Stop
                    $notes.Add("Stopped $svcName")
                } else {
                    Stop-Process -Name SearchIndexer -Force -ErrorAction SilentlyContinue
                    $notes.Add('Killed SearchIndexer process')
                }
            } catch {
                $notes.Add("Search stop failed: $($_.Exception.Message)")
            }
        }
    }

    # Trim working sets of common non-essential background hosts
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class ChockerRam {
  [DllImport("psapi.dll")] public static extern int EmptyWorkingSet(IntPtr hProcess);
}
"@ -ErrorAction SilentlyContinue

    $trimNames = @(
        'SearchHost','SearchApp','SearchIndexer','YourPhone','PhoneExperienceHost',
        'OneDrive','Widgets','WidgetService','MicrosoftEdgeUpdate','Teams','msedge',
        'SkypeApp','TextInputHost','ShellExperienceHost','StartMenuExperienceHost',
        'RuntimeBroker','backgroundTaskHost','dllhost'
    )
    $trimmed = 0
    foreach ($name in $trimNames) {
        Get-Process -Name $name -ErrorAction SilentlyContinue | ForEach-Object {
            try {
                [void][ChockerRam]::EmptyWorkingSet($_.Handle)
                $trimmed++
            } catch {}
        }
    }
    $notes.Add("Trimmed $trimmed process working set(s)")

    # Brief GC for our own host
    [GC]::Collect()
    [GC]::WaitForPendingFinalizers()

    Start-Sleep -Milliseconds 600
    $after = Get-MemoryStats
    $gained = [math]::Max(0, $after.AvailableMB - $before.AvailableMB)

    [pscustomobject]@{
        BeforeAvailMB = $before.AvailableMB
        AfterAvailMB  = $after.AvailableMB
        GainedMB      = $gained
        BeforePct     = $before.UsedPct
        AfterPct      = $after.UsedPct
        Notes         = ($notes -join '; ')
        Top           = @(Get-TopMemoryProcesses -Count 8)
    }
}

function Invoke-Safe {
    param([scriptblock]$Action, [string]$Label)
    try {
        & $Action
        Write-ChockerLog "OK  $Label"
        return $true
    } catch {
        Write-ChockerLog ("ERR $Label :: " + $_.Exception.Message)
        return $false
    }
}

function Set-HighPerformancePower {
    param([int]$KeepBrightness = -1)

    $saved = if ($KeepBrightness -ge 0) { $KeepBrightness } else { Get-DisplayBrightness }
    if ($saved -lt 0) { $saved = 40 }

    $guid = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c' # High performance
    powercfg /setactive $guid | Out-Null

    $ultimate = powercfg /L | Select-String 'Ultimate Performance'
    if ($ultimate) {
        $parts = ($ultimate.ToString() -split '\s+') | Where-Object { $_ -match '^[0-9a-fA-F-]{36}$' }
        if ($parts) { powercfg /setactive $parts[0] | Out-Null }
    }

    # Critical: High/Ultimate defaults VIDEONORMALLEVEL to 100%. Restore immediately.
    Set-DisplayBrightness -Percent $saved
    return $saved
}

function Disable-VisualEffectsHeavy {
    $path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects'
    if (-not (Test-Path $path)) { New-Item -Path $path -Force | Out-Null }
    New-ItemProperty -Path $path -Name VisualFXSetting -PropertyType DWord -Value 2 -Force | Out-Null

    $adv = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
    New-ItemProperty -Path $adv -Name ListviewAlphaSelect -PropertyType DWord -Value 0 -Force | Out-Null
    New-ItemProperty -Path $adv -Name ListviewShadow -PropertyType DWord -Value 0 -Force | Out-Null
    New-ItemProperty -Path $adv -Name TaskbarAnimations -PropertyType DWord -Value 0 -Force | Out-Null

    $dwm = 'HKCU:\Software\Microsoft\Windows\DWM'
    if (-not (Test-Path $dwm)) { New-Item -Path $dwm -Force | Out-Null }
    New-ItemProperty -Path $dwm -Name EnableAeroPeek -PropertyType DWord -Value 0 -Force | Out-Null

    # Transparency (makes UI feel washed / brighter on some panels)
    $pers = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'
    if (-not (Test-Path $pers)) { New-Item -Path $pers -Force | Out-Null }
    New-ItemProperty -Path $pers -Name EnableTransparency -PropertyType DWord -Value 0 -Force | Out-Null
}

function Enable-GameModeHints {
    $gm = 'HKCU:\Software\Microsoft\GameBar'
    if (-not (Test-Path $gm)) { New-Item -Path $gm -Force | Out-Null }
    New-ItemProperty -Path $gm -Name AutoGameModeEnabled -PropertyType DWord -Value 1 -Force | Out-Null
    New-ItemProperty -Path $gm -Name AllowAutoGameMode -PropertyType DWord -Value 1 -Force | Out-Null

    $gd = 'HKCU:\System\GameConfigStore'
    if (-not (Test-Path $gd)) { New-Item -Path $gd -Force | Out-Null }
    New-ItemProperty -Path $gd -Name GameDVR_Enabled -PropertyType DWord -Value 0 -Force | Out-Null

    $cap = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\GameDVR'
    if (-not (Test-Path $cap)) { New-Item -Path $cap -Force | Out-Null }
    New-ItemProperty -Path $cap -Name AppCaptureEnabled -PropertyType DWord -Value 0 -Force | Out-Null
}

function Disable-StartupNoise {
    $run = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    if (-not (Test-Path $run)) { return @() }
    $removed = @()
    $keep = @('SecurityHealth', 'OneDrive', 'Discord', 'Steam')
    Get-ItemProperty $run | Get-Member -MemberType NoteProperty | ForEach-Object {
        $n = $_.Name
        if ($n -in @('PSPath','PSParentPath','PSChildName','PSDrive','PSProvider')) { return }
        if ($keep -contains $n) { return }
        if ($n -match 'Teams|Skype|Spotify|Adobe|CCXProcess|iTunes|Apple|Epic|Uplay|Riot|Cortana|OfficeClickToRun|SkypeApp|YourPhone') {
            Remove-ItemProperty -Path $run -Name $n -ErrorAction SilentlyContinue
            $removed += $n
        }
    }
    return $removed
}

function Clear-TempQuiet {
    $targets = @($env:TEMP, "$env:LOCALAPPDATA\Temp", 'C:\Windows\Temp')
    $bytes = 0L
    foreach ($t in $targets) {
        if (-not (Test-Path -LiteralPath $t)) { continue }
        Get-ChildItem -LiteralPath $t -Force -ErrorAction SilentlyContinue | ForEach-Object {
            try {
                if (-not $_.PSIsContainer) { $bytes += [int64]$_.Length }
                Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
            } catch {}
        }
    }
    return [math]::Round($bytes / 1MB, 1)
}

function Stop-BloatServices {
    $names = @(
        'DiagTrack', 'SysMain', 'WSearch',
        'XblAuthManager', 'XblGameSave', 'XboxNetApiSvc', 'XboxGipSvc',
        'RetailDemo', 'wisvc'
    )
    $stopped = @()
    foreach ($n in $names) {
        $svc = Get-Service -Name $n -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -eq 'Running') {
            try {
                Stop-Service -Name $n -Force -ErrorAction Stop
                $stopped += $n
            } catch {}
        }
    }
    return $stopped
}

function Set-BackgroundAppsOff {
    $p = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\BackgroundAccessApplications'
    if (-not (Test-Path $p)) { New-Item -Path $p -Force | Out-Null }
    New-ItemProperty -Path $p -Name GlobalUserDisabled -PropertyType DWord -Value 1 -Force | Out-Null
}

function Set-NotificationsQuieter {
    $p = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\PushNotifications'
    if (-not (Test-Path $p)) { New-Item -Path $p -Force | Out-Null }
    New-ItemProperty -Path $p -Name ToastEnabled -PropertyType DWord -Value 0 -Force | Out-Null

    $cdm = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'
    if (-not (Test-Path $cdm)) { New-Item -Path $cdm -Force | Out-Null }
    foreach ($n in @(
        'SubscribedContent-338389Enabled',
        'SubscribedContent-310093Enabled',
        'SubscribedContent-338393Enabled',
        'SystemPaneSuggestionsEnabled',
        'SoftLandingEnabled',
        'SilentInstalledAppsEnabled'
    )) {
        New-ItemProperty -Path $cdm -Name $n -PropertyType DWord -Value 0 -Force | Out-Null
    }
}

function Disable-DeliveryOptimizationP2P {
    $p = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\DeliveryOptimization\Config'
    if (-not (Test-IsAdmin)) { throw 'Admin required for Delivery Optimization' }
    if (-not (Test-Path $p)) { New-Item -Path $p -Force | Out-Null }
    # 0 = HTTP only, no P2P LAN/Internet sharing
    New-ItemProperty -Path $p -Name DODownloadMode -PropertyType DWord -Value 0 -Force | Out-Null
}

function Trim-WorkingSetsLight {
    # Soft nudge: empty working set of heavy known background hosts (not explorer/system)
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class ChockerNative {
  [DllImport("psapi.dll")] public static extern int EmptyWorkingSet(IntPtr hProcess);
}
"@ -ErrorAction SilentlyContinue

    $targets = @('SearchHost', 'SearchApp', 'YourPhone', 'PhoneExperienceHost', 'OneDrive', 'Widgets', 'WidgetService', 'MicrosoftEdgeUpdate')
    $n = 0
    foreach ($name in $targets) {
        Get-Process -Name $name -ErrorAction SilentlyContinue | ForEach-Object {
            try {
                [void][ChockerNative]::EmptyWorkingSet($_.Handle)
                $n++
            } catch {}
        }
    }
    return $n
}

function Invoke-Strangle {
    param(
        [hashtable]$Opts,
        [System.Windows.Forms.TextBox]$LogBox,
        [int]$PreferredBrightness
    )

    function Out([string]$m) {
        $LogBox.AppendText($m + [Environment]::NewLine)
        Write-ChockerLog $m
        [System.Windows.Forms.Application]::DoEvents()
    }

    Out ("— Chocker v{0} —" -f $Script:Version)
    $snap = Get-SystemSnapshot
    Out ("Host: {0} | RAM available {1}/{2} GB ({3}% in use) | Plan: {4} | Brightness: {5}% | Admin: {6}" -f `
        $snap.Computer, $snap.RAM_FreeGB, $snap.RAM_TotalGB, $snap.RAM_UsedPct, $snap.PowerPlan, $snap.Brightness, $snap.Admin)
    if ($snap.RAM_TotalGB -lt 6) {
        Out ("NOTE: Only {0} GB RAM total. Shell, antivirus and background apps often fill most of it — high usage with few windows can still be normal." -f $snap.RAM_TotalGB)
    }
    foreach ($p in @($snap.TopRAM)) {
        Out ("  RAM  {0,4} MB  {1}  (x{2})" -f $p.WS_MB, $p.Name, $p.Count)
    }

    $brightTarget = $PreferredBrightness
    if ($brightTarget -lt 0) { $brightTarget = 40 }

    if ($Opts.Power) {
        $kept = $brightTarget
        if (Invoke-Safe { Set-HighPerformancePower -KeepBrightness $kept | Out-Null } 'High performance + keep brightness') {
            Out ("Power plan → High/Ultimate Performance (brightness kept at {0}%)" -f $kept)
        } else {
            Out 'Power plan change failed.'
        }
    }

    # Always re-assert brightness after other tweaks (plans can re-apply)
    if ($Opts.BrightnessGuard -or $Opts.Power) {
        if (Invoke-Safe { Set-DisplayBrightness -Percent $brightTarget } 'Set brightness') {
            Out ("Brightness locked to {0}%" -f $brightTarget)
        } else {
            Out 'Brightness set failed — use the slider or Fn keys.'
        }
    }

    if ($Opts.Visuals) {
        Invoke-Safe { Disable-VisualEffectsHeavy } 'Visual effects' | Out-Null
        Out 'Visual effects → performance (transparency off)'
    }
    if ($Opts.GameMode) {
        Invoke-Safe { Enable-GameModeHints } 'Game Mode / DVR off' | Out-Null
        Out 'Game Mode on, Game DVR / capture off'
    }
    if ($Opts.Background) {
        Invoke-Safe { Set-BackgroundAppsOff } 'Background apps' | Out-Null
        Out 'Background apps restricted'
    }
    if ($Opts.Toasts) {
        Invoke-Safe { Set-NotificationsQuieter } 'Toasts + suggestions' | Out-Null
        Out 'Toasts muted, Windows suggestions off'
    }
    if ($Opts.Startup) {
        $rm = @()
        Invoke-Safe { $script:rm = Disable-StartupNoise; $script:rm } 'Startup cleanup' | Out-Null
        if ($rm.Count) { Out ('Removed startup: ' + ($rm -join ', ')) }
        else { Out 'No known-bloat startup entries removed' }
    }
    if ($Opts.Temp) {
        $mb = 0
        Invoke-Safe { $script:mb = Clear-TempQuiet; $script:mb } 'Temp clear' | Out-Null
        Out ("Temp cleared (~{0} MB attempted)" -f $mb)
    }
    if ($Opts.TrimWS) {
        $c = 0
        Invoke-Safe { $script:c = Trim-WorkingSetsLight; $script:c } 'Trim working sets' | Out-Null
        Out ("Trimmed working sets on {0} background process(es)" -f $c)
    }
    if ($Opts.Services) {
        if (-not (Test-IsAdmin)) {
            Out 'Services stop skipped — use Admin launcher for DiagTrack/SysMain/WSearch/Xbox.'
        } else {
            $st = @()
            Invoke-Safe { $script:st = Stop-BloatServices; $script:st } 'Stop bloat services' | Out-Null
            if ($st.Count) { Out ('Stopped: ' + ($st -join ', ')) }
            else { Out 'Target services already stopped or unavailable' }
        }
    }
    if ($Opts.DeliveryOpt) {
        if (-not (Test-IsAdmin)) {
            Out 'Delivery Optimization skipped (needs admin).'
        } else {
            if (Invoke-Safe { Disable-DeliveryOptimizationP2P } 'Delivery Optimization HTTP-only') {
                Out 'Delivery Optimization → no P2P sharing'
            }
        }
    }

    # Final brightness assert
    Invoke-Safe { Set-DisplayBrightness -Percent $brightTarget } 'Final brightness assert' | Out-Null

    Save-State @{
        Version            = $Script:Version
        LastRun            = (Get-Date).ToString('o')
        PreferredBrightness= $brightTarget
        Options            = $Opts
    }
    Out '— Done —'
}

# ── Fix brightness immediately on launch if stuck at 100% ──────────
$launchBright = Get-DisplayBrightness
$state = Read-State
$preferred = 40
if ($null -ne $state) {
    $pb = $state.PSObject.Properties['PreferredBrightness']
    if ($null -ne $pb -and $null -ne $pb.Value -and "$($pb.Value)" -ne '') {
        $preferred = [int]$pb.Value
    }
}
if ($launchBright -ge 95) {
    try {
        Set-DisplayBrightness -Percent $preferred
        Write-ChockerLog ("Auto-fixed brightness {0}% → {1}%" -f $launchBright, $preferred)
        $launchBright = $preferred
    } catch {
        Write-ChockerLog ("Auto brightness fix failed: " + $_.Exception.Message)
    }
}

# ── UI ─────────────────────────────────────────────────────────────
$form = New-Object System.Windows.Forms.Form
$form.Text = "Window's Chocker v$Script:Version"
$form.Size = New-Object System.Drawing.Size(760, 760)
$form.StartPosition = 'CenterScreen'
$form.BackColor = [System.Drawing.Color]::FromArgb(18, 20, 24)
$form.ForeColor = [System.Drawing.Color]::FromArgb(230, 232, 235)
$form.Font = New-Object System.Drawing.Font('Segoe UI', 10)
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox = $false
$form.Icon = [System.Drawing.SystemIcons]::Shield

$header = New-Object System.Windows.Forms.Label
$header.Text = "WINDOW'S CHOCKER"
$header.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 18)
$header.ForeColor = [System.Drawing.Color]::FromArgb(120, 200, 255)
$header.Location = New-Object System.Drawing.Point(24, 16)
$header.AutoSize = $true
$form.Controls.Add($header)

$sub = New-Object System.Windows.Forms.Label
$sub.Text = 'Choke off unnecessary Windows drag. Keeps your brightness. Local only.'
$sub.ForeColor = [System.Drawing.Color]::FromArgb(150, 155, 165)
$sub.Location = New-Object System.Drawing.Point(26, 50)
$sub.Size = New-Object System.Drawing.Size(700, 22)
$form.Controls.Add($sub)

$snapLabel = New-Object System.Windows.Forms.Label
$snapLabel.Location = New-Object System.Drawing.Point(26, 76)
$snapLabel.Size = New-Object System.Drawing.Size(700, 22)
$snapLabel.ForeColor = [System.Drawing.Color]::FromArgb(180, 190, 200)
$form.Controls.Add($snapLabel)

$ramLabel = New-Object System.Windows.Forms.Label
$ramLabel.Location = New-Object System.Drawing.Point(26, 98)
$ramLabel.Size = New-Object System.Drawing.Size(700, 18)
$ramLabel.ForeColor = [System.Drawing.Color]::FromArgb(200, 170, 120)
$form.Controls.Add($ramLabel)

# Brightness panel
$brightPanel = New-Object System.Windows.Forms.Panel
$brightPanel.Location = New-Object System.Drawing.Point(24, 122)
$brightPanel.Size = New-Object System.Drawing.Size(700, 70)
$brightPanel.BackColor = [System.Drawing.Color]::FromArgb(28, 31, 38)
$form.Controls.Add($brightPanel)

$brightTitle = New-Object System.Windows.Forms.Label
$brightTitle.Text = 'Display brightness (fixes High Performance forcing 100%)'
$brightTitle.ForeColor = [System.Drawing.Color]::FromArgb(120, 200, 255)
$brightTitle.Location = New-Object System.Drawing.Point(14, 8)
$brightTitle.AutoSize = $true
$brightPanel.Controls.Add($brightTitle)

$brightValue = New-Object System.Windows.Forms.Label
$brightValue.Text = "$(if ($launchBright -ge 0) { $launchBright } else { $preferred })%"
$brightValue.Location = New-Object System.Drawing.Point(640, 32)
$brightValue.Size = New-Object System.Drawing.Size(50, 24)
$brightValue.ForeColor = [System.Drawing.Color]::White
$brightPanel.Controls.Add($brightValue)

$slider = New-Object System.Windows.Forms.TrackBar
$slider.Minimum = 5
$slider.Maximum = 100
$slider.TickFrequency = 5
$slider.SmallChange = 1
$slider.LargeChange = 5
$slider.Value = [Math]::Max(5, [Math]::Min(100, $(if ($launchBright -ge 5) { $launchBright } else { $preferred })))
$slider.Location = New-Object System.Drawing.Point(12, 28)
$slider.Size = New-Object System.Drawing.Size(620, 40)
$brightPanel.Controls.Add($slider)

$slider.Add_Scroll({
    $brightValue.Text = "$($slider.Value)%"
})
$slider.Add_MouseUp({
    try {
        Set-DisplayBrightness -Percent ([int]$slider.Value)
        $brightValue.Text = "$($slider.Value)%"
        Write-ChockerLog ("Slider brightness → {0}%" -f $slider.Value)
    } catch {
        [System.Windows.Forms.MessageBox]::Show(
            "Could not set brightness: $($_.Exception.Message)",
            'Chocker',
            'OK',
            'Warning'
        ) | Out-Null
    }
})
# Also apply on key release for keyboard users
$slider.Add_KeyUp({
    try { Set-DisplayBrightness -Percent ([int]$slider.Value) } catch {}
    $brightValue.Text = "$($slider.Value)%"
})

function Refresh-SnapLabel {
    $s = Get-SystemSnapshot
    $bTxt = if ($s.Brightness -ge 0) { "$($s.Brightness)%" } else { 'n/a' }
    $snapLabel.Text = ("{0}  ·  Available {1}/{2} GB ({3}% in use)  ·  {4}  ·  Brightness {5}  ·  {6}" -f `
        $s.Computer, $s.RAM_FreeGB, $s.RAM_TotalGB, $s.RAM_UsedPct, $s.PowerPlan, $bTxt, `
        ($(if ($s.Admin) { 'Administrator' } else { 'Standard user' })))
    $topTxt = (@($s.TopRAM) | ForEach-Object { '{0} {1}MB' -f $_.Name, $_.WS_MB }) -join ' · '
    if ($s.RAM_TotalGB -lt 6) {
        $ramLabel.Text = "Low RAM PC ({0} GB). Top: {1}" -f $s.RAM_TotalGB, $topTxt
    } else {
        $ramLabel.Text = "Top RAM: {0}" -f $topTxt
    }
    if ($s.Brightness -ge 5) {
        $slider.Value = [Math]::Min(100, [Math]::Max(5, $s.Brightness))
        $brightValue.Text = "$($slider.Value)%"
    }
}
Refresh-SnapLabel

$panel = New-Object System.Windows.Forms.Panel
$panel.Location = New-Object System.Drawing.Point(24, 204)
$panel.Size = New-Object System.Drawing.Size(700, 200)
$panel.BackColor = [System.Drawing.Color]::FromArgb(28, 31, 38)
$form.Controls.Add($panel)

$checks = [ordered]@{
    Power          = 'High / Ultimate performance plan (keeps your brightness)'
    BrightnessGuard= 'Re-apply brightness after tweaks'
    Visuals        = 'Prefer performance visuals + disable transparency'
    GameMode       = 'Game Mode on + Game DVR / capture off'
    Background     = 'Restrict background apps'
    Toasts         = 'Mute toasts + Windows suggestions'
    Startup        = 'Strip known-bloat startup entries'
    Temp           = 'Clear temp files'
    TrimWS         = 'Trim heavy background working sets'
    Services       = 'Stop telemetry / search / Xbox services (admin)'
    DeliveryOpt    = 'Delivery Optimization: no P2P (admin)'
}

$checkBoxes = @{}
$col = 0; $row = 0
foreach ($key in $checks.Keys) {
    $cb = New-Object System.Windows.Forms.CheckBox
    $cb.Text = $checks[$key]
    $cb.Checked = $true
    if ($key -eq 'DeliveryOpt') { $cb.Checked = $false } # opt-in; needs admin
    $cb.AutoSize = $true
    $x = 16 + ($col * 350)
    $y = 12 + ($row * 24)
    $cb.Location = New-Object System.Drawing.Point($x, $y)
    $cb.ForeColor = [System.Drawing.Color]::FromArgb(220, 225, 230)
    $panel.Controls.Add($cb)
    $checkBoxes[$key] = $cb
    $row++
    if ($row -ge 6) { $row = 0; $col++ }
}

$log = New-Object System.Windows.Forms.TextBox
$log.Multiline = $true
$log.ScrollBars = 'Vertical'
$log.ReadOnly = $true
$log.BackColor = [System.Drawing.Color]::FromArgb(12, 14, 18)
$log.ForeColor = [System.Drawing.Color]::FromArgb(160, 220, 170)
$log.Font = New-Object System.Drawing.Font('Consolas', 9)
$log.Location = New-Object System.Drawing.Point(24, 418)
$log.Size = New-Object System.Drawing.Size(700, 200)
$form.Controls.Add($log)

if ($launchBright -ge 95) {
    $log.AppendText("Auto-fixed brightness from ~100% down to $($slider.Value)% on launch.`r`n")
}
$bootSnap = Get-SystemSnapshot
if ($bootSnap.RAM_TotalGB -lt 6) {
    $log.AppendText(("This PC has only {0} GB RAM. Closing windows does not unload Explorer, antivirus or other background hosts.`r`n" -f $bootSnap.RAM_TotalGB))
    foreach ($p in @($bootSnap.TopRAM | Select-Object -First 5)) {
        $log.AppendText(("  {0,4} MB  {1}`r`n" -f $p.WS_MB, $p.Name))
    }
}

$btn = New-Object System.Windows.Forms.Button
$btn.Text = 'Choke Windows'
$btn.Size = New-Object System.Drawing.Size(150, 40)
$btn.Location = New-Object System.Drawing.Point(24, 636)
$btn.BackColor = [System.Drawing.Color]::FromArgb(40, 120, 200)
$btn.ForeColor = [System.Drawing.Color]::White
$btn.FlatStyle = 'Flat'
$btn.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 11)
$form.Controls.Add($btn)

$btnReclaim = New-Object System.Windows.Forms.Button
$btnReclaim.Text = 'Reclaim RAM'
$btnReclaim.Size = New-Object System.Drawing.Size(120, 40)
$btnReclaim.Location = New-Object System.Drawing.Point(186, 636)
$btnReclaim.BackColor = [System.Drawing.Color]::FromArgb(140, 90, 40)
$btnReclaim.ForeColor = [System.Drawing.Color]::White
$btnReclaim.FlatStyle = 'Flat'
$form.Controls.Add($btnReclaim)

$btnBright = New-Object System.Windows.Forms.Button
$btnBright.Text = 'Brightness'
$btnBright.Size = New-Object System.Drawing.Size(110, 40)
$btnBright.Location = New-Object System.Drawing.Point(318, 636)
$btnBright.BackColor = [System.Drawing.Color]::FromArgb(60, 100, 80)
$btnBright.ForeColor = [System.Drawing.Color]::White
$btnBright.FlatStyle = 'Flat'
$form.Controls.Add($btnBright)

$btnRefresh = New-Object System.Windows.Forms.Button
$btnRefresh.Text = 'Refresh'
$btnRefresh.Size = New-Object System.Drawing.Size(90, 40)
$btnRefresh.Location = New-Object System.Drawing.Point(440, 636)
$btnRefresh.BackColor = [System.Drawing.Color]::FromArgb(45, 50, 60)
$btnRefresh.ForeColor = [System.Drawing.Color]::White
$btnRefresh.FlatStyle = 'Flat'
$form.Controls.Add($btnRefresh)

$btnFolder = New-Object System.Windows.Forms.Button
$btnFolder.Text = 'Folder'
$btnFolder.Size = New-Object System.Drawing.Size(80, 40)
$btnFolder.Location = New-Object System.Drawing.Point(542, 636)
$btnFolder.BackColor = [System.Drawing.Color]::FromArgb(45, 50, 60)
$btnFolder.ForeColor = [System.Drawing.Color]::White
$btnFolder.FlatStyle = 'Flat'
$form.Controls.Add($btnFolder)

$footLbl = New-Object System.Windows.Forms.Label
$footLbl.Text = 'Local tweaks only. No telemetry.'
$footLbl.ForeColor = [System.Drawing.Color]::FromArgb(110, 115, 125)
$footLbl.Location = New-Object System.Drawing.Point(636, 642)
$footLbl.Size = New-Object System.Drawing.Size(110, 40)
$form.Controls.Add($footLbl)

$btn.Add_Click({
    $opts = @{}
    foreach ($k in $checkBoxes.Keys) { $opts[$k] = [bool]$checkBoxes[$k].Checked }
    $btn.Enabled = $false
    try {
        Invoke-Strangle -Opts $opts -LogBox $log -PreferredBrightness ([int]$slider.Value)
    } finally {
        $btn.Enabled = $true
        Refresh-SnapLabel
    }
})

$btnBright.Add_Click({
    try {
        Set-DisplayBrightness -Percent ([int]$slider.Value)
        $log.AppendText("Brightness set to $($slider.Value)%`r`n")
        Refresh-SnapLabel
    } catch {
        $log.AppendText("Brightness failed: $($_.Exception.Message)`r`n")
    }
})

$btnReclaim.Add_Click({
    $btnReclaim.Enabled = $false
    try {
        $log.AppendText("Reclaiming RAM...`r`n")
        [System.Windows.Forms.Application]::DoEvents()
        $r = Invoke-ReclaimRam
        $log.AppendText(("Available {0} → {1} MB  (+{2} MB) | in-use {3}% → {4}%`r`n" -f `
            $r.BeforeAvailMB, $r.AfterAvailMB, $r.GainedMB, $r.BeforePct, $r.AfterPct))
        $log.AppendText(($r.Notes + "`r`n"))
        foreach ($p in @($r.Top | Select-Object -First 5)) {
            $log.AppendText(("  {0,4} MB  {1}`r`n" -f $p.WS_MB, $p.Name))
        }
        if ($r.GainedMB -lt 50) {
            $log.AppendText("Little gained — check Top RAM above; a heavy foreground or antivirus host may still dominate.`r`n")
        }
        Refresh-SnapLabel
    } catch {
        $log.AppendText("Reclaim failed: $($_.Exception.Message)`r`n")
    } finally {
        $btnReclaim.Enabled = $true
    }
})

$btnRefresh.Add_Click({
    Refresh-SnapLabel
    $s = Get-SystemSnapshot
    $log.AppendText(("Status: available {0} GB / {1} GB ({2}% in use)`r`n" -f $s.RAM_FreeGB, $s.RAM_TotalGB, $s.RAM_UsedPct))
    foreach ($p in @($s.TopRAM | Select-Object -First 6)) {
        $log.AppendText(("  {0,4} MB  {1} x{2}`r`n" -f $p.WS_MB, $p.Name, $p.Count))
    }
})
$btnFolder.Add_Click({ Start-Process explorer.exe $PSScriptRoot })

Write-ChockerLog "UI opened v$Script:Version"
[void]$form.ShowDialog()
