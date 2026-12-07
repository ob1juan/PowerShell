<#
.SYNOPSIS
    Backs up SD card contents to a structured destination directory.
    Destination dates use each source file's LastWriteTime.
    CreationTime is not used because importing or copying a file can reset it.
    Embedded date-taken metadata is not read.

.DESCRIPTION
    Pending files are checkpointed in ~/Backup-SDCard-Resume.log before copying.
    Rerun with the same source and destination options and type Resume when
    prompted to retry unfinished files, including unprocessed files after an
    interruption. Existing copies are checksum-verified before being skipped.
    Each completed attempt is appended to ~/Backup-SDCard-Log.log. Files remain
    pending until all requested copies verify and their result is logged.

.PARAMETER inputDirs
    One or more source directories to back up (e.g. the SD card root).

.PARAMETER outputDir
    Destination root directory. Defaults to a platform-specific path when omitted.

.PARAMETER format
    When specified, prompts to format the source drive after a successful backup.

.PARAMETER copyToPhotosInProgress
    Also copy imported files to a Photos-InProgress volume.

.PARAMETER photosInProgressVolumePath
    Override the default Photos-InProgress path. When the path does not end in
    Temp Card Backup, that folder is appended.

.PARAMETER dateFilter
    Limit which files are imported by their last-write date. Accepts the following
    shortcuts (case-insensitive) or an explicit date string (e.g. "2024-01-15"):

        Today          – files written today
        Past Week      – files written in the last 7 days
        Past Month     – files written within the last calendar month
        Past 3 Months  – files written in the last 3 calendar months
        Past Year      – files written in the last 12 calendar months

    When omitted, all files are processed (existing behaviour).
    Filtering is based on each file's LastWriteTime, matching destination dates.

.PARAMETER backupForOrion
    When specified, JPG files are copied into a dated "Orion" subfolder
    (e.g. <base>\2026\2026-10-03\Orion) instead of the normal dated jpg/parent
    destination (no duplicate copy is made).

.PARAMETER orionBackupPath
    Base directory under which the dated Orion subfolder is created
    (e.g. <orionBackupPath>\2026\2026-10-03\Orion). Defaults to -outputDir
    when not specified.

.PARAMETER backupForLeicaM
    Imports photos from a Leica M EV1 or M11 connected over USB. These cameras
    use PTP and do not mount as a volume, so files are pulled with the
    'gphoto2' command-line tool (install via Homebrew on macOS or your distro's
    package manager on Linux; Windows uses the built-in Windows Portable Devices
    interface, no install needed) into a temporary staging folder, then processed through the normal dated backup pipeline like any
    other -inputDirs entry. -inputDirs is optional when this switch is used.
#>
[CmdletBinding(PositionalBinding=$false)]
param (
    [Parameter(Mandatory=$false, ValueFromRemainingArguments=$true)]
    [string[]]
    $inputDirs=@(),
    [string]
    $outputDir,
    [switch]
    $format,
    [switch]
    $copyToPhotosInProgress,
    [string]
    $photosInProgressVolumePath,
    # Optional date filter. Accepts shortcuts (Today, Past Week, Past Month,
    # Past 3 Months, Past Year) or an explicit date string (e.g. "2024-01-15").
    [string]
    $dateFilter,
    [switch]
    $backupForOrion,
    [string]
    $orionBackupPath,
    [switch]
    $backupForLeicaM
)
$date = Get-Date
$global:OS
$global:separator
$global:photosInProgressDir
$photosInProgressBackupFolderName = "Temp Card Backup"

if ($IsMacOS){
    #Write-Host "MacOS"
    $global:OS = "MacOS"
    $global:separator = "/"
    if ($null -eq $outputDir -or $outputDir -eq ""){
        $outputDir = "/Volumes/MediaFiles/Card Backup"
    } 
    if ($null -eq $photosInProgressVolumePath -or $photosInProgressVolumePath -eq ""){
        $photosInProgressVolumePath = "/Volumes/Photos-InProgress/Photo Library/In Progress/Temp Card Backup"
    }
}elseif ($IsWindows){
    #Write-Host "Windows"
    $global:OS = "Windows"
    $global:separator = "\"
    if ($null -eq $outputDir -or $outputDir -eq ""){
        $outputDir = "S:\Card Backup"
    }
    if ($null -eq $photosInProgressVolumePath -or $photosInProgressVolumePath -eq ""){
        $photosInProgressVolumePath = "e:\Photos-InProgress\Photo Library\In Progress\"
    }
}elseif ($IsLinux){
    #Write-Host "Linux"
    $global:OS = "Linux"
    $global:separator = "/"
    if ($null -eq $outputDir -or $outputDir -eq ""){
        $outputDir = "/mnt/MediaFiles/Card Backup"
    }
    if ($null -eq $photosInProgressVolumePath -or $photosInProgressVolumePath -eq ""){
        $photosInProgressVolumePath = "/mnt/Photos-InProgress"
    }
}else{
    Write-Host "What is this running on?"
}

# Sanitize path parameters — strip surrounding shell-quote characters that may
# have been included literally when the script is invoked from a shell or
# another script (e.g. "'/Volumes/...'" passed inside double quotes).
$outputDir               = $outputDir.Trim([char[]]@("'", '"'))
if ($photosInProgressVolumePath) {
    $photosInProgressVolumePath = $photosInProgressVolumePath.Trim([char[]]@("'", '"'))
}

# Validate that $outputDir is an absolute path to prevent accidental writes
# relative to the current working directory.
if (-not [System.IO.Path]::IsPathRooted($outputDir)) {
    throw "-outputDir '$outputDir' is not an absolute path. Provide a full path (e.g. /Volumes/MediaFiles/Card Backup)."
}

