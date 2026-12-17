param(
    [Parameter(Mandatory = $true)]
    [string]$SourceRepo,

    [Parameter(Mandatory = $true)]
    [string]$AddonId,

    [Parameter(Mandatory = $true)]
    [string]$ReleaseTag,

    [string]$StagingRoot = "C:\GitHub\_release_staging"
)

$ErrorActionPreference = "Stop"

Add-Type -AssemblyName System.IO.Compression.FileSystem

$SourceRepo = (Resolve-Path -LiteralPath $SourceRepo).Path
$StageDir = Join-Path $StagingRoot $AddonId
$StagedRoot = Join-Path $StageDir "package\$AddonId"
$StagedXmlPath = Join-Path $StagedRoot "addon.xml"

Write-Host ""
Write-Host "========================================"
Write-Host " Local Release Package Validator"
Write-Host "========================================"

if (-not (Test-Path -LiteralPath $StagedXmlPath -PathType Leaf)) {
    throw "Staged addon.xml not found: $StagedXmlPath"
}

[xml]$StagedXml = Get-Content -LiteralPath $StagedXmlPath -Raw

$Version = [string]$StagedXml.addon.version

if ([string]$StagedXml.addon.id -ne $AddonId) {
    throw "Staged add-on ID mismatch."
}

if ($ReleaseTag -ne $Version) {
    throw "Release tag does not match staged version."
}

$ZipPath = Join-Path $StageDir "$AddonId-$Version.zip"

if (-not (Test-Path -LiteralPath $ZipPath -PathType Leaf)) {
    throw "Staged ZIP not found: $ZipPath"
}

$TagCommit = & git -C $SourceRepo rev-parse --verify "$ReleaseTag^{commit}"

if ($LASTEXITCODE -ne 0 -or -not $TagCommit) {
    throw "Local release tag not found."
}

$TagCommit = ($TagCommit | Select-Object -First 1).Trim()

Write-Host "Add-on:  $AddonId"
Write-Host "Version: $Version"
Write-Host "Tag:     $ReleaseTag"
Write-Host "Commit:  $TagCommit"
Write-Host "ZIP:     $ZipPath"

$AuditRoot = Join-Path ([System.IO.Path]::GetTempPath()) (
    "release-validation-" + [guid]::NewGuid().ToString("N")
)

$AuditExport = Join-Path $AuditRoot "export"
$AuditTar = Join-Path $AuditRoot "tag.tar"

New-Item -ItemType Directory -Path $AuditExport -Force | Out-Null

