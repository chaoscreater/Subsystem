# ModuleGallery.psm1: find, install, update and remove PowerShell modules
# from the PowerShell Gallery without PowerShellGet or PSResourceGet, which
# the APK does not ship. Shared by the command scripts beside it
# (Find-Module.ps1, Install-Module.ps1, ...), which the console finds on PATH.
#
# Trust and integrity:
#  - Only https://www.powershellgallery.com is contacted, over TLS with the
#    platform's normal certificate validation. Redirects stay on HTTPS.
#  - Every package is checked against the SHA-512 digest and byte length the
#    gallery publishes for it before anything is extracted. A mismatch deletes
#    the download and installs nothing.
#  - Archive entries are extracted only below the module's own folder; an
#    entry that would land elsewhere (absolute path, '..') stops the install.
#  - Packages are staged and moved into place in one step, so an interrupted
#    install never leaves a half-written module where PowerShell looks.
#  - Modules go to the user's own module folder; nothing outside it changes.
#
# Libraries the app already has:
#  - A module may bring its own copy of a library the app ships built in, such
#    as Az.Accounts with Microsoft.ApplicationInsights. PowerShell loads a
#    module's libraries by file path. On a PC, .NET answers that with its own
#    copy when that is the same or a newer version. This app serves its
#    libraries from the APK's assembly store instead of files, and there .NET
#    refuses the module's copy ("A different copy of assembly ... is already
#    loaded"), so the module does not import.
#  - The installer therefore moves such a copy into the module's
#    '.app-provided' folder and records it. PowerShell then finds no file and
#    loads the app's copy by name: the same library a PC would have used.
#    Only libraries served from the store count, so on a PC nothing moves.
Set-StrictMode -Version Latest

# On Android these come from the APK's assembly store by name; nothing else
# loads them before first use, and PowerShell resolves type names only in
# assemblies already loaded.
foreach ($assembly in 'System.Net.Http', 'System.IO.Compression', 'System.IO.Compression.ZipFile', 'System.Security.Cryptography') {
    [void][Reflection.Assembly]::Load($assembly)
}

$script:GalleryRoot = 'https://www.powershellgallery.com/api/v2'
$script:Repository = 'PSGallery'
$script:RecordName = 'PSGalleryInstall.json'
$script:AsideFolder = '.app-provided'
$script:MaxFeedBytes = 64MB
$script:MaxPackageBytes = 1GB
$script:MaxExpandedBytes = 4GB
$script:Http = $null
$script:Namespaces = $null

# ---------------------------------------------------------------- locations

function Get-ModuleInstallRoot {
    # The user module folder PowerShell already searches: $XDG_DATA_HOME/
    # powershell/Modules on Android and Linux (the app sets XDG_DATA_HOME to
    # its private files/data folder). PWSH_MODULE_ROOT overrides it for tests.
    if ($env:PWSH_MODULE_ROOT) { $root = $env:PWSH_MODULE_ROOT }
    elseif ($IsWindows) {
        $root = [IO.Path]::Combine([Environment]::GetFolderPath('MyDocuments'), 'PowerShell', 'Modules')
    }
    else {
        $data = $env:XDG_DATA_HOME
        if (-not $data) { $data = [IO.Path]::Combine([Environment]::GetFolderPath('UserProfile'), '.local', 'share') }
        $root = [IO.Path]::Combine($data, 'powershell', 'Modules')
    }
    $root = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($root))
    [void][IO.Directory]::CreateDirectory($root)
    Add-ModuleSearchPath $root
    $root
}

function Add-ModuleSearchPath([string] $Root) {
    # Put the folder on PSModulePath for this process, so Import-Module and
    # command auto-loading find what was installed without a restart.
    $separator = [IO.Path]::PathSeparator
    $comparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    $current = [Environment]::GetEnvironmentVariable('PSModulePath')
    $entries = if ($current) { $current.Split($separator, [StringSplitOptions]::RemoveEmptyEntries) } else { @() }
    foreach ($entry in $entries) {
        if ([string]::Equals([IO.Path]::TrimEndingDirectorySeparator($entry), $Root, $comparison)) { return }
    }
    $value = if ($current) { $Root + $separator + $current } else { $Root }
    [Environment]::SetEnvironmentVariable('PSModulePath', $value)
}

function Test-PathInside([string] $Path, [string] $Root) {
    $comparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    $full = [IO.Path]::GetFullPath($Path)
    $base = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($Root)) + [IO.Path]::DirectorySeparatorChar
    $full.StartsWith($base, $comparison)
}

# ----------------------------------------------------------------- versions

function ConvertTo-GalleryVersion([string] $Text) {
    # NuGet/SemVer 2 version: up to four numeric parts, optional prerelease
    # label, optional build metadata (ignored for ordering).
    if ($Text -notmatch '^\s*v?(\d+(?:\.\d+){0,3})(?:-([0-9A-Za-z][0-9A-Za-z.-]*))?(?:\+[0-9A-Za-z.-]+)?\s*$') {
        throw "'$Text' is not a valid module version."
    }
    $numbers = [long[]]@($Matches[1].Split('.') | ForEach-Object { [long]$_ })
    $padded = [long[]]::new(4)
    [Array]::Copy($numbers, $padded, $numbers.Length)
    [pscustomobject]@{
        Text       = $Text.Trim().TrimStart('v')
        Numbers    = $padded
        Release    = $Matches[1]
        Prerelease = if ($Matches[2]) { $Matches[2] } else { '' }
    }
}

function Compare-GalleryVersion($Left, $Right) {
    if ($Left -is [string]) { $Left = ConvertTo-GalleryVersion $Left }
    if ($Right -is [string]) { $Right = ConvertTo-GalleryVersion $Right }
    for ($i = 0; $i -lt 4; $i++) {
        if ($Left.Numbers[$i] -ne $Right.Numbers[$i]) { return [Math]::Sign($Left.Numbers[$i] - $Right.Numbers[$i]) }
    }
    if ($Left.Prerelease -eq $Right.Prerelease) { return 0 }
    if (-not $Left.Prerelease) { return 1 }
    if (-not $Right.Prerelease) { return -1 }
    $a = $Left.Prerelease.Split('.'); $b = $Right.Prerelease.Split('.')
    for ($i = 0; $i -lt [Math]::Min($a.Length, $b.Length); $i++) {
        $an = $a[$i] -match '^\d+$'; $bn = $b[$i] -match '^\d+$'
        if ($an -and $bn) {
            $d = [Math]::Sign([decimal]$a[$i] - [decimal]$b[$i])
            if ($d) { return $d }
            continue
        }
        if ($an) { return -1 }
        if ($bn) { return 1 }
        $d = [Math]::Sign([string]::CompareOrdinal($a[$i].ToUpperInvariant(), $b[$i].ToUpperInvariant()))
        if ($d) { return $d }
    }
    [Math]::Sign($a.Length - $b.Length)
}

