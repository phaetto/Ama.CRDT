[CmdletBinding(SupportsShouldProcess = $true, DefaultParameterSetName = "SpecificProjects")]
param(
    [Parameter(ParameterSetName = "SpecificProjects", Mandatory = $true, Position = 0)]
    [string[]]$ProjectPath,

    [Parameter(ParameterSetName = "AllProjects", Mandatory = $true)]
    [switch]$AllProjects,

    [Parameter(ParameterSetName = "AllProjects", Mandatory = $false, Position = 0, HelpMessage = "Path to the source folder containing the projects to update. Defaults to GITHUB_WORKSPACE or repository root.")]
    [Parameter(ParameterSetName = "SpecificProjects", Mandatory = $false)]
    [Alias("SourceFolder")]
    [string]$SrcFolder,

    [Parameter()]
    [hashtable]$FrameworkPolicies = @{
        "net6.0"          = "Skip"
        "net8.0"          = "Minor"
        "net10.0"         = "Minor"
        "net10.0-windows" = "Minor"
        "net11.0"         = "Minor"
        "net11.0-windows" = "Minor"
        "netstandard2.0"  = "Minor"
    },

    [Parameter()]
    [ValidateSet("Auto", "Minor", "Major", "Skip")]
    [string]$UnconditionalPolicy = "Auto",

    [Parameter()]
    [string[]]$DotNetAlignedPackagePatterns = @(
        "^Microsoft\.Extensions\.(?!(?:Azure|Configuration\.AzureAppConfiguration|Configuration\.AzureKeyVault|Logging\.ApplicationInsights|Caching\.Cosmos|CommandLineUtils|SecretManager\.Tools)(\.|$))",
        "^Microsoft\.AspNetCore\.(?!(?:OData|Mvc\.Versioning)(\.|$))",
        "^Microsoft\.EntityFrameworkCore(\.|$)",
        "^Microsoft\.Data\.Sqlite(\.|$)",
        "^Microsoft\.JSInterop(\.|$)",
        "^Microsoft\.Maui(\.|$)",
        "^Microsoft\.VisualStudio\.Web\.CodeGeneration(\.|$)",
        "^Microsoft\.Bcl\.(?:AsyncInterfaces|Cryptography|HashCode|Memory|Numerics|TimeProvider)$",
        "^Microsoft\.Win32\.SystemEvents$",
        "^Microsoft\.Windows\.Compatibility$",
        "^System\.CodeDom$",
        "^System\.Collections\.Immutable$",
        "^System\.ComponentModel\.Composition(\.|$)",
        "^System\.Composition(\.|$)",
        "^System\.Configuration\.ConfigurationManager$",
        "^System\.Data\.(?:Odbc|OleDb)$",
        "^System\.Diagnostics\.(?:DiagnosticSource|EventLog|PerformanceCounter)$",
        "^System\.DirectoryServices(\.|$)",
        "^System\.Drawing\.Common$",
        "^System\.Formats\.",
        "^System\.IO\.(?:Hashing|Packaging|Pipelines|Ports)$",
        "^System\.Linq\.AsyncEnumerable$",
        "^System\.Management$",
        "^System\.Net\.Http\.(?:Json|WinHttpHandler)$",
        "^System\.Net\.ServerSentEvents$",
        "^System\.Numerics\.Tensors$",
        "^System\.Reflection\.(?:Context|Metadata|MetadataLoadContext)$",
        "^System\.Resources\.Extensions$",
        "^System\.Runtime\.Caching$",
        "^System\.Runtime\.CompilerServices\.Unsafe$",
        "^System\.Security\.AccessControl$",
        "^System\.Security\.Cryptography\.",
        "^System\.Security\.Permissions$",
        "^System\.ServiceModel\.Syndication$",
        "^System\.ServiceProcess\.ServiceController$",
        "^System\.Speech$",
        "^System\.Text\.Encoding\.CodePages$",
        "^System\.Text\.Encodings\.Web$",
        "^System\.Text\.Json$",
        "^System\.Threading\.(?:AccessControl|Channels|RateLimiting)$",
        "^System\.Threading\.Tasks\.Dataflow$",
        "^System\.Windows\.Extensions$"
    ),

    [Parameter()]
    [bool]$AlignDotNetPackages = $true,

    [Parameter()]
    [switch]$IncludePrerelease,

    [Parameter()]
    [switch]$IncludePrereleaseForMajor,

    [Parameter()]
    [switch]$SkipRestore,

    [Parameter()]
    [string]$SummaryOutputPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$script:NuGetVersionCache = @{}
$script:IsGitHubActions = ($env:GITHUB_ACTIONS -eq "true")

function Write-LogWarning {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message
    )

    if ($script:IsGitHubActions) {
        Write-Host "::warning::$Message"
    }
    else {
        Write-Warning $Message
    }
}

