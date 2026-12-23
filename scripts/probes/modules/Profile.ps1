# Module installer device probe. tools/Invoke-ModuleProbe.ps1 places this as
# Profile.ps1 in a debuggable ConsoleHost build, so it runs in the console's
# first session like a user's profile: commands resolve from PWSH_APP_SCRIPTS
# on PATH exactly as typed at the prompt. Results go to module-probe.log
# beside this file, one line each: PASS, FAIL or INFO, then DONE <failures>.
# Two stages: the first ends with RESTART <failures> and leaves
# module-probe-stage2 behind; the runner waits for the console to save the Az
# sign-in, restarts the app, and the second stage checks the sign-in came back
# and then tests larger modules (Az.Resources, Az.Compute, Microsoft Graph,
# Exchange Online).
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
function Test-Refused([scriptblock] $Request, [string] $Pattern) {
    # Runs a request made with made-up credentials and expects the service's
    # own refusal; anything else is thrown for the step to report.
    try { $null = & $Request }
    catch {
        $text = "$(Get-ProbeErrorText $_) $($_.ErrorDetails)"
        if ($text -match $Pattern) { return "refused as expected: $($Matches[0])" }
        throw $text
    }
    throw 'made-up credentials were accepted'
}
$tokenRefused = 'InvalidAuthenticationToken|access token is invalid|JWT is not well formed|Unauthorized|\b401\b'
# Azure Resource Manager may look for the made-up subscription first.
$armRefused = "$tokenRefused|subscription '[-0-9a-f]+' could not be found"
# Shaped like an access token, so clients read it, but unsigned and made up.
$madeUpToken = (@('{"alg":"none","typ":"JWT"}'
        '{"aud":"https://example.invalid","iss":"https://example.invalid/","tid":"00000000-0000-0000-0000-00000000c1a1","appid":"00000000-0000-0000-0000-00000000c1a0","upn":"probe@example.com","scp":"User.Read","iat":1700000000,"nbf":1700000000,"exp":4000000000}'
        'probe') | ForEach-Object { [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($_)).TrimEnd('=').Replace('+', '-').Replace('/', '_') }) -join '.'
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

    # Further modules. No real account is available, so each service is asked
    # with made-up credentials: its own refusal proves the module loaded, built
    # the request, reached the service and read the answer.
    Test-AzStep 'Install Az.Resources and Az.Compute' {
        Install-Module Az.Resources, Az.Compute -AcceptLicense -Force -ErrorAction Stop | Out-Null
        (Get-InstalledModule Az.* -ErrorAction Stop | ForEach-Object { "$($_.Name) $($_.Version)" }) -join ', '
    }
    foreach ($moduleName in 'Az.Resources', 'Az.Compute') {
        Test-AzStep "Import $moduleName" {
            Import-Module $moduleName -ErrorAction Stop -WarningVariable importWarnings -WarningAction SilentlyContinue
            "$(@(Get-Command -Module $moduleName).Count) commands$(if ($importWarnings) { "; warnings: $($importWarnings -join ' | ')" })"
        }
    }
    Test-AzStep 'Az.Compute builds a VM configuration' {
        $vm = New-AzVMConfig -VMName 'probe' -VMSize 'Standard_B2s' -ErrorAction Stop |
            Set-AzVMOSDisk -Name 'probe-os' -CreateOption FromImage -ErrorAction Stop
        if ($vm.Name -ne 'probe' -or $vm.StorageProfile.OsDisk.Name -ne 'probe-os') { throw "got $($vm | ConvertTo-Json -Depth 3 -Compress)" }
        "$($vm.Name), $($vm.HardwareProfile.VmSize)"
    }
    Test-AzStep 'Context with a made-up access token' {
        $a = 'Microsoft.Azure.Commands.Common.Authentication.Abstractions'
        $account = New-Object "$a.AzureAccount" -Property @{ Id = 'probe@example.com'; Type = 'AccessToken' }
        foreach ($kind in 'AccessToken', 'GraphAccessToken', 'MicrosoftGraphAccessToken') { $account.ExtendedProperties[$kind] = $madeUpToken }
        $tenant = New-Object "$a.AzureTenant" -Property @{ Id = '00000000-0000-0000-0000-00000000c1a1' }
        $subscription = New-Object "$a.AzureSubscription" -Property @{ Id = '00000000-0000-0000-0000-00000000c1a2'; Name = 'Probe'; State = 'Enabled' }
        $environment = [Microsoft.Azure.Commands.Common.Authentication.Abstractions.AzureEnvironment]::PublicEnvironments['AzureCloud']
        $context = New-Object "$a.AzureContext" -ArgumentList $subscription, $account, $environment, $tenant
        $azProfile = [Microsoft.Azure.Commands.Common.Authentication.Models.AzureRmProfile]::new()
        [void]$azProfile.TrySetDefaultContext('Probe', $context)
        Import-AzContext -AzureContext $azProfile -ErrorAction Stop | Out-Null
        (Get-AzContext).Account.Type
    }
    Test-AzStep 'Az.Resources reaches Azure Resource Manager' { Test-Refused { Get-AzResourceGroup -ErrorAction Stop } $armRefused }
    Test-AzStep 'Az.Resources reaches Microsoft Graph' { Test-Refused { Get-AzADUser -First 1 -ErrorAction Stop } $tokenRefused }
    Test-AzStep 'Az.Compute reaches Azure Resource Manager' { Test-Refused { Get-AzVM -ErrorAction Stop } $armRefused }
    Test-AzStep 'Az device code sign-in starts' {
        Test-Refused { Connect-AzAccount -UseDeviceAuthentication -Tenant '00000000-0000-0000-0000-00000000c1a1' -ErrorAction Stop -WarningAction SilentlyContinue } 'AADSTS\d+'
    }
    Test-AzStep 'Az leaves nothing behind' {
        Clear-AzContext -Scope Process -Force -ErrorAction Stop
        $problems = @(Invoke-AfterCommand)
        if ($problems) { throw ($problems -join ' | ') }
        'cleared'
    }

    Test-AzStep 'Install Microsoft.Graph.Users' {
        Install-Module Microsoft.Graph.Users -AcceptLicense -Force -ErrorAction Stop | Out-Null
        (Get-InstalledModule Microsoft.Graph.* -ErrorAction Stop | ForEach-Object { "$($_.Name) $($_.Version), set aside: $(@($_.AppProvidedAssemblies.Name) -join ', ')" }) -join '; '
    }
    foreach ($moduleName in 'Microsoft.Graph.Authentication', 'Microsoft.Graph.Users') {
        Test-AzStep "Import $moduleName" {
            Import-Module $moduleName -ErrorAction Stop -WarningVariable importWarnings -WarningAction SilentlyContinue
            "$(@(Get-Command -Module $moduleName).Count) commands$(if ($importWarnings) { "; warnings: $($importWarnings -join ' | ')" })"
        }
    }
    Test-AzStep 'Find-MgGraphCommand works offline' {
        $found = @(Find-MgGraphCommand -Command Get-MgUser -ErrorAction Stop)
        if (-not $found) { throw 'nothing found' }
        "$($found[0].Method) $($found[0].URI)"
    }
    Test-AzStep 'Graph app sign-in reaches Microsoft Entra ID' {
        $credential = [pscredential]::new('00000000-0000-0000-0000-00000000c1a0', (ConvertTo-SecureString 'not-a-real-secret' -AsPlainText -Force))
        Test-Refused { Connect-MgGraph -ClientSecretCredential $credential -TenantId '00000000-0000-0000-0000-00000000c1a1' -NoWelcome -ErrorAction Stop } 'AADSTS\d+'
    }
    Test-AzStep 'Graph sign-in with no options uses a device code' {
        Test-Refused { Connect-MgGraph -TenantId '00000000-0000-0000-0000-00000000c1a1' -NoWelcome -ErrorAction Stop } 'AADSTS\d+'
    }
    # What the app's defaults for Connect-MgGraph avoid: reported, not counted.
    try { Out-Probe "INFO Graph saving its sign-in itself: $(Test-Refused { Connect-MgGraph -UseDeviceCode -ContextScope CurrentUser -TenantId '00000000-0000-0000-0000-00000000c1a1' -NoWelcome -ErrorAction Stop } 'AADSTS\d+')" }
    catch { Out-Probe "INFO Graph saving its sign-in itself: $(Get-ProbeErrorText $_)" }
    Test-AzStep 'Get-MgUser reaches Microsoft Graph' {
        Connect-MgGraph -AccessToken (ConvertTo-SecureString $madeUpToken -AsPlainText -Force) -NoWelcome -ErrorAction Stop -WarningVariable defaultWarnings -WarningAction SilentlyContinue
        if ($defaultWarnings) { throw "warnings: $($defaultWarnings -join ' | ')" }
        Test-Refused { Get-MgUser -Top 1 -ErrorAction Stop } $tokenRefused
    }
    Test-AzStep 'Disconnect-MgGraph' {
        Disconnect-MgGraph -ErrorAction Stop | Out-Null
        if (Get-MgContext) { throw 'still connected' }
        'disconnected'
    }

    Test-AzStep 'Install ExchangeOnlineManagement' {
        Install-Module ExchangeOnlineManagement -AcceptLicense -Force -ErrorAction Stop | Out-Null
        (Get-InstalledModule ExchangeOnlineManagement, PowerShellGet, PackageManagement -ErrorAction Stop | ForEach-Object { "$($_.Name) $($_.Version)" }) -join ', '
    }
    Test-AzStep 'Import ExchangeOnlineManagement' {
        Import-Module ExchangeOnlineManagement -ErrorAction Stop -WarningVariable importWarnings -WarningAction SilentlyContinue
        "$(@(Get-Command -Module ExchangeOnlineManagement).Count) commands$(if ($importWarnings) { "; warnings: $($importWarnings -join ' | ')" })"
    }
    Test-AzStep "Install-Module is still the app's beside PowerShellGet" {
        if (-not (Get-Module PowerShellGet)) { throw 'PowerShellGet was not imported' }
        foreach ($name in 'Find-Module', 'Get-InstalledModule', 'Install-Module', 'Uninstall-Module', 'Update-Module') {
            $command = Get-Command $name -ErrorAction Stop
            $path = if ($command.CommandType -eq 'Alias') { $command.ResolvedCommand.Source } else { "$($command.CommandType) from $($command.Source)" }
            if ($path -cne (Join-Path $env:PWSH_APP_SCRIPTS "$name.ps1")) { throw "$name is $path" }
        }
        "Find-Module gives $((Find-Module PSWriteColor -ErrorAction Stop).Version)"
    }
    Test-AzStep 'Exchange app sign-in reaches Microsoft Entra ID' {
        $rsa = [Security.Cryptography.RSA]::Create(2048)
        $request = [Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=probe', $rsa, [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pkcs1)
        $certificate = $request.CreateSelfSigned([DateTimeOffset]::UtcNow.AddDays(-1), [DateTimeOffset]::UtcNow.AddDays(1))
        Test-Refused { Connect-ExchangeOnline -Certificate $certificate -AppId '00000000-0000-0000-0000-00000000c1a0' -Organization 'subsystem-probe-c1a1.invalid' -ShowBanner:$false -ErrorAction Stop } 'AADSTS\d+'
    }
    Test-AzStep 'Exchange Online refuses a made-up token' {
        Test-Refused { Connect-ExchangeOnline -AccessToken $madeUpToken -Organization 'subsystem-probe-c1a1.invalid' -ShowBanner:$false -ErrorAction Stop } "$tokenRefused|UnAuthorized"
    }
    # The sign-in a phone user needs. Runs beside the probe, because it waits
    # for the code to be entered. The code's prompt is checked, and that the
    # console's own Stop ends the wait. Console text is collected here, since
    # the tab running this probe would take it; stage 1 checks that a tab
    # shows it.
    Test-AzStep 'Exchange device code sign-in shows its code and stops' {
        $console = [IO.StringWriter]::new()
        $original = [Console]::Out
        [Console]::SetOut([IO.TextWriter]::Synchronized($console))
        try {
            $shell = [powershell]::Create()
            [void]$shell.AddScript('Import-Module ExchangeOnlineManagement; Connect-ExchangeOnline -Device -ShowBanner:$false')
            $output = [Management.Automation.PSDataCollection[psobject]]::new()
            # Reading it while the command runs would otherwise wait for its end.
            $output.EnumeratorNeverBlocks = $true
            $pending = $shell.BeginInvoke([Management.Automation.PSDataCollection[psobject]]::new(), $output)
            $watch = [Diagnostics.Stopwatch]::StartNew()
            $seen = $null
            while (-not $seen -and $watch.Elapsed.TotalSeconds -lt 120) {
                Start-Sleep -Milliseconds 500
                $streams = [ordered]@{ output = "$output"; information = "$($shell.Streams.Information)"; warning = "$($shell.Streams.Warning)"; 'console text' = $console.ToString() }
                foreach ($stream in $streams.GetEnumerator()) { if ($stream.Value -match 'https://\S*(devicelogin|/device)\S*') { $seen = $stream.Key; break } }
                if ($pending.IsCompleted) { break }
            }
            $ended = ''
            if (-not $seen -and $pending.IsCompleted) { try { [void]$shell.EndInvoke($pending) } catch { $ended = Get-ProbeErrorText $_ } }
            else {
                $consoleSource = [Management.Automation.Language.Parser]::ParseFile((Join-Path $env:PWSH_APP_SCRIPTS 'ConsoleSession.psm1'), [ref]$null, [ref]$null)
                . ([scriptblock]::Create($consoleSource.Find({ $args[0] -is [Management.Automation.Language.FunctionDefinitionAst] -and $args[0].Name -eq 'Stop-ConsoleSubmission' }, $true).Extent.Text))
                Start-Sleep -Seconds 3
                if ($seen -and $pending.IsCompleted) { throw "the code showed in the $seen stream, but the sign-in ended before Stop" }
                $shownAfter = $watch.Elapsed.TotalSeconds - 3
                $watch.Restart()
                Stop-ConsoleSubmission @{ Invocation = $shell; Result = $pending; Stop = $null }
                $stopped = $pending.AsyncWaitHandle.WaitOne(30000)
                $stopTime = $watch.Elapsed.TotalSeconds
                if ($seen -and -not $stopped) { throw "the code showed in the $seen stream, but Stop did not end the wait within 30 s" }
            }
            if (-not $seen) { throw "no code after $([int]$watch.Elapsed.TotalSeconds) s; $(($streams.GetEnumerator() | ForEach-Object { "$($_.Key) '$($_.Value)'" }) -join ', '), errors '$($shell.Streams.Error)', ended '$ended'" }
            "in the $seen stream after $($shownAfter.ToString('N1')) s; Stop ended the wait in $($stopTime.ToString('N1')) s"
        }
        finally { [Console]::SetOut($original) }
    }
    if ($onFirstChance) { [AppDomain]::CurrentDomain.remove_FirstChanceException($onFirstChance) }
    [IO.File]::Delete($stageMarker)
    # For the runner's screenshot: one line through each way of printing.
    [Console]::WriteLine('Console text shows here.')
    Write-Host 'Write-Host shows here.'
    Out-Probe "DONE $probeFailures"
    return
}