function ConvertTo-VersionRange([string] $Text) {
    # NuGet range notation as the gallery reports dependencies:
    # '' (any), '1.0' (>= 1.0), '[1.0]' (exactly), '[1.0, )', '(, 2.0]', ...
    $range = [pscustomobject]@{ Min = $null; MinInclusive = $true; Max = $null; MaxInclusive = $true; Text = $Text }
    $t = "$Text".Trim()
    if (-not $t) { return $range }
    if ($t -notmatch '^[\[(]') { $range.Min = ConvertTo-GalleryVersion $t; return $range }
    if ($t -notmatch '^([\[(])\s*([^,\])]*?)\s*(?:,\s*([^\])]*?)\s*)?([\])])$') { throw "'$Text' is not a valid version range." }
    $open = $Matches[1]; $low = $Matches[2]; $high = $Matches[3]; $close = $Matches[4]
    $hasComma = $t.Contains(',')
    $range.MinInclusive = $open -eq '['
    $range.MaxInclusive = $close -eq ']'
    if ($low) { $range.Min = ConvertTo-GalleryVersion $low }
    if ($hasComma) { if ($high) { $range.Max = ConvertTo-GalleryVersion $high } }
    else { $range.Max = $range.Min }
    $range
}

function New-VersionRange([string] $RequiredVersion, [string] $MinimumVersion, [string] $MaximumVersion) {
    if ($RequiredVersion) { return ConvertTo-VersionRange "[$RequiredVersion]" }
    $range = ConvertTo-VersionRange ''
    if ($MinimumVersion) { $range.Min = ConvertTo-GalleryVersion $MinimumVersion }
    if ($MaximumVersion) { $range.Max = ConvertTo-GalleryVersion $MaximumVersion }
    $range
}

function Test-VersionInRange($Version, $Range) {
    if ($Version -is [string]) { $Version = ConvertTo-GalleryVersion $Version }
    if ($Range.Min) {
        $c = Compare-GalleryVersion $Version $Range.Min
        if ($c -lt 0 -or ($c -eq 0 -and -not $Range.MinInclusive)) { return $false }
    }
    if ($Range.Max) {
        $c = Compare-GalleryVersion $Version $Range.Max
        if ($c -gt 0 -or ($c -eq 0 -and -not $Range.MaxInclusive)) { return $false }
    }
    $true
}

function Test-ExactRange($Range) {
    $Range.Min -and $Range.Max -and $Range.MinInclusive -and $Range.MaxInclusive -and
        (Compare-GalleryVersion $Range.Min $Range.Max) -eq 0
}

# -------------------------------------------------------------------- HTTP

function Get-GalleryClient {
    if (-not $script:Http) {
        $handler = [Net.Http.HttpClientHandler]::new()
        $handler.AllowAutoRedirect = $false   # followed by hand, HTTPS only
        $handler.AutomaticDecompression = [Net.DecompressionMethods]::GZip -bor [Net.DecompressionMethods]::Deflate
        $client = [Net.Http.HttpClient]::new($handler)
        $client.Timeout = [Threading.Timeout]::InfiniteTimeSpan   # bounded per request below
        $client.DefaultRequestHeaders.UserAgent.ParseAdd('Subsystem-ModuleGallery/1.0')
        $script:Http = $client
    }
    $script:Http
}

function Invoke-GalleryRequest([string] $Uri, [int] $TimeoutSeconds = 120, [switch] $AllowNotFound) {
    # Returns an HttpResponseMessage with the body unread, after following up
    # to five redirects that stay on HTTPS. The caller disposes it.
    $client = Get-GalleryClient
    $target = [Uri]$Uri
    for ($hop = 0; $hop -le 5; $hop++) {
        if ($target.Scheme -ne 'https') { throw "Refusing a non-HTTPS address: $target" }
        $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, $target)
        $cts = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds($TimeoutSeconds))
        try {
            $response = $client.SendAsync($request, [Net.Http.HttpCompletionOption]::ResponseHeadersRead, $cts.Token).GetAwaiter().GetResult()
        }
        catch {
            $inner = $_.Exception.GetBaseException()
            if ($inner -is [OperationCanceledException]) { throw "The PowerShell Gallery did not answer within $TimeoutSeconds seconds ($target)." }
            throw "Could not reach the PowerShell Gallery ($target): $($inner.Message)"
        }
        finally { $cts.Dispose(); $request.Dispose() }
        $code = [int]$response.StatusCode
        if ($code -ge 300 -and $code -lt 400 -and $response.Headers.Location) {
            $next = $response.Headers.Location
            if (-not $next.IsAbsoluteUri) { $next = [Uri]::new($target, $next) }
            $response.Dispose()
            $target = $next
            continue
        }
        if ($code -eq 404 -and $AllowNotFound) { $response.Dispose(); return $null }
        if (-not $response.IsSuccessStatusCode) {
            $reason = $response.ReasonPhrase
            $response.Dispose()
            throw "The PowerShell Gallery answered $code $reason for $target"
        }
        return $response
    }
    throw "Too many redirects for $Uri"
}

function Read-GalleryText([string] $Uri, [switch] $AllowNotFound) {
    $response = Invoke-GalleryRequest $Uri -AllowNotFound:$AllowNotFound
    if (-not $response) { return $null }
    try {
        $length = $response.Content.Headers.ContentLength
        if ($length -and $length -gt $script:MaxFeedBytes) { throw "Gallery response too large ($length bytes): $Uri" }
        $stream = $response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
        $buffer = [IO.MemoryStream]::new()
        try {
            $chunk = [byte[]]::new(81920)
            while (($read = $stream.Read($chunk, 0, $chunk.Length)) -gt 0) {
                $buffer.Write($chunk, 0, $read)
                if ($buffer.Length -gt $script:MaxFeedBytes) { throw "Gallery response too large: $Uri" }
            }
            [Text.Encoding]::UTF8.GetString($buffer.GetBuffer(), 0, [int]$buffer.Length)
        }
        finally { $buffer.Dispose(); $stream.Dispose() }
    }
    finally { $response.Dispose() }
}

