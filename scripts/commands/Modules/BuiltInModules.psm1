# BuiltInModules.psm1: lets every new runspace find PowerShell's own commands.
#
# A new runspace starts with Microsoft.PowerShell.Core only. On a PC the rest
# (Set-Location, Write-Output, ConvertTo-SecureString, ...) loads on first use:
# PowerShell searches $PSHOME/Modules for a manifest that lists the command.
# The APK serves the libraries from its assembly store and has no such folder,
# so runspaces the console did not prepare itself (Start-ThreadJob,
# ForEach-Object -Parallel, [powershell]::Create()) had none of them.
#
# Update-BuiltInModule writes those manifests. Each names its library without
# a path; PowerShell finds no file and loads it by name from the store. The
# command lists come from the libraries themselves, so they cannot drift from
# the shipped version. ShellFunctions.ps1 calls this once per app process.
Set-StrictMode -Version Latest

# PowerShell's own names and GUIDs, so modules that require them by either match.
$script:BuiltInModules = @(
    @{ Name = 'Microsoft.PowerShell.Management'; Library = 'Microsoft.PowerShell.Commands.Management'; Guid = 'eefcb906-b326-4e99-9f54-8b4bb6ef3c6d' }
    @{ Name = 'Microsoft.PowerShell.Utility'; Library = 'Microsoft.PowerShell.Commands.Utility'; Guid = '1da87e53-152b-403e-98dc-74d7b4d63d59' }
    @{ Name = 'Microsoft.PowerShell.Security'; Library = 'Microsoft.PowerShell.Security'; Guid = 'a94c8c7e-9810-47c0-b8af-65089c13a35a' }
    @{ Name = 'Microsoft.PowerShell.Host'; Library = 'Microsoft.PowerShell.ConsoleHost'; Guid = '56d66100-99a0-4ffc-a12d-eee9a6718aef' }
)
# Raise when the manifest text changes, so installed apps rewrite theirs.
$script:ManifestFormat = 1

function Get-LibraryCommand([Reflection.Assembly] $Library) {
    # The cmdlets a library defines, and the aliases declared on them.
    $cmdlets = [Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
    $aliases = [Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
    foreach ($type in $Library.GetExportedTypes()) {
        if ($type.IsAbstract -or -not $type.IsSubclassOf([Management.Automation.Cmdlet])) { continue }
        $cmdlet = [Attribute]::GetCustomAttribute($type, [Management.Automation.CmdletAttribute], $false)
        if (-not $cmdlet) { continue }
        [void]$cmdlets.Add("$($cmdlet.VerbName)-$($cmdlet.NounName)")
        $alias = [Attribute]::GetCustomAttribute($type, [Management.Automation.AliasAttribute], $false)
        if ($alias) { foreach ($name in $alias.AliasNames) { [void]$aliases.Add($name) } }
    }
    @{ Cmdlets = @($cmdlets); Aliases = @($aliases) }
}

function ConvertTo-ManifestList([string[]] $Names) {
    '@(' + (@($Names | ForEach-Object { "'" + $_.Replace("'", "''") + "'" }) -join ', ') + ')'
}

function Update-BuiltInModule {
    # Writes the manifests below -Path unless they match the loaded libraries
    # already. Returns $true when it wrote them.
    param([string] $Path = [IO.Path]::Combine($PSHOME, 'Modules'))
    $libraries = @{}
    $stamp = "format $($script:ManifestFormat)"
    foreach ($module in $script:BuiltInModules) {
        $library = [Reflection.Assembly]::Load($module.Library)
        $libraries[$module.Name] = $library
        $stamp += "`n$($module.Library) $($library.ManifestModule.ModuleVersionId)"
    }
    $stampFile = [IO.Path]::Combine($Path, '.built-in')
    if ([IO.File]::Exists($stampFile) -and [IO.File]::ReadAllText($stampFile) -ceq $stamp) {
        $missing = @($script:BuiltInModules | Where-Object { -not [IO.File]::Exists([IO.Path]::Combine($Path, $_.Name, "$($_.Name).psd1")) })
        if (-not $missing) { return $false }
    }
    foreach ($module in $script:BuiltInModules) {
        $commands = Get-LibraryCommand $libraries[$module.Name]
        if (-not $commands.Cmdlets) { throw "$($module.Library) defines no cmdlets." }
        $text = @"
# Written by the app (BuiltInModules.psm1); replaced when its libraries change.
@{
    GUID = '$($module.Guid)'
    Author = 'PowerShell'
    CompanyName = 'Microsoft Corporation'
    ModuleVersion = '7.0.0.0'
    CompatiblePSEditions = @('Core')
    PowerShellVersion = '3.0'
    NestedModules = @('$($module.Library).dll')
    FunctionsToExport = @()
    CmdletsToExport = $(ConvertTo-ManifestList $commands.Cmdlets)
    AliasesToExport = $(ConvertTo-ManifestList $commands.Aliases)
}
"@
        # Written beside the target and moved over it, so another tab never
        # reads half a manifest.
        $folder = [IO.Path]::Combine($Path, $module.Name)
        [void][IO.Directory]::CreateDirectory($folder)
        $staged = [IO.Path]::Combine($folder, [Guid]::NewGuid().ToString('N') + '.tmp')
        [IO.File]::WriteAllText($staged, $text)
        [IO.File]::Move($staged, [IO.Path]::Combine($folder, "$($module.Name).psd1"), $true)
    }
    [IO.File]::WriteAllText($stampFile, $stamp)
    $true
}

Export-ModuleMember -Function Update-BuiltInModule
