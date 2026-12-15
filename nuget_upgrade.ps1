#requires -Version 5.1
<#
.SYNOPSIS
Aktualisiert und bereinigt Central Package Management mit dem .NET 10 SDK.
.DESCRIPTION
Direkte PackageReferences (einschliesslich GlobalPackageReference) bleiben erhalten.
Neueste stabile Versionen werden ueber die konfigurierten NuGet-Quellen gesucht.
NuGet-Restores pruefen Frameworks, Plattformen, Versionsbereiche und Abhaengigkeiten.
Transitive PackageVersion-Eintraege werden entfernt, wenn Restore, Audit, Build und
optionale eigene Validierung ohne sie funktionieren. Sicherheits-Pins koennen
anhand des Audits hinzugefuegt werden. Verwaiste Pins werden nicht neu angelegt.
Paketzeilen werden abschliessend innerhalb sicherer ItemGroup-Bloecke alphabetisch
sortiert; Import-, Update- und Remove-Reihenfolgen bleiben erhalten.

Voraussetzungen: Windows PowerShell 5.1 (.NET Framework 4.7.2+) oder PowerShell 7,
.NET SDK 10+, SDK-Projekte mit CPM. Kein pwsh erforderlich unter Windows.
SolutionRoot muss ALLE Verbraucher der bearbeiteten zentralen Dateien umfassen.
Ohne SolutionRoot wird der Ordner dieser Skriptdatei verwendet.
Standard: alle Projekte, deren Configurations und TargetFrameworks sowie deklarierte
RuntimeIdentifiers. Zusaetzliche CI-Eigenschaften ueber MSBuildProperty angeben.
Nicht ausgewertete bedingte Eintraege bleiben erhalten und werden protokolliert.
Versionsbereiche werden respektiert; keine automatische Migration von C#-APIs.

Bei Fehlern werden geaenderte Quelldateien und Lockfiles bytegenau zurueckgesetzt.
Build-Ausgaben, Paketcache und Nebenwirkungen eigener Build-Targets sind nicht Teil
von Rollback. Arbeitsdateien liegen im Betriebssystem-Tempordner und werden bei Erfolg entfernt.
Fehlerberichte nennen Projektkontext, konkrete Diagnosen, getestete Paketversionen
und Hinweise zum manuellen Eingriff. Abgelehnte Kombinationen bleiben nachvollziehbar.
Ein abgebrochener Host/Prozess kann kein finally garantieren: dann Backups benutzen.

NoRestoreBuild wird aus Kompatibilitaetsgruenden erkannt, aber abgelehnt: Ohne diese
Pruefungen ist eine sichere automatische Bereinigung nicht moeglich.
.EXAMPLE
.\nuget_upgrade.ps1 -SolutionRoot C:\Repos\MeineSolution
.EXAMPLE
.\nuget_upgrade.ps1 -SolutionRoot . -MinimumTransitiveVersion @{ 'Example.Lib'='2.1.0' }
.EXAMPLE
.\nuget_upgrade.ps1 -SolutionRoot . -ValidationScript {
    param($root)
    dotnet test "$root\Application.sln" --no-restore
    if ($LASTEXITCODE -ne 0) { throw 'Tests fehlgeschlagen' }
}
#>
[CmdletBinding()]
param(
    [string]$SolutionRoot = $PSScriptRoot,
    [string]$WorkFolder = [IO.Path]::GetTempPath(),
    [ValidateRange(1,16)][int]$MaxParallel = 4,
    [string[]]$Configuration = @(),
    [string[]]$RuntimeIdentifier = @(),
    [hashtable]$MSBuildProperty = @{},
    [string]$ConfigFile,
    [hashtable]$MinimumTransitiveVersion = @{},
    [scriptblock]$ValidationScript,
    [ValidateRange(1,10000)][int]$MaxCombinations = 128,
    [ValidateRange(30,86400)][int]$CommandTimeoutSeconds = 600,
    [switch]$Interactive,
    [switch]$NoRestoreBuild
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$script:Docs = @{}
$script:Entries = @{}
$script:References = @{}
$script:Originals = @{}
$script:SearchCache = @{}
$script:ProbeCache = @{}
$script:PinningNodes = @{}
$script:Pins = [Collections.Generic.List[object]]::new()
$script:ProbeDirs = [System.Collections.Generic.List[string]]::new()
$script:Contexts = [System.Collections.Generic.List[object]]::new()
$script:Notes = [System.Collections.Generic.List[object]]::new()
$script:LogNumber = 0
$script:EntryNumber = 0
$script:Report = $null
$script:RunDir = $null
$script:Committed = $false
$script:Lock = $null
$script:LockAcquired = $false
$script:OldLanguage = $env:DOTNET_CLI_UI_LANGUAGE
$script:OldNoLogo = $env:DOTNET_NOLOGO
$script:Commands = @{}
$script:LastFailure = $null
$script:DiagnosticContext = $null
$script:RejectedAttempts = [Collections.Generic.List[object]]::new()
$script:IsWindowsHost = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT
$script:AuditSkippedContexts = [Collections.Generic.HashSet[string]]::new()
$script:AuditScopes = @{}
$script:AuditSourceCache = @{}
$script:DeprecationCache = @{}
$script:FailureHistory = [Collections.Generic.List[object]]::new()
$script:ShownBuildFailures = [Collections.Generic.HashSet[string]]::new()
$script:ScriptRevision = '2026-12-15.1-filefix'
$script:MetadataSources = @{}
$script:HttpJsonCache = @{}
$script:OldSecurityProtocol = [Net.ServicePointManager]::SecurityProtocol
$script:NuGetAssemblyResolver = $null

function Convert-JsonNode($Value) {
    # ConvertFrom-Json -AsHashtable is unavailable in Windows PowerShell 5.1.
    # Preserve nested arrays, empty arrays and JSON null instead of pipeline-flattening them.
    if ($null -eq $Value) { return $null }
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        $map=@{}
        foreach ($property in $Value.PSObject.Properties) { $map[$property.Name]=Convert-JsonNode $property.Value }
        return ,$map
    }
    if ($Value -is [Array]) {
        $items=[object[]]::new($Value.Length)
        for ($i=0; $i -lt $Value.Length; $i++) { $items[$i]=Convert-JsonNode $Value[$i] }
        return ,$items
    }
    return ,$Value
}
function ConvertFrom-PackageJson([string]$Text) {
    # PS 5.1 enumerates a top-level JSON array; wrapping preserves [] and [one].
    $wrapper=ConvertFrom-Json -InputObject ('{"value":' + $Text + '}')
    return Convert-JsonNode $wrapper.value
}
function Quote-NativeArgument([AllowEmptyString()][string]$Value) {
    # Windows/CRT argument quoting, including embedded quotes and final backslashes.
    # No shell is involved; punctuation such as &, ; or $ is passed literally.
    $escaped=[regex]::Replace($Value, '(\\*)"', '$1$1\"')
    $escaped=[regex]::Replace($escaped, '(\\+)$', '$1$1')
    return '"' + $escaped + '"'
}
function Stop-NativeProcessTree($Process) {
    if ($Process.HasExited) { return }
    if ($script:IsWindowsHost) {
        # Process.Kill(bool) does not exist in .NET Framework. taskkill /T also
        # stops spawned MSBuild/compiler processes rather than only their parent.
        $killStart=[Diagnostics.ProcessStartInfo]::new()
        $killStart.FileName=Join-Path $env:SystemRoot 'System32/taskkill.exe'
        $killStart.Arguments='/PID ' + $Process.Id + ' /T /F'
        $killStart.UseShellExecute=$false
        $killStart.CreateNoWindow=$true
        $killStart.RedirectStandardOutput=$true
        $killStart.RedirectStandardError=$true
        $killer=[Diagnostics.Process]::new()
        $killer.StartInfo=$killStart
        try {
            [void]$killer.Start()
            $out=$killer.StandardOutput.ReadToEndAsync()
            $err=$killer.StandardError.ReadToEndAsync()
            if (-not $killer.WaitForExit(15000)) { $killer.Kill(); throw 'taskkill reagiert nicht; laufende dotnet-Prozesse manuell pruefen.' }
            if ($killer.ExitCode -ne 0 -and -not $Process.HasExited) {
                throw ('Prozessbaum konnte nicht beendet werden: ' + $out.GetAwaiter().GetResult() + $err.GetAwaiter().GetResult())
            }
        } finally { $killer.Dispose() }
    } else {
        # Unix requires PowerShell Core; find the overload without binding it on .NET Framework.
        $method=$Process.GetType().GetMethod('Kill',[type[]]@([bool]))
        if (-not $method) { throw 'Diese Laufzeit kann den dotnet-Prozessbaum nicht beenden.' }
        [void]$method.Invoke($Process,[object[]]@($true))
    }
    if (-not $Process.WaitForExit(15000)) { throw 'dotnet wurde nicht beendet; laufende Prozesse manuell pruefen.' }
}
function Initialize-NuGetVersioning([string]$SdkDirectory,[switch]$Desktop) {
    $assemblyDirectory=if ($Desktop) {
        # The SDK root contains a .NET 8 assembly which cannot run inside PS 5.1.
        Join-Path $SdkDirectory 'Sdks/Microsoft.NET.Sdk/tools/net472'
    } else { $SdkDirectory }
    $script:NuGetAssemblyDirectory=$assemblyDirectory
    if ($Desktop -and -not $script:NuGetAssemblyResolver) {
        # The SDK ships newer compatible dependencies than the assembly versions
        # referenced by NuGet.Common. PS 5.1 has no SDK host binding redirects.
        # Resolve only dependencies requested by assemblies from this SDK folder;
        # no DLL copies, generated code, app.config or global config changes.
        $script:NuGetAssemblyResolver=[ResolveEventHandler]{
            param($sender,$eventArgs)
            $requester=$eventArgs.RequestingAssembly
            if (-not $requester -or -not $requester.Location -or
                [IO.Path]::GetDirectoryName($requester.Location) -ne $script:NuGetAssemblyDirectory) { return $null }
            $requested=[Reflection.AssemblyName]::new($eventArgs.Name)
            if ($requested.Name -notin @('System.Collections.Immutable','System.Memory','System.Buffers','System.Runtime.CompilerServices.Unsafe','System.Numerics.Vectors')) { return $null }
            $path=Join-Path $script:NuGetAssemblyDirectory ($requested.Name + '.dll')
            if (-not [IO.File]::Exists($path)) { return $null }
            $available=[Reflection.AssemblyName]::GetAssemblyName($path)
            if ($available.Version -lt $requested.Version -or
                [BitConverter]::ToString($available.GetPublicKeyToken()) -ne [BitConverter]::ToString($requested.GetPublicKeyToken())) { return $null }
            return [Reflection.Assembly]::LoadFrom($path)
        }
        [AppDomain]::CurrentDomain.add_AssemblyResolve($script:NuGetAssemblyResolver)
    }
    $script:SdkDirectory=$SdkDirectory
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [Net.ServicePointManager]::SecurityProtocol=$script:OldSecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    foreach ($assemblyName in @('NuGet.Versioning.dll','NuGet.Frameworks.dll','NuGet.Common.dll','NuGet.Configuration.dll')) {
        $assemblyPath=Join-Path $assemblyDirectory $assemblyName
        if (-not (Test-Path -LiteralPath $assemblyPath -PathType Leaf)) {
            throw "Passende $assemblyName fehlt: $assemblyPath. Das vollstaendige .NET SDK 10+ installieren/reparieren."
        }
        try { Add-Type -Path $assemblyPath }
        catch { throw "NuGet-Bibliothek konnte nicht geladen werden: $assemblyPath. Windows PowerShell 5.1 benoetigt .NET Framework 4.7.2 oder neuer. $($_.Exception.Message)" }
    }
    try {
        [void][NuGet.Versioning.NuGetVersion]::Parse('1.0.0')
        [void][NuGet.Versioning.VersionRange]::Parse('[1.0.0,2.0.0)')
        [void][NuGet.Frameworks.NuGetFramework]::Parse('netstandard2.0')
    } catch { throw "NuGet-Bibliotheken sind nicht verwendbar. In einer frischen PowerShell-Sitzung ohne Profil erneut starten. $($_.Exception.Message)" }
}
function Get-PackageAuditScope($Assets,$Context) {
    $frameworks=@($Assets.project.frameworks.Keys | Where-Object {
        $Assets.project.frameworks[$_].targetAlias -eq $Context.Tfm -or $_ -eq $Context.Tfm
    })
    if ($frameworks.Count -ne 1) { throw "Restore-Framework nicht eindeutig zuordenbar: $($Context.Tfm) in $($Context.Assets)" }
    $framework=$frameworks[0]
    $shortName=[NuGet.Frameworks.NuGetFramework]::Parse($framework).GetShortFolderName()
    $allPackages=@{}
    $auditPackages=@{}
    $matchedTargets=0
    foreach ($targetName in $Assets.targets.Keys) {
        $parts=$targetName.Split('/')
        if ([NuGet.Frameworks.NuGetFramework]::Parse($parts[0]).GetShortFolderName() -ne $shortName) { continue }
        if ($parts.Length -gt 1 -and $parts[1] -ne $Context.Rid) { continue }
        $matchedTargets++
        $nodes=@{}
        $versions=@{}
        $queue=[Collections.Generic.Queue[string]]::new()
        $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($name in $Assets.targets[$targetName].Keys) {
            $idAndVersion=$name.Split('/')
            $id=$idAndVersion[0]
            $node=$Assets.targets[$targetName][$name]
            $nodes[$id]=$node
            $versions[$id]=$idAndVersion[1]
            if ($node.type -eq 'package') { $allPackages[$id]=$idAndVersion[1] }
            # Project nodes are traversal roots, never NuGet packages themselves.
            if ($node.type -eq 'project') { $queue.Enqueue($id) }
        }
        foreach ($id in $Context.DirectIds) { $queue.Enqueue($id) }
        while ($queue.Count) {
            $id=$queue.Dequeue()
            if (-not $seen.Add($id) -or -not $nodes.ContainsKey($id)) { continue }
            $node=$nodes[$id]
            if ($node.type -eq 'package') { $auditPackages[$id]=$versions[$id] }
            foreach ($dependency in $node.dependencies.Keys) { $queue.Enqueue($dependency) }
        }
    }
    if (-not $matchedTargets) { throw "Kein Restore-Ziel fuer $($Context.Tfm) / $($Context.Rid) in $($Context.Assets)." }
    # SDK-only roots such as NETStandard.Library are not seeded above. If an explicit
    # package or a project dependency reaches them, they remain part of the audit.
    return [pscustomobject]@{ Framework=$framework; Packages=$allPackages; AuditPackages=$auditPackages }
}

