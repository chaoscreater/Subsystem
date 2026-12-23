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

## Libraries the app already has

A module can bring its own copy of a library the app ships built in.
Az.Accounts 5.5.5, for example, brings `Microsoft.ApplicationInsights` 2.18;
the app has 2.23. PowerShell loads a module's libraries by file path. On a PC,
.NET answers that with its own copy when that is the same or a newer version.
This app serves its libraries from the APK's assembly store, not from files,
and there .NET refuses the module's copy instead ("A different copy of
assembly 'Microsoft.ApplicationInsights' is already loaded"), so the module
does not import.

`Install-Module` therefore checks each library at the module's root and each
one its manifest names (`RootModule`, `NestedModules`, `RequiredAssemblies`).
When the app serves a library of the same name, signed with the same key, in
the same or a newer version, the module's copy moves into the module's
`.app-provided` folder and the install record lists it under
`AppProvidedAssemblies`. PowerShell then finds no file and loads the app's
copy by name: the library a PC would have used. Only libraries served from
the store count, so on a PC nothing moves. If a later app build stops
shipping such a library, reinstall the module with `-Force`.

## .NET facades in console builds

Libraries built for .NET Standard or .NET Framework name .NET facades such as
`mscorlib`, `System.Runtime.Extensions` and `System.Threading.Tasks.Extensions`.
Facades hold no code; they forward types to the assemblies that now contain
them. The minimal payload (`lib/minimal-assembly-order.txt`) leaves them out,
so such a library could load but failed when it reached a missing name
(Az.Accounts did, at sign-in). ConsoleHost builds add every facade the pinned
runtime pack ships: 61 on .NET 11.0.0, about 1 MB of IL in the assembly
store. Profile builds keep the minimal payload.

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
  folder and the libraries they name.
- Not checked: Authenticode or catalog signatures inside packages, and NuGet
  repository signatures. PowerShellGet checks catalogs only on Windows.

## What works, and what does not

Observed on the x86-64 emulator (API 36) with the device probe below, 2026-12-23:

- **Script modules** (`.psm1`, `.ps1`) install, import by name and run.
  Receipt: PSWriteColor 1.0.7.
- **Binary modules** (`.dll`) load from the module folder. Receipt:
  Microsoft.PowerShell.ThreadJob 2.2.0, whose `Start-ThreadJob` cmdlet
  resolves from `files/data/powershell/Modules/.../Microsoft.PowerShell.ThreadJob.dll`.
  The APK does not carry the whole .NET runtime, so a module that calls into
  a runtime library the app leaves out fails at import or first use with an
  error naming it.
- **Az.Accounts loads and signs in.** `Install-Module Az.Accounts -AcceptLicense`
  installs 5.5.5 and uses the app's `Microsoft.ApplicationInsights`.
  `Import-Module Az.Accounts` gives 47 commands; `Get-AzEnvironment` and
  `Get-AzContext` run. A made-up service principal reaches Microsoft Entra ID
  and is refused with `AADSTS90002`, and a made-up access token reaches Azure
  Resource Manager and is refused as invalid: sign-in (MSAL, Azure.Identity)
  and the management API client both run. Not tested: a real account. On a
  phone, sign in with `Connect-AzAccount -UseDeviceAuthentication`, which
  prints a code to enter in a browser on any device.
