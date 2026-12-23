# Module installer device probe. tools/Invoke-ModuleProbe.ps1 places this as
# Profile.ps1 in a debuggable ConsoleHost build, so it runs in the console's
# first session like a user's profile: commands resolve from PWSH_APP_SCRIPTS
# on PATH exactly as typed at the prompt. Results go to module-probe.log
# beside this file, one line each: PASS, FAIL or INFO, then DONE <failures>.
# Two stages: the first ends with RESTART <failures> and leaves
# module-probe-stage2 behind; the runner waits for the console to save the Az
# sign-in, restarts the app, and the second stage checks the sign-in came back.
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
        $message = if ($_.Exception -is [Management.Automation.RuntimeException] -and $_.Exception.WasThrownFromThrowStatement) { $_.Exception.Message } else { $_.Exception.GetBaseException().Message }
        Out-Probe ("FAIL {0} ({1:N1} s): {2}" -f $Name, $started.Elapsed.TotalSeconds, $message)
    }
}

function Get-ProbeErrorText($ErrorRecord) {
    # The whole exception chain, with the assembly a load failure names and any
    # type-load failures under it, on one line.
    $parts = [Collections.Generic.List[string]]::new()
    for ($e = $ErrorRecord.Exception; $e; $e = $e.InnerException) {
        $text = "$($e.GetType().Name): $($e.Message)"
        if ($e -is [IO.FileNotFoundException] -or $e -is [IO.FileLoadException]) { $text += " [file $($e.FileName)]" }
        if ($e -is [Reflection.ReflectionTypeLoadException]) { $text += ' [loader: ' + ((@($e.LoaderExceptions | Where-Object { $_ } | ForEach-Object Message) | Select-Object -Unique) -join ' | ') + ']' }
        $parts.Add($text)
    }
    ($parts -join ' <- ') -replace '\s+', ' '
}
function Test-AzStep([string] $Name, [scriptblock] $AzBody) {
    # 'begin' marks where the probe was if the app dies during the step. The
    # step's own variable is not called $Body: Test-Step's $Body would hide it
    # and the wrapper would call itself.
    Out-Probe "INFO begin $Name"
    Test-Step $Name { try { & $AzBody } catch { throw (Get-ProbeErrorText $_) } }
}

# Exceptions on any thread go to module-probe-exceptions.log through handlers
# built from expression trees: they need no PowerShell runspace, so they run
# on threads PowerShell does not own, including one that is about to end the
# process with an unhandled exception.
$exceptionLog = Join-Path $PSScriptRoot 'module-probe-exceptions.log'
$onFirstChance = $null
try {
    $E = [Linq.Expressions.Expression]
    $appendText = [IO.File].GetMethod('AppendAllText', [type[]]@([string], [string]))
    $concat = [string].GetMethod('Concat', [type[]]@([string[]]))
    $threadText = $E::Call($E::Property($null, [Environment].GetProperty('CurrentManagedThreadId')), [int].GetMethod('ToString', [type[]]@()))
    function New-LogCall([Linq.Expressions.Expression[]] $Parts) {
        $line = $E::Call($concat, $E::NewArrayInit([string], $Parts))
        $E::TryCatch($E::Call($appendText, $E::Constant($exceptionLog), $line), $E::Catch([Exception], $E::Empty()))
    }
    $sender = $E::Parameter([object], 'sender')
    $u = $E::Parameter([UnhandledExceptionEventArgs], 'e')
    $body = New-LogCall @($E::Constant('UNHANDLED thread '), $threadText, $E::Constant(' '), $E::Call($E::Property($u, 'ExceptionObject'), [object].GetMethod('ToString')), $E::Constant("`n"))
    $onUnhandled = $E::Lambda([UnhandledExceptionEventHandler], $body, [Linq.Expressions.ParameterExpression[]]@($sender, $u)).Compile()
    [AppDomain]::CurrentDomain.add_UnhandledException($onUnhandled)
    $f = $E::Parameter([Runtime.ExceptionServices.FirstChanceExceptionEventArgs], 'e')
    $ex = $E::Property($f, 'Exception')
    $typeName = $E::Property($E::Call($ex, [object].GetMethod('GetType')), 'FullName')
    $body = New-LogCall @($E::Constant('FIRST thread '), $threadText, $E::Constant(' '), $typeName, $E::Constant(': '), $E::Property($ex, 'Message'), $E::Constant("`n"))
    $onFirstChance = $E::Lambda([EventHandler[Runtime.ExceptionServices.FirstChanceExceptionEventArgs]], $body, [Linq.Expressions.ParameterExpression[]]@($sender, $f)).Compile()
    [AppDomain]::CurrentDomain.add_FirstChanceException($onFirstChance)
    Out-Probe "INFO exception log on: $exceptionLog"
}
catch { Out-Probe "INFO exception log unavailable: $(Get-ProbeErrorText $_)" }