function Get-MetadataSources($Assets) {
    $paths=[string[]]@($Assets.project.restore.configFilePaths)
    if (-not $paths.Count) { throw 'Restore enthaelt keine NuGet-Konfigurationspfade.' }
    $urls=[string[]]@($Assets.project.restore.sources.Keys | Sort-Object)
    $key=ConvertTo-Json -Compress -InputObject @($paths,$urls)
    if ($script:MetadataSources.ContainsKey($key)) { return $script:MetadataSources[$key] }
    # Use existing SDK libraries for config hierarchy, clear/remove, environment
    # variables and encrypted credentials. No C# compilation or generated files.
    $settings=[NuGet.Configuration.Settings]::LoadSettingsGivenConfigPaths($paths)
    $provider=[NuGet.Configuration.PackageSourceProvider]::new($settings)
    $configured=@($provider.LoadPackageSources() | Where-Object IsEnabled)
    $packages=@(foreach ($url in $urls) {
        $match=@($configured | Where-Object { $_.Source -eq $url })
        if ($match.Count) { $match[0] } else { [NuGet.Configuration.PackageSource]::new($url) }
    })
    $audits=@($provider.LoadAuditSources() | Where-Object IsEnabled)
    $explicit=$audits.Count -gt 0
    if (-not $explicit) { $audits=$packages }
    $value=@{ Key=$key; Packages=$packages; Audits=$audits; ExplicitAudit=$explicit }
    $script:MetadataSources[$key]=$value
    return $value
}
function Get-FeedJson($Source,[string]$Url,[switch]$AllowNotFound) {
    $key=$Source.Name + '|' + $Source.Source + '|' + $Url
    if ($script:HttpJsonCache.ContainsKey($key)) {
        if ($null -eq $script:HttpJsonCache[$key] -and -not $AllowNotFound) { throw "Quelle '$($Source.Name)': HTTP 404 bei einer erforderlichen Metadatenabfrage." }
        return ,$script:HttpJsonCache[$key]
    }
    $uri=[uri]$Url; $origin=[uri]$Source.Source
    for ($redirect=0; $redirect -le 5; $redirect++) {
        if (-not $uri.IsAbsoluteUri -or $uri.Scheme -notin @('http','https') -or $uri.UserInfo) { throw "Quelle '$($Source.Name)': ungueltige HTTP-Adresse in den Metadaten." }
        if ($uri.Scheme -eq 'http' -and -not $Source.AllowInsecureConnections) { throw "Quelle '$($Source.Name)': HTTPS verwenden oder allowInsecureConnections bewusst in NuGet.Config konfigurieren." }
        if ($Source.DisableTLSCertificateValidation) { throw "Quelle '$($Source.Name)': fuer die PowerShell-Metadatenabfrage ein gueltiges TLS-Zertifikat verwenden." }
        # Never pass feed credentials or certificates to another origin, including
        # redirects and resource URLs on a public CDN.
        $sameOrigin=$uri.GetLeftPart([UriPartial]::Authority) -eq $origin.GetLeftPart([UriPartial]::Authority)
        $request=[Net.HttpWebRequest][Net.WebRequest]::Create($uri)
        $request.Method='GET'; $request.Accept='application/json'; $request.AllowAutoRedirect=$false
        $request.AutomaticDecompression=[Net.DecompressionMethods]::GZip -bor [Net.DecompressionMethods]::Deflate
        $request.Timeout=$CommandTimeoutSeconds * 1000; $request.ReadWriteTimeout=$CommandTimeoutSeconds * 1000
        $request.CachePolicy=[Net.Cache.RequestCachePolicy]::new([Net.Cache.RequestCacheLevel]::NoCacheNoStore)
        if ($sameOrigin) {
            if ($Source.Credentials) {
                $credential=[Net.NetworkCredential]::new($Source.Credentials.Username,$Source.Credentials.Password)
                $types=@($Source.Credentials.ValidAuthenticationTypes)
                if ($types.Count) {
                    $credentials=[Net.CredentialCache]::new()
                    foreach ($type in $types) { $credentials.Add([uri]($origin.GetLeftPart([UriPartial]::Authority) + '/'),$type,$credential) }
                    $request.Credentials=$credentials
                } else { $request.Credentials=$credential }
            } else { $request.UseDefaultCredentials=$true }
            foreach ($cert in $Source.ClientCertificates) { [void]$request.ClientCertificates.Add($cert) }
        }
        $response=$null; $reader=$null
        try {
            try { $response=$request.GetResponse() }
            catch {
                $cause=$_.Exception
                while ($cause.InnerException -and $cause -isnot [Net.WebException]) { $cause=$cause.InnerException }
                if ($cause -is [Net.WebException] -and $cause.Response) { $response=$cause.Response }
                else { throw "Quelle '$($Source.Name)': HTTP-Abfrage fehlgeschlagen ($($cause.GetType().Name)); Netzwerk, Proxy, TLS und Zeitlimit pruefen." }
            }
            $status=[int]$response.StatusCode
            [IO.File]::AppendAllText((Join-Path $script:RunDir 'commands.log'),"`n[HTTP $status] $($Source.Name): $($uri.GetLeftPart([UriPartial]::Path))`n")
            if ($status -in @(301,302,303,307,308)) {
                if (-not $response.Headers['Location']) { throw "Quelle '$($Source.Name)': Weiterleitung ohne Ziel." }
                $next=[uri]::new($uri,$response.Headers['Location'])
                if ($uri.Scheme -eq 'https' -and $next.Scheme -ne 'https') { throw "Quelle '$($Source.Name)': unsichere HTTPS-Weiterleitung." }
                $uri=$next; continue
            }
            if ($status -eq 404 -and $AllowNotFound) { $script:HttpJsonCache[$key]=$null; return $null }
            if ($status -in @(401,403)) { throw "Quelle '$($Source.Name)': HTTP $status. Anmeldung fuer die PowerShell-Abfrage konfigurieren: NuGet.Config, NuGetPackageSourceCredentials_<Quellenname> oder Windows-Anmeldung. NuGet-Credential-Provider werden hier nicht ausgefuehrt." }
            if ($status -ne 200) { throw "Quelle '$($Source.Name)': HTTP $status bei der Metadatenabfrage." }
            $reader=[IO.StreamReader]::new($response.GetResponseStream())
            try { $data=ConvertFrom-PackageJson $reader.ReadToEnd() }
            catch { throw "Quelle '$($Source.Name)': Antwort ist kein lesbares JSON-Dokument." }
            if ($null -eq $data) { throw "Quelle '$($Source.Name)': leere JSON-Antwort." }
            $script:HttpJsonCache[$key]=$data
            return ,$data
        } finally {
            if ($reader) { $reader.Dispose() }
            if ($response) { $response.Dispose() }
            $request.Abort()
        }
    }
    throw "Quelle '$($Source.Name)': zu viele HTTP-Weiterleitungen."
}
function Get-FeedResource($Source,[string[]]$Types) {
    if (-not $Source.IsHttp) { return $null }
    if ($Source.ProtocolVersion -lt 3 -and $Source.Source -notmatch '(?i)\.json(?:\?|$)') { return $null }
    $index=Get-FeedJson $Source $Source.Source
    if ($index -isnot [hashtable] -or $index.version -notmatch '^3\.' -or $index.resources -isnot [array]) { throw "Quelle '$($Source.Name)': kein gueltiger NuGet-V3-Serviceindex." }
    foreach ($type in $Types) {
        foreach ($resource in $index.resources) {
            if (@($resource['@type']) -contains $type) {
                if (-not $resource['@id']) { throw "Quelle '$($Source.Name)': Ressourcen-URL fehlt." }
                return [string]$resource['@id']
            }
        }
    }
    return $null
}
function Get-VerifiedAuditData($Assets,[string]$Log) {
    $sources=Get-MetadataSources $Assets
    if ($script:AuditSourceCache.ContainsKey($sources.Key)) { return $script:AuditSourceCache[$sources.Key] }
    $pages=[Collections.Generic.List[object]]::new(); $verified=[Collections.Generic.List[string]]::new()
    foreach ($source in $sources.Audits) {
        $url=Get-FeedResource $source @('VulnerabilityInfo/6.7.0')
        if (-not $url) {
            if ($sources.ExplicitAudit) { throw "Audit-Quelle '$($source.Name)' bietet keine VulnerabilityInfo-Ressource." }
            continue
        }
        $index=Get-FeedJson $source $url
        if ($index -isnot [array] -or $index.Count -lt 1 -or $index.Count -gt 16) { throw "Audit-Quelle '$($source.Name)': VulnerabilityInfo-Index muss 1 bis 16 Datenseiten enthalten." }
        $names=@{}
        foreach ($item in $index) {
            if ($item -isnot [hashtable] -or $item['@name'] -notmatch '^[A-Za-z0-9_-]{1,32}$' -or $names.ContainsKey($item['@name']) -or -not $item['@id'] -or -not $item['@updated']) { throw "Audit-Quelle '$($source.Name)': ungueltiger VulnerabilityInfo-Index." }
            $names[$item['@name']]=$true
            $page=Get-FeedJson $source $item['@id']
            # Both [] and {} can represent a genuinely empty vulnerability page.
            if ($page -is [array] -and $page.Count -eq 0) { $page=@{} }
            if ($page -isnot [hashtable]) { throw "Audit-Quelle '$($source.Name)': ungueltige Datenseite." }
            $normalized=@{}
            foreach ($id in $page.Keys) {
                if ($page[$id] -isnot [array]) { throw "Audit-Quelle '$($source.Name)': ungueltige Advisory-Liste fuer $id." }
                $normalized[$id]=@(foreach ($item in $page[$id]) {
                    if ($item -isnot [hashtable] -or [string]$item.severity -notmatch '^[0-3]$' -or -not $item.versions -or -not $item.url) { throw "Audit-Quelle '$($source.Name)': unvollstaendiges Advisory fuer $id." }
                    $range=[NuGet.Versioning.VersionRange]::Parse($item.versions); $advisory=[uri]$item.url
                    if (-not $advisory.IsAbsoluteUri -or $advisory.Scheme -notin @('http','https')) { throw "Ungueltige Advisory-URL fuer $id." }
                    @{ Versions=$range.ToNormalizedString(); Severity=@('Low','Moderate','High','Critical')[[int]$item.severity]; AdvisoryUrl=$item.url }
                })
            }
            $pages.Add($normalized)
        }
        $verified.Add($source.Name)
    }
    if (-not $verified.Count) { throw 'Keine aktive Quelle liefert VulnerabilityInfo-Daten. Eine erreichbare VulnerabilityInfo-faehige Quelle in auditSources der NuGet.Config konfigurieren.' }
    $data=@{ Sources=$verified.ToArray(); Pages=$pages.ToArray() }
    [IO.File]::AppendAllText($Log,"`nAudit-Quellen geprueft: $($data.Sources -join ', '). Datenseiten: $($data.Pages.Count).`n")
    $script:AuditSourceCache[$sources.Key]=$data
    return $data
}
function Get-LocalPackageMetadata($Source,[string]$Id,[string]$Version) {
    # Local feeds have no server-side deprecation service. Verify the exact nupkg
    # identity instead of accepting an arbitrary file as evidence of metadata.
    $base=$Source.Source
    if ($Source.Source -match '^file:') { $base=([uri]$Source.Source).LocalPath }
    if (-not (Test-Path -LiteralPath $base -PathType Container)) { throw "Lokale Paketquelle '$($Source.Name)' nicht erreichbar." }
    $dirs=@($base)
    foreach ($packageDir in @(Get-ChildItem -LiteralPath $base -Directory | Where-Object Name -eq $Id)) {
        $dirs+=@(Get-ChildItem -LiteralPath $packageDir.FullName -Directory | Where-Object {
            $v=$null; [NuGet.Versioning.NuGetVersion]::TryParse($_.Name,[ref]$v) -and $v.Equals([NuGet.Versioning.NuGetVersion]::Parse($Version))
        } | ForEach-Object FullName)
    }
    foreach ($dir in $dirs) {
        foreach ($file in @(Get-ChildItem -LiteralPath $dir -Filter '*.nupkg' -File | Where-Object Name -like "$Id.*.nupkg")) {
            $zip=[IO.Compression.ZipFile]::OpenRead($file.FullName)
            try {
                $nuspec=@($zip.Entries | Where-Object { $_.FullName -notmatch '/' -and $_.FullName -like '*.nuspec' })
                if ($nuspec.Count -ne 1) { throw "Ungueltige Paketmetadaten: $($file.FullName)" }
                $reader=[IO.StreamReader]::new($nuspec[0].Open())
                try { $xml=[xml]$reader.ReadToEnd() } finally { $reader.Dispose() }
                $meta=$xml.package.metadata
                if ($meta.id -eq $Id -and [NuGet.Versioning.NuGetVersion]::Parse($meta.version).Equals([NuGet.Versioning.NuGetVersion]::Parse($Version))) { return @{ id=$Id; version=$Version } }
            } finally { $zip.Dispose() }
        }
    }
    return $null
}
function Get-PackageMetadata($Source,[string]$Id,[string]$Version) {
    if (-not $Source.IsHttp) { return Get-LocalPackageMetadata $Source $Id $Version }
    $url=Get-FeedResource $Source @('RegistrationsBaseUrl/3.6.0','RegistrationsBaseUrl/3.4.0','RegistrationsBaseUrl/3.0.0-rc','RegistrationsBaseUrl/3.0.0-beta','RegistrationsBaseUrl')
    if (-not $url) { throw "Quelle '$($Source.Name)': keine NuGet-V3-Registrierungsdaten. Fuer die Deprecation-Pruefung den V3-Endpunkt konfigurieren." }
    $index=Get-FeedJson $Source ($url.TrimEnd('/') + '/' + $Id.ToLowerInvariant() + '/index.json') -AllowNotFound
    if ($null -eq $index) { return $null }
    if ($index -isnot [hashtable] -or $index.items -isnot [array]) { throw "Quelle '$($Source.Name)': ungueltiger Registrierungsindex fuer $Id." }
    $wanted=[NuGet.Versioning.NuGetVersion]::Parse($Version)
    foreach ($page in $index.items) {
        if (-not $page.lower -or -not $page.upper) { throw "Quelle '$($Source.Name)': Versionsgrenzen fuer $Id fehlen." }
        if ($wanted.CompareTo([NuGet.Versioning.NuGetVersion]::Parse($page.lower)) -lt 0 -or $wanted.CompareTo([NuGet.Versioning.NuGetVersion]::Parse($page.upper)) -gt 0) { continue }
        if (-not $page.ContainsKey('items')) { $page=Get-FeedJson $Source $page['@id'] }
        if ($page.items -isnot [array]) { throw "Quelle '$($Source.Name)': ungueltige Registrierungsseite fuer $Id." }
        foreach ($leaf in $page.items) {
            $meta=$leaf.catalogEntry
            if ($meta -isnot [hashtable] -or -not $meta.version -or $meta.id -ne $Id) { throw "Quelle '$($Source.Name)': ungueltige Paketidentitaet fuer $Id." }
            if ($wanted.Equals([NuGet.Versioning.NuGetVersion]::Parse($meta.version))) { return $meta }
        }
    }
    return $null
}
function Read-PackageAudit($Assets,$Scope,$Context,[string]$Log) {
    try {
        $data=Get-VerifiedAuditData $Assets $Log
        $findings=@{}
        foreach ($id in $Scope.Packages.Keys) {
            $version=[NuGet.Versioning.NuGetVersion]::Parse($Scope.Packages[$id])
            $advisories=@(foreach ($page in $data.Pages) {
                if ($page.ContainsKey($id)) {
                    foreach ($advisory in $page[$id]) {
                        if ([NuGet.Versioning.VersionRange]::Parse($advisory.Versions).Satisfies($version)) {
                            [pscustomobject]@{ severity=$advisory.Severity; advisoryurl=$advisory.AdvisoryUrl }
                        }
                    }
                }
            })
            if ($advisories.Count) {
                $findings[$id]=[pscustomobject]@{ Id=$id; Context=$Context; Reason='Vulnerability'; Advisories=$advisories }
            }
        }
        return @($findings.Values)
    } catch {
        if ($script:LastFailure -and $script:LastFailure.Stage -in @('Timeout','ToolCrash')) { throw }
        $message="Keine auswertbaren Audit-Daten fuer $($Context.Project) [$($Context.Tfm)]: $($_.Exception.Message)"
        [IO.File]::AppendAllText($Log,"`n$message`n")
        $failureLog=if ($_.Exception.Data['AuditLog']) { $_.Exception.Data['AuditLog'] } else { $Log }
        [void](Failure 'AuditData' $failureLog -Detail $message)
        throw $message
    }
}