function Parse-SemVer {
    param(
        [Parameter(Mandatory = $true)]
        [string]$VersionText
    )

    $trimmed = $VersionText.Trim()
    if ($trimmed -notmatch '^(\d+)\.(\d+)(?:\.(\d+))?(?:\.(\d+))?(?:-([0-9A-Za-z\.-]+))?(?:\+.*)?$') {
        return $null
    }

    $major = [int]$Matches[1]
    $minor = [int]$Matches[2]
    $patch = if ($Matches[3]) { [int]$Matches[3] } else { 0 }
    $revision = if ($Matches[4]) { [int]$Matches[4] } else { 0 }
    $prerelease = if ($Matches[5]) { $Matches[5] } else { "" }

    return [PSCustomObject]@{
        Raw             = $trimmed
        Major           = $major
        Minor           = $minor
        Patch           = $patch
        Revision        = $revision
        IsPrerelease    = [bool]($prerelease.Length -gt 0)
        PrereleaseLabel = $prerelease
    }
}

function Compare-SemVer {
    param(
        [Parameter(Mandatory = $true)]
        [PSCustomObject]$Left,

        [Parameter(Mandatory = $true)]
        [PSCustomObject]$Right
    )

    foreach ($part in @("Major", "Minor", "Patch", "Revision")) {
        if ($Left.$part -ne $Right.$part) {
            return $Left.$part.CompareTo($Right.$part)
        }
    }

    if (-not $Left.IsPrerelease -and -not $Right.IsPrerelease) {
        return 0
    }
    if (-not $Left.IsPrerelease -and $Right.IsPrerelease) {
        return 1
    }
    if ($Left.IsPrerelease -and -not $Right.IsPrerelease) {
        return -1
    }

    $leftParts = $Left.PrereleaseLabel.Split('.')
    $rightParts = $Right.PrereleaseLabel.Split('.')
    $maxLen = [Math]::Max($leftParts.Length, $rightParts.Length)

    for ($i = 0; $i -lt $maxLen; $i++) {
        if ($i -ge $leftParts.Length) { return -1 }
        if ($i -ge $rightParts.Length) { return 1 }

        $lVal = 0
        $rVal = 0
        $lIsNum = [int]::TryParse($leftParts[$i], [ref]$lVal)
        $rIsNum = [int]::TryParse($rightParts[$i], [ref]$rVal)

        if ($lIsNum -and $rIsNum) {
            if ($lVal -ne $rVal) { return $lVal.CompareTo($rVal) }
        }
        elseif ($lIsNum -and -not $rIsNum) {
            return -1
        }
        elseif (-not $lIsNum -and $rIsNum) {
            return 1
        }
        else {
            $cmp = [StringComparer]::OrdinalIgnoreCase.Compare($leftParts[$i], $rightParts[$i])
            if ($cmp -ne 0) { return $cmp }
        }
    }

    return 0
}

function Get-TfmMajorVersion {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Framework
    )

    if ($Framework -match '^net(\d+)\.\d+') {
        return [int]$Matches[1]
    }

    return $null
}

function Test-IsDotNetAlignedPackage {
    param(
        [Parameter(Mandatory = $true)]
        [string]$PackageId,

        [Parameter(Mandatory = $true)]
        [string[]]$Patterns
    )

    foreach ($pattern in $Patterns) {
        if ($PackageId -match $pattern) {
            return $true
        }
    }

    return $false
}

function Get-NuGetPackageVersions {
    param(
        [Parameter(Mandatory = $true)]
        [string]$PackageId
    )

    $key = $PackageId.ToLowerInvariant()
    if ($script:NuGetVersionCache.ContainsKey($key)) {
        return $script:NuGetVersionCache[$key]
    }

    $url = "https://api.nuget.org/v3-flatcontainer/$key/index.json"
    try {
        $response = Invoke-RestMethod -Uri $url -Method Get -TimeoutSec 30 -ErrorAction Stop
        $versions = @($response.versions)
        $script:NuGetVersionCache[$key] = $versions
        return $versions
    }
    catch {
        Write-LogWarning "Could not query NuGet flat container for '$PackageId': $($_.Exception.Message)"
        $script:NuGetVersionCache[$key] = @()
        return @()
    }
}

function Get-HighestMatchingNuGetVersion {
    param(
        [Parameter(Mandatory = $true)]
        [string]$PackageId,

        [Parameter(Mandatory = $true)]
        [int]$MaxMajor,

        [Parameter(Mandatory = $true)]
        [bool]$AllowPrerelease
    )

    $rawVersions = @(Get-NuGetPackageVersions -PackageId $PackageId)
    $best = $null

    foreach ($raw in $rawVersions) {
        $parsed = Parse-SemVer -VersionText $raw
        if ($null -eq $parsed) {
            continue
        }
        if ($parsed.Major -gt $MaxMajor) {
            continue
        }
        if ($parsed.IsPrerelease -and -not $AllowPrerelease) {
            continue
        }

        if ($null -eq $best -or (Compare-SemVer -Left $parsed -Right $best) -gt 0) {
            $best = $parsed
        }
    }

    return $best
}

