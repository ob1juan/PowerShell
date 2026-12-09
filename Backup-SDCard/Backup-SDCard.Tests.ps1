[CmdletBinding()]
param(
    [string]$scriptPath = (Join-Path $PSScriptRoot "Backup-SDCard.ps1")
)

$ErrorActionPreference = "Stop"
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    $scriptPath, [ref]$tokens, [ref]$parseErrors
)
if ($parseErrors) {
    throw ($parseErrors.Message -join "; ")
}

$scriptDirectory = Split-Path -Parent (Resolve-Path -LiteralPath $scriptPath).Path
$environmentModulePath = Join-Path $scriptDirectory "CardBackup.Environment.psm1"
$pathsModulePath = Join-Path $scriptDirectory "CardBackup.Paths.psm1"
$modulePaths = @($environmentModulePath, $pathsModulePath)
Import-Module -Name $modulePaths -ErrorAction Stop

# Load functions without running a backup or touching the user's logs.
$functions = $ast.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst]
}, $false)
foreach ($definition in $functions) {
    . ([scriptblock]::Create($definition.Extent.Text))
}

function assertTrue([bool]$condition, [string]$message) {
    if (-not $condition) {
        throw $message
    }
}

$progressRecords = [Collections.Generic.List[object]]::new()
function Write-Progress {
    [CmdletBinding()]
    param(
        [string]$Activity,
        [string]$Status,
        [string]$CurrentOperation,
        [ValidateRange(-1, 100)]
        [int]$PercentComplete = -1,
        [ValidateRange(-1, [int]::MaxValue)]
        [int]$SecondsRemaining = -1,
        [switch]$Completed
    )

    $progressRecords.Add([pscustomobject]@{
        Status = $Status
        CurrentOperation = $CurrentOperation
        PercentComplete = $PercentComplete
        SecondsRemaining = $SecondsRemaining
        Completed = [bool]$Completed
    })
}

function assertBackupProgress([int]$expectedFiles) {
    assertTrue ($progressRecords.Count -gt 0 -and $progressRecords[-1].Completed) "Backup progress must be cleared on completion."
    $updates = @($progressRecords | Where-Object { -not $_.Completed })
    if ($expectedFiles -eq 0) {
        assertTrue ($updates.Count -eq 0) "Empty sources must not calculate per-file estimates."
        return
    }

    assertTrue ($updates[0].PercentComplete -eq 0 -and $updates[0].SecondsRemaining -eq -1) "Each source must start with zero completed files and an unknown ETA."
    assertTrue ($updates[-1].PercentComplete -eq 100 -and $updates[-1].SecondsRemaining -eq 0) "Backup progress must finish only after all attempts are logged."
    assertTrue (@($updates.CurrentOperation | Sort-Object -Unique).Count -eq $expectedFiles) "Progress must cover the selected source or resume files."
    foreach ($update in $updates) {
        assertTrue ($update.Status -like "* of $expectedFiles file(s) processed | ETA: *") "Progress status must show the selected file total and ETA."
        if ($update.PercentComplete -gt 0 -and $update.PercentComplete -lt 100) {
            assertTrue ($update.SecondsRemaining -gt 0) "Unfinished backups must estimate time remaining after a file finishes."
        }
    }
}

function newFixture([string]$name, [datetime]$created, [datetime]$modified) {
    $path = Join-Path $inputDir $name
    $parentPath = [IO.Path]::GetDirectoryName($path)
    if (-not (Test-Path -LiteralPath $parentPath)) {
        New-Item -Path $parentPath -ItemType Directory | Out-Null
    }
    Set-Content -LiteralPath $path -Value "Fixture: $name"
    $file = Get-Item -LiteralPath $path
    # CreationTime can vary by filesystem, so model it in memory while persisting
    # LastWriteTime for paths that backupSource rehydrates with Get-Item.
    $file | Add-Member -NotePropertyName CreationTime -NotePropertyValue $created -Force
    $file.LastWriteTime = $modified
    return $file
}

$testRoot = Join-Path ([IO.Path]::GetTempPath()) ("Backup-SDCard-tests-" + [guid]::NewGuid())
$inputDir = Join-Path $testRoot "source"
$outputDir = Join-Path $testRoot "backup"
$global:separator = [IO.Path]::DirectorySeparatorChar
$global:photosInProgressDir = Join-Path $testRoot "mirror"
$global:resumeLogPath = Join-Path $testRoot "resume.csv"
$global:backupLogPath = Join-Path $testRoot "backup.csv"
$global:orionBackupDir = Join-Path $testRoot "orion"
$global:orionIndex = $null
$global:backupLog = @()
$global:pendingSources = @()
$copyToPhotosInProgress = $true
$rawFolders = @()

try {
    New-Item -Path $inputDir -ItemType Directory | Out-Null
    $progressCases = @(
        @{ Completed = 0; Total = 4; Elapsed = 20; Seconds = -1; Percent = 0; ETA = "calculating..." },
        @{ Completed = 2; Total = 5; Elapsed = 20; Seconds = 30; Percent = 40; ETA = "00:00:30" },
        @{ Completed = 5; Total = 5; Elapsed = 50; Seconds = 0; Percent = 100; ETA = "00:00:00" },
        @{ Completed = 1; Total = 2; Elapsed = 0; Seconds = -1; Percent = 50; ETA = "calculating..." },
        @{ Completed = 1; Total = 2; Elapsed = 0.05; Seconds = 1; Percent = 50; ETA = "00:00:01" },
        @{ Completed = 199; Total = 200; Elapsed = 199; Seconds = 1; Percent = 99; ETA = "00:00:01" },
        @{ Completed = 1; Total = 2; Elapsed = 90000; Seconds = 90000; Percent = 50; ETA = "25:00:00" },
        @{ Completed = 1; Total = 3; Elapsed = [int]::MaxValue; Seconds = [int]::MaxValue; Percent = 33; ETA = "596523:14:07" }
    )
    foreach ($case in $progressCases) {
        $progress = Get-CardBackupProgress `
            -completedFiles $case.Completed -totalFiles $case.Total `
            -elapsed ([timespan]::FromSeconds($case.Elapsed)) -status "Processing files"
        assertTrue ($progress.SecondsRemaining -eq $case.Seconds) "ETA must use completed-file timing, round up, and fit the native progress range."
        assertTrue ($progress.PercentComplete -eq $case.Percent) "Progress must not reach 100 before all files finish."
        assertTrue ($progress.Status -eq "Processing files | ETA: $($case.ETA)") "ETA must be visible and preserve durations longer than one day."
    }

    $platformCases = @(
        @{
            Platform = "MacOS"
            OutputDir = "/Volumes/MediaFiles/Card Backup"
            PhotosInProgressVolumePath = "/Volumes/Photos-InProgress/Photo Library/In Progress/Temp Card Backup"
        },
        @{
            Platform = "Windows"
            OutputDir = "S:\Card Backup"
            PhotosInProgressVolumePath = "e:\Photos-InProgress\Photo Library\In Progress\"
        },
        @{
            Platform = "Linux"
            OutputDir = "/mnt/MediaFiles/Card Backup"
            PhotosInProgressVolumePath = "/mnt/Photos-InProgress"
        }
    )
    foreach ($case in $platformCases) {
        $defaults = Get-CardBackupDefaultFolders -platform $case.Platform
        assertTrue ($defaults.OutputDir -ceq $case.OutputDir) "$($case.Platform) must retain its Card Backup default."
        assertTrue ($defaults.PhotosInProgressVolumePath -ceq $case.PhotosInProgressVolumePath) "$($case.Platform) must retain its Photos-InProgress default."
    }

    $resolvedFolders = Resolve-CardBackupFolders `
        -outputDir "'$outputDir'" `
        -photosInProgressVolumePath ('"' + $global:photosInProgressDir + [IO.Path]::DirectorySeparatorChar + '"') `
        -orionBackupPath "'$global:orionBackupDir'"
    assertTrue ($resolvedFolders.OutputDir -eq $outputDir) "Folder overrides must strip literal shell quotes."
    assertTrue ($resolvedFolders.PhotosInProgressDir -eq (Join-Path $global:photosInProgressDir "Temp Card Backup")) "Mirror folders must append Temp Card Backup after trimming trailing separators."
    assertTrue ($resolvedFolders.OrionBackupDir -eq $global:orionBackupDir) "Orion overrides must strip literal shell quotes."
    $mirrorWithLeaf = Join-Path $global:photosInProgressDir "temp card backup"
    $resolvedFolders = Resolve-CardBackupFolders -outputDir $outputDir -photosInProgressVolumePath ($mirrorWithLeaf + [IO.Path]::DirectorySeparatorChar)
    assertTrue ($resolvedFolders.PhotosInProgressDir -ceq $mirrorWithLeaf) "An existing mirror leaf must not be appended again, regardless of case."
    assertTrue ($resolvedFolders.OrionBackupDir -eq $outputDir) "Omitted Orion roots must use the primary backup folder."
    $filesystemRoot = [IO.Path]::GetPathRoot($testRoot)
    assertTrue ((Resolve-CardBackupPath $filesystemRoot) -eq $filesystemRoot) "Path normalization must preserve filesystem roots."

    $photo = newFixture "capture.jpg" ([datetime]"2026-10-26T00:37:26") ([datetime]"2026-10-25T19:37:26")
    $expectedRelativePath = "2026/2026-10-25/source/jpg/capture.jpg"
    $expectedPath = Join-Path $outputDir $expectedRelativePath
    $expectedMirror = Join-Path $global:photosInProgressDir $expectedRelativePath

    copyFileOfType -inputDir $inputDir -file $photo -type "jpg" -parent "source" | Out-Null
    assertTrue (Test-Path -LiteralPath $expectedPath) "Photo must use its last-write date."
    assertTrue (Test-Path -LiteralPath $expectedMirror) "Mirror must use the same last-write date."
    assertTrue (-not (Test-Path (Join-Path $outputDir "2026/2026-10-26"))) "A later creation date must not create a folder."
    assertTrue ($global:backupLog[-1].Destination -eq $expectedPath) "Log must record the last-write-date destination."

    $photo | Add-Member -NotePropertyName CreationTime -NotePropertyValue ([datetime]"2026-10-29T01:00:00") -Force
    copyFileOfType -inputDir $inputDir -file $photo -type "jpg" -parent "source" | Out-Null
    assertTrue ($global:backupLog[-1].Message -eq "File already exists") "Rerun must recognize the existing backup."
    assertTrue (@(Get-ChildItem $outputDir -File -Recurse).Count -eq 1) "Changing creation date must not create duplicates."
    assertTrue (@(Get-ChildItem $global:photosInProgressDir -File -Recurse).Count -eq 1) "Mirror must not duplicate files either."

    $orionPhoto = newFixture "orion.jpg" ([datetime]"2026-10-29") ([datetime]"2026-10-25")
    copyFileToOrion -inputDir $inputDir -file $orionPhoto -parent "source" | Out-Null
    assertTrue (Test-Path -LiteralPath (Join-Path $global:orionBackupDir "2026/2026-10-25/Orion/orion.jpg")) "Orion backups must use the last-write date."

    $profile = newFixture "camera.dat" ([datetime]"2026-10-29") ([datetime]"2026-10-25")
    copyFileOfType -inputDir $inputDir -file $profile -type "profile" -parent "source" | Out-Null
    assertTrue (Test-Path (Join-Path $outputDir "Profiles/Sony/2026/2026-10-25/camera.dat")) "Profile must retain its brand folder and last-write date."
    $nestedProfile = newFixture (Join-Path "camera-settings" "camera[2].dat") ([datetime]"2026-10-29") ([datetime]"2026-10-25")
    copyFileOfType -inputDir $inputDir -file $nestedProfile -type "profile" -parent "camera-settings" | Out-Null
    assertTrue (Test-Path -LiteralPath (Join-Path $outputDir "Profiles/Sony/2026/2026-10-25/camera-settings/camera[2].dat")) "Profile paths and names must not be treated as regular expressions."

    $oldPhoto = newFixture "old.jpg" ([datetime]"2026-10-30") ([datetime]"2026-10-24")
    $newPhoto = newFixture "new.jpg" ([datetime]"2026-10-24") ([datetime]"2026-10-26")
    $filterFiles = @($oldPhoto, $newPhoto)
    function Get-ChildItem {
        param($LiteralPath, [switch]$File, [switch]$Recurse)
        return $filterFiles
    }
    $filterStartDate = getDateFilterStart "2026-10-26"
    $global:backupLog = @()
    $progressRecords.Clear()
    backupSource -inputDir $inputDir | Out-Null
    assertBackupProgress -expectedFiles 1
    assertTrue ($global:backupLog.Count -eq 1 -and $global:backupLog[0].File -eq "new.jpg") "Filter must use last-write date instead of a later creation date."
    assertTrue ($global:backupLog[0].Destination -like "*2026-10-26*") "Filtered backup destination must use the selected last-write date."

    $filterStartDate = $null
    $global:backupLog = @()
    $progressRecords.Clear()
    backupSource -inputDir $inputDir | Out-Null
    assertBackupProgress -expectedFiles 2
    assertTrue ($global:backupLog.Count -eq 2) "Omitting the filter must still process all files."
    Remove-Item Function:Get-ChildItem
    Write-Host "File-date regression tests passed."

    $inputDir = Join-Path $testRoot "resume-source"
    $outputDir = Join-Path $testRoot "resume-backup"
    New-Item -Path $inputDir -ItemType Directory | Out-Null
    $first = newFixture "first.jpg" (Get-Date) (Get-Date)
    $second = newFixture "second.jpg" (Get-Date) (Get-Date)
    $global:backupLog = @()
    $copyToPhotosInProgress = $false
    $realWriteBackupLog = ${function:writeBackupLog}
    function writeBackupLog($entry) {
        & $realWriteBackupLog -entry $entry
        throw "Simulated interruption after logging the first file."
    }
    $interrupted = $false
    $progressRecords.Clear()
    try { backupSource -inputDir $inputDir | Out-Null }
    catch {
        if ($_.Exception.Message -notlike "Simulated interruption*") { throw }
        $interrupted = $true
    }
    assertTrue $interrupted "An incomplete run must stop explicitly."
    assertTrue ($progressRecords[-1].Completed) "Interrupted backups must clear the progress bar."
    assertTrue (
        @($progressRecords | Where-Object { -not $_.Completed -and $_.PercentComplete -eq 100 }).Count -eq 0
    ) "An interrupted log write must not count the file as finished."
    $pending = @(Import-Csv -LiteralPath $global:resumeLogPath)
    assertTrue ($pending.Count -eq 2) "Checkpoint must include the in-flight and unprocessed files before copying."
    $persisted = @(Import-Csv -LiteralPath $global:backupLogPath)
    assertTrue ($persisted[-1].File -eq "first.jpg") "Each completed attempt must be logged before the run finishes."
    $firstDestination = $global:backupLog[-1].Destination
    Set-Content -LiteralPath $firstDestination -Value "Interrupted or corrupt copy"

    ${function:writeBackupLog} = $realWriteBackupLog
    $promptCount = 0
    function Read-Host {
        param($Prompt)
        $script:promptCount++
        return "Resume"
    }
    $global:backupLog = @()
    $progressRecords.Clear()
    backupSource -inputDir $inputDir | Out-Null
    assertBackupProgress -expectedFiles 2
    assertTrue ($promptCount -eq 1) "A single-source unfinished backup must offer resumption."
    assertTrue ($global:backupLog.Count -eq 2) "Resume must reload both pending paths as files."
    assertTrue (@($global:backupLog | Where-Object { $_.Success -ne $true }).Count -eq 0) "Resumed files must verify successfully."
    assertTrue ((Get-FileHash -LiteralPath $firstDestination).Hash -eq (Get-FileHash -LiteralPath $first.FullName).Hash) "Resume must repair a corrupt destination."
    assertTrue (-not (Test-Path -LiteralPath $global:resumeLogPath)) "Successful resumption must clear its checkpoint."

    $copyToPhotosInProgress = $true
    $global:photosInProgressDir = Join-Path $testRoot "unavailable-mirror"
    Set-Content -LiteralPath $global:photosInProgressDir -Value "Not a directory"
    $global:backupLog = @()
    backupSource -inputDir $inputDir | Out-Null
    assertTrue (@($global:backupLog | Where-Object { $_.PhotosInProgressSuccess -eq $false }).Count -eq 2) "Mirror failures must be recorded independently."
    assertTrue (@(Import-Csv -LiteralPath $global:resumeLogPath).Count -eq 2) "Primary success must not clear pending mirror copies."
    Remove-Item -LiteralPath $global:photosInProgressDir
    $global:backupLog = @()
    backupSource -inputDir $inputDir | Out-Null
    assertTrue (@($global:backupLog | Where-Object { $_.Message -eq "File already exists" }).Count -eq 2) "Mirror retries must reuse verified primary copies."
    assertTrue (@(Get-ChildItem -LiteralPath $global:photosInProgressDir -File -Recurse).Count -eq 2) "Resume must complete the missing mirror."

    $global:backupLog[-1] | Export-Csv -LiteralPath $global:resumeLogPath
    $global:backupLog = @()
    $promptCount = 0
    $progressRecords.Clear()
    backupSource -inputDir "$inputDir$global:separator" | Out-Null
    assertBackupProgress -expectedFiles 1
    assertTrue ($promptCount -eq 1 -and $global:backupLog.Count -eq 1) "A single pending file must resume even when the source has a trailing separator."
    assertTrue (-not (Test-Path -LiteralPath $global:resumeLogPath)) "A successful single-file resume must remove its stale checkpoint."

    # Legacy logs contain result rows rather than a pending-file manifest.
    $missing = Join-Path $inputDir "missing.jpg"
    @(
        [pscustomobject]@{ inputDir = $inputDir; Source = $second.FullName; File = $second.Name; Success = $false }
        [pscustomobject]@{ inputDir = $inputDir; Source = $missing; File = "missing.jpg"; Success = $false }
    ) | Export-Csv -LiteralPath $global:resumeLogPath
    $global:backupLog = @()
    $progressRecords.Clear()
    backupSource -inputDir $inputDir | Out-Null
    assertBackupProgress -expectedFiles 2
    assertTrue ($global:backupLog.Count -eq 2) "Legacy resume logs must retry Source, not the CSV File/Name fields."
    assertTrue ($global:backupLog[-1].Success -eq $false -and $global:backupLog[-1].Message -like "*missing.jpg*") "Missing sources must produce explicit failure logs."
    $pending = @(Import-Csv -LiteralPath $global:resumeLogPath)
    assertTrue ($pending.Count -eq 1 -and $pending[0].Source -eq $missing) "Only the unresolved file must remain pending."
    assertTrue ($global:pendingSources -contains $inputDir) "An incomplete source must not be reported as successful."

    $otherSource = Join-Path $testRoot "other-source"
    New-Item -Path $otherSource -ItemType Directory | Out-Null
    Set-Content -LiteralPath (Join-Path $otherSource "other.jpg") -Value "Other source"
    $promptCount = 0
    backupSource -inputDir $otherSource | Out-Null
    assertTrue ($promptCount -eq 0) "A source must not offer to resume another source's files."
    assertTrue (@(Import-Csv -LiteralPath $global:resumeLogPath).Count -eq 1) "A successful second source must not erase the first source's failure."

    $outputDir = Join-Path $testRoot "different-backup"
    $promptCount = 0
    backupSource -inputDir $inputDir | Out-Null
    assertTrue ($promptCount -eq 0) "Changing destinations must not reuse a different backup's checkpoint."
    $pending = @(Import-Csv -LiteralPath $global:resumeLogPath)
    assertTrue ($pending.Count -eq 1 -and $pending[0].OutputDir -ne $outputDir) "Other destinations' pending work must survive."

    $global:backupLogPath = Join-Path $testRoot "missing-log-directory/backup.csv"
    $loggingFailed = $false
    try { backupSource -inputDir $otherSource | Out-Null }
    catch { $loggingFailed = $true }
    assertTrue $loggingFailed "Failure to persist the backup log must stop the run."
    assertTrue (@(Import-Csv -LiteralPath $global:resumeLogPath).Count -eq 2) "Logging failures must preserve completed-but-unlogged work and unrelated pending files."
    $global:backupLogPath = Join-Path $testRoot "backup.csv"
    $invalidLogFailed = $false
    Set-Content -LiteralPath $global:resumeLogPath -Value @('"BrokenHeader"', '"invalid"')
    try { backupSource -inputDir $otherSource | Out-Null }
    catch { $invalidLogFailed = $true }
    assertTrue $invalidLogFailed "Invalid resume entries must fail explicitly instead of being silently discarded."
    assertTrue ((Get-Content -LiteralPath $global:resumeLogPath -Raw) -like '*"invalid"*') "Invalid logs must remain available for recovery."

    # Exercise the entry point with isolated log paths, never the user's home logs.
    $isolatedScript = $ast.Extent.Text.Replace(
        '~/Backup-SDCard-Resume.log', (Join-Path $testRoot "entry-resume.csv")
    ).Replace('~/Backup-SDCard-Log.log', (Join-Path $testRoot "entry-backup.csv"))
    $isolatedScriptDirectory = Join-Path $testRoot "scripts"
    New-Item -Path $isolatedScriptDirectory -ItemType Directory | Out-Null
    Copy-Item -LiteralPath $modulePaths -Destination $isolatedScriptDirectory
    $isolatedScriptPath = Join-Path $isolatedScriptDirectory "Backup-SDCard.ps1"
    Set-Content -LiteralPath $isolatedScriptPath -Value $isolatedScript
    $entrySource = Join-Path $testRoot "entry-source"
    $entryDestination = Join-Path $testRoot "entry-backup"
    New-Item -Path $entrySource -ItemType Directory | Out-Null
    Set-Content -LiteralPath (Join-Path $entrySource "entry.jpg") -Value "Entry-point fixture"
    Set-Content -LiteralPath $entryDestination -Value "Destination is unavailable"
    $entryFailed = $false
    try {
        & $isolatedScriptPath -inputDirs $entrySource -outputDir $entryDestination | Out-Null
    }
    catch {
        if ($_.Exception.Message -notlike "Backup incomplete.*") { throw }
        $entryFailed = $true
    }
    assertTrue $entryFailed "The full script must fail explicitly when files remain pending."
    assertTrue (@(Import-Csv -LiteralPath $global:resumeLogPath).Count -eq 1) "A failed entry-point run must retain its pending file."
    assertTrue ((Import-Csv -LiteralPath $global:backupLogPath).Success -eq "False") "The failure must already be in the persistent backup log."
    Remove-Item -LiteralPath $entryDestination
    & $isolatedScriptPath -inputDirs $entrySource -outputDir $entryDestination | Out-Null
    assertTrue (-not (Test-Path -LiteralPath $global:resumeLogPath)) "Rerunning the full script must complete and clear the pending backup."
    $entryLog = @(Import-Csv -LiteralPath $global:backupLogPath)
    assertTrue ($entryLog.Count -eq 2 -and $entryLog[-1].Success -eq "True") "Resumption must append success without losing the original failure."

    $cachedReviewPath = Join-Path $isolatedScriptDirectory "Review-CardBackup.ps1"
    Copy-Item -LiteralPath (Join-Path $scriptDirectory "Review-CardBackup.ps1") -Destination $cachedReviewPath
    $cachedRunnerPath = Join-Path $testRoot "cached-environment.ps1"
    $cachedRunner = {
        param($entryPoint, $scripts, $currentModulePath, $source, $destination)
        $ErrorActionPreference = "Stop"
        $modulePath = Join-Path $scripts "CardBackup.Environment.psm1"
        $currentModule = Get-Content -LiteralPath $currentModulePath -Raw
        $olderModule = $currentModule.Replace(", Get-CardBackupProgress", "")
        Set-Content -LiteralPath $modulePath -Value $olderModule
        $cachedModule = Import-Module -Name $modulePath -Force -PassThru -ErrorAction Stop
        if ($cachedModule.ExportedFunctions.ContainsKey("Get-CardBackupProgress")) {
            throw "The cached-module fixture must not export the progress helper."
        }
        Set-Content -LiteralPath $modulePath -Value $currentModule

        if ($entryPoint -eq "Backup") {
            & (Join-Path $scripts "Backup-SDCard.ps1") -inputDirs $source -outputDir $destination | Out-Null
        }
        else {
            $review = & (Join-Path $scripts "Review-CardBackup.ps1") `
                -inputFolder $source -cardBackupFolder $destination -WhatIf
            if ($review.Reviewed -ne 1 -or $review.WouldMove -ne 1) {
                throw "Review must still identify the duplicate after refreshing a cached module."
            }
        }
    }
    Set-Content -LiteralPath $cachedRunnerPath -Value $cachedRunner.ToString()
    $pwshPath = (Get-Process -Id $PID).Path
    foreach ($entryPoint in @("Backup", "Review")) {
        $cachedOutput = @(& $pwshPath -NoLogo -NoProfile -File $cachedRunnerPath `
            -entryPoint $entryPoint -scripts $isolatedScriptDirectory `
            -currentModulePath $environmentModulePath -source $entrySource `
            -destination $entryDestination 2>&1)
        assertTrue ($LASTEXITCODE -eq 0) "$entryPoint must refresh an older cached environment module: $($cachedOutput -join [Environment]::NewLine)"
    }

    $killSource = Join-Path $testRoot "killed-source"
    $killDestination = Join-Path $testRoot "killed-backup"
    $killResume = Join-Path $testRoot "killed-resume.csv"
    $killLog = Join-Path $testRoot "killed-backup.csv"
    $killMarker = Join-Path $testRoot "copy-started"
    New-Item -Path $killSource -ItemType Directory | Out-Null
    Set-Content -LiteralPath (Join-Path $killSource "first.jpg") -Value "First file"
    Set-Content -LiteralPath (Join-Path $killSource "second.jpg") -Value "Unprocessed file"
    $childScript = "Import-Module -Name '$($environmentModulePath.Replace("'", "''"))' -ErrorAction Stop" +
        [Environment]::NewLine + "Import-Module -Name '$($pathsModulePath.Replace("'", "''"))' -ErrorAction Stop" +
        [Environment]::NewLine + ($functions.Extent.Text -join [Environment]::NewLine) + @'

$global:backupLog = @()
$global:pendingSources = @()
$global:separator = [IO.Path]::DirectorySeparatorChar
$originalCopy = ${function:copyVerifiedFile}
function copyVerifiedFile($file, $filePath, $sourceHash, $targetName) {
    [IO.File]::WriteAllText($killMarker, "Copy in progress")
    Start-Sleep -Seconds 60
    & $originalCopy @PSBoundParameters
}
backupSource -inputDir $killSource
'@
    $childVariables = @{
        killSource = $killSource; outputDir = $killDestination
        "global:resumeLogPath" = $killResume; "global:backupLogPath" = $killLog
        killMarker = $killMarker
    }
    $prefix = ($childVariables.GetEnumerator() | ForEach-Object {
        '$' + $_.Key + " = '" + $_.Value.Replace("'", "''") + "'"
    }) -join [Environment]::NewLine
    $process = [Diagnostics.Process]::new()
    $process.StartInfo.FileName = (Get-Process -Id $PID).Path
    $process.StartInfo.UseShellExecute = $false
    $childPath = Join-Path $testRoot "interrupted-backup.ps1"
    Set-Content -LiteralPath $childPath -Value ($prefix + [Environment]::NewLine + $childScript)
    foreach ($argument in @("-NoLogo", "-NoProfile", "-File", $childPath)) {
        $process.StartInfo.ArgumentList.Add($argument)
    }
    $started = $false
    try {
        $started = $process.Start()
        assertTrue $started "The interruption fixture must start."
        $deadline = (Get-Date).AddSeconds(20)
        while (-not (Test-Path -LiteralPath $killMarker) -and -not $process.HasExited -and (Get-Date) -lt $deadline) {
            Start-Sleep -Milliseconds 100
        }
        assertTrue ((Test-Path -LiteralPath $killMarker) -and -not $process.HasExited) "The child must reach an in-flight copy before termination."
        $process.Kill()
        $process.WaitForExit()
        assertTrue (@(Import-Csv -LiteralPath $killResume).Count -eq 2) "A forcibly terminated process must leave both in-flight and unprocessed files resumable."
    }
    finally {
        if ($started -and -not $process.HasExited) {
            $process.Kill()
            $process.WaitForExit()
        }
        $process.Dispose()
    }
    $global:resumeLogPath = $killResume
    $global:backupLogPath = $killLog
    $outputDir = $killDestination
    $copyToPhotosInProgress = $false
    $global:backupLog = @()
    backupSource -inputDir $killSource | Out-Null
    assertTrue ($global:backupLog.Count -eq 2 -and @($global:backupLog | Where-Object { $_.Success -ne $true }).Count -eq 0) "A fresh process's checkpoint must resume both files successfully."
    assertTrue (-not (Test-Path -LiteralPath $killResume)) "Successful recovery after forced termination must clear its checkpoint."

    $emptySource = Join-Path $testRoot "empty-source"
    New-Item -Path $emptySource -ItemType Directory | Out-Null
    $progressRecords.Clear()
    & $isolatedScriptPath -inputDirs $emptySource -outputDir $entryDestination | Out-Null
    assertBackupProgress -expectedFiles 0
    assertTrue (-not (Test-Path -LiteralPath $global:resumeLogPath)) "An empty source must complete without creating phantom pending entries."
    assertTrue ($global:backupLog.Count -eq 0) "An empty source must not produce a phantom failed attempt."
    Write-Host "Backup resumption regression tests passed."

    $inputDir = Join-Path $testRoot "shared-source"
    $sharedDestination = Join-Path $testRoot "shared-backup"
    $sharedMirror = Join-Path $testRoot "shared-mirror"
    $reviewScriptPath = Join-Path $scriptDirectory "Review-CardBackup.ps1"
    $mediaCases = @(
        @{ Name = "capture.JPEG"; Folder = "jpg" },
        @{ Name = "capture.TIFF"; Folder = "tif" },
        @{ Name = "capture.HEIC"; Folder = "heif" },
        @{ Name = "capture.CR3"; Folder = "raw" },
        @{ Name = "capture.MKV"; Folder = "video" },
        @{ Name = "capture.WAV"; Folder = "audio" },
        @{ Name = "notes.txt"; Folder = "unknown" },
        @{ Name = "sony[1].DAT"; Brand = "Sony" },
        @{ Name = "leica.LCS"; Brand = "Leica" }
    )
    foreach ($case in $mediaCases) {
        $relativeSource = Join-Path "DCIM" $case.Name
        $null = newFixture $relativeSource ([datetime]"2026-10-29") ([datetime]"2026-10-25")
    }
    & $isolatedScriptPath -inputDirs $inputDir -outputDir $sharedDestination `
        -copyToPhotosInProgress -photosInProgressVolumePath "'$sharedMirror'" | Out-Null
    foreach ($case in $mediaCases) {
        if ($case.Brand) {
            $parts = @("Profiles", $case.Brand, "2026", "2026-10-25", "DCIM", $case.Name)
        } else {
            $parent = if ($case.Folder -eq "unknown") { "other" } else { "DCIM" }
            $parts = @("2026", "2026-10-25", $parent, $case.Folder, $case.Name)
        }
        $relativePath = [IO.Path]::Combine([string[]]$parts)
        $destination = Join-Path $sharedDestination $relativePath
        $mirror = Join-Path (Join-Path $sharedMirror "Temp Card Backup") $relativePath
        assertTrue (Test-Path -LiteralPath $destination) "$($case.Name) must retain its expected type/profile layout."
        assertTrue (Test-Path -LiteralPath $mirror) "$($case.Name) must use the same layout in the mirror."
    }
    $review = & $reviewScriptPath -inputFolder $inputDir -cardBackupFolder $sharedDestination `
        -logPath (Join-Path $testRoot "shared-review.csv")
    assertTrue ($review.Moved -eq $mediaCases.Count -and $review.Failed -eq 0 -and $review.ExpectedMissing -eq 0) "Review must recognize every media category produced by Backup-SDCard."

    $inputDir = Join-Path $testRoot "shared-orion-source"
    $customOrionRoot = Join-Path $testRoot "custom-orion"
    $null = newFixture (Join-Path "DCIM" "custom-orion.jpg") ([datetime]"2026-10-29") ([datetime]"2026-10-25")
    & $isolatedScriptPath -inputDirs $inputDir -outputDir $sharedDestination `
        -backupForOrion -orionBackupPath "'$customOrionRoot'" | Out-Null
    $orionRelativePath = [IO.Path]::Combine("2026", "2026-10-25", "Orion", "custom-orion.jpg")
    assertTrue (Test-Path -LiteralPath (Join-Path $customOrionRoot $orionRelativePath)) "Custom Orion roots must retain their dated layout."
    $review = & $reviewScriptPath -inputFolder $inputDir -cardBackupPath $sharedDestination `
        -backupForOrion -orionBackupPath $customOrionRoot -logPath (Join-Path $testRoot "shared-orion-review.csv")
    assertTrue ($review.Moved -eq 1 -and $review.Failed -eq 0) "Review must recognize Backup-SDCard's custom Orion layout."
    Write-Host "Shared card backup module regression tests passed."
}
finally {
    Remove-Item -LiteralPath $testRoot -Recurse -Force
}