- **Az remembers a sign-in** across console sessions and app restarts, through
  the app rather than Az: see [Az sign-ins](#az-sign-ins).
- Az asks for licence acceptance: without `-AcceptLicense`, `Install-Module`
  names each licence and installs nothing.
- **New runspaces lack the shipped cmdlets.** Commands that open another
  runspace (`Start-ThreadJob`, `ForEach-Object -Parallel`) get a session
  without the Management, Utility and Security cmdlets: the APK carries no
  module manifests for them, and only the console's own sessions import them
  by assembly (`modules/ConsoleSession.psm1`). `Start-ThreadJob { 6 * 7 }`
  fails with "'Set-Location' is not recognized". This is host work, not
  installer work.
- Not supported: other repositories (`-Repository` accepts only PSGallery),
  `-Scope AllUsers`, `Install-Script`, `Save-Module`, credentials and
  proxies.

## Az sign-ins

Az remembers a sign-in between console sessions and app restarts, as on a PC.
Az's own saving does not work on Android: it goes through Microsoft's token
cache library (MSAL extensions), which supports Windows, macOS and Linux only
and throws `PlatformNotSupportedException` here, so Az falls back to keeping
contexts and tokens in memory. `scripts/commands/Modules/AzContextAutosave.psm1`
saves them instead, in the file format of Az's `Save-AzContext`:

- **Saving.** After each command the console runs the session's
  `$ConsoleAfterCommand` hooks (`modules/ConsoleSession.psm1`). The Az hook
  writes Az's contexts and token cache to `no_backup/Azure/AzureRmContext.json`
  in the app's data folder when they changed, and deletes the file once no
  signed-in context is left (`Disconnect-AzAccount`, `Clear-AzContext`). It
  calls Az's profile API rather than Az commands, so it adds no Az telemetry.
  It runs only in sessions that have used Az.
- **Loading.** The first Az command in a session loads the file with
  `Import-AzContext` before the command runs, from a `PostCommandLookupAction`
  (PowerShell runs it after auto-loading the command's module). The handler is
  a compiled expression tree, so other commands cost one string comparison
  until Az is used, and it removes itself then. A file that cannot be read is
  deleted with a warning.
- **When it is active.** The module loads at the start of each console session
  once Az.Accounts is installed (`scripts/console/ShellFunctions.ps1`), and in
  the session that installs Az.Accounts (`Install-Module`). Android only: on a
  PC, Az saves sign-ins itself.
- **Commands.** `Get-AzContextAutosaveSetting`, `Enable-AzContextAutosave` and
  `Disable-AzContextAutosave` are the app's, with Az's names and parameters:
  Az's own fail on Android, and its `Enable-AzContextAutosave` would make every
  later sign-in in that console fail. Saving is on by default.
  `Disable-AzContextAutosave` stops it and deletes the saved sign-in;
  `-Scope Process` applies to the current console tab only.

What is stored, and how it is protected:

- The file holds sign-in tokens, including refresh tokens, which let Az get new
  access tokens without a new sign-in. It is not encrypted by the app, as on
  Linux, where Az and the Azure CLI keep plaintext token caches too. Protection
  at rest (NIST SP 800-53 SC-28) comes from Android: the app sandbox (other
  apps cannot read it), file mode 0600, and the device's file-based encryption.
- It is in `no_backup`, which Android leaves out of cloud backups and device
  transfers. The manifest allows backup (`allowBackup`), so the app's other
  files are backed up; Az keeps no secrets in them.
- Debuggable builds, which include every build signed with a key other than the
  author's, let a computer with USB debugging access to the unlocked phone read
  the app's files with `adb shell run-as`, this one included.
- Service principal secrets are not saved (Az keeps them in a separate key
  store, which stays in memory here). After a restart a service principal's
  context comes back, but it needs `Connect-AzAccount` again once its access
  token expires.
- Not covered: custom environments added with `Add-AzEnvironment` are kept only
  while a signed-in context is saved with them.

## Testing

- `tools/Test-ModuleGallery.ps1`: on a PC, by bare name through `PATH`, into a
  temporary folder. Offline cases (version ordering, ranges, the archive
  guard) and online ones against the real gallery (search, install, import,
  dependencies, update, the uninstall guard, a tampered digest, `-WhatIf`,
  Az.Resources with Az.Accounts, and Az sign-in saving across three separate
  PowerShell processes with Az in memory-only mode, as on Android).
  `-Offline` skips the network.
- `scripts/probes/modules/Profile.ps1`, run by `tools/Invoke-ModuleProbe.ps1`
  as the profile of a debuggable ConsoleHost build: resolves the commands from
  `PWSH_APP_SCRIPTS`, installs and imports a script module and a binary module
  (`Microsoft.PowerShell.ThreadJob`, checking its cmdlet comes from the module
  folder), reports what `Start-ThreadJob` does, installs Az.Accounts and
  checks that it uses the app's ApplicationInsights, loads its libraries one
  by one (listing any names they need that the app lacks), imports it, runs
  `Get-AzEnvironment` and `Get-AzContext`, makes the two refused sign-in
  attempts above, uninstalls the script module, and signs in a made-up account
  by importing a context and token cache. The runner then waits for the
  console to save the sign-in, restarts the app, and the probe's second stage
  checks that the account and token cache came back, that the file is private
  and in `no_backup`, how long the after-command check takes, and that
  `Enable-`, `Disable-AzContextAutosave` and `Clear-AzContext` behave as
  described above. Reported (INFO) lines describe host limits and do not fail
  the probe. Exceptions from every thread go to
  `module-probe-exceptions.log`, which survives the app dying.
- `.github/workflows/test-modules.yml` runs both: the first on Linux, the
  second on an x86-64 Android emulator.
