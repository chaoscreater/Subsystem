# Module installer device probe. tools/Invoke-ModuleProbe.ps1 places this as
# Profile.ps1 in a debuggable ConsoleHost build, so it runs in the console's
# first session like a user's profile: commands resolve from PWSH_APP_SCRIPTS
# on PATH exactly as typed at the prompt. Results go to module-probe.log
# beside this file, one line each: PASS, FAIL or INFO, then DONE <failures>.
$logPath = Join-Path $PSScriptRoot 'module-probe.log'
$probeFailures = 0
function Out-Probe([string] $Line) { [IO.File]::AppendAllText($logPath, $Line + "`n") }
function Test-Step([string] $Name, [scriptblock] $Body) {
    $started = [Diagnostics.Stopwatch]::StartNew()
    try {
        $result = & $Body
        Out-Probe ("PASS {0} ({1:N1} s){2}" -f $Name, $started.Elapsed.TotalSeconds, $(if ($null -ne $result) { ": $result" }))
    }
    catch {
        $script:probeFailures++
        Out-Probe ("FAIL {0} ({1:N1} s): {2}" -f $Name, $started.Elapsed.TotalSeconds, $_.Exception.GetBaseException().Message)
    }
}

Out-Probe "INFO PowerShell $($PSVersionTable.PSVersion), $([Runtime.InteropServices.RuntimeInformation]::RuntimeIdentifier)"
Out-Probe "INFO PSModulePath $env:PSModulePath"

Test-Step 'Install-Module resolves from the app scripts' {
    $c = Get-Command Install-Module -ErrorAction Stop
    if ($c.CommandType -ne 'ExternalScript') { throw "resolved as $($c.CommandType)" }
    if ((Split-Path -Parent $c.Source) -ne [IO.Path]::TrimEndingDirectorySeparator($env:PWSH_APP_SCRIPTS)) { throw "resolved to $($c.Source)" }
    $c.Source
}
Test-Step 'Module folder is on PSModulePath' {
    $root = [IO.Path]::Combine($env:XDG_DATA_HOME, 'powershell', 'Modules')
    if ("$env:PSModulePath".Split([IO.Path]::PathSeparator) -cnotcontains $root) { throw "$root missing" }
    $root
}
Test-Step 'Find-Module over HTTPS' {
    $m = Find-Module PSWriteColor -ErrorAction Stop
    "$($m.Name) $($m.Version)"
}
Test-Step 'Install a script module' {
    Install-Module PSWriteColor -Force -ErrorAction Stop | Out-Null
    (Get-InstalledModule PSWriteColor -ErrorAction Stop).Version
}
Test-Step 'Import a script module by name' {
    Import-Module PSWriteColor -ErrorAction Stop
    (Get-Command Write-Color -ErrorAction Stop).Source
}
Test-Step 'Install a binary module' {
    Install-Module Microsoft.PowerShell.ThreadJob -Force -ErrorAction Stop | Out-Null
    (Get-InstalledModule Microsoft.PowerShell.ThreadJob -ErrorAction Stop).Version
}
Test-Step 'Load a binary module from the module folder' {
    Import-Module Microsoft.PowerShell.ThreadJob -ErrorAction Stop
    $command = Get-Command Start-ThreadJob -ErrorAction Stop
    $location = $command.ImplementingType.Assembly.Location
    $root = [IO.Path]::Combine($env:XDG_DATA_HOME, 'powershell', 'Modules')
    if ($command.CommandType -ne 'Cmdlet' -or -not $location.StartsWith($root)) { throw "$($command.CommandType) from '$location'" }
    "cmdlet from $location"
}
# Running a thread job also needs a second runspace on another thread, which
# is a host capability rather than an installer one: reported, not counted.
try {
    $job = Start-ThreadJob { 6 * 7 }
    $result = $job | Wait-Job -Timeout 60 | Receive-Job -ErrorVariable jobErrors -ErrorAction SilentlyContinue
    $reason = if ($job.JobStateInfo.Reason) { $job.JobStateInfo.Reason.GetBaseException().Message } else { '' }
    Out-Probe "INFO Start-ThreadJob: state $($job.State), result '$result', errors '$jobErrors', reason '$reason'"
    $job | Remove-Job -Force
}
catch { Out-Probe "INFO Start-ThreadJob threw: $($_.Exception.GetBaseException().Message)" }
Test-Step 'Install Az.Accounts' {
    Install-Module Az.Accounts -AcceptLicense -Force -ErrorAction Stop | Out-Null
    (Get-InstalledModule Az.Accounts -ErrorAction Stop).Version
}
# Whether Az.Accounts loads depends on the .NET libraries the APK ships, not on
# the installer, so its outcome is reported rather than counted.
try {
    Import-Module Az.Accounts -ErrorAction Stop
    Out-Probe "INFO Az.Accounts imports: $(@(Get-Command -Module Az.Accounts).Count) commands"
    try { $null = Get-AzContext -ErrorAction Stop; Out-Probe 'INFO Get-AzContext ran' }
    catch { Out-Probe "INFO Get-AzContext failed: $($_.Exception.GetBaseException().Message)" }
}
catch { Out-Probe "INFO Az.Accounts does not import: $($_.Exception.GetBaseException().Message)" }
Test-Step 'Uninstall-Module' {
    Uninstall-Module PSWriteColor -ErrorAction Stop
    if (Get-InstalledModule PSWriteColor -ErrorAction SilentlyContinue) { throw 'still installed' }
    'removed'
}
Out-Probe "DONE $probeFailures"
