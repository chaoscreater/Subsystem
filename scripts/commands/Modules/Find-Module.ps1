<#
.SYNOPSIS
Finds modules in the PowerShell Gallery.
.DESCRIPTION
Looks a module up in https://www.powershellgallery.com and returns its version, description, author, dependencies, download size and the SHA-512 digest Install-Module checks. Names with wildcards (* ?) use the gallery's search and return the latest version of each match.

This is the app's own implementation (ModuleGallery.psm1 beside this script): the APK does not ship PowerShellGet.
.PARAMETER Name
Module name or names; wildcards search the gallery.
.PARAMETER RequiredVersion
Find exactly this version.
.PARAMETER MinimumVersion
Find the newest version at or above this one.
.PARAMETER MaximumVersion
Find the newest version at or below this one.
.PARAMETER AllVersions
Return every published version, newest first.
.PARAMETER AllowPrerelease
Include prerelease versions.
.PARAMETER Repository
PSGallery only. Accepted for compatibility with PowerShellGet.
.EXAMPLE
Find-Module Az.Accounts
.EXAMPLE
Find-Module PSWrite*
.EXAMPLE
Find-Module Az.Resources | Select-Object -ExpandProperty Dependencies
.LINK
Install-Module
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName)][string[]] $Name,
    [string] $RequiredVersion,
    [string] $MinimumVersion,
    [string] $MaximumVersion,
    [switch] $AllVersions,
    [switch] $AllowPrerelease,
    [ValidateSet('PSGallery')][string] $Repository = 'PSGallery'
)
begin { Import-Module ([IO.Path]::Combine($PSScriptRoot, 'ModuleGallery.psm1')) -Verbose:$false }
process { Find-GalleryModule @PSBoundParameters }
