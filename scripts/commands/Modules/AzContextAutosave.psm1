# AzContextAutosave.psm1: keeps an Az (Azure PowerShell) sign-in between
# console sessions on Android. See docs/modules.md, "Az sign-ins".
#
# Az saves contexts and tokens through Microsoft's token cache library (MSAL
# extensions), which knows only Windows, macOS and Linux. On Android it throws
# PlatformNotSupportedException, Az falls back to keeping the sign-in in
# memory, and the sign-in ends with the console. This module saves it instead,
# in the file format of Az's own Save-AzContext and Import-AzContext:
#  - The first time a session runs an Az command, it loads the saved sign-in
#    with Import-AzContext. A PostCommandLookupAction notices that command
#    after PowerShell has imported its module and before the command starts.
#    (PowerShell runs that action after module auto-loading: CommandDiscovery
#    .LookupCommandInfo.)
#  - After every command (modules/ConsoleSession.psm1 runs the session's
#    $ConsoleAfterCommand list) it saves the sign-in if it changed, and deletes
#    the file once no signed-in context is left (Disconnect-AzAccount,
#    Clear-AzContext).
# The file holds sign-in tokens and is not encrypted, as on Linux, where Az and
# the Azure CLI keep plaintext token caches. It is in the app's no_backup
# folder: private to the app, mode 0600, and left out of Android backups.
# Service principal secrets are not saved.
#
# Get-, Enable- and Disable-AzContextAutosave here take the place of Az's
# commands of those names: Az's fail on Android, and its Enable would make
# every later sign-in fail in that console.
param([string] $Directory)

if (-not $Directory) {
    # AppContext.BaseDirectory is Context.getFilesDir(). getNoBackupFilesDir()
    # is the no_backup folder beside it.
    $files = [IO.Path]::TrimEndingDirectorySeparator([AppContext]::BaseDirectory)
    $Directory = [IO.Path]::Combine([IO.Path]::GetDirectoryName($files), 'no_backup', 'Azure')
}
$script:Directory = $Directory
$script:ContextFile = [IO.Path]::Combine($Directory, 'AzureRmContext.json')
$script:OffFile = [IO.Path]::Combine($Directory, 'autosave-off')
$script:SessionMode = $null
$script:SavedDigest = $null
$script:SaveWarned = $false
$script:Notice = $null

function Get-AutosaveMode([string] $Scope) {
    # -Scope Process settings last for this console tab; CurrentUser settings
    # are kept as the presence of the autosave-off file.
    if ($Scope -ne 'CurrentUser' -and $script:SessionMode) { return $script:SessionMode }
    if ([IO.File]::Exists($script:OffFile)) { 'Process' } else { 'CurrentUser' }
}

function Initialize-AutosaveDirectory {
    if ([IO.Directory]::Exists($script:Directory)) { return }
    if ($IsWindows) { [void][IO.Directory]::CreateDirectory($script:Directory) }
    else {
        $private = [IO.UnixFileMode]'UserRead, UserWrite, UserExecute'
        [void][IO.Directory]::CreateDirectory($script:Directory, $private)
        [IO.File]::SetUnixFileMode($script:Directory, $private)
    }
}

function Get-FileDigest([string] $Path) {
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([IO.File]::ReadAllBytes($Path)))
}

function Remove-SavedSignIn {
    foreach ($path in $script:ContextFile, ($script:ContextFile + '.new')) {
        if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
    }
    $script:SavedDigest = $null
}

function Register-AzSignInSave {
    if ($null -eq $global:ConsoleAfterCommand) { $global:ConsoleAfterCommand = [Collections.Generic.List[scriptblock]]::new() }
    if (-not $global:ConsoleAfterCommand.Contains($script:SaveHook)) { $global:ConsoleAfterCommand.Add($script:SaveHook) }
}