function Get-OutdatedPackagesForFramework {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ResolvedProjectPath,

        [Parameter(Mandatory = $true)]
        [string]$Framework,

        [Parameter(Mandatory = $true)]
        [string]$Policy,

        [Parameter(Mandatory = $true)]
        [bool]$AllowPrerelease
    )

    $args = @(
        "list",
        $ResolvedProjectPath,
        "package",
        "--outdated",
        "--framework", $Framework,
        "--format", "json"
    )

    if ($Policy -eq "Minor") {
        $args += "--highest-minor"
    }

    if ($AllowPrerelease) {
        $args += "--include-prerelease"
    }

    $outputLines = & dotnet @args 2>&1
    if ($LASTEXITCODE -ne 0) {
        $errorText = ($outputLines | ForEach-Object { $_.ToString() }) -join [Environment]::NewLine
        throw "dotnet list package failed for '$ResolvedProjectPath' ($Framework):`n$errorText"
    }

    $rawOutput = ($outputLines | ForEach-Object { $_.ToString() }) -join [Environment]::NewLine
    $jsonStart = $rawOutput.IndexOf('{')
    $jsonEnd = $rawOutput.LastIndexOf('}')
    if ($jsonStart -lt 0 -or $jsonEnd -le $jsonStart) {
        return @{}
    }

    $jsonText = $rawOutput.Substring($jsonStart, $jsonEnd - $jsonStart + 1)
    $parsedJson = $jsonText | ConvertFrom-Json

    $result = @{}
    if ($null -eq $parsedJson -or -not ($parsedJson.PSObject.Properties.Name -contains "projects")) {
        return $result
    }

    foreach ($proj in @($parsedJson.projects)) {
        if (-not ($proj.PSObject.Properties.Name -contains "frameworks")) {
            continue
        }

        foreach ($fw in @($proj.frameworks)) {
            if ($fw.framework -ne $Framework) {
                continue
            }
            if (-not ($fw.PSObject.Properties.Name -contains "topLevelPackages")) {
                continue
            }

            foreach ($pkg in @($fw.topLevelPackages)) {
                if ($null -eq $pkg.id -or $null -eq $pkg.latestVersion) {
                    continue
                }

                $latestParsed = Parse-SemVer -VersionText $pkg.latestVersion
                if ($null -ne $latestParsed) {
                    $result[$pkg.id.ToLowerInvariant()] = $latestParsed
                }
            }
        }
    }

    return $result
}

function Get-ProjectTargetFrameworks {
    param(
        [Parameter(Mandatory = $true)]
        [System.Xml.XmlDocument]$XmlDocument
    )

    $tfms = New-Object System.Collections.Generic.List[string]

    $multiNodes = $XmlDocument.SelectNodes("/Project/PropertyGroup/TargetFrameworks")
    if ($null -ne $multiNodes -and $multiNodes.Count -gt 0) {
        foreach ($node in $multiNodes) {
            foreach ($entry in $node.InnerText.Split(';')) {
                $trimmed = $entry.Trim()
                if ($trimmed.Length -gt 0 -and -not $tfms.Contains($trimmed)) {
                    $tfms.Add($trimmed)
                }
            }
        }
    }
    else {
        $singleNodes = $XmlDocument.SelectNodes("/Project/PropertyGroup/TargetFramework")
        if ($null -ne $singleNodes -and $singleNodes.Count -gt 0) {
            foreach ($node in $singleNodes) {
                $trimmed = $node.InnerText.Trim()
                if ($trimmed.Length -gt 0 -and -not $tfms.Contains($trimmed)) {
                    $tfms.Add($trimmed)
                }
            }
        }
    }

    return [PSCustomObject]@{
        Frameworks     = @($tfms)
        IsSingleTarget = ($tfms.Count -eq 1)
    }
}

function Get-SingleTfmFromCondition {
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string]$Condition
    )

    if ([string]::IsNullOrWhiteSpace($Condition)) {
        return $null
    }

    if ($Condition -match "^\s*'\$\(TargetFramework\)'\s*==\s*'([^']+)'\s*$") {
        return $Matches[1].Trim()
    }

    return $null
}

function Get-TargetedPackageNodesForFramework {
    param(
        [Parameter(Mandatory = $true)]
        [System.Xml.XmlDocument]$XmlDocument,

        [Parameter(Mandatory = $true)]
        [string]$Framework
    )

    $matched = New-Object System.Collections.Generic.List[System.Xml.XmlElement]
    $itemGroups = $XmlDocument.SelectNodes("/Project/ItemGroup")

    foreach ($group in $itemGroups) {
        $groupCondition = $group.GetAttribute("Condition")
        $groupTfm = Get-SingleTfmFromCondition -Condition $groupCondition

        if ($null -ne $groupTfm) {
            if (-not $groupTfm.Equals($Framework, [StringComparison]::OrdinalIgnoreCase)) {
                continue
            }

            foreach ($pkgNode in $group.SelectNodes("PackageReference")) {
                $pkgCondition = $pkgNode.GetAttribute("Condition")
                if ([string]::IsNullOrWhiteSpace($pkgCondition)) {
                    $matched.Add($pkgNode)
                }
                else {
                    $pkgTfm = Get-SingleTfmFromCondition -Condition $pkgCondition
                    if ($null -ne $pkgTfm -and $pkgTfm.Equals($Framework, [StringComparison]::OrdinalIgnoreCase)) {
                        $matched.Add($pkgNode)
                    }
                }
            }
        }
        elseif ([string]::IsNullOrWhiteSpace($groupCondition)) {
            foreach ($pkgNode in $group.SelectNodes("PackageReference")) {
                $pkgCondition = $pkgNode.GetAttribute("Condition")
                $pkgTfm = Get-SingleTfmFromCondition -Condition $pkgCondition
                if ($null -ne $pkgTfm -and $pkgTfm.Equals($Framework, [StringComparison]::OrdinalIgnoreCase)) {
                    $matched.Add($pkgNode)
                }
            }
        }
    }

    return @($matched)
}