if ($copyToPhotosInProgress){
    if ($null -eq $photosInProgressVolumePath -or $photosInProgressVolumePath -eq ""){
        throw "Could not determine a Photos-InProgress volume path for this operating system."
    }

    if (-not [System.IO.Path]::IsPathRooted($photosInProgressVolumePath)) {
        throw "-photosInProgressVolumePath '$photosInProgressVolumePath' is not an absolute path."
    }

    $photosInProgressVolumePath = $photosInProgressVolumePath.TrimEnd([char[]]@( '\', '/' ))
    if ($photosInProgressVolumePath -match "(?i)(^|[\\/])Temp Card Backup$"){
        $global:photosInProgressDir = $photosInProgressVolumePath
    }else{
        $global:photosInProgressDir = $photosInProgressVolumePath + $global:separator + $photosInProgressBackupFolderName
    }
}

$global:orionBackupDir
if ($backupForOrion){
    if ($orionBackupPath){
        $orionBackupPath = $orionBackupPath.Trim([char[]]@("'", '"'))
        if (-not [System.IO.Path]::IsPathRooted($orionBackupPath)) {
            throw "-orionBackupPath '$orionBackupPath' is not an absolute path."
        }
        $global:orionBackupDir = $orionBackupPath.TrimEnd([char[]]@( '\', '/' ))
    }else{
        $global:orionBackupDir = $outputDir.TrimEnd([char[]]@( '\', '/' ))
    }
}

$global:dngConverter
$global:rawExts = @(
    ".cr2",
    ".cr3",
    ".arw",
    ".raf",
    ".raw",
    ".rwl",
    ".dng",
    ".nef",
    ".nrw",
    ".orf",
    ".rw2",
    ".pef",
    ".srw",
    ".srf",
    ".sr2",
    ".kdc",
    ".dcr",
    ".mrw",
    ".erf",
    ".3fr"
)
$global:videoExts = @(
    ".mov",
    ".mp4",
    ".wmv",
    ".m4v",
    ".lrv",
    ".avi",
    ".mts",
    ".m2ts",
    ".mpg",
    ".mpeg",
    ".3gp",
    ".3g2",
    ".mkv",
    ".flv",
    ".webm",
    ".vob",
    ".ogv",
    ".ogg",
    ".qt",
    ".asf",
    ".insv",
    ".insp"
)
$global:tifExts =@(
    ".tif",
    ".tiff",
    ".psd",
    ".psb"
)
$global:jpgExts =@(
    ".jpg",
    ".jpeg",
    ".jpe",
    ".jif",
    ".jfif",
    ".jfi"
)
$global:heifExts =@(
    ".hif",
    ".heif",
    ".heic"
)
$global:audioExts = @(
    ".mp3",
    ".wav",
    ".aac"
)

$global:cameraProfiles =@(
    @{
        "brand" = "Sony" 
        "ext" = ".dat"
    },
    @{
        "brand" = "Leica"
        "ext" = ".lcs"
    }
)

$global:resumeLogPath = "~/Backup-SDCard-Resume.log"
$global:backupLog = @()
$global:backupLogPath = "~/Backup-SDCard-Log.log"
$global:pendingSources = @()
$global:totalSize = 0

# Resolves the $dateFilter parameter to a [DateTime] start date.
# Returns $null when no filter is specified (all files are processed).
# Supported shortcuts: Today, Past Week, Past Month, Past 3 Months, Past Year.
# An explicit date string (e.g. "2024-01-15") is also accepted.
function getDateFilterStart {
    param([string]$filter)

    if ([string]::IsNullOrWhiteSpace($filter)) {
        return $null
    }

    $today = (Get-Date).Date

    switch ($filter.ToLower().Trim()) {
        "today"          { return $today }
        "past week"      { return $today.AddDays(-7) }
        "pastweek"       { return $today.AddDays(-7) }
        "past month"     { return $today.AddMonths(-1) }
        "pastmonth"      { return $today.AddMonths(-1) }
        "past 3 months"  { return $today.AddMonths(-3) }
        "past3months"    { return $today.AddMonths(-3) }
        "past year"      { return $today.AddYears(-1) }
        "pastyear"       { return $today.AddYears(-1) }
        default {
            # Try to parse as an explicit date.
            # $parsed must be typed as [datetime] so PowerShell can resolve the TryParse overload.
            [datetime]$parsed = [datetime]::MinValue
            if ([datetime]::TryParse($filter, [ref]$parsed)) {
                return $parsed.Date
            }
            throw "Invalid -dateFilter value: '$filter'. " +
                  "Use Today, 'Past Week', 'Past Month', 'Past 3 Months', 'Past Year', " +
                  "or an explicit date string such as '2024-01-15'."
        }
    }
}

# Resolve the date filter once; $null means no filtering (all files are processed).
$filterStartDate = getDateFilterStart -filter $dateFilter
if ($null -ne $filterStartDate) {
    Write-Host "Date filter active: only files with LastWriteTime on or after $($filterStartDate.ToString('yyyy-MM-dd')) will be imported."
}

function getSourceFileDate($file) {
    return $file.LastWriteTime
}

function ensureDirectory($folderPath) {
    if (-not (Test-Path $folderPath)) {
        try {
            New-Item $folderPath -ItemType Directory -ErrorAction Stop | Out-Null
        }
        catch {
            Write-Host -ForegroundColor red "Could not create $folderPath. $($_.Exception.Message)"
            return $false
        }
    }

    return $true
}

function getMirroredFilePath($filePath, $sourceRoot, $destinationRoot) {
    $trimmedSourceRoot = $sourceRoot.TrimEnd([char[]]@( '\', '/' ))
    $trimmedDestinationRoot = $destinationRoot.TrimEnd([char[]]@( '\', '/' ))

    if (-not $filePath.StartsWith($trimmedSourceRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Cannot mirror '$filePath': path does not start with source root '$trimmedSourceRoot'."
    }

    $relativeFilePath = $filePath.Substring($trimmedSourceRoot.Length).TrimStart([char[]]@( '\', '/' ))

    return $trimmedDestinationRoot + $global:separator + $relativeFilePath
}

function getBackupPath([string]$path) {
    return [IO.Path]::TrimEndingDirectorySeparator(
        $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($path)
    )
}

function saveResumeLog($entries) {
    $path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($global:resumeLogPath)
    if (@($entries).Count -eq 0) {
        if (Test-Path -LiteralPath $path) {
            Remove-Item -LiteralPath $path -ErrorAction Stop
        }
        return
    }

    $temporaryPath = "$path.$([guid]::NewGuid()).tmp"
    try {
        $entries | Export-Csv -LiteralPath $temporaryPath -ErrorAction Stop
        $stream = [IO.File]::Open($temporaryPath, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::Read)
        try { $stream.Flush($true) } finally { $stream.Dispose() }
        [IO.File]::Move($temporaryPath, $path, $true)
    }
    finally {
        if (Test-Path -LiteralPath $temporaryPath) {
            Remove-Item -LiteralPath $temporaryPath -ErrorAction Stop
        }
    }
}

function writeBackupLog($entry) {
    # Keep one schema even when a failure occurs before a destination is known.
    $entry | Select-Object StartDate, inputDir, File, FileSize, Source, Destination,
        Success, Message, PhotosInProgressDestination, PhotosInProgressSuccess,
        PhotosInProgressMessage, EndDate |
        Export-Csv -LiteralPath $global:backupLogPath -Append -ErrorAction Stop
    $path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($global:backupLogPath)
    $stream = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::Read)
    try { $stream.Flush($true) } finally { $stream.Dispose() }
}

function copyVerifiedFile($file, $filePath, $sourceHash, $targetName) {
    if ([string]::IsNullOrWhiteSpace($sourceHash)) {
        throw "Cannot verify '$($file.FullName)' without a source checksum."
    }
    $fileName = $file.Name
    $fileSize = (Get-Item $file).Length
    $folderPath = Split-Path -Path $filePath -Parent

    if (-not (ensureDirectory -folderPath $folderPath)) {
        return [pscustomobject]@{
            Success = $false
            Message = "Could not create $folderPath"
        }
    }

    $destHash = (Get-FileHash $filePath -Algorithm md5 -ErrorAction SilentlyContinue).Hash

    if ((-not (Test-Path $filePath)) -or ($sourceHash -ne $destHash)) {
        try {
            $fileCopyStart = Get-Date
            Copy-Item -LiteralPath $file.FullName -Destination $filePath -ErrorAction Stop
            # Copy-Item can return once data is in the OS write cache. fsync the
            # destination so the timer includes the real flush to disk, keeping
            # the reported MB/s honest without slowing the copy itself.
            $flushStream = [System.IO.File]::Open($filePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
            try { $flushStream.Flush($true) } finally { $flushStream.Dispose() }
            $fileCopyEnd = Get-Date
            $destHash = (Get-FileHash -LiteralPath $filePath -Algorithm md5 -ErrorAction Stop).Hash
            if ($sourceHash -eq $destHash){
                $timeTaken = ($fileCopyEnd - $fileCopyStart).TotalSeconds
                if ($timeTaken -gt 0){
                    $speedMBps = ($fileSize / 1MB) / $timeTaken
                }else{
                    $speedMBps = 0
                }

                $roundedSpeedMBps = [math]::Round($speedMBps, 0)
                Write-Host "$targetName Transfer Speed: $roundedSpeedMBps MB/s"
                Write-Host -ForegroundColor Green $filePath "copied and verified. Time:" (New-TimeSpan -Start $fileCopyStart -End $fileCopyEnd) " Speed: " $roundedSpeedMBps "MB/s Size: " ([math]::Ceiling($fileSize / 1MB)) "MB"

                return [pscustomobject]@{
                    Success = $true
                    Message = $null
                }
            }else{
                $message = "checksum does not match $fileName"
                Write-Host -ForegroundColor red $message

                return [pscustomobject]@{
                    Success = $false
                    Message = $message
                }
            }
        }
        catch {
            $message = "Could not copy file $fileName to $filePath. $($_.Exception.Message)"
            Write-Host -ForegroundColor red $message

            return [pscustomobject]@{
                Success = $false
                Message = $message
            }
        }    
    }else {
        Write-Host -ForegroundColor DarkGreen "$fileName already exists in $targetName."

        return [pscustomobject]@{
            Success = $true
            Message = "File already exists"
        }
    }
}

function copyFileOfType($inputDir, $file, $type, $parent) {
    $sourceDate = getSourceFileDate $file
    $year = $sourceDate.Year
    $day = $sourceDate.ToString("dd")
    $month = $sourceDate.ToString("MM")
    $fileName = $file.Name

    # Build up a path to where the file should be copied to (e.g. 1_2_Jan) use numbers for ordering and inc month name to make reading easier.
    if (($null -eq $parent) -or ($type -eq "other")){
        $parent = "other"
        $type = "unknown"
    }

    $folderName = $outputDir + $global:separator + $year + $global:separator + $year + "-" + $month + "-" + $day + $global:separator + $parent + $global:separator `
         + $type + $global:separator
	
    if ($type -eq "profile"){
        $cameraProfile = $global:cameraProfiles | Where-Object {$_.ext -eq [IO.Path]::GetExtension($fileName)}
        $cameraBrand = $cameraProfile.brand

        $relativeFilePath = [IO.Path]::GetRelativePath($inputDir, $file.FullName)
        $profilePath = [IO.Path]::GetDirectoryName($relativeFilePath)
        $folderName = $outputDir + $global:separator + "Profiles" + $global:separator + $cameraBrand +  $global:separator + $year + $global:separator + $year + "-" + $month + "-" + $day
        if (-not [string]::IsNullOrEmpty($profilePath)) {
            $folderName += $global:separator + $profilePath
        }
        $folderName += $global:separator
    }

    # build up the full path inc filename
    $filePath = $folderName + $fileName
    #Write-host -ForegroundColor DarkCyan $parent
    #Write-Host -ForegroundColor Cyan $filePath

    # If it's not already copied, copy it
    $sourceHash = (Get-FileHash -LiteralPath $file.FullName -Algorithm md5 -ErrorAction Stop).Hash
    $fileSize = (Get-Item $file).Length

    $logObj = New-Object psobject
    $logObj | Add-Member -MemberType NoteProperty -Name "StartDate" -Value (Get-Date)
    $logObj | Add-Member -MemberType NoteProperty -Name "inputDir" -Value $inputDir
    $logObj | Add-Member -MemberType NoteProperty -Name "File" -Value $fileName
    $logObj | Add-Member -MemberType NoteProperty -Name "FileSize" -Value $fileSize
    $logObj | Add-Member -MemberType NoteProperty -Name "Source" -Value $file.FullName
    $logObj | Add-Member -MemberType NoteProperty -Name "Destination" -Value $filePath
    $logObj | Add-Member -MemberType NoteProperty -Name "Success" -Value $null
    $logObj | Add-Member -MemberType NoteProperty -Name "Message" -Value $null
    $logObj | Add-Member -MemberType NoteProperty -Name "PhotosInProgressDestination" -Value $null
    $logObj | Add-Member -MemberType NoteProperty -Name "PhotosInProgressSuccess" -Value $null
    $logObj | Add-Member -MemberType NoteProperty -Name "PhotosInProgressMessage" -Value $null

    $primaryCopyResult = copyVerifiedFile -file $file -filePath $filePath -sourceHash $sourceHash -targetName "Primary destination"
    $logObj.Success = $primaryCopyResult.Success
    $logObj.Message = $primaryCopyResult.Message

    if ($copyToPhotosInProgress){
        $photosInProgressFilePath = getMirroredFilePath -filePath $filePath -sourceRoot $outputDir -destinationRoot $global:photosInProgressDir
        $photosInProgressCopyResult = copyVerifiedFile -file $file -filePath $photosInProgressFilePath -sourceHash $sourceHash -targetName "Photos-InProgress destination"

        $logObj.PhotosInProgressDestination = $photosInProgressFilePath
        $logObj.PhotosInProgressSuccess = $photosInProgressCopyResult.Success
        $logObj.PhotosInProgressMessage = $photosInProgressCopyResult.Message

        if (-not $photosInProgressCopyResult.Success){
            $logObj.Success = $false
            $messages = @($logObj.Message, $photosInProgressCopyResult.Message) | Where-Object { $null -ne $_ -and $_ -ne "" }
            $logObj.Message = $messages -join "; "
        }
    }

    if ($type -eq "raw"){
        if($rawFolders -notcontains $folderName){
            $rawFolders += $folderName
        }
    }
    $logObj | Add-Member -MemberType NoteProperty -Name "EndDate" -Value (Get-Date)
    $global:backupLog += $logObj
}

# Index of every file already in an Orion folder under the Orion base dir,
# keyed by size, so identical files are found regardless of which dated
# folder or numbered suffix they ended up under.
$global:orionIndex = $null
function getOrionIndex {
    if ($null -ne $global:orionIndex) { return $global:orionIndex }
    $global:orionIndex = @{}
    if (Test-Path $global:orionBackupDir) {
        Get-ChildItem -Path $global:orionBackupDir -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '^\d{4}$' } |
            Get-ChildItem -Directory -ErrorAction SilentlyContinue |
            Get-ChildItem -Directory -Filter "Orion" -ErrorAction SilentlyContinue |
            Get-ChildItem -File -ErrorAction SilentlyContinue |
            ForEach-Object {
                $key = [string]$_.Length
                if (-not $global:orionIndex.ContainsKey($key)) { $global:orionIndex[$key] = @() }
                $global:orionIndex[$key] += $_.FullName
            }
    }
    return $global:orionIndex
}

# Copies a JPG into a dated Orion folder (<base>\YYYY\YYYY-MM-DD\Orion),
# alongside the same dated structure used for other file types, instead of
# the normal dated jpg/parent destination, to avoid keeping two copies of
# every JPG on disk. If a different file already occupies that filename (e.g.
# the same filename came from another card/session), a numbered suffix is
# used instead of silently overwriting unrelated content.
function copyFileToOrion($inputDir, $file, $parent) {
    $fileName = $file.Name
    $sourceDate = getSourceFileDate $file
    $year = $sourceDate.Year
    $month = $sourceDate.ToString("MM")
    $day = $sourceDate.ToString("dd")

    $orionFolder = $global:orionBackupDir + $global:separator + $year + $global:separator + $year + "-" + $month + "-" + $day + $global:separator + "Orion"

    if (-not (ensureDirectory -folderPath $orionFolder)) {
        $logObj = New-Object psobject
        $logObj | Add-Member -MemberType NoteProperty -Name "StartDate" -Value (Get-Date)
        $logObj | Add-Member -MemberType NoteProperty -Name "inputDir" -Value $inputDir
        $logObj | Add-Member -MemberType NoteProperty -Name "File" -Value $fileName
        $logObj | Add-Member -MemberType NoteProperty -Name "FileSize" -Value (Get-Item $file).Length
        $logObj | Add-Member -MemberType NoteProperty -Name "Source" -Value $file.FullName
        $logObj | Add-Member -MemberType NoteProperty -Name "Destination" -Value $orionFolder
        $logObj | Add-Member -MemberType NoteProperty -Name "Success" -Value $false
        $logObj | Add-Member -MemberType NoteProperty -Name "Message" -Value "Could not create $orionFolder"
        $logObj | Add-Member -MemberType NoteProperty -Name "EndDate" -Value (Get-Date)
        $global:backupLog += $logObj
        return
    }

    $sourceHash = (Get-FileHash -LiteralPath $file.FullName -Algorithm md5 -ErrorAction Stop).Hash
    $fileSize = (Get-Item $file).Length
    $filePath = $orionFolder + $global:separator + $fileName

    # Skip if an identical file (same size and hash) already exists anywhere in the Orion folders
    $index = getOrionIndex
    $existingDuplicate = $null
    foreach ($candidate in @($index[[string]$fileSize])) {
        if ($candidate -and (Test-Path -LiteralPath $candidate) -and ((Get-FileHash -LiteralPath $candidate -Algorithm md5 -ErrorAction SilentlyContinue).Hash -eq $sourceHash)) {
            $existingDuplicate = $candidate
            break
        }
    }

    if ($existingDuplicate) {
        $filePath = $existingDuplicate
    }
    elseif (Test-Path $filePath) {
        $existingHash = (Get-FileHash $filePath -Algorithm md5 -ErrorAction SilentlyContinue).Hash
        if ($existingHash -ne $sourceHash) {
            $baseName = [IO.Path]::GetFileNameWithoutExtension($fileName)
            $ext = [IO.Path]::GetExtension($fileName)
            $counter = 1
            $resolved = $false
            while (-not $resolved) {
                $candidatePath = $orionFolder + $global:separator + "$baseName`_$counter$ext"
                if (-not (Test-Path $candidatePath)) {
                    $filePath = $candidatePath
                    $resolved = $true
                }else{
                    $candidateHash = (Get-FileHash $candidatePath -Algorithm md5 -ErrorAction SilentlyContinue).Hash
                    if ($candidateHash -eq $sourceHash) {
                        $filePath = $candidatePath
                        $resolved = $true
                    }else{
                        $counter++
                    }
                }
            }
        }
    }

    $logObj = New-Object psobject
    $logObj | Add-Member -MemberType NoteProperty -Name "StartDate" -Value (Get-Date)
    $logObj | Add-Member -MemberType NoteProperty -Name "inputDir" -Value $inputDir
    $logObj | Add-Member -MemberType NoteProperty -Name "File" -Value $fileName
    $logObj | Add-Member -MemberType NoteProperty -Name "FileSize" -Value $fileSize
    $logObj | Add-Member -MemberType NoteProperty -Name "Source" -Value $file.FullName
    $logObj | Add-Member -MemberType NoteProperty -Name "Destination" -Value $filePath
    $logObj | Add-Member -MemberType NoteProperty -Name "Success" -Value $null
    $logObj | Add-Member -MemberType NoteProperty -Name "Message" -Value $null
    $logObj | Add-Member -MemberType NoteProperty -Name "PhotosInProgressDestination" -Value $null
    $logObj | Add-Member -MemberType NoteProperty -Name "PhotosInProgressSuccess" -Value $null
    $logObj | Add-Member -MemberType NoteProperty -Name "PhotosInProgressMessage" -Value $null

    $orionCopyResult = copyVerifiedFile -file $file -filePath $filePath -sourceHash $sourceHash -targetName "Orion destination"
    if ($orionCopyResult.Success -and -not $existingDuplicate) {
        $key = [string]$fileSize
        if (-not $index.ContainsKey($key)) { $index[$key] = @() }
        $index[$key] += $filePath
    }
    $logObj.Success = $orionCopyResult.Success
    $logObj.Message = $orionCopyResult.Message

    $logObj | Add-Member -MemberType NoteProperty -Name "EndDate" -Value (Get-Date)
    $global:backupLog += $logObj
}

# Windows-native Leica M import. In PTP mode the camera shows up in Explorer as
# a Windows Portable Devices (WPD) device under This PC, which is reachable
# through the Shell.Application COM object, so no gphoto2/driver swap is needed.
function importFromLeicaMWindows {
    $shell = New-Object -ComObject Shell.Application
    $thisPC = $shell.NameSpace(17)
    $devices = @($thisPC.Items() | Where-Object { $_.IsFolder -and -not $_.IsFileSystem })
    $leica = @($devices | Where-Object { $_.Name -match "Leica" })
    if ($leica.Count -gt 0) { $devices = $leica }

    if ($devices.Count -eq 0) {
        throw "No PTP camera found under This PC. Ensure the Leica M EV1/M11 is powered on, set to PTP mode (not Mass Storage) and connected via USB."
    }
    if ($devices.Count -gt 1) {
        throw "Multiple portable devices found ($($devices.Name -join ', ')) and none match 'Leica'. Disconnect the others and retry."
    }
    $device = $devices[0]
    Write-Host "Found PTP device '$($device.Name)'. Downloading files via Windows Portable Devices..."

    $stagingDir = Join-Path ([System.IO.Path]::GetTempPath()) ("Backup-SDCard-LeicaM-" + (Get-Date -Format "yyyyMMdd-HHmmss")) | Join-Path -ChildPath "LeicaM"
    if (-not (ensureDirectory -folderPath $stagingDir)) {
        throw "Could not create staging directory $stagingDir for the Leica M import."
    }

    function copyWpdFolder($shellFolderItem, $destPath) {
        foreach ($item in $shellFolderItem.GetFolder.Items()) {
            if ($item.IsFolder) {
                $subDest = Join-Path $destPath $item.Name
                if (-not (ensureDirectory -folderPath $subDest)) {
                    throw "Could not create $subDest"
                }
                copyWpdFolder $item $subDest
                continue
            }

            $target = Join-Path $destPath $item.Name
            $expectedSize = [int64]$item.ExtendedProperty("System.Size")
            Write-Host "Downloading $($item.Name)..."
            # 0x14 = no progress UI + yes to all. CopyHere returns before the
            # transfer finishes, so wait for the file to reach its full size.
            $shell.NameSpace($destPath).CopyHere($item, 0x14)

            $deadline = (Get-Date).AddMinutes(5)
            $lastSize = -1
            while ((Get-Date) -lt $deadline) {
                Start-Sleep -Milliseconds 250
                if (Test-Path -LiteralPath $target) {
                    $size = (Get-Item -LiteralPath $target).Length
                    if ($size -ge $expectedSize -and $size -eq $lastSize) { break }
                    $lastSize = $size
                }
            }
            if (-not (Test-Path -LiteralPath $target) -or (Get-Item -LiteralPath $target).Length -lt $expectedSize) {
                throw "Timed out or incomplete download of $($item.Name) from the Leica M."
            }
        }
    }

    # The device root holds one or more storage entries (e.g. the SD card/internal memory)
    foreach ($storage in $device.GetFolder.Items()) {
        copyWpdFolder $storage $stagingDir
    }

    return $stagingDir
}

# Imports photos from a Leica M EV1 or M11. These cameras connect over PTP and
# do not present themselves as a mounted volume, so they can't be backed up
# like a normal SD card reader. gphoto2 (libgphoto2) is the closest thing to a
# universal, scriptable solution across platforms (the same tool/commands
# work on macOS and Linux; on Windows the native WPD fallback above is used), so
# gphoto2 is used here to pull new files into a local staging folder that then flows
# through the normal dated backup pipeline like any other -inputDirs entry.
function importFromLeicaM {
    $gphoto2Cmd = Get-Command gphoto2 -ErrorAction SilentlyContinue
    if (-not $gphoto2Cmd) {
        if ($IsWindows) {
            return importFromLeicaMWindows
        }
        $installHint = if ($IsMacOS) { "brew install gphoto2" } else { "install gphoto2 via your distro's package manager, e.g. 'sudo apt install gphoto2'" }
        throw "-backupForLeicaM requires the 'gphoto2' command-line tool to talk to the Leica M EV1/M11 over PTP (they do not present as a mounted volume). Install it with: $installHint"
    }

    Write-Host "Detecting Leica M EV1/M11 over PTP via gphoto2..."
    $detectOutput = & gphoto2 --auto-detect 2>&1
    $detectOutput | ForEach-Object { Write-Host $_ }
    if (-not ($detectOutput -match "usb:|ptpip:")) {
        throw "No PTP camera detected by gphoto2. Ensure the Leica M EV1/M11 is powered on, set to PTP mode (not Mass Storage), connected via USB, and not already claimed by Image Capture/Photos/Android File Transfer."
    }

    $stagingDir = Join-Path ([System.IO.Path]::GetTempPath()) ("Backup-SDCard-LeicaM-" + (Get-Date -Format "yyyyMMdd-HHmmss")) | Join-Path -ChildPath "LeicaM"
    if (-not (ensureDirectory -folderPath $stagingDir)) {
        throw "Could not create staging directory $stagingDir for the Leica M import."
    }

    Write-Host "Downloading new files from the Leica M via gphoto2 into $stagingDir ..."
    Push-Location $stagingDir
    try {
        & gphoto2 --get-all-files --recurse --skip-existing 2>&1 | ForEach-Object { Write-Host $_ }
        if ($LASTEXITCODE -ne 0) {
            $macHint = if ($IsMacOS) { " On macOS, the system's ptpcamerad often grabs the camera; close Photos/Image Capture and run 'killall ptpcamerad' (it relaunches), then re-run immediately, or try a different USB cable/port." } else { "" }
            throw "gphoto2 exited with code $LASTEXITCODE while downloading from the Leica M. A PTP timeout usually means another process holds the USB connection or the camera is asleep; wake it and ensure it is in PTP mode.$macHint"
        }
    }
    finally {
        Pop-Location
    }

    return $stagingDir
}

function backupSource($inputDir){
    $inputDir = getBackupPath $inputDir
    $outputRoot = getBackupPath $outputDir
    $mirrorRoot = if ($copyToPhotosInProgress) { getBackupPath $global:photosInProgressDir } else { "" }
    $orionRoot = if ($backupForOrion) { getBackupPath $global:orionBackupDir } else { "" }
    $resumeEntries = @()
    if (Test-Path -LiteralPath $global:resumeLogPath) {
        $resumeEntries = @(Import-Csv -LiteralPath $global:resumeLogPath -ErrorAction Stop | ForEach-Object {
            $source = if ($_.Source) { $_.Source } else { $_.FullName }
            if (-not $source -or -not $_.inputDir) {
                throw "Invalid resume log '$global:resumeLogPath': each entry needs Source and inputDir."
            }
            [pscustomobject]@{
                inputDir = getBackupPath $_.inputDir
                Source = $source
                OutputDir = $_.OutputDir
                PhotosInProgressRoot = $_.PhotosInProgressRoot
                OrionBackupRoot = $_.OrionBackupRoot
            }
        })
    }
    $sourceResume = @($resumeEntries | Where-Object {
        $_.inputDir -eq $inputDir -and (
            -not $_.OutputDir -or (
                $_.OutputDir -eq $outputRoot -and
                $_.PhotosInProgressRoot -eq $mirrorRoot -and
                $_.OrionBackupRoot -eq $orionRoot
            )
        )
    })
    $otherResume = @($resumeEntries | Where-Object { $_ -notin $sourceResume })

    # get all files inside all folders and sub folders
    $files = @(Get-ChildItem -LiteralPath $inputDir -File -Recurse -ErrorAction Stop)

    if ($null -ne $filterStartDate) {
        $files = $files.Where({ (getSourceFileDate $_) -ge $filterStartDate })
        Write-Host "Date filter applied: $($files.Count) file(s) on or after $($filterStartDate.ToString('yyyy-MM-dd')) found in $inputDir."
    }

    #$sourceDriveLetter = (Get-Volume (($inputDir) -split ":")[0]).DriveLetter
    $rawFolders = @()
    $fileCount = 0
    $rawFileCount = 0
    
    # Create reusable func for changing dir based on type

    $filePaths = @($files | ForEach-Object { $_.FullName })
    $resumePaths = @($sourceResume | ForEach-Object { $_.Source })
    if ($sourceResume.Count -gt 0) {
        $resumeBackup = Read-Host "Type Resume to retry unfinished files for $inputDir. Or Enter/Return to scan all files."
        if ($resumeBackup -eq "Resume") {
            $filePaths = $resumePaths
        }
    }

    # Retain previously pending files even if they disappeared or a new date filter excludes them.
    $pending = @($resumePaths + $filePaths | Select-Object -Unique | ForEach-Object {
        [pscustomobject]@{
            inputDir = $inputDir
            Source = $_
            OutputDir = $outputRoot
            PhotosInProgressRoot = $mirrorRoot
            OrionBackupRoot = $orionRoot
        }
    })
    saveResumeLog -entries @($otherResume + $pending)

    foreach ($fileSource in $filePaths) {
        $startDate = Get-Date
        $logCount = $global:backupLog.Count
        try {
            # CSV entries contain paths, not FileInfo objects; reload metadata on every attempt.
            $f = Get-Item -LiteralPath $fileSource -ErrorAction Stop
            if ($f -isnot [IO.FileInfo]) {
                throw "Source '$fileSource' is not a file."
            }
            $fileCount++
            $fileName = $f.Name
            $parent = $f.Directory.BaseName
            $fileExt = [IO.Path]::GetExtension($fileName)
            $perct = ($fileCount / $filePaths.Count) * 100
            Write-Progress -Activity "Progress" -Status "Copying" -PercentComplete $perct

            if ($global:jpgExts -contains $fileExt) {
                if ($backupForOrion) {
                    copyFileToOrion -inputDir $inputDir -file $f -parent $parent
                }else{
                    copyFileOfType -inputDir $inputDir -file $f -type "jpg" -parent $parent
                }
            }
            elseif ($global:tifExts -contains $fileExt) {
                copyFileOfType -inputDir $inputDir -file $f -type "tif" -parent $parent
            }
            elseif ($global:heifExts -contains $fileExt) {
                copyFileOfType -inputDir $inputDir -file $f -type "heif" -parent $parent
            }
            elseif ($global:rawExts -contains $fileExt) {
                copyFileOfType -inputDir $inputDir -file $f -type "raw" -parent $parent
                $rawFileCount++
            }
            elseif ($global:videoExts -contains $fileExt) {
                copyFileOfType -inputDir $inputDir -file $f -type "video" -parent $parent
            }
            elseif ($global:cameraProfiles.ext -contains $fileExt) {
                copyFileOfType -inputDir $inputDir -file $f -type "profile" -parent $parent
            }
            elseif ($global:audioExts -contains $fileExt) {
                copyFileOfType -inputDir $inputDir -file $f -type "audio" -parent $parent
            }
            else {
                copyFileOfType -inputDir $inputDir -file $f -type "other" -parent $parent
            }
        }
        catch {
            $message = "Could not back up '$fileSource'. $($_.Exception.Message)"
            Write-Host -ForegroundColor Red $message
            $global:backupLog += [pscustomobject]@{
                StartDate = $startDate
                inputDir = $inputDir
                File = [IO.Path]::GetFileName($fileSource)
                FileSize = 0
                Source = $fileSource
                Destination = $null
                Success = $false
                Message = $message
                PhotosInProgressDestination = $null
                PhotosInProgressSuccess = $null
                PhotosInProgressMessage = $null
                EndDate = Get-Date
            }
        }

        $results = @($global:backupLog | Select-Object -Skip $logCount)
        if ($results.Count -eq 0) {
            throw "No backup result was recorded for '$fileSource'."
        }
        foreach ($result in $results) {
            writeBackupLog -entry $result
        }
        # A file is no longer pending only after all copies verify and its log is durable.
        if (@($results | Where-Object { $_.Success -ne $true }).Count -eq 0) {
            $pending = @($pending | Where-Object { $_.Source -ne $fileSource })
            saveResumeLog -entries @($otherResume + $pending)
        }
    }
    Write-Progress -Activity "Progress" -Completed
    $global:pendingSources = @($global:pendingSources | Where-Object { $_ -ne $inputDir })
    if ($pending.Count -gt 0) {
        $global:pendingSources += $inputDir
        Write-Host -ForegroundColor Yellow "$($pending.Count) file(s) remain pending for $inputDir. Rerun with the same options and choose Resume."
    }

    foreach ($rawFolder in $rawFolders){
        $outFolderName = $rawFolder -replace ("raw", "rawc")
        #compressDNG -folderName $rawFolder -outFolderName $outFolderName
    }
         
<#     if ($fileSuccessCount -gt 0 -AND $fileErrorCount -eq 0 -AND $format -eq $true){
        $format = Read-Host "Type FORMAT to format the $sourceDriveLetter."
        if ($format -ceq "FORMAT"){
            $label = (Get-Volume -DriveLetter $sourceDriveLetter).FileSystemLabel
            Format-Volume -DriveLetter $sourceDriveLetter -NewFileSystemLabel $label
        }
    }  #>

}

if ($backupForLeicaM) {
    $leicaStagingDir = importFromLeicaM
    $inputDirs += $leicaStagingDir
}

if ($inputDirs.Count -eq 0) {
    throw "No input source specified. Provide at least one -inputDirs path or use -backupForLeicaM."
}

$inputDirs = @($inputDirs | ForEach-Object { getBackupPath $_ })
foreach ($inputDir in $inputDirs){
    write-host "Backing up $inputDir to $outputDir"
    if ($copyToPhotosInProgress){
        Write-Host "Also copying imported files to $global:photosInProgressDir"
    }
    backupSource -inputDir $inputDir
}

# Remove the Leica M staging folder only when every staged file was backed up.
if ($leicaStagingDir) {
    $leicaFailures = $global:backupLog | Where-Object { $_.inputDir -eq $leicaStagingDir -and $_.Success -ne $true }
    if (@($leicaFailures).Count -eq 0 -and $global:pendingSources -notcontains $leicaStagingDir) {
        try {
            Remove-Item -Path (Split-Path $leicaStagingDir -Parent) -Recurse -Force -ErrorAction Stop
            Write-Host "Removed Leica M staging folder $leicaStagingDir"
        }
        catch {
            Write-Host -ForegroundColor Yellow "Could not remove staging folder $leicaStagingDir. $($_.Exception.Message)"
        }
    }
    else {
        Write-Host -ForegroundColor Yellow "Some Leica M files failed to back up; keeping staging folder $leicaStagingDir"
    }
}

Write-host "Script Started: " $date

foreach ($inputDir in $inputDirs){

    $log = $global:backupLog |Where-Object {$_.inputDir -eq $inputDir}
    $startDate = $log |Select-Object -First 1 -ExpandProperty StartDate
    $endDate = $log |Select-Object -Last 1 -ExpandProperty EndDate
    $fileCount = $log |Where-Object {$_.inputDir -eq $inputDir} | Measure-Object | Select-Object -ExpandProperty Count
    $fileSuccessCount = $log | Where-Object {$_.Success -eq $true} | Measure-Object | Select-Object -ExpandProperty Count
    $fileErrorCount = $log | Where-Object {$_.Success -eq $false} | Measure-Object | Select-Object -ExpandProperty Count
    $fileExistCount = $log | Where-Object {$_.Success -eq $true -and $_.Message -eq "File already exists"} | Measure-Object | Select-Object -ExpandProperty Count
    $newFilesCount = $fileSuccessCount - $fileExistCount
    $totalSize = $log | Measure-Object -Property FileSize -Sum | Select-Object -ExpandProperty Sum

    Write-Host
    Write-Host "$inputDir "
    Write-Host "Started: " $startDate
    Write-host "Ended: " $endDate
    Write-Host "Total Size: " ([math]::Ceiling($totalSize / 1MB)) "MB"
    if ($startDate -and $endDate) {
        Write-Host "Time taken: " (New-TimeSpan -Start $startDate -End $endDate)
    }
    $volSeconds = if ($startDate -and $endDate) { ($endDate - $startDate).TotalSeconds } else { 0 }
    $volSpeedMBps = if ($volSeconds -gt 0) { ($totalSize / 1MB) / $volSeconds } else { 0 }
    Write-Host "Transfer Speed: $([math]::Round($volSpeedMBps, 0)) MB/s"
    if ($global:pendingSources -contains $inputDir) {
        Write-Host -ForegroundColor Yellow "Backup of $inputDir incomplete; unfinished files remain in $global:resumeLogPath."
    }else{
        Write-Host -ForegroundColor Gray "Backup of $inputDir complete."
    }
    Write-Host -ForegroundColor Yellow "$fileCount total files in source."
    if ($newFilesCount -gt 0) {
        Write-Host -ForegroundColor Green "$newFilesCount new files copied."
    }else{
        Write-Host -ForegroundColor Yellow "No new files copied."
    }
    Write-Host -ForegroundColor Yellow "$fileExistCount files already existed in destination."
    Write-Host -ForegroundColor Green "$fileSuccessCount total files succssfully backed up."
        
    if ($fileErrorCount -gt 0) {
        Write-Host -ForegroundColor Red "$fileErrorCount files could not be copied."
        <#
        Write-Host -ForegroundColor Red "Files not copied:"
        foreach ($file in $filesNotCopied){
            Write-Host -ForegroundColor Red $file
        }
        #>
    }
    Write-Host "------------------------------------------"
}
$endDate = Get-Date
$overallTotalSize = $global:backupLog | Measure-Object -Property FileSize -Sum | Select-Object -ExpandProperty Sum
$sizeBytes = $overallTotalSize
$timeTaken = ($endDate - $date).TotalSeconds
if ($timeTaken -gt 0){
    $speedMBps = ($overallTotalSize / 1MB) / $timeTaken
}else{
    $speedMBps = 0
}
Write-Host "Total Size (all volumes): " ([math]::Ceiling($overallTotalSize / 1MB)) "MB"
Write-Output "Total Transfer Speed: $([math]::Round($speedMBps, 0)) MB/s"
Write-Host "Total Time taken: " (New-TimeSpan -Start $date -End $endDate)
if ($global:pendingSources.Count -gt 0 -or @($global:backupLog | Where-Object { $_.Success -eq $false }).Count -gt 0) {
    throw "Backup incomplete. Pending files are saved in $global:resumeLogPath. Rerun with the same options and choose Resume."
}
