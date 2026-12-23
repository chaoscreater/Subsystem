<#
.SYNOPSIS
Runs scripts/probes/modules on an attached device or emulator and reports it.
.DESCRIPTION
Installs the given debuggable ConsoleHost APK, places the probe as the app's
Profile.ps1 with run-as, starts the app and waits for the probe's DONE line in
module-probe.log. When the probe's first stage ends with RESTART, waits for
the console to save the Az sign-in, then stops and restarts the app for the
second stage. Prints the log, saves it with the app's logcat lines and crash
buffer to -LogDirectory, and exits with the number of FAIL lines (or 1 if the
probe never finished). Touches only the given package; the saved sign-in it
checks for holds made-up values and is not copied off the device.
.EXAMPLE
.\tools\Invoke-ModuleProbe.ps1 -Apk .\build\pwsh-x64.apk -Package dev.mansfieldplumbing.pwsh.ci
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $Apk,
    [Parameter(Mandatory)][ValidatePattern('^[a-z][a-z0-9_]*(\.[a-z][a-z0-9_]*)+$')][string] $Package,
    [string] $LogDirectory = (Join-Path ([IO.Path]::GetTempPath()) 'module-probe'),
    [ValidateRange(60, 3600)][int] $TimeoutSeconds = 2700,
    [string] $Adb
)
$ErrorActionPreference = 'Stop'
$probe = Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts/probes/modules/Profile.ps1'
if (-not $Adb) {
    $Adb = (Get-Command adb -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    if (-not $Adb) {
        foreach ($root in @($env:ANDROID_HOME, $env:ANDROID_SDK_ROOT) | Where-Object { $_ }) {
            $candidate = Join-Path $root ('platform-tools/adb' + $(if ($IsWindows) { '.exe' } else { '' }))
            if (Test-Path -LiteralPath $candidate) { $Adb = $candidate; break }
        }
    }
    if (-not $Adb) { throw 'adb not found: put it on PATH, set ANDROID_HOME, or pass -Adb.' }
}
function Invoke-Adb { & $Adb @args }
[void][IO.Directory]::CreateDirectory($LogDirectory)

Invoke-Adb wait-for-device | Out-Null
Write-Host "Device: $(Invoke-Adb shell getprop ro.product.model) API $(Invoke-Adb shell getprop ro.build.version.sdk) $(Invoke-Adb shell getprop ro.product.cpu.abi)"
$install = Invoke-Adb install -r -g $Apk 2>&1
Write-Host "Install: $install"
if ("$install" -notmatch 'Success') { throw "Install failed: $install" }

Invoke-Adb shell run-as $Package mkdir -p files | Out-Null
if ($LASTEXITCODE -ne 0) { throw "run-as refused: the APK must be a -Debuggable build of $Package." }
Invoke-Adb shell run-as $Package rm -rf files/module-probe.log files/module-probe-exceptions.log files/Profile.ps1 files/module-probe-stage2 no_backup/Azure | Out-Null
$escapedProbe = $probe.Replace("'", "'\''")
sh -c "'$Adb' exec-in run-as '$Package' sh -c 'cat > files/Profile.ps1' < '$escapedProbe'"
if ($LASTEXITCODE -ne 0) { throw 'Could not place Profile.ps1.' }

Invoke-Adb shell svc power stayon true | Out-Null
Invoke-Adb shell input keyevent KEYCODE_WAKEUP | Out-Null
Invoke-Adb shell wm dismiss-keyguard | Out-Null
Invoke-Adb logcat -c
$component = (Invoke-Adb shell cmd package resolve-activity --brief $Package | Select-Object -Last 1).Trim()
Write-Host "Starting $component"
Invoke-Adb shell am start -W -n $component | Write-Host

$deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
$log = ''
$shown = 0
$restarted = $false
while ([DateTime]::UtcNow -lt $deadline) {
    Start-Sleep -Seconds 10
    $log = (Invoke-Adb shell run-as $Package cat files/module-probe.log 2>$null) -join "`n"
    $lines = @($log -split "`n" | Where-Object { $_ })
    for (; $shown -lt $lines.Count; $shown++) { Write-Host "  $($lines[$shown])" }
    if ($log -match '(?m)^DONE ') { break }
    if (-not $restarted -and $log -match '(?m)^RESTART ') {
        # The console saves the Az sign-in after the profile ends, then clears
        # its profile marker. Restart only after both, or the next start would
        # skip the profile as interrupted.
        $restarted = $true
        $watch = [Diagnostics.Stopwatch]::StartNew()
        $ready = $false
        while ($watch.Elapsed.TotalSeconds -lt 90) {
            $answer = (Invoke-Adb shell run-as $Package sh -c "'test -f no_backup/Azure/AzureRmContext.json && test ! -e files/.profile-running && echo ready'") -join ''
            if ($answer -match 'ready') { $ready = $true; break }
            Start-Sleep -Seconds 2
        }
        if ($ready) { Write-Host "Saved Az sign-in found $([int]$watch.Elapsed.TotalSeconds) s after the first stage; restarting the app." }
        else { Write-Host 'No saved Az sign-in after 90 s; restarting the app anyway.' }
        Invoke-Adb shell am force-stop $Package | Out-Null
        Invoke-Adb shell am start -W -n $component | Write-Host
        continue
    }
    $alive = (Invoke-Adb shell pidof $Package) -join ''
    if (-not $alive.Trim()) { Write-Host 'The app process is not running.'; break }
}

Set-Content -LiteralPath (Join-Path $LogDirectory 'module-probe.log') -Value $log
# What the console shows once the probe has ended.
Start-Sleep -Seconds 5
$escapedPicture = (Join-Path $LogDirectory 'screen.png').Replace("'", "'\''")
sh -c "'$Adb' exec-out screencap -p > '$escapedPicture'"
# Exceptions the probe saw on any thread, written even when the app dies.
(Invoke-Adb shell run-as $Package cat files/module-probe-exceptions.log 2>$null) |
    Set-Content -LiteralPath (Join-Path $LogDirectory 'module-probe-exceptions.log')
Invoke-Adb logcat -d -v time 2>$null | Where-Object { $_ -match 'Pwsh|AndroidRuntime|DEBUG|libc' } |
    Set-Content -LiteralPath (Join-Path $LogDirectory 'logcat.txt')
Invoke-Adb logcat -d -b crash -v time 2>$null | Set-Content -LiteralPath (Join-Path $LogDirectory 'crash.txt')
Invoke-Adb shell run-as $Package rm -rf files/Profile.ps1 files/module-probe-stage2 no_backup/Azure | Out-Null

if ($log -notmatch '(?m)^DONE ') {
    Write-Host "The probe did not finish within $TimeoutSeconds seconds. Last app log lines:"
    Get-Content -LiteralPath (Join-Path $LogDirectory 'logcat.txt') -Tail 40 | Write-Host
    exit 1
}
$failed = @($log -split "`n" | Where-Object { $_ -like 'FAIL *' }).Count
Write-Host "Module probe: $failed failure(s)"
exit $failed