function Get-UnconditionalPackageNodes {
    param(
        [Parameter(Mandatory = $true)]
        [System.Xml.XmlDocument]$XmlDocument
    )

    $matched = New-Object System.Collections.Generic.List[System.Xml.XmlElement]
    $itemGroups = $XmlDocument.SelectNodes("/Project/ItemGroup")

    foreach ($group in $itemGroups) {
        $groupCondition = $group.GetAttribute("Condition")
        if (-not [string]::IsNullOrWhiteSpace($groupCondition)) {
            continue
        }

        foreach ($pkgNode in $group.SelectNodes("PackageReference")) {
            $pkgCondition = $pkgNode.GetAttribute("Condition")
            if ([string]::IsNullOrWhiteSpace($pkgCondition)) {
                $matched.Add($pkgNode)
            }
        }
    }

    return @($matched)
}

function Get-ExcludedPackagesByFramework {
    param(
        [Parameter(Mandatory = $true)]
        [System.Xml.XmlDocument]$XmlDocument
    )

    $excludedByTfm = @{}
    $itemGroups = $XmlDocument.SelectNodes("/Project/ItemGroup")

    foreach ($group in $itemGroups) {
        $groupCondition = $group.GetAttribute("Condition")
        $groupTfm = Get-SingleTfmFromCondition -Condition $groupCondition

        foreach ($pkgNode in $group.SelectNodes("PackageReference")) {
            $pkgTfm = Get-SingleTfmFromCondition -Condition ($pkgNode.GetAttribute("Condition"))
            $effectiveTfm = if ($null -ne $pkgTfm) { $pkgTfm } else { $groupTfm }
            if ($null -eq $effectiveTfm) {
                continue
            }

            $idsToExclude = @()
            $removeId = $pkgNode.GetAttribute("Remove")
            if (-not [string]::IsNullOrWhiteSpace($removeId)) {
                $idsToExclude += $removeId.Split(';')
            }

            $updateId = $pkgNode.GetAttribute("Update")
            if (-not [string]::IsNullOrWhiteSpace($updateId)) {
                $hasVersion = ($null -ne $pkgNode.GetAttributeNode("Version")) -or ($null -ne $pkgNode.SelectSingleNode("Version"))
                if ($hasVersion) {
                    $idsToExclude += $updateId.Split(';')
                }
            }

            if ($idsToExclude.Count -eq 0) {
                continue
            }

            $tfmKey = $effectiveTfm.ToLowerInvariant()
            if (-not $excludedByTfm.ContainsKey($tfmKey)) {
                $excludedByTfm[$tfmKey] = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
            }

            foreach ($part in $idsToExclude) {
                $trimmed = $part.Trim()
                if ($trimmed.Length -gt 0) {
                    [void]$excludedByTfm[$tfmKey].Add($trimmed)
                }
            }
        }
    }

    return $excludedByTfm
}

function Get-CachedOutdatedPackagesForFramework {
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$Cache,

        [Parameter(Mandatory = $true)]
        [string]$ResolvedProjectPath,

        [Parameter(Mandatory = $true)]
        [string]$Framework,

        [Parameter(Mandatory = $true)]
        [string]$Policy,

        [Parameter(Mandatory = $true)]
        [bool]$AllowPrerelease
    )

    $cacheKey = "$($Framework.ToLowerInvariant())|$Policy|$AllowPrerelease"
    if ($Cache.ContainsKey($cacheKey)) {
        return $Cache[$cacheKey]
    }

    $result = Get-OutdatedPackagesForFramework `
        -ResolvedProjectPath $ResolvedProjectPath `
        -Framework $Framework `
        -Policy $Policy `
        -AllowPrerelease $AllowPrerelease

    $Cache[$cacheKey] = $result
    return $result
}

function Get-PackageReferenceVersionInfo {
    param(
        [Parameter(Mandatory = $true)]
        [System.Xml.XmlElement]$PackageNode
    )

    $packageId = $PackageNode.GetAttribute("Include")
    if ([string]::IsNullOrWhiteSpace($packageId)) {
        return $null
    }

    $versionAttr = $PackageNode.GetAttributeNode("Version")
    $versionElement = $PackageNode.SelectSingleNode("Version")
    $currentVersionText = if ($null -ne $versionAttr) {
        $versionAttr.Value
    }
    elseif ($null -ne $versionElement) {
        $versionElement.InnerText
    }
    else {
        ""
    }

    if ([string]::IsNullOrWhiteSpace($currentVersionText) -or $currentVersionText.Contains('$')) {
        return $null
    }

    $currentVer = Parse-SemVer -VersionText $currentVersionText
    if ($null -eq $currentVer) {
        return $null
    }

    return [PSCustomObject]@{
        PackageId      = $packageId
        VersionAttr    = $versionAttr
        VersionElement = $versionElement
        CurrentVersion = $currentVer
    }
}

