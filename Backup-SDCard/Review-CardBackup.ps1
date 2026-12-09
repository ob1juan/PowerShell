<#
.SYNOPSIS
    Moves input files to their expected Card Backup location and separates duplicates.

.DESCRIPTION
    Files are assigned the same dated destination used by Backup-SDCard.ps1,
    including the LastWriteTime date, extension-based type folder, camera
    profile brand, and optional Orion layout. Files with missing destinations
    are moved into their expected location. When an identical file already
    exists there, the input file is moved under
    <inputFolder>\duplicates while preserving its relative path.

    Files already in the correct location are left unchanged. Checksum
    conflicts are reported and left unchanged; existing files are never
    overwritten.

    Folders named duplicates or to-be-recycled (the legacy name) are excluded
    at every depth without scanning their contents. Input folders inside either
    excluded folder are also skipped.

    Displays scanning status, the current file, per-file results, and overall
    review progress with estimated time remaining, including when using -WhatIf.
    Estimates use elapsed time per completed file and update at file boundaries.

.PARAMETER inputFolder
    Folder containing files to review. Files may also come from a date folder
    inside cardBackupFolder; the standard Card Backup path is used to recover
    the original parent folder in that case.

.PARAMETER cardBackupFolder
    Root of the Card Backup folder structure. Defaults to the same
    platform-specific path as Backup-SDCard.ps1 when omitted.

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

    [Parameter(Position = 1)]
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

Import-Module -Name (Join-Path $PSScriptRoot "CardBackup.Environment.psm1") -Force -ErrorAction Stop
Import-Module -Name (Join-Path $PSScriptRoot "CardBackup.Paths.psm1") -ErrorAction Stop

$folders = Resolve-CardBackupFolders -outputDir $cardBackupFolder -orionBackupPath $orionBackupPath
$cardBackupFolder = $folders.OutputDir