function Restore-AzSignIn {
    # Az.Accounts runs its own functions while it imports, before its cmdlets
    # reach the session: wait for a later Az command until they have.
    if (-not (Get-Command Import-AzContext -CommandType Cmdlet -ListImported -ErrorAction Ignore)) { return }
    # Once per session. Stop watching lookups first: the commands below are
    # looked up too.
    $invoke = $ExecutionContext.InvokeCommand
    $invoke.PostCommandLookupAction = [Delegate]::Remove($invoke.PostCommandLookupAction, $script:LookupHandler)
    Register-AzSignInSave
    if ((Get-AutosaveMode) -ne 'CurrentUser' -or -not [IO.File]::Exists($script:ContextFile)) { return }
    try {
        $null = Import-AzContext -Path $script:ContextFile -ErrorAction Stop -WarningAction SilentlyContinue
        # Az skips a file it cannot parse without an error; a saved file always
        # holds a signed-in context.
        if (-not @(Get-AzContext -ListAvailable -ErrorAction Stop | Where-Object { $_.Account }).Count) { throw 'no signed-in context in it' }
        $script:SavedDigest = Get-FileDigest $script:ContextFile
    }
    catch {
        # Shown by Save-AzSignIn after the command: a warning written during
        # a command lookup has no pipeline to go to.
        $script:Notice = "The saved Azure sign-in could not be read ($($_.Exception.Message)) and was deleted. Sign in again with Connect-AzAccount."
        Remove-SavedSignIn
    }
}

function Save-AzSignIn {
    # Runs after every command once this session has used Az. Calls Az's
    # profile API rather than Get-AzContext and Save-AzContext, so it adds no
    # Az command telemetry. Returns text only for a problem, each once; the
    # console shows it as a warning.
    if ($script:Notice) { $script:Notice; $script:Notice = $null }
    if ((Get-AutosaveMode) -ne 'CurrentUser' -or -not (Get-Module Az.Accounts)) { return }
    try {
        $profileProvider = [Microsoft.Azure.Commands.Common.Authentication.Abstractions.AzureRmProfileProvider]::Instance
        $profile = $profileProvider.GetProfile[Microsoft.Azure.Commands.Common.Authentication.Models.AzureRmProfile]()
        if (-not $profile -or -not @($profile.Contexts.Values | Where-Object { $_.Account }).Count) {
            Remove-SavedSignIn
            return
        }
        Initialize-AutosaveDirectory
        $temp = $script:ContextFile + '.new'
        $profile.Save($temp, $true)
        if (-not $IsWindows) { [IO.File]::SetUnixFileMode($temp, [IO.UnixFileMode]'UserRead, UserWrite') }
        $digest = Get-FileDigest $temp
        if ($digest -ceq $script:SavedDigest -and [IO.File]::Exists($script:ContextFile)) {
            [IO.File]::Delete($temp)
            return
        }
        [IO.File]::Move($temp, $script:ContextFile, $true)
        $script:SavedDigest = $digest
    }
    catch {
        if (-not $script:SaveWarned) {
            $script:SaveWarned = $true
            "The Azure sign-in could not be saved: $($_.Exception.GetBaseException().Message)"
        }
    }
}

function Get-AzContextAutosaveSetting {
    <#
    .SYNOPSIS
    Shows whether Az sign-ins are saved for the next console session.
    .DESCRIPTION
    The app's version of Az's command (Az's own fails on Android). Mode is
    CurrentUser when sign-ins are saved, Process when they last only for this
    session. Contexts and tokens are saved together in one file. docs/modules.md
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('Process', 'CurrentUser')][string] $Scope,
        [Alias('AzContext', 'AzureRmContext', 'AzureCredential')] $DefaultProfile
    )
    [pscustomobject]@{
        Mode             = Get-AutosaveMode $Scope
        ContextDirectory = $script:Directory
        ContextFile      = [IO.Path]::GetFileName($script:ContextFile)
        CacheDirectory   = $script:Directory
        CacheFile        = [IO.Path]::GetFileName($script:ContextFile)
    }
}