$tokenKey = 'PowerShellTokenCacheProviderKey'
function Get-TokenProvider {
    $provider = $null
    [void][Microsoft.Azure.Commands.Common.Authentication.AzureSession]::Instance.TryGetComponent[Microsoft.Azure.Commands.Common.Authentication.PowerShellTokenCacheProvider]($tokenKey, [ref]$provider)
    $provider
}
function Invoke-AfterCommand {
    # What the console runs after each command (modules/ConsoleSession.psm1).
    foreach ($hook in @($global:ConsoleAfterCommand)) { & $hook }
}
# A made-up service principal against a made-up tenant: Microsoft Entra ID
# answers with an AADSTS error, which proves the whole sign-in path (MSAL,
# Azure.Identity, HTTPS, the token request) runs on the device.
$signInProbe = {
    $secret = ConvertTo-SecureString 'not-a-real-secret' -AsPlainText -Force
    $credential = [pscredential]::new('00000000-0000-0000-0000-00000000c1a0', $secret)
    try {
        Connect-AzAccount -ServicePrincipal -Credential $credential -Tenant '00000000-0000-0000-0000-00000000c1a1' -ErrorAction Stop -WarningAction SilentlyContinue | Out-Null
        throw 'signed in with a made-up credential'
    }
    catch {
        $text = Get-ProbeErrorText $_
        if ($text -notmatch 'AADSTS\d+') { throw $text }
        "rejected as expected: $($Matches[0])"
    }
}
$stageMarker = Join-Path $PSScriptRoot 'module-probe-stage2'
if ([IO.File]::Exists($stageMarker)) {
    # Stage 2, in a new app process: the Az sign-in from stage 1 is back.
    Out-Probe 'INFO stage 2: the app was restarted'
    Test-Step 'Az sign-in saving loads at start' {
        $module = Get-Module AzContextAutosave
        if (-not $module) { throw 'AzContextAutosave is not loaded' }
        $module.Path
    }
    Test-Step 'Saved sign-in is private and outside backups' {
        $setting = Get-AzContextAutosaveSetting -ErrorAction Stop
        $file = Join-Path $setting.ContextDirectory $setting.ContextFile
        if (-not [IO.File]::Exists($file)) { throw "no saved sign-in at $file" }
        $mode = [IO.File]::GetUnixFileMode($file)
        if ($mode -ne [IO.UnixFileMode]'UserRead, UserWrite') { throw "mode $mode" }
        if ($file -notlike '*/no_backup/*') { throw "not in no_backup: $file" }
        "$file ($mode, $([IO.FileInfo]::new($file).Length) bytes)"
    }
    Test-AzStep 'Sign-in restored after restart' {
        $context = Get-AzContext -ErrorAction Stop
        if ($context.Account.Id -ne 'probe@example.com') { throw "account '$($context.Account.Id)'" }
        "$($context.Account.Id), subscription $($context.Subscription.Id)"
    }
    Test-AzStep 'Token cache restored after restart' {
        $provider = Get-TokenProvider
        $tokens = [Text.Encoding]::UTF8.GetString($provider.ReadTokenData())
        if ($tokens -cne '{"probe":"c1a3"}') { throw "token cache '$tokens'" }
        "$($provider.GetType().Name) holds the saved tokens"
    }
    Test-AzStep 'Checking for a changed sign-in after a command is quick' {
        $elapsed = Measure-Command { $problems = @(Invoke-AfterCommand) }
        if ($problems) { throw ($problems -join ' | ') }
        '{0:N0} ms' -f $elapsed.TotalMilliseconds
    }
    Test-AzStep 'Enable-AzContextAutosave keeps sign-in working' {
        $on = Enable-AzContextAutosave -ErrorAction Stop
        if ($on.Mode -ne 'CurrentUser') { throw "mode $($on.Mode)" }
        & $signInProbe
    }
    Test-AzStep 'Disable-AzContextAutosave deletes the saved sign-in' {
        $setting = Get-AzContextAutosaveSetting
        $file = Join-Path $setting.ContextDirectory $setting.ContextFile
        $off = Disable-AzContextAutosave -ErrorAction Stop
        if ($off.Mode -ne 'Process' -or [IO.File]::Exists($file)) { throw "mode $($off.Mode), file kept: $([IO.File]::Exists($file))" }
        $on = Enable-AzContextAutosave -ErrorAction Stop
        if (-not [IO.File]::Exists($file)) { throw 'Enable-AzContextAutosave did not save the sign-in again' }
        'deleted, then saved again'
    }
    Test-AzStep 'Clear-AzContext leaves nothing saved' {
        $setting = Get-AzContextAutosaveSetting
        $file = Join-Path $setting.ContextDirectory $setting.ContextFile
        Clear-AzContext -Scope Process -Force -ErrorAction Stop
        $problems = @(Invoke-AfterCommand)
        if ($problems) { throw ($problems -join ' | ') }
        if ([IO.File]::Exists($file)) { throw 'saved sign-in kept' }
        'deleted'
    }
    if ($onFirstChance) { [AppDomain]::CurrentDomain.remove_FirstChanceException($onFirstChance) }
    [IO.File]::Delete($stageMarker)
    Out-Probe "DONE $probeFailures"
    return
}