function Read-PackageDeprecation($Assets,$Scope,$Context) {
    $log=Join-Path $script:RunDir 'commands.log'
    try {
        $sources=Get-MetadataSources $Assets
        if (-not $script:DeprecationCache.ContainsKey($sources.Key)) { $script:DeprecationCache[$sources.Key]=@{} }
        $cache=$script:DeprecationCache[$sources.Key]
        $wanted=@(foreach ($id in $Context.DirectIds) {
            if ($Scope.Packages.ContainsKey($id)) { @{ Id=$id; Version=$Scope.Packages[$id] } }
        })
        foreach ($package in $wanted) {
            $key="$($package.Id)/$($package.Version)"
            if ($cache.ContainsKey($key)) { continue }
            $found=$false; $notices=@()
            foreach ($source in $sources.Packages) {
                $meta=Get-PackageMetadata $source $package.Id $package.Version
                if ($null -eq $meta) { continue }
                $found=$true
                if ($meta.ContainsKey('deprecation')) {
                    $deprecation=$meta.deprecation
                    if ($deprecation -isnot [hashtable] -or $deprecation.reasons -isnot [array] -or -not $deprecation.reasons.Count) { throw "Unvollstaendige Deprecation-Metadaten fuer $key, Quelle '$($source.Name)'." }
                    $notices+=@{ Source=$source.Name; Reasons=$deprecation.reasons; Alternative=$deprecation.alternatePackage.id; AlternativeRange=$deprecation.alternatePackage.range }
                }
            }
            if (-not $found) { throw "Keine Metadaten fuer $key. Paketquellen pruefen." }
            $cache[$key]=@{ Id=$package.Id; Version=$package.Version; Deprecated=($notices.Count -gt 0); Notices=$notices }
            [IO.File]::AppendAllText($log,"`n[Deprecation] $key : $($cache[$key].Deprecated)`n")
        }
        $deprecated=@(foreach ($package in $wanted) {
            $item=$cache["$($package.Id)/$($package.Version)"]
            if ($item.Deprecated) { $item }
        })
        return [pscustomobject]@{ Packages=$deprecated; Log=$log }
    } catch {
        $message="Deprecation-Pruefung nicht auswertbar fuer $($Context.Project): $($_.Exception.Message)"
        [IO.File]::AppendAllText($log,"`n$message`n")
        [void](Failure 'DeprecationData' $log -Detail $message)
        throw $message
    }
}