# -------------------------------------------------------------------- feed

function Get-FeedNamespaces([xml] $Document) {
    $ns = [Xml.XmlNamespaceManager]::new($Document.NameTable)
    $ns.AddNamespace('a', 'http://www.w3.org/2005/Atom')
    $ns.AddNamespace('d', 'http://schemas.microsoft.com/ado/2007/08/dataservices')
    $ns.AddNamespace('m', 'http://schemas.microsoft.com/ado/2007/08/dataservices/metadata')
    # The manager is enumerable; the comma keeps PowerShell from unrolling it.
    , $ns
}

function ConvertFrom-FeedEntry([Xml.XmlNode] $Entry, [Xml.XmlNamespaceManager] $Ns) {
    $p = $Entry.SelectSingleNode('m:properties', $Ns)
    if (-not $p) { return }
    $get = { param($name) $n = $p.SelectSingleNode("d:$name", $Ns); if ($n) { $n.InnerText } else { '' } }
    $name = & $get 'Id'
    if (-not $name) { $t = $Entry.SelectSingleNode('a:title', $Ns); if ($t) { $name = $t.InnerText } }
    $content = $Entry.SelectSingleNode('a:content', $Ns)
    $published = [datetime]::MinValue
    [void][datetime]::TryParse((& $get 'Published'), [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$published)
    $size = [long]0
    [void][long]::TryParse((& $get 'PackageSize'), [ref]$size)
    $tags = (& $get 'Tags').Split(' ', [StringSplitOptions]::RemoveEmptyEntries)
    $itemType = & $get 'ItemType'
    if (-not $itemType) { $itemType = if ($tags -contains 'PSScript') { 'Script' } else { 'Module' } }
    $dependencies = foreach ($part in (& $get 'Dependencies').Split('|', [StringSplitOptions]::RemoveEmptyEntries)) {
        $fields = $part.Split(':')
        if ($fields[0]) { [pscustomobject]@{ Name = $fields[0]; Range = if ($fields.Length -gt 1) { $fields[1] } else { '' } } }
    }
    $version = & $get 'Version'
    $object = [pscustomobject]@{
        PSTypeName           = 'Subsystem.GalleryModule'
        Version              = $version
        Name                 = $name
        Repository           = $script:Repository
        Description          = & $get 'Description'
        Author               = & $get 'Authors'
        CompanyName          = & $get 'CompanyName'
        PublishedDate        = $published
        IsPrerelease         = (& $get 'IsPrerelease') -eq 'true'
        IsListed             = $published.Year -gt 1900
        ItemType             = $itemType
        Dependencies         = @($dependencies)
        Tags                 = $tags
        ProjectUri           = & $get 'ProjectUrl'
        LicenseAcceptance    = (& $get 'RequireLicenseAcceptance') -eq 'true'
        LicenseUri           = & $get 'LicenseUrl'
        PackageSize          = $size
        PackageHash          = & $get 'PackageHash'
        PackageHashAlgorithm = & $get 'PackageHashAlgorithm'
        PackageUri           = if ($content -and $content.Attributes['src']) { $content.Attributes['src'].Value } else { "$script:GalleryRoot/package/$name/$version" }
        ParsedVersion        = ConvertTo-GalleryVersion $version
    }
    Set-DefaultDisplay $object 'Version', 'Name', 'Repository', 'Description'
}

function Set-DefaultDisplay($Object, [string[]] $Properties) {
    $set = [Management.Automation.PSPropertySet]::new('DefaultDisplayPropertySet', $Properties)
    $Object | Add-Member -MemberType MemberSet -Name PSStandardMembers -Value ([Management.Automation.PSMemberInfo[]]@($set)) -Force
    $Object
}

function Read-GalleryFeed([string] $Uri, [string] $Name, [switch] $AllowNotFound, [int] $MaxPages = 50) {
    # Reads every page of an OData feed (or a single entry) and returns the
    # entries. With -Name, only entries for exactly that package are kept:
    # the gallery can return related packages alongside the one asked for.
    $page = 0
    while ($Uri -and $page -lt $MaxPages) {
        $page++
        $text = Read-GalleryText $Uri -AllowNotFound:$AllowNotFound
        if ($null -eq $text) { return }
        $settings = [Xml.XmlReaderSettings]::new()
        $settings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
        $settings.XmlResolver = $null
        $reader = [Xml.XmlReader]::Create([IO.StringReader]::new($text), $settings)
        $doc = [xml]::new()
        try { $doc.Load($reader) } finally { $reader.Dispose() }
        $ns = Get-FeedNamespaces $doc
        # XML nodes are enumerable too; collect them explicitly.
        $entries = [Collections.Generic.List[Xml.XmlNode]]::new()
        if ($doc.DocumentElement.LocalName -eq 'entry') { $entries.Add($doc.DocumentElement) }
        else { foreach ($node in $doc.DocumentElement.SelectNodes('a:entry', $ns)) { $entries.Add($node) } }
        foreach ($entry in $entries) {
            $item = ConvertFrom-FeedEntry $entry $ns
            if ($item -and (-not $Name -or [string]::Equals($item.Name, $Name, [StringComparison]::OrdinalIgnoreCase))) { $item }
        }
        $next = $doc.DocumentElement.SelectSingleNode("a:link[@rel='next']", $ns)
        $Uri = if ($next) { $next.Attributes['href'].Value } else { $null }
    }
}

function Get-QuotedOData([string] $Value) { "'" + $Value.Replace("'", "''") + "'" }

function Find-GalleryPackage {
    # Resolves one package name and version range to gallery entries, newest
    # first. Exact versions are looked up directly; open ranges try the
    # latest version before reading the full version list.
    param(
        [Parameter(Mandatory)][string] $Name,
        $Range = (ConvertTo-VersionRange ''),
        [switch] $AllowPrerelease,
        [switch] $AllVersions
    )
    if ($Name -notmatch '^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$') { throw "'$Name' is not a valid module name." }
    $id = [Uri]::EscapeDataString((Get-QuotedOData $Name))
    if (-not $AllVersions -and (Test-ExactRange $Range)) {
        # The gallery keys versions as published; '2.0' may be stored as '2.0.0'.
        $wanted = $Range.Min
        $candidates = [Collections.Generic.List[string]]::new()
        $candidates.Add($wanted.Text)
        if ($wanted.Release.Split('.').Length -lt 3) {
            $padded = ($wanted.Numbers[0..2] -join '.') + $(if ($wanted.Prerelease) { "-$($wanted.Prerelease)" } else { '' })
            if ($padded -ne $wanted.Text) { $candidates.Add($padded) }
        }
        foreach ($text in $candidates) {
            $version = [Uri]::EscapeDataString((Get-QuotedOData $text))
            $found = @(Read-GalleryFeed "$script:GalleryRoot/Packages(Id=$id,Version=$version)" -Name $Name -AllowNotFound)
            if ($found) { return $found[0] }
        }
    }
    if (-not $AllVersions) {
        $filter = if ($AllowPrerelease) { 'IsAbsoluteLatestVersion' } else { 'IsLatestVersion' }
        $latest = @(Read-GalleryFeed "$script:GalleryRoot/FindPackagesById()?id=$id&`$filter=$filter" -Name $Name |
            Where-Object { Test-VersionInRange $_.ParsedVersion $Range })
        if ($latest) { return $latest[0] }
    }
    $all = @(Read-GalleryFeed "$script:GalleryRoot/FindPackagesById()?id=$id" -Name $Name)
    $preAllowed = $AllowPrerelease -or ($Range.Min -and $Range.Min.Prerelease)
    $matching = @($all | Where-Object {
            (Test-VersionInRange $_.ParsedVersion $Range) -and ($preAllowed -or -not $_.IsPrerelease) -and
            ($_.IsListed -or (Test-ExactRange $Range))
        })
    $sorted = [Collections.Generic.List[object]]::new()
    foreach ($m in $matching) { $sorted.Add($m) }
    $sorted.Sort([Comparison[object]] { param($x, $y) Compare-GalleryVersion $y.ParsedVersion $x.ParsedVersion })
    if ($AllVersions) { return $sorted.ToArray() }
    if ($sorted.Count) { return $sorted[0] }
}

function Search-GalleryPackage([string] $Pattern, [switch] $AllowPrerelease) {
    # Wildcard names: the gallery's search, then an exact wildcard match.
    $term = [Uri]::EscapeDataString((Get-QuotedOData ($Pattern -replace '[*?]', ' ').Trim()))
    $filter = if ($AllowPrerelease) { 'IsAbsoluteLatestVersion' } else { 'IsLatestVersion' }
    $pre = if ($AllowPrerelease) { 'true' } else { 'false' }
    $wildcard = [Management.Automation.WildcardPattern]::new($Pattern, [Management.Automation.WildcardOptions]::IgnoreCase)
    Read-GalleryFeed "$script:GalleryRoot/Search()?`$filter=$filter&searchTerm=$term&targetFramework=''&includePrerelease=$pre&`$top=100" -MaxPages 5 |
        Where-Object { $wildcard.IsMatch($_.Name) -and $_.ItemType -eq 'Module' }
}

# --------------------------------------------------------------- installed

function Get-InstalledRecord {
    param([string] $Name = '*', [string] $Root = (Get-ModuleInstallRoot))
    $wildcard = [Management.Automation.WildcardPattern]::new($Name, [Management.Automation.WildcardOptions]::IgnoreCase)
    foreach ($moduleDir in [IO.DirectoryInfo]::new($Root).EnumerateDirectories()) {
        if ($moduleDir.Name.StartsWith('.') -or -not $wildcard.IsMatch($moduleDir.Name)) { continue }
        foreach ($versionDir in $moduleDir.EnumerateDirectories()) {
            $recordPath = [IO.Path]::Combine($versionDir.FullName, $script:RecordName)
            if (-not [IO.File]::Exists($recordPath)) { continue }
            try { $record = [IO.File]::ReadAllText($recordPath) | ConvertFrom-Json }
            catch { Write-Warning "Skipping $($versionDir.FullName): unreadable install record."; continue }
            $object = [pscustomobject]@{
                PSTypeName      = 'Subsystem.InstalledModule'
                Version         = [string]$record.Version
                Name            = [string]$record.Name
                Repository      = [string]$record.Repository
                Description     = [string]$record.Description
                Author          = [string]$record.Author
                InstalledDate   = [datetime]$record.InstalledDate
                InstalledLocation = $versionDir.FullName
                Dependencies    = @($record.Dependencies)
                PackageSha512   = [string]$record.PackageSha512
                AppProvidedAssemblies = @(if ($record.PSObject.Properties['AppProvidedAssemblies']) { $record.AppProvidedAssemblies })
                ParsedVersion   = ConvertTo-GalleryVersion ([string]$record.Version)
            }
            Set-DefaultDisplay $object 'Version', 'Name', 'Repository', 'Description'
        }
    }
}

function Sort-ByVersionDescending($Items) {
    $list = [Collections.Generic.List[object]]::new()
    foreach ($i in $Items) { $list.Add($i) }
    $list.Sort([Comparison[object]] { param($x, $y) Compare-GalleryVersion $y.ParsedVersion $x.ParsedVersion })
    $list.ToArray()
}

# ------------------------------------------------------------------ install

function Get-FolderVersion($Package) {
    # PowerShell expects the folder to be the module's numeric version; a
    # prerelease label lives in the manifest, as PowerShellGet does it.
    $Package.ParsedVersion.Release
}

function Save-GalleryPackage {
    # Downloads one package to a file, hashing as it streams. Throws, and
    # deletes the file, unless length and SHA-512 match the gallery's record.
    param([Parameter(Mandatory)] $Package, [Parameter(Mandatory)][string] $Path)
    if ($Package.PackageHashAlgorithm -ne 'SHA512' -or -not $Package.PackageHash) {
        throw "$($Package.Name) $($Package.Version): the gallery published no SHA-512 digest, so it cannot be verified."
    }
    $expected = [Convert]::FromBase64String($Package.PackageHash)
    if ($expected.Length -ne 64) { throw "$($Package.Name) $($Package.Version): the published digest is not SHA-512." }
    $limit = if ($Package.PackageSize -gt 0) { $Package.PackageSize } else { $script:MaxPackageBytes }
    if ($limit -gt $script:MaxPackageBytes) { throw "$($Package.Name) $($Package.Version) is larger than $($script:MaxPackageBytes / 1MB) MB." }
    $response = Invoke-GalleryRequest $Package.PackageUri -TimeoutSeconds 1800
    $hash = [Security.Cryptography.IncrementalHash]::CreateHash([Security.Cryptography.HashAlgorithmName]::SHA512)
    $ok = $false
    try {
        $source = $response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
        $target = [IO.FileStream]::new($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            $chunk = [byte[]]::new(262144)
            $total = [long]0
            while (($read = $source.Read($chunk, 0, $chunk.Length)) -gt 0) {
                $total += $read
                if ($total -gt $limit) { throw "$($Package.Name) $($Package.Version): download is larger than the gallery's recorded size." }
                $hash.AppendData($chunk, 0, $read)
                $target.Write($chunk, 0, $read)
            }
        }
        finally { $target.Dispose(); $source.Dispose() }
        if ($Package.PackageSize -gt 0 -and $total -ne $Package.PackageSize) {
            throw "$($Package.Name) $($Package.Version): downloaded $total bytes, the gallery records $($Package.PackageSize)."
        }
        $actual = $hash.GetHashAndReset()
        # CryptographicOperations.FixedTimeEquals takes spans, which PowerShell
        # cannot pass; compare every byte instead of stopping at the first.
        $difference = 0
        for ($i = 0; $i -lt 64; $i++) { $difference = $difference -bor ($actual[$i] -bxor $expected[$i]) }
        if ($actual.Length -ne 64 -or $difference -ne 0) {
            throw "$($Package.Name) $($Package.Version): SHA-512 does not match the gallery's digest. Nothing was installed."
        }
        $ok = $true
        [Convert]::ToHexString($actual)
    }
    finally {
        $hash.Dispose(); $response.Dispose()
        if (-not $ok -and [IO.File]::Exists($Path)) { [IO.File]::Delete($Path) }
    }
}

function Expand-GalleryPackage {
    # Extracts a verified .nupkg into an empty folder, leaving out NuGet's own
    # packaging files. Every entry must resolve inside the folder.
    param([Parameter(Mandatory)][string] $Package, [Parameter(Mandatory)][string] $Destination)
    [void][IO.Directory]::CreateDirectory($Destination)
    $archive = [IO.Compression.ZipFile]::OpenRead($Package)
    try {
        $total = [long]0
        foreach ($entry in $archive.Entries) {
            $name = [Uri]::UnescapeDataString($entry.FullName.Replace('\', '/'))
            if ($name.EndsWith('/')) { continue }
            $first = $name.Split('/')[0]
            if ($name -ceq '[Content_Types].xml' -or $first -ceq '_rels' -or $first -ceq 'package' -or
                ($name -notmatch '/' -and ($name -like '*.nuspec' -or $name -eq '.signature.p7s'))) { continue }
            $segments = $name.Split('/')
            if ([IO.Path]::IsPathRooted($name) -or $name.Contains(':') -or $name.Contains([char]0) -or
                ($segments | Where-Object { $_ -eq '' -or $_ -eq '.' -or $_ -eq '..' })) {
                throw "Package entry '$($entry.FullName)' points outside the module folder. Nothing was installed."
            }
            $path = [IO.Path]::GetFullPath([IO.Path]::Combine($Destination, [IO.Path]::Combine($segments)))
            if (-not (Test-PathInside $path $Destination)) {
                throw "Package entry '$($entry.FullName)' points outside the module folder. Nothing was installed."
            }
            $total += $entry.Length
            if ($total -gt $script:MaxExpandedBytes) { throw 'Package expands to more than 4 GB. Nothing was installed.' }
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $path, $false)
        }
    }
    finally { $archive.Dispose() }
}

function Read-ManifestValue([string] $Path, [string] $Key) {
    # One top-level manifest value, read as data: the file is parsed, never run,
    # and a value that is not a constant reads as nothing.
    $tokens = $null; $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    if ($errors) { return $null }
    $table = $ast.Find({ param($n) $n -is [Management.Automation.Language.HashtableAst] }, $false)
    if (-not $table) { return $null }
    foreach ($pair in $table.KeyValuePairs) {
        if ($pair.Item1 -is [Management.Automation.Language.StringConstantExpressionAst] -and $pair.Item1.Value -eq $Key) {
            try { return $pair.Item2.SafeGetValue() } catch { return $null }
        }
    }
    $null
}

function Read-ManifestVersion([string] $Path) { [string](Read-ManifestValue $Path 'ModuleVersion') }

function Get-PublicKeyTokenText([Reflection.AssemblyName] $Name) {
    $token = $Name.GetPublicKeyToken()
    if ($token) { [BitConverter]::ToString($token) } else { '' }
}

function Get-AppProvidedAssembly {
    # The module libraries PowerShell would load by path (those at the module's
    # root and those its manifest names) that the app already serves from its
    # assembly store, signed by the same key, in the same or a newer version.
    # A library counts only when the copy the runtime hands back by name is not
    # a file on disk, which is never the case on a PC.
    param([Parameter(Mandatory)][string] $ModuleFolder, [string] $Manifest)
    $candidates = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($file in [IO.Directory]::GetFiles($ModuleFolder, '*.dll')) { [void]$candidates.Add([IO.Path]::GetFullPath($file)) }
    if ($Manifest -and [IO.File]::Exists($Manifest)) {
        foreach ($key in 'RootModule', 'ModuleToProcess', 'RequiredAssemblies', 'NestedModules') {
            foreach ($entry in @(Read-ManifestValue $Manifest $key)) {
                $name = if ($entry -is [Collections.IDictionary]) { $entry['ModuleName'] } else { $entry }
                if ($name -isnot [string] -or -not $name.EndsWith('.dll', [StringComparison]::OrdinalIgnoreCase)) { continue }
                $path = [IO.Path]::GetFullPath([IO.Path]::Combine($ModuleFolder, $name.Replace('\', '/')))
                if ((Test-PathInside $path $ModuleFolder) -and [IO.File]::Exists($path)) { [void]$candidates.Add($path) }
            }
        }
    }
    foreach ($path in $candidates) {
        # A native library, or anything else that is not .NET, has no assembly name.
        try { $wanted = [Reflection.AssemblyName]::GetAssemblyName($path) } catch { continue }
        if ($null -eq $wanted.Version) { continue }
        try { $present = [Reflection.Assembly]::Load([Reflection.AssemblyName]::new($wanted.Name)) } catch { continue }
        if ($present.IsDynamic) { continue }
        $location = $present.Location
        if ([IO.Path]::IsPathRooted($location) -and [IO.File]::Exists($location)) { continue }
        $have = $present.GetName()
        if ($have.Version -lt $wanted.Version) { continue }
        if ((Get-PublicKeyTokenText $have) -ne (Get-PublicKeyTokenText $wanted)) { continue }
        [pscustomobject]@{
            File          = [IO.Path]::GetRelativePath($ModuleFolder, $path).Replace('\', '/')
            Name          = $wanted.Name
            ModuleVersion = [string]$wanted.Version
            AppVersion    = [string]$have.Version
        }
    }
}

function Install-OneGalleryPackage {
    param([Parameter(Mandatory)] $Package, [Parameter(Mandatory)][string] $Root, [switch] $Force)
    $moduleDir = [IO.Path]::Combine($Root, $Package.Name)
    $folder = Get-FolderVersion $Package
    $destination = [IO.Path]::Combine($moduleDir, $folder)
    if (-not (Test-PathInside $destination $Root)) { throw "Refusing to install '$($Package.Name)' outside $Root." }
    $staging = [IO.Path]::Combine($Root, '.staging', [Guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($staging)
    try {
        $nupkg = [IO.Path]::Combine($staging, 'package.nupkg')
        $expanded = [IO.Path]::Combine($staging, 'module')
        Write-Host "Downloading $($Package.Name) $($Package.Version) ($([Math]::Round($Package.PackageSize / 1KB)) KB)..."
        $sha512 = Save-GalleryPackage -Package $Package -Path $nupkg
        Expand-GalleryPackage -Package $nupkg -Destination $expanded
        [IO.File]::Delete($nupkg)
        $manifest = [IO.Path]::Combine($expanded, "$($Package.Name).psd1")
        $hasModule = [IO.File]::Exists($manifest) -or
            [IO.File]::Exists([IO.Path]::Combine($expanded, "$($Package.Name).psm1")) -or
            [IO.File]::Exists([IO.Path]::Combine($expanded, "$($Package.Name).dll"))
        if (-not $hasModule) { throw "$($Package.Name) $($Package.Version) contains no $($Package.Name).psd1, .psm1 or .dll at its root." }
        if ([IO.File]::Exists($manifest)) {
            $manifestVersion = Read-ManifestVersion $manifest
            if ($manifestVersion -and $manifestVersion -match '^\d+(\.\d+){1,3}$' -and $manifestVersion -ne $folder) {
                $folder = $manifestVersion
                $destination = [IO.Path]::Combine($moduleDir, $folder)
            }
        }
        # Libraries the app already has, moved aside so PowerShell loads the
        # app's copy (see the note at the top of this file).
        $provided = @(Get-AppProvidedAssembly -ModuleFolder $expanded -Manifest $manifest)
        foreach ($item in $provided) {
            $target = [IO.Path]::Combine($expanded, $script:AsideFolder, $item.File)
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
            [IO.File]::Move([IO.Path]::Combine($expanded, $item.File), $target)
            Write-Host "  Using the app's built-in $($item.Name) $($item.AppVersion) instead of the module's copy ($($item.ModuleVersion))."
        }
        $record = [ordered]@{
            Name          = $Package.Name
            Version       = $Package.Version
            Repository    = $script:Repository
            Description   = $Package.Description
            Author        = $Package.Author
            InstalledDate = [DateTime]::UtcNow.ToString('o')
            Source        = $Package.PackageUri
            PackageSha512 = $sha512
            Dependencies  = @($Package.Dependencies | ForEach-Object { [ordered]@{ Name = $_.Name; Range = $_.Range } })
            AppProvidedAssemblies = @($provided | ForEach-Object { [ordered]@{ File = $_.File; Name = $_.Name; ModuleVersion = $_.ModuleVersion; AppVersion = $_.AppVersion } })
        }
        [IO.File]::WriteAllText([IO.Path]::Combine($expanded, $script:RecordName), ($record | ConvertTo-Json -Depth 4))
        [void][IO.Directory]::CreateDirectory($moduleDir)
        if ([IO.Directory]::Exists($destination)) {
            if (-not $Force) { throw "$($Package.Name) $folder is already installed at $destination. Use -Force to replace it." }
            $old = [IO.Path]::Combine($staging, 'replaced')
            [IO.Directory]::Move($destination, $old)
        }
        [IO.Directory]::Move($expanded, $destination)
        Write-Host "Installed $($Package.Name) $($Package.Version) to $destination"
        Get-InstalledRecord -Name $Package.Name -Root $Root | Where-Object { $_.InstalledLocation -eq $destination }
    }
    finally {
        if ([IO.Directory]::Exists($staging)) { [IO.Directory]::Delete($staging, $true) }
        $parent = [IO.Path]::Combine($Root, '.staging')
        if ([IO.Directory]::Exists($parent) -and [IO.Directory]::GetFileSystemEntries($parent).Length -eq 0) {
            [IO.Directory]::Delete($parent)
        }
    }
}

function Resolve-InstallPlan {
    # Depth-first: dependencies come before the modules that need them. A
    # dependency already installed in a satisfying version is left alone.
    param($Package, [string] $Root, [switch] $AllowPrerelease, [switch] $SkipDependencyCheck,
          [Collections.Generic.Dictionary[string, object]] $Planned, [Collections.Generic.HashSet[string]] $Visiting)
    $key = $Package.Name.ToLowerInvariant()
    if ($Planned.ContainsKey($key) -or -not $Visiting.Add($key)) { return }
    if (-not $SkipDependencyCheck) {
        foreach ($dependency in $Package.Dependencies) {
            $range = ConvertTo-VersionRange $dependency.Range
            $depKey = $dependency.Name.ToLowerInvariant()
            if ($Planned.ContainsKey($depKey) -and (Test-VersionInRange $Planned[$depKey].ParsedVersion $range)) { continue }
            $installed = @(Get-InstalledRecord -Name ([Management.Automation.WildcardPattern]::Escape($dependency.Name)) -Root $Root |
                Where-Object { Test-VersionInRange $_.ParsedVersion $range })
            if ($installed) { continue }
            $resolved = Find-GalleryPackage -Name $dependency.Name -Range $range -AllowPrerelease:$AllowPrerelease
            if (-not $resolved) { throw "$($Package.Name) needs $($dependency.Name) $($dependency.Range), which the PowerShell Gallery does not have." }
            Resolve-InstallPlan $resolved $Root -AllowPrerelease:$AllowPrerelease -Planned $Planned -Visiting $Visiting
        }
    }
    $Planned[$key] = $Package
}

# ------------------------------------------------------------ the commands

function Find-GalleryModule {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName)][string[]] $Name,
        [string] $RequiredVersion, [string] $MinimumVersion, [string] $MaximumVersion,
        [switch] $AllVersions, [switch] $AllowPrerelease,
        [ValidateSet('PSGallery')][string] $Repository = 'PSGallery'
    )
    process {
        $range = New-VersionRange $RequiredVersion $MinimumVersion $MaximumVersion
        foreach ($n in $Name) {
            if ([Management.Automation.WildcardPattern]::ContainsWildcardCharacters($n)) {
                Search-GalleryPackage $n -AllowPrerelease:$AllowPrerelease
                continue
            }
            $found = @(Find-GalleryPackage -Name $n -Range $range -AllowPrerelease:$AllowPrerelease -AllVersions:$AllVersions)
            if (-not $found) {
                Write-Error -Message "No module named '$n' matching the requested version was found in the PowerShell Gallery." -Category ObjectNotFound -TargetObject $n
                continue
            }
            foreach ($f in $found) {
                if ($f.ItemType -ne 'Module') { Write-Warning "$($f.Name) is a PowerShell script package, not a module." }
                $f
            }
        }
    }
}

function Enable-AzSignInSaving {
    # Az cannot save a sign-in on Android: AzContextAutosave.psm1, beside this
    # file, does it (docs/modules.md). Start it in the session that installed
    # Az.Accounts; new sessions load it from ShellFunctions.ps1.
    if (-not [OperatingSystem]::IsAndroid() -or (Get-Module AzContextAutosave)) { return }
    $path = [IO.Path]::Combine($PSScriptRoot, 'AzContextAutosave.psm1')
    if ([IO.File]::Exists($path)) { Import-Module $path -Global }
}

function Install-GalleryModule {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Low')]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipelineByPropertyName)][string[]] $Name,
        [string] $RequiredVersion, [string] $MinimumVersion, [string] $MaximumVersion,
        [switch] $AllowPrerelease, [switch] $Force, [switch] $AcceptLicense,
        [switch] $SkipDependencyCheck, [switch] $PassThru,
        [ValidateSet('CurrentUser')][string] $Scope = 'CurrentUser',
        [ValidateSet('PSGallery')][string] $Repository = 'PSGallery'
    )
    process {
        $root = Get-ModuleInstallRoot
        $range = New-VersionRange $RequiredVersion $MinimumVersion $MaximumVersion
        foreach ($n in $Name) {
            if ([Management.Automation.WildcardPattern]::ContainsWildcardCharacters($n)) {
                Write-Error "Install-Module needs an exact module name; '$n' has wildcards. Use Find-Module to search."
                continue
            }
            try {
                $package = Find-GalleryPackage -Name $n -Range $range -AllowPrerelease:$AllowPrerelease
                if (-not $package) { throw "No module named '$n' matching the requested version was found in the PowerShell Gallery." }
                if ($package.ItemType -ne 'Module') { throw "$($package.Name) is a PowerShell script package, not a module." }
                $existing = @(Get-InstalledRecord -Name ([Management.Automation.WildcardPattern]::Escape($package.Name)) -Root $root |
                    Where-Object { (Compare-GalleryVersion $_.ParsedVersion $package.ParsedVersion) -eq 0 })
                if ($existing -and -not $Force) {
                    Write-Host "$($package.Name) $($package.Version) is already installed. Use -Force to reinstall it."
                    if ($PassThru) { $existing }
                    continue
                }
                $planned = [Collections.Generic.Dictionary[string, object]]::new()
                $visiting = [Collections.Generic.HashSet[string]]::new()
                Resolve-InstallPlan $package $root -AllowPrerelease:$AllowPrerelease -SkipDependencyCheck:$SkipDependencyCheck -Planned $planned -Visiting $visiting
                $plan = @($planned.Values)
                $needsLicense = @($plan | Where-Object LicenseAcceptance)
                if ($needsLicense -and -not $AcceptLicense) {
                    $terms = ($needsLicense | ForEach-Object {
                            $where = if ($_.LicenseUri) { $_.LicenseUri } else { "https://www.powershellgallery.com/packages/$($_.Name)/$($_.Version)" }
                            "$($_.Name) $($_.Version) ($where)"
                        }) -join '; '
                    throw "These modules ask you to accept their licence first: $terms. Read it, then run the command again with -AcceptLicense."
                }
                $totalKB = [Math]::Round((($plan | Measure-Object PackageSize -Sum).Sum) / 1KB)
                $what = ($plan | ForEach-Object { "$($_.Name) $($_.Version)" }) -join ', '
                if (-not $PSCmdlet.ShouldProcess("$what ($totalKB KB) into $root", 'Install module')) { continue }
                foreach ($item in $plan) {
                    $isTarget = [string]::Equals($item.Name, $package.Name, [StringComparison]::OrdinalIgnoreCase)
                    $installed = Install-OneGalleryPackage -Package $item -Root $root -Force:($Force -and $isTarget)
                    if ($PassThru) { $installed }
                }
                if (@($plan.Name) -contains 'Az.Accounts') { Enable-AzSignInSaving }
            }
            catch { $PSCmdlet.WriteError($_) }
        }
    }
}

function Get-InstalledGalleryModule {
    [CmdletBinding()]
    param(
        [Parameter(Position = 0, ValueFromPipelineByPropertyName)][string[]] $Name = @('*'),
        [string] $RequiredVersion, [string] $MinimumVersion, [string] $MaximumVersion,
        [switch] $AllVersions
    )
    process {
        $root = Get-ModuleInstallRoot
        $range = New-VersionRange $RequiredVersion $MinimumVersion $MaximumVersion
        foreach ($n in $Name) {
            $records = @(Get-InstalledRecord -Name $n -Root $root | Where-Object { Test-VersionInRange $_.ParsedVersion $range })
            if (-not $records -and -not [Management.Automation.WildcardPattern]::ContainsWildcardCharacters($n)) {
                Write-Error -Message "No installed module named '$n' was found in $root." -Category ObjectNotFound -TargetObject $n
                continue
            }
            foreach ($group in ($records | Group-Object { $_.Name.ToLowerInvariant() } | Sort-Object Name)) {
                $sorted = Sort-ByVersionDescending $group.Group
                if ($AllVersions -or $RequiredVersion -or $MinimumVersion -or $MaximumVersion) { $sorted } else { $sorted[0] }
            }
        }
    }
}

function Uninstall-GalleryModule {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipelineByPropertyName)][string[]] $Name,
        [string] $RequiredVersion, [switch] $AllVersions, [switch] $Force
    )
    process {
        $root = Get-ModuleInstallRoot
        foreach ($n in $Name) {
            try {
                $records = @(Get-InstalledRecord -Name ([Management.Automation.WildcardPattern]::Escape($n)) -Root $root)
                if ($RequiredVersion) { $records = @($records | Where-Object { (Compare-GalleryVersion $_.ParsedVersion $RequiredVersion) -eq 0 }) }
                elseif (-not $AllVersions -and $records) { $records = @((Sort-ByVersionDescending $records)[0]) }
                if (-not $records) { throw "No installed module named '$n'$(if ($RequiredVersion) { " version $RequiredVersion" }) was found in $root." }
                $removing = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
                foreach ($r in $records) { [void]$removing.Add($r.InstalledLocation) }
                if (-not $Force) {
                    $remaining = @(Get-InstalledRecord -Name ([Management.Automation.WildcardPattern]::Escape($n)) -Root $root |
                        Where-Object { -not $removing.Contains($_.InstalledLocation) })
                    foreach ($other in (Get-InstalledRecord -Root $root)) {
                        if ($removing.Contains($other.InstalledLocation)) { continue }
                        foreach ($dep in $other.Dependencies) {
                            if (-not [string]::Equals([string]$dep.Name, $n, [StringComparison]::OrdinalIgnoreCase)) { continue }
                            $range = ConvertTo-VersionRange ([string]$dep.Range)
                            if (-not @($remaining | Where-Object { Test-VersionInRange $_.ParsedVersion $range })) {
                                throw "$($other.Name) $($other.Version) needs $n. Uninstall it first, or use -Force."
                            }
                        }
                    }
                }
                foreach ($r in $records) {
                    if (-not (Test-PathInside $r.InstalledLocation $root)) { throw "Refusing to remove $($r.InstalledLocation): it is outside $root." }
                    if (-not $PSCmdlet.ShouldProcess("$($r.Name) $($r.Version) at $($r.InstalledLocation)", 'Uninstall module')) { continue }
                    if (Get-Module -Name $r.Name | Where-Object { $_.ModuleBase -eq $r.InstalledLocation }) {
                        Write-Warning "$($r.Name) $($r.Version) is loaded in this session; it stays usable until the session ends."
                    }
                    [IO.Directory]::Delete($r.InstalledLocation, $true)
                    $parent = [IO.Path]::GetDirectoryName($r.InstalledLocation)
                    if ([IO.Directory]::GetFileSystemEntries($parent).Length -eq 0) { [IO.Directory]::Delete($parent) }
                    Write-Host "Uninstalled $($r.Name) $($r.Version)"
                }
            }
            catch { $PSCmdlet.WriteError($_) }
        }
    }
}

function Update-GalleryModule {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Low')]
    param(
        [Parameter(Position = 0, ValueFromPipelineByPropertyName)][string[]] $Name = @('*'),
        [string] $RequiredVersion, [string] $MaximumVersion,
        [switch] $AllowPrerelease, [switch] $AcceptLicense, [switch] $Force, [switch] $PassThru
    )
    process {
        $root = Get-ModuleInstallRoot
        foreach ($n in $Name) {
            $installed = @(Get-InstalledRecord -Name $n -Root $root)
            if (-not $installed) {
                if (-not [Management.Automation.WildcardPattern]::ContainsWildcardCharacters($n)) {
                    Write-Error -Message "No installed module named '$n' was found. Use Install-Module first." -Category ObjectNotFound -TargetObject $n
                }
                continue
            }
            foreach ($group in ($installed | Group-Object { $_.Name.ToLowerInvariant() })) {
                $current = (Sort-ByVersionDescending $group.Group)[0]
                try {
                    $range = New-VersionRange $RequiredVersion '' $MaximumVersion
                    $latest = Find-GalleryPackage -Name $current.Name -Range $range -AllowPrerelease:$AllowPrerelease
                    if (-not $latest) { throw "$($current.Name) is no longer in the PowerShell Gallery." }
                    if ((Compare-GalleryVersion $latest.ParsedVersion $current.ParsedVersion) -le 0 -and -not $Force) {
                        Write-Host "$($current.Name) $($current.Version) is up to date."
                        continue
                    }
                    Install-GalleryModule -Name $current.Name -RequiredVersion $latest.Version -AllowPrerelease:$AllowPrerelease `
                        -AcceptLicense:$AcceptLicense -Force:$Force -PassThru:$PassThru -WhatIf:$WhatIfPreference -Confirm:$false
                }
                catch { $PSCmdlet.WriteError($_) }
            }
        }
    }
}

Export-ModuleMember -Function Find-GalleryModule, Install-GalleryModule, Get-InstalledGalleryModule,
    Uninstall-GalleryModule, Update-GalleryModule, Get-ModuleInstallRoot