function Save-XmlPreservingFormat {
    param(
        [Parameter(Mandatory = $true)]
        [System.Xml.XmlDocument]$XmlDocument,

        [Parameter(Mandatory = $true)]
        [string]$FilePath,

        [Parameter(Mandatory = $true)]
        [bool]$HasUtf8Bom,

        [Parameter(Mandatory = $true)]
        [bool]$HasXmlDeclaration
    )

    $settings = New-Object System.Xml.XmlWriterSettings
    $settings.Encoding = New-Object System.Text.UTF8Encoding($HasUtf8Bom)
    $settings.OmitXmlDeclaration = -not $HasXmlDeclaration
    $settings.NewLineHandling = [System.Xml.NewLineHandling]::None

    $writer = [System.Xml.XmlWriter]::Create($FilePath, $settings)
    try {
        $XmlDocument.Save($writer)
    }
    finally {
        $writer.Dispose()
    }
}

function Build-MarkdownSummary {
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[PSCustomObject]]$Entries
    )

    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("## Automated NuGet Package Updates")
    $lines.Add("")

    if ($Entries.Count -eq 0) {
        $lines.Add("All eligible NuGet packages are already up to date.")
        return ($lines -join "`n") + "`n"
    }

    $hasDryRun = $false
    foreach ($entry in $Entries) {
        if ($entry.Action -eq "WhatIf") {
            $hasDryRun = $true
            break
        }
    }

    if ($hasDryRun) {
        $lines.Add("Dry-run (`WhatIf`) summary of eligible NuGet package updates:")
        $lines.Add("")
        $lines.Add("| Project | Framework | Package | From | To | Action |")
        $lines.Add("| --- | --- | --- | --- | --- | --- |")
        foreach ($entry in $Entries) {
            $lines.Add(('| `{0}` | `{1}` | `{2}` | `{3}` | `{4}` | {5} |' -f $entry.Project, $entry.Framework, $entry.Package, $entry.From, $entry.To, $entry.Action))
        }
    }
    else {
        $lines.Add('This pull request updates NuGet `PackageReference` versions across the solution while respecting target framework policies and .NET-aligned package major versions.')
        $lines.Add("")
        $lines.Add("| Project | Framework | Package | From | To |")
        $lines.Add("| --- | --- | --- | --- | --- |")
        foreach ($entry in $Entries) {
            $lines.Add(('| `{0}` | `{1}` | `{2}` | `{3}` | `{4}` |' -f $entry.Project, $entry.Framework, $entry.Package, $entry.From, $entry.To))
        }
    }

    return ($lines -join "`n") + "`n"
}

$baseRoot = if (-not [string]::IsNullOrWhiteSpace($SrcFolder)) {
    $cleanedSrcFolder = $SrcFolder.Trim().Trim('"', "'")
    if ([string]::IsNullOrWhiteSpace($cleanedSrcFolder)) {
        throw "Source folder cannot be empty."
    }

    if (-not (Test-Path -LiteralPath $cleanedSrcFolder -PathType Container)) {
        throw "Source folder not found: $cleanedSrcFolder"
    }

    (Resolve-Path -LiteralPath $cleanedSrcFolder).Path
}
elseif (-not [string]::IsNullOrWhiteSpace($env:GITHUB_WORKSPACE) -and (Test-Path -LiteralPath $env:GITHUB_WORKSPACE -PathType Container)) {
    (Resolve-Path -LiteralPath $env:GITHUB_WORKSPACE).Path
}
else {
    $repoCandidate = Join-Path -Path $PSScriptRoot -ChildPath "..\.."
    if (Test-Path -LiteralPath $repoCandidate -PathType Container) {
        (Resolve-Path -LiteralPath $repoCandidate).Path
    }
    else {
        $PSScriptRoot
    }
}

$resolvedProjects = New-Object System.Collections.Generic.List[string]
if ($AllProjects) {
    $discovered = @(
        Get-ChildItem -Path $baseRoot -Filter "*.csproj" -Recurse -File |
            Where-Object { $_.FullName -notmatch '([\\/]\.git[\\/]|[\\/]bin[\\/]|[\\/]obj[\\/])' } |
            Sort-Object FullName
    )

    foreach ($file in $discovered) {
        $resolvedProjects.Add($file.FullName)
    }

    if ($resolvedProjects.Count -eq 0) {
        Write-LogWarning "No .csproj files found under '$baseRoot'."
    }
}
else {
    foreach ($path in $ProjectPath) {
        $candidate = if ([System.IO.Path]::IsPathRooted($path)) {
            $path
        }
        else {
            Join-Path -Path $baseRoot -ChildPath $path
        }

        if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
            throw "Project file not found: $candidate"
        }

        $resolvedProjects.Add((Resolve-Path -LiteralPath $candidate).Path)
    }
}

$summary = New-Object System.Collections.Generic.List[PSCustomObject]

