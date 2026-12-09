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

Export-ModuleMember -Function Get-CardBackupPlatform, Get-CardBackupDefaultFolders, Resolve-CardBackupFolders
