# Installing modules

The console can install PowerShell modules from the
[PowerShell Gallery](https://www.powershellgallery.com) with the familiar
commands:

```powershell
Find-Module PSWrite*                 # search
Install-Module PSWriteColor          # install, with its dependencies
Import-Module PSWriteColor           # or just call one of its commands
Get-InstalledModule                  # what Install-Module installed
Update-Module                        # newest version of everything installed
Uninstall-Module PSWriteColor
```

`Get-Help Install-Module -Full` (and the same for the others) lists every
parameter.

## How it works

The APK ships neither PowerShellGet nor PSResourceGet. These five commands are
the app's own: plain scripts in the `Modules` bundle
(`scripts/commands/Modules`), found on `PATH` like the other shipped commands
(docs/work-optional-scripts.md), sharing `ModuleGallery.psm1`. They use
`System.Net.Http` and `System.IO.Compression` from the shipped runtime and no
other library.

- **Where modules go.** `$env:XDG_DATA_HOME/powershell/Modules`, the user
  module folder PowerShell itself uses on Linux and Android. The host points
  `XDG_DATA_HOME` at the app's private `files/data`, so modules stay private
  to the app and survive app updates; uninstalling the app deletes them.
  `ShellFunctions.ps1` keeps the folder on `PSModulePath` in every console
  session, so `Import-Module Name` and command auto-loading find them.
- **Layout.** `<Name>/<Version>/`, as PowerShellGet lays it out, plus a
  `PSGalleryInstall.json` record (version, source address, SHA-512 of the
  package, dependencies, install time). `Get-InstalledModule`,
  `Update-Module` and `Uninstall-Module` work only with folders that have this
  record; modules copied in by hand are left alone.
- **Dependencies.** A module's gallery dependencies are installed first, each
  in the newest version that satisfies the range, unless a satisfying version
  is already installed. `Uninstall-Module` refuses while another installed
  module still needs the one being removed (`-Force` overrides).

## Integrity

- Only `https://www.powershellgallery.com` is contacted (the gallery
  redirects package downloads to its CDN). Redirects that leave HTTPS are
  refused. TLS uses the platform's normal certificate validation.
- Each package must match the byte length and the SHA-512 digest the gallery
  publishes for it (`PackageHash`). Any mismatch deletes the download and
  installs nothing. The digest protects against a corrupted or altered
  download; it is published by the same service, so it does not protect
  against the gallery itself serving a malicious package.
- Archive entries are extracted only below the module's own folder. Absolute
  paths and `..` stop the install. NuGet's packaging files
  (`[Content_Types].xml`, `_rels/`, `package/`, the `.nuspec`,
  `.signature.p7s`) are not extracted.
- Each package is downloaded and extracted in a staging folder and moved into
  place in one step, so an interrupted install never leaves a partial module
  where PowerShell looks. Feeds, packages and expanded size are bounded
  (64 MB, 1 GB, 4 GB).
- Module manifests are read as data (parsed, never run) to find the version
  folder.
- Not checked: Authenticode or catalog signatures inside packages, and NuGet
  repository signatures. PowerShellGet checks catalogs only on Windows.

## What works, and what does not

- **Script modules** (`.psm1`, `.ps1`) work as on any other PowerShell.
- **Binary modules** (`.dll`) load when every .NET library they use is in
  the app. The APK ships a 98-library payload
  (`lib/minimal-assembly-order.txt`), not the full .NET runtime, so a module
  that calls into a missing library fails at import or at first use with a
  `FileNotFoundException` naming it.
- **Az.** `Install-Module Az.Accounts` and the service modules install. Whether
  they import is recorded by the device probe below; see the latest run of
  the "Test module installer" workflow.
- Not supported: other repositories (`-Repository` accepts only PSGallery),
  `-Scope AllUsers`, `Install-Script`, `Save-Module`, credentials and
  proxies.

## Testing

- `tools/Test-ModuleGallery.ps1`: on a PC, by bare name through `PATH`, into a
  temporary folder. Offline cases (version ordering, ranges, the archive
  guard) and online ones against the real gallery (search, install, import,
  dependencies, update, the uninstall guard, a tampered digest, `-WhatIf`,
  Az.Resources with Az.Accounts). `-Offline` skips the network.
- `scripts/probes/modules/Profile.ps1`, run by `tools/Invoke-ModuleProbe.ps1`
  as the profile of a debuggable ConsoleHost build: resolves the commands from
  `PWSH_APP_SCRIPTS`, installs and imports a script module and a binary module
  (`Microsoft.PowerShell.ThreadJob`, then runs `Start-ThreadJob`), installs
  Az.Accounts and reports whether it imports, then uninstalls.
- `.github/workflows/test-modules.yml` runs both: the first on Linux, the
  second on an x86-64 Android emulator.