try {
    & git -C $SourceRepo archive --format=tar "--output=$AuditTar" $ReleaseTag

    if ($LASTEXITCODE -ne 0) {
        throw "Cannot archive tagged source."
    }

    & tar.exe -xf $AuditTar -C $AuditExport

    if ($LASTEXITCODE -ne 0) {
        throw "Cannot extract tagged source."
    }

    $ExcludedDirs = @(
        "tests", "tools", ".build", ".github", ".vscode",
        "__pycache__", ".pytest_cache", ".mypy_cache"
    )

    $ExcludedNames = @(
        ".flake8", ".gitignore", ".gitattributes",
        "pytest.ini", "GitVersion.yml",
        "NOTES.md", "requirements.txt", ".pypirc", "MANIFEST.in", "setup.cfg", "setup.py"
    )

    $ExcludedExtensions = @(
        ".pyc", ".pyo", ".bak", ".tmp", ".log"
    )

    Get-ChildItem -LiteralPath $AuditExport -Recurse -Directory -Force |
        Where-Object { $_.Name -in $ExcludedDirs } |
        Sort-Object { $_.FullName.Length } -Descending |
        ForEach-Object {
            if (Test-Path -LiteralPath $_.FullName) {
                Remove-Item -LiteralPath $_.FullName -Recurse -Force
            }
        }

    Get-ChildItem -LiteralPath $AuditExport -Recurse -File -Force |
        Where-Object {
            $_.Name -in $ExcludedNames -or
            $_.Extension -in $ExcludedExtensions
        } |
        Remove-Item -Force

    [xml]$SourceXml = Get-Content -LiteralPath (
        Join-Path $AuditExport "addon.xml"
    ) -Raw

    if ([string]$SourceXml.addon.id -ne $AddonId -or
        [string]$SourceXml.addon.version -ne $Version) {
        throw "Tagged source metadata differs from staged release."
    }

    $Expected = @{}

    foreach ($File in @(
        Get-ChildItem -LiteralPath $AuditExport -Recurse -File -Force
    )) {
        $Relative = $File.FullName.Substring(
            $AuditExport.Length
        ).TrimStart('\','/').Replace('\','/')

        if ($Expected.ContainsKey($Relative)) {
            throw "Duplicate source path: $Relative"
        }

        $Expected[$Relative] = (
            Get-FileHash -LiteralPath $File.FullName -Algorithm SHA256
        ).Hash
    }

    $StagedFiles = @{}

    foreach ($File in @(
        Get-ChildItem -LiteralPath $StagedRoot -Recurse -File -Force
    )) {
        $Relative = $File.FullName.Substring(
            $StagedRoot.Length
        ).TrimStart('\','/').Replace('\','/')

        if ($StagedFiles.ContainsKey($Relative)) {
            throw "Duplicate staged path: $Relative"
        }

        $StagedFiles[$Relative] = (
            Get-FileHash -LiteralPath $File.FullName -Algorithm SHA256
        ).Hash
    }

    if ($Expected.Count -ne $StagedFiles.Count) {
        throw "Tagged source and staged file counts differ."
    }

    foreach ($Relative in $Expected.Keys) {
        if (-not $StagedFiles.ContainsKey($Relative) -or
            $StagedFiles[$Relative] -ne $Expected[$Relative]) {
            throw "Staged package differs from tagged source: $Relative"
        }
    }

    Write-Host "Staged package: VERIFIED" -ForegroundColor Green

    $ZipFiles = @{}
    $ZipAudit = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)

    try {
        $Hasher = [System.Security.Cryptography.SHA256]::Create()

        try {
            foreach ($ZipEntry in $ZipAudit.Entries) {
                $EntryName = $ZipEntry.FullName

                if (-not $EntryName.StartsWith(
                        "$AddonId/",
                        [System.StringComparison]::Ordinal
                    ) -or
                    $EntryName -match '\\' -or
                    $EntryName -match '(^|/)\.\.?(/|$)' -or
                    $EntryName -match '(^|/)[A-Za-z]:') {
                    throw "Unsafe ZIP entry: $EntryName"
                }

                if ([string]::IsNullOrEmpty($ZipEntry.Name)) {
                    continue
                }

                $Relative = $EntryName.Substring($AddonId.Length + 1)

                if ($ZipFiles.ContainsKey($Relative)) {
                    throw "Duplicate ZIP entry: $Relative"
                }

                $EntryStream = $ZipEntry.Open()

                try {
                    $ZipFiles[$Relative] = [BitConverter]::ToString(
                        $Hasher.ComputeHash($EntryStream)
                    ).Replace('-', '')
                }
                finally {
                    $EntryStream.Dispose()
                }
            }
        }
        finally {
            $Hasher.Dispose()
        }
    }
    finally {
        $ZipAudit.Dispose()
    }

    if ($ZipFiles.Count -ne $Expected.Count) {
        throw "ZIP and tagged source file counts differ."
    }

    foreach ($Relative in $Expected.Keys) {
        if (-not $ZipFiles.ContainsKey($Relative) -or
            $ZipFiles[$Relative] -ne $Expected[$Relative]) {
            throw "ZIP differs from tagged source: $Relative"
        }
    }

    $ZipHash = (
        Get-FileHash -LiteralPath $ZipPath -Algorithm SHA256
    ).Hash.ToLowerInvariant()

    Write-Host "ZIP contents:   VERIFIED" -ForegroundColor Green
    Write-Host "Files verified: $($Expected.Count)"
    Write-Host "ZIP SHA256:     $ZipHash"

    Write-Host ""
    Write-Host "LOCAL RELEASE VALIDATION PASSED" -ForegroundColor Green
    Write-Host "No files rebuilt or published."
}
finally {
    if (Test-Path -LiteralPath $AuditRoot) {
        Remove-Item -LiteralPath $AuditRoot -Recurse -Force
    }
}
