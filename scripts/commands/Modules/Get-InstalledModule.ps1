<#
.SYNOPSIS
Lists modules installed with Install-Module.
.DESCRIPTION
Returns the modules Install-Module put in your module folder, newest version of each unless you ask for more. Each object includes InstalledLocation and the SHA-512 digest of the package that was installed. Modules that arrived some other way (copied by hand, shipped in the app) are not listed; Get-Module -ListAvailable shows everything PowerShell can load.
.PARAMETER Name
Module names; wildcards allowed. Default: all.
.PARAMETER RequiredVersion
Only this version.
.PARAMETER MinimumVersion
Only versions at or above this one.
.PARAMETER MaximumVersion
Only versions at or below this one.
.PARAMETER AllVersions
Every installed version, not just the newest.
.EXAMPLE
Get-InstalledModule
.EXAMPLE
Get-InstalledModule Az.* -AllVersions
.LINK
Install-Module
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0, ValueFromPipelineByPropertyName)][string[]] $Name = @('*'),
    [string] $RequiredVersion,
    [string] $MinimumVersion,
    [string] $MaximumVersion,
    [switch] $AllVersions
)
begin { Import-Module ([IO.Path]::Combine($PSScriptRoot, 'ModuleGallery.psm1')) -Verbose:$false }
process { Get-InstalledGalleryModule @PSBoundParameters }