foreach ($projFile in $resolvedProjects) {
    $relativeProj = [System.IO.Path]::GetRelativePath($baseRoot, $projFile).Replace('\', '/')

    if ($script:IsGitHubActions) {
        Write-Host "::group::Processing $relativeProj"
    }
    else {
        Write-Host "`n=== Processing $relativeProj ===" -ForegroundColor Cyan
    }

    try {
        $rawBytes = [System.IO.File]::ReadAllBytes($projFile)
        $hasBom = ($rawBytes.Length -ge 3 -and $rawBytes[0] -eq 0xEF -and $rawBytes[1] -eq 0xBB -and $rawBytes[2] -eq 0xBF)

        $xml = New-Object System.Xml.XmlDocument
        $xml.PreserveWhitespace = $true
        $xml.Load($projFile)
        $hasXmlDeclaration = ($null -ne ($xml.FirstChild -as [System.Xml.XmlDeclaration]))

        $tfmInfo = Get-ProjectTargetFrameworks -XmlDocument $xml
        if (@($tfmInfo.Frameworks).Count -eq 0) {
            Write-LogWarning "No TargetFramework(s) found in $relativeProj. Skipping."
            continue
        }

        $activeFrameworks = @()
        foreach ($tfm in $tfmInfo.Frameworks) {
            if (-not $FrameworkPolicies.ContainsKey($tfm)) {
                Write-Host "  [$tfm] Skipping (no policy configured)." -ForegroundColor DarkGray
                continue
            }

            $policy = [string]$FrameworkPolicies[$tfm]
            if ($policy -eq "Skip") {
                Write-Host "  [$tfm] Skipping (policy = Skip)." -ForegroundColor DarkGray
                continue
            }

            if ($policy -notin @("Minor", "Major")) {
                throw "Invalid policy '$policy' for framework '$tfm'. Supported values: Skip, Minor, Major."
            }

            $activeFrameworks += $tfm
        }

        if ($activeFrameworks.Count -eq 0) {
            Write-Host "  No active frameworks to update in $relativeProj." -ForegroundColor DarkGray
            continue
        }

        $unconditionalNodes = @(Get-UnconditionalPackageNodes -XmlDocument $xml)
        $targetedNodesByTfm = @{}
        $hasEligibleNodes = ($unconditionalNodes.Count -gt 0)
        foreach ($tfm in $activeFrameworks) {
            $nodes = @(Get-TargetedPackageNodesForFramework -XmlDocument $xml -Framework $tfm)
            $targetedNodesByTfm[$tfm] = $nodes
            if ($nodes.Count -gt 0) {
                $hasEligibleNodes = $true
            }
        }

        if (-not $hasEligibleNodes) {
            Write-Host "  No eligible PackageReference entries found in $relativeProj." -ForegroundColor DarkGray
            continue
        }

        if (-not $SkipRestore) {
            Write-Host "  Restoring project before checking outdated packages..." -ForegroundColor Gray
            $restoreOutput = & dotnet restore $projFile --nologo 2>&1
            if ($LASTEXITCODE -ne 0) {
                $restoreError = ($restoreOutput | ForEach-Object { $_.ToString() }) -join [Environment]::NewLine
                throw "dotnet restore failed for ${relativeProj}:`n$restoreError"
            }
        }

        $projectModified = $false
        $outdatedCache = @{}

        foreach ($tfm in $activeFrameworks) {
            $targetedNodes = @($targetedNodesByTfm[$tfm])
            if ($targetedNodes.Count -eq 0) {
                continue
            }

            $policy = [string]$FrameworkPolicies[$tfm]
            $tfmMajor = Get-TfmMajorVersion -Framework $tfm
            $allowPrerelease = [bool]($IncludePrerelease -or ($IncludePrereleaseForMajor -and $policy -eq "Major"))

            Write-Host "  [$tfm] Checking packages (Policy: $policy, Prerelease: $allowPrerelease)..." -ForegroundColor Yellow

            $outdatedMap = Get-CachedOutdatedPackagesForFramework `
                -Cache $outdatedCache `
                -ResolvedProjectPath $projFile `
                -Framework $tfm `
                -Policy $policy `
                -AllowPrerelease $allowPrerelease

            foreach ($pkgNode in $targetedNodes) {
                $pkgInfo = Get-PackageReferenceVersionInfo -PackageNode $pkgNode
                if ($null -eq $pkgInfo) {
                    continue
                }

                $packageId = $pkgInfo.PackageId
                $currentVer = $pkgInfo.CurrentVersion

                $isDotNetAligned = Test-IsDotNetAlignedPackage -PackageId $packageId -Patterns $DotNetAlignedPackagePatterns
                $candidateVer = $null

                $key = $packageId.ToLowerInvariant()
                if ($outdatedMap.ContainsKey($key)) {
                    $candidateVer = $outdatedMap[$key]
                }

                if ($AlignDotNetPackages -and $isDotNetAligned -and ($null -ne $tfmMajor)) {
                    if ($currentVer.Major -lt $tfmMajor) {
                        $alignedVer = Get-HighestMatchingNuGetVersion `
                            -PackageId $packageId `
                            -MaxMajor $tfmMajor `
                            -AllowPrerelease $allowPrerelease

                        if ($null -ne $alignedVer -and ($null -eq $candidateVer -or (Compare-SemVer -Left $alignedVer -Right $candidateVer) -gt 0)) {
                            $candidateVer = $alignedVer
                        }
                    }
                    elseif ($null -ne $candidateVer -and $candidateVer.Major -gt $tfmMajor) {
                        $candidateVer = Get-HighestMatchingNuGetVersion `
                            -PackageId $packageId `
                            -MaxMajor $tfmMajor `
                            -AllowPrerelease $allowPrerelease
                    }
                }

                if ($null -eq $candidateVer) {
                    continue
                }

                if ((Compare-SemVer -Left $candidateVer -Right $currentVer) -le 0) {
                    continue
                }

                $isAlignedMajorStep = ($AlignDotNetPackages -and $isDotNetAligned -and ($null -ne $tfmMajor) -and ($candidateVer.Major -le $tfmMajor))
                if ($policy -eq "Minor" -and -not $isAlignedMajorStep -and ($candidateVer.Major -ne $currentVer.Major)) {
                    continue
                }

                $targetDescription = "$relativeProj [$tfm] $packageId ($($currentVer.Raw) -> $($candidateVer.Raw))"
                if ($PSCmdlet.ShouldProcess($targetDescription, "Update PackageReference")) {
                    if ($null -ne $pkgInfo.VersionAttr) {
                        $pkgInfo.VersionAttr.Value = $candidateVer.Raw
                    }
                    elseif ($null -ne $pkgInfo.VersionElement) {
                        $pkgInfo.VersionElement.InnerText = $candidateVer.Raw
                    }

                    $projectModified = $true
                    $actionLabel = "Updated"
                }
                else {
                    $actionLabel = "WhatIf"
                }

                $summary.Add([PSCustomObject]@{
                    Project   = $relativeProj
                    Framework = $tfm
                    Package   = $packageId
                    From      = $currentVer.Raw
                    To        = $candidateVer.Raw
                    Action    = $actionLabel
                })
            }
        }

        if ($unconditionalNodes.Count -gt 0) {
            $effectiveUnconditionalPolicy = if ($UnconditionalPolicy -ne "Auto") {
                $UnconditionalPolicy
            }
            elseif ($tfmInfo.IsSingleTarget) {
                [string]$FrameworkPolicies[$activeFrameworks[0]]
            }
            else {
                $allFrameworksActiveAndMajor = ($activeFrameworks.Count -eq @($tfmInfo.Frameworks).Count)
                if ($allFrameworksActiveAndMajor) {
                    foreach ($tfm in $activeFrameworks) {
                        if ([string]$FrameworkPolicies[$tfm] -ne "Major") {
                            $allFrameworksActiveAndMajor = $false
                            break
                        }
                    }
                }

                if ($allFrameworksActiveAndMajor) { "Major" } else { "Minor" }
            }

            $frameworkLabel = if ($tfmInfo.IsSingleTarget) { $activeFrameworks[0] } else { "All" }

            if ($effectiveUnconditionalPolicy -eq "Skip") {
                Write-Host "  [$frameworkLabel] Skipping non-targeted packages (policy = Skip)." -ForegroundColor DarkGray
            }
            else {
                $unconditionalAllowPrerelease = [bool]($IncludePrerelease -or ($IncludePrereleaseForMajor -and $effectiveUnconditionalPolicy -eq "Major"))
                $excludedByFramework = Get-ExcludedPackagesByFramework -XmlDocument $xml

                Write-Host "  [$frameworkLabel] Checking non-targeted packages (Policy: $effectiveUnconditionalPolicy, Prerelease: $unconditionalAllowPrerelease)..." -ForegroundColor Yellow

                $unconditionalOutdatedMaps = @{}
                foreach ($tfm in $tfmInfo.Frameworks) {
                    $unconditionalOutdatedMaps[$tfm] = Get-CachedOutdatedPackagesForFramework `
                        -Cache $outdatedCache `
                        -ResolvedProjectPath $projFile `
                        -Framework $tfm `
                        -Policy $effectiveUnconditionalPolicy `
                        -AllowPrerelease $unconditionalAllowPrerelease
                }

                foreach ($pkgNode in $unconditionalNodes) {
                    $pkgInfo = Get-PackageReferenceVersionInfo -PackageNode $pkgNode
                    if ($null -eq $pkgInfo) {
                        continue
                    }

                    $packageId = $pkgInfo.PackageId
                    $currentVer = $pkgInfo.CurrentVersion
                    $key = $packageId.ToLowerInvariant()

                    $applicableFrameworks = @()
                    foreach ($tfm in $tfmInfo.Frameworks) {
                        $tfmKey = $tfm.ToLowerInvariant()
                        if ($excludedByFramework.ContainsKey($tfmKey) -and $excludedByFramework[$tfmKey].Contains($packageId)) {
                            continue
                        }
                        $applicableFrameworks += $tfm
                    }

                    if ($applicableFrameworks.Count -eq 0) {
                        continue
                    }

                    $allApplicableActive = $true
                    $minTfmMajor = $null
                    foreach ($tfm in $applicableFrameworks) {
                        if ($tfm -notin $activeFrameworks) {
                            $allApplicableActive = $false
                        }

                        $major = Get-TfmMajorVersion -Framework $tfm
                        if ($null -ne $major -and ($null -eq $minTfmMajor -or $major -lt $minTfmMajor)) {
                            $minTfmMajor = $major
                        }
                    }

                    $isDotNetAligned = Test-IsDotNetAlignedPackage -PackageId $packageId -Patterns $DotNetAlignedPackagePatterns
                    $candidateVer = $null

                    $allFrameworksHaveCandidate = $true
                    $minCandidate = $null
                    foreach ($tfm in $applicableFrameworks) {
                        $map = $unconditionalOutdatedMaps[$tfm]
                        if (-not $map.ContainsKey($key)) {
                            $allFrameworksHaveCandidate = $false
                            break
                        }

                        $tfmCandidate = $map[$key]
                        if ($null -eq $minCandidate -or (Compare-SemVer -Left $tfmCandidate -Right $minCandidate) -lt 0) {
                            $minCandidate = $tfmCandidate
                        }
                    }

                    if ($allFrameworksHaveCandidate) {
                        $candidateVer = $minCandidate
                    }

                    if ($AlignDotNetPackages -and $isDotNetAligned -and ($null -ne $minTfmMajor)) {
                        $effectiveMaxMajor = [Math]::Max($minTfmMajor, $currentVer.Major)

                        if ($allApplicableActive -and $currentVer.Major -lt $minTfmMajor) {
                            $alignedVer = Get-HighestMatchingNuGetVersion `
                                -PackageId $packageId `
                                -MaxMajor $minTfmMajor `
                                -AllowPrerelease $unconditionalAllowPrerelease

                            if ($null -ne $alignedVer -and ($null -eq $candidateVer -or (Compare-SemVer -Left $alignedVer -Right $candidateVer) -gt 0)) {
                                $candidateVer = $alignedVer
                            }
                        }
                        elseif ($null -ne $candidateVer -and $candidateVer.Major -gt $effectiveMaxMajor) {
                            $candidateVer = Get-HighestMatchingNuGetVersion `
                                -PackageId $packageId `
                                -MaxMajor $effectiveMaxMajor `
                                -AllowPrerelease $unconditionalAllowPrerelease
                        }
                    }

                    if ($null -eq $candidateVer) {
                        continue
                    }

                    if ((Compare-SemVer -Left $candidateVer -Right $currentVer) -le 0) {
                        continue
                    }

                    $isAlignedMajorStep = ($AlignDotNetPackages -and $isDotNetAligned -and $allApplicableActive -and ($null -ne $minTfmMajor) -and ($candidateVer.Major -le $minTfmMajor))
                    if ($effectiveUnconditionalPolicy -eq "Minor" -and -not $isAlignedMajorStep -and ($candidateVer.Major -ne $currentVer.Major)) {
                        continue
                    }

                    $targetDescription = "$relativeProj [$frameworkLabel] $packageId ($($currentVer.Raw) -> $($candidateVer.Raw))"
                    if ($PSCmdlet.ShouldProcess($targetDescription, "Update PackageReference")) {
                        if ($null -ne $pkgInfo.VersionAttr) {
                            $pkgInfo.VersionAttr.Value = $candidateVer.Raw
                        }
                        elseif ($null -ne $pkgInfo.VersionElement) {
                            $pkgInfo.VersionElement.InnerText = $candidateVer.Raw
                        }

                        $projectModified = $true
                        $actionLabel = "Updated"
                    }
                    else {
                        $actionLabel = "WhatIf"
                    }

                    $summary.Add([PSCustomObject]@{
                        Project   = $relativeProj
                        Framework = $frameworkLabel
                        Package   = $packageId
                        From      = $currentVer.Raw
                        To        = $candidateVer.Raw
                        Action    = $actionLabel
                    })
                }
            }
        }

        if ($projectModified) {
            Save-XmlPreservingFormat `
                -XmlDocument $xml `
                -FilePath $projFile `
                -HasUtf8Bom $hasBom `
                -HasXmlDeclaration $hasXmlDeclaration

            Write-Host "  Saved updated $relativeProj." -ForegroundColor Green

            if (-not $SkipRestore) {
                Write-Host "  Running dotnet restore to verify package compatibility..." -ForegroundColor Gray
                & dotnet restore $projFile --nologo
                if ($LASTEXITCODE -ne 0) {
                    throw "dotnet restore failed after updating $relativeProj."
                }
            }
        }
    }
    finally {
        if ($script:IsGitHubActions) {
            Write-Host "::endgroup::"
        }
    }
}