function Enable-AzContextAutosave {
    <#
    .SYNOPSIS
    Saves Az sign-ins so the next console session is still signed in.
    .DESCRIPTION
    The app's version of Az's command (Az's own fails on Android). With
    -Scope Process, only this console tab saves. Saving is on by default.
    docs/modules.md
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [ValidateSet('Process', 'CurrentUser')][string] $Scope = 'CurrentUser',
        [Alias('AzContext', 'AzureRmContext', 'AzureCredential')] $DefaultProfile
    )
    $target = if ($Scope -eq 'Process') { 'This console tab' } else { 'Every console session' }
    if (-not $PSCmdlet.ShouldProcess($target, 'Save the Azure sign-in')) { return }
    if ($Scope -eq 'Process') { $script:SessionMode = 'CurrentUser' }
    else {
        $script:SessionMode = $null
        if ([IO.File]::Exists($script:OffFile)) { [IO.File]::Delete($script:OffFile) }
    }
    if (Get-Module Az.Accounts) {
        Register-AzSignInSave
        foreach ($problem in Save-AzSignIn) { Write-Warning $problem }
    }
    Get-AzContextAutosaveSetting -Scope $Scope
}

function Disable-AzContextAutosave {
    <#
    .SYNOPSIS
    Stops saving Az sign-ins; the next console session starts signed out.
    .DESCRIPTION
    The app's version of Az's command (Az's own fails on Android). With the
    default -Scope CurrentUser this also deletes the saved sign-in. With
    -Scope Process, only this console tab stops saving. docs/modules.md
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [ValidateSet('Process', 'CurrentUser')][string] $Scope = 'CurrentUser',
        [Alias('AzContext', 'AzureRmContext', 'AzureCredential')] $DefaultProfile
    )
    $target = if ($Scope -eq 'Process') { 'This console tab' } else { 'Every console session, and the saved sign-in' }
    if (-not $PSCmdlet.ShouldProcess($target, 'Stop saving the Azure sign-in')) { return }
    if ($Scope -eq 'Process') { $script:SessionMode = 'Process' }
    else {
        $script:SessionMode = $null
        Initialize-AutosaveDirectory
        [IO.File]::WriteAllText($script:OffFile, '')
        Remove-SavedSignIn
    }
    Get-AzContextAutosaveSetting -Scope $Scope
}

# The lookup handler is an expression tree, not a script block: it runs for
# every command lookup in the session until Az is first used, so it only
# compares the command's module name and calls PowerShell for an Az module.
$script:SaveHook = { Save-AzSignIn }
$restore = [Action[Management.Automation.CommandLookupEventArgs]] { param($Lookup) Restore-AzSignIn }
$E = [Linq.Expressions.Expression]
$sender = $E::Parameter([object], 'sender')
$lookup = $E::Parameter([Management.Automation.CommandLookupEventArgs], 'lookup')
$command = $E::Property($lookup, 'Command')
$moduleName = $E::Coalesce($E::Property($command, 'ModuleName'), $E::Constant(''))
$startsWith = [string].GetMethod('StartsWith', [type[]]@([string], [StringComparison]))
$isAz = $E::AndAlso(
    $E::NotEqual($command, $E::Constant($null, [Management.Automation.CommandInfo])),
    $E::Call($moduleName, $startsWith, [Linq.Expressions.Expression[]]@($E::Constant('Az.'), $E::Constant([StringComparison]::OrdinalIgnoreCase))))
$body = $E::IfThen($isAz, $E::Invoke($E::Constant($restore), [Linq.Expressions.Expression[]]@($lookup)))
$script:LookupHandler = $E::Lambda([EventHandler[Management.Automation.CommandLookupEventArgs]], $body,
    [Linq.Expressions.ParameterExpression[]]@($sender, $lookup)).Compile()
Remove-Variable E, sender, lookup, command, moduleName, startsWith, isAz, body, restore, files -ErrorAction Ignore

if (Get-Module Az.Accounts) {
    # Az is already in use here: keep what this session has and save from now on.
    Register-AzSignInSave
}
else {
    $ExecutionContext.InvokeCommand.PostCommandLookupAction = [Delegate]::Combine(
        $ExecutionContext.InvokeCommand.PostCommandLookupAction, $script:LookupHandler)
}
$ExecutionContext.SessionState.Module.OnRemove = {
    $invoke = $ExecutionContext.InvokeCommand
    $invoke.PostCommandLookupAction = [Delegate]::Remove($invoke.PostCommandLookupAction, $script:LookupHandler)
    if ($global:ConsoleAfterCommand) { [void]$global:ConsoleAfterCommand.Remove($script:SaveHook) }
}

Export-ModuleMember -Function Get-AzContextAutosaveSetting, Enable-AzContextAutosave, Disable-AzContextAutosave
