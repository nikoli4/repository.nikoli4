param(
    [Parameter(Mandatory = $true)]
    [string]$AddonId,

    [Parameter(Mandatory = $true)]
    [string]$SourceRepo,

    [Parameter(Mandatory = $true)]
    [string]$ReleaseTag,

    [string]$StagingRoot = "C:\GitHub\_release_staging", [switch]$Execute
)

$ErrorActionPreference = "Stop"


Add-Type -AssemblyName System.IO.Compression.FileSystem

$SourceRepo = (Resolve-Path -LiteralPath $SourceRepo).Path
$StageDir = Join-Path $StagingRoot $AddonId
$StagedZip = $null

$AddonXmlPath = Join-Path $StageDir "package\$AddonId\addon.xml"

if (-not (Test-Path -LiteralPath $AddonXmlPath -PathType Leaf)) {
    throw "Staged addon.xml not found: $AddonXmlPath"
}

[xml]$AddonXml = Get-Content -LiteralPath $AddonXmlPath -Raw -Encoding UTF8

if ([string]$AddonXml.addon.id -ne $AddonId) {
    throw "Staged add-on ID does not match requested ID."
}

$Version = [string]$AddonXml.addon.version
$ZipName = "$AddonId-$Version.zip"
$StagedZip = Join-Path $StageDir $ZipName

if (-not (Test-Path -LiteralPath $StagedZip -PathType Leaf)) {
    throw "Staged release ZIP not found: $StagedZip"
}

$Archive = [System.IO.Compression.ZipFile]::OpenRead($StagedZip)

try {
    $Entry = @(
        $Archive.Entries |
            Where-Object { $_.FullName -eq "$AddonId/addon.xml" }
    )

    if ($Entry.Count -ne 1) {
        throw "ZIP must contain exactly one $AddonId/addon.xml."
    }

    $Reader = New-Object System.IO.StreamReader($Entry[0].Open())

    try {
        [xml]$ZipXml = $Reader.ReadToEnd()
    }
    finally {
        $Reader.Dispose()
    }

    if ([string]$ZipXml.addon.id -ne $AddonId -or
        [string]$ZipXml.addon.version -ne $Version) {
        throw "ZIP add-on ID or version does not match staged addon.xml."
    }
}
finally {
    $Archive.Dispose()
}

$Hash = (Get-FileHash -LiteralPath $StagedZip -Algorithm SHA256).Hash

Push-Location $SourceRepo

try {
    $LocalCommit = (& git rev-parse "$ReleaseTag^{commit}" 2>$null)

    if ($LASTEXITCODE -ne 0) {
        throw "Local release tag not found: $ReleaseTag"
    }

    $RemoteRef = @(& git ls-remote --tags origin "refs/tags/$ReleaseTag^{}")

    if ($LASTEXITCODE -ne 0) {
        throw "Unable to verify remote Git tag."
    }

    if ($RemoteRef.Count -ne 1) {
        throw "Remote annotated tag not found: $ReleaseTag"
    }

    $RemoteCommit = ($RemoteRef[0] -split "\s+")[0]

    if ($LocalCommit.Trim() -ne $RemoteCommit) {
        throw "Local and remote release tag commits differ."
    }
}
finally {
    Pop-Location
}

Write-Host ""
# ------------------------------------------------------------
# Verify staged metadata against the exact tagged source
# ------------------------------------------------------------

$TaggedText = & git -C $SourceRepo show "${ReleaseTag}:addon.xml"

if ($LASTEXITCODE -ne 0) {
    throw "Unable to read addon.xml from source release tag."
}

[xml]$TaggedXml = $TaggedText -join "`n"

if ([string]$TaggedXml.addon.id -ne $AddonId -or
    [string]$TaggedXml.addon.version -ne $Version) {
    throw "Tagged source add-on ID or version differs from staged release."
}

