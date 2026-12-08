<#
.SYNOPSIS
    Reviews input files against their expected Card Backup location.

.DESCRIPTION
    Files are assigned the same dated destination used by Backup-SDCard.ps1,
    including the LastWriteTime date, extension-based type folder, camera
    profile brand, and optional Orion layout. When an identical file already
    exists at the expected destination, the input file is moved under
    <inputFolder>\to-be-recycled while preserving its relative path.

    Missing destinations and checksum conflicts are only reported. The script
    never copies over a Card Backup file or deletes input.

.PARAMETER inputFolder
    Folder containing files to review. Files may also come from a date folder
    inside cardBackupFolder; the standard Card Backup path is used to recover
    the original parent folder in that case.

.PARAMETER cardBackupFolder
    Root of the Card Backup folder structure.

.PARAMETER logPath
    CSV audit log path. Defaults to Review-CardBackup-Log.csv in inputFolder.

.PARAMETER backupForOrion
    Use the Orion JPG destination layout instead of the standard JPG folders.

.PARAMETER orionBackupPath
    Base path for Orion backups. Defaults to cardBackupFolder.

.EXAMPLE
    .\Review-CardBackup.ps1 -inputFolder D:\DCIM -cardBackupFolder S:\Card Backup

.EXAMPLE
    .\Review-CardBackup.ps1 -inputFolder 'S:\Card Backup\2026\2026-12-07' -cardBackupFolder 'S:\Card Backup' -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param (
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateNotNullOrEmpty()]
    [string]
    $inputFolder,

    [Parameter(Mandatory = $true, Position = 1)]
    [ValidateNotNullOrEmpty()]
    [Alias("CardBackup", "cardBackupPath")]
    [string]
    $cardBackupFolder,

    [string]
    $logPath,

    [switch]
    $backupForOrion,

    [string]
    $orionBackupPath
)

$ErrorActionPreference = "Stop"

$rawExts = @(
    ".cr2", ".cr3", ".arw", ".raf", ".raw", ".rwl", ".dng", ".nef", ".nrw",
    ".orf", ".rw2", ".pef", ".srw", ".srf", ".sr2", ".kdc", ".dcr", ".mrw",
    ".erf", ".3fr"
)
$videoExts = @(
    ".mov", ".mp4", ".wmv", ".m4v", ".lrv", ".avi", ".mts", ".m2ts", ".mpg",
    ".mpeg", ".3gp", ".3g2", ".mkv", ".flv", ".webm", ".vob", ".ogv", ".ogg",
    ".qt", ".asf", ".insv", ".insp"
)
$tifExts = @(".tif", ".tiff", ".psd", ".psb")
$jpgExts = @(".jpg", ".jpeg", ".jpe", ".jif", ".jfif", ".jfi")
$heifExts = @(".hif", ".heif", ".heic")
$audioExts = @(".mp3", ".wav", ".aac")
$cameraProfiles = @(
    @{ Brand = "Sony"; Extension = ".dat" },
    @{ Brand = "Leica"; Extension = ".lcs" }
)

function Resolve-ExistingDirectory([string]$path, [string]$parameterName) {
    $item = Get-Item -LiteralPath $path -ErrorAction Stop
    if (-not $item.PSIsContainer) {
        throw "-$parameterName '$path' is not a directory."
    }

    return [IO.Path]::TrimEndingDirectorySeparator($item.FullName)
}

function Resolve-UnresolvedPath([string]$path) {
    return [IO.Path]::GetFullPath(
        $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($path)
    )
}

function Test-PathWithin([string]$root, [string]$path) {
    $relativePath = [IO.Path]::GetRelativePath($root, $path)
    return -not [IO.Path]::IsPathRooted($relativePath) -and
        $relativePath -ne ".." -and
        -not ($relativePath -match '^\.\.[\\/]')
}

function Test-SamePath([string]$firstPath, [string]$secondPath) {
    $comparison = if ($IsWindows) {
        [StringComparison]::OrdinalIgnoreCase
    } else {
        [StringComparison]::Ordinal
    }

    return [string]::Equals(
        [IO.Path]::GetFullPath($firstPath),
        [IO.Path]::GetFullPath($secondPath),
        $comparison
    )
}

