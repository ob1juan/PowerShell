$script:rawExts = @(
    ".cr2", ".cr3", ".arw", ".raf", ".raw", ".rwl", ".dng", ".nef", ".nrw",
    ".orf", ".rw2", ".pef", ".srw", ".srf", ".sr2", ".kdc", ".dcr", ".mrw",
    ".erf", ".3fr"
)
$script:videoExts = @(
    ".mov", ".mp4", ".wmv", ".m4v", ".lrv", ".avi", ".mts", ".m2ts", ".mpg",
    ".mpeg", ".3gp", ".3g2", ".mkv", ".flv", ".webm", ".vob", ".ogv", ".ogg",
    ".qt", ".asf", ".insv", ".insp"
)
$script:tifExts = @(".tif", ".tiff", ".psd", ".psb")
$script:jpgExts = @(".jpg", ".jpeg", ".jpe", ".jif", ".jfif", ".jfi")
$script:heifExts = @(".hif", ".heif", ".heic")
$script:audioExts = @(".mp3", ".wav", ".aac")
$script:cameraProfiles = @(
    @{ Brand = "Sony"; Extension = ".dat" },
    @{ Brand = "Leica"; Extension = ".lcs" }
)

function Resolve-CardBackupPath([string]$path) {
    return [IO.Path]::TrimEndingDirectorySeparator(
        [IO.Path]::GetFullPath(
            $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($path)
        )
    )
}

function Get-CardBackupFileCategory([IO.FileInfo]$file) {
    $extension = $file.Extension
    if ($script:jpgExts -contains $extension) {
        return [pscustomobject]@{ Type = "jpg"; TypeFolder = "jpg"; Brand = $null }
    }
    if ($script:tifExts -contains $extension) {
        return [pscustomobject]@{ Type = "tif"; TypeFolder = "tif"; Brand = $null }
    }
    if ($script:heifExts -contains $extension) {
        return [pscustomobject]@{ Type = "heif"; TypeFolder = "heif"; Brand = $null }
    }
    if ($script:rawExts -contains $extension) {
        return [pscustomobject]@{ Type = "raw"; TypeFolder = "raw"; Brand = $null }
    }
    if ($script:videoExts -contains $extension) {
        return [pscustomobject]@{ Type = "video"; TypeFolder = "video"; Brand = $null }
    }
    $profile = $script:cameraProfiles | Where-Object { $_.Extension -eq $extension } | Select-Object -First 1
    if ($profile) {
        return [pscustomobject]@{ Type = "profile"; TypeFolder = $null; Brand = $profile.Brand }
    }
    if ($script:audioExts -contains $extension) {
        return [pscustomobject]@{ Type = "audio"; TypeFolder = "audio"; Brand = $null }
    }

    return [pscustomobject]@{ Type = "unknown"; TypeFolder = "unknown"; Brand = $null }
}

function Get-CardBackupFilePath(
    [IO.FileInfo]$file,
    [string]$backupRoot,
    [string]$parent,
    [string]$profileDirectory,
    [string]$orionRoot,
    [switch]$useOrion
) {
    $category = Get-CardBackupFileCategory -file $file
    $fileDate = $file.LastWriteTime
    $year = $fileDate.Year.ToString()
    $dateFolder = $fileDate.ToString("yyyy-MM-dd")

    if ($useOrion -and $category.Type -eq "jpg") {
        $root = if ($orionRoot) { $orionRoot } else { $backupRoot }
        $folder = [IO.Path]::Combine($root, $year, $dateFolder, "Orion")
    }
    elseif ($category.Type -eq "profile") {
        $folder = [IO.Path]::Combine($backupRoot, "Profiles", $category.Brand, $year)
        $folder = [IO.Path]::Combine($folder, $dateFolder)
        if (-not [string]::IsNullOrEmpty($profileDirectory)) {
            $folder = [IO.Path]::Combine($folder, $profileDirectory)
        }
    }
    else {
        $typeFolder = $category.TypeFolder
        if ([string]::IsNullOrEmpty($parent) -or $category.Type -eq "unknown") {
            $parent = "other"
            $typeFolder = "unknown"
        }
        $folder = [IO.Path]::Combine($backupRoot, $year, $dateFolder, $parent)
        $folder = [IO.Path]::Combine($folder, $typeFolder)
    }

    return [IO.Path]::Combine($folder, $file.Name)
}

Export-ModuleMember -Function Resolve-CardBackupPath, Get-CardBackupFileCategory, Get-CardBackupFilePath
