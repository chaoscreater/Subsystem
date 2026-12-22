<#
.SYNOPSIS
Tests the module commands in scripts/commands/Modules by bare name through PATH.
.DESCRIPTION
Puts the Modules bundle first on PATH for this process only, as the app does
with PWSH_APP_SCRIPTS, and installs into a temporary module folder through
PWSH_MODULE_ROOT, so nothing outside that folder changes. Every case runs; the
exit code is the number of failed cases.

Offline cases check version ordering, version ranges, the archive guard and
that a PC never sets aside a module's copy of a runtime library.
Online cases (skipped with -Offline) use the real PowerShell Gallery: search,
install, import, dependency resolution, update, the dependency guard on
uninstall, a tampered digest, -WhatIf, and Az.Accounts with Az.Resources.
#>
[CmdletBinding()]
param([switch] $Offline, [switch] $SkipAz)

$bundle = Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts/commands/Modules'
$env:PATH = $bundle + [IO.Path]::PathSeparator + $env:PATH
$work = Join-Path ([IO.Path]::GetTempPath()) ("module-gallery-test-" + [Guid]::NewGuid().ToString('N'))
$env:PWSH_MODULE_ROOT = Join-Path $work 'Modules'
[void][IO.Directory]::CreateDirectory($work)

$failures = [Collections.Generic.List[string]]::new()
$passes = 0
function Assert-Case([string] $Name, $Actual, $Expected) {
    if ("$Actual" -cne "$Expected") { $failures.Add("$Name expected '$Expected', got '$Actual'") }
    else { $script:passes++ }
}
function Assert-Throws([string] $Name, [scriptblock] $Body, [string] $Like) {
    try { & $Body; $failures.Add("$Name did not fail") }
    catch {
        if ($Like -and $_.Exception.Message -notlike $Like) { $failures.Add("$Name failed with '$($_.Exception.Message)', expected '$Like'") }
        else { $script:passes++ }
    }
}