function Get-FileCategory([IO.FileInfo]$file) {
    $extension = $file.Extension
    if ($jpgExts -contains $extension) {
        return [pscustomobject]@{ Type = "jpg"; TypeFolder = "jpg"; Brand = $null }
    }
    if ($tifExts -contains $extension) {
        return [pscustomobject]@{ Type = "tif"; TypeFolder = "tif"; Brand = $null }
    }
    if ($heifExts -contains $extension) {
        return [pscustomobject]@{ Type = "heif"; TypeFolder = "heif"; Brand = $null }
    }
    if ($rawExts -contains $extension) {
        return [pscustomobject]@{ Type = "raw"; TypeFolder = "raw"; Brand = $null }
    }
    if ($videoExts -contains $extension) {
        return [pscustomobject]@{ Type = "video"; TypeFolder = "video"; Brand = $null }
    }
    $profile = $cameraProfiles | Where-Object { $_.Extension -eq $extension } | Select-Object -First 1
    if ($profile) {
        return [pscustomobject]@{ Type = "profile"; TypeFolder = $null; Brand = $profile.Brand }
    }
    if ($audioExts -contains $extension) {
        return [pscustomobject]@{ Type = "audio"; TypeFolder = "audio"; Brand = $null }
    }

    return [pscustomobject]@{ Type = "unknown"; TypeFolder = "unknown"; Brand = $null }
}

function Split-RelativePath([string]$path) {
    if ([string]::IsNullOrWhiteSpace($path)) {
        return @()
    }

    return @($path -split '[\\/]' | Where-Object { $_ -ne "" })
}

function Get-SourceContext(
    [IO.FileInfo]$file,
    [string]$inputRoot,
    [string]$cardRoot,
    $category
) {
    $parent = $file.Directory.Name
    $profileDirectory = ""
    $inputRelativePath = [IO.Path]::GetRelativePath($inputRoot, $file.FullName)
    $inputRelativeDirectory = [IO.Path]::GetDirectoryName($inputRelativePath)
    if (-not [string]::IsNullOrWhiteSpace($inputRelativeDirectory)) {
        $profileDirectory = $inputRelativeDirectory
    }

    if (Test-PathWithin -root $cardRoot -path $file.FullName) {
        $cardRelativePath = [IO.Path]::GetRelativePath($cardRoot, $file.FullName)
        $parts = @(Split-RelativePath -path $cardRelativePath)

        if (
            $category.Type -eq "profile" -and
            $parts.Count -ge 5 -and
            $parts[0] -eq "Profiles"
        ) {
            $profileDirectory = if ($parts.Count -gt 5) {
                $parts[4..($parts.Count - 2)] -join [IO.Path]::DirectorySeparatorChar
            } else {
                ""
            }
        }
        elseif (
            $category.Type -ne "profile" -and
            $parts.Count -ge 5 -and
            $parts[$parts.Count - 2] -eq $category.TypeFolder
        ) {
            $parent = $parts[$parts.Count - 3]
        }
    }

    if ($category.Type -eq "unknown") {
        $parent = "other"
    }

    return [pscustomobject]@{
        Parent = $parent
        ProfileDirectory = $profileDirectory
    }
}

function Get-ExpectedBackupPath(
    [IO.FileInfo]$file,
    [string]$inputRoot,
    [string]$cardRoot,
    [string]$resolvedOrionRoot,
    [switch]$useOrion
) {
    $category = Get-FileCategory -file $file
    $context = Get-SourceContext -file $file -inputRoot $inputRoot -cardRoot $cardRoot -category $category
    $fileDate = $file.LastWriteTime
    $year = $fileDate.Year.ToString()
    $dateFolder = $fileDate.ToString("yyyy-MM-dd")

    if ($useOrion -and $category.Type -eq "jpg") {
        $folder = Join-Path $resolvedOrionRoot $year
        $folder = Join-Path $folder $dateFolder
        $folder = Join-Path $folder "Orion"
        return Join-Path $folder $file.Name
    }

    if ($category.Type -eq "profile") {
        $folder = Join-Path $cardRoot "Profiles"
        $folder = Join-Path $folder $category.Brand
        $folder = Join-Path $folder $year
        $folder = Join-Path $folder $dateFolder
        if (-not [string]::IsNullOrWhiteSpace($context.ProfileDirectory)) {
            $folder = Join-Path $folder $context.ProfileDirectory
        }

        return Join-Path $folder $file.Name
    }

    $folder = Join-Path $cardRoot $year
    $folder = Join-Path $folder $dateFolder
    $folder = Join-Path $folder $context.Parent
    $folder = Join-Path $folder $category.TypeFolder
    return Join-Path $folder $file.Name
}