function Resolve-ExistingDirectory([string]$path, [string]$parameterName) {
    $item = Get-Item -LiteralPath $path -ErrorAction Stop
    if (-not $item.PSIsContainer) {
        throw "-$parameterName '$path' is not a directory."
    }

    return [IO.Path]::TrimEndingDirectorySeparator($item.FullName)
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

function Split-RelativePath([string]$path) {
    if ([string]::IsNullOrWhiteSpace($path)) {
        return @()
    }

    return @($path -split '[\\/]' | Where-Object { $_ -ne "" })
}

function Get-ReviewFile([string]$inputRoot) {
    $excludedFolders = @("duplicates", "to-be-recycled")
    foreach ($part in (Split-RelativePath -path $inputRoot)) {
        if ($part -in $excludedFolders) {
            Write-Host "Skipping excluded duplicate input '$inputRoot'."
            return
        }
    }

    $directories = [Collections.Generic.Stack[string]]::new()
    $directories.Push($inputRoot)
    while ($directories.Count -gt 0) {
        $directory = $directories.Pop()
        foreach ($item in (Get-ChildItem -LiteralPath $directory -ErrorAction Stop)) {
            if ($item.PSIsContainer) {
                if ($item.Name -in $excludedFolders) {
                    Write-Host "Skipping duplicate folder '$($item.FullName)'."
                    continue
                }
                if (-not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                    $directories.Push($item.FullName)
                }
            }
            elseif ($item -is [IO.FileInfo]) {
                $item
            }
        }
    }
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
    $category = Get-CardBackupFileCategory -file $file
    $context = Get-SourceContext -file $file -inputRoot $inputRoot -cardRoot $cardRoot -category $category
    return Get-CardBackupFilePath `
        -file $file `
        -backupRoot $cardRoot `
        -parent $context.Parent `
        -profileDirectory $context.ProfileDirectory `
        -orionRoot $resolvedOrionRoot `
        -useOrion:$useOrion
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

function Move-ReviewFile([IO.FileInfo]$file, [string]$destination) {
    $parent = [IO.Path]::GetDirectoryName($destination)
    if (-not (Test-Path -LiteralPath $parent -PathType Container)) {
        New-Item -Path $parent -ItemType Directory -ErrorAction Stop | Out-Null
    }

    # Never replace a file that appears after the initial destination check.
    [IO.File]::Move($file.FullName, $destination, $false)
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
    Write-Host "$($action): $message"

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
$resolvedRecycleFolder = Join-Path $resolvedInputFolder "duplicates"
$resolvedOrionFolder = Resolve-CardBackupPath -path $folders.OrionBackupDir
$resolvedLogPath = if ($logPath) {
    Resolve-CardBackupPath -path $logPath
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

$progressActivity = "Reviewing Card Backup files"
$reviewed = 0
$reviewTimer = [Diagnostics.Stopwatch]::new()
$counts = @{
    AlreadyCorrect = 0
    MovedToRecycle = 0
    ExpectedMissing = 0
    ChecksumMismatch = 0
    Failed = 0
    WouldMoveToRecycle = 0
    Relocated = 0
    WouldRelocate = 0
}

try {
    Write-Host "Scanning files in '$resolvedInputFolder'..."
    Write-Progress -Activity $progressActivity -Status "Scanning input files... | ETA: calculating..." -SecondsRemaining -1

    $files = @(
        Get-ReviewFile -inputRoot $resolvedInputFolder |
            Where-Object {
                -not (Test-SamePath -firstPath $_.FullName -secondPath $resolvedLogPath)
            }
    )
    Write-Host "Found $($files.Count) file(s) to review."
    $reviewTimer.Start()

    foreach ($file in $files) {
        Write-Host "[$($reviewed + 1)/$($files.Count)] Reviewing '$($file.FullName)'"
        $progress = Get-CardBackupProgress `
            -completedFiles $reviewed `
            -totalFiles $files.Count `
            -elapsed $reviewTimer.Elapsed `
            -status "$reviewed of $($files.Count) file(s) reviewed"
        Write-Progress -Activity $progressActivity -CurrentOperation $file.FullName @progress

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
                    -message "Expected Card Backup file does not exist; input requires relocation." `
                    -source $file.FullName `
                    -expectedDestination $expectedDestination

                if (-not $PSCmdlet.ShouldProcess(
                    $file.FullName,
                    "Move to expected Card Backup location '$expectedDestination'"
                )) {
                    $counts.WouldRelocate++
                    Write-Host "WouldRelocate: Input would be moved to '$expectedDestination'."
                    continue
                }

                Write-AuditRecord `
                    -auditPath $resolvedLogPath `
                    -action "RelocatePending" `
                    -success $true `
                    -message "Moving input to its expected Card Backup location." `
                    -source $file.FullName `
                    -expectedDestination $expectedDestination

                try {
                    Move-ReviewFile -file $file -destination $expectedDestination
                }
                catch {
                    $counts.Failed++
                    Write-AuditRecord `
                        -auditPath $resolvedLogPath `
                        -action "RelocateFailed" `
                        -success $false `
                        -message $_.Exception.Message `
                        -source $file.FullName `
                        -expectedDestination $expectedDestination
                    continue
                }

                $counts.Relocated++
                Write-AuditRecord `
                    -auditPath $resolvedLogPath `
                    -action "Relocated" `
                    -success $true `
                    -message "Input moved to its expected Card Backup location." `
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
                Write-Host "WouldMoveToRecycle: Verified duplicate would be moved to '$recycleDestination'."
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
                Move-ReviewFile -file $file -destination $recycleDestination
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
                -message "Verified duplicate moved to the duplicates folder." `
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
        finally {
            $reviewed++
            $progress = Get-CardBackupProgress `
                -completedFiles $reviewed `
                -totalFiles $files.Count `
                -elapsed $reviewTimer.Elapsed `
                -status "$reviewed of $($files.Count) file(s) reviewed"
            Write-Progress -Activity $progressActivity -CurrentOperation $file.FullName @progress
        }
    }
}
finally {
    $reviewTimer.Stop()
    Write-Progress -Activity $progressActivity -Completed
}

$summaryMessage = (
    "Reviewed $($files.Count) file(s): " +
    "$($counts.Relocated) relocated, " +
    "$($counts.MovedToRecycle) duplicates moved, " +
    "$($counts.AlreadyCorrect) already correct, " +
    "$($counts.ExpectedMissing) destinations initially missing, " +
    "$($counts.ChecksumMismatch) mismatched, " +
    "$($counts.Failed) failed, " +
    "$($counts.WouldRelocate) would relocate, " +
    "$($counts.WouldMoveToRecycle) duplicates would move."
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
    Relocated = $counts.Relocated
    WouldRelocate = $counts.WouldRelocate
}
