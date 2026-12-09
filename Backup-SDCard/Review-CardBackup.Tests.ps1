[CmdletBinding()]
param(
    [string]$scriptPath = (Join-Path $PSScriptRoot "Review-CardBackup.ps1")
)

$ErrorActionPreference = "Stop"
$scriptPath = (Resolve-Path -LiteralPath $scriptPath).Path
$environmentModulePath = Join-Path (Split-Path -Parent $scriptPath) "CardBackup.Environment.psm1"
$environmentModule = Import-Module -Name $environmentModulePath -PassThru -ErrorAction Stop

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
    New-File -path $missingPhoto -content "not backed up" -modified ([datetime]"2026-10-25T11:00:00")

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

    $result = & $scriptPath `
        -inputFolder $inputFolder `
        -cardBackupFolder $cardBackupFolder `
        -logPath $logPath

    $recycledPhoto = Join-PathParts -root $inputFolder -parts @(
        "to-be-recycled", "DCIM", "capture.jpg"
    )
    $recycledProfile = Join-PathParts -root $inputFolder -parts @(
        "to-be-recycled", "Settings", "camera.dat"
    )
    Assert-True (-not (Test-Path -LiteralPath $sourcePhoto)) "Verified input photo must be moved."
    Assert-True (Test-Path -LiteralPath $recycledPhoto) "Verified photo must be preserved under to-be-recycled."
    Assert-True (-not (Test-Path -LiteralPath $profile)) "Verified profile must be moved."
    Assert-True (Test-Path -LiteralPath $recycledProfile) "Profile relative path must be preserved while recycling."
    Assert-True (Test-Path -LiteralPath $missingPhoto) "Missing backup must remain in input."
    Assert-True (Test-Path -LiteralPath $conflictPhoto) "Checksum conflict must remain in input."
    Assert-True ($result.Moved -eq 2) "Two checksum-verified duplicates must be moved."
    Assert-True ($result.ExpectedMissing -eq 1) "Missing backup must be reported."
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
    $internalLogPath = Join-Path $testRoot "internal-review.csv"

    & $scriptPath `
        -inputFolder $wrongDateFolder `
        -cardBackupFolder $cardBackupFolder `
        -logPath $internalLogPath | Out-Null

    Assert-True (-not (Test-Path -LiteralPath $wrongDatePhoto)) "Wrong-date Card Backup duplicate must be moved."
    Assert-True (
        Test-Path -LiteralPath (Join-PathParts -root $wrongDateFolder -parts @(
            "to-be-recycled", "DCIM", "jpg", "old-date.jpg"
        ))
    ) "Wrong-date duplicate must be recycled beneath its input folder."
    Assert-True (Test-Path -LiteralPath $correctOldDatePhoto) "Correct Card Backup file must remain."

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
            "to-be-recycled", "DCIM", "orion.jpg"
        ))
    ) "Verified Orion duplicate must use the Orion layout and be recycled."

    $whatIfRoot = Join-Path $testRoot "what-if-input"
    $whatIfSource = Join-PathParts -root $whatIfRoot -parts @("DCIM", "dry-run.jpg")
    $whatIfDestination = Join-PathParts -root $cardBackupFolder -parts @(
        "2026", "2026-10-25", "DCIM", "jpg", "dry-run.jpg"
    )
    New-File -path $whatIfSource -content "dry run" -modified ([datetime]"2026-10-25T16:00:00")
    Copy-File -source $whatIfSource -destination $whatIfDestination
    $whatIfLog = Join-PathParts -root $testRoot -parts @("what-if-logs", "review.csv")
    $whatIfResult = & $scriptPath `
        -inputFolder $whatIfRoot `
        -cardBackupFolder $cardBackupFolder `
        -logPath $whatIfLog `
        -WhatIf
    Assert-True (Test-Path -LiteralPath $whatIfSource) "WhatIf must not move the input file."
    Assert-True (-not (Test-Path -LiteralPath $whatIfLog)) "WhatIf must not create an audit log."
    Assert-True (
        -not (Test-Path -LiteralPath ([IO.Path]::GetDirectoryName($whatIfLog)))
    ) "WhatIf must not create the audit log directory."
    Assert-True ($whatIfResult.WouldMove -eq 1) "WhatIf must report the planned move."

    $records = @(Import-Csv -LiteralPath $logPath)
    Assert-True (
        @($records | Where-Object { $_.Action -eq "MovedToRecycle" }).Count -eq 2
    ) "Each completed move must be logged."
    Assert-True (
        @($records | Where-Object { $_.Action -eq "ExpectedMissing" }).Count -eq 1
    ) "Each missing destination must be logged."
    Assert-True (
        @($records | Where-Object { $_.Action -eq "ChecksumMismatch" }).Count -eq 1
    ) "Each checksum mismatch must be logged."

    $defaultInputRoot = Join-Path $testRoot "default-input"
    $defaultSource = Join-PathParts -root $defaultInputRoot -parts @("DCIM", "default.jpg")
    $defaultDestination = Join-PathParts -root $cardBackupFolder -parts @(
        "2026", "2026-10-25", "DCIM", "jpg", "default.jpg"
    )
    New-File -path $defaultSource -content "default folder" -modified ([datetime]"2026-10-25")
    Copy-File -source $defaultSource -destination $defaultDestination
    $testDefaults = (Get-CardBackupDefaultFolders).PSObject.Copy()
    $testDefaults.OutputDir = $cardBackupFolder
    $originalDefaults = & $environmentModule { ${function:Get-CardBackupDefaultFolders} }
    try {
        # Substitute only the default root so this test never uses a real backup volume.
        & $environmentModule {
            param($defaults)
            $script:testDefaultFolders = $defaults
            function script:Get-CardBackupDefaultFolders { return $script:testDefaultFolders }
        } $testDefaults
        $defaultResult = & $scriptPath -inputFolder $defaultInputRoot
        Assert-True ($defaultResult.CardBackupFolder -eq $cardBackupFolder) "Omitting cardBackupFolder must use the shared platform default."
        Assert-True ($defaultResult.Moved -eq 1) "Default-folder review must still checksum-verify and recycle duplicates."
        Assert-True (Test-Path -LiteralPath $defaultResult.LogPath) "Omitting logPath must retain the input-folder audit log."
        $rerun = & $scriptPath -inputFolder $defaultInputRoot
        Assert-True ($rerun.Reviewed -eq 0) "Reruns must exclude the default audit log and recycled files."
    }
    finally {
        & $environmentModule {
            param($definition)
            ${function:script:Get-CardBackupDefaultFolders} = $definition
            Remove-Variable -Name testDefaultFolders -Scope Script
        } $originalDefaults
    }
    Write-Host "Review-CardBackup regression tests passed."
}
finally {
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}
