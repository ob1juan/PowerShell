function Get-CardBackupPlatform {
    if ($IsMacOS) {
        return "MacOS"
    }
    if ($IsWindows) {
        return "Windows"
    }
    if ($IsLinux) {
        return "Linux"
    }

    throw "Could not determine this operating system. Card Backup supports macOS, Windows, and Linux."
}

function Get-CardBackupDefaultFolders {
    param(
        [ValidateSet("MacOS", "Windows", "Linux")]
        [string]$platform = (Get-CardBackupPlatform)
    )

    switch ($platform) {
        "MacOS" {
            $separator = "/"
            $outputDir = "/Volumes/MediaFiles/Card Backup"
            $photosInProgressVolumePath = "/Volumes/Photos-InProgress/Photo Library/In Progress/Temp Card Backup"
        }
        "Windows" {
            $separator = "\"
            $outputDir = "S:\Card Backup"
            $photosInProgressVolumePath = "e:\Photos-InProgress\Photo Library\In Progress\"
        }
        "Linux" {
            $separator = "/"
            $outputDir = "/mnt/MediaFiles/Card Backup"
            $photosInProgressVolumePath = "/mnt/Photos-InProgress"
        }
    }

    return [pscustomobject]@{
        OS = $platform
        Separator = $separator
        OutputDir = $outputDir
        PhotosInProgressVolumePath = $photosInProgressVolumePath
    }
}

function Resolve-CardBackupFolders(
    [string]$outputDir,
    [string]$photosInProgressVolumePath,
    [string]$orionBackupPath
) {
    $defaults = Get-CardBackupDefaultFolders
    if ([string]::IsNullOrEmpty($outputDir)) {
        $outputDir = $defaults.OutputDir
    }
    if ([string]::IsNullOrEmpty($photosInProgressVolumePath)) {
        $photosInProgressVolumePath = $defaults.PhotosInProgressVolumePath
    }

    # Shell callers sometimes include literal quote characters around paths.
    $outputDir = $outputDir.Trim([char[]]@("'", '"'))
    $photosInProgressVolumePath = $photosInProgressVolumePath.Trim([char[]]@("'", '"'))
    $mirrorRoot = $photosInProgressVolumePath.TrimEnd([char[]]@('\', '/'))
    $mirrorFolder = if ($mirrorRoot -match "(?i)(^|[\\/])Temp Card Backup$") {
        $mirrorRoot
    } else {
        $mirrorRoot + $defaults.Separator + "Temp Card Backup"
    }
    $orionRoot = if ($orionBackupPath) {
        $orionBackupPath.Trim([char[]]@("'", '"'))
    } else {
        $outputDir
    }

    return [pscustomobject]@{
        OS = $defaults.OS
        Separator = $defaults.Separator
        OutputDir = $outputDir
        PhotosInProgressVolumePath = $photosInProgressVolumePath
        PhotosInProgressDir = $mirrorFolder
        OrionBackupDir = $orionRoot
    }
}

function Get-CardBackupProgress {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateRange(0, [int]::MaxValue)]
        [int]$completedFiles,

        [Parameter(Mandatory)]
        [ValidateRange(1, [int]::MaxValue)]
        [int]$totalFiles,

        [Parameter(Mandatory)]
        [timespan]$elapsed,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$status
    )

    if ($completedFiles -gt $totalFiles) {
        throw "Completed file count cannot exceed the total file count."
    }
    if ($elapsed -lt [timespan]::Zero) {
        throw "Elapsed time cannot be negative."
    }

    $secondsRemaining = -1
    $estimate = "calculating..."
    if ($completedFiles -eq $totalFiles) {
        $secondsRemaining = 0
    }
    elseif ($completedFiles -gt 0 -and $elapsed.TotalSeconds -gt 0) {
        $estimatedSeconds = $elapsed.TotalSeconds / $completedFiles * ($totalFiles - $completedFiles)
        $secondsRemaining = [int][Math]::Min([double]([int]::MaxValue), [Math]::Ceiling($estimatedSeconds))
    }

    if ($secondsRemaining -ge 0) {
        $remaining = [timespan]::FromSeconds($secondsRemaining)
        $estimate = "{0:00}:{1:00}:{2:00}" -f [Math]::Floor($remaining.TotalHours), $remaining.Minutes, $remaining.Seconds
    }

    return @{
        PercentComplete = [int][Math]::Floor(100.0 * $completedFiles / $totalFiles)
        SecondsRemaining = $secondsRemaining
        Status = "$status | ETA: $estimate"
    }
}

Export-ModuleMember -Function Get-CardBackupPlatform, Get-CardBackupDefaultFolders, Resolve-CardBackupFolders, Get-CardBackupProgress