try {
    foreach ($command in 'Find-Module', 'Install-Module', 'Get-InstalledModule', 'Update-Module', 'Uninstall-Module') {
        $info = Get-Command $command -CommandType ExternalScript -ErrorAction SilentlyContinue | Select-Object -First 1
        Assert-Case "$command resolves as ExternalScript" $info.CommandType 'ExternalScript'
        Assert-Case "$command resolves from Modules" (Split-Path -Parent $info.Source) $bundle
        Assert-Case "$command has a synopsis" ([bool](Get-Help $info.Source).Synopsis.Trim()) $true
    }

    $gallery = Import-Module (Join-Path $bundle 'ModuleGallery.psm1') -PassThru -Force
    # Versions and ranges.
    $cases = @(
        @('1.0', '1.0.0.0', 0), @('1.2.10', '1.2.9', 1), @('1.0.0-alpha', '1.0.0', -1),
        @('1.0.0-alpha.1', '1.0.0-alpha', 1), @('1.0.0-alpha.beta', '1.0.0-alpha.1', 1),
        @('1.0.0-beta.11', '1.0.0-beta.2', 1), @('2.0.0+build5', '2.0.0', 0), @('10.0', '9.9.9.9', 1)
    )
    foreach ($c in $cases) {
        Assert-Case "compare $($c[0]) $($c[1])" (& $gallery { param($a, $b) Compare-GalleryVersion $a $b } $c[0] $c[1]) $c[2]
    }
    $ranges = @(
        @('[5.5.5, )', '5.5.5', $true), @('[5.5.5, )', '5.5.4', $false), @('[3.0.0, 3.0.0]', '3.0.0', $true),
        @('[3.0.0, 3.0.0]', '3.0.1', $false), @('(, )', '0.0.1', $true), @('', '1.0', $true),
        @('1.5', '1.4', $false), @('1.5', '2.0', $true), @('(1.0, 2.0)', '2.0', $false),
        @('(1.0, 2.0)', '1.5', $true), @('[1.0]', '1.0.0', $true), @('(, 2.0]', '2.0', $true)
    )
    foreach ($r in $ranges) {
        Assert-Case "range '$($r[0])' holds $($r[1])" (& $gallery { param($t, $v) Test-VersionInRange $v (ConvertTo-VersionRange $t) } $r[0] $r[1]) $r[2]
    }
    Assert-Throws 'invalid version rejected' { & $gallery { ConvertTo-GalleryVersion '1.x' } } "*not a valid module version*"
    Assert-Throws 'invalid module name rejected' { & $gallery { Find-GalleryPackage -Name '../evil' } } "*not a valid module name*"

    # Archive guard and NuGet packaging files.
    Add-Type -AssemblyName System.IO.Compression
    $zipPath = Join-Path $work 'sample.nupkg'
    $stream = [IO.File]::Create($zipPath)
    $zip = [IO.Compression.ZipArchive]::new($stream, [IO.Compression.ZipArchiveMode]::Create)
    foreach ($entryName in 'Sample.psd1', 'en-US\Sample-help.xml', 'lib%2Bx/a.txt', '[Content_Types].xml', '_rels/.rels', 'package/services/x.psmdcp', 'Sample.nuspec', '.signature.p7s') {
        $w = [IO.StreamWriter]::new($zip.CreateEntry($entryName).Open()); $w.Write('x'); $w.Dispose()
    }
    $zip.Dispose(); $stream.Dispose()
    $out = Join-Path $work 'expanded'
    & $gallery { param($p, $d) Expand-GalleryPackage -Package $p -Destination $d } $zipPath $out
    $names = @(Get-ChildItem -LiteralPath $out -Recurse -File | ForEach-Object { [IO.Path]::GetRelativePath($out, $_.FullName).Replace('\', '/') } | Sort-Object)
    Assert-Case 'packaging files left out, backslashes and escapes decoded' ($names -join ',') 'en-US/Sample-help.xml,lib+x/a.txt,Sample.psd1'

    # Libraries the app already has. On a PC every runtime library is a file,
    # so a module's copy of one stays where it is; a native library is ignored.
    $sampleModule = Join-Path $work 'provided'
    [void][IO.Directory]::CreateDirectory((Join-Path $sampleModule 'lib'))
    Copy-Item -LiteralPath ([Reflection.Assembly]::Load('System.Text.Json').Location) -Destination (Join-Path $sampleModule 'System.Text.Json.dll')
    Copy-Item -LiteralPath ([Reflection.Assembly]::Load('System.Text.Json').Location) -Destination (Join-Path $sampleModule 'lib/System.Text.Json.dll')
    [IO.File]::WriteAllBytes((Join-Path $sampleModule 'native.dll'), [byte[]](1..64))
    Set-Content -LiteralPath (Join-Path $sampleModule 'Sample.psd1') -Value "@{ ModuleVersion = '1.0'; RequiredAssemblies = 'lib\System.Text.Json.dll', 'native.dll'; NestedModules = @(@{ ModuleName = 'lib/System.Text.Json.dll'; ModuleVersion = '1.0' }) }"
    Assert-Case 'manifest list read as data' ((& $gallery { param($m) @(Read-ManifestValue $m 'RequiredAssemblies') } (Join-Path $sampleModule 'Sample.psd1')) -join ',') 'lib\System.Text.Json.dll,native.dll'
    Assert-Case 'manifest version read as data' (& $gallery { param($m) Read-ManifestVersion $m } (Join-Path $sampleModule 'Sample.psd1')) '1.0'
    $aside = @(& $gallery { param($d) Get-AppProvidedAssembly -ModuleFolder $d -Manifest (Join-Path $d 'Sample.psd1') } $sampleModule)
    Assert-Case 'runtime library files stay on a PC' $aside.Count 0

    foreach ($evil in '../evil.txt', 'a/../../evil.txt', '/etc/evil.txt') {
        $evilPath = Join-Path $work 'evil.nupkg'
        Remove-Item -LiteralPath $evilPath -ErrorAction Ignore
        $stream = [IO.File]::Create($evilPath)
        $zip = [IO.Compression.ZipArchive]::new($stream, [IO.Compression.ZipArchiveMode]::Create)
        $w = [IO.StreamWriter]::new($zip.CreateEntry($evil).Open()); $w.Write('x'); $w.Dispose()
        $zip.Dispose(); $stream.Dispose()
        Assert-Throws "entry '$evil' refused" { & $gallery { param($p, $d) Expand-GalleryPackage -Package $p -Destination $d } $evilPath (Join-Path $work 'evil-out') } '*outside the module folder*'
    }
    Assert-Case 'nothing written outside the folder' (Test-Path (Join-Path $work 'evil.txt')) $false

    if (-not $Offline) {
        $root = $env:PWSH_MODULE_ROOT
        $found = Find-Module PSWriteColor
        Assert-Case 'Find-Module name' $found.Name 'PSWriteColor'
        Assert-Case 'Find-Module has a SHA-512 digest' ([Convert]::FromBase64String($found.PackageHash).Length) 64
        Assert-Case 'Find-Module wildcard search' ([bool](Find-Module 'PSWriteCol*' | Where-Object Name -eq 'PSWriteColor')) $true
        Assert-Case 'Find-Module -AllVersions' (@(Find-Module ThreadJob -AllVersions).Count -ge 3) $true
        $missing = Find-Module 'No.Such.Module.Subsystem.Test' -ErrorAction SilentlyContinue -ErrorVariable missingError
        Assert-Case 'Find-Module unknown name reports an error' ([bool]$missingError) $true

        # Tampered digest: nothing kept.
        $bad = & $gallery { param($n) Find-GalleryPackage -Name $n } 'PSWriteColor'
        $bad.PackageHash = [Convert]::ToBase64String([byte[]]::new(64))
        $badPath = Join-Path $work 'bad.nupkg'
        Assert-Throws 'tampered digest refused' { & $gallery { param($p, $f) Save-GalleryPackage -Package $p -Path $f } $bad $badPath } '*SHA-512 does not match*'
        Assert-Case 'tampered download deleted' (Test-Path $badPath) $false

        Install-Module PSWriteColor -WhatIf
        Assert-Case '-WhatIf installs nothing' (Test-Path (Join-Path $root 'PSWriteColor')) $false

        $installed = Install-Module PSWriteColor -PassThru
        Assert-Case 'Install-Module PassThru name' $installed.Name 'PSWriteColor'
        Assert-Case 'Install record digest' ($installed.PackageSha512.Length) 128
        Assert-Case 'Get-InstalledModule finds it' (Get-InstalledModule PSWriteColor).Version $found.Version
        Assert-Case 'installed on PSModulePath' ("$env:PSModulePath".Split([IO.Path]::PathSeparator) -contains $root) $true
        Import-Module PSWriteColor -Force
        Assert-Case 'Import-Module by name' (Get-Command Write-Color -ErrorAction SilentlyContinue).Source 'PSWriteColor'
        Remove-Module PSWriteColor
        $again = Install-Module PSWriteColor -PassThru
        Assert-Case 'second install keeps the existing one' $again.InstalledLocation $installed.InstalledLocation
        Assert-Case 'no staging left behind' (Test-Path (Join-Path $root '.staging')) $false

        # Dependencies, update and the uninstall guard.
        Install-Module ThreadJob -RequiredVersion 2.0.3
        Assert-Case 'exact version installed' (Get-InstalledModule ThreadJob).Version '2.0.3'
        Update-Module ThreadJob
        Assert-Case 'Update-Module adds the newest' ((Get-InstalledModule ThreadJob -AllVersions).Version -join ',') "$((Find-Module ThreadJob).Version),2.0.3"
        Assert-Case 'dependency installed with it' ([bool](Get-InstalledModule Microsoft.PowerShell.ThreadJob -ErrorAction SilentlyContinue)) $true
        Uninstall-Module Microsoft.PowerShell.ThreadJob -ErrorAction SilentlyContinue -ErrorVariable guard
        Assert-Case 'uninstall refused while needed' ([string]$guard -like '*needs Microsoft.PowerShell.ThreadJob*') $true
        Uninstall-Module ThreadJob -AllVersions
        Uninstall-Module Microsoft.PowerShell.ThreadJob
        Assert-Case 'uninstall removes the folders' ((Test-Path (Join-Path $root 'ThreadJob')) -or (Test-Path (Join-Path $root 'Microsoft.PowerShell.ThreadJob'))) $false
        Uninstall-Module PSWriteColor
        Assert-Case 'Get-InstalledModule empty' @(Get-InstalledModule).Count 0

        if (-not $SkipAz) {
            Install-Module Az.Resources -ErrorAction SilentlyContinue -ErrorVariable licence
            Assert-Case 'licence acceptance required' ([string]$licence -like '*-AcceptLicense*') $true
            Assert-Case 'nothing installed without acceptance' @(Get-InstalledModule Az.* -ErrorAction SilentlyContinue).Count 0
            Install-Module Az.Resources -AcceptLicense
            $az = @(Get-InstalledModule Az.*)
            Assert-Case 'Az.Resources brings Az.Accounts' (($az.Name | Sort-Object) -join ',') 'Az.Accounts,Az.Resources'
            $accounts = $az | Where-Object Name -eq 'Az.Accounts'
            Assert-Case 'nothing set aside on a PC' @($accounts.AppProvidedAssemblies).Count 0
            Assert-Case 'Az.Accounts keeps its ApplicationInsights on a PC' (Test-Path (Join-Path $accounts.InstalledLocation 'Microsoft.ApplicationInsights.dll')) $true
            $job = Start-Job { param($p) $env:PSModulePath = $p; Import-Module Az.Accounts -ErrorAction Stop; (Get-Command -Module Az.Accounts).Count } -ArgumentList $env:PSModulePath
            $count = $job | Receive-Job -Wait -AutoRemoveJob -ErrorAction SilentlyContinue
            Assert-Case 'Az.Accounts imports on this PC' ([int]$count -gt 20) $true
        }
    }
}
catch { $failures.Add("Unexpected error: $($_.Exception.Message) at $($_.InvocationInfo.PositionMessage)") }
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction Ignore
}

foreach ($failure in $failures) { Write-Host "FAIL $failure" }
Write-Host ("Module gallery: {0} passed, {1} failure(s)" -f $passes, $failures.Count)
exit $failures.Count
