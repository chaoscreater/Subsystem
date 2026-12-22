<#
.SYNOPSIS
Removes a module installed with Install-Module.
.DESCRIPTION
Deletes the module's version folder from your module folder: the newest version by default, one version with -RequiredVersion, or all with -AllVersions. It refuses while another installed module still needs it, unless you use -Force. Only folders Install-Module created are touched.
.PARAMETER Name
Exact module name or names.
.PARAMETER RequiredVersion
Remove only this version.
.PARAMETER AllVersions
Remove every installed version.
.PARAMETER Force
Remove even if another installed module depends on it.
.EXAMPLE
Uninstall-Module PSWriteColor
.EXAMPLE
Uninstall-Module Az.Accounts -AllVersions -WhatIf
.LINK
Get-InstalledModule
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [Parameter(Mandatory, Position = 0, ValueFromPipelineByPropertyName)][string[]] $Name,
    [string] $RequiredVersion,
    [switch] $AllVersions,
    [switch] $Force
)
begin { Import-Module ([IO.Path]::Combine($PSScriptRoot, 'ModuleGallery.psm1')) -Verbose:$false }
process { Uninstall-GalleryModule @PSBoundParameters }
