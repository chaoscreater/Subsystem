<#
.SYNOPSIS
Updates modules installed with Install-Module to their newest gallery version.
.DESCRIPTION
For each installed module (all of them by default), installs the newest version in the PowerShell Gallery if it is newer than the newest installed one, with the same checks as Install-Module. Older versions are kept; remove them with Uninstall-Module -RequiredVersion.
.PARAMETER Name
Module names; wildcards allowed. Default: every module installed with Install-Module.
.PARAMETER RequiredVersion
Update to exactly this version.
.PARAMETER MaximumVersion
Update to the newest version at or below this one.
.PARAMETER AllowPrerelease
Allow prerelease versions.
.PARAMETER AcceptLicense
Accept the licence of modules that require acceptance.
.PARAMETER Force
Reinstall even when the installed version is already the newest.
.PARAMETER PassThru
Output an object for each module installed.
.EXAMPLE
Update-Module
.EXAMPLE
Update-Module Az.* -WhatIf
.LINK
Install-Module
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Low')]
param(
    [Parameter(Position = 0, ValueFromPipelineByPropertyName)][string[]] $Name = @('*'),
    [string] $RequiredVersion,
    [string] $MaximumVersion,
    [switch] $AllowPrerelease,
    [switch] $AcceptLicense,
    [switch] $Force,
    [switch] $PassThru
)
begin { Import-Module ([IO.Path]::Combine($PSScriptRoot, 'ModuleGallery.psm1')) -Verbose:$false }
process { Update-GalleryModule @PSBoundParameters }
