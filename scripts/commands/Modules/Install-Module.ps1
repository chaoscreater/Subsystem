<#
.SYNOPSIS
Installs a module, and the modules it needs, from the PowerShell Gallery.
.DESCRIPTION
Downloads the module from https://www.powershellgallery.com, checks it against the SHA-512 digest and size the gallery publishes, and installs it in your own module folder ($env:XDG_DATA_HOME/powershell/Modules in the app), which is on PSModulePath. Modules it depends on are installed first unless a suitable version is already installed. Nothing is installed if any check fails.

This is the app's own implementation (ModuleGallery.psm1 beside this script): the APK does not ship PowerShellGet. It supports the PowerShell Gallery only, and only the current user's module folder.

Script modules work like anywhere else. Binary modules (.dll) load only if every .NET library they need is in the app; see docs/modules.md.
.PARAMETER Name
Exact module name or names. Use Find-Module to search with wildcards.
.PARAMETER RequiredVersion
Install exactly this version.
.PARAMETER MinimumVersion
Install the newest version at or above this one.
.PARAMETER MaximumVersion
Install the newest version at or below this one.
.PARAMETER AllowPrerelease
Allow prerelease versions.
.PARAMETER Force
Reinstall even if this version is already installed.
.PARAMETER AcceptLicense
Accept the licence of modules that require acceptance.
.PARAMETER SkipDependencyCheck
Install only the named module, not the modules it depends on.
.PARAMETER PassThru
Output an object for each module installed.
.PARAMETER Scope
CurrentUser only. Accepted for compatibility with PowerShellGet.
.PARAMETER Repository
PSGallery only. Accepted for compatibility with PowerShellGet.
.EXAMPLE
Install-Module PSWriteColor
.EXAMPLE
Install-Module Microsoft.PowerShell.ThreadJob -RequiredVersion 2.2.0
.EXAMPLE
Install-Module Az.Resources -WhatIf
Shows Az.Resources and the Az.Accounts version it needs, with the download size, without installing.
.LINK
Find-Module
.LINK
Get-InstalledModule
.LINK
Update-Module
.LINK
Uninstall-Module
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Low')]
param(
    [Parameter(Mandatory, Position = 0, ValueFromPipelineByPropertyName)][string[]] $Name,
    [string] $RequiredVersion,
    [string] $MinimumVersion,
    [string] $MaximumVersion,
    [switch] $AllowPrerelease,
    [switch] $Force,
    [switch] $AcceptLicense,
    [switch] $SkipDependencyCheck,
    [switch] $PassThru,
    [ValidateSet('CurrentUser')][string] $Scope = 'CurrentUser',
    [ValidateSet('PSGallery')][string] $Repository = 'PSGallery'
)
begin { Import-Module ([IO.Path]::Combine($PSScriptRoot, 'ModuleGallery.psm1')) -Verbose:$false }
process { Install-GalleryModule @PSBoundParameters }
