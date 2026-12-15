# Install Windows without USB

Install a second Windows (dual boot) straight from an ISO, from inside the Windows you are
running now. No USB stick, no boot-menu keys, no Disk Management.

Your current Windows keeps working and stays in the boot menu, so this is a safe way to try a
new Windows (or a custom ISO) next to the one you have.

[![Download v1.0.0 (.zip)](https://img.shields.io/badge/Download-v1.0.0%20%28.zip%29-2ea44f?style=for-the-badge)](https://github.com/CatGamerOP/InstallWindowsWithoutUSB/releases/download/v1.0.0/InstallWindowsWithoutUSB-v1.0.0.zip)

For Windows 10 and 11. Then follow [How to use](#how-to-use). All versions: [Releases](https://github.com/CatGamerOP/InstallWindowsWithoutUSB/releases).

Based on [InstallWindowsWithoutUSB](https://github.com/kintaro00/InstallWindowsWithoutUSB) by kintaro00
and its contributors. This version is a rewrite; the original commit history is kept.

![The tool analyzing the drives of an example PC and recommending which one to shrink](docs/screenshots/analysis.png)

*The drive analysis on an example PC. More in [Screenshots](#screenshots).*

___

## What the tool does

1. **Analyzes your drives and recommends which partition to shrink.**
   It checks every internal NTFS partition: free space, how far Windows can actually shrink it,
   SSD or HDD, BitLocker, and whether it holds your running Windows (or another one).
2. **Shrinks it and creates a new partition named `Dual Boot`** (NTFS), right from the tool.
3. **Offers to install your ISO onto `Dual Boot`**: pick the ISO and the edition (Home, Pro...),
   and the tool applies the image and adds it to the boot menu. If your PC's disks run on a
   RAID or Intel VMD driver, that driver is copied into the new Windows too, so it can start.

### Partition size

| | Size | |
|---|---|---|
| Recommended | **200 - 300 GB** | the tool suggests 250 GB when the drive can give it |
| Minimum | **70 GB** | enough for Windows and apps to run smoothly, with no games on that partition |

The partition you shrink always keeps enough free space for itself: at least 40 GB on a drive that
holds Windows (the one you are running or another one) and 20 GB on any other drive, or 10% of the
drive if that is more (but never more than 50 GB, so a 1 TB drive keeps 50 GB, not 100).

### How the recommendation is chosen

Only partitions that can give at least 70 GB are offered. Among those, the tool prefers, in order:

1. an SSD over a hard disk (Windows on an HDD is slow);
2. a partition with room for at least 200 GB (more than that earns no extra preference, because
   the suggested size is 250 GB);
3. NVMe over SATA;
4. unallocated space that already exists (no shrinking needed);
5. a data drive over a drive that holds Windows (the one you are running, or another one);
6. the most space.

Partitions that can't be used are listed too, with the reason (not enough free space, USB disk,
BitLocker-locked, MBR disk on a UEFI PC, unmovable files in the way, ...). When an unmovable file
limits a shrink, the tool names it and says how to move it out of the way.

___

## How to use

1. Download the .zip with the **Download** button at the top (or from the
   [latest release](https://github.com/CatGamerOP/InstallWindowsWithoutUSB/releases/latest)). Before extracting it,
   right-click the .zip > **Properties** > tick **Unblock** > **OK**, then extract it.
2. Download the Windows ISO you want to install.
3. Double-click **`Install Windows.bat`** and accept the administrator prompt. (If Windows says
   "Windows protected your PC", the .zip was not unblocked: click **More info > Run anyway**.)
4. Choose **[1] Set up dual boot** and follow the steps:
   - pick the recommended partition (or another one from the list),
   - type the size of the new partition (Enter = suggested size), then type `YES` to shrink,
   - answer **Y** when it offers to install the ISO onto `Dual Boot`, choose the ISO and the edition.
5. Restart. The new Windows starts by default so its first-time setup can finish;
   your old Windows is in the same boot menu.

Other menu options:

- **[2] Install an ISO onto an existing partition**: e.g. a `Dual Boot` partition you made earlier.
  The list says what would happen to each partition (empty / has files - will be formatted /
  BitLocker), and **[N]** creates a new `Dual Boot` partition from there.
- **[3] Only analyze my drives**: shows the recommendation table and changes nothing.

Want to see every step without changing anything? Run it in dry-run mode from the tool's folder,
in Command Prompt:

```
"Install Windows.bat" -DryRun
```

or in PowerShell:

```
& ".\Install Windows.bat" -DryRun
```

Add `-IsoPath "C:\path\to\Windows.iso"` to skip the question which ISO to use.

A dry run changes no partitions or boot entries. It only writes its log (`InstallWindows.log`
next to the tool), and to list the ISO's editions it mounts the ISO read-only, or extracts it
into a new folder in `%TEMP%` that it deletes at the end.

___

## Screenshots

These show the tool on an example PC: its drives, labels, sizes and ISO are made up.

**[1] Set up dual boot**, continuing from the analysis at the top: Enter picks the recommended E:
and the suggested 250 GB, then typing `YES` confirms the shrink.

![Choosing the drive and the size of the Dual Boot partition, the summary, and typing YES to confirm](docs/screenshots/setup.png)

**[2] Install an ISO onto an existing partition**, here the `Dual Boot` partition (G:) made with [1]:
the edition, the partition and the final summary.

![Installing an ISO: choosing the edition and the Dual Boot partition, Fast Startup, and the final summary](docs/screenshots/install.png)

___

## Safety

- It never installs onto the Windows you are running, the drive with the ISO or the tool,
  USB/SD/virtual disks, recovery partitions or BitLocker-encrypted partitions.
- It only uses disks your PC can start Windows from: GPT disks on a UEFI PC, MBR disks on a
  BIOS PC. Windows Setup refuses the other combination and Microsoft does not support it.
- Nothing is erased until the very last step: a partition that has files (or another Windows) on
  it is only formatted after the final summary, when you type its drive letter.
- Before shrinking it shows a summary and waits for you to type `YES`. Free space and BitLocker
  are checked again right before the shrink.
- If creating the new partition fails after the shrink, the tool removes the half-made partition
  and gives the space back. If it can't, it tells you exactly what to fix in Disk Management.
- **Boot menu:** it is backed up first (`bcdedit /import <file>` undoes the change). The new entry
  uses the classic text boot menu, which appears before any Windows loads, so your current Windows
  can still be chosen even if the new one fails to start. A menu time under 5 seconds is raised
  to 10.
- **BitLocker:** changing the boot menu can make BitLocker ask for the recovery key. When the
  running Windows drive is protected, the tool offers to suspend BitLocker. It stays suspended
  until you start **that** Windows again, so pick it in the boot menu once the new Windows has
  finished its setup. Keep your recovery key at hand anyway: <https://aka.ms/myrecoverykey>.
- **Fast Startup:** with two Windows installations it can corrupt files on shared drives, so the
  tool offers to turn it off in both Windows (the new one before it ever starts).
- If another Windows on the PC is hibernated, the tool warns you before changing partitions or
  installing.
- Shrinking a partition is normally safe, but a power cut during it can damage data:
  **back up anything important first.**

The tool's own steps are logged to `InstallWindows.log` next to it (or in `%TEMP%` if that folder
is read-only). DISM writes its details to `%windir%\Logs\DISM\dism.log`.

___

## FAQ

**Why can a drive only shrink a little, although it has lots of free space?**
> Windows can't move some files (page file, hibernation file, restore points, the NTFS change
> journal). The tool names the file that is in the way. Turn off hibernation (`powercfg /h off`),
> temporarily turn off System Protection for that drive, or set "No paging file" for it, restart,
> and run the tool again.

**Why can a drive only shrink to where the "NTFS change journal" is?**
> The change journal (`$UsnJrnl`) can't be moved while Windows runs. Delete it with
> `fsutil usn deletejournal /n E:` (use your drive letter; Windows creates a new one when a program
> needs it) and run the tool again.

**It says Windows' storage management does not work on this PC.**
> Many tweaked/debloated Windows builds disable the services and drivers behind `Get-Disk`,
> `Resize-Partition` and friends (smphost, Storage Spaces). The tool then reads the disks directly
> and does the partition work with `diskpart`, which only needs the "Virtual Disk" service (`vds`)
> and, for shrinking, "Optimize drives" (`defragsvc`). It changes no services.

**My disk is MBR and the tool won't use it.**
> On a PC that starts in UEFI mode, Windows needs a GPT disk. To use an MBR data disk, copy its
> files elsewhere, convert it to GPT in Disk Management (this erases it) and copy them back.
> `MBR2GPT` can only convert a disk that already starts Windows.

**The ISO won't mount.**
> The tool then extracts only the files it needs with the included 7-Zip (`7z.exe`, `7z.dll`)
> to a new folder in `%TEMP%` and deletes it afterwards. (Some tweaked builds disable the
> "Microsoft Virtual Drive Enumerator", which every way of mounting an ISO needs.)

**Does it use my ISO's `autounattend.xml` and `$OEM$` scripts?**
> Yes. `autounattend.xml` is copied to `Windows\Panther\unattend.xml` of the new Windows, and the
> `sources\$OEM$\$$` / `$1` folders are copied like Windows Setup would.

**Does the new Windows get recovery tools (Startup Repair, Reset this PC)?**
> Yes. The tool copies the image's `Winre.wim` onto the `Dual Boot` partition and registers it,
> so the new Windows doesn't depend on the recovery partition of your current one.

**How do I change which Windows starts by default?**
> Win + R > `msconfig` > **Boot**, or System > Advanced system settings > Startup and Recovery.

**How do I remove the second Windows later?**
> Start your original Windows, delete the `Dual Boot` partition in Disk Management
> (`diskmgmt.msc`), extend the partition you shrank into the free space, and delete the old entry
> in `msconfig` > **Boot** (or restore the boot menu backup with `bcdedit /import <file>`).

___

## Files

| File | |
|---|---|
| `Install Windows.bat` | Double-click this. Starts the tool with administrator rights. |
| `InstallWindows.ps1` | The tool itself (Windows PowerShell 5.1, built into Windows 10/11). |
| `7z.exe`, `7z.dll` | 7-Zip 26.06 (x64) by Igor Pavlov, the fallback for ISOs that Windows can't mount. 7-Zip is free software under the GNU LGPL (some parts under the BSD 3-clause or 2-clause license, some with the unRAR restriction); see `7-Zip-License.txt`. Source code: [7-zip.org](https://www.7-zip.org/). |
| `7-Zip-License.txt` | 7-Zip's license, unchanged from the official 7-Zip 26.06 package. |
| `LICENSE` | The MIT License for this project's own files (see [License](#license)). |
| `tests\` | Unit tests for the recommendation, partition math and target checks (Pester 3.4, built into Windows, or 4.x). From the tool's folder: `powershell -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -MaximumVersion 4.99.99; Invoke-Pester .\tests"` |
| `docs\screenshots\` | The screenshots in this README. |

___

## License

The files of this version - `InstallWindows.ps1`, `Install Windows.bat`, the tests, this README
and its screenshots - are released under the [MIT License](LICENSE).

That license does not cover:

- `7z.exe` and `7z.dll`: they are 7-Zip, under its own license (`7-Zip-License.txt`).
- The original project, [kintaro00/InstallWindowsWithoutUSB](https://github.com/kintaro00/InstallWindowsWithoutUSB),
  whose commit history is included here. It was published without a license.
