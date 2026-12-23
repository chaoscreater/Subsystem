# Shell conveniences acquired from Subsystem-Research's alias table and shell-functions.ps1.
# The canonical PowerShell cmdlets retain their normal provider semantics.
$aliases = [ordered]@{
    sl='Set-Location'; chdir='Set-Location'; pwd='Get-Location'; pushd='Push-Location'; popd='Pop-Location'
    ls='Get-ChildItem'; dir='Get-ChildItem'; gci='Get-ChildItem'; cat='Get-Content'; type='Get-Content'; gc='Get-Content'
    echo='Write-Output'; write='Write-Output'; cp='Copy-Item'; copy='Copy-Item'; cpi='Copy-Item'
    mv='Move-Item'; move='Move-Item'; mi='Move-Item'; rm='Remove-Item'; del='Remove-Item'; rd='Remove-Item'
    ri='Remove-Item'; rmdir='Remove-Item'; erase='Remove-Item'; ren='Rename-Item'; rni='Rename-Item'
    h='Get-History'; history='Get-History'; ghy='Get-History'; clhy='Clear-History'; man='Get-Help'; help='Get-Help'
    gip='Get-ItemProperty'; which='Get-Command'; gcm='Get-Command'; ps='Get-Process'; gps='Get-Process'
    kill='Stop-Process'; sps='Stop-Process'; grep='Select-String'; sls='Select-String'; sort='Sort-Object'
    tee='Tee-Object'; diff='Compare-Object'; compare='Compare-Object'; measure='Measure-Object'
    curl='Invoke-WebRequest'; wget='Invoke-WebRequest'; iwr='Invoke-WebRequest'; irm='Invoke-RestMethod'
    alias='Get-Alias'; gal='Get-Alias'; sal='Set-Alias'; foreach='ForEach-Object'; '%'='ForEach-Object'
    where='Where-Object'; '?'='Where-Object'; select='Select-Object'; clear='Clear-Host'; cls='Clear-Host'
}
foreach ($entry in $aliases.GetEnumerator()) {
    $existing=Get-Item -LiteralPath ('Alias:'+$entry.Key) -ErrorAction Ignore
    if ($existing -and $existing.Definition -ceq $entry.Value) { continue }
    if ($existing) { Set-Alias -Name $entry.Key -Value $entry.Value -Option $existing.Options -Scope Global -Force }
    else { Set-Alias -Name $entry.Key -Value $entry.Value -Scope Global }
}

function global:Set-WorkspaceLocation {
    [CmdletBinding(DefaultParameterSetName='Path')]
    param([Parameter(Position=0,ParameterSetName='Path')][string]$Path,
          [Parameter(Mandatory,ParameterSetName='Literal')][string]$LiteralPath,
          [switch]$PassThru)
    if ($PSCmdlet.ParameterSetName -eq 'Literal') {
        Set-Location -LiteralPath $LiteralPath -PassThru:$PassThru
        return
    }
    if (!$Path) { $Path=if ($env:PWSH_USER_SCRIPTS) { $env:PWSH_USER_SCRIPTS } else { $HOME } }
    try { Set-Location -Path $Path -PassThru:$PassThru -ErrorAction Stop; return }
    catch {
        if ($_.Exception -isnot [Management.Automation.ItemNotFoundException] -or
            (Get-Location).Provider.Name -ne 'FileSystem' -or [WildcardPattern]::ContainsWildcardCharacters($Path)) { throw }
        $requested=$ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
        if (![IO.Path]::IsPathFullyQualified($requested)) { throw }
        $root=[IO.Path]::GetPathRoot($requested)
        $resolved=$root
        foreach ($part in $requested.Substring($root.Length).Split([IO.Path]::DirectorySeparatorChar,[StringSplitOptions]::RemoveEmptyEntries)) {
            $exact=[IO.Path]::Combine($resolved,$part)
            if ([IO.Directory]::Exists($exact)) { $resolved=$exact; continue }
            if (![IO.Directory]::Exists($resolved)) { throw }
            $matches=@([IO.DirectoryInfo]::new($resolved).EnumerateDirectories() | Where-Object { [string]::Equals($_.Name,$part,[StringComparison]::OrdinalIgnoreCase) })
            if ($matches.Count -ne 1) { throw }
            $resolved=$matches[0].FullName
        }
        Set-Location -LiteralPath $resolved -PassThru:$PassThru
    }
}
$cdAlias=Get-Item -LiteralPath Alias:cd -ErrorAction Ignore
if ($cdAlias) { Set-Alias cd Set-WorkspaceLocation -Option $cdAlias.Options -Scope Global -Force }
else { Set-Alias cd Set-WorkspaceLocation -Scope Global }
# Android differs from a PC in ways modules notice. Each fix below runs once per
# process. If one fails the tab still works; it says what will not, once, after
# its first command.
$noticeAfterCommand={
    param([string]$Text)
    if ($null -eq $global:ConsoleAfterCommand) { $global:ConsoleAfterCommand=[Collections.Generic.List[scriptblock]]::new() }
    $notice=@{ Text=$Text }
    $notice.Hook={ [void]$global:ConsoleAfterCommand.Remove($notice.Hook); $notice.Text }.GetNewClosure()
    $global:ConsoleAfterCommand.Add($notice.Hook)
}
# Runspaces the console does not prepare itself (Start-ThreadJob, ForEach-Object
# -Parallel) find PowerShell's own commands through manifests in $PSHOME/Modules,
# which the APK cannot carry. BuiltInModules.psm1 writes them; once per process.
$builtInModules=[IO.Path]::Combine($PSScriptRoot,'BuiltInModules.psm1')
if ([OperatingSystem]::IsAndroid() -and [IO.File]::Exists($builtInModules) -and ![AppContext]::GetData('Pwsh.BuiltInModules')) {
    try {
        Import-Module $builtInModules -ErrorAction Stop
        [void](Update-BuiltInModule)
        Remove-Module BuiltInModules
        [AppContext]::SetData('Pwsh.BuiltInModules',$true)
    }
    catch { & $noticeAfterCommand "Start-ThreadJob and ForEach-Object -Parallel may lack basic commands: $($_.Exception.Message)" }
}
# .NET on Android publishes no list of its libraries, which Microsoft Graph
# needs. It refuses Ctrl+C handlers, which Exchange Online adds, and sends
# console text, such as Exchange's sign-in code, to the system log
# (AndroidRuntime.psm1). Set before any module loads.
$androidRuntime=[IO.Path]::Combine($PSScriptRoot,'AndroidRuntime.psm1')
if ([OperatingSystem]::IsAndroid() -and [IO.File]::Exists($androidRuntime) -and ![AppContext]::GetData('Pwsh.CancelKeyPress')) {
    try {
        Import-Module $androidRuntime -ErrorAction Stop
        [void](Set-RuntimeLibraryList -Path ([IO.Path]::Combine($PSScriptRoot,'RuntimeLibraries.txt')))
        [AppContext]::SetData('Pwsh.ConsoleText',(Enable-ConsoleText))
        [AppContext]::SetData('Pwsh.CancelKeyPress',(Enable-ConsoleCancelEvent))
        Remove-Module AndroidRuntime
    }
    catch { & $noticeAfterCommand "Microsoft Graph and Exchange Online may not work: $($_.Exception.Message)" }
}
Remove-Variable builtInModules,androidRuntime,noticeAfterCommand
# A module that depends on PowerShellGet (ExchangeOnlineManagement does) brings
# commands with the same names as the app's installer, and an imported function
# comes before a script on PATH. PowerShellGet's Install-Module does not know
# about libraries the app already has (docs/modules.md). Aliases come first.
foreach ($name in 'Find-Module','Get-InstalledModule','Install-Module','Uninstall-Module','Update-Module') {
    $command=[IO.Path]::Combine($PSScriptRoot,"$name.ps1")
    if ([IO.File]::Exists($command)) { Set-Alias -Name $name -Value $command -Scope Global }
}
# Microsoft Graph cannot save sign-ins or open a browser on Android: its
# libraries support Windows, macOS and Linux only, and Connect-MgGraph fails.
# Keep its sign-in in memory and use a code by default (docs/modules.md).
if ([OperatingSystem]::IsAndroid() -and $null -ne $global:PSDefaultParameterValues) {
    foreach ($default in @{ 'Connect-MgGraph:ContextScope'='Process'; 'Connect-MgGraph:UseDeviceCode'=$true }.GetEnumerator()) {
        if (!$global:PSDefaultParameterValues.Contains($default.Key)) { $global:PSDefaultParameterValues[$default.Key]=$default.Value }
    }
}
Remove-Variable name,command,default -ErrorAction Ignore
# Modules from Install-Module live in the user module folder under
# XDG_DATA_HOME (docs/modules.md). Keep it on PSModulePath in every session so
# Import-Module and command auto-loading find them after a restart.
if ($env:XDG_DATA_HOME) {
    $moduleRoot=[IO.Path]::Combine($env:XDG_DATA_HOME,'powershell','Modules')
    [void][IO.Directory]::CreateDirectory($moduleRoot)
    $modulePaths=@("$env:PSModulePath".Split([IO.Path]::PathSeparator,[StringSplitOptions]::RemoveEmptyEntries) | ForEach-Object { [IO.Path]::TrimEndingDirectorySeparator($_) })
    if ($modulePaths -cnotcontains $moduleRoot) {
        $env:PSModulePath=(@($moduleRoot)+$modulePaths) -join [IO.Path]::PathSeparator
    }
    # Az cannot save a sign-in on Android; AzContextAutosave.psm1 does it for
    # Az (docs/modules.md). Loaded only once Az.Accounts is installed.
    $azAutosave=[IO.Path]::Combine($PSScriptRoot,'AzContextAutosave.psm1')
    if ([OperatingSystem]::IsAndroid() -and [IO.File]::Exists($azAutosave) -and
        [IO.Directory]::Exists([IO.Path]::Combine($moduleRoot,'Az.Accounts'))) {
        Import-Module $azAutosave -Global
    }
    Remove-Variable moduleRoot,modulePaths,azAutosave
}
function global:cd.. { Set-Location .. }
function global:cd... { Set-Location ../.. }
function global:Clear-Host { Write-Host -NoNewline "`e[2J`e[H" }
function global:mkdir { param([Parameter(ValueFromPipeline=$true)][string[]]$Path) process { New-Item -ItemType Directory -Path $Path } }
function global:deltree { param([Parameter(ValueFromPipeline=$true)][string[]]$Path) process { Remove-Item -Recurse -Force -Path $Path } }
function global:ipconfig {
    [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() |
        Where-Object OperationalStatus -eq 'Up' |
        ForEach-Object { $_.GetIPProperties().UnicastAddresses } |
        Where-Object { $_.Address.AddressFamily -eq 'InterNetwork' -and ![System.Net.IPAddress]::IsLoopback($_.Address) } |
        Select-Object Address,IPv4Mask
}