function Get-RecyclePath(
    [IO.FileInfo]$file,
    [string]$inputRoot,
    [string]$recycleRoot
) {
    $relativePath = [IO.Path]::GetRelativePath($inputRoot, $file.FullName)
    $candidate = Join-Path $recycleRoot $relativePath
    if (-not (Test-Path -LiteralPath $candidate)) {
        return $candidate
    }

    $directory = [IO.Path]::GetDirectoryName($candidate)
    $baseName = [IO.Path]::GetFileNameWithoutExtension($candidate)
    $extension = [IO.Path]::GetExtension($candidate)
    $counter = 1
    do {
        $candidate = Join-Path $directory "$baseName`_$counter$extension"
        $counter++
    } while (Test-Path -LiteralPath $candidate)

    return $candidate
}

function Write-AuditRecord(
    [string]$auditPath,
    [string]$action,
    [bool]$success,
    [string]$message,
    [string]$source = $null,
    [string]$expectedDestination = $null,
    [string]$recycleDestination = $null,
    [string]$sourceHash = $null,
    [string]$destinationHash = $null
) {
    if ($WhatIfPreference) {
        return
    }

    [pscustomobject]@{
        Timestamp = (Get-Date).ToString("o")
        Action = $action
        Success = $success
        Message = $message
        Source = $source
        ExpectedDestination = $expectedDestination
        RecycleDestination = $recycleDestination
        SourceHash = $sourceHash
        DestinationHash = $destinationHash
    } | Export-Csv -LiteralPath $auditPath -Append -ErrorAction Stop

    $stream = [IO.File]::Open(
        $auditPath,
        [IO.FileMode]::Open,
        [IO.FileAccess]::Write,
        [IO.FileShare]::Read
    )
    try { $stream.Flush($true) } finally { $stream.Dispose() }
}

$resolvedInputFolder = Resolve-ExistingDirectory -path $inputFolder -parameterName "inputFolder"
$resolvedCardBackupFolder = Resolve-ExistingDirectory -path $cardBackupFolder -parameterName "cardBackupFolder"
$resolvedRecycleFolder = Join-Path $resolvedInputFolder "to-be-recycled"
$resolvedOrionFolder = if ($orionBackupPath) {
    Resolve-UnresolvedPath -path $orionBackupPath
} else {
    $resolvedCardBackupFolder
}
$resolvedLogPath = if ($logPath) {
    Resolve-UnresolvedPath -path $logPath
} else {
    Join-Path $resolvedInputFolder "Review-CardBackup-Log.csv"
}

$logParent = [IO.Path]::GetDirectoryName($resolvedLogPath)
if (
    -not $WhatIfPreference -and
    -not (Test-Path -LiteralPath $logParent -PathType Container)
) {
    New-Item -Path $logParent -ItemType Directory -ErrorAction Stop | Out-Null
}

$files = @(
    Get-ChildItem -LiteralPath $resolvedInputFolder -File -Recurse -ErrorAction Stop |
        Where-Object {
            -not (Test-SamePath -firstPath $_.FullName -secondPath $resolvedLogPath) -and
            -not (Test-PathWithin -root $resolvedRecycleFolder -path $_.FullName)
        }
)

$counts = @{
    AlreadyCorrect = 0
    MovedToRecycle = 0
    ExpectedMissing = 0
    ChecksumMismatch = 0
    Failed = 0
    WouldMoveToRecycle = 0
}