$TaggedAssets = @(
    $TaggedXml.SelectNodes(
        '//extension[@point="xbmc.addon.metadata"]/assets/*'
    ) |
        ForEach-Object {
            "$($_.LocalName)=$([string]$_.InnerText)"
        } |
        Sort-Object
)

$StagedAssets = @(
    $AddonXml.SelectNodes(
        '//extension[@point="xbmc.addon.metadata"]/assets/*'
    ) |
        ForEach-Object {
            "$($_.LocalName)=$([string]$_.InnerText)"
        } |
        Sort-Object
)

if (($TaggedAssets -join "`n") -ne ($StagedAssets -join "`n")) {
    throw "Tagged source artwork references differ from staged package."
}

Write-Host "Tagged source metadata: VERIFIED" -ForegroundColor Green

# Verify every file against the tagged source and tested ZIP. This never
# rebuilds or changes the staged package that was tested in Kodi.
$AuditRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("akl-release-audit-" + [guid]::NewGuid().ToString('N'))
$AuditExport = Join-Path $AuditRoot 'export'
$AuditTar = Join-Path $AuditRoot 'tag.tar'
New-Item -ItemType Directory -Path $AuditExport -Force | Out-Null
try {
    & git -C $SourceRepo archive --format=tar "--output=$AuditTar" $ReleaseTag
    if ($LASTEXITCODE -ne 0) { throw 'Cannot archive the source tag for package verification.' }
    & tar.exe -xf $AuditTar -C $AuditExport
    if ($LASTEXITCODE -ne 0) { throw 'Cannot extract the source tag for package verification.' }

    $ExcludedDirs = @('tests','tools','.build','.github','.vscode','__pycache__','.pytest_cache','.mypy_cache')
    $ExcludedNames = @('.flake8','.gitignore','.gitattributes','pytest.ini','GitVersion.yml','NOTES.md','requirements.txt','.pypirc','MANIFEST.in','setup.cfg','setup.py')
    $ExcludedExtensions = @('.pyc','.pyo','.bak','.tmp','.log')
    Get-ChildItem -LiteralPath $AuditExport -Recurse -Directory -Force |
        Where-Object { $_.Name -in $ExcludedDirs } |
        Sort-Object { $_.FullName.Length } -Descending |
        ForEach-Object { if (Test-Path -LiteralPath $_.FullName) { Remove-Item -LiteralPath $_.FullName -Recurse -Force } }
    Get-ChildItem -LiteralPath $AuditExport -Recurse -File -Force |
        Where-Object { $_.Name -in $ExcludedNames -or $_.Extension -in $ExcludedExtensions } |
        Remove-Item -Force

    $Expected = @{}
    foreach ($File in @(Get-ChildItem -LiteralPath $AuditExport -Recurse -File -Force)) {
        $Relative = $File.FullName.Substring($AuditExport.Length).TrimStart('\','/').Replace('\','/')
        if ($Expected.ContainsKey($Relative)) { throw "Duplicate source path: $Relative" }
        $Expected[$Relative] = (Get-FileHash -LiteralPath $File.FullName -Algorithm SHA256).Hash
    }

    $StagedRoot = Join-Path $StageDir "package\$AddonId"
    $StagedFiles = @{}
    foreach ($File in @(Get-ChildItem -LiteralPath $StagedRoot -Recurse -File -Force)) {
        $Relative = $File.FullName.Substring($StagedRoot.Length).TrimStart('\','/').Replace('\','/')
        if ($StagedFiles.ContainsKey($Relative)) { throw "Duplicate staged path: $Relative" }
        $StagedFiles[$Relative] = (Get-FileHash -LiteralPath $File.FullName -Algorithm SHA256).Hash
    }

    if ($Expected.Count -ne $StagedFiles.Count) { throw "Tagged source ($($Expected.Count)) and staged file counts ($($StagedFiles.Count)) differ." }
    foreach ($Relative in $Expected.Keys) {
        if (-not $StagedFiles.ContainsKey($Relative) -or $StagedFiles[$Relative] -ne $Expected[$Relative]) {
            throw "Staged package differs from tagged source: $Relative"
        }
    }

    $ZipFiles = @{}
    $ZipAudit = [System.IO.Compression.ZipFile]::OpenRead($StagedZip)
    try {
        $Hasher = [System.Security.Cryptography.SHA256]::Create()
        try {
            foreach ($ZipEntry in $ZipAudit.Entries) {
                if ([string]::IsNullOrEmpty($ZipEntry.Name)) { continue }
                $EntryName = $ZipEntry.FullName
                if (-not $EntryName.StartsWith("$AddonId/", [System.StringComparison]::Ordinal) -or
                    $EntryName -match '\\' -or $EntryName -match '(^|/)\.\.?(/|$)' -or
                    $EntryName -match '(^|/)[A-Za-z]:') { throw "Unsafe ZIP entry: $EntryName" }
                $Relative = $EntryName.Substring($AddonId.Length + 1)
                if ($ZipFiles.ContainsKey($Relative)) { throw "Duplicate ZIP entry: $Relative" }
                $EntryStream = $ZipEntry.Open()
                try { $ZipFiles[$Relative] = [BitConverter]::ToString($Hasher.ComputeHash($EntryStream)).Replace('-','') }
                finally { $EntryStream.Dispose() }
            }
        }
        finally { $Hasher.Dispose() }
    }
    finally { $ZipAudit.Dispose() }
    if ($ZipFiles.Count -ne $Expected.Count) { throw "ZIP ($($ZipFiles.Count)) and tagged source ($($Expected.Count)) file counts differ." }
    foreach ($Relative in $Expected.Keys) {
        if (-not $ZipFiles.ContainsKey($Relative) -or $ZipFiles[$Relative] -ne $Expected[$Relative]) {
            throw "ZIP differs from tagged source: $Relative"
        }
    }
    Write-Host "Full tagged-source and ZIP verification: $($Expected.Count) files VERIFIED" -ForegroundColor Green
}
finally {
    if (Test-Path -LiteralPath $AuditRoot) { Remove-Item -LiteralPath $AuditRoot -Recurse -Force }
}

Write-Host "=== SINGLE ADD-ON RELEASE VALIDATION ===" -ForegroundColor Cyan
Write-Host "Add-on:        $AddonId"
Write-Host "Version:       $Version"
Write-Host "Release tag:   $ReleaseTag"
Write-Host "Source commit: $LocalCommit"
Write-Host "ZIP:           $StagedZip"
Write-Host "SHA256:        $Hash"
Write-Host ""
Write-Host ""
Write-Host "=== GITHUB RELEASE VERIFICATION ===" -ForegroundColor Cyan

$Gh = "C:\Program Files\GitHub CLI\gh.exe"

if (-not (Test-Path -LiteralPath $Gh -PathType Leaf)) {
    throw "GitHub CLI not found: $Gh"
}

$RemoteUrl = (& git -C $SourceRepo remote get-url origin)

if ($LASTEXITCODE -ne 0) {
    throw "Unable to determine source GitHub repository."
}

if ($RemoteUrl -notmatch 'github\.com[:/]([^/]+/[^/]+?)(?:\.git)?$') {
    throw "Source remote is not a recognized GitHub repository."
}

$GitHubRepo = $Matches[1]

# Capture native process output without PowerShell 5.1 stderr promotion.
$ProcessInfo = New-Object System.Diagnostics.ProcessStartInfo
$ProcessInfo.FileName = $Gh
$ProcessInfo.Arguments = "api --include repos/$GitHubRepo/releases/tags/$ReleaseTag"
$ProcessInfo.UseShellExecute = $false
$ProcessInfo.RedirectStandardOutput = $true
$ProcessInfo.RedirectStandardError = $true
$ProcessInfo.CreateNoWindow = $true

$Process = New-Object System.Diagnostics.Process
$Process.StartInfo = $ProcessInfo

try {
    if (-not $Process.Start()) {
        throw "Unable to start GitHub CLI."
    }

    $ApiText = $Process.StandardOutput.ReadToEnd()
    $ApiError = $Process.StandardError.ReadToEnd()
    $Process.WaitForExit()
    $ApiExitCode = $Process.ExitCode
}
finally {
    $Process.Dispose()
}

$HttpMatch = [regex]::Match(
    $ApiText,
    '(?m)^HTTP/\S+\s+(\d{3})'
)

if (-not $HttpMatch.Success) {
    throw "GitHub API returned no recognizable HTTP status. $ApiError"
}

$HttpStatus = [int]$HttpMatch.Groups[1].Value

$ReleaseExists = $false

if ($ApiExitCode -ne 0 -and $HttpStatus -eq 404) {
    Write-Host "GitHub Release: NOT YET CREATED" -ForegroundColor Yellow
    Write-Host "Publication required for tag: $ReleaseTag"
}

if ($HttpStatus -eq 200 -and $ApiExitCode -eq 0) {
    $ReleaseExists = $true

$ReleaseJson = & $Gh release view $ReleaseTag `
    --repo $GitHubRepo `
    --json tagName,isDraft,isPrerelease,assets,url

if ($LASTEXITCODE -ne 0) {
    throw "Unable to retrieve GitHub Release asset details."
}

$Release = $ReleaseJson | ConvertFrom-Json
if ($Release.tagName -ne $ReleaseTag -or
    $Release.isDraft -or
    $Release.isPrerelease) {
    throw "GitHub Release tag or publication status is incorrect."
}

$MatchingAssets = @(
    $Release.assets |
        Where-Object { $_.name -eq $ZipName }
)

if ($MatchingAssets.Count -ne 1) {
    throw "Expected exactly one matching GitHub Release ZIP."
}

$RemoteDigest = [string]$MatchingAssets[0].digest

if ($RemoteDigest -ne "sha256:$($Hash.ToLower())") {
    throw "GitHub Release ZIP SHA256 does not match tested ZIP."
}

$LocalSize = (Get-Item -LiteralPath $StagedZip).Length

if ($MatchingAssets[0].size -ne $LocalSize) {
    throw "GitHub Release ZIP size does not match tested ZIP."
}

Write-Host "GitHub repository: $GitHubRepo"
Write-Host "GitHub Release:    $($Release.url)"
Write-Host "ZIP digest:        VERIFIED" -ForegroundColor Green
Write-Host "ZIP size:          VERIFIED" -ForegroundColor Green
}
elseif ($HttpStatus -ne 404 -or $ApiExitCode -eq 0) {
    throw "Unexpected GitHub API response. Refusing publication."
}
# ------------------------------------------------------------
# Publication preflight
# ------------------------------------------------------------

$RepoRoot = Split-Path -Parent $PSScriptRoot
$Publisher = Join-Path $PSScriptRoot "publish_release.ps1"
$RepoAddonDir = Join-Path $RepoRoot $AddonId
$RepoZip = Join-Path $RepoAddonDir $ZipName

if (-not (Test-Path -LiteralPath $Publisher -PathType Leaf)) {
    throw "Kodi repository publisher not found: $Publisher"
}

# Determine permitted paths BEFORE creating a GitHub Release or writing files.
$AllowedPaths = @('addons.xml','addons.xml.md5',"$AddonId/$ZipName")
# Standalone artwork paths must come from the tested package.
$ArtworkPaths = @()

$AssetNodes = $AddonXml.SelectNodes(
    '//extension[@point="xbmc.addon.metadata"]/assets/*'
)

foreach ($AssetNode in @($AssetNodes)) {
    $Value = [string]$AssetNode.InnerText

    if ([string]::IsNullOrWhiteSpace($Value)) {
        continue
    }

    if ($Value -match '^[a-zA-Z]+://') {
        continue
    }

    if ($Value -notmatch '^media[\\/]') {
        continue
    }

    $Normalized = $Value.Replace("\", "/")

    if ($Normalized -match '(^/|(^|/)\.\.(/|$)|^[A-Za-z]:|://)') {
        throw "Unsafe artwork path in addon.xml: $Value"
    }

    $ArtworkPaths += "$AddonId/$Normalized"
}

$AllowedPaths += @($ArtworkPaths | Sort-Object -Unique)

$Branch = (& git -C $RepoRoot branch --show-current)

if ($LASTEXITCODE -ne 0 -or $Branch -ne "main") {
    throw "Kodi repository must be on main."
}

$TrackedChanges = @(& git -C $RepoRoot diff --name-only)
$StagedChanges = @(& git -C $RepoRoot diff --cached --name-only)

if ($LASTEXITCODE -ne 0) {
    throw "Unable to inspect repository changes."
}

if ($TrackedChanges.Count -gt 0 -or $StagedChanges.Count -gt 0) {
    throw "Kodi repository has tracked or staged changes. Refusing publication."
}

$Head = (& git -C $RepoRoot rev-parse HEAD).Trim()
$RemoteHeadText = @(& git -C $RepoRoot ls-remote origin refs/heads/main)

if ($LASTEXITCODE -ne 0 -or $RemoteHeadText.Count -ne 1) {
    throw "Unable to verify remote main branch."
}

$RemoteHead = ($RemoteHeadText[0] -split "\s+")[0]

$ResumePush = $false
if ($Head -ne $RemoteHead) {
    $Parent = (& git -C $RepoRoot rev-parse 'HEAD^').Trim()
    $Subject = (& git -C $RepoRoot log -1 --format=%s).Trim()
    $Committed = @(& git -C $RepoRoot diff-tree --no-commit-id --name-only -r HEAD)
    if ($LASTEXITCODE -ne 0 -or $Parent -ne $RemoteHead -or
        $Subject -ne "Publish $AddonId $Version" -or $Committed.Count -eq 0) {
        throw 'Local and remote Kodi repository commits differ; not a recognized pending release.'
    }
    foreach ($Path in $Committed) {
        if ($Path -notin $AllowedPaths) { throw "Pending commit has unexpected file: $Path" }
    }
    if (-not (Test-Path -LiteralPath $RepoZip -PathType Leaf) -or
        (Get-FileHash -LiteralPath $RepoZip -Algorithm SHA256).Hash -ne $Hash) {
        throw 'Pending commit ZIP does not match tested release.'
    }
    foreach ($ArtPath in $ArtworkPaths) {
        $Relative = $ArtPath.Substring($AddonId.Length + 1).Replace('/', '\')
        $PublishedArt = Join-Path $RepoAddonDir $Relative
        $TestedArt = Join-Path (Join-Path $StageDir "package\$AddonId") $Relative
        if (-not (Test-Path -LiteralPath $PublishedArt -PathType Leaf) -or
            -not (Test-Path -LiteralPath $TestedArt -PathType Leaf) -or
            (Get-FileHash -LiteralPath $PublishedArt -Algorithm SHA256).Hash -ne
            (Get-FileHash -LiteralPath $TestedArt -Algorithm SHA256).Hash) {
            throw "Pending commit artwork mismatch: $ArtPath"
        }
    }
    $ResumePush = $true
    Write-Host 'Recognized a verified local publication commit awaiting push.' -ForegroundColor Yellow
}

# Record all existing untracked files so they cannot be accidentally
# included in the release commit.
$ExistingUntracked = @(
    & git -C $RepoRoot ls-files --others --exclude-standard
)

if ($LASTEXITCODE -ne 0) {
    throw "Unable to inspect existing untracked files."
}

$ExistingAddonUntracked = @(
    $ExistingUntracked |
        Where-Object { $_ -like "$AddonId/*" }
)

if ($ExistingAddonUntracked.Count -gt 0) {
    throw "Untracked files already exist in the target add-on directory."
}

# Existing published ZIP must either be absent or identical.
if (Test-Path -LiteralPath $RepoZip -PathType Leaf) {
    $ExistingHash = (Get-FileHash -LiteralPath $RepoZip -Algorithm SHA256).Hash

    if ($ExistingHash -ne $Hash) {
        throw "Existing Kodi repository ZIP differs from tested ZIP."
    }
}

Write-Host ""
Write-Host "=== PUBLICATION PLAN ===" -ForegroundColor Cyan
Write-Host "GitHub repository: $GitHubRepo"
Write-Host "GitHub Release:    $(if ($ReleaseExists) {'Already verified'} else {'Create required'})"
Write-Host "Kodi branch:       main"
Write-Host "Kodi HEAD:         $Head"
Write-Host "Staged ZIP:        $ZipName"
Write-Host "SHA256:            $Hash"
Write-Host "Unrelated untracked files: $($ExistingUntracked.Count) (preserved)"

if (-not $Execute) {
    Write-Host ""
    Write-Host "Validation passed. DRY RUN ONLY." -ForegroundColor Green
    Write-Host "No files, Git tags, or releases were modified."
    return
}

if ($ResumePush) {
    if (-not $ReleaseExists) {
        throw 'Cannot resume Kodi push: GitHub Release is missing. Resolve manually.'
    }
    & git -C $RepoRoot push origin main
    if ($LASTEXITCODE -ne 0) { throw 'Resume push failed; local commit remains intact.' }
    Write-Host "Resumed publication: pushed verified commit $Head" -ForegroundColor Green
    return
}

# ------------------------------------------------------------
# Create GitHub Release only when missing
# ------------------------------------------------------------

if (-not $ReleaseExists) {
    Write-Host ""
    Write-Host "Creating GitHub Release..." -ForegroundColor Cyan

    & $Gh release create $ReleaseTag $StagedZip `
        --repo $GitHubRepo `
        --verify-tag `
        --title "$AddonId $Version" `
        --notes "Release $Version"

    if ($LASTEXITCODE -ne 0) {
        throw "GitHub Release creation failed."
    }
}

# Verify release asset again, including after a new upload.
$ReleaseJson = & $Gh release view $ReleaseTag `
    --repo $GitHubRepo `
    --json tagName,isDraft,isPrerelease,assets,url

if ($LASTEXITCODE -ne 0) {
    throw "Unable to verify published GitHub Release."
}

$Release = $ReleaseJson | ConvertFrom-Json

if ($Release.tagName -ne $ReleaseTag -or
    $Release.isDraft -or
    $Release.isPrerelease) {
    throw "Published GitHub Release status is incorrect."
}

$MatchingAssets = @(
    $Release.assets |
        Where-Object { $_.name -eq $ZipName }
)

if ($MatchingAssets.Count -ne 1) {
    throw "Published GitHub Release ZIP not found uniquely."
}

$ExpectedDigest = "sha256:$($Hash.ToLower())"
$LocalSize = (Get-Item -LiteralPath $StagedZip).Length

if ([string]$MatchingAssets[0].digest -ne $ExpectedDigest -or
    [long]$MatchingAssets[0].size -ne [long]$LocalSize) {
    throw "Published GitHub Release ZIP does not match tested ZIP."
}

Write-Host "GitHub Release ZIP verified." -ForegroundColor Green

# ------------------------------------------------------------
# Publish to local Kodi repository
# ------------------------------------------------------------

Write-Host ""
Write-Host "Publishing to local Kodi repository..." -ForegroundColor Cyan

& powershell.exe -NoProfile -ExecutionPolicy Bypass `
    -File $Publisher `
    -AddonId $AddonId `
    -StagingRoot $StagingRoot

if ($LASTEXITCODE -ne 0) {
    throw "Kodi repository publisher failed."
}

$PublishedHash = (Get-FileHash -LiteralPath $RepoZip -Algorithm SHA256).Hash

if ($PublishedHash -ne $Hash) {
    throw "Kodi repository ZIP SHA256 mismatch."
}

# ------------------------------------------------------------
# Verify modified paths before staging
# ------------------------------------------------------------

$ChangedTracked = @(
    & git -C $RepoRoot diff --name-only
)

if ($LASTEXITCODE -ne 0) {
    throw "Unable to inspect modified repository files."
}

$CurrentUntracked = @(
    & git -C $RepoRoot ls-files --others --exclude-standard
)

if ($LASTEXITCODE -ne 0) {
    throw "Unable to inspect new repository files."
}

$NewUntracked = @(
    $CurrentUntracked |
        Where-Object { $_ -notin $ExistingUntracked }
)

$ChangedPaths = @(
    $ChangedTracked
    $NewUntracked
) | Where-Object { $_ } | Select-Object -Unique

foreach ($ChangedPath in $ChangedPaths) {
    if ($ChangedPath -notin $AllowedPaths) {
        throw "Unexpected repository modification: $ChangedPath"
    }
}

Write-Host ""
Write-Host "=== APPROVED CHANGES ===" -ForegroundColor Cyan

foreach ($ChangedPath in $ChangedPaths) {
    Write-Host $ChangedPath
}

if ($ChangedPaths.Count -eq 0) {
    Write-Host "Kodi repository already matches the tested release." -ForegroundColor Green
    return
}

# ------------------------------------------------------------
# Stage only approved release files
# ------------------------------------------------------------

& git -C $RepoRoot add -- $ChangedPaths

if ($LASTEXITCODE -ne 0) {
    throw "Unable to stage approved release files."
}

$StagedPaths = @(
    & git -C $RepoRoot diff --cached --name-only
)

if ($LASTEXITCODE -ne 0) {
    throw "Unable to inspect staged release files."
}

foreach ($StagedPath in $StagedPaths) {
    if ($StagedPath -notin $AllowedPaths) {
        throw "Unexpected staged file: $StagedPath"
    }
}

if ($StagedPaths.Count -eq 0) {
    throw "No release files were staged."
}

# ------------------------------------------------------------
# Commit and push
# ------------------------------------------------------------

& git -C $RepoRoot commit -m "Publish $AddonId $Version"

if ($LASTEXITCODE -ne 0) {
    throw "Kodi repository commit failed."
}

$NewHead = (& git -C $RepoRoot rev-parse HEAD).Trim()

$CommittedPaths = @(
    & git -C $RepoRoot diff-tree --no-commit-id --name-only -r $NewHead
)

if ($LASTEXITCODE -ne 0) {
    throw "Unable to inspect publication commit."
}

foreach ($CommittedPath in $CommittedPaths) {
    if ($CommittedPath -notin $AllowedPaths) {
        throw "Publication commit contains unexpected file: $CommittedPath"
    }
}

& git -C $RepoRoot push origin main

if ($LASTEXITCODE -ne 0) {
    throw "Kodi repository push failed. Local commit remains available."
}

Write-Host ""
Write-Host "============================================================" -ForegroundColor Green
Write-Host " SINGLE ADD-ON PUBLICATION COMPLETE" -ForegroundColor Green
Write-Host "============================================================" -ForegroundColor Green
Write-Host "Add-on:      $AddonId"
Write-Host "Version:     $Version"
Write-Host "ZIP SHA256:  $Hash"
Write-Host "GitHub:      $($Release.url)"
Write-Host "Kodi commit: $NewHead"
Write-Host ""
Write-Host "GitHub push completed. GitHub Pages deployment may take additional time."
