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

function newFixture([string]$name, [datetime]$created, [datetime]$modified) {
    $path = Join-Path $inputDir $name
    Set-Content -LiteralPath $path -Value "Fixture: $name"
    $file = Get-Item -LiteralPath $path
    # Override timestamps in memory so the tests don't depend on OS/timezone rules.
    $file | Add-Member -NotePropertyName CreationTime -NotePropertyValue $created -Force
    $file | Add-Member -NotePropertyName LastWriteTime -NotePropertyValue $modified -Force
    return $file
}

$testRoot = Join-Path ([IO.Path]::GetTempPath()) ("Backup-SDCard-tests-" + [guid]::NewGuid())
$inputDir = Join-Path $testRoot "source"
$outputDir = Join-Path $testRoot "backup"
$global:separator = [IO.Path]::DirectorySeparatorChar
$global:photosInProgressDir = Join-Path $testRoot "mirror"
$global:resumeLogPath = Join-Path $testRoot "resume.csv"
$global:backupLog = @()
$global:cameraProfiles = @(@{ brand = "Sony"; ext = ".dat" })
$global:jpgExts = @(".jpg", ".jpeg")
$copyToPhotosInProgress = $true
$rawFolders = @()

try {
    New-Item -Path $inputDir -ItemType Directory | Out-Null
    $photo = newFixture "capture.jpg" ([datetime]"2026-10-25T19:37:26") ([datetime]"2026-10-26T00:37:26")
    $expectedRelativePath = "2026/2026-10-25/source/jpg/capture.jpg"
    $expectedPath = Join-Path $outputDir $expectedRelativePath
    $expectedMirror = Join-Path $global:photosInProgressDir $expectedRelativePath

    copyFileOfType -inputDir $inputDir -file $photo -type "jpg" -parent "source" | Out-Null
    assertTrue (Test-Path -LiteralPath $expectedPath) "Photo must use its creation date."
    assertTrue (Test-Path -LiteralPath $expectedMirror) "Mirror must use the same creation date."
    assertTrue (-not (Test-Path (Join-Path $outputDir "2026/2026-10-26"))) "Modified date must not create a folder."
    assertTrue ($global:backupLog[-1].Destination -eq $expectedPath) "Log must record the creation-date destination."

    $photo.LastWriteTime = [datetime]"2026-10-29T01:00:00"
    copyFileOfType -inputDir $inputDir -file $photo -type "jpg" -parent "source" | Out-Null
    assertTrue ($global:backupLog[-1].Message -eq "File already exists") "Rerun must recognize the existing backup."
    assertTrue (@(Get-ChildItem $outputDir -File -Recurse).Count -eq 1) "Changing modified date must not create duplicates."
    assertTrue (@(Get-ChildItem $global:photosInProgressDir -File -Recurse).Count -eq 1) "Mirror must not duplicate files either."

    $profile = newFixture "camera.dat" ([datetime]"2026-10-25") ([datetime]"2026-10-29")
    copyFileOfType -inputDir $inputDir -file $profile -type "profile" -parent "source" | Out-Null
    assertTrue (Test-Path (Join-Path $outputDir "Profiles/Sony/2026/2026-10-25/camera.dat")) "Profile must retain its brand folder and creation date."

    $oldPhoto = newFixture "old.jpg" ([datetime]"2026-10-24") ([datetime]"2026-10-30")
    $newPhoto = newFixture "new.jpg" ([datetime]"2026-10-26") ([datetime]"2026-10-24")
    $filterFiles = @($oldPhoto, $newPhoto)
    function Get-ChildItem {
        param($Path, [switch]$File, [switch]$Recurse)
        return $filterFiles
    }
    function Export-Csv {
        [CmdletBinding()]
        param(
            [Parameter(ValueFromPipeline)]$InputObject,
            [string]$Path,
            [switch]$NoTypeInformation
        )
        process {}
    }
    $filterStartDate = getDateFilterStart "2026-10-26"
    $global:backupLog = @()
    backupSource -inputDir $inputDir | Out-Null
    assertTrue ($global:backupLog.Count -eq 1 -and $global:backupLog[0].File -eq "new.jpg") "Filter must include creation-date boundary and exclude older files even if recently modified."

    $filterStartDate = $null
    $global:backupLog = @()
    backupSource -inputDir $inputDir | Out-Null
    assertTrue ($global:backupLog.Count -eq 2) "Omitting the filter must still process all files."
    Write-Host "Creation-date regression tests passed."
}
finally {
    Remove-Item -LiteralPath $testRoot -Recurse -Force
}