foreach ($file in $files) {
    $expectedDestination = $null
    try {
        $expectedDestination = Get-ExpectedBackupPath `
            -file $file `
            -inputRoot $resolvedInputFolder `
            -cardRoot $resolvedCardBackupFolder `
            -resolvedOrionRoot $resolvedOrionFolder `
            -useOrion:$backupForOrion

        if (Test-SamePath -firstPath $file.FullName -secondPath $expectedDestination) {
            $counts.AlreadyCorrect++
            Write-AuditRecord `
                -auditPath $resolvedLogPath `
                -action "AlreadyCorrect" `
                -success $true `
                -message "Input file is already in its expected Card Backup location." `
                -source $file.FullName `
                -expectedDestination $expectedDestination
            continue
        }

        if (-not (Test-Path -LiteralPath $expectedDestination -PathType Leaf)) {
            $counts.ExpectedMissing++
            Write-AuditRecord `
                -auditPath $resolvedLogPath `
                -action "ExpectedMissing" `
                -success $false `
                -message "Expected Card Backup file does not exist; input was left unchanged." `
                -source $file.FullName `
                -expectedDestination $expectedDestination
            continue
        }

        $sourceHash = (Get-FileHash -LiteralPath $file.FullName -Algorithm MD5 -ErrorAction Stop).Hash
        $destinationHash = (
            Get-FileHash -LiteralPath $expectedDestination -Algorithm MD5 -ErrorAction Stop
        ).Hash
        if ($sourceHash -ne $destinationHash) {
            $counts.ChecksumMismatch++
            Write-AuditRecord `
                -auditPath $resolvedLogPath `
                -action "ChecksumMismatch" `
                -success $false `
                -message "Expected file has different contents; input was left unchanged." `
                -source $file.FullName `
                -expectedDestination $expectedDestination `
                -sourceHash $sourceHash `
                -destinationHash $destinationHash
            continue
        }

        $recycleDestination = Get-RecyclePath `
            -file $file `
            -inputRoot $resolvedInputFolder `
            -recycleRoot $resolvedRecycleFolder

        if (-not $PSCmdlet.ShouldProcess(
            $file.FullName,
            "Move verified duplicate to '$recycleDestination'"
        )) {
            $counts.WouldMoveToRecycle++
            continue
        }

        Write-AuditRecord `
            -auditPath $resolvedLogPath `
            -action "MovePending" `
            -success $true `
            -message "Card Backup destination was checksum-verified before moving." `
            -source $file.FullName `
            -expectedDestination $expectedDestination `
            -recycleDestination $recycleDestination `
            -sourceHash $sourceHash `
            -destinationHash $destinationHash

        try {
            $recycleParent = [IO.Path]::GetDirectoryName($recycleDestination)
            if (-not (Test-Path -LiteralPath $recycleParent -PathType Container)) {
                New-Item -Path $recycleParent -ItemType Directory -ErrorAction Stop | Out-Null
            }
            Move-Item -LiteralPath $file.FullName -Destination $recycleDestination -ErrorAction Stop
        }
        catch {
            $counts.Failed++
            Write-AuditRecord `
                -auditPath $resolvedLogPath `
                -action "MoveFailed" `
                -success $false `
                -message $_.Exception.Message `
                -source $file.FullName `
                -expectedDestination $expectedDestination `
                -recycleDestination $recycleDestination `
                -sourceHash $sourceHash `
                -destinationHash $destinationHash
            continue
        }

        $counts.MovedToRecycle++
        Write-AuditRecord `
            -auditPath $resolvedLogPath `
            -action "MovedToRecycle" `
            -success $true `
            -message "Verified duplicate moved to the recycle folder." `
            -source $file.FullName `
            -expectedDestination $expectedDestination `
            -recycleDestination $recycleDestination `
            -sourceHash $sourceHash `
            -destinationHash $destinationHash
    }
    catch {
        $counts.Failed++
        Write-AuditRecord `
            -auditPath $resolvedLogPath `
            -action "ReviewFailed" `
            -success $false `
            -message $_.Exception.Message `
            -source $file.FullName `
            -expectedDestination $expectedDestination
    }
}

$summaryMessage = (
    "Reviewed $($files.Count) file(s): " +
    "$($counts.MovedToRecycle) moved, " +
    "$($counts.AlreadyCorrect) already correct, " +
    "$($counts.ExpectedMissing) missing, " +
    "$($counts.ChecksumMismatch) mismatched, " +
    "$($counts.Failed) failed, " +
    "$($counts.WouldMoveToRecycle) would move."
)
Write-AuditRecord `
    -auditPath $resolvedLogPath `
    -action "Summary" `
    -success ($counts.Failed -eq 0 -and $counts.ChecksumMismatch -eq 0) `
    -message $summaryMessage

[pscustomobject]@{
    InputFolder = $resolvedInputFolder
    CardBackupFolder = $resolvedCardBackupFolder
    LogPath = $resolvedLogPath
    RecycleFolder = $resolvedRecycleFolder
    Reviewed = $files.Count
    Moved = $counts.MovedToRecycle
    AlreadyCorrect = $counts.AlreadyCorrect
    ExpectedMissing = $counts.ExpectedMissing
    ChecksumMismatch = $counts.ChecksumMismatch
    Failed = $counts.Failed
    WouldMove = $counts.WouldMoveToRecycle
}