function Note([string]$Kind, [string]$Message) {
    $script:Notes.Add([pscustomobject]@{ Kind=$Kind; Message=$Message })
    Write-Host "[$Kind] $Message"
}
function Under-Root([string]$Path) {
    $p = [IO.Path]::GetFullPath($Path)
    $comparison = if ($script:IsWindowsHost) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    $prefix=$script:Root.TrimEnd([IO.Path]::DirectorySeparatorChar,[IO.Path]::AltDirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
    return $p.Equals($script:Root, $comparison) -or $p.StartsWith($prefix, $comparison)
}
function Remember-File([string]$Path) {
    $Path = [IO.Path]::GetFullPath($Path)
    if (-not (Under-Root $Path)) { throw "Datei ausserhalb SolutionRoot: $Path. Den gemeinsamen Repository-Ordner verwenden." }
    if ($script:Originals.ContainsKey($Path)) { return }
    $exists = Test-Path -LiteralPath $Path -PathType Leaf
    $bytes = if ($exists) { [IO.File]::ReadAllBytes($Path) } else { $null }
    $relative=$Path.Substring($script:Root.Length).TrimStart([IO.Path]::DirectorySeparatorChar,[IO.Path]::AltDirectorySeparatorChar)
    $backup = Join-Path $script:RunDir ('backup/' + $relative)
    if ($exists) {
        [void][IO.Directory]::CreateDirectory((Split-Path $backup))
        [IO.File]::WriteAllBytes($backup,$bytes)
    }
    $script:Originals[$Path] = @{ Exists=$exists; Bytes=$bytes; Backup=$backup }
    $manifest = @($script:Originals.GetEnumerator() | ForEach-Object {
        [pscustomobject]@{ Path=$_.Key; Existed=$_.Value.Exists; Backup=$_.Value.Backup }
    })
    [IO.File]::WriteAllText((Join-Path $script:RunDir 'backup-manifest.json'), (ConvertTo-Json -InputObject $manifest -Depth 5))
}
function Restore-Originals {
    $errors=[Collections.Generic.List[string]]::new()
    foreach ($path in $script:Originals.Keys) {
        $o=$script:Originals[$path]
        try {
            Invoke-FileRetry {
                if ($o.Exists) { [IO.File]::WriteAllBytes($path,$o.Bytes) }
                elseif ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
            }
        } catch { $errors.Add("${path}: $($_.Exception.GetBaseException().Message)") }
    }
    return $errors.ToArray()
}
function Invoke-Dotnet([string[]]$Arguments, [string]$Directory=$script:Root, [hashtable]$Environment=@{}) {
    $script:LogNumber++
    if ($Arguments[0] -eq 'build') {
        # Reuse build servers for intermediate builds; isolate final full rebuilds.
        $Arguments += '-m:1'
        if ($Arguments -contains '-t:Rebuild') { $Arguments += '--disable-build-servers' }
    }
    $log = Join-Path $script:RunDir 'commands.log'
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $script:Dotnet
    $start.WorkingDirectory = $Directory
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    foreach ($key in $Environment.Keys) { $start.EnvironmentVariables[$key]=[string]$Environment[$key] }
    $start.Arguments=(@($Arguments | ForEach-Object { Quote-NativeArgument $_ }) -join ' ')
    $label=$Arguments[0]
    if ($Arguments.Count -gt 1 -and $Arguments[0] -in @('build','restore')) { $label += ' ' + [IO.Path]::GetFileName($Arguments[1]) }
    if ($script:DiagnosticContext) { $label += " [$($script:DiagnosticContext.Config), $($script:DiagnosticContext.Tfm), RID=$($script:DiagnosticContext.Rid)]" }
    if ($Arguments[0] -eq 'build') { Write-Host "  Starte $label$(if ($Arguments -contains '-t:Rebuild') { ' (vollstaendiger Neubuild)' } else { ' (inkrementell)' })" }
    $p = [Diagnostics.Process]::new()
    $p.StartInfo = $start
    try {
        [void]$p.Start()
        $stdout = $p.StandardOutput.ReadToEndAsync()
        $stderr = $p.StandardError.ReadToEndAsync()
        $watch = [Diagnostics.Stopwatch]::StartNew()
        $nextHeartbeat = 30
        $timedOut = $false
        while (-not $p.WaitForExit(1000)) {
            if ($watch.Elapsed.TotalSeconds -gt $CommandTimeoutSeconds) {
                Stop-NativeProcessTree $p
                $timedOut = $true
                break
            }
            if ($watch.Elapsed.TotalSeconds -ge $nextHeartbeat) {
                Write-Host "  dotnet $label laeuft seit $([int]$watch.Elapsed.TotalSeconds) s ..."
                $nextHeartbeat += 30
            }
        }
        $output = $stdout.GetAwaiter().GetResult() + "`n" + $stderr.GetAwaiter().GetResult()
        $command = '& ' + ((@($script:Dotnet) + $Arguments | ForEach-Object { "'" + $_.Replace("'","''") + "'" }) -join ' ')
        [IO.File]::AppendAllText($log, "`n[Befehl $($script:LogNumber)] $command`n" + $output + "`n[Exit-Code $($p.ExitCode)]`n")
        $result = [pscustomobject]@{ Code=$p.ExitCode; Text=$output.Trim(); Log=$log; Number=$script:LogNumber; Command=$command; Directory=$Directory; Environment=$Environment }
        $script:Commands[$log]=$result
        if ($timedOut) {
            [void](Failure 'Timeout' $log -Detail "Timeout nach $CommandTimeoutSeconds Sekunden.")
            throw "Timeout nach $CommandTimeoutSeconds Sekunden: dotnet $($Arguments[0]); siehe $log"
        }
        if (Test-DotnetCrash $result) {
            [void](Failure 'ToolCrash' $log -Detail "dotnet-Prozess abgestuerzt (Exit-Code $($result.Code)). Dies ist kein Nachweis einer inkompatiblen Paketversion.")
            throw "dotnet/CLR-Absturz; SDK/Runtime pruefen. Siehe $log"
        }
        return $result
    } finally { $p.Dispose() }
}
function Test-DotnetCrash($Result) {
    if ($Result.Code -eq 0) { return $false }
    return ($Result.Code -in @(-1073741819,-1073741571,-1073740791,-2146233082,3221225477,3221225725,3221226505) -or
        $Result.Text -match '(?i)(Internal CLR error|Fatal error\.|0x80131506|0xc0000005|Segmentation fault|Stack overflow\.)')
}
function Json-Result($Result) {
    if ($Result.Code -ne 0) { throw "dotnet fehlgeschlagen ($($Result.Code)); siehe $($Result.Log)`n$($Result.Text)" }
    $start = $Result.Text.IndexOf('{')
    $end = $Result.Text.LastIndexOf('}')
    if ($start -lt 0 -or $end -lt $start) { throw "Keine JSON-Antwort: $($Result.Log)" }
    return ConvertFrom-PackageJson ($Result.Text.Substring($start,$end-$start+1))
}
function Infrastructure-Check($Result) {
    if ($Result.Text -match '\b(NU1301|NU1801|NU1900|NU1905|MSB4236|NETSDK1045)\b' -or
        $Result.Text -match '(?i)(unable to load the service index|401 \(Unauthorized\)|403 \(Forbidden\)|timed out|no space left)') {
        [void](Failure 'Infrastructure' $Result.Log)
        throw "Quelle, Audit-Daten oder SDK nicht verfuegbar. Kein Fallback auf ungepruefte Daten. Siehe $($Result.Log)"
    }
}
function Property-Args($Context,[switch]$ForRestore) {
    $a = @("-p:Configuration=$($Context.Config)")
    # A global TargetFramework on restore also retargets ProjectReferences.
    # Restore the outer project graph so a net10.0 app can keep a netstandard2.0 DTO.
    if (-not $ForRestore) { $a += "-p:TargetFramework=$($Context.Tfm)" }
    if ($Context.Rid) { $a += '-p:RuntimeIdentifier=' + $Context.Rid }
    foreach ($k in $MSBuildProperty.Keys) { $a += "-p:${k}=$($MSBuildProperty[$k])" }
    return $a
}
function Config-Args {
    if ($ConfigFile) { '--configfile'; $ConfigFile }
    if ($Interactive) { '--interactive' }
}
function Evaluate([string]$Project, [string]$Config='', [string]$Tfm='', [string]$Rid='') {
    $a = @('msbuild',$Project,'-nologo',
        '-getProperty:TargetFramework,TargetFrameworks,Configurations,RuntimeIdentifier,RuntimeIdentifiers,DirectoryPackagesPropsPath,ManagePackageVersionsCentrally,CentralPackageTransitivePinningEnabled,MSBuildToolsPath,ProjectAssetsFile,NuGetLockFilePath,RestoreConfigFile',
        '-getItem:PackageReference,PackageVersion,GlobalPackageReference,ProjectReference')
    if ($Config) { $a += "-p:Configuration=$Config" }
    if ($Tfm) { $a += "-p:TargetFramework=$Tfm" }
    if ($Rid) { $a += "-p:RuntimeIdentifier=$Rid" }
    foreach ($k in $MSBuildProperty.Keys) { $a += "-p:${k}=$($MSBuildProperty[$k])" }
    return Json-Result (Invoke-Dotnet $a (Split-Path $Project))
}
function Read-Meta($Node,[string]$Name) {
    if ($Node.HasAttribute($Name)) { return $Node.GetAttribute($Name) }
    $child = @($Node.SelectNodes("*[local-name()='$Name']"))
    if ($child.Count -gt 1 -or ($child.Count -eq 1 -and $child[0].HasAttribute('Condition'))) {
        throw "Bedingte/mehrfache Metadaten '$Name' in $($Node.OuterXml) bitte zuerst vereinfachen."
    }
    if ($child.Count) { return $child[0].InnerText }
    return ''
}
function Write-Meta($Node,[string]$Name,[string]$Value) {
    $children = @($Node.SelectNodes("*[local-name()='$Name']"))
    if ($children.Count -gt 1 -or ($children.Count -eq 1 -and $children[0].HasAttribute('Condition'))) {
        throw "Mehrdeutige Metadaten '$Name': $($Node.OuterXml)"
    }
    if ($children.Count -eq 1 -and -not $Node.HasAttribute($Name)) { $children[0].InnerText=$Value }
    else {
        foreach ($child in $children) { [void]$Node.RemoveChild($child) }
        $Node.SetAttribute($Name,$Value)
    }
}
function Remove-Meta($Node,[string]$Name) {
    $Node.RemoveAttribute($Name)
    foreach ($child in @($Node.SelectNodes("*[local-name()='$Name']"))) { [void]$Node.RemoveChild($child) }
}
function Register-Entry($Doc,$Node,[string]$Metadata='Version') {
    $script:EntryNumber++
    $key = 'entry' + $script:EntryNumber
    $id = $Node.GetAttribute('Include')
    if (-not $id) { $id=$Node.GetAttribute('Update') }
    if (-not $id -or $id -match '[;$@*?]') { throw "Dynamische Paket-ID wird nicht automatisch umgeschrieben: $($Node.OuterXml)" }
    $value = Read-Meta $Node $Metadata
    $entry = [pscustomobject]@{
        Key=$key; Id=$id; Doc=$Doc; Node=$Node; Parent=$Node.ParentNode; Metadata=$Metadata;
        Original=$value; Current=$value; Direct=$false; Visible=[Collections.Generic.List[object]]::new();
        Consumers=[Collections.Generic.List[object]]::new(); Versions=@(); Candidates=[Collections.Generic.List[string]]::new();
        CandidateCursor=0; Enabled=$true; Auto=$false; Reason=''; IsOverride=($Metadata -eq 'VersionOverride'); SettingOnly=$false; SourceEntry=$null; AdditionalRanges=[Collections.Generic.List[string]]::new()
    }
    $Node.SetAttribute('NuGetUpgradeKey',$key)
    $script:Entries[$key]=$entry
    return $entry
}
function Load-Document([string]$Path) {
    $Path=[IO.Path]::GetFullPath($Path)
    if ($script:Docs.ContainsKey($Path)) { return $script:Docs[$Path] }
    Remember-File $Path
    $xml=[xml]::new()
    $xml.PreserveWhitespace=$true
    $xml.Load($Path)
    $doc=[pscustomobject]@{ Path=$Path; Xml=$xml }
    $script:Docs[$Path]=$doc
    foreach ($node in @($xml.SelectNodes("//*[local-name()='PackageVersion' or local-name()='GlobalPackageReference' or local-name()='PackageReference']"))) {
        if ($node.HasAttribute('NuGetUpgradeKey') -or $node.HasAttribute('NuGetUpgradeRefKey')) { throw "Reservierte Upgrade-Metadaten schon vorhanden: $Path" }
        if ($node.LocalName -eq 'PackageReference') {
            $key=[guid]::NewGuid().ToString('N')
            $node.SetAttribute('NuGetUpgradeRefKey',$key)
            $script:References[$key]=[pscustomobject]@{ Doc=$doc; Node=$node }
            if (Read-Meta $node 'VersionOverride') { [void](Register-Entry $doc $node 'VersionOverride') }
        } elseif ($node.HasAttribute('Include') -or $node.HasAttribute('Update')) {
            [void](Register-Entry $doc $node)
        }
    }
    return $doc
}
function Invoke-FileRetry([scriptblock]$Operation) {
    for ($attempt=1; $attempt -le 5; $attempt++) {
        try { & $Operation; return }
        catch {
            $cause=$_.Exception.GetBaseException()
            $code=$cause.HResult -band 65535
            # Only retry known transient sharing/delete failures. Never delete the
            # destination or silently overwrite it as a fallback for File.Replace.
            if ($attempt -eq 5 -or $code -notin @(32,33,1175)) { throw }
            Start-Sleep -Milliseconds (200 * $attempt)
        }
    }
}
function Save-Documents {
    Sync-PinningSettings
    foreach ($doc in $script:Docs.Values) {
        $temp=$doc.Path + '.nuget-upgrade-' + $script:RunId + '.tmp'
        try {
            $settings=[Xml.XmlWriterSettings]::new()
            $settings.Encoding=[Text.UTF8Encoding]::new($false)
            $settings.OmitXmlDeclaration=($doc.Xml.FirstChild -isnot [Xml.XmlDeclaration])
            $settings.Indent=$false
            $writer=[Xml.XmlWriter]::Create($temp,$settings)
            try { $doc.Xml.Save($writer) } finally { $writer.Dispose() }
            if ([IO.File]::Exists($doc.Path) -and [string]::Equals([IO.File]::ReadAllText($temp),[IO.File]::ReadAllText($doc.Path),[StringComparison]::Ordinal)) { continue }
            Invoke-FileRetry {
                if ([IO.File]::Exists($doc.Path)) { [IO.File]::Replace($temp,$doc.Path,[NullString]::Value) }
                else { [IO.File]::Move($temp,$doc.Path) }
            }
        } catch {
            $cause=$_.Exception.GetBaseException()
            $message="Datei konnte nicht gespeichert werden: $($doc.Path). Tempdatei: $temp. HResult=$($cause.HResult), Code=$($cause.HResult -band 65535). $($cause.Message)"
            $script:DiagnosticContext=$null
            [void](Failure 'FileWrite' '' -Detail $message)
            throw $message
        } finally {
            if ([IO.File]::Exists($temp)) {
                try { Invoke-FileRetry { [IO.File]::Delete($temp) } }
                catch { Write-Warning "Tempdatei konnte nicht entfernt werden: $temp. $($_.Exception.Message)" }
            }
        }
    }
}
function New-CentralEntry([string]$Path,[string]$Id,[string]$Version) {
    $doc=Load-Document $Path
    # Reuse only a final, unconditional include group; never move an insertion
    # before an existing Import/Update/Remove or condition-sensitive operation.
    $group=@($doc.Xml.DocumentElement.ChildNodes | Where-Object { $_ -is [Xml.XmlElement] } | Select-Object -Last 1)
    $group=if ($group.Count) { $group[0] } else { $null }
    if (-not $group -or $group.LocalName -ne 'ItemGroup' -or $group.Attributes.Count -or
        @($group.ChildNodes | Where-Object { $_ -is [Xml.XmlElement] -and -not (Sortable-PackageNode $_) }).Count) {
        $group=$doc.Xml.CreateElement('ItemGroup',$doc.Xml.DocumentElement.NamespaceURI)
        [void]$doc.Xml.DocumentElement.AppendChild($group)
    }
    $node=$doc.Xml.CreateElement('PackageVersion',$group.NamespaceURI)
    $node.SetAttribute('Include',$Id)
    $node.SetAttribute('Version',$Version)
    [void]$group.AppendChild($node)
    return Register-Entry $doc $node
}
function Sortable-PackageNode($Node) {
    return ($Node -is [Xml.XmlElement] -and $Node.LocalName -in @('PackageVersion','GlobalPackageReference') -and
        $Node.HasAttribute('Include') -and -not $Node.HasAttribute('Update') -and -not $Node.HasAttribute('Remove') -and
        $Node.GetAttribute('Include') -match '^[A-Za-z0-9_.-]+$' -and $Node.OuterXml -notmatch '[@%]\(')
}
function Sort-PackageEntries($Document) {
    foreach ($group in @($Document.Xml.SelectNodes("//*[local-name()='ItemGroup' and not(ancestor::*[local-name()='Target'])]"))) {
        $blocks=[Collections.Generic.List[object]]::new()
        $pending=[Collections.Generic.List[Xml.XmlNode]]::new()
        # A sentinel flushes the last run. Updates, removals and other items form
        # boundaries. Leading comments travel with their package, trailing comments stay.
        foreach ($node in (@($group.ChildNodes) + @($null))) {
            if ($node -is [Xml.XmlComment] -or $node -is [Xml.XmlWhitespace] -or $node -is [Xml.XmlSignificantWhitespace]) {
                $pending.Add($node)
                continue
            }
            if (Sortable-PackageNode $node) {
                $pending.Add($node)
                $blocks.Add([pscustomobject]@{ Id=$node.GetAttribute('Include'); Order=$blocks.Count; Nodes=$pending.ToArray() })
                $pending.Clear()
                continue
            }
            $before=if ($pending.Count) { $pending[0] } else { $node }
            foreach ($block in @($blocks | Sort-Object @{ Expression={ $_.Id.ToUpperInvariant() } },Order)) {
                foreach ($part in $block.Nodes) { [void]$group.InsertBefore($part,$before) }
            }
            $blocks.Clear()
            $pending.Clear()
        }
    }
}
function Enable-Entry($Entry,[bool]$Enabled) {
    if ($Entry.SettingOnly) { $Entry.Enabled=$Enabled; return }
    if ($Enabled -and -not $Entry.Node.ParentNode) { [void]$Entry.Parent.AppendChild($Entry.Node) }
    if (-not $Enabled -and $Entry.Node.ParentNode) { [void]$Entry.Node.ParentNode.RemoveChild($Entry.Node) }
    $Entry.Enabled=$Enabled
}
function Entry-Range($Entry) {
    $ranges=[Collections.Generic.List[NuGet.Versioning.VersionRange]]::new()
    $raw=@($(if ($Entry.Original) { $Entry.Original } else { '0.0.0' })) + @($Entry.AdditionalRanges)
    foreach ($text in $raw) {
        if ($text -match '\$\(|@\(') { throw "Eigenschaftsbasierte Version fuer $($Entry.Id): $text. Keine stille Ueberschreibung." }
        $range=[NuGet.Versioning.VersionRange]::Parse($text)
        if ($range.IsFloating) {
            # Preserve stable wildcard families as real bounds. VersionRange.Satisfies alone
            # ignores Float, so treating 1.2.* as just >=1.2.0 would allow an unintended major.
            if ($text -match '^(\d+(?:\.\d+){0,2})\.\*(?:-\*)?$') {
                [int[]]$parts=$Matches[1].Split('.')
                $parts[-1]++
                $upper=(@($parts) + @(0,0,0) | Select-Object -First 3) -join '.'
                $range=[NuGet.Versioning.VersionRange]::Parse("[$($range.MinVersion.ToNormalizedString()),$upper)")
            } elseif ($text -in @('*','*-*')) {
                $range=[NuGet.Versioning.VersionRange]::Parse('0.0.0')
            } elseif ($text -match '^(\d+\.\d+\.\d+)-\*$') {
                $range=[NuGet.Versioning.VersionRange]::Parse("[$($Matches[1])]")
            } else { throw "Kein unterstuetzter stabiler Versionsbereich: $text ($($Entry.Id))." }
        }
        $ranges.Add($range)
    }
    return [NuGet.Versioning.VersionRange]::CommonSubSet($ranges)
}
function Set-EntryVersion($Entry,[string]$Version) {
    $range=Entry-Range $Entry
    $written=$Version
    if ($range.MaxVersion) {
        $max=$range.MaxVersion.ToNormalizedString()
        if ($max -eq $Version -and $range.IsMaxInclusive) { $written="[$Version]" }
        else {
            $close=if ($range.IsMaxInclusive) { ']' } else { ')' }
            $written="[$Version,$max$close"
        }
    }
    Write-Meta $Entry.Node $Entry.Metadata $written
    $Entry.Current=$Version
}
function Get-Versions($Entry) {
    if ($Entry.Original -match '\$\(|@\(') { throw "Eigenschaftsbasierte Version fuer $($Entry.Id): $($Entry.Original). Keine stille Ueberschreibung der Eigenschaft." }
    $rangeText=if ($Entry.Original) { $Entry.Original } else { '0.0.0' }
    $range=Entry-Range $Entry
    $versions=@{}
    $contexts=if ($Entry.Consumers.Count) { $Entry.Consumers } else { $Entry.Visible }
    foreach ($dir in @($contexts | ForEach-Object { Split-Path $_.Project } | Sort-Object -Unique)) {
        $cacheKey="$dir|$($Entry.Id)"
        if (-not $script:SearchCache.ContainsKey($cacheKey)) {
            $a=@('package','search',$Entry.Id,'--exact-match','--format','json') + @(Config-Args)
            $r=Invoke-Dotnet $a $dir
            Infrastructure-Check $r
            $json=Json-Result $r
            if ($json.problems.Count) { throw "Paketquellen-Suche unvollstaendig: $($r.Log)" }
            $found=@($json.searchResult | ForEach-Object { $_.packages } | Where-Object { $_.id -eq $Entry.Id } | ForEach-Object { $_.version })
            if (-not $found.Count) { throw "Keine Versionen fuer $($Entry.Id) gefunden; siehe $($r.Log)" }
            $script:SearchCache[$cacheKey]=$found
        }
        foreach ($text in $script:SearchCache[$cacheKey]) {
            $v=[NuGet.Versioning.NuGetVersion]::Parse($text)
            if (-not $v.IsPrerelease -and $range.Satisfies($v)) {
                $versions[$v.ToNormalizedString()]=$v
            }
        }
    }
    $Entry.Versions=@($versions.Values | Sort-Object -Descending | ForEach-Object { $_.ToNormalizedString() })
    if (-not $Entry.Versions.Count) { throw "Keine stabile Version innerhalb '$rangeText' fuer $($Entry.Id)." }
}
function Probe-Version($Entry,[string]$Version) {
    $contexts=if ($Entry.Consumers.Count) { $Entry.Consumers } else { $Entry.Visible }
    foreach ($ctx in $contexts) {
        $dir=Split-Path $ctx.Project
        $cacheKey="$dir|$($ctx.Tfm)|$($ctx.Rid)|$($Entry.Id)|$Version"
        if ($script:ProbeCache.ContainsKey($cacheKey)) {
            if (-not $script:ProbeCache[$cacheKey]) { return $false }
            continue
        }
        $probe=Join-Path $dir ('.nuget-upgrade-probe-' + $script:RunId)
        if (-not (Test-Path -LiteralPath $probe)) {
            [void][IO.Directory]::CreateDirectory($probe)
            $script:ProbeDirs.Add($probe)
        }
        $path=Join-Path $probe 'Probe.csproj'
        $xml=[xml]'<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup/><ItemGroup/></Project>'
        $tf=$xml.CreateElement('TargetFramework'); $tf.InnerText=$ctx.Tfm
        [void]$xml.SelectSingleNode("/Project/PropertyGroup").AppendChild($tf)
        $pr=$xml.CreateElement('PackageReference'); $pr.SetAttribute('Include',$Entry.Id); $pr.SetAttribute('Version',"[$Version]")
        [void]$xml.SelectSingleNode("/Project/ItemGroup").AppendChild($pr)
        $xml.Save($path)
        $a=@('restore',$path,'--force','--force-evaluate','--verbosity','minimal','--nologo',
            '-p:ImportDirectoryBuildProps=false','-p:ImportDirectoryBuildTargets=false',
            '-p:ImportDirectoryPackagesProps=false','-p:ManagePackageVersionsCentrally=false',
            '-p:RestorePackagesWithLockFile=false','-p:RestoreLockedMode=false','-p:NuGetAudit=false')
        if ($ctx.Rid) { $a += "-p:RuntimeIdentifier=$($ctx.Rid)" }
        foreach ($k in $MSBuildProperty.Keys) { $a += "-p:${k}=$($MSBuildProperty[$k])" }
        $a += @(Config-Args)
        $r=Invoke-Dotnet $a $dir
        Infrastructure-Check $r
        $ok=$r.Code -eq 0 -and $r.Text -notmatch '\bNU(1603|1605|1608|1701)\b'
        if (-not $ok -and $r.Text -notmatch '\bNU(110[0-9]|120[0-9]|160[358]|1701)\b') {
            throw "Probe nicht auswertbar: $($r.Log)`n$($r.Text)"
        }
        $script:ProbeCache[$cacheKey]=$ok
        if (-not $ok) { return $false }
    }
    return $true
}
function Candidate($Entry,[int]$Index) {
    if (-not $Entry.Versions.Count) { Get-Versions $Entry }
    while ($Entry.Candidates.Count -le $Index -and $Entry.CandidateCursor -lt $Entry.Versions.Count) {
        $v=$Entry.Versions[$Entry.CandidateCursor]
        $Entry.CandidateCursor++
        Write-Host "  Pruefe $($Entry.Id) $v ..."
        if (Probe-Version $Entry $v) { $Entry.Candidates.Add($v) }
        else { Note 'Incompatible' "$($Entry.Id) ${v}: NuGet-Probe fehlgeschlagen." }
    }
    if ($Entry.Candidates.Count -gt $Index) { return $Entry.Candidates[$Index] }
    return $null
}
function Initialize-ParallelCandidates($Entries) {
    if ($MaxParallel -eq 1 -or $Entries.Count -lt 2 -or $Interactive) { return }
    $state=[Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    foreach ($name in @('Convert-JsonNode','ConvertFrom-PackageJson','Quote-NativeArgument','Stop-NativeProcessTree','Invoke-Dotnet','Test-DotnetCrash','Json-Result','Infrastructure-Check','Config-Args','Entry-Range','Get-Versions','Probe-Version','Candidate','Note','Failure','Show-Failure')) {
        $definition=(Get-Item ('Function:' + $name)).Definition
        $state.Commands.Add([Management.Automation.Runspaces.SessionStateFunctionEntry]::new($name,$definition))
    }
    $pool=[RunspaceFactory]::CreateRunspacePool(1,$MaxParallel,$state,$Host)
    $jobs=[Collections.Generic.List[object]]::new()
    $worker={
        param($entry,$settings,$number)
        $ErrorActionPreference='Stop'
        $script:Root=$settings.Root; $script:Dotnet=$settings.Dotnet
        $script:RunId=$settings.RunId + '-' + $number
        $script:RunDir=Join-Path $settings.RunDir ('worker-' + $number)
        [void][IO.Directory]::CreateDirectory($script:RunDir)
        $script:IsWindowsHost=$settings.IsWindowsHost
        $ConfigFile=$settings.ConfigFile; $Interactive=$false
        $CommandTimeoutSeconds=$settings.Timeout; $MSBuildProperty=$settings.Properties
        $script:LogNumber=0; $script:Commands=@{}; $script:Entries=@{}
        $script:SearchCache=@{}; $script:ProbeCache=@{}; $script:LastFailure=$null
        $script:ProbeDirs=[Collections.Generic.List[string]]::new()
        $script:Notes=[Collections.Generic.List[object]]::new()
        $script:FailureHistory=[Collections.Generic.List[object]]::new()
        $script:ShownBuildFailures=[Collections.Generic.HashSet[string]]::new()
        $errorText=$null; $version=$null
        try { $version=Candidate $entry 0; if (-not $version) { throw "Keine kompatible stabile Version fuer $($entry.Id)." } }
        catch { $errorText=$_.Exception.Message }
        finally {
            foreach ($dir in $script:ProbeDirs) {
                try { if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction Stop } }
                catch { $errorText="Probeordner konnte nicht entfernt werden: $dir. $($_.Exception.Message)" }
            }
        }
        [pscustomobject]@{ Version=$version; Error=$errorText; Failure=$script:LastFailure; Search=$script:SearchCache; Probe=$script:ProbeCache; Notes=$script:Notes.ToArray(); Directory=$script:RunDir }
    }
    $settings=@{Root=$script:Root;Dotnet=$script:Dotnet;RunId=$script:RunId;RunDir=$script:RunDir;IsWindowsHost=$script:IsWindowsHost;ConfigFile=$ConfigFile;Timeout=$CommandTimeoutSeconds;Properties=$MSBuildProperty}
    Write-Host "Pruefe unabhaengige Paketkandidaten mit bis zu $MaxParallel parallelen Aufgaben ..."
    $resolverSuspended=$false
    try {
        if ($script:NuGetAssemblyResolver) {
            [AppDomain]::CurrentDomain.remove_AssemblyResolve($script:NuGetAssemblyResolver)
            $resolverSuspended=$true
        }
        $pool.Open()
        foreach ($entry in $Entries) {
            $ps=[PowerShell]::Create(); $ps.RunspacePool=$pool
            [void]$ps.AddScript($worker.ToString()).AddArgument($entry).AddArgument($settings).AddArgument($jobs.Count + 1)
            $jobs.Add(@{PowerShell=$ps;Handle=$ps.BeginInvoke();Entry=$entry;Number=$jobs.Count + 1})
        }
        $errors=[Collections.Generic.List[string]]::new()
        foreach ($job in $jobs) {
            try {
                $output=@($job.PowerShell.EndInvoke($job.Handle))
                if ($job.PowerShell.Streams.Error.Count -gt 0 -or $output.Count -ne 1) { throw "Parallele Pruefung fuer $($job.Entry.Id) fehlgeschlagen: $($job.PowerShell.Streams.Error -join '; ')" }
                $result=$output[0]
                $log=Join-Path $result.Directory 'commands.log'
                $mainLog=Join-Path $script:RunDir 'commands.log'
                if (Test-Path -LiteralPath $log) {
                    $text=[IO.File]::ReadAllText($log).Replace('[Befehl ',('[Befehl W' + $job.Number + '/'))
                    [IO.File]::AppendAllText($mainLog,"`n[Parallel: $($job.Entry.Id)]`n" + $text)
                }
                foreach ($key in $result.Search.Keys) { $script:SearchCache[$key]=$result.Search[$key] }
                foreach ($key in $result.Probe.Keys) { $script:ProbeCache[$key]=$result.Probe[$key] }
                foreach ($note in $result.Notes) { $script:Notes.Add($note) }
                if ($result.Error) {
                    $errors.Add($result.Error)
                    $stage=if ($result.Failure) { $result.Failure.Stage } else { 'ParallelProbe' }
                    [void](Failure $stage '' -Detail $result.Error)
                    $script:LastFailure.Log=$mainLog
                }
                # Preserve the original worker logs on failure for its exact command paths.
                if (-not $result.Error) { Remove-Item -LiteralPath $result.Directory -Recurse -Force }
            } catch { $errors.Add($_.Exception.Message); [void](Failure 'ParallelProbe' '' -Detail $_.Exception.Message) }
        }
        if ($errors.Count) { throw ($errors -join "`n") }
    } finally {
        try {
            # Drain running work before releasing the pool, so workers execute cleanup.
            foreach ($job in $jobs) {
                if (-not $job.Handle.IsCompleted) { [void]$job.Handle.AsyncWaitHandle.WaitOne() }
                $job.PowerShell.Dispose()
            }
            $pool.Close(); $pool.Dispose()
        } finally {
            if ($resolverSuspended) { [AppDomain]::CurrentDomain.add_AssemblyResolve($script:NuGetAssemblyResolver) }
        }
    }
}
function Failure([string]$Stage,[string]$Log,$Vulnerabilities=@(),[string]$Detail='') {
    $command=if ($Log -and $script:Commands.ContainsKey($Log)) { $script:Commands[$Log] } else { $null }
    if ($Stage -in @('AuditData','DeprecationData','Deprecated')) { $command=$null }
    $diagnostics=@($command.Text -split '\r?\n' | Where-Object {
        $_ -match '(?i)(\b(error|warning)\b|\b(?:CS\d{4}|FS\d{4}|BC\d+|NU\d{4}|MSB\d{4}|NETSDK\d+)\b)'
    } | ForEach-Object Trim | Select-Object -Unique -First 12)
    if ($Detail) { $diagnostics=@($Detail) + $diagnostics }
    if (-not $diagnostics.Count -and $command.Text) { $diagnostics=@($command.Text -split '\r?\n' | Where-Object { $_.Trim() } | Select-Object -Last 8) }
    $hints=switch -Regex ($Stage) {
        'FileWrite' { 'Die genannte Datei auf Schreibschutz, Schreib-/Loeschrechte und Sperren durch IDE, Build, Synchronisation oder Virenscanner pruefen. Kein erzwungenes Loeschen der Zieldatei.'; break }
        'Build' { 'Compilerfehler im genannten Projekt beheben. Bei geaenderten Paket-APIs den Code migrieren oder im zentralen Versionsbereich eine getestete Obergrenze setzen; danach erneut ausfuehren.'; break }
        'Restore|Dependency|Graph' { 'Die genannten Paketabhaengigkeiten und Versionsgrenzen gemeinsam abstimmen. Bei NU1202 ein zum TargetFramework passendes Paket waehlen; bei NU1605/NU1608 Elternpaket und Pin pruefen.'; break }
        'AuditOrMinimum' { 'Betroffene Elternpakete aktualisieren oder eine sichere Version innerhalb ihrer Abhaengigkeitsgrenzen bereitstellen. Falls kein sicherer Kandidat existiert, Paket ersetzen; das Skript erzwingt keinen inkompatiblen Sicherheits-Pin.'; break }
        'ToolCrash' { 'dotnet --info und global.json pruefen. Das verwendete .NET SDK/Runtime auf einen aktuellen unterstuetzten Patchstand aktualisieren oder reparieren. Ein Prozessabsturz wird nicht durch Paket-Downgrades behoben; das Log enthaelt den betroffenen Befehl.'; break }
        'DeprecationData' { 'Paketquelle, Anmeldung und Metadaten fuer die genannte exakte Paketversion pruefen; die Deprecation-Pruefung darf nicht uebersprungen werden.'; break }
        'Deprecated' { 'Das abgeloeste direkte Paket durch den vom Herausgeber genannten Nachfolger ersetzen oder eine nicht abgeloeste Version im erlaubten Bereich verwenden.'; break }
        'ValidationScript' { 'Die Ausgabe der eigenen Validierung pruefen, fehlgeschlagene Tests korrigieren und das Skript mit derselben ValidationScript erneut starten.'; break }
        'AuditData' { 'Die konkret gemeldete Audit-Quelle bzw. Antwort im Log pruefen: NuGet.Config (auditSources), Erreichbarkeit, Anmeldung und Datenseiten.'; break }
        'Infrastructure' { 'NuGet.Config, Paket-/Audit-Quellen, Anmeldung und Netzwerk pruefen. Bei SDK-Fehlern das in global.json geforderte SDK installieren. Anschliessend erneut ausfuehren.'; break }
        'Timeout' { 'Den protokollierten Befehl und die Erreichbarkeit der Paketquellen pruefen. Bei nachweislich langsamem Build CommandTimeoutSeconds erhoehen.'; break }
        default { 'Die erste konkrete Fehlermeldung im Befehlslog korrigieren und das Skript erneut starten.' }
    }
    $context=if ($script:DiagnosticContext) { $script:DiagnosticContext | Select-Object Project,Config,Tfm,Rid } else { $null }
    $issues=@($Vulnerabilities | ForEach-Object {
        [pscustomobject]@{ Package=$_.Id; Reason=$_.Reason; Project=$_.Context.Project; Framework=$_.Context.Tfm; Advisories=@($_.Advisories) }
    })
    $script:LastFailure=[pscustomobject]@{
        Success=$false; Stage=$Stage; Log=$Log; Vulnerabilities=@($Vulnerabilities);
        Context=$context; Diagnostics=$diagnostics; NextSteps=@($hints); Issues=$issues;
        Command=$command.Command; CommandNumber=$command.Number; WorkingDirectory=$command.Directory; CommandEnvironment=$command.Environment;
        AttemptedPackages=@($script:Entries.Values | Where-Object { $_.Enabled } | Sort-Object Id,Key | ForEach-Object {
            [pscustomobject]@{ Package=$_.Id; Version=$_.Current; File=$_.Doc.Path }
        })
    }
    $script:FailureHistory.Add(($script:LastFailure | Select-Object * -ExcludeProperty Vulnerabilities))
    if ($Stage -match 'Build') {
        $key=($context.Project + '|' + $context.Config + '|' + ($diagnostics -join '|'))
        if ($script:ShownBuildFailures.Add($key)) { Show-Failure $script:LastFailure }
    }
    return $script:LastFailure
}
function Show-Failure($Result) {
    if (-not $Result) { return }
    Write-Host "Pruefschritt: $($Result.Stage)"
    if ($Result.Context) { Write-Host "Projekt: $($Result.Context.Project) | $($Result.Context.Config) | $($Result.Context.Tfm) | RID: $($Result.Context.Rid)" }
    foreach ($line in $Result.Diagnostics) { Write-Host "  $line" }
    foreach ($issue in $Result.Issues) {
        Write-Host "  $($issue.Package): $($issue.Reason), $($issue.Project), $($issue.Framework)"
        foreach ($advisory in $issue.Advisories) { Write-Host "    $($advisory.severity): $($advisory.advisoryurl)" }
    }
    foreach ($hint in $Result.NextSteps) { Write-Host "Manueller Eingriff: $hint" }
    if ($Result.Log) {
        $position=if ($Result.CommandNumber) { " (Befehl $($Result.CommandNumber))" } else { '' }
        Write-Host "Vollstaendiges Befehlslog: $($Result.Log)$position"
    }
    if ($Result.Command) { Write-Host "Befehl der fehlgeschlagenen Pruefung (getestete Versionen siehe report.json):`n  $($Result.Command)" }
}
function Check-State([switch]$FullRebuild) {
    $script:LastFailure=$null
    $script:Graphs=@{}
    $script:AuditScopes=@{}
    $vulnerabilities=[Collections.Generic.List[object]]::new()
    foreach ($ctx in $script:Contexts) {
        $script:DiagnosticContext=$ctx
        $a=@('restore',$ctx.Project,'--force','--force-evaluate','--nologo','--verbosity','minimal',
            '-p:RestoreLockedMode=false','-p:NuGetAudit=true','-p:NuGetAuditMode=all','-p:NuGetAuditLevel=low','-p:NoWarn=')
        $r=Invoke-Dotnet ($a + @(Property-Args $ctx -ForRestore) + @(Config-Args)) (Split-Path $ctx.Project)
        Infrastructure-Check $r
        # Audit warnings are assessed separately below, including projects with warnings-as-errors.
        if ($r.Code -ne 0 -or $r.Text -match '\bNU(1603|1605|1608|1701)\b') {
            if ($r.Text -notmatch '\bNU190[1-4]\b' -or $r.Text -match '\b(?:NU(?:110\d|120\d|160\d|1701)|MSB\d{4}|NETSDK\d+)\b') {
                return Failure 'Restore' $r.Log
            }
        }
        if (-not (Test-Path -LiteralPath $ctx.Assets)) { throw "Kein aktuelles Restore-Ergebnis: $($ctx.Assets)" }
        $assets=ConvertFrom-PackageJson ([IO.File]::ReadAllText($ctx.Assets))
        $scope=Get-PackageAuditScope $assets $ctx
        $packages=$scope.Packages
        $script:Graphs[$ctx.Key]=$packages
        $script:AuditScopes[$ctx.Key]=[pscustomobject]@{
            Project=$ctx.Project; Config=$ctx.Config; Tfm=$ctx.Tfm; Rid=$ctx.Rid;
            Skipped=($scope.AuditPackages.Count -eq 0);
            Reason=$(if ($scope.AuditPackages.Count) { 'ApplicationPackages' } elseif ($packages.Count) { 'OnlyImplicitSdkPackages' } else { 'NoNuGetPackages' });
            Packages=@($scope.AuditPackages.Keys | Sort-Object)
        }
        # Validate graph closure and upper bounds too. A successful native restore alone
        # must not hide a missing dependency or a centrally pinned version outside its range.
        foreach ($targetName in $assets.targets.Keys) {
            $target=$assets.targets[$targetName]
            $resolved=@{}
            foreach ($name in $target.Keys) { $parts=$name.Split('/'); $resolved[$parts[0]]=$parts[1] }
            $frameworkName=$targetName.Split('/')[0]
            $pruned=$assets.project.frameworks[$frameworkName].packagesToPrune
            foreach ($lib in $target.Values) {
                foreach ($id in $lib.dependencies.Keys) {
                    if (-not $resolved.ContainsKey($id)) {
                        if ($pruned -and $pruned.ContainsKey($id)) {
                            $required=[NuGet.Versioning.VersionRange]::Parse($lib.dependencies[$id])
                            $provided=[NuGet.Versioning.VersionRange]::Parse($pruned[$id])
                            if (-not $required.MinVersion -or -not $provided.MaxVersion -or
                                $required.MinVersion.CompareTo($provided.MaxVersion) -lt 0 -or
                                ($required.MinVersion.Equals($provided.MaxVersion) -and $required.IsMinInclusive -and $provided.IsMaxInclusive)) { continue }
                        }
                        return Failure 'IncompleteDependencyGraph' $r.Log -Detail "Abhaengigkeit $id fehlt im Ziel $targetName; angefordert: $($lib.dependencies[$id])."
                    }
                    $constraint=[NuGet.Versioning.VersionRange]::Parse($lib.dependencies[$id])
                    if (-not $constraint.Satisfies([NuGet.Versioning.NuGetVersion]::Parse($resolved[$id]))) {
                        return Failure 'DependencyRange' $r.Log -Detail "$id $($resolved[$id]) liegt ausserhalb $($lib.dependencies[$id]) im Ziel $targetName."
                    }
                }
            }
        }
        foreach ($id in $MinimumTransitiveVersion.Keys) {
            if ($packages.ContainsKey($id) -and
                [NuGet.Versioning.NuGetVersion]::Parse($packages[$id]).CompareTo([NuGet.Versioning.NuGetVersion]::Parse($MinimumTransitiveVersion[$id])) -lt 0) {
                $vulnerabilities.Add([pscustomobject]@{ Id=$id; Context=$ctx; Reason='MinimumVersion' })
            }
        }
        if (-not $scope.AuditPackages.Count) {
            if ($script:AuditSkippedContexts.Add($ctx.Key)) {
                Note 'AuditSkipped' "$($ctx.Project) [$($ctx.Config), $($ctx.Tfm)]: keine expliziten oder ueber Projektverweise eingebrachten NuGet-Pakete; nur Projekt-/SDK-Referenzen. Build bleibt aktiv."
            }
        } else {
            # Audit and deprecation read the restored identities directly; no separate
            # MSBuild project evaluation via 'dotnet package list' is needed.
            foreach ($finding in @(Read-PackageAudit $assets $scope $ctx $r.Log)) {
                $vulnerabilities.Add($finding)
            }
            if ($vulnerabilities.Count) { continue }
            $deprecated=Read-PackageDeprecation $assets $scope $ctx
            if ($deprecated.Packages.Count) {
                $details=@($deprecated.Packages | ForEach-Object {
                    "$($_.Id) $($_.Version): " + (($_.Notices | ForEach-Object {
                        ($_.Reasons -join ', ') + $(if ($_.Alternative) { "; Alternative: $($_.Alternative) $($_.AlternativeRange)" })
                    }) -join '; ')
                }) -join "`n"
                return Failure 'Deprecated' $deprecated.Log -Detail $details
            }
        }
        if ($vulnerabilities.Count) { continue }
        $b=Invoke-Dotnet (@('build',$ctx.Project,'--no-restore','--nologo','--verbosity','minimal') + $(if ($FullRebuild) { @('-t:Rebuild') } else { @() }) + @(Property-Args $ctx)) (Split-Path $ctx.Project)
        Infrastructure-Check $b
        if ($b.Code -ne 0) { return Failure 'Build' $b.Log }
    }
    if ($vulnerabilities.Count) { return Failure 'AuditOrMinimum' '' $vulnerabilities.ToArray() }
    if ($ValidationScript) {
        $complete=Finalize-Assets
        if (-not $complete.Success) { return $complete }
        try {
            $script:DiagnosticContext=$null
            $global:LASTEXITCODE=0
            & $ValidationScript $script:Root | Out-Host
            if ($global:LASTEXITCODE -ne 0) { throw "Validierung lieferte Exit-Code $global:LASTEXITCODE" }
        }
        catch { Note 'ValidationFailed' $_.Exception.Message; return Failure 'ValidationScript' '' -Detail $_.Exception.Message }
    }
    return [pscustomobject]@{ Success=$true; Stage='OK'; Log=''; Vulnerabilities=@() }
}
function Enable-Pinning($Entry) {
    # Add a default only; an explicit project-level false is detected before accepting a pin.
    $doc=$Entry.Doc
    if ($script:PinningNodes.ContainsKey($doc.Path)) { return }
    $existing=@($doc.Xml.SelectNodes("/*/*[local-name()='PropertyGroup' and not(@Condition)]/*[local-name()='CentralPackageTransitivePinningEnabled' and not(@Condition)]"))
    if ($existing.Count -and $existing[-1].InnerText -eq 'true') { return }
    $pg=$doc.Xml.CreateElement('PropertyGroup',$doc.Xml.DocumentElement.NamespaceURI)
    $property=$doc.Xml.CreateElement('CentralPackageTransitivePinningEnabled',$pg.NamespaceURI)
    $property.InnerText='true'
    [void]$pg.AppendChild($property)
    [void]$doc.Xml.DocumentElement.AppendChild($pg)
    $script:PinningNodes[$doc.Path]=$pg
}
function Sync-PinningSettings {
    foreach ($pin in $script:Pins | Where-Object { $_.Enabled }) { Enable-Pinning $pin }
    foreach ($path in @($script:PinningNodes.Keys)) {
        if (-not @($script:Pins | Where-Object { $_.Enabled -and $_.Doc.Path -eq $path }).Count) {
            $node=$script:PinningNodes[$path]
            if ($node.ParentNode) { [void]$node.ParentNode.RemoveChild($node) }
            $script:PinningNodes.Remove($path)
        }
    }
}
function New-SettingPin($Source) {
    # The package is direct in another consumer of this central file. Never add a duplicate
    # PackageVersion or remove its direct declaration just to control transitive pinning.
    return [pscustomobject]@{
        Key=('setting-' + $Source.Key); Id=$Source.Id; Doc=$Source.Doc; Original=$Source.Original;
        Current=$Source.Current; Enabled=$false; Auto=$true; SettingOnly=$true; SourceEntry=$Source;
        Visible=$Source.Visible; Reason=''; Candidates=[Collections.Generic.List[string]]::new()
    }
}
function Try-WithPins($Initial,$Pins) {
    if ($Initial.Success) { return $Initial }
    $eligible=[Collections.Generic.List[object]]::new()
    foreach ($pin in $Pins) {
        $present=$false
        $stale=$false
        foreach ($ctx in $pin.Visible) {
            $graph=$script:Graphs[$ctx.Key]
            if ($graph -and $graph.ContainsKey($pin.Id)) {
                $present=$true
                $pv=$null
                if (-not [NuGet.Versioning.NuGetVersion]::TryParse($pin.Original,[ref]$pv)) { continue }
                if ($pv.CompareTo([NuGet.Versioning.NuGetVersion]::Parse($graph[$pin.Id])) -lt 0) { $stale=$true }
            }
        }
        if ($present -and -not $stale) { $eligible.Add($pin) }
    }
    foreach ($v in $Initial.Vulnerabilities) {
        $ctx=$v.Context
        # A vulnerable direct reference must be solved by another direct-version combination.
        if ($ctx.DirectIds.Contains($v.Id)) { return $Initial }
        $pin=@($Pins | Where-Object { $_.Id -eq $v.Id -and ($_.Doc.Path -eq $ctx.Central -or @($_.Visible | Where-Object { $_.Key -eq $ctx.Key }).Count) } | Select-Object -First 1)
        if ($pin.Count) { $pin=$pin[0] }
        else {
            $existingDirect=@($script:Entries.Values | Where-Object {
                $_.Direct -and -not $_.IsOverride -and $_.Id -eq $v.Id -and @($_.Visible | Where-Object { $_.Key -eq $ctx.Key }).Count
            } | Select-Object -First 1)
            if ($existingDirect.Count) { $pin=New-SettingPin $existingDirect[0] }
            else {
                $pin=New-CentralEntry $ctx.Central $v.Id '0.0.0'
                $pin.Auto=$true
                foreach ($consumer in $script:Contexts | Where-Object { $_.Central -eq $ctx.Central }) { $pin.Visible.Add($consumer) }
            }
            $Pins.Add($pin)
        }
        if (-not @($pin.Visible | Where-Object { $_.Key -eq $ctx.Key }).Count) { $pin.Visible.Add($ctx) }
        if ($pin.SettingOnly) { $pin.Current=$pin.SourceEntry.Current }
        else {
            if ($MinimumTransitiveVersion.ContainsKey($v.Id)) { $pin.Original=[string]$MinimumTransitiveVersion[$v.Id] }
            $latest=Candidate $pin 0
            if (-not $latest) { return $Initial }
            Set-EntryVersion $pin $latest
        }
        $pin.Reason=$v.Reason
        if (-not $eligible.Contains($pin)) { $eligible.Add($pin) }
    }
    if (-not $eligible.Count) { return $Initial }
    foreach ($pin in $eligible) {
        Enable-Entry $pin $true
        Enable-Pinning $pin
    }
    Save-Documents
    foreach ($pin in $eligible) {
        foreach ($ctx in $pin.Visible) {
            $ev=Evaluate $ctx.Project $ctx.Config $ctx.Tfm $ctx.Rid
            if ($ev.Properties.CentralPackageTransitivePinningEnabled -ne 'true') {
                throw "Pin fuer $($pin.Id) kann in $($ctx.Project) nicht wirken: CentralPackageTransitivePinningEnabled wird dort deaktiviert."
            }
        }
    }
    $checked=Check-State
    if ($checked.Success) { return $checked }
    # A security fix may have several compatible versions; the newest can violate a
    # parent's upper bound. Try older safe candidates before rejecting the direct updates.
    $adjustable=@($eligible | Where-Object { $_.Auto -and -not $_.SettingOnly })
    if (-not $adjustable.Count) { return $checked }
    $queue=[Collections.Generic.Queue[object]]::new()
    $queue.Enqueue([int[]]::new($adjustable.Count))
    $seen=[Collections.Generic.HashSet[string]]::new()
    $tries=0
    while ($queue.Count -and $tries -lt $MaxCombinations) {
        [int[]]$state=$queue.Dequeue()
        if (-not $seen.Add(($state -join ','))) { continue }
        $tries++
        for ($i=0; $i -lt $adjustable.Count; $i++) { Set-EntryVersion $adjustable[$i] $adjustable[$i].Candidates[$state[$i]] }
        Save-Documents
        $checked=Check-State
        if ($checked.Success) { return $checked }
        for ($i=0; $i -lt $adjustable.Count; $i++) {
            $next=[int[]]$state.Clone(); $next[$i]++
            if (-not $seen.Contains(($next -join ',')) -and (Candidate $adjustable[$i] $next[$i])) { $queue.Enqueue($next) }
        }
    }
    return $checked
}
function Finalize-Assets {
    # Restore the outer project again: a last inner-TFM/RID restore must not leave
    # project.assets.json usable for just one target of a multitargeted project.
    foreach ($group in @($script:Contexts | Group-Object Project,Config)) {
        $ctx=$group.Group[0]
        $script:DiagnosticContext=[pscustomobject]@{ Project=$ctx.Project; Config=$ctx.Config; Tfm='Alle Projekt-Frameworks'; Rid='Alle konfigurierten RIDs' }
        $properties=@("-p:Configuration=$($ctx.Config)")
        foreach ($k in $MSBuildProperty.Keys) { $properties += "-p:${k}=$($MSBuildProperty[$k])" }
        $rids=@($group.Group.Rid | Where-Object { $_ } | Sort-Object -Unique)
        $ridArgs=if ($rids.Count) { @("-p:RuntimeIdentifiers=$($rids -join '%3B')") } else { @() }
        $r=Invoke-Dotnet (@('restore',$ctx.Project,'--force','--force-evaluate','--nologo','--verbosity','minimal',
            '-p:RestoreLockedMode=false','-p:NuGetAudit=true','-p:NuGetAuditMode=all','-p:NuGetAuditLevel=low','-p:NoWarn=') + $properties + $ridArgs + @(Config-Args)) (Split-Path $ctx.Project)
        Infrastructure-Check $r
        if ($r.Code -ne 0 -or $r.Text -match '\bNU(1603|1605|1608|1701|190[1-4])\b') { return Failure 'FinalRestore' $r.Log }
        $b=Invoke-Dotnet (@('build',$ctx.Project,'--no-restore','--nologo','--verbosity','minimal') + $properties) (Split-Path $ctx.Project)
        Infrastructure-Check $b
        if ($b.Code -ne 0) { return Failure 'FinalBuild' $b.Log }
    }
    return [pscustomobject]@{ Success=$true; Stage='OK'; Log=''; Vulnerabilities=@() }
}

try {
    if ($NoRestoreBuild) { throw '-NoRestoreBuild ist fuer sichere Bereinigung nicht erlaubt. Restore, Audit und Build sind verpflichtend.' }
    $script:Root=[IO.Path]::GetFullPath((Resolve-Path -LiteralPath $SolutionRoot).ProviderPath)
    if ($script:Root.Length -gt [IO.Path]::GetPathRoot($script:Root).Length) {
        $script:Root=$script:Root.TrimEnd([IO.Path]::DirectorySeparatorChar,[IO.Path]::AltDirectorySeparatorChar)
    }
    if (-not (Test-Path -LiteralPath $script:Root -PathType Container)) { throw 'SolutionRoot muss ein Repository-Ordner sein.' }
    if ($ConfigFile) { $ConfigFile=(Resolve-Path -LiteralPath $ConfigFile).Path }
    foreach ($key in $MSBuildProperty.Keys) {
        if ($key -match '^(TargetFrameworks?|Configuration|RuntimeIdentifiers?|NuGetAudit.*|NoWarn|RestoreLockedMode|ManagePackageVersionsCentrally|ImportDirectory.*)$' -or
            $key -notmatch '^\w+$' -or [string]$MSBuildProperty[$key] -match '[;,\r\n]') { throw "Nicht erlaubte MSBuildProperty: $key. Dedizierte Parameter verwenden." }
    }
    $script:Dotnet=@(Get-Command dotnet -CommandType Application -ErrorAction Stop)[0].Source
    $script:RunId=[guid]::NewGuid().ToString('N')
    $WorkFolder=$ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($WorkFolder)
    if (Under-Root $WorkFolder) { throw 'WorkFolder muss ausserhalb von SolutionRoot liegen, damit keine Arbeitsdateien in der Solution verbleiben.' }
    $script:RunDir=Join-Path ([IO.Path]::GetFullPath($WorkFolder)) ('nuget-upgrade-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + $script:RunId.Substring(0,8))
    [void][IO.Directory]::CreateDirectory($script:RunDir)
    $lockPath=Join-Path $script:Root '.nuget-upgrade.lock'
    $script:Lock=[IO.File]::Open($lockPath,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    $script:LockAcquired=$true
    $env:DOTNET_CLI_UI_LANGUAGE='en-US'
    $env:DOTNET_NOLOGO='1'
    $sdk=Invoke-Dotnet @('--version')
    if ($sdk.Code -ne 0 -or $sdk.Text -notmatch '^(\d+)\.' -or [int]$Matches[1] -lt 10) { throw '.NET SDK 10+ wird benoetigt; auch global.json pruefen.' }
    $script:SdkMajor=[int]$Matches[1]
    [void](Invoke-Dotnet @('--info'))
    $files=@(Get-ChildItem -LiteralPath $script:Root -Recurse -File | Where-Object {
        $_.FullName.Substring($script:Root.Length) -notmatch '[/\\](?:bin|obj|node_modules|packages|\.git|\.vs|\.tools|\.nuget-upgrade[^/\\]*)[/\\]'
    })
    $projects=@($files | Where-Object { $_.Extension -in @('.csproj','.fsproj','.vbproj') } | Sort-Object FullName)
    if (-not $projects.Count) { throw 'Keine Projekte gefunden.' }
    $first=Evaluate $projects[0].FullName
    Initialize-NuGetVersioning $first.Properties.MSBuildToolsPath -Desktop:($PSVersionTable.PSEdition -eq 'Desktop')
    foreach ($id in $MinimumTransitiveVersion.Keys) { [void][NuGet.Versioning.NuGetVersion]::Parse($MinimumTransitiveVersion[$id]) }
    # Load local reference declarations; items from SDK/packages remain untouched.
    foreach ($file in $files | Where-Object { $_.Extension -in @('.csproj','.fsproj','.vbproj','.props','.targets') }) {
        $text=[IO.File]::ReadAllText($file.FullName)
        if ($text -match '<(?:\w+:)?(?:PackageReference|PackageVersion|GlobalPackageReference)\b') { [void](Load-Document $file.FullName) }
    }
    Save-Documents
    foreach ($project in $projects) {
        $outer=Evaluate $project.FullName
        $configs=if ($Configuration.Count) { $Configuration } elseif ($outer.Properties.Configurations) { $outer.Properties.Configurations.Split(';') } else { @('Debug','Release') }
        foreach ($config in @($configs | Sort-Object -Unique)) {
            $ev=Evaluate $project.FullName $config
            $frameworks=if ($ev.Properties.TargetFrameworks) { $ev.Properties.TargetFrameworks.Split(';') } else { @($ev.Properties.TargetFramework) }
            if (-not $frameworks[0]) { throw "Kein SDK-TargetFramework: $($project.FullName)" }
            foreach ($tfm in $frameworks) {
                $tfmEv=Evaluate $project.FullName $config $tfm
                $rids=@('') + @($RuntimeIdentifier) + @($tfmEv.Properties.RuntimeIdentifier) + @(([string]$tfmEv.Properties.RuntimeIdentifiers).Split(';'))
                foreach ($rid in @($rids | Sort-Object -Unique)) {
                    $e=Evaluate $project.FullName $config $tfm $rid
                    if ($e.Properties.ManagePackageVersionsCentrally -ne 'true' -or -not $e.Properties.DirectoryPackagesPropsPath) {
                        throw "CPM muss fuer jedes Projekt aktiviert sein: $($project.FullName). Keine automatische Umstellung fremder Projektstrukturen."
                    }
                    $central=[IO.Path]::GetFullPath($e.Properties.DirectoryPackagesPropsPath)
                    if (-not (Under-Root $central)) { throw "Zentrale Datei ausserhalb SolutionRoot: $central. Root hoeher ansetzen." }
                    [void](Load-Document $central)
                    foreach ($ref in $e.Items.ProjectReference) {
                        if (-not (Under-Root $ref.FullPath)) { throw "Projektverweis ausserhalb SolutionRoot: $($ref.FullPath)" }
                    }
                    if ($e.Properties.RestoreConfigFile -and -not $ConfigFile) { throw "RestoreConfigFile ist projektspezifisch. Dieselbe Datei explizit mit -ConfigFile angeben: $($e.Properties.RestoreConfigFile)" }
                    $lockFile=if ($e.Properties.NuGetLockFilePath) { $e.Properties.NuGetLockFilePath } else { 'packages.lock.json' }
                    if (-not [IO.Path]::IsPathRooted($lockFile)) { $lockFile=Join-Path $project.DirectoryName $lockFile }
                    Remember-File $lockFile
                    $ctx=[pscustomobject]@{ Key="$($project.FullName)|$config|$tfm|$rid"; Project=$project.FullName; Config=$config; Tfm=$tfm; Rid=$rid;
                        Central=$central; Assets=$e.Properties.ProjectAssetsFile; DirectIds=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase) }
                    $script:Contexts.Add($ctx)
                }
            }
        }
    }
    Save-Documents
    # Migrate invalid local Version metadata to the appropriate central file, even without an update.
    foreach ($ctx in $script:Contexts) {
        $e=Evaluate $ctx.Project $ctx.Config $ctx.Tfm $ctx.Rid
        foreach ($ref in $e.Items.PackageReference) {
            if ($ref.IsImplicitlyDefined -eq 'true') { continue }
            $centralItems=@($e.Items.PackageVersion | Where-Object { $_.Identity -eq $ref.Identity })
            if ($centralItems.Count -gt 1) { throw "Doppelte effektive PackageVersion: $($ref.Identity) in $($ctx.Project)" }
            if (-not $centralItems.Count) {
                [void](New-CentralEntry $ctx.Central $ref.Identity $(if ($ref.Version) { $ref.Version } else { '0.0.0' }))
                Save-Documents
                $e=Evaluate $ctx.Project $ctx.Config $ctx.Tfm $ctx.Rid
            }
            if ($ref.Version) {
                $source=$script:References[$ref.NuGetUpgradeRefKey]
                if (-not $source -or -not (Read-Meta $source.Node 'Version')) { throw "Version wird indirekt gesetzt: $($ref.Identity). Keine sichere automatische Migration." }
                $pv=@($e.Items.PackageVersion | Where-Object { $_.Identity -eq $ref.Identity })
                if ($pv.Count -eq 1 -and -not $ref.VersionOverride) {
                    $script:Entries[$pv[0].NuGetUpgradeKey].AdditionalRanges.Add([string]$ref.Version)
                }
                Remove-Meta $source.Node 'Version'
                Note 'Centralized' "$($ref.Identity): lokale Version entfernt."
                Save-Documents
            }
        }
    }
    # Build the evaluated reference inventory, including imports and conditional central versions.
    foreach ($ctx in $script:Contexts) {
        $e=Evaluate $ctx.Project $ctx.Config $ctx.Tfm $ctx.Rid
        $map=@{}
        foreach ($pv in $e.Items.PackageVersion) {
            $entry=$script:Entries[$pv.NuGetUpgradeKey]
            if (-not $entry) { throw "Nicht zuordenbare/importierte PackageVersion: $($pv.Identity) in $($ctx.Project). Alle Definitionsdateien muessen in SolutionRoot liegen." }
            if ($map.ContainsKey($pv.Identity)) { throw "Doppelte effektive PackageVersion: $($pv.Identity)" }
            $map[$pv.Identity]=$entry
            if (-not (Read-Meta $entry.Node $entry.Metadata) -and $pv.Version) {
                if (-not $entry.Original) { $entry.Original=$pv.Version; $entry.Current=$pv.Version }
                else { $entry.AdditionalRanges.Add([string]$pv.Version) }
            }
            $entry.Visible.Add($ctx)
        }
        foreach ($ref in $e.Items.PackageReference) {
            if ($ref.IsImplicitlyDefined -eq 'true') { continue }
            [void]$ctx.DirectIds.Add($ref.Identity)
            $entry=$map[$ref.Identity]
            if ($ref.VersionOverride) {
                $override=$script:Entries[$ref.NuGetUpgradeKey]
                if (-not $override -or -not $override.IsOverride) { throw "Nicht zuordenbares VersionOverride: $($ref.Identity)" }
                # Preserve the required central declaration; update the explicit override separately.
                if ($entry) { $entry.Direct=$true; $entry.Consumers.Add($ctx) }
                $entry=$override
            }
            if (-not $entry) { throw "Zentrale Version fehlt: $($ref.Identity)" }
            $entry.Direct=$true
            $entry.Consumers.Add($ctx)
        }
    }
    $direct=@($script:Entries.Values | Where-Object { $_.Direct } | Sort-Object Id,Key)
    $pins=$script:Pins
    foreach ($entry in $script:Entries.Values) {
        if ($entry.Direct) { continue }
        if (-not $entry.Visible.Count -or $entry.IsOverride) {
            Note 'Preserved' "$($entry.Id): in der ausgewaehlten Build-Matrix nicht ausgewertet; unveraendert beibehalten."
            continue
        }
        # A reference active only in an untested condition must not be deleted as an orphan.
        $raw=@($script:References.Values | Where-Object {
            $_.Node.GetAttribute('Include') -eq $entry.Id -or $_.Node.GetAttribute('Update') -eq $entry.Id
        })
        if ($raw.Count) {
            Note 'Preserved' "$($entry.Id): deklarierter, aber nicht aktiver PackageReference; beibehalten."
            continue
        }
        $pins.Add($entry)
        Enable-Entry $entry $false
    }
    Write-Host "Pruefe $($direct.Count) direkte zentrale Eintraege fuer $($script:Contexts.Count) Projekt-Kontexte."
    Initialize-ParallelCandidates $direct
    foreach ($entry in $direct) {
        $v=Candidate $entry 0
        if (-not $v) { throw "Keine kompatible stabile Version fuer $($entry.Id)." }
        Set-EntryVersion $entry $v
    }
    # Breadth-first search starts with all newest candidates, so coupled package updates work.
    # It never silently claims an optimum when the configured search budget is exhausted.
    $queue=[Collections.Generic.Queue[object]]::new()
    $queue.Enqueue([int[]]::new($direct.Count))
    $seen=[Collections.Generic.HashSet[string]]::new()
    $success=$false
    $attempt=0
    $last=$null
    while ($queue.Count -and $attempt -lt $MaxCombinations) {
        [int[]]$state=$queue.Dequeue()
        if (-not $seen.Add(($state -join ','))) { continue }
        $attempt++
        foreach ($pin in $pins) { Enable-Entry $pin $false }
        for ($i=0; $i -lt $direct.Count; $i++) { Set-EntryVersion $direct[$i] $direct[$i].Candidates[$state[$i]] }
        Save-Documents
        Write-Host "Validiere Versionskombination $attempt ..."
        $last=Check-State
        if (-not $last.Success) { $last=Try-WithPins $last $pins }
        if ($last.Success) { $success=$true; break }
        $script:RejectedAttempts.Add(($last | Select-Object * -ExcludeProperty Vulnerabilities))
        Note 'Rejected' "Kombination ${attempt}: $($last.Stage); $($last.Log)"
        if ($last.Diagnostics.Count) { Write-Host "  $($last.Diagnostics[0])" }
        if ($attempt -ge $MaxCombinations) { break }
        for ($i=0; $i -lt $direct.Count; $i++) {
            $next=[int[]]$state.Clone(); $next[$i]++
            if ($seen.Contains(($next -join ','))) { continue }
            if (Candidate $direct[$i] $next[$i]) { $queue.Enqueue($next) }
        }
    }
    if (-not $success) {
        $script:LastFailure=$last
        throw "Keine validierte Kombination nach $attempt Versuchen (Limit: $MaxCombinations). Letzter Fehler: $($last.Stage)."
    }
    # Existing pins are updated only after a fully valid baseline exists.
    foreach ($pin in @($pins | Where-Object { $_.Enabled -and -not $_.SettingOnly } | Sort-Object Id,Key)) {
        $baseline=$pin.Current
        $index=0
        while ($true) {
            $candidate=Candidate $pin $index
            if (-not $candidate) { break }
            # This phase only improves an already validated baseline. Rechecking that
            # same version or downgrading below it cannot be an upgrade.
            if ([NuGet.Versioning.NuGetVersion]::Parse($candidate).CompareTo([NuGet.Versioning.NuGetVersion]::Parse($baseline)) -le 0) { break }
            Set-EntryVersion $pin $candidate
            Save-Documents
            $checked=Check-State
            if ($checked.Success) { break }
            Note 'RejectedPinVersion' "$($pin.Id) ${candidate}: $($checked.Stage)."
            Set-EntryVersion $pin $baseline
            Save-Documents
            $index++
        }
    }
    # Repeated greedy deletion produces a set in which no single pin can be removed under the checks.
    do {
        $removed=$false
        foreach ($pin in @($pins | Where-Object { $_.Enabled } | Sort-Object Id,Key)) {
            Enable-Entry $pin $false
            Save-Documents
            $trial=Check-State
            if ($trial.Success) {
                Note 'RemovedPin' "$($pin.Id): Pruefungen ohne Pin erfolgreich."
                $removed=$true
            } else {
                Enable-Entry $pin $true
                $pin.Reason=$trial.Stage
                Note 'RequiredPin' "$($pin.Id) $($pin.Current): ohne Pin scheitert $($trial.Stage)."
                Save-Documents
            }
        }
    } while ($removed)
    foreach ($pin in $pins | Where-Object { -not $_.Enabled }) { Note 'Removed' "$($pin.Id): kein zentraler Eintrag mehr erforderlich." }
    # Remove auto-added pinning switches if no retained pin uses that file.
    foreach ($path in @($script:PinningNodes.Keys)) {
        if (-not @($pins | Where-Object { $_.Enabled -and $_.Doc.Path -eq $path }).Count) {
            $node=$script:PinningNodes[$path]
            [void]$node.ParentNode.RemoveChild($node)
        }
    }
    # Remove internal markers and obsolete non-NuGet metadata from the delivered XML.
    foreach ($doc in $script:Docs.Values) {
        foreach ($node in @($doc.Xml.SelectNodes('//*'))) {
            $node.RemoveAttribute('NuGetUpgradeKey')
            $node.RemoveAttribute('NuGetUpgradeRefKey')
            if ($node.LocalName -eq 'PackageVersion') { Remove-Meta $node 'AllowTransitiveOverride' }
        }
        foreach ($ig in @($doc.Xml.SelectNodes("//*[local-name()='ItemGroup']"))) {
            if (-not $ig.Attributes.Count -and -not @($ig.ChildNodes | Where-Object { $_ -is [Xml.XmlElement] -or $_ -is [Xml.XmlComment] }).Count) { [void]$ig.ParentNode.RemoveChild($ig) }
        }
        Sort-PackageEntries $doc
    }
    foreach ($doc in $script:Docs.Values | Where-Object { $_.Path.EndsWith('.props',[StringComparison]::OrdinalIgnoreCase) }) {
        $formatted=[xml]::new(); $formatted.PreserveWhitespace=$false; $formatted.LoadXml($doc.Xml.OuterXml)
        $settings=[Xml.XmlWriterSettings]::new(); $settings.Indent=$true; $settings.OmitXmlDeclaration=($formatted.FirstChild -isnot [Xml.XmlDeclaration])
        $buffer=[IO.StringWriter]::new(); $writer=[Xml.XmlWriter]::Create($buffer,$settings)
        try { $formatted.Save($writer) } finally { $writer.Dispose() }
        $doc.Xml.LoadXml($buffer.ToString()); $buffer.Dispose()
    }
    Save-Documents
    $final=Check-State -FullRebuild
    if (-not $final.Success) { throw "Abschlusspruefung fehlgeschlagen: $($final.Stage), $($final.Log)" }
    $complete=Finalize-Assets
    if (-not $complete.Success) { throw "Abschliessende Projektpruefung fehlgeschlagen: $($complete.Stage), $($complete.Log)" }
    $script:Report=[ordered]@{
        Status='Success'; Root=$script:Root; SDK=$sdk.Text; ScriptRevision=$script:ScriptRevision; Combinations=$attempt;
        FailedChecks=@($script:FailureHistory);
        DirectUpdates=@($direct | ForEach-Object { [ordered]@{ Package=$_.Id; File=$_.Doc.Path; Before=$_.Original; After=$_.Current } });
        RetainedPins=@($pins | Where-Object Enabled | ForEach-Object { [ordered]@{ Package=$_.Id; Version=$_.Current; Reason=$_.Reason } });
        RemovedPins=@($pins | Where-Object { -not $_.Enabled } | ForEach-Object Id);
        Contexts=@($script:Contexts | Select-Object Project,Config,Tfm,Rid);
        SkippedPackageAudits=@($script:AuditScopes.Values | Where-Object Skipped | Sort-Object Project,Config,Tfm,Rid);
        RejectedCombinations=@($script:RejectedAttempts);
        Notes=@($script:Notes)
    }
    [IO.File]::WriteAllText((Join-Path $script:RunDir 'report.json'),($script:Report | ConvertTo-Json -Depth 12))
    $script:Committed=$true
    Write-Host "Erfolgreich: Restore, Audit, Build und konfigurierte Validierung bestanden."
    Write-Host "Die temporaeren Arbeitsdateien werden entfernt."
} catch {
    $failure=$_
    $rollbackErrors=@()
    if ($script:Originals.Count -and -not $script:Committed) {
        $rollbackErrors=@(Restore-Originals)
        if ($rollbackErrors.Count) { foreach ($errorText in $rollbackErrors) { Write-Warning "Rollback fehlgeschlagen: $errorText" } }
        else { Write-Warning 'Geaenderte Quelldateien und Lockfiles wurden auf den Originalstand zurueckgesetzt.' }
        # Generated assets are deliberately invalidated; never leave an upgrade graph for --no-restore builds.
        foreach ($path in @($script:Contexts | ForEach-Object Assets | Sort-Object -Unique)) {
            if ($path -and (Under-Root $path) -and (Test-Path -LiteralPath $path)) { try { Remove-Item -LiteralPath $path -Force } catch { Write-Warning "Assets konnten nicht entfernt werden: $path. $($_.Exception.Message)" } }
        }
    }
    if ($script:RunDir) {
        [IO.File]::WriteAllText((Join-Path $script:RunDir 'report.json'),([ordered]@{
            Status='Failed'; Error=$failure.Exception.Message; RollbackErrors=@($rollbackErrors); ScriptRevision=$script:ScriptRevision; SDK=$sdk.Text;
            FailedChecks=@($script:FailureHistory);
            Failure=($script:LastFailure | Select-Object * -ExcludeProperty Vulnerabilities);
            RejectedCombinations=@($script:RejectedAttempts); Notes=@($script:Notes)
        } | ConvertTo-Json -Depth 12))
        Show-Failure $script:LastFailure
        Write-Host "Fehlerbericht und Backups: $script:RunDir"
        if ($rollbackErrors.Count) { Write-Warning 'Rollback unvollstaendig. Betroffene Dateien anhand backup-manifest.json und Backups manuell wiederherstellen.' }
        elseif ($script:Originals.Count -and -not $script:Committed) {
            Write-Host 'Die getesteten Paketversionen stehen im Bericht; die Quelldateien enthalten wieder den Originalstand. Vor einem manuellen Build zuerst dotnet restore ausfuehren.'
        }
    }
    throw $failure
} finally {
    if ($script:NuGetAssemblyResolver) { [AppDomain]::CurrentDomain.remove_AssemblyResolve($script:NuGetAssemblyResolver) }
    foreach ($dir in $script:ProbeDirs) {
        if (Test-Path -LiteralPath $dir) { try { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction Stop } catch { Write-Warning "Temporaerer Probeordner konnte nicht entfernt werden: $dir. $($_.Exception.Message)" } }
    }
    if ($script:Lock) { $script:Lock.Dispose() }
    if ($script:LockAcquired -and (Test-Path -LiteralPath $lockPath)) { Remove-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue }
    if ($script:Committed -and $script:RunDir -and (Test-Path -LiteralPath $script:RunDir)) {
        try { Remove-Item -LiteralPath $script:RunDir -Recurse -Force -ErrorAction Stop }
        catch { Write-Warning "Temporaere Arbeitsdateien konnten nicht entfernt werden: $script:RunDir. $($_.Exception.Message)" }
    }
    [Net.ServicePointManager]::SecurityProtocol=$script:OldSecurityProtocol
    $env:DOTNET_CLI_UI_LANGUAGE=$script:OldLanguage
    $env:DOTNET_NOLOGO=$script:OldNoLogo
}