Out-Probe "INFO PowerShell $($PSVersionTable.PSVersion), $([Runtime.InteropServices.RuntimeInformation]::RuntimeIdentifier)"
Out-Probe "INFO PSModulePath $env:PSModulePath"
Out-Probe "INFO IsAndroid $([OperatingSystem]::IsAndroid()), IsOSPlatform(Linux) $([Runtime.InteropServices.RuntimeInformation]::IsOSPlatform([Runtime.InteropServices.OSPlatform]::Linux))"

Test-Step 'Install-Module resolves from the app scripts' {
    $c = Get-Command Install-Module -ErrorAction Stop
    if ($c.CommandType -eq 'Alias') { $c = $c.ResolvedCommand }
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
# Commands that open their own runspaces find PowerShell's built-in commands
# through the manifests the app writes (BuiltInModules.psm1).
Test-Step 'Built-in module manifests are in place' {
    $root = Join-Path $PSHOME 'Modules'
    if ("$env:PSModulePath".Split([IO.Path]::PathSeparator) -cnotcontains $root) { throw "$root is not on PSModulePath $env:PSModulePath" }
    $listed = foreach ($name in 'Microsoft.PowerShell.Host', 'Microsoft.PowerShell.Management', 'Microsoft.PowerShell.Security', 'Microsoft.PowerShell.Utility') {
        $file = [IO.Path]::Combine($root, $name, "$name.psd1")
        if (-not [IO.File]::Exists($file)) { throw "$file missing" }
        $manifest = Import-PowerShellDataFile $file
        # Every command this session has from the library is in the manifest.
        $library = $manifest.NestedModules[0] -replace '\.dll$'
        $absent = @(Get-Command -CommandType Cmdlet | Where-Object { $_.ImplementingType -and $_.ImplementingType.Assembly.GetName().Name -eq $library -and $_.Name -notin $manifest.CmdletsToExport })
        if ($absent) { throw "$name lacks $($absent.Name -join ', ')" }
        "$name $(@($manifest.CmdletsToExport).Count)"
    }
    "$root ($($listed -join ', '))"
}
Test-Step 'Built-in manifests are not rewritten' {
    Import-Module (Join-Path $env:PWSH_APP_SCRIPTS 'BuiltInModules.psm1') -ErrorAction Stop
    $elapsed = Measure-Command { $wrote = Update-BuiltInModule }
    Remove-Module BuiltInModules
    if ($wrote) { throw 'written again' }
    '{0:N0} ms to check' -f $elapsed.TotalMilliseconds
}
Test-Step 'Modules can see which libraries the app has' {
    $listed = @("$([AppContext]::GetData('TRUSTED_PLATFORM_ASSEMBLIES'))".Split([IO.Path]::PathSeparator, [StringSplitOptions]::RemoveEmptyEntries) | ForEach-Object { [IO.Path]::GetFileNameWithoutExtension($_) })
    foreach ($library in 'System.Memory', 'System.Management.Automation', 'System.ServiceModel.Primitives') { if ($library -cnotin $listed) { throw "$library is not among the $($listed.Count) listed" } }
    # Each listed library is one the app can load.
    $absent = @(foreach ($library in $listed) { try { [void][Reflection.Assembly]::Load($library) } catch { $library } })
    if ($absent) { throw "listed but not in the app: $($absent -join ', ')" }
    "$($listed.Count) libraries"
}
Test-Step 'Console cancel handlers work' {
    # Added and removed twice: .NET forgets its registration with the last one.
    foreach ($round in 1, 2) {
        $source = [Threading.CancellationTokenSource]::new()
        $parameters = [Linq.Expressions.ParameterExpression[]]@([Linq.Expressions.Expression]::Parameter([object]), [Linq.Expressions.Expression]::Parameter([ConsoleCancelEventArgs]))
        $handler = [Linq.Expressions.Expression]::Lambda([ConsoleCancelEventHandler], [Linq.Expressions.Expression]::Call([Linq.Expressions.Expression]::Constant($source), [Threading.CancellationTokenSource].GetMethod('Cancel', [type[]]@())), $parameters).Compile()
        [Console]::add_CancelKeyPress($handler)
        try { [AppContext]::GetData('Pwsh.CancelKeyPress').Invoke([Runtime.InteropServices.PosixSignalContext]::new([Runtime.InteropServices.PosixSignal]::SIGINT)) }
        finally { [Console]::remove_CancelKeyPress($handler) }
        if (-not $source.IsCancellationRequested) { throw "the handler was not called in round $round" }
    }
    'called twice'
}
Test-Step 'Console text and colours reach the tab' {
    # The console's own function, with the writer's lock held so that the tab
    # running this probe does not take the text first.
    $consoleSource = [Management.Automation.Language.Parser]::ParseFile((Join-Path $env:PWSH_APP_SCRIPTS 'ConsoleSession.psm1'), [ref]$null, [ref]$null)
    . ([scriptblock]::Create($consoleSource.Find({ $args[0] -is [Management.Automation.Language.FunctionDefinitionAst] -and $args[0].Name -eq 'Receive-ConsoleText' }, $true).Extent.Text))
    $model = [pscustomobject]@{ Received = [Collections.Generic.List[string]]::new() }
    $model | Add-Member ScriptMethod Write { param($kind, $value) $this.Received.Add("${kind}:$value") }
    $writer = [AppContext]::GetData('Pwsh.ConsoleText').Writer
    [Threading.Monitor]::Enter($writer)
    try {
        Receive-ConsoleText $model
        $model.Received.Clear()
        $before = [Console]::ForegroundColor
        [Console]::ForegroundColor = 'Red'
        [Console]::WriteLine('one')
        [Console]::ResetColor()
        [Console]::ForegroundColor = $before
        [Console]::Error.WriteLine('two')
        Receive-ConsoleText $model
        Receive-ConsoleText $model
    }
    finally { [Threading.Monitor]::Exit($writer) }
    if ("$($model.Received)" -cne "Output:one`ntwo`n") { throw "got '$($model.Received)'" }
    'received once'
}
Test-Step 'A plain new runspace has the basic commands' {
    $shell = [powershell]::Create()
    try {
        [void]$shell.AddScript('Set-Location /; $s = ConvertTo-SecureString x -AsPlainText -Force; "{0} {1} {2}" -f (Get-Location).Path, $s.Length, (Get-Date).GetType().Name')
        $elapsed = Measure-Command { $result = $shell.Invoke() }
        if ($shell.Streams.Error.Count) { throw "$($shell.Streams.Error -join ' | ')" }
        if ("$result" -cne '/ 1 DateTime') { throw "got '$result'" }
        '{0:N0} ms' -f $elapsed.TotalMilliseconds
    }
    finally { $shell.Dispose() }
}
Test-Step 'Start-ThreadJob runs' {
    $job = Start-ThreadJob { 6 * 7 }
    $result = $job | Wait-Job -Timeout 60 | Receive-Job -ErrorAction Stop
    if ($job.State -ne 'Completed' -or $result -ne 42) { throw "state $($job.State), result '$result', reason '$($job.JobStateInfo.Reason)'" }
    $job | Remove-Job -Force
    "$result"
}
Test-Step 'Thread jobs have commands, files and installed modules' {
    $folder = (Get-Location).Path
    $jobs = 1..3 | ForEach-Object { Start-ThreadJob { param($n) Import-Module PSWriteColor -ErrorAction Stop; [pscustomobject]@{ N = $n; Folder = (Get-Location).Path; Json = (@{ n = $n } | ConvertTo-Json -Compress); Color = [bool](Get-Command Write-Color); Installer = (Get-Command Install-Module).CommandType } } -ArgumentList $_ }
    $results = @($jobs | Wait-Job -Timeout 120 | Receive-Job -ErrorAction Stop | Sort-Object N)
    $jobs | Remove-Job -Force
    if ($results.Count -ne 3) { throw "$($results.Count) results" }
    foreach ($r in $results) {
        if ($r.Folder -cne $folder -or $r.Json -cne "{`"n`":$($r.N)}" -or -not $r.Color) { throw "$($r | ConvertTo-Json -Compress), expected folder $folder" }
    }
    "3 jobs in $folder; Install-Module there is $($results[0].Installer)"
}
Test-Step 'ForEach-Object -Parallel runs' {
    $factor = 10
    $elapsed = Measure-Command {
        $results = @(1..8 | ForEach-Object -Parallel { Start-Sleep -Milliseconds 500; Write-Output ($_ * $using:factor) } -ThrottleLimit 4 | Sort-Object)
    }
    if (($results -join ',') -cne '10,20,30,40,50,60,70,80') { throw "got '$($results -join ',')'" }
    '8 items of 0.5 s, 4 at a time, in {0:N1} s' -f $elapsed.TotalSeconds
}
Test-Step 'ForEach-Object -Parallel -AsJob runs' {
    $job = 1..4 | ForEach-Object -Parallel { (Get-Date).AddDays($_) | Get-Member -Name Year | ForEach-Object Name } -AsJob
    $results = @($job | Wait-Job -Timeout 60 | Receive-Job -ErrorAction Stop)
    $job | Remove-Job -Force
    if (($results -join ',') -cne 'Year,Year,Year,Year') { throw "got '$($results -join ',')'" }
    "$($results.Count) results"
}
# Whether this console can record a transcript is up to its host: reported.
try {
    $transcript = Join-Path $env:TMPDIR 'module-probe-transcript.txt'
    Start-Transcript -Path $transcript -ErrorAction Stop | Out-Null
    Stop-Transcript -ErrorAction Stop | Out-Null
    Out-Probe "INFO Start-Transcript works: $([IO.File]::Exists($transcript))"
    [IO.File]::Delete($transcript)
}
catch { Out-Probe "INFO Start-Transcript: $(Get-ProbeErrorText $_)" }
Test-Step 'Run a script module command' {
    $text = (Write-Color -Text 'probe ', 'text' -Color Green, Yellow -ErrorAction Stop 6>&1 | ForEach-Object { "$_" }) -join ''
    "'$($text.Trim())'"
}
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