Write-Host "`n=== Summary ===" -ForegroundColor Cyan
if ($summary.Count -eq 0) {
    Write-Host "All eligible packages are up to date." -ForegroundColor Green
}
else {
    $summary | Format-Table -AutoSize
}

$markdownSummary = Build-MarkdownSummary -Entries $summary
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

if (-not [string]::IsNullOrWhiteSpace($SummaryOutputPath)) {
    $summaryDir = [System.IO.Path]::GetDirectoryName($SummaryOutputPath)
    if (-not [string]::IsNullOrWhiteSpace($summaryDir) -and -not (Test-Path -LiteralPath $summaryDir -PathType Container)) {
        [void][System.IO.Directory]::CreateDirectory($summaryDir)
    }

    [System.IO.File]::WriteAllText($SummaryOutputPath, $markdownSummary, $utf8NoBom)
}

if ($script:IsGitHubActions) {
    if (-not [string]::IsNullOrWhiteSpace($env:GITHUB_STEP_SUMMARY)) {
        [System.IO.File]::AppendAllText($env:GITHUB_STEP_SUMMARY, $markdownSummary, $utf8NoBom)
    }

    if (-not [string]::IsNullOrWhiteSpace($env:GITHUB_OUTPUT)) {
        $updatedCount = @($summary | Where-Object { $_.Action -eq "Updated" }).Count
        $hasUpdates = if ($updatedCount -gt 0) { "true" } else { "false" }
        [System.IO.File]::AppendAllText(
            $env:GITHUB_OUTPUT,
            "updated_count=$updatedCount`nhas_updates=$hasUpdates`n",
            $utf8NoBom
        )
    }
}