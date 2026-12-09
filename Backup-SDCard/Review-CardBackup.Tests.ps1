[CmdletBinding()]
param(
    [string]$scriptPath = (Join-Path $PSScriptRoot "Review-CardBackup.ps1")
)

$ErrorActionPreference = "Stop"
$scriptPath = (Resolve-Path -LiteralPath $scriptPath).Path
$environmentModulePath = Join-Path (Split-Path -Parent $scriptPath) "CardBackup.Environment.psm1"
Import-Module -Name $environmentModulePath -ErrorAction Stop

function Assert-True([bool]$condition, [string]$message) {
    if (-not $condition) {
        throw $message
    }
}

function New-File([string]$path, [string]$content, [datetime]$modified) {
    $parent = [IO.Path]::GetDirectoryName($path)
    if (-not (Test-Path -LiteralPath $parent)) {
        New-Item -Path $parent -ItemType Directory | Out-Null
    }
    Set-Content -LiteralPath $path -Value $content
    (Get-Item -LiteralPath $path).LastWriteTime = $modified
}

function Copy-File([string]$source, [string]$destination) {
    $parent = [IO.Path]::GetDirectoryName($destination)
    if (-not (Test-Path -LiteralPath $parent)) {
        New-Item -Path $parent -ItemType Directory | Out-Null
    }
    Copy-Item -LiteralPath $source -Destination $destination
}

function Join-PathParts([string]$root, [string[]]$parts) {
    $path = $root
    foreach ($part in $parts) {
        $path = Join-Path $path $part
    }
    return $path
}

function Invoke-ReviewWithProgress([hashtable]$parameters, [string]$reviewScriptPath = $scriptPath) {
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
            Activity = $Activity
            Status = $Status
            CurrentOperation = $CurrentOperation
            PercentComplete = $PercentComplete
            SecondsRemaining = $SecondsRemaining
            Completed = [bool]$Completed
        })
    }

    $messages = @()
    $result = & $reviewScriptPath @parameters -InformationVariable messages
    return [pscustomobject]@{
        Result = $result
        Progress = $progressRecords.ToArray()
        Messages = @($messages | ForEach-Object { $_.MessageData.ToString() })
    }
}

function Assert-ReviewProgress($review) {
    Assert-True (@($review.Result).Count -eq 1) "Status must not add objects to the success output."
    Assert-True ($review.Progress.Count -gt 0) "Reviews must report progress."
    Assert-True ($review.Progress[-1].Completed) "Reviews must clear the progress bar."
    $updates = @($review.Progress | Where-Object { -not $_.Completed -and $_.PercentComplete -ge 0 })
    if ($review.Result.Reviewed -eq 0) {
        Assert-True ($updates.Count -eq 0) "Empty reviews must not calculate per-file percentages."
        return
    }

    Assert-True ($updates.Count -gt 0) "Nonempty reviews must report percentage progress."
    Assert-True ($updates[0].PercentComplete -eq 0) "Progress must start before the first file is reviewed."
    Assert-True ($updates[0].SecondsRemaining -eq -1) "ETA must be unknown before the first file is reviewed."
    Assert-True ($updates[-1].PercentComplete -eq 100) "Progress must reach 100 after the last file is reviewed."
    Assert-True ($updates[-1].SecondsRemaining -eq 0) "Completed reviews must report no time remaining."
    Assert-True (
        @($updates.CurrentOperation | Sort-Object -Unique).Count -eq $review.Result.Reviewed
    ) "Progress must identify every reviewed file."
    $previousPercent = 0
    foreach ($update in $updates) {
        Assert-True ($update.PercentComplete -ge $previousPercent) "Review progress must not move backwards."
        Assert-True ($update.Status -like "* | ETA: *") "ETA must be visible in the progress status."
        if ($update.PercentComplete -gt 0 -and $update.PercentComplete -lt 100) {
            Assert-True ($update.SecondsRemaining -gt 0) "Unfinished reviews must estimate time remaining after a file finishes."
        }
        $previousPercent = $update.PercentComplete
    }
}

$testRoot = Join-Path ([IO.Path]::GetTempPath()) ("Review-CardBackup-tests-" + [guid]::NewGuid())
$inputFolder = Join-Path $testRoot "input"
$cardBackupFolder = Join-Path $testRoot "Card Backup"
$logPath = Join-Path $testRoot "review.csv"

try {
    New-Item -Path $inputFolder -ItemType Directory | Out-Null
    New-Item -Path $cardBackupFolder -ItemType Directory | Out-Null

    $sourcePhoto = Join-PathParts -root $inputFolder -parts @("DCIM", "capture.jpg")
    $expectedPhoto = Join-PathParts -root $cardBackupFolder -parts @(
        "2026", "2026-10-25", "DCIM", "jpg", "capture.jpg"
    )
    New-File -path $sourcePhoto -content "matching photo" -modified ([datetime]"2026-10-25T10:00:00")
    Copy-File -source $sourcePhoto -destination $expectedPhoto

    $missingPhoto = Join-PathParts -root $inputFolder -parts @("DCIM", "missing.jpg")
    $expectedMissingPhoto = Join-PathParts -root $cardBackupFolder -parts @(
        "2026", "2026-10-25", "DCIM", "jpg", "missing.jpg"
    )
    New-File -path $missingPhoto -content "not backed up" -modified ([datetime]"2026-10-25T11:00:00")
    $missingPhotoHash = (Get-FileHash -LiteralPath $missingPhoto).Hash

    $conflictPhoto = Join-PathParts -root $inputFolder -parts @("DCIM", "conflict.jpg")
    $expectedConflict = Join-PathParts -root $cardBackupFolder -parts @(
        "2026", "2026-10-25", "DCIM", "jpg", "conflict.jpg"
    )
    New-File -path $conflictPhoto -content "source content" -modified ([datetime]"2026-10-25T12:00:00")
    New-File -path $expectedConflict -content "different content" -modified ([datetime]"2026-10-25T12:00:00")

    $profile = Join-PathParts -root $inputFolder -parts @("Settings", "camera.dat")
    $expectedProfile = Join-PathParts -root $cardBackupFolder -parts @(
        "Profiles", "Sony", "2026", "2026-10-25", "Settings", "camera.dat"
    )
    New-File -path $profile -content "profile" -modified ([datetime]"2026-10-25T13:00:00")
    Copy-File -source $profile -destination $expectedProfile

    $review = Invoke-ReviewWithProgress -parameters @{
        inputFolder = $inputFolder
        cardBackupFolder = $cardBackupFolder
        logPath = $logPath
    }
    $result = $review.Result
    Assert-ReviewProgress -review $review
    foreach ($source in @($sourcePhoto, $missingPhoto, $conflictPhoto, $profile)) {
        Assert-True (
            ($review.Messages -join "`n").Contains($source)
        ) "Live status must identify each source file."
    }
    foreach ($action in @("MovedToRecycle", "ExpectedMissing", "Relocated", "ChecksumMismatch")) {
        Assert-True (
            @($review.Messages | Where-Object { $_ -like "$($action):*" }).Count -gt 0
        ) "Live status must report the $action outcome."
    }

    $recycledPhoto = Join-PathParts -root $inputFolder -parts @(
        "duplicates", "DCIM", "capture.jpg"
    )
    $recycledProfile = Join-PathParts -root $inputFolder -parts @(
        "duplicates", "Settings", "camera.dat"
    )
    Assert-True (-not (Test-Path -LiteralPath $sourcePhoto)) "Verified input photo must be moved."
    Assert-True (Test-Path -LiteralPath $recycledPhoto) "Verified photo must be preserved under duplicates."
    Assert-True (-not (Test-Path -LiteralPath $profile)) "Verified profile must be moved."
    Assert-True (Test-Path -LiteralPath $recycledProfile) "Profile relative path must be preserved while recycling."
    Assert-True (-not (Test-Path -LiteralPath $missingPhoto)) "A file with no existing backup must leave its incorrect input location."
    Assert-True (Test-Path -LiteralPath $expectedMissingPhoto) "A file with no existing backup must move to its dated destination."
    Assert-True (
        (Get-FileHash -LiteralPath $expectedMissingPhoto).Hash -eq $missingPhotoHash
    ) "Relocation must preserve file contents."
    Assert-True (
        (Get-Item -LiteralPath $expectedMissingPhoto).LastWriteTime -eq [datetime]"2026-10-25T11:00:00"
    ) "Relocation must preserve the date used for destination selection."
    Assert-True (Test-Path -LiteralPath $conflictPhoto) "Checksum conflict must remain in input."
    Assert-True ($result.Moved -eq 2) "Two checksum-verified duplicates must be moved."
    Assert-True ($result.ExpectedMissing -eq 1) "Missing backup must be reported."
    Assert-True ($result.Relocated -eq 1) "Unique-file relocations must be counted separately from duplicate moves."
    Assert-True ($result.ChecksumMismatch -eq 1) "Checksum mismatch must be reported."

    $wrongDateFolder = Join-PathParts -root $cardBackupFolder -parts @("2026", "2026-12-07")
    $wrongDatePhoto = Join-PathParts -root $wrongDateFolder -parts @(
        "DCIM", "jpg", "old-date.jpg"
    )
    $correctOldDatePhoto = Join-PathParts -root $cardBackupFolder -parts @(
        "2026", "2026-10-25", "DCIM", "jpg", "old-date.jpg"
    )
    New-File -path $wrongDatePhoto -content "old photo" -modified ([datetime]"2026-10-25T14:00:00")
    Copy-File -source $wrongDatePhoto -destination $correctOldDatePhoto
    $wrongDateRaw = Join-PathParts -root $wrongDateFolder -parts @(
        "100MSDCF", "raw", "unique.ARW"
    )
    $correctRaw = Join-PathParts -root $cardBackupFolder -parts @(
        "2026", "2026-10-25", "100MSDCF", "raw", "unique.ARW"
    )
    New-File -path $wrongDateRaw -content "unique raw photo" -modified ([datetime]"2026-10-25T14:30:00")
    $internalLogPath = Join-Path $testRoot "internal-review.csv"

    $internalResult = & $scriptPath `
        -inputFolder $wrongDateFolder `
        -cardBackupFolder $cardBackupFolder `
        -logPath $internalLogPath

    Assert-True (-not (Test-Path -LiteralPath $wrongDatePhoto)) "Wrong-date Card Backup duplicate must be moved."
    Assert-True (
        Test-Path -LiteralPath (Join-PathParts -root $wrongDateFolder -parts @(
            "duplicates", "DCIM", "jpg", "old-date.jpg"
        ))
    ) "Wrong-date duplicate must be recycled beneath its input folder."
    Assert-True (Test-Path -LiteralPath $correctOldDatePhoto) "Correct Card Backup file must remain."
    Assert-True ($internalResult.Relocated -eq 1) "A unique RAW file inside Card Backup must be relocated rather than left missing."
    Assert-True (-not (Test-Path -LiteralPath $wrongDateRaw)) "A misfiled RAW must leave the incorrect date folder."
    Assert-True (Test-Path -LiteralPath $correctRaw) "RAW relocation must recover the camera folder instead of nesting another raw folder."
    $rawRerun = & $scriptPath `
        -inputFolder (Split-Path -Parent $correctRaw) `
        -cardBackupFolder $cardBackupFolder `
        -logPath (Join-Path $testRoot "raw-rerun.csv")
    Assert-True ($rawRerun.AlreadyCorrect -eq 1 -and $rawRerun.Relocated -eq 0) "Reruns must recognize relocated RAW files as already correct."

    $correctFolder = Join-PathParts -root $cardBackupFolder -parts @(
        "2026", "2026-10-25", "DCIM", "jpg"
    )
    $correctLogPath = Join-Path $testRoot "already-correct.csv"
    & $scriptPath `
        -inputFolder $correctFolder `
        -cardBackupFolder $cardBackupFolder `
        -logPath $correctLogPath | Out-Null
    Assert-True (Test-Path -LiteralPath $correctOldDatePhoto) "A file already in place must not be moved."
    Assert-True (
        @(Import-Csv -LiteralPath $correctLogPath | Where-Object { $_.Action -eq "AlreadyCorrect" }).Count -ge 1
    ) "Already-correct files must be logged."

    $orionInputRoot = Join-Path $testRoot "orion-input"
    $orionInput = Join-PathParts -root $orionInputRoot -parts @("DCIM", "orion.jpg")
    $orionDestination = Join-PathParts -root $cardBackupFolder -parts @(
        "2026", "2026-10-25", "Orion", "orion.jpg"
    )
    New-File -path $orionInput -content "orion" -modified ([datetime]"2026-10-25T15:00:00")
    Copy-File -source $orionInput -destination $orionDestination
    $orionLogPath = Join-Path $testRoot "orion-review.csv"
    & $scriptPath `
        -inputFolder $orionInputRoot `
        -cardBackupFolder $cardBackupFolder `
        -logPath $orionLogPath `
        -backupForOrion | Out-Null
    Assert-True (
        Test-Path -LiteralPath (Join-PathParts -root $orionInputRoot -parts @(
            "duplicates", "DCIM", "orion.jpg"
        ))
    ) "Verified Orion duplicate must use the Orion layout and be recycled."

    $whatIfRoot = Join-Path $testRoot "what-if-input"
    $whatIfSource = Join-PathParts -root $whatIfRoot -parts @("DCIM", "dry-run.jpg")
    $whatIfDestination = Join-PathParts -root $cardBackupFolder -parts @(
        "2026", "2026-10-25", "DCIM", "jpg", "dry-run.jpg"
    )
    New-File -path $whatIfSource -content "dry run" -modified ([datetime]"2026-10-25T16:00:00")
    Copy-File -source $whatIfSource -destination $whatIfDestination
    $whatIfUnique = Join-PathParts -root $whatIfRoot -parts @("DCIM", "unique-dry-run.ARW")
    $whatIfUniqueDestination = Join-PathParts -root $cardBackupFolder -parts @(
        "2026", "2026-10-24", "DCIM", "raw", "unique-dry-run.ARW"
    )
    New-File -path $whatIfUnique -content "unique dry run" -modified ([datetime]"2026-10-24")
    $whatIfLog = Join-PathParts -root $testRoot -parts @("what-if-logs", "review.csv")
    $whatIfReview = Invoke-ReviewWithProgress -parameters @{
        inputFolder = $whatIfRoot
        cardBackupFolder = $cardBackupFolder
        logPath = $whatIfLog
        WhatIf = $true
    }
    $whatIfResult = $whatIfReview.Result
    Assert-ReviewProgress -review $whatIfReview
    Assert-True (
        @($whatIfReview.Messages | Where-Object { $_ -like "WouldMoveToRecycle:*" }).Count -eq 1
    ) "WhatIf must show the planned outcome without writing an audit log."
    Assert-True (Test-Path -LiteralPath $whatIfSource) "WhatIf must not move the input file."
    Assert-True (-not (Test-Path -LiteralPath $whatIfLog)) "WhatIf must not create an audit log."
    Assert-True (
        -not (Test-Path -LiteralPath ([IO.Path]::GetDirectoryName($whatIfLog)))
    ) "WhatIf must not create the audit log directory."
    Assert-True ($whatIfResult.WouldMove -eq 1) "WhatIf must report the planned move."
    Assert-True ($whatIfResult.WouldRelocate -eq 1 -and $whatIfResult.Relocated -eq 0) "WhatIf must distinguish planned relocations from duplicate moves."
    Assert-True (Test-Path -LiteralPath $whatIfUnique) "WhatIf must retain unique input files."
    Assert-True (
        -not (Test-Path -LiteralPath (Split-Path -Parent $whatIfUniqueDestination))
    ) "WhatIf must not create relocation destination folders."

    $failedInputRoot = Join-Path $testRoot "failed-input"
    $failedSource = Join-PathParts -root $failedInputRoot -parts @("DCIM", "failed.jpg")
    $failedDestination = Join-PathParts -root $cardBackupFolder -parts @(
        "2026", "2026-10-25", "DCIM", "jpg", "failed.jpg"
    )
    New-File -path $failedSource -content "unreadable checksum" -modified ([datetime]"2026-10-25")
    Copy-File -source $failedSource -destination $failedDestination
    $failedReview = & {
        function Get-FileHash { throw "Simulated checksum failure." }
        Invoke-ReviewWithProgress -parameters @{
            inputFolder = $failedInputRoot
            cardBackupFolder = $cardBackupFolder
            logPath = (Join-Path $testRoot "failed-review.csv")
        }
    }
    Assert-ReviewProgress -review $failedReview
    Assert-True ($failedReview.Result.Failed -eq 1) "Failed reviews must still advance progress."
    Assert-True (Test-Path -LiteralPath $failedSource) "Failed reviews must leave input unchanged."
    Assert-True (
        @($failedReview.Messages | Where-Object { $_ -like "ReviewFailed:*Simulated checksum failure.*" }).Count -eq 1
    ) "Live status must report review failures."

    $records = @(Import-Csv -LiteralPath $logPath)
    Assert-True (
        @($records | Where-Object { $_.Action -eq "MovedToRecycle" }).Count -eq 2
    ) "Each completed move must be logged."
    Assert-True (
        @($records | Where-Object { $_.Action -eq "ExpectedMissing" }).Count -eq 1
    ) "Each missing destination must be logged."
    Assert-True (
        @($records | Where-Object { $_.Action -eq "RelocatePending" }).Count -eq 1 -and
        @($records | Where-Object { $_.Action -eq "Relocated" }).Count -eq 1
    ) "Relocations must have pending and completed audit records."
    Assert-True (
        @($records | Where-Object { $_.Action -eq "ChecksumMismatch" }).Count -eq 1
    ) "Each checksum mismatch must be logged."

    $racingRoot = Join-Path $testRoot "racing-input"
    $racingSource = Join-PathParts -root $racingRoot -parts @("DCIM", "race.jpg")
    $racingDestination = Join-PathParts -root $cardBackupFolder -parts @(
        "2026", "2026-10-24", "DCIM", "jpg", "race.jpg"
    )
    $racingParent = Split-Path -Parent $racingDestination
    New-File -path $racingSource -content "unique race source" -modified ([datetime]"2026-10-24")
    $racingSourceHash = (Get-FileHash -LiteralPath $racingSource).Hash
    $racingReview = & {
        function New-Item {
            [CmdletBinding()]
            param([string]$Path, [string]$ItemType)

            $item = Microsoft.PowerShell.Management\New-Item @PSBoundParameters
            if ($Path -eq $racingParent) {
                Set-Content -LiteralPath $racingDestination -Value "competing contents"
            }
            return $item
        }
        Invoke-ReviewWithProgress -parameters @{
            inputFolder = $racingRoot
            cardBackupFolder = $cardBackupFolder
            logPath = (Join-Path $testRoot "racing-review.csv")
        }
    }
    Assert-ReviewProgress -review $racingReview
    Assert-True ($racingReview.Result.Failed -eq 1 -and $racingReview.Result.Relocated -eq 0) "A destination created during relocation must cause an explicit failure."
    Assert-True (
        (Get-FileHash -LiteralPath $racingSource).Hash -eq $racingSourceHash
    ) "A failed relocation must preserve the unique source."
    Assert-True (
        (Get-Content -LiteralPath $racingDestination -Raw).Trim() -eq "competing contents"
    ) "Relocation must never overwrite a concurrently created destination."
    Assert-True (
        @($racingReview.Messages | Where-Object { $_ -like "RelocateFailed:*" }).Count -eq 1
    ) "Relocation failures must be visible."

    $exclusionRoot = Join-Path $testRoot "exclusion-input"
    $excludedSources = @(
        (Join-PathParts -root $exclusionRoot -parts @("duplicates", "DCIM", "root-duplicate.jpg")),
        (Join-PathParts -root $exclusionRoot -parts @("2026", "2026-12-07", "duplicates", "DCIM", "nested-duplicate.jpg")),
        (Join-PathParts -root $exclusionRoot -parts @("older", "DUPLICATES", "DCIM", "case-duplicate.jpg")),
        (Join-PathParts -root $exclusionRoot -parts @("to-be-recycled", "DCIM", "legacy-recycled.jpg")),
        (Join-PathParts -root $exclusionRoot -parts @("archive", "TO-BE-RECYCLED", "DCIM", "legacy-nested.jpg"))
    )
    foreach ($source in $excludedSources) {
        New-File -path $source -content "Previously recycled duplicate" -modified ([datetime]"2026-10-25")
        $destination = Join-PathParts -root $cardBackupFolder -parts @(
            "2026", "2026-10-25", "DCIM", "jpg", ([IO.Path]::GetFileName($source))
        )
        Copy-File -source $source -destination $destination
    }
    $activeSource = Join-PathParts -root $exclusionRoot -parts @(
        "duplicates-keep", "DCIM", "active.jpg"
    )
    $activeDestination = Join-PathParts -root $cardBackupFolder -parts @(
        "2026", "2026-10-25", "DCIM", "jpg", "active.jpg"
    )
    New-File -path $activeSource -content "Active duplicate" -modified ([datetime]"2026-10-25")
    Copy-File -source $activeSource -destination $activeDestination
    $exclusionLog = Join-Path $testRoot "excluded-review.csv"
    foreach ($dryRun in @($true, $false)) {
        $exclusionReview = Invoke-ReviewWithProgress -parameters @{
            inputFolder = $exclusionRoot
            cardBackupFolder = $cardBackupFolder
            logPath = $exclusionLog
            WhatIf = $dryRun
        }
        Assert-ReviewProgress -review $exclusionReview
        Assert-True ($exclusionReview.Result.Reviewed -eq 1) "New and legacy duplicate folders must be excluded from review and progress totals."
        Assert-True (
            $exclusionReview.Progress.CurrentOperation -contains $activeSource
        ) "Similarly named folders must still be reviewed."
        Assert-True (
            (Test-Path -LiteralPath $activeSource) -eq $dryRun
        ) "Only the active duplicate may be moved, and only outside WhatIf."
        foreach ($source in $excludedSources) {
            Assert-True (Test-Path -LiteralPath $source) "Previously recycled files must remain untouched."
        }
    }
    Assert-True (
        @(Import-Csv -LiteralPath $exclusionLog | Where-Object { $_.Source -in $excludedSources }).Count -eq 0
    ) "Excluded recycled files must not have review audit records."

    $duplicatesRoot = Join-Path $exclusionRoot "duplicates"
    $legacyRoot = Join-Path $exclusionRoot "to-be-recycled"
    foreach ($excludedInput in @(
        $duplicatesRoot, (Join-Path $duplicatesRoot "DCIM"),
        $legacyRoot, (Join-Path $legacyRoot "DCIM")
    )) {
        $excludedReview = Invoke-ReviewWithProgress -parameters @{
            inputFolder = $excludedInput
            cardBackupFolder = $cardBackupFolder
            logPath = (Join-Path $testRoot "direct-duplicate-review.csv")
            WhatIf = $true
        }
        Assert-ReviewProgress -review $excludedReview
        Assert-True ($excludedReview.Result.Reviewed -eq 0) "Direct inputs inside new or legacy duplicate folders must not review any files."
    }

    $defaultInputRoot = Join-Path $testRoot "default-input"
    $defaultSource = Join-PathParts -root $defaultInputRoot -parts @("DCIM", "default.jpg")
    $defaultDestination = Join-PathParts -root $cardBackupFolder -parts @(
        "2026", "2026-10-25", "DCIM", "jpg", "default.jpg"
    )
    New-File -path $defaultSource -content "default folder" -modified ([datetime]"2026-10-25")
    Copy-File -source $defaultSource -destination $defaultDestination
    $defaultScriptDirectory = Join-Path $testRoot "default-scripts"
    New-Item -Path $defaultScriptDirectory -ItemType Directory | Out-Null
    Copy-Item -LiteralPath @(
        $scriptPath, (Join-Path (Split-Path -Parent $scriptPath) "CardBackup.Paths.psm1")
    ) -Destination $defaultScriptDirectory
    # Persist the fixture default so module reloads never use a real backup volume.
    $defaultModule = @(
        (Get-Content -LiteralPath $environmentModulePath -Raw)
        '$script:testDefaultFolders = Get-CardBackupDefaultFolders'
        "`$script:testDefaultFolders.OutputDir = '$($cardBackupFolder.Replace("'", "''"))'"
        'function Get-CardBackupDefaultFolders { return $script:testDefaultFolders }'
    ) -join [Environment]::NewLine
    Set-Content -LiteralPath (Join-Path $defaultScriptDirectory "CardBackup.Environment.psm1") -Value $defaultModule
    $defaultScriptPath = Join-Path $defaultScriptDirectory "Review-CardBackup.ps1"
    $defaultResult = & $defaultScriptPath -inputFolder $defaultInputRoot
    Assert-True ($defaultResult.CardBackupFolder -eq $cardBackupFolder) "Omitting cardBackupFolder must use the shared platform default."
    Assert-True ($defaultResult.Moved -eq 1) "Default-folder review must still checksum-verify and recycle duplicates."
    Assert-True (Test-Path -LiteralPath $defaultResult.LogPath) "Omitting logPath must retain the input-folder audit log."
    $emptyReview = Invoke-ReviewWithProgress -reviewScriptPath $defaultScriptPath `
        -parameters @{ inputFolder = $defaultInputRoot }
    $rerun = $emptyReview.Result
    Assert-ReviewProgress -review $emptyReview
    Assert-True ($rerun.Reviewed -eq 0) "Reruns must exclude the default audit log and recycled files."
    Write-Host "Review-CardBackup regression tests passed."
}
finally {
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}