Out-Probe "INFO PowerShell $($PSVersionTable.PSVersion), $([Runtime.InteropServices.RuntimeInformation]::RuntimeIdentifier)"
Out-Probe "INFO PSModulePath $env:PSModulePath"
Out-Probe "INFO IsAndroid $([OperatingSystem]::IsAndroid()), IsOSPlatform(Linux) $([Runtime.InteropServices.RuntimeInformation]::IsOSPlatform([Runtime.InteropServices.OSPlatform]::Linux))"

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
Test-Step "Az.Accounts uses the app's ApplicationInsights" {
    $accounts = Get-InstalledModule Az.Accounts -ErrorAction Stop
    $aside = @($accounts.AppProvidedAssemblies | Where-Object Name -eq 'Microsoft.ApplicationInsights')
    if (-not $aside) { throw "not set aside; recorded: $(@($accounts.AppProvidedAssemblies.Name) -join ', ')" }
    if (Test-Path (Join-Path $accounts.InstalledLocation 'Microsoft.ApplicationInsights.dll')) { throw 'module copy still in place' }
    "module $($aside[0].ModuleVersion), app $($aside[0].AppVersion); set aside: $(@($accounts.AppProvidedAssemblies.Name) -join ', ')"
}
Test-AzStep 'Load the Az.Accounts libraries one by one' {
    $accounts = Get-InstalledModule Az.Accounts -ErrorAction Stop
    $manifest = Import-PowerShellDataFile (Join-Path $accounts.InstalledLocation 'Az.Accounts.psd1')
    foreach ($entry in @($manifest.RequiredAssemblies) + 'Microsoft.Azure.PowerShell.Cmdlets.Accounts.dll') {
        $path = Join-Path $accounts.InstalledLocation $entry
        Out-Probe "INFO   loading $entry"
        $assembly = if (Test-Path -LiteralPath $path) { [Reflection.Assembly]::LoadFrom($path) } else { [Reflection.Assembly]::Load([IO.Path]::GetFileNameWithoutExtension($entry)) }
        $missing = try { $null = $assembly.GetTypes(); '' } catch [Reflection.ReflectionTypeLoadException] {
            '; types need ' + ((@($_.Exception.LoaderExceptions | ForEach-Object { if ($_ -is [IO.FileNotFoundException] -or $_ -is [IO.FileLoadException]) { $_.FileName } else { $_.Message } }) | Select-Object -Unique) -join ' | ')
        }
        Out-Probe "INFO   $($assembly.GetName().Name) $($assembly.GetName().Version) from '$($assembly.Location)'$missing"
    }
    'loaded'
}
Test-AzStep 'Import Az.Accounts' {
    Import-Module Az.Accounts -ErrorAction Stop -WarningVariable importWarnings -WarningAction SilentlyContinue
    "$(@(Get-Command -Module Az.Accounts).Count) commands$(if ($importWarnings) { "; warnings: $($importWarnings -join ' | ')" })"
}
Test-AzStep 'Get-AzEnvironment' {
    $names = @(Get-AzEnvironment -ErrorAction Stop | ForEach-Object Name)
    if ($names -notcontains 'AzureCloud') { throw "no AzureCloud in '$($names -join ', ')'" }
    $names -join ', '
}
Test-AzStep 'Get-AzContext before sign-in' {
    $context = Get-AzContext -ErrorAction Stop
    if ($context) { throw "unexpected context $($context.Name)" }
    'none'
}
# Where Az keeps contexts and sign-in tokens between sessions: reported.
try {
    $autosave = Get-AzContextAutosaveSetting -ErrorAction Stop
    $key = [Microsoft.Azure.Commands.Common.Authentication.PowerShellTokenCacheProvider]::PowerShellTokenCacheProviderKey
    $provider = $null
    [void][Microsoft.Azure.Commands.Common.Authentication.AzureSession]::Instance.TryGetComponent[Microsoft.Azure.Commands.Common.Authentication.PowerShellTokenCacheProvider]($key, [ref]$provider)
    Out-Probe "INFO Az autosave $($autosave.Mode), contexts in '$($autosave.ContextDirectory)', token cache $(if ($provider) { $provider.GetType().Name } else { 'none' })"
}
catch { Out-Probe "INFO Az cache settings unknown: $(Get-ProbeErrorText $_)" }
Test-AzStep 'Sign-in reaches Microsoft Entra ID' $signInProbe
# A made-up access token: Azure Resource Manager answers 401, which proves the
# management API client (Microsoft.Rest, Hyak, HTTPS) runs on the device.
Test-AzStep 'Azure Resource Manager rejects a made-up token' {
    try {
        Connect-AzAccount -AccessToken 'probe-token' -AccountId 'probe@example.com' -Tenant '00000000-0000-0000-0000-00000000c1a1' -Subscription '00000000-0000-0000-0000-00000000c1a2' -SkipValidation -ErrorAction Stop -WarningAction SilentlyContinue | Out-Null
        throw 'accepted a made-up token'
    }
    catch {
        $text = Get-ProbeErrorText $_
        if ($text -notmatch 'access token is invalid|401') { throw $text }
        'rejected as expected: the access token is invalid'
    }
}
Test-Step 'Uninstall-Module' {
    Uninstall-Module PSWriteColor -ErrorAction Stop
    if (Get-InstalledModule PSWriteColor -ErrorAction SilentlyContinue) { throw 'still installed' }
    'removed'
}
Test-AzStep 'Az sign-ins are saved by the app' {
    $command = Get-Command Get-AzContextAutosaveSetting -ErrorAction Stop
    if ($command.CommandType -ne 'Function' -or $command.ModuleName -ne 'AzContextAutosave') { throw "resolved to $($command.CommandType) from '$($command.ModuleName)'" }
    $setting = Get-AzContextAutosaveSetting -ErrorAction Stop
    if ($setting.Mode -ne 'CurrentUser') { throw "mode $($setting.Mode)" }
    "$($setting.Mode), in $($setting.ContextDirectory)"
}
# A signed-in context and token cache, as Connect-AzAccount leaves them (a real
# account cannot sign in here). The console saves them after this profile ends.
Test-AzStep 'Simulated sign-in' {
    $a = 'Microsoft.Azure.Commands.Common.Authentication.Abstractions'
    $account = New-Object "$a.AzureAccount" -Property @{ Id = 'probe@example.com'; Type = 'User' }
    $tenant = New-Object "$a.AzureTenant" -Property @{ Id = '00000000-0000-0000-0000-00000000c1a1' }
    $subscription = New-Object "$a.AzureSubscription" -Property @{ Id = '00000000-0000-0000-0000-00000000c1a2'; Name = 'Probe'; State = 'Enabled' }
    $environment = [Microsoft.Azure.Commands.Common.Authentication.Abstractions.AzureEnvironment]::PublicEnvironments['AzureCloud']
    $context = New-Object "$a.AzureContext" -ArgumentList $subscription, $account, $environment, $tenant
    $profile = [Microsoft.Azure.Commands.Common.Authentication.Models.AzureRmProfile]::new()
    [void]$profile.TrySetDefaultContext('Probe', $context)
    Import-AzContext -AzureContext $profile -ErrorAction Stop | Out-Null
    $provider = Get-TokenProvider
    $provider.UpdateTokenDataWithoutFlush([Text.Encoding]::UTF8.GetBytes('{"probe":"c1a3"}'))
    $provider.FlushTokenData()
    $current = Get-AzContext
    if ($current.Account.Id -ne 'probe@example.com') { throw "context '$($current.Name)'" }
    $current.Name
}
if ($onFirstChance) { [AppDomain]::CurrentDomain.remove_FirstChanceException($onFirstChance) }
[IO.File]::WriteAllText($stageMarker, '')
Out-Probe "RESTART $probeFailures"
