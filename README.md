# PowerShell

## Card Backup

[Backup-SDCard.ps1](Backup-SDCard/Backup-SDCard.ps1) copies source files into
dated, extension-based folders and verifies copies with MD5 checksums.
[Review-CardBackup.ps1](Backup-SDCard/Review-CardBackup.ps1) checks the same
LastWriteTime-based destinations and moves files there when the destination is
missing. Checksum-identical inputs move into `duplicates`; already-correct files
and checksum conflicts are left unchanged. Existing files are never overwritten.
Use `-WhatIf` to preview both relocation and duplicate moves without creating
destination folders or audit logs.
Reviews skip folders named `duplicates` and legacy `to-be-recycled` folders
(case-insensitive) at every depth, without scanning their contents. Inputs inside
such folders are also skipped; excluded files do not affect review counts,
progress, or ETA. Existing legacy folders are left in place.
Reviews show scanning status, each filename and outcome, and a file-count/percentage
progress bar, including in `-WhatIf` mode. The CSV audit columns and existing
summary fields are retained. `Relocated` and `WouldRelocate` count moves to correct
folders; existing `Moved` and `WouldMove` fields count duplicate-folder moves.
`ExpectedMissing` counts initially absent destinations, including files
successfully relocated or planned for relocation. Audit actions include
`RelocatePending`, `Relocated`, and `RelocateFailed`.

Both progress bars show `ETA: HH:MM:SS` (estimated time remaining), initially
`calculating...` until a file finishes. Estimates update at file boundaries using
average elapsed time per completed file, including verification and logging.
Backup ETAs cover the current source's filtered/resume selection, including any
mirror copies, and exclude discovery, prompts, and camera downloads. Mixed file
sizes and changing drive speeds can make estimates fluctuate.

Both scripts import these sibling modules using `$PSScriptRoot`, so keep the
modules beside the scripts when copying them elsewhere:

- [CardBackup.Environment.psm1](Backup-SDCard/CardBackup.Environment.psm1):
  OS discovery, default folders, literal shell-quote trimming, the
  `Temp Card Backup` mirror folder, the Orion root fallback, and shared
  progress/ETA calculations.
- [CardBackup.Paths.psm1](Backup-SDCard/CardBackup.Paths.psm1):
  path normalization, media/profile classification, and the shared
  LastWriteTime-based destination layout, including Orion folders.

Both scripts reload the environment module on each run so existing PowerShell
sessions use updated progress helpers instead of a cached older module. When
copying updates elsewhere, update the sibling modules along with the scripts.

`-outputDir` for backup and `-cardBackupFolder` for review are optional and use
the same platform default:

| Platform | Card Backup | Photos-InProgress mirror |
| --- | --- | --- |
| macOS | `/Volumes/MediaFiles/Card Backup` | `/Volumes/Photos-InProgress/Photo Library/In Progress/Temp Card Backup` |
| Windows | `S:\Card Backup` | `e:\Photos-InProgress\Photo Library\In Progress\Temp Card Backup` |
| Linux | `/mnt/MediaFiles/Card Backup` | `/mnt/Photos-InProgress/Temp Card Backup` |

Explicit folder arguments override these defaults. The mirror is used only
with `-copyToPhotosInProgress`; `Temp Card Backup` is appended unless already
present. Orion uses the primary Card Backup root unless `-orionBackupPath`
is supplied. Existing backup/resume logs and review audit schemas are unchanged.

```powershell
.\Backup-SDCard\Backup-SDCard.ps1 -inputDirs 'D:\DCIM' -outputDir 'S:\Card Backup'
.\Backup-SDCard\Review-CardBackup.ps1 -inputFolder 'D:\DCIM' -WhatIf
.\Backup-SDCard\Review-CardBackup.ps1 -inputFolder 'D:\DCIM' -cardBackupFolder 'S:\Card Backup'
```

Run the standalone regression suites with PowerShell 7:

```powershell
.\Backup-SDCard\Backup-SDCard.Tests.ps1
.\Backup-SDCard\Review-CardBackup.Tests.ps1
```

The tests use temporary fixtures and isolated logs, not the default backup volumes.