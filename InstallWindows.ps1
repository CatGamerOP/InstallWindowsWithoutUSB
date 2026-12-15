<#
.SYNOPSIS
    Install Windows without USB: set up a dual boot from inside your running Windows.

.DESCRIPTION
    1. Analyzes your drives and recommends which partition to shrink.
    2. Shrinks it and creates a new NTFS partition labelled "Dual Boot".
    3. Offers to install a Windows ISO onto that partition (DISM) and adds it to the
       boot menu (bcdboot). The files of your current Windows are not touched and it stays
       in the boot menu (which is backed up first).

    Run it through "Install Windows.bat" (it asks for administrator rights by itself).

.PARAMETER DryRun
    Walk through every step and print what would be done, without changing partitions,
    files or the boot configuration.

.PARAMETER IsoPath
    Path to the Windows ISO. If omitted, a file picker is shown when it is needed.
#>
[CmdletBinding()]
param(
    [switch]$DryRun,
    [string]$IsoPath
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------------------------
#  Settings
# ---------------------------------------------------------------------------------------------
$Script:Settings = @{
    PartitionLabel    = 'Dual Boot'
    MinSizeGB         = 70    # hard minimum: enough for Windows + apps, no games on that partition
    RecommendedMinGB  = 200   # recommended range for the new partition
    RecommendedMaxGB  = 300
    DefaultSizeGB     = 250   # suggested size when the partition can give at least this much
    KeepFreeGBWindows = 40    # free space that must stay on a volume that holds Windows (running or not)
    KeepFreeGBOther   = 20    # free space that must stay on any other volume
    KeepFreePercent   = 10    # ...or this share of the volume, whichever is larger,
    KeepFreeShareMaxGB = 50   # ...but the share never asks for more than this (1 TB drive: 50 GB, not 100)
    ImageHeadroomGB   = 10    # free space needed on the target on top of the expanded image
}

$Script:GptBasicData = '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}'
$Script:GptEsp       = '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'
$Script:GptDynamic   = @('{5808c8aa-7e8f-42e0-85d2-e1e90434cfb3}', '{af9b60a0-1431-4f62-bc68-3311714a69ad}')
# Disks Windows can't (reliably) boot an installed copy from.
$Script:UnbootableBusTypes = @('USB', 'SD', 'MMC', '1394', 'File Backed Virtual', 'Spaces', 'Storage Spaces', 'iSCSI')
# Volume labels of PC makers' recovery and tools partitions, never offered as an install target.
$Script:RecoveryLabelPattern = '(?i)recover|restore|winre|windows re\b|factory|^oem|^image$|_part$'

$Script:ScriptPath    = $MyInvocation.MyCommand.Path
$Script:ScriptDir     = if ($Script:ScriptPath) { Split-Path -Parent $Script:ScriptPath } else { (Get-Location).Path }
$Script:SystemLetter  = ([string]$env:SystemDrive).TrimEnd(':', '\').ToUpperInvariant()
$Script:FirmwareType  = [string]$env:firmware_type   # UEFI, Legacy (BIOS) or Unknown

$Script:OpenSource    = $null   # mounted ISO / extracted files, cleaned up on exit
$Script:PhysicalDisks = @()
$Script:BitLockerHandled = $false
$Script:BitLockerSuspended = $false
$Script:RestartRequested = $false
$Script:HibernationAcknowledged = $false
$Script:WrongStyleTargets = @()   # partitions Get-InstallTargets left out because of MBR/GPT
$Script:LogPath       = '(none)'


# A relative -IsoPath must be resolved now, while the working folder is still the user's
# (the elevated copy of this script starts in System32).
if ($IsoPath) { try { $IsoPath = (Resolve-Path -LiteralPath $IsoPath -ErrorAction Stop).ProviderPath } catch { } }

# Windows tools from the real System32, also when started from a 32-bit PowerShell.
function Get-SystemTool([string]$Name) {
    $sysnative = Join-Path $env:windir "Sysnative\$Name"
    if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess -and (Test-Path -LiteralPath $sysnative)) {
        return $sysnative
    }
    return (Join-Path $env:windir "System32\$Name")
}

# ---------------------------------------------------------------------------------------------
#  Console helpers
# ---------------------------------------------------------------------------------------------
function Write-Header([string]$Text) {
    Write-Host ''
    Write-Host ('=' * 78) -ForegroundColor DarkCyan
    Write-Host "  $Text" -ForegroundColor Cyan
    Write-Host ('=' * 78) -ForegroundColor DarkCyan
}
function Write-Step([string]$Text)    { Write-Host ''; Write-Host ">> $Text" -ForegroundColor Cyan }
function Write-Info([string]$Text)    { Write-Host "   $Text" }
function Write-Good([string]$Text)    { Write-Host "   [OK] $Text" -ForegroundColor Green }
function Write-Caution([string]$Text) { Write-Host "   [!]  $Text" -ForegroundColor Yellow }
function Write-Failure([string]$Text) { Write-Host "   [X]  $Text" -ForegroundColor Red }
function Write-DryRun([string]$Text)  { Write-Host "   [dry run] $Text" -ForegroundColor Magenta }

function Read-Answer([string]$Prompt) {
    $answer = Read-Host "   $Prompt"
    if ($null -eq $answer) { return '' }
    return ([string]$answer).Trim()
}

function Read-YesNo([string]$Question, [bool]$Default = $true) {
    $hint = if ($Default) { '[Y/n]' } else { '[y/N]' }
    while ($true) {
        $a = Read-Answer "$Question $hint"
        if ($a -eq '') { return $Default }
        if ($a -match '^(y|yes)$') { return $true }
        if ($a -match '^(n|no)$') { return $false }
        Write-Caution 'Please answer y or n.'
    }
}

function Format-Size([double]$Bytes) {
    if ($Bytes -ge 1TB) { return ('{0:N2} TB' -f ($Bytes / 1TB)) }
    if ($Bytes -ge 1GB) { return ('{0:N0} GB' -f [math]::Floor($Bytes / 1GB)) }
    return ('{0:N0} MB' -f [math]::Floor($Bytes / 1MB))
}

function ConvertTo-WholeGB([double]$Bytes) { return [int64][math]::Floor($Bytes / 1GB) }

function Limit-Text([string]$Text, [int]$Width) {
    if ($null -eq $Text) { return '' }
    if ($Text.Length -le $Width) { return $Text }
    return $Text.Substring(0, $Width - 1) + '~'
}

# Quotes arguments for a Windows command line (CommandLineToArgvW rules).
function ConvertTo-ArgumentString([string[]]$Arguments) {
    $quoted = foreach ($a in $Arguments) {
        if ($a -ne '' -and $a -notmatch '[\s"]') { $a }
        else { '"' + (($a -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"' }
    }
    return ($quoted -join ' ')
}

# Runs a native tool in this console (so progress bars show), or only prints it in dry-run mode.
# Returns the exit code.
function Invoke-Tool([string]$FilePath, [string[]]$Arguments) {
    $argString = ConvertTo-ArgumentString $Arguments
    if ($DryRun) { Write-DryRun "would run: $FilePath $argString"; return 0 }
    Write-Host "   > $FilePath $argString" -ForegroundColor DarkGray
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = $argString
    $psi.UseShellExecute = $false
    $proc = [System.Diagnostics.Process]::Start($psi)
    $proc.WaitForExit()
    return [int]$proc.ExitCode
}

# ---------------------------------------------------------------------------------------------
#  Elevation
# ---------------------------------------------------------------------------------------------
function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal $identity).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Restart-Elevated {
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Script:ScriptPath)
    if ($DryRun) { $argList += '-DryRun' }
    if ($IsoPath) { $argList += @('-IsoPath', $IsoPath) }
    $powershell = Get-SystemTool 'WindowsPowerShell\v1.0\powershell.exe'
    Start-Process -FilePath $powershell -ArgumentList (ConvertTo-ArgumentString $argList) -Verb RunAs | Out-Null
}

# ---------------------------------------------------------------------------------------------
#  Disk access
#  Normally the Storage module (Get-Disk, Resize-Partition, ...) is used. Some tweaked Windows
#  builds break it (smphost service or spaceport driver disabled or removed): every storage
#  cmdlet then returns nothing. The tool then reads the disks directly (disk IOCTLs and CIM,
#  no translated text involved) and changes them with diskpart. Nothing has to be enabled.
#  Both ways return objects with the same property names as Get-Disk/Get-Partition/Get-Volume.
# ---------------------------------------------------------------------------------------------
$Script:Backend   = 'Storage'   # or 'Diskpart'
$Script:DiskCache = $null       # snapshot of disks/partitions/volumes for the diskpart way

function Select-DiskBackend {
    $count = 0
    try { $count = @(Get-Disk -ErrorAction Stop).Count } catch { }
    if ($count -gt 0) { $Script:Backend = 'Storage'; return }
    $Script:Backend = 'Diskpart'
    Reset-DiskCache
    Write-Info 'Windows'' storage management (smphost / Storage Spaces) does not work on this PC, which is common'
    Write-Info 'on tweaked Windows builds. Using diskpart and direct disk queries instead.'
    # diskpart needs the Virtual Disk service; shrinking also needs the Optimize Drives service.
    $vds = Get-Service -Name 'vds' -ErrorAction SilentlyContinue
    if ($null -eq $vds -or [string]$vds.StartType -eq 'Disabled') {
        throw 'The "Virtual Disk" service (vds) is disabled or missing, so diskpart can''t work either. Set it to Manual and run the tool again.'
    }
    $defrag = Get-Service -Name 'defragsvc' -ErrorAction SilentlyContinue
    if ($null -eq $defrag -or [string]$defrag.StartType -eq 'Disabled') {
        Write-Caution 'The "Optimize drives" service (defragsvc) is disabled: shrinking a partition will fail until it is set to Manual.'
    }
    if (@(Get-ToolDisks).Count -eq 0) { throw 'No disks were found.' }
}

function Reset-DiskCache { $Script:DiskCache = $null }

# Refresh after a change (the Storage module caches the disk layout too).
function Update-ToolDiskInfo([int]$DiskNumber = -1) {
    if ($Script:Backend -ne 'Storage') { Reset-DiskCache; return }
    if ($DiskNumber -ge 0) { try { Update-Disk -Number $DiskNumber -ErrorAction Stop } catch { } }
    try { Update-HostStorageCache -ErrorAction Stop } catch { }
}

function Get-ToolDisks {
    if ($Script:Backend -eq 'Storage') { return @(Get-Disk -ErrorAction Stop | Sort-Object Number) }
    return @((Get-DiskpartSnapshot).Disks)
}

function Get-ToolDisk([int]$Number) {
    if ($Script:Backend -eq 'Storage') { return (Get-Disk -Number $Number -ErrorAction Stop) }
    $d = @((Get-DiskpartSnapshot).Disks | Where-Object { [int]$_.Number -eq $Number })
    if ($d.Count -eq 0) { throw "Disk $Number was not found." }
    return $d[0]
}

function Get-ToolPartitions([int]$DiskNumber) {
    if ($Script:Backend -eq 'Storage') { return @(Get-Partition -DiskNumber $DiskNumber -ErrorAction SilentlyContinue | Sort-Object Offset) }
    return @((Get-DiskpartSnapshot).Partitions | Where-Object { [int]$_.DiskNumber -eq $DiskNumber } | Sort-Object Offset)
}

function Get-ToolPartition([int]$DiskNumber, [int]$PartitionNumber) {
    if ($Script:Backend -eq 'Storage') { return (Get-Partition -DiskNumber $DiskNumber -PartitionNumber $PartitionNumber -ErrorAction Stop) }
    $p = @(Get-ToolPartitions $DiskNumber | Where-Object { [int]$_.PartitionNumber -eq $PartitionNumber })
    if ($p.Count -eq 0) { throw "Partition $PartitionNumber of disk $DiskNumber was not found." }
    return $p[0]
}

# $null when no partition has that letter.
function Get-ToolPartitionByLetter([string]$Letter) {
    if ($Script:Backend -eq 'Storage') { return (Get-Partition -DriveLetter $Letter -ErrorAction SilentlyContinue) }
    return (@((Get-DiskpartSnapshot).Partitions | Where-Object { $_.DriveLetter -eq $Letter.ToUpperInvariant() }) | Select-Object -First 1)
}

function Get-ToolVolumes {
    if ($Script:Backend -eq 'Storage') { return @(Get-Volume -ErrorAction SilentlyContinue) }
    return @((Get-DiskpartSnapshot).Volumes)
}

# $null when there is no such volume.
function Get-ToolVolume([string]$Letter) {
    if ($Script:Backend -eq 'Storage') { return (Get-Volume -DriveLetter $Letter -ErrorAction SilentlyContinue) }
    return (@((Get-DiskpartSnapshot).Volumes | Where-Object { $_.DriveLetter -eq $Letter.ToUpperInvariant() }) | Select-Object -First 1)
}

# Shrinks or grows a partition to $NewSize. diskpart only knows "by how much", so its way first
# reads the current size (a retry must never shrink twice) and works in whole MB: a shrink is
# rounded up, a grow rounded down, so neither ever asks for more than there is.
function Resize-ToolPartition([int]$DiskNumber, [int]$PartitionNumber, [string]$Letter, [int64]$NewSize) {
    if ($Script:Backend -eq 'Storage') {
        Resize-Partition -DiskNumber $DiskNumber -PartitionNumber $PartitionNumber -Size $NewSize -ErrorAction Stop
        return
    }
    if (-not $Letter) { throw 'diskpart can only resize a partition that has a drive letter.' }
    Reset-DiskCache
    $part = Get-ToolPartitionByLetter $Letter
    if ($null -eq $part -or [int]$part.DiskNumber -ne $DiskNumber -or [int]$part.PartitionNumber -ne $PartitionNumber) {
        throw "${Letter}: is no longer partition $PartitionNumber of disk $DiskNumber."
    }
    $CurrentSize = [int64]$part.Size
    if ($NewSize -lt $CurrentSize) {
        $mb = [int64][math]::Ceiling([double]($CurrentSize - $NewSize) / 1MB)
        $command = "shrink desired=$mb minimum=$mb"
    } else {
        $mb = [int64][math]::Floor([double]($NewSize - $CurrentSize) / 1MB)
        if ($mb -le 0) { return }
        $command = "extend size=$mb"
    }
    $r = Invoke-Diskpart @("select volume $Letter", $command)
    Reset-DiskCache
    if ($r.ExitCode -ne 0) { throw (Get-DiskpartErrorText $r) }
}

function Remove-ToolPartition($Partition) {
    if ($Script:Backend -eq 'Storage') {
        Remove-Partition -DiskNumber $Partition.DiskNumber -PartitionNumber $Partition.PartitionNumber -Confirm:$false -ErrorAction Stop
        return
    }
    Remove-PartitionWithDiskpart $Partition
}

function Format-ToolVolume([string]$Letter, [string]$Label) {
    if ($Script:Backend -eq 'Storage') {
        Format-Volume -DriveLetter $Letter -FileSystem NTFS -NewFileSystemLabel $Label -Confirm:$false -ErrorAction Stop | Out-Null
        return
    }
    $r = Invoke-Diskpart @("select volume $Letter", ('format fs=ntfs label="{0}" quick override' -f $Label))
    Reset-DiskCache
    if ($r.ExitCode -ne 0) { throw (Get-DiskpartErrorText $r) }
}

function Set-ToolVolumeLabel([string]$Letter, [string]$Label) {
    if ($Script:Backend -eq 'Storage') { Set-Volume -DriveLetter $Letter -NewFileSystemLabel $Label -ErrorAction Stop; return }
    $v = Get-CimInstance -ClassName Win32_Volume -Filter ("DriveLetter='{0}:'" -f $Letter) -ErrorAction Stop
    if ($null -eq $v) { throw "There is no drive ${Letter}:." }
    Set-CimInstance -InputObject $v -Property @{ Label = $Label } -ErrorAction Stop
    Reset-DiskCache
}

function Get-ToolVolumeOfPartition($Partition) {
    if ($Script:Backend -eq 'Storage') { return (Get-Volume -Partition $Partition -ErrorAction SilentlyContinue) }
    return (@((Get-DiskpartSnapshot).Volumes | Where-Object {
        [int]$_.DiskNumber -eq [int]$Partition.DiskNumber -and [int]$_.PartitionNumber -eq [int]$Partition.PartitionNumber }) | Select-Object -First 1)
}
# ---------------------------------------------------------------------------------------------
#  The diskpart way
#  Reading: the partition layout comes straight from the disk driver (read-only queries: no write
#  access, no locks), volumes from CIM (Win32_Volume). Only numbers, GUIDs and flags are used,
#  never translated text. Changing: diskpart, with a fixed list of allowed commands.
# ---------------------------------------------------------------------------------------------
$Script:DiskInfoSource = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace InstallWindowsTool {
public sealed class DiskInfo {
    public int Number; public string Error = "";
    public string Style;          // MBR, GPT or RAW
    public string DiskId;         // MBR: signature as 8 hex digits; GPT: {GUID} in upper case (as diskpart shows it)
    public long Size = -1;
    public string BusType = "Unknown"; public string Product = "";
    public int SeekPenalty = -1;  // 1 = HDD, 0 = SSD, -1 = not reported
    public bool Offline, ReadOnly;
    public bool HasExtended;      // MBR: an extended partition (its container entry has no partition number)
    public int PrimarySlotsUsed;  // MBR: entries used in the partition table itself (at most 4)
    public PartInfo[] Partitions = new PartInfo[0];
}
public sealed class PartInfo {
    public int Number; public long Offset; public long Length; public string Style;
    public int MbrType = -1; public bool Active; public Guid GptType;
}
public sealed class VolInfo {
    public int DeviceType = -1;   // 7 = disk
    public int Disk = -1, Partition = -1;
    public bool Consistent;       // exactly one extent, on that disk, at that partition's offset
}

public static class DiskQuery {
    const int Header = 48, Entry = 144;   // DRIVE_LAYOUT_INFORMATION_EX / PARTITION_INFORMATION_EX (x64 and x86)
    const uint LAYOUT = 0x00070050, PARTINFO = 0x00070048, GEOMETRY = 0x000700A0, ATTRIBUTES = 0x000700F0,
               WRITABLE = 0x00070024, PROPERTY = 0x002D1400, DEVNUMBER = 0x002D1080, EXTENTS = 0x00560000;

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr sa, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(SafeFileHandle h, uint code, byte[] inBuf, int inLen, byte[] outBuf, int outLen, out int returned, IntPtr overlapped);

    // Access 0 (or read): never a write handle, never exclusive.
    static SafeFileHandle Open(string path, uint access) { return CreateFileW(path, access, 3, IntPtr.Zero, 3, 0, IntPtr.Zero); }

    static int Ioctl(SafeFileHandle h, uint code, byte[] inBuf, ref byte[] outBuf, out int returned) {
        while (true) {
            if (DeviceIoControl(h, code, inBuf, inBuf == null ? 0 : inBuf.Length, outBuf, outBuf.Length, out returned, IntPtr.Zero)) return 0;
            int e = Marshal.GetLastWin32Error();
            if ((e == 122 || e == 234) && outBuf.Length > 0 && outBuf.Length < (1 << 20)) { outBuf = new byte[outBuf.Length * 2]; continue; }
            return e;
        }
    }
    static byte[] Query(int property) { byte[] q = new byte[12]; BitConverter.GetBytes(property).CopyTo(q, 0); return q; }
    static Guid ReadGuid(byte[] b, int o) { byte[] t = new byte[16]; Buffer.BlockCopy(b, o, t, 0, 16); return new Guid(t); }
    static string Ascii(byte[] b, int off, int limit) {
        if (off <= 0 || off >= limit) return "";
        int end = off; while (end < limit && b[end] != 0) end++;
        return Encoding.ASCII.GetString(b, off, end - off).Trim();
    }
    // The names Get-Disk uses for STORAGE_BUS_TYPE.
    static readonly string[] Buses = { "Unknown", "SCSI", "ATAPI", "ATA", "1394", "SSA", "Fibre Channel", "USB", "RAID", "iSCSI",
        "SAS", "SATA", "SD", "MMC", "Virtual", "File Backed Virtual", "Spaces", "NVMe", "SCM", "UFS", "NVMeoF" };

    static PartInfo ParseEntry(byte[] b, int e) {
        PartInfo p = new PartInfo();
        int style = BitConverter.ToInt32(b, e);
        p.Offset = BitConverter.ToInt64(b, e + 8);
        p.Length = BitConverter.ToInt64(b, e + 16);
        p.Number = BitConverter.ToInt32(b, e + 24);
        if (style == 0) { p.Style = "MBR"; p.MbrType = b[e + 32]; p.Active = b[e + 33] != 0; }
        else if (style == 1) { p.Style = "GPT"; p.GptType = ReadGuid(b, e + 32); }
        else p.Style = "RAW";
        return p;
    }

    public static DiskInfo GetDisk(int number) {
        DiskInfo d = new DiskInfo(); d.Number = number;
        string path = @"\\.\PhysicalDrive" + number;
        int r, e; byte[] b;
        using (SafeFileHandle h = Open(path, 0)) {
            if (h.IsInvalid) { d.Error = "open:" + Marshal.GetLastWin32Error(); return d; }

            b = new byte[Header + Entry * 16];
            e = Ioctl(h, LAYOUT, null, ref b, out r);
            if (e == 5) {   // the documentation asks for read access; access 0 is enough on current Windows
                using (SafeFileHandle h2 = Open(path, 1)) { if (!h2.IsInvalid) e = Ioctl(h2, LAYOUT, null, ref b, out r); }
            }
            if (e != 0 || r < Header) d.Error += "layout:" + e + ";";
            else {
                int style = BitConverter.ToInt32(b, 0), count = BitConverter.ToInt32(b, 4);
                if (style == 0) { d.Style = "MBR"; d.DiskId = BitConverter.ToUInt32(b, 8).ToString("X8"); }
                else if (style == 1) { d.Style = "GPT"; d.DiskId = ReadGuid(b, 8).ToString("B").ToUpperInvariant(); }
                else d.Style = "RAW";
                int fit = Math.Min(count, (r - Header) / Entry);
                List<PartInfo> parts = new List<PartInfo>();
                for (int i = 0; i < fit; i++) {
                    PartInfo p = ParseEntry(b, Header + i * Entry);
                    if (p.Style == "MBR") {
                        // The first 4 entries are the MBR table itself; later ones come from extended boot records.
                        if (i < 4 && p.MbrType != 0) d.PrimarySlotsUsed++;
                        if (p.MbrType == 0x05 || p.MbrType == 0x0F || p.MbrType == 0x85) d.HasExtended = true;
                    }
                    if (p.Number == 0 || p.Length == 0) continue;   // unused MBR slot or an extended container
                    parts.Add(p);
                }
                d.Partitions = parts.ToArray();
            }

            b = new byte[256];
            e = Ioctl(h, GEOMETRY, null, ref b, out r);
            if (e == 0 && r >= 32) d.Size = BitConverter.ToInt64(b, 24); else d.Error += "geometry:" + e + ";";

            b = new byte[1024];
            e = Ioctl(h, PROPERTY, Query(0), ref b, out r);   // StorageDeviceProperty
            if (e == 0 && r >= 8 && BitConverter.ToInt32(b, 4) > b.Length) { b = new byte[BitConverter.ToInt32(b, 4)]; e = Ioctl(h, PROPERTY, Query(0), ref b, out r); }
            if (e == 0 && r >= 32) {
                int bus = BitConverter.ToInt32(b, 28);
                d.BusType = (bus >= 0 && bus < Buses.Length) ? Buses[bus] : "Unknown";
                string vendor = Ascii(b, BitConverter.ToInt32(b, 12), r), product = Ascii(b, BitConverter.ToInt32(b, 16), r);
                d.Product = (vendor.Length > 0 && !product.StartsWith(vendor)) ? (vendor + " " + product) : product;
            }

            b = new byte[12];
            e = Ioctl(h, PROPERTY, Query(7), ref b, out r);   // StorageDeviceSeekPenaltyProperty
            if (e == 0 && r >= 9) d.SeekPenalty = b[8] != 0 ? 1 : 0;

            b = new byte[16];
            e = Ioctl(h, ATTRIBUTES, null, ref b, out r);
            if (e == 0 && r >= 16) { long a = BitConverter.ToInt64(b, 8); d.Offline = (a & 1) != 0; d.ReadOnly = (a & 2) != 0; }

            b = new byte[0];
            if (Ioctl(h, WRITABLE, null, ref b, out r) == 19) d.ReadOnly = true;   // ERROR_WRITE_PROTECT
        }
        return d;
    }

    // Path: a Win32_Volume.DeviceID (\\?\Volume{...}\).
    public static VolInfo GetVolume(string path) {
        VolInfo v = new VolInfo();
        string s = (path ?? "").TrimEnd('\\');
        if (s.Length == 0) return v;
        using (SafeFileHandle h = Open(s, 0)) {
            if (h.IsInvalid) return v;
            int r; byte[] b;
            long partOffset = -1;

            b = new byte[12];
            if (Ioctl(h, DEVNUMBER, null, ref b, out r) == 0 && r >= 12) {
                v.DeviceType = BitConverter.ToInt32(b, 0); v.Disk = BitConverter.ToInt32(b, 4); v.Partition = BitConverter.ToInt32(b, 8);
            }
            b = new byte[Entry];
            if (Ioctl(h, PARTINFO, null, ref b, out r) == 0 && r >= Entry) partOffset = ParseEntry(b, 0).Offset;

            b = new byte[8 + 24];
            if (Ioctl(h, EXTENTS, null, ref b, out r) == 0 && r >= 32) {
                int count = BitConverter.ToInt32(b, 0);
                int disk = BitConverter.ToInt32(b, 8);
                long offset = BitConverter.ToInt64(b, 16);
                v.Consistent = count == 1 && v.Disk >= 0 && disk == v.Disk && partOffset >= 0 && partOffset == offset;
            }
        }
        return v;
    }
}
}
'@

function Initialize-DiskQuery {
    if (-not ('InstallWindowsTool.DiskQuery' -as [type])) {
        Add-Type -TypeDefinition $Script:DiskInfoSource -Language CSharp -ErrorAction Stop
    }
}

function ConvertTo-DriveTypeName([int]$Type) {
    switch ($Type) { 2 { return 'Removable' } 3 { return 'Fixed' } 4 { return 'Network' } 5 { return 'CD-ROM' } 6 { return 'RAM' } }
    return 'Unknown'
}

# Disks, partitions and volumes, shaped like Get-Disk / Get-Partition / Get-Volume objects.
# Kept until Reset-DiskCache, so one analysis works on one consistent picture.
function Get-DiskpartSnapshot {
    if ($Script:DiskCache) { return $Script:DiskCache }
    Initialize-DiskQuery

    $volumes = New-Object System.Collections.Generic.List[object]
    foreach ($cv in @(Get-CimInstance -ClassName Win32_Volume -ErrorAction Stop)) {
        $type = ConvertTo-DriveTypeName ([int]$cv.DriveType)
        $diskNumber = -1; $partNumber = -1
        if ($type -eq 'Fixed' -or $type -eq 'Removable') {
            $q = [InstallWindowsTool.DiskQuery]::GetVolume([string]$cv.DeviceID)
            if ($q.DeviceType -eq 7 -and $q.Consistent) { $diskNumber = $q.Disk; $partNumber = $q.Partition }
        }
        $letter = ''
        if ([string]$cv.DriveLetter -match '^([A-Za-z]):$') { $letter = $Matches[1].ToUpperInvariant() }
        $volumes.Add([pscustomobject]@{
            DriveLetter     = $letter
            DriveType       = $type
            FileSystem      = [string]$cv.FileSystem
            FileSystemLabel = [string]$cv.Label
            Size            = [int64]$cv.Capacity
            SizeRemaining   = [int64]$cv.FreeSpace
            DiskNumber      = $diskNumber
            PartitionNumber = $partNumber
            IsBootVolume    = [bool]$cv.BootVolume
            IsSystemVolume  = [bool]$cv.SystemVolume
        })
    }

    $numbers = @()
    try { $numbers = @(Get-CimInstance -ClassName Win32_DiskDrive -ErrorAction Stop | ForEach-Object { [int]$_.Index }) } catch { }
    if ($numbers.Count -eq 0) { $numbers = 0..31 }
    $disks = New-Object System.Collections.Generic.List[object]
    $partitions = New-Object System.Collections.Generic.List[object]
    foreach ($n in ($numbers | Sort-Object -Unique)) {
        $d = [InstallWindowsTool.DiskQuery]::GetDisk($n)
        if ($d.Error -like 'open:*' -or -not $d.Style) { continue }
        $media = ''
        if ($d.SeekPenalty -eq 0) { $media = 'SSD' } elseif ($d.SeekPenalty -eq 1) { $media = 'HDD' }
        $disk = [pscustomobject]@{
            Number            = $n
            FriendlyName      = $(if ($d.Product) { $d.Product } else { "Disk $n" })
            PartitionStyle    = $d.Style
            BusType           = $d.BusType
            IsOffline         = $d.Offline
            IsReadOnly        = $d.ReadOnly
            Size              = $d.Size
            UniqueId          = $d.DiskId
            MediaHint         = $media
            LargestFreeExtent = [int64]0
            HasExtended       = $d.HasExtended
            PrimarySlotsUsed  = $d.PrimarySlotsUsed
        }
        $own = @()
        foreach ($p in $d.Partitions) {
            $vol = $null
            foreach ($v in $volumes) { if ($v.DiskNumber -eq $n -and $v.PartitionNumber -eq $p.Number) { $vol = $v; break } }
            $gptType = $null; $mbrType = $null
            if ($p.Style -eq 'GPT') { $gptType = $p.GptType.ToString('B') } else { $mbrType = $p.MbrType }
            $part = [pscustomobject]@{
                DiskNumber      = $n
                PartitionNumber = $p.Number
                Offset          = $p.Offset
                Size            = $p.Length
                GptType         = $gptType
                MbrType         = $mbrType
                IsActive        = $p.Active
                DriveLetter     = $(if ($vol) { $vol.DriveLetter } else { '' })
                IsBoot          = [bool]($vol -and $vol.IsBootVolume)
                IsSystem        = ($gptType -eq $Script:GptEsp) -or [bool]($vol -and $vol.IsSystemVolume)
            }
            $own += $part
            $partitions.Add($part)
        }
        foreach ($ext in @(Get-FreeExtents $disk $own)) {
            if ($ext.Size -gt $disk.LargestFreeExtent) { $disk.LargestFreeExtent = [int64]$ext.Size }
        }
        $disks.Add($disk)
    }
    $Script:DiskCache = [pscustomobject]@{ Disks = $disks.ToArray(); Partitions = $partitions.ToArray(); Volumes = $volumes.ToArray() }
    return $Script:DiskCache
}

# The only commands the tool sends to diskpart. In a dry run only the read-only ones run.
$Script:DiskpartReadOnly = '^(select (disk|partition) [0-9]+|select volume [A-Za-z]|detail (disk|partition)|shrink querymax)$'
$Script:DiskpartChanges  = '^(shrink desired=[0-9]+ minimum=[0-9]+|extend size=[0-9]+|create partition primary offset=[0-9]+ size=[0-9]+|format fs=ntfs label="[A-Za-z0-9 _-]{1,32}" quick( override)?|assign|delete partition( override)?)$'

function Get-OemEncoding {
    try {
        $cp = [int](Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Nls\CodePage' -ErrorAction Stop).OEMCP
        return [Text.Encoding]::GetEncoding($cp)
    } catch { return [Text.Encoding]::GetEncoding(437) }
}

# Runs diskpart /s with these commands. Returns ExitCode (0 = every command worked; otherwise an
# HRESULT - diskpart stops at the first failing command) and the text it printed.
function Invoke-Diskpart([string[]]$Commands) {
    $changes = $false
    foreach ($c in $Commands) {
        if ($c -cmatch $Script:DiskpartReadOnly) { continue }
        if ($c -cnotmatch $Script:DiskpartChanges) { throw "Internal error: refusing to send '$c' to diskpart." }
        if ($DryRun) { throw "Internal error: diskpart was asked to run '$c' in a dry run." }
        $changes = $true
    }
    if ($changes) { Write-Host ('   > diskpart: ' + ($Commands -join ' / ')) -ForegroundColor DarkGray }
    # Plain ASCII: diskpart does not understand a UTF-16 script.
    $file = Join-Path ([IO.Path]::GetTempPath()) ('InstallWindows-diskpart-' + [guid]::NewGuid().ToString('N') + '.txt')
    [IO.File]::WriteAllText($file, (($Commands + 'exit') -join "`r`n") + "`r`n", [Text.Encoding]::ASCII)
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = Get-SystemTool 'diskpart.exe'
        $psi.Arguments = '/s "' + $file + '"'
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.StandardOutputEncoding = Get-OemEncoding
        $proc = [System.Diagnostics.Process]::Start($psi)
        $reader = $proc.StandardOutput.ReadToEndAsync()
        if ($changes) {
            $proc.WaitForExit()   # a shrink that has to move files can take long: never cut it off
        } elseif (-not $proc.WaitForExit(600000)) {
            try { $proc.Kill() } catch { }
            throw 'diskpart did not answer within 10 minutes.'
        }
        $proc.WaitForExit()
        return [pscustomobject]@{ ExitCode = [int]$proc.ExitCode; Output = [string]$reader.Result }
    } finally {
        try { [IO.File]::Delete($file) } catch { }
    }
}

function Get-DiskpartErrorText($Result) {
    $lines = @(([string]$Result.Output) -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $code = '{0:X8}' -f [int]$Result.ExitCode
    $text = ('diskpart failed (0x{0}): {1}' -f $code, ((@($lines | Select-Object -Last 3)) -join ' '))
    if ($code -eq '80042574' -or $code -eq '80042573') { $text += " - Windows can't shrink that far right now; try a smaller size." }
    return $text
}

# MiB figure of "shrink querymax" ("...:   48 GB (49152 MB)"). diskpart prints it as plain digits,
# rounded down, in every language. $null when the answer is not there exactly once.
function ConvertFrom-DiskpartQueryMax([string]$Output) {
    $found = @(($Output -split "`r?`n") | ForEach-Object {
        $m = [regex]::Match($_, '\(\s*([0-9]+)\s*[^\s0-9()]+\s*\)\s*$')
        if ($m.Success) { [int64]$m.Groups[1].Value }
    })
    if ($found.Count -ne 1) { return $null }
    return $found[0]
}

# "Offset in Bytes" of "detail partition": the last "<label>: <digits>" line of the output.
function ConvertFrom-DiskpartOffset([string]$Output) {
    $found = @(($Output -split "`r?`n") | ForEach-Object {
        $m = [regex]::Match($_, '^[^:]+:\s*([0-9]+)\s*$')
        if ($m.Success) { $m.Groups[1].Value }
    })
    if ($found.Count -eq 0) { return $null }
    return [int64]$found[-1]
}

# Most bytes the volume can give. diskpart's estimate can be slightly optimistic (KB 976436),
# so 1 GB of it is kept back.
function Get-DiskpartShrinkMax([string]$Letter) {
    $r = Invoke-Diskpart @("select volume $Letter", 'shrink querymax')
    if ($r.ExitCode -ne 0) { throw (Get-DiskpartErrorText $r) }
    $mb = ConvertFrom-DiskpartQueryMax $r.Output
    if ($null -eq $mb) { throw 'Could not read the answer of diskpart (shrink querymax).' }
    return [int64][math]::Max([int64]0, ([int64]$mb - 1024) * 1MB)
}

# Makes sure diskpart's "disk N" is the disk that was analyzed.
function Assert-DiskpartDisk([int]$Number, [string]$DiskId) {
    $r = Invoke-Diskpart @("select disk $Number", 'detail disk')
    if ($r.ExitCode -ne 0) { throw (Get-DiskpartErrorText $r) }
    if (-not $DiskId -or $r.Output -notmatch ('(?im)^[^:\r\n]*:\s*' + [regex]::Escape($DiskId) + '\s*$')) {
        throw "diskpart's disk $Number is not the disk that was analyzed. Nothing was changed - please run the tool again."
    }
}

function Test-DiskpartPartitionAt([int]$DiskNumber, [int]$PartitionNumber, [int64]$Offset) {
    $r = Invoke-Diskpart @("select disk $DiskNumber", "select partition $PartitionNumber", 'detail partition')
    return ($r.ExitCode -eq 0 -and (ConvertFrom-DiskpartOffset $r.Output) -eq $Offset)
}

function New-DualBootVolumeWithDiskpart($Disk, [int64]$Offset, [int64]$Size) {
    if ($Offset % 1MB) { throw 'Internal error: the new partition must start on a 1 MB boundary.' }
    Assert-DiskpartDisk $Disk.Number $Disk.UniqueId
    $offsetKB = [int64]($Offset / 1KB)
    $sizeMB = [int64][math]::Floor([double]$Size / 1MB)
    $r = Invoke-Diskpart @("select disk $($Disk.Number)", "create partition primary offset=$offsetKB size=$sizeMB",
        ('format fs=ntfs label="{0}" quick' -f $Script:Settings.PartitionLabel), 'assign')
    Reset-DiskCache
    if ($r.ExitCode -ne 0) { throw (Get-DiskpartErrorText $r) }
    $part = @(Get-ToolPartitions $Disk.Number | Where-Object { [int64]$_.Offset -ge $Offset -and [int64]$_.Offset -le ($Offset + 1MB) }) |
        Select-Object -First 1
    if ($null -eq $part) { throw 'diskpart reported success, but the new partition was not found.' }
    return $part
}

# Deletes exactly this partition: right before each attempt diskpart must show it at the same offset.
function Remove-PartitionWithDiskpart($Partition) {
    $d = [int]$Partition.DiskNumber; $n = [int]$Partition.PartitionNumber
    $r = $null
    foreach ($command in @('delete partition', 'delete partition override')) {
        if (-not (Test-DiskpartPartitionAt $d $n ([int64]$Partition.Offset))) {
            throw "Partition $n of disk $d is not where it was expected; it was not deleted."
        }
        $r = Invoke-Diskpart @("select disk $d", "select partition $n", $command)
        Reset-DiskCache
        if ($r.ExitCode -eq 0) { return }
    }
    throw (Get-DiskpartErrorText $r)
}

# ---------------------------------------------------------------------------------------------
#  Disk analysis
# ---------------------------------------------------------------------------------------------
function Get-PartitionLetter($Partition) {
    if ($null -eq $Partition) { return $null }
    $c = $Partition.DriveLetter
    if ($null -eq $c) { return $null }
    $s = ([string]$c).Trim([char]0, ' ')
    if ($s -match '^[A-Za-z]$') { return $s.ToUpperInvariant() }
    return $null
}

function Test-DataPartition($Disk, $Partition) {
    $style = [string]$Disk.PartitionStyle
    if ($style -eq 'GPT') { return ([string]$Partition.GptType).ToLowerInvariant() -eq $Script:GptBasicData }
    if ($style -eq 'MBR') { return ([int]$Partition.MbrType -eq 7) }   # 0x07 = NTFS / IFS
    return $false
}

# A UEFI PC starts Windows from GPT disks, a BIOS PC from MBR disks. Windows Setup refuses the
# other combination and Microsoft does not support it, so this tool refuses it too.
function Get-PartitionStyleProblem([string]$Style) {
    if ($Style -eq 'MBR' -and $Script:FirmwareType -eq 'UEFI') { return 'MBR disk - this PC starts in UEFI mode, which needs a GPT disk for Windows' }
    if ($Style -eq 'GPT' -and $Script:FirmwareType -eq 'Legacy') { return 'GPT disk - this PC starts in BIOS mode, which needs an MBR disk for Windows' }
    return $null
}

function Write-PartitionStyleHelp([string]$Style) {
    if ($Style -eq 'MBR') {
        Write-Info 'Choose a partition on a GPT disk instead. To use this disk, copy its files elsewhere, convert it to'
        Write-Info 'GPT (Disk Management: delete its volumes, then right-click the disk > Convert to GPT Disk - this erases'
        Write-Info 'it) and copy the files back. MBR2GPT can only convert a disk that already starts Windows.'
    } else {
        Write-Info 'Choose a partition on an MBR disk instead. GPT disks need the PC to start in UEFI mode, and switching'
        Write-Info 'the firmware alone makes this Windows unbootable: its disk must be converted first (mbr2gpt, back up first).'
    }
}

# Returns $null when the disk is fine, otherwise a short reason why it can't be used.
function Get-DiskProblem($Disk, $Partitions) {
    $bus = [string]$Disk.BusType
    if ($Script:UnbootableBusTypes -contains $bus) { return "$bus disk - Windows can't boot from it" }
    if ($Disk.IsOffline) { return 'Disk is offline' }
    if ($Disk.IsReadOnly) { return 'Disk is read-only' }
    $style = [string]$Disk.PartitionStyle
    if ($style -ne 'GPT' -and $style -ne 'MBR') { return "Disk is not initialized ($style)" }
    $styleProblem = Get-PartitionStyleProblem $style
    if ($styleProblem) { return $styleProblem }
    # The diskpart way does not list the extended container itself; it reports it on the disk.
    if ($style -eq 'MBR' -and $Disk.PSObject.Properties['HasExtended'] -and $Disk.HasExtended) {
        return 'MBR disk with an extended partition - use Disk Management'
    }
    foreach ($p in @($Partitions)) {
        if ($style -eq 'GPT' -and ($Script:GptDynamic -contains ([string]$p.GptType).ToLowerInvariant())) {
            return 'Dynamic disk - not supported'
        }
        if ($style -eq 'MBR') {
            $t = [int]$p.MbrType
            if ($t -eq 0x42) { return 'Dynamic disk - not supported' }
            if ($t -eq 0x05 -or $t -eq 0x0F) { return 'MBR disk with an extended partition - use Disk Management' }
        }
    }
    $used = @($Partitions).Count
    if ($Disk.PSObject.Properties['PrimarySlotsUsed']) { $used = [int]$Disk.PrimarySlotsUsed }
    if ($style -eq 'MBR' -and $used -ge 4) { return 'MBR disk already has 4 partitions (the maximum)' }
    return $null
}

function Get-DiskMedia($Disk) {
    $bus = [string]$Disk.BusType
    $media = ''
    if ($Disk.PSObject.Properties['MediaHint']) { $media = [string]$Disk.MediaHint }
    elseif (@($Script:PhysicalDisks).Count -eq 0) {
        try { $Script:PhysicalDisks = @(Get-PhysicalDisk -ErrorAction Stop) } catch { }
    }
    if (-not $media) {
        $pd = $Script:PhysicalDisks | Where-Object { [string]$_.DeviceId -eq [string]$Disk.Number } | Select-Object -First 1
        if ($pd) { $media = [string]$pd.MediaType }
    }
    if ($bus -eq 'NVMe' -or $media -eq 'SCM') { return [pscustomobject]@{ Label = 'NVMe SSD'; Speed = 3 } }
    if ($media -eq 'SSD') { return [pscustomobject]@{ Label = 'SSD'; Speed = 2 } }
    if ($media -eq 'HDD') { return [pscustomobject]@{ Label = 'HDD'; Speed = 0 } }
    return [pscustomobject]@{ Label = 'Unknown'; Speed = 1 }
}

# BitLocker state without needing the BitLocker PowerShell module (not present on every edition).
function Get-BitLockerState([string]$Letter) {
    try {
        $ev = Get-CimInstance -Namespace 'root/cimv2/security/microsoftvolumeencryption' -ClassName 'Win32_EncryptableVolume' `
            -Filter ("DriveLetter='{0}:'" -f $Letter) -ErrorAction Stop
    } catch { return $null }
    if ($null -eq $ev) { return $null }
    $lock = 0; $conversion = 0
    try { $lock = [int](Invoke-CimMethod -InputObject $ev -MethodName 'GetLockStatus' -ErrorAction Stop).LockStatus } catch { }
    try { $conversion = [int](Invoke-CimMethod -InputObject $ev -MethodName 'GetConversionStatus' -ErrorAction Stop).ConversionStatus } catch { }
    return [pscustomobject]@{
        ProtectionOn = ([int]$ev.ProtectionStatus -eq 1)
        Locked       = ($lock -eq 1)
        Encrypted    = ($conversion -ne 0)
        Converting   = ($conversion -ge 2)   # 2..5 = encryption/decryption in progress or paused
    }
}

# Friendlier text for Storage errors ("StorageWMI <code>").
function Get-StorageErrorText($ErrorRecord) {
    $msg = $ErrorRecord.Exception.Message
    $code = 0
    if ([string]$ErrorRecord.FullyQualifiedErrorId -match 'StorageWMI (\d+)') { $code = [int]$Matches[1] }
    switch ($code) {
        4097  { return "$msg - Windows can't shrink that far right now; try a smaller size." }
        42008 { return "$msg - the volume has file system errors: run 'chkdsk <drive>: /f', restart, and try again." }
        42009 { return "$msg - Windows does not recognise the file system on it (locked BitLocker?)." }
        40003 { return "$msg - the disk information was out of date; run the tool again." }
        default { return $msg }
    }
}

# Get-PartitionSupportedSize runs a defrag analysis: it can take minutes and has been seen to
# hang, so it runs as a job with a time limit and its answer is sanity-checked.
# Returns the smallest size (bytes) Windows can shrink the partition to.
function Get-ShrinkMinimum([int]$DiskNumber, [int]$PartitionNumber, [int64]$CurrentSize, [int]$TimeoutSeconds = 300) {
    if ($Script:Backend -ne 'Storage') {
        $part = Get-ToolPartition $DiskNumber $PartitionNumber
        $letter = Get-PartitionLetter $part
        if (-not $letter) { throw 'Only partitions with a drive letter can be analyzed.' }
        $min = $CurrentSize - (Get-DiskpartShrinkMax $letter)
        if ($min -le 0 -or $min -gt $CurrentSize) { throw 'diskpart returned an invalid shrink size for this volume.' }
        return $min
    }
    $job = Get-PartitionSupportedSize -DiskNumber $DiskNumber -PartitionNumber $PartitionNumber -AsJob -ErrorAction Stop
    try {
        if (-not (Wait-Job -Job $job -Timeout $TimeoutSeconds)) {
            throw ('Windows did not finish analyzing the volume within {0} minutes.' -f [int]($TimeoutSeconds / 60))
        }
        $sup = Receive-Job -Job $job -ErrorAction Stop | Select-Object -First 1
    } finally {
        Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
    }
    if ($null -eq $sup -or $null -eq $sup.SizeMin) { throw 'Windows returned no shrink information for this volume.' }
    $min = [int64]$sup.SizeMin
    if ($min -le 0 -or $min -gt $CurrentSize) { throw 'Windows returned an invalid minimum size for this volume.' }
    return $min
}

function Get-SystemDiskNumber {
    $p = Get-ToolPartitionByLetter $Script:SystemLetter
    if ($p) { return [int]$p.DiskNumber }
    return -1
}

function Get-KeepFreeBytes([int64]$VolumeSize, [bool]$IsWindows) {
    $s = $Script:Settings
    $fixed = if ($IsWindows) { [int64]$s.KeepFreeGBWindows * 1GB } else { [int64]$s.KeepFreeGBOther * 1GB }
    $share = [int64][math]::Min([double]$VolumeSize * $s.KeepFreePercent / 100, [double]$s.KeepFreeShareMaxGB * 1GB)
    return [int64][math]::Max($fixed, $share)
}

# Unallocated areas of a disk, aligned to 1 MiB.
function Get-FreeExtents($Disk, $Partitions) {
    $MiB = [int64]1MB
    $raw = New-Object System.Collections.Generic.List[object]
    $cursor = $MiB
    foreach ($p in (@($Partitions) | Sort-Object { [int64]$_.Offset })) {
        $offset = [int64]$p.Offset
        if ($offset -gt $cursor) { $raw.Add(@($cursor, $offset)) }
        $end = $offset + [int64]$p.Size
        if ($end -gt $cursor) { $cursor = $end }
    }
    $diskEnd = [int64]$Disk.Size - $MiB                      # stay clear of the backup GPT
    if ([string]$Disk.PartitionStyle -eq 'MBR') { $diskEnd = [math]::Min($diskEnd, [int64]2TB) }
    if ($diskEnd -gt $cursor) { $raw.Add(@($cursor, $diskEnd)) }

    $result = @()
    foreach ($r in $raw) {
        $start = [int64]([math]::Ceiling([double]$r[0] / $MiB)) * $MiB
        $stop  = [int64]([math]::Floor([double]$r[1] / $MiB)) * $MiB
        if ($stop -gt $start) { $result += [pscustomobject]@{ Offset = $start; Size = ($stop - $start) } }
    }
    return $result
}

function New-Candidate {
    param($Disk, $Media, [string]$Kind)
    return [pscustomobject]@{
        Kind            = $Kind            # 'Shrink' or 'Unallocated'
        DiskNumber      = [int]$Disk.Number
        DiskName        = [string]$Disk.FriendlyName
        PartitionStyle  = [string]$Disk.PartitionStyle
        Media           = $Media.Label
        Speed           = [int]$Media.Speed
        PartitionNumber = 0
        Letter          = ''
        Label           = ''
        FileSystem      = ''
        Size            = [int64]0
        Free            = [int64]0
        Offset          = [int64]0
        IsWindows       = $false           # the Windows running right now
        IsOtherWindows  = $false           # holds another (not running) Windows installation
        Hibernated      = $false           # ...which is hibernated / fast-started
        MaxBytes        = [int64]0         # most the new partition can get from this candidate
        Eligible        = $false
        Reason          = ''
        LimitedByFiles  = $false
        Blocker         = ''               # the unmovable file that limits the shrink, when known
        IsDualBoot      = $false
        DiskId          = [string]$Disk.UniqueId
    }
}

function Test-HasWindows([string]$Letter) {
    return [IO.File]::Exists("${Letter}:\Windows\System32\config\SYSTEM")
}

# A Windows that was shut down with Fast Startup (or hibernated) still has its volumes "open":
# changing them now can corrupt files when it resumes. hiberfil.sys then starts with "hibr".
function Test-HibernatedWindows([string]$Letter) {
    $file = "${Letter}:\hiberfil.sys"
    if (-not [IO.File]::Exists($file)) { return $false }
    try {
        $stream = [IO.File]::Open($file, 'Open', 'Read', 'ReadWrite')
        try {
            $bytes = New-Object byte[] 4
            if ($stream.Read($bytes, 0, 4) -lt 4) { return $false }
            return ([Text.Encoding]::ASCII.GetString($bytes) -ieq 'hibr')
        } finally { $stream.Dispose() }
    } catch {
        return $false
    }
}

# Drive letters of other Windows installations that are hibernated (Fast Startup).
function Get-HibernatedWindowsLetters {
    $letters = @()
    foreach ($vol in @(Get-ToolVolumes)) {
        $l = Get-PartitionLetter $vol
        if (-not $l -or $l -eq $Script:SystemLetter -or [string]$vol.DriveType -ne 'Fixed') { continue }
        if ((Test-HasWindows $l) -and (Test-HibernatedWindows $l)) { $letters += $l }
    }
    return $letters
}

# A hibernated Windows keeps its view of every drive it had open; if partitions or their contents
# change before it resumes, it can corrupt them. Warns once per run; $false = the user stopped.
function Confirm-NoHibernatedWindows([string[]]$Letters) {
    $list = @($Letters | Where-Object { $_ })
    if ($Script:HibernationAcknowledged -or $list.Count -eq 0) { return $true }
    Write-Caution ('The Windows on {0} is hibernated (Fast Startup or hibernation).' -f (($list | ForEach-Object { "${_}:" }) -join ', '))
    Write-Info 'If it resumes after drives have changed, files on drives it uses can get corrupted.'
    Write-Info 'Safest: start that Windows, hold Shift while clicking Shut down, then run this tool again.'
    if (-not (Read-YesNo 'Continue anyway?' $false)) { return $false }
    $Script:HibernationAcknowledged = $true
    return $true
}

function Get-SetupCandidates {
    $s = $Script:Settings
    $minBytes = [int64]$s.MinSizeGB * 1GB
    $list = New-Object System.Collections.Generic.List[object]

    Update-ToolDiskInfo
    $disks = @(Get-ToolDisks)
    $Script:PhysicalDisks = @()
    if ($Script:Backend -eq 'Storage') { try { $Script:PhysicalDisks = @(Get-PhysicalDisk -ErrorAction Stop) } catch { } }

    foreach ($disk in $disks) {
        $parts = @(Get-ToolPartitions $disk.Number)
        $diskProblem = Get-DiskProblem $disk $parts
        $media = Get-DiskMedia $disk

        foreach ($p in $parts) {
            $letter = Get-PartitionLetter $p
            if (-not $letter) { continue }
            $vol = Get-ToolVolume $letter
            if ($null -eq $vol -or [string]$vol.DriveType -ne 'Fixed') { continue }

            $c = New-Candidate -Disk $disk -Media $media -Kind 'Shrink'
            $c.PartitionNumber = [int]$p.PartitionNumber
            $c.Letter     = $letter
            $c.Label      = [string]$vol.FileSystemLabel
            $c.FileSystem = [string]$vol.FileSystem
            $c.Size       = [int64]$p.Size
            $c.Free       = [int64]$vol.SizeRemaining
            $c.Offset     = [int64]$p.Offset
            $c.IsWindows  = ([bool]$p.IsBoot) -or ($letter -eq $Script:SystemLetter)
            $c.IsOtherWindows = (-not $c.IsWindows) -and (Test-HasWindows $letter)
            $c.Hibernated = $c.IsOtherWindows -and (Test-HibernatedWindows $letter)
            $c.IsDualBoot = ($c.Label -eq $s.PartitionLabel)
            $keepFree     = Get-KeepFreeBytes $c.Size ($c.IsWindows -or $c.IsOtherWindows)
            $usableFree   = $c.Free - $keepFree
            # A locked BitLocker volume shows no file system and no free space, so check it first.
            $bl = $null
            if ($c.FileSystem -ne 'NTFS' -or $c.Free -eq 0) { $bl = Get-BitLockerState $letter }

            if ($diskProblem) { $c.Reason = $diskProblem }
            elseif ($bl -and $bl.Locked) { $c.Reason = 'BitLocker-locked - unlock it first' }
            elseif ($c.IsDualBoot) { $c.Reason = 'Already a "Dual Boot" partition - install onto it with option 2' }
            elseif ($c.FileSystem -ne 'NTFS') {
                $fs = if ($c.FileSystem) { $c.FileSystem } else { 'unknown file system' }
                $c.Reason = "Only NTFS volumes can be shrunk ($fs)"
            }
            elseif (-not (Test-DataPartition $disk $p)) { $c.Reason = 'Not a regular data partition' }
            elseif ($c.Hibernated) {
                $c.Reason = 'Holds another Windows that is hibernated (Fast Startup) - start it and use Shift + Shut down first'
            }
            elseif ($usableFree -lt $minBytes) {
                $c.Reason = ('Not enough free space ({0} free, {1} GB must stay free)' -f (Format-Size $c.Free), (ConvertTo-WholeGB $keepFree))
            }
            else {
                $bl = Get-BitLockerState $letter
                if ($bl -and $bl.Locked) { $c.Reason = 'BitLocker-locked - unlock it first' }
                elseif ($bl -and $bl.Converting) { $c.Reason = 'BitLocker is encrypting/decrypting - wait until it finishes' }
                else {
                    Write-Progress -Activity 'Analyzing drives' -Status ("Checking how far {0}: can shrink (can take a minute)..." -f $letter)
                    try {
                        $since = (Get-Date).AddSeconds(-2)
                        $sizeMin = Get-ShrinkMinimum $disk.Number $p.PartitionNumber ([int64]$p.Size)
                        $bySupport = [int64]$p.Size - $sizeMin
                        $max = [int64][math]::Min($bySupport, $usableFree)
                        $c.MaxBytes = (ConvertTo-WholeGB $max) * 1GB
                        $c.LimitedByFiles = ($bySupport -lt $usableFree)
                        if ($c.LimitedByFiles) { $c.Blocker = [string](Get-ShrinkBlocker $letter $since) }
                        if ($c.MaxBytes -ge $minBytes) { $c.Eligible = $true }
                        elseif ($c.LimitedByFiles) {
                            $what = 'unmovable files (page file, hibernation, restore points)'
                            if ($c.Blocker) { $what = (Get-BlockerAdvice $c.Blocker $letter)[0] }
                            $c.Reason = ('Can only shrink by {0} - blocked by {1}' -f (Format-Size $c.MaxBytes), $what)
                        }
                        else { $c.Reason = ('Can only give {0}' -f (Format-Size $c.MaxBytes)) }
                    } catch {
                        $c.Reason = "Windows can't analyze it: $(Get-StorageErrorText $_)"
                    }
                }
            }
            $list.Add($c)
        }

        # Unallocated space that is already there (for example from an earlier shrink).
        if (-not $diskProblem -and [int64]$disk.LargestFreeExtent -ge $minBytes) {
            foreach ($ext in (Get-FreeExtents $disk $parts)) {
                if ($ext.Size -lt $minBytes) { continue }
                $c = New-Candidate -Disk $disk -Media $media -Kind 'Unallocated'
                $c.Letter   = '-'
                $c.Label    = '(unallocated space)'
                $c.Size     = $ext.Size
                $c.Free     = $ext.Size
                $c.Offset   = $ext.Offset
                $c.MaxBytes = (ConvertTo-WholeGB $ext.Size) * 1GB
                $c.Eligible = ($c.MaxBytes -ge $minBytes)
                $list.Add($c)
            }
        }
    }
    Write-Progress -Activity 'Analyzing drives' -Completed
    return $list.ToArray()
}

# 2 = room for the recommended 200-300 GB, 1 = at least the 70 GB minimum, 0 = not enough.
# (More than 300 GB gains nothing: the new partition is never suggested larger than that.)
function Get-CapacityTier([int64]$Bytes) {
    $s = $Script:Settings
    $gb = ConvertTo-WholeGB $Bytes
    if ($gb -ge $s.RecommendedMinGB) { return 2 }
    if ($gb -ge $s.MinSizeGB) { return 1 }
    return 0
}

# Ranking: usable first, then solid state over HDD, then room for the recommended 200-300 GB,
# then NVMe over SATA, then space that needs no shrinking, then a data drive over a Windows drive.
function Get-RankedCandidates($Candidates) {
    $eligible = @($Candidates | Where-Object { $_.Eligible } | Sort-Object -Property @(
        @{ Expression = { if ($_.Speed -ge 2) { 2 } elseif ($_.Speed -eq 1) { 1 } else { 0 } }; Descending = $true },
        @{ Expression = { Get-CapacityTier $_.MaxBytes }; Descending = $true },
        @{ Expression = { $_.Speed }; Descending = $true },
        @{ Expression = { [int]($_.Kind -eq 'Unallocated') }; Descending = $true },
        @{ Expression = { [int](-not ($_.IsWindows -or $_.IsOtherWindows)) }; Descending = $true },
        @{ Expression = { $_.MaxBytes }; Descending = $true }
    ))
    $others = @($Candidates | Where-Object { -not $_.Eligible } | Sort-Object DiskNumber, Offset)
    return @($eligible + $others)
}

function Get-SuggestedSizeGB([int64]$MaxBytes) {
    $s = $Script:Settings
    $maxGB = ConvertTo-WholeGB $MaxBytes
    if ($maxGB -lt $s.MinSizeGB) { return 0 }
    return [int64][math]::Min($maxGB, $s.DefaultSizeGB)
}

function Get-RecommendationText($Candidate) {
    $s = $Script:Settings
    $gb = ConvertTo-WholeGB $Candidate.MaxBytes
    $parts = @($Candidate.Media)
    if ($gb -ge $s.RecommendedMaxGB) { $parts += ('room for the full {0}-{1} GB' -f $s.RecommendedMinGB, $s.RecommendedMaxGB) }
    elseif ($gb -ge $s.RecommendedMinGB) { $parts += ('room for {0} GB (within the recommended {1}-{2} GB)' -f $gb, $s.RecommendedMinGB, $s.RecommendedMaxGB) }
    else { $parts += ('only {0} GB - below the recommended {1} GB, above the {2} GB minimum' -f $gb, $s.RecommendedMinGB, $s.MinSizeGB) }
    if ($Candidate.Kind -eq 'Unallocated') { $parts += 'no shrinking needed' }
    elseif ($Candidate.IsWindows) { $parts += 'this is your current Windows drive' }
    elseif ($Candidate.IsOtherWindows) { $parts += 'holds another Windows installation' }
    else { $parts += 'leaves your Windows drive alone' }
    return ($parts -join ', ')
}

function Show-CandidateTable($Ranked) {
    $fmt = '  {0,-5} {1,-6} {2,-18} {3,-5} {4,-9} {5,10} {6,10} {7,11}'
    Write-Host ''
    Write-Host ($fmt -f '#', 'Drive', 'Label', 'Disk', 'Type', 'Size', 'Free', 'Can give') -ForegroundColor Gray
    Write-Host ('  ' + ('-' * 80)) -ForegroundColor DarkGray
    $n = 0
    $first = $true
    foreach ($c in $Ranked) {
        $drive = if ($c.Kind -eq 'Unallocated') { '-' } elseif ($c.IsWindows) { "$($c.Letter): *" } elseif ($c.IsOtherWindows) { "$($c.Letter): +" } else { "$($c.Letter):" }
        $label = $c.Label
        if ($c.Eligible) {
            $n++
            $line = $fmt -f ("[$n]"), $drive, (Limit-Text $label 18), $c.DiskNumber, $c.Media,
                (Format-Size $c.Size), (Format-Size $c.Free), (Format-Size $c.MaxBytes)
            if ($first) {
                Write-Host ($line + '  <== RECOMMENDED') -ForegroundColor Green
                Write-Host ('        ' + (Get-RecommendationText $c)) -ForegroundColor DarkGreen
                $first = $false
            } else {
                Write-Host $line
            }
        } else {
            $line = $fmt -f ' -', $drive, (Limit-Text $label 18), $c.DiskNumber, $c.Media,
                (Format-Size $c.Size), (Format-Size $c.Free), '-'
            Write-Host $line -ForegroundColor DarkGray
            Write-Host ('        ' + $c.Reason) -ForegroundColor DarkGray
        }
    }
    $legend = '  * = the Windows you are running now'
    if (@($Ranked | Where-Object { $_.IsOtherWindows }).Count -gt 0) { $legend += '    + = another Windows installation' }
    Write-Host $legend -ForegroundColor DarkGray
    Write-Host ''
}

# Number typed by the user, or 0 if it is not a whole number in 1..$Max.
function ConvertTo-Choice([string]$Answer, [int]$Max) {
    $n = 0
    if ([int]::TryParse($Answer, [ref]$n) -and $n -ge 1 -and $n -le $Max) { return $n }
    return 0
}

# The defrag engine logs which file stopped a shrink analysis (Application log, event 259). Its
# fields are not translated: [1] is the volume (\\?\Volume{...}), [2] the file.
function Get-ShrinkBlocker([string]$Letter, [datetime]$Since) {
    try {
        $id = ([string](Get-CimInstance -ClassName Win32_Volume -Filter ("DriveLetter='{0}:'" -f $Letter) -ErrorAction Stop).DeviceID).TrimEnd('\')
        if (-not $id) { return $null }
        $events = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'Microsoft-Windows-Defrag'; Id = 259; StartTime = $Since } -MaxEvents 20 -ErrorAction Stop)
        foreach ($e in $events) {   # newest first
            if ($e.Properties.Count -ge 3 -and ([string]$e.Properties[1].Value).TrimEnd('\') -ieq $id) { return [string]$e.Properties[2].Value }
        }
    } catch { }
    return $null
}

# What an unmovable file is, and the command (or step) that gets it out of the way.
function Get-BlockerAdvice([string]$Path, [string]$Letter) {
    $p = $Path.ToLowerInvariant()
    if ($p -like '*$usnjrnl*') { return @('the NTFS change journal ($UsnJrnl)', "fsutil usn deletejournal /n ${Letter}:   (Windows creates a new one when needed)") }
    if ($p -like '*\pagefile.sys*' -or $p -like '*\swapfile.sys*') { return @('the page file', "set the page file of ${Letter}: to ""No paging file"", restart") }
    if ($p -like '*\hiberfil.sys*') { return @('the hibernation file', 'powercfg /h off') }
    if ($p -like '*\system volume information*') { return @('restore points (System Volume Information)', "turn off System Protection for ${Letter}: (deletes its restore points)") }
    if ($p -like '\$*') { return @("NTFS metadata ($Path)", '') }
    return @($Path, '')
}

function Show-ShrinkTips($Candidates) {
    foreach ($c in @($Candidates | Where-Object { $_.LimitedByFiles -and $_.Blocker })) {
        $advice = Get-BlockerAdvice $c.Blocker $c.Letter
        if ($advice[1]) {
            Write-Info ("{0}: is held back by {1}. Fix:  {2}" -f $c.Letter, $advice[0], $advice[1])
            Write-Info '    then run this tool again.'
        }
    }
    Write-Info 'To free up space that Windows refuses to move, you can:'
    Write-Info '  - delete files or move them to another drive, then empty the Recycle Bin'
    Write-Info '  - turn off hibernation:  powercfg /h off'
    Write-Info '  - temporarily turn off System Protection (restore points) for that drive'
    Write-Info '  - set the page file to "No paging file" on that drive, restart, and run this tool again'
}

# ---------------------------------------------------------------------------------------------
#  Creating the "Dual Boot" partition
# ---------------------------------------------------------------------------------------------

# Pure arithmetic for a shrink: new size of the shrunk partition (1 MiB multiple, so its end
# stays aligned when its start is) and where the new partition goes.
function Get-ShrinkLayout([int64]$PartitionOffset, [int64]$PartitionSize, [int64]$RequestedBytes, [int64]$SizeMin) {
    $MiB = [int64]1MB
    $request = [int64]([math]::Floor([double]$RequestedBytes / $MiB)) * $MiB
    $newSize = [int64]([math]::Floor([double]($PartitionSize - $request) / $MiB)) * $MiB
    if ($newSize -lt $SizeMin) {
        throw ("Windows can't shrink this volume that far right now (it must stay at least {0})." -f (Format-Size $SizeMin))
    }
    $end = $PartitionOffset + $newSize
    $newOffset = [int64]([math]::Ceiling([double]$end / $MiB)) * $MiB
    return [pscustomobject]@{
        NewSize        = $newSize
        NewPartOffset  = $newOffset
        NewPartSize    = $request
        ShrinkBy       = $PartitionSize - $newSize
    }
}

# The usable gap that starts at $Start: up to the next partition or the end of the disk.
function Get-GapEnd($Disk, $Partitions, [int64]$Start) {
    $MiB = [int64]1MB
    $next = @($Partitions | Where-Object { [int64]$_.Offset -ge $Start } | Sort-Object { [int64]$_.Offset } | Select-Object -First 1)
    if ($next.Count -gt 0) { $end = [int64]$next[0].Offset }
    else {
        $end = [int64]$Disk.Size - $MiB
        if ([string]$Disk.PartitionStyle -eq 'MBR') { $end = [math]::Min($end, [int64]2TB) }
    }
    return [int64]([math]::Floor([double]$end / $MiB)) * $MiB
}

function Read-PartitionSize($Candidate) {
    $s = $Script:Settings
    $maxGB = ConvertTo-WholeGB $Candidate.MaxBytes
    $suggested = Get-SuggestedSizeGB $Candidate.MaxBytes
    Write-Info ("Recommended size: {0}-{1} GB.  Minimum: {2} GB (Windows + apps, no games).  Available here: {3} GB." -f
        $s.RecommendedMinGB, $s.RecommendedMaxGB, $s.MinSizeGB, $maxGB)
    while ($true) {
        $a = Read-Answer ("Size of the new ""{0}"" partition in GB [Enter = {1}, Q = back]" -f $s.PartitionLabel, $suggested)
        if ($a -eq '') { $gb = $suggested }
        elseif ($a -match '^[qQ]$') { return $null }
        elseif ($a -match '^[0-9]{1,7}$') { $gb = [int64]$a }
        else { Write-Caution 'Type a whole number of GB, for example 250.'; continue }
        if ($gb -lt $s.MinSizeGB) { Write-Caution ("At least {0} GB is needed for Windows to run smoothly." -f $s.MinSizeGB); continue }
        if ($gb -gt $maxGB) { Write-Caution ("This drive can give at most {0} GB." -f $maxGB); continue }
        if ($gb -lt $s.RecommendedMinGB) {
            Write-Caution ("{0} GB is enough for Windows and apps, but tight for games (recommended: {1}-{2} GB)." -f $gb, $s.RecommendedMinGB, $s.RecommendedMaxGB)
            if (-not (Read-YesNo 'Use this size anyway?' $true)) { continue }
        }
        return $gb
    }
}

function New-DualBootVolume($Disk, [int64]$Offset, [int64]$Size) {
    if ($Script:Backend -ne 'Storage') { return (New-DualBootVolumeWithDiskpart $Disk $Offset $Size) }
    $s = $Script:Settings
    $params = @{ DiskNumber = $Disk.Number; Offset = $Offset; Size = $Size; ErrorAction = 'Stop' }
    if ([string]$Disk.PartitionStyle -eq 'GPT') { $params.GptType = $Script:GptBasicData } else { $params.MbrType = 'IFS' }
    # Created without a drive letter and formatted before one is assigned, so Explorer never
    # pops up "You need to format the disk in drive X:".
    try { Update-Disk -Number $Disk.Number -ErrorAction Stop } catch { }
    $part = New-Partition @params
    if ([int64]$part.Offset -lt $Offset -or [int64]$part.Offset -gt ($Offset + 1MB)) {
        throw ('The new partition was created at an unexpected place (offset {0} instead of {1}).' -f $part.Offset, $Offset)
    }
    Write-Info 'Formatting it as NTFS...'
    for ($try = 1; $true; $try++) {
        try {
            Format-Volume -Partition $part -FileSystem NTFS -NewFileSystemLabel $s.PartitionLabel -Confirm:$false -ErrorAction Stop | Out-Null
            break
        } catch {
            if ($try -ge 3) { throw }
            Start-Sleep -Seconds 2
            $part = Get-Partition -DiskNumber $Disk.Number -PartitionNumber $part.PartitionNumber -ErrorAction Stop
        }
    }
    try { Add-PartitionAccessPath -DiskNumber $Disk.Number -PartitionNumber $part.PartitionNumber -AssignDriveLetter -ErrorAction Stop | Out-Null } catch {
        Write-Caution "Could not assign a drive letter automatically: $($_.Exception.Message)"
    }
    $part = Get-Partition -DiskNumber $Disk.Number -PartitionNumber $part.PartitionNumber -ErrorAction Stop
    return $part
}

# Undoes a half-finished New-DualBootVolume. Only removes a partition that did not exist before
# ($KnownOffsets), starts inside the gap that was being filled, and is still empty (RAW, or the
# fresh "Dual Boot" volume with almost nothing on it). Returns $true when no such partition is left.
function Remove-NewPartition([int]$DiskNumber, [int64[]]$KnownOffsets, [int64]$GapStart, [int64]$GapEnd) {
    Update-ToolDiskInfo $DiskNumber
    $new = @(Get-ToolPartitions $DiskNumber | Where-Object {
        $KnownOffsets -notcontains [int64]$_.Offset -and [int64]$_.Offset -ge $GapStart -and [int64]$_.Offset -lt $GapEnd })
    $ok = $true
    foreach ($part in $new) {
        $vol = $null
        try { $vol = Get-ToolVolumeOfPartition $part } catch { }
        $fs = if ($vol) { [string]$vol.FileSystem } else { '' }
        $empty = ($fs -eq '' -or $fs -eq 'RAW') -or
            ([string]$vol.FileSystemLabel -eq $Script:Settings.PartitionLabel -and ([int64]$vol.Size - [int64]$vol.SizeRemaining) -lt 1GB)
        if (-not $empty) { $ok = $false; continue }
        try { Remove-ToolPartition $part } catch { $ok = $false; continue }
        Update-ToolDiskInfo $DiskNumber
        $left = @(Get-ToolPartitions $DiskNumber | Where-Object { [int64]$_.Offset -eq [int64]$part.Offset })
        if ($left.Count -gt 0) { $ok = $false }
    }
    return $ok
}

# Said when the tool is stopped (Ctrl+C, window closed) in the middle of changing a disk.
function Write-StoppedWhileChanging($Candidate) {
    Write-Caution 'The tool was stopped while it was changing your partitions.'
    if ($Candidate.Kind -eq 'Unallocated') {
        Write-Caution 'Check Disk Management: delete an empty partition in that space if there is one, then run this tool again.'
    } else {
        Write-Caution ("If {0}: is now smaller, the freed space is unallocated: run this tool again to use it, or give it back in" -f $Candidate.Letter)
        Write-Caution ("Disk Management (delete an empty partition right after {0}: if there is one, then right-click {0}: > Extend Volume)." -f $Candidate.Letter)
    }
}
function Invoke-CreateDualBoot($Candidate, [int64]$SizeGB) {
    $s = $Script:Settings
    $bytes = $SizeGB * 1GB
    Update-ToolDiskInfo $Candidate.DiskNumber
    $disk = Get-ToolDisk $Candidate.DiskNumber
    # Disk numbers can change when drives are plugged in or out: make sure it is the same disk.
    if ($Candidate.DiskId -and [string]$disk.UniqueId -ne $Candidate.DiskId) {
        throw 'The disks changed since the analysis. Nothing was changed - please run the tool again.'
    }

    if ($Candidate.Kind -eq 'Unallocated') {
        $size = [int64]([math]::Floor([double][math]::Min($bytes, $Candidate.Size) / 1MB)) * 1MB
        $parts = @(Get-ToolPartitions $disk.Number)
        $stillFree = @(Get-FreeExtents $disk $parts | Where-Object {
            $_.Offset -le $Candidate.Offset -and ($_.Offset + $_.Size) -ge ($Candidate.Offset + $size) })
        if ($stillFree.Count -eq 0) { throw 'The unallocated space changed since the analysis. Nothing was changed - please run the tool again.' }
        if ($DryRun) {
            Write-DryRun ("would create a {0} NTFS partition ""{1}"" in the unallocated space of disk {2}" -f (Format-Size $size), $s.PartitionLabel, $disk.Number)
            return '?'
        }
        $known = @($parts | ForEach-Object { [int64]$_.Offset })
        $stage = 'create'
        try {
            $part = New-DualBootVolume $disk $Candidate.Offset $size
            $stage = 'done'
        } catch {
            $err = $_
            $removed = $false
            try { $removed = Remove-NewPartition $disk.Number $known $Candidate.Offset ($Candidate.Offset + $Candidate.Size) } catch { }
            if (-not $removed) { Write-Caution 'A half-created partition could not be removed automatically - delete it in Disk Management.' }
            $stage = 'handled'
            throw $err
        } finally {
            if ($stage -eq 'create') { Write-StoppedWhileChanging $Candidate }
        }
        return (Get-PartitionLetter $part)
    }

    $p = Get-ToolPartition $Candidate.DiskNumber $Candidate.PartitionNumber
    if ((Get-PartitionLetter $p) -ne $Candidate.Letter -or [int64]$p.Offset -ne $Candidate.Offset) {
        throw 'The partition layout changed since the analysis. Nothing was changed - please run the tool again.'
    }
    $originalSize = [int64]$p.Size

    # Free space and BitLocker may have changed since the analysis: check again right before shrinking.
    $bl = Get-BitLockerState $Candidate.Letter
    if ($bl -and $bl.Locked) { throw ("{0}: is BitLocker-locked. Unlock it and try again. Nothing was changed." -f $Candidate.Letter) }
    if ($bl -and $bl.Converting) { throw ("BitLocker is encrypting or decrypting {0}:. Wait until it finishes and try again. Nothing was changed." -f $Candidate.Letter) }
    $vol = Get-ToolVolume $Candidate.Letter
    if ($null -eq $vol) { throw ("{0}: was not found any more. Nothing was changed - please run the tool again." -f $Candidate.Letter) }
    Write-Info ("Checking how far {0}: can shrink right now (can take a minute)..." -f $Candidate.Letter)
    $sizeMin = Get-ShrinkMinimum $Candidate.DiskNumber $Candidate.PartitionNumber $originalSize
    $keepFree = Get-KeepFreeBytes $originalSize ($Candidate.IsWindows -or $Candidate.IsOtherWindows)
    $allowed = [int64][math]::Min($originalSize - $sizeMin, [int64]$vol.SizeRemaining - $keepFree)
    if ($bytes -gt $allowed) {
        $allowedGB = [int64][math]::Max(0, (ConvertTo-WholeGB $allowed))
        throw ("{0}: can only give {1} GB right now (its free space changed since the analysis). Nothing was changed - choose a smaller size." -f $Candidate.Letter, $allowedGB)
    }
    $layout = Get-ShrinkLayout ([int64]$p.Offset) $originalSize $bytes $sizeMin

    # Changing the partition table of the system disk can make BitLocker ask for the recovery key.
    if ($Candidate.DiskNumber -eq (Get-SystemDiskNumber)) { Suspend-BitLockerOnce }

    if ($DryRun) {
        Write-DryRun ("would shrink {0}: from {1} to {2}" -f $Candidate.Letter, (Format-Size $originalSize), (Format-Size $layout.NewSize))
        Write-DryRun ("would create a {0} NTFS partition ""{1}"" right after it" -f (Format-Size $layout.NewPartSize), $s.PartitionLabel)
        return '?'
    }

    # Ctrl+C (or closing the window) skips every catch below; the finally then at least tells the
    # user what state the disk may be in.
    $stage = 'shrink'
    try {
        Write-Step ("Shrinking {0}: by {1}..." -f $Candidate.Letter, (Format-Size $layout.ShrinkBy))
        Write-Info 'Windows may need to move files first. This can take several minutes. Do not close this window:'
        Write-Info 'once it has started, the shrink finishes even if you press Ctrl+C.'
        for ($try = 1; $true; $try++) {
            try {
                Resize-ToolPartition $Candidate.DiskNumber $Candidate.PartitionNumber $Candidate.Letter $layout.NewSize
                break
            } catch {
                if ($try -ge 2) {
                    $message = Get-StorageErrorText $_
                    # A failed shrink normally leaves the partition as it was; make sure of it.
                    $now = $null
                    Update-ToolDiskInfo $Candidate.DiskNumber
                    try { $now = [int64](Get-ToolPartition $Candidate.DiskNumber $Candidate.PartitionNumber).Size } catch { }
                    if ($now -and $now -lt $originalSize) {
                        try { Resize-ToolPartition $Candidate.DiskNumber $Candidate.PartitionNumber $Candidate.Letter $originalSize } catch {
                            Write-Caution ("{0}: was left {1} smaller. Give the space back in Disk Management (right-click {0}: > Extend Volume)." -f $Candidate.Letter, (Format-Size ($originalSize - $now)))
                        }
                    }
                    $stage = 'handled'
                    throw $message
                }
                # Some files are only temporarily unmovable; a second attempt often succeeds.
                Write-Caution "Shrinking did not work the first time ($($_.Exception.Message)). Trying once more..."
                Start-Sleep -Seconds 5
            }
        }
        $stage = 'create'
        Update-ToolDiskInfo $Candidate.DiskNumber
        $shrunk = $layout.NewSize
        try { $shrunk = [int64](Get-ToolPartition $Candidate.DiskNumber $Candidate.PartitionNumber).Size } catch { }
        Write-Good ("{0}: shrunk to {1}." -f $Candidate.Letter, (Format-Size $shrunk))

        $known = $null
        $start = [int64]0
        $gapEnd = [int64]0
        try {
            Update-ToolDiskInfo $Candidate.DiskNumber
            $p = Get-ToolPartition $Candidate.DiskNumber $Candidate.PartitionNumber
            $parts = @(Get-ToolPartitions $Candidate.DiskNumber)
            if ($parts.Count -eq 0) { throw 'Could not read the partitions of the disk after the shrink.' }
            $start = [int64]([math]::Ceiling([double]([int64]$p.Offset + [int64]$p.Size) / 1MB)) * 1MB
            $gapEnd = Get-GapEnd $disk $parts $start
            $size = [int64][math]::Min($layout.NewPartSize, $gapEnd - $start)
            if ($size -lt ([int64]$s.MinSizeGB * 1GB)) { throw ("Only {0} of free space was found after the shrink." -f (Format-Size $size)) }
            $known = @($parts | ForEach-Object { [int64]$_.Offset })

            Write-Step ("Creating the ""{0}"" partition ({1})..." -f $s.PartitionLabel, (Format-Size $size))
            $part = New-DualBootVolume $disk $start $size
        } catch {
            $err = $_
            Write-Failure "Creating the partition failed: $($err.Exception.Message)"
            $removed = $true
            if ($null -ne $known) {
                $removed = $false
                try { $removed = Remove-NewPartition $Candidate.DiskNumber $known $start $gapEnd } catch { }
            }
            if ($removed) {
                Write-Info ("Giving the space back to {0}:..." -f $Candidate.Letter)
                try {
                    Update-ToolDiskInfo $Candidate.DiskNumber
                    $now = [int64](Get-ToolPartition $Candidate.DiskNumber $Candidate.PartitionNumber).Size
                    if ($now -lt $originalSize) { Resize-ToolPartition $Candidate.DiskNumber $Candidate.PartitionNumber $Candidate.Letter $originalSize }
                    Write-Good ("{0}: is back to its original size." -f $Candidate.Letter)
                } catch {
                    Write-Caution ("Could not grow {0}: back automatically. The space is left unallocated: run this tool again to use it," -f $Candidate.Letter)
                    Write-Caution ("or give it back with Disk Management (right-click {0}: > Extend Volume)." -f $Candidate.Letter)
                }
            } else {
                Write-Caution ("A half-created partition next to {0}: could not be removed automatically." -f $Candidate.Letter)
                Write-Caution ("In Disk Management, delete the empty partition right after {0}:, then right-click {0}: > Extend Volume." -f $Candidate.Letter)
            }
            $stage = 'handled'
            throw $err
        }
        $stage = 'done'
        return (Get-PartitionLetter $part)
    } finally {
        if ($stage -eq 'shrink' -or $stage -eq 'create') { Write-StoppedWhileChanging $Candidate }
    }
}

# Full flow: analyze -> recommend -> choose -> size -> confirm -> shrink/create.
# Returns the new drive letter ('?' in dry-run mode) or $null if nothing was created.
function Start-CreateDualBootPartition {
    $s = $Script:Settings
    Write-Step 'Analyzing your drives...'
    $cands = Get-SetupCandidates
    $ranked = Get-RankedCandidates $cands
    $eligible = @($ranked | Where-Object { $_.Eligible })
    Show-CandidateTable $ranked

    if ($eligible.Count -eq 0) {
        Write-Failure ("No partition can give the {0} GB minimum right now." -f $s.MinSizeGB)
        if (@($cands | Where-Object { $_.LimitedByFiles }).Count -gt 0) { Show-ShrinkTips $cands }
        else { Write-Info 'Free up space on one of your drives (or add a drive) and run the tool again.' }
        return $null
    }

    $hibernated = @($cands | Where-Object { $_.Hibernated } | ForEach-Object { $_.Letter })
    if (-not (Confirm-NoHibernatedWindows $hibernated)) { Write-Info 'Cancelled - nothing was changed.'; return $null }

    $choice = $null
    while ($null -eq $choice) {
        $a = Read-Answer ("Which one should make room for ""{0}""? [1-{1}, Enter = 1 (recommended), Q = back]" -f $s.PartitionLabel, $eligible.Count)
        if ($a -eq '') { $choice = $eligible[0] }
        elseif ($a -match '^[qQ]$') { return $null }
        else {
            $n = ConvertTo-Choice $a $eligible.Count
            if ($n -gt 0) { $choice = $eligible[$n - 1] } else { Write-Caution 'Type one of the numbers in the list.' }
        }
    }

    if ($choice.Speed -eq 0) { Write-Caution 'That is a hard disk (HDD): Windows will work, but noticeably slower than on an SSD.' }
    if ($choice.LimitedByFiles -and (ConvertTo-WholeGB $choice.MaxBytes) -lt $s.RecommendedMinGB) {
        Write-Caution 'Unmovable files limit how far this drive can shrink.'
        Show-ShrinkTips @($choice)
    }

    $sizeGB = Read-PartitionSize $choice
    if ($null -eq $sizeGB) { Write-Info 'Cancelled - nothing was changed.'; return $null }
    $bytes = $sizeGB * 1GB

    Write-Step 'Summary'
    if ($choice.Kind -eq 'Unallocated') {
        Write-Info ("Use      : unallocated space on disk {0} ({1}, {2})" -f $choice.DiskNumber, $choice.DiskName, $choice.Media)
    } else {
        Write-Info ("Shrink   : {0}: ""{1}"" on disk {2} ({3}, {4})" -f $choice.Letter, $choice.Label, $choice.DiskNumber, $choice.DiskName, $choice.Media)
        Write-Info ("           from {0} to about {1}; about {2} stays free on {3}:" -f (Format-Size $choice.Size), (Format-Size ($choice.Size - $bytes)), (Format-Size ($choice.Free - $bytes)), $choice.Letter)
    }
    Write-Info ("Create   : NTFS partition ""{0}"", {1} GB, with the next free drive letter" -f $s.PartitionLabel, $sizeGB)
    Write-Host ''
    if ($choice.Kind -ne 'Unallocated') {
        Write-Caution 'Shrinking is normally safe, but a power cut during it can damage data. Back up anything important first.'
        if ($choice.IsWindows) { Write-Info 'Close other programs; Windows keeps running while it shrinks.' }
    }
    if ($DryRun) { Write-DryRun 'nothing will be changed.' }
    $confirm = Read-Answer 'Type YES to continue (anything else cancels)'
    if ($confirm -ne 'YES' -and $confirm -ne 'yes') { Write-Info 'Cancelled - nothing was changed.'; return $null }

    $letter = Invoke-CreateDualBoot $choice $sizeGB
    if ($DryRun) { return '?' }
    if ($letter) {
        Write-Good ("""{0}"" partition created as {1}: ({2} GB)." -f $s.PartitionLabel, $letter, $sizeGB)
    } else {
        Write-Caution ("The ""{0}"" partition was created but has no drive letter. Give it one in Disk Management, then use option 2." -f $s.PartitionLabel)
    }
    return $letter
}

# ---------------------------------------------------------------------------------------------
#  The Windows image (ISO)
# ---------------------------------------------------------------------------------------------
function Select-IsoFile {
    try {
        Add-Type -AssemblyName System.Windows.Forms
        $owner = New-Object System.Windows.Forms.Form
        $owner.TopMost = $true
        $owner.ShowInTaskbar = $false
        $dialog = New-Object System.Windows.Forms.OpenFileDialog
        $dialog.Title = 'Choose the Windows ISO to install'
        $dialog.Filter = 'Disc images (*.iso)|*.iso|All files (*.*)|*.*'
        $dialog.Multiselect = $false
        $downloads = Join-Path $env:USERPROFILE 'Downloads'
        $dialog.InitialDirectory = if (Test-Path -LiteralPath $downloads) { $downloads } else { $Script:ScriptDir }
        try { $result = $dialog.ShowDialog($owner) } finally { $owner.Dispose() }
        if ($result -eq [System.Windows.Forms.DialogResult]::OK) { return $dialog.FileName }
        return $null
    } catch {
        $p = Read-Answer 'Full path of the Windows ISO (Enter = cancel)'
        if ($p -eq '') { return $null }
        return $p.Trim('"')
    }
}

function Find-InstallImage($Source) {
    # Normal ISOs keep the image in \sources; Media Creation Tool "both architectures" ISOs
    # have \x64\sources and \x86\sources.
    $roots = @($Source.Root, (Join-Path $Source.Root 'x64'), (Join-Path $Source.Root 'x86'))
    if ((Get-HostArchitecture) -eq 'x86') { $roots = @($Source.Root, (Join-Path $Source.Root 'x86'), (Join-Path $Source.Root 'x64')) }
    foreach ($root in $roots) {
        $sources = Join-Path $root 'sources'
        foreach ($name in @('install.wim', 'install.esd')) {
            $f = Join-Path $sources $name
            if (Test-Path -LiteralPath $f -PathType Leaf) { $Source.ImageFile = $f; break }
        }
        if (-not $Source.ImageFile) {
            $swm = Join-Path $sources 'install.swm'
            if (Test-Path -LiteralPath $swm -PathType Leaf) {
                $Source.ImageFile = $swm
                $Source.SwmPattern = Join-Path $sources 'install*.swm'
            }
        }
        if ($Source.ImageFile) {
            $oem = Join-Path $sources '$OEM$'
            if (Test-Path -LiteralPath $oem -PathType Container) { $Source.OemDir = $oem }
            break
        }
    }
    $f = Join-Path $Source.Root 'autounattend.xml'
    if (Test-Path -LiteralPath $f -PathType Leaf) { $Source.Unattend = $f }
}

function Expand-IsoWith7Zip($Source) {
    $sevenZip = Join-Path $Script:ScriptDir '7z.exe'
    # 7z.exe has no formats of its own: without its 7z.dll it would quietly use the 7z.dll of an
    # installed 7-Zip (any version), so both must be here.
    foreach ($file in @($sevenZip, (Join-Path $Script:ScriptDir '7z.dll'))) {
        if (-not (Test-Path -LiteralPath $file)) {
            throw ('{0} was not found next to this tool. Extract the whole .zip from the Releases page and try again.' -f (Split-Path -Leaf $file))
        }
    }
    if ((Get-HostArchitecture) -eq 'x86') {
        throw 'The included 7-Zip (7z.exe) is 64-bit and can''t run on 32-bit Windows.'
    }
    # A new folder of our own in TEMP (never an existing folder, which would have to be emptied first).
    $dest = Join-Path ([IO.Path]::GetTempPath()) ('WinInstall-' + [guid]::NewGuid().ToString('N'))
    $tempLetter = ([IO.Path]::GetPathRoot($dest)).TrimEnd(':', '\')
    $isoSize = (Get-Item -LiteralPath $Source.IsoPath).Length
    $free = [int64](Get-PSDrive -Name $tempLetter).Free
    if ($free -lt ($isoSize + 2GB)) {
        throw ("Not enough space on {0}: to extract the ISO (needs about {1})." -f $tempLetter, (Format-Size ($isoSize + 2GB)))
    }
    # A dry run extracts too (only into TEMP, deleted again at the end) so it can read the editions.
    if ($DryRun) { Write-DryRun 'extracting into TEMP only to read the editions; it is deleted at the end' }
    [void][IO.Directory]::CreateDirectory($dest)
    $Source.TempDir = $dest   # set before extracting, so a failed or interrupted run is cleaned up too
    Write-Info "Extracting the installation files to $dest ..."
    $sevenZipArgs = @('x', '-y', '-bso0', '-bsp1', "-o$dest", $Source.IsoPath, 'autounattend.xml',
        'sources\install.wim', 'sources\install.esd', 'sources\install*.swm', 'sources\$OEM$',
        'x64\sources\install.wim', 'x64\sources\install.esd', 'x64\sources\$OEM$',
        'x86\sources\install.wim', 'x86\sources\install.esd', 'x86\sources\$OEM$')
    try {
        if ($DryRun) {
            Write-Host ("   > $sevenZip " + (ConvertTo-ArgumentString $sevenZipArgs)) -ForegroundColor DarkGray
            $proc = Start-Process -FilePath $sevenZip -ArgumentList (ConvertTo-ArgumentString $sevenZipArgs) -NoNewWindow -Wait -PassThru
            $code = [int]$proc.ExitCode
        } else {
            $code = Invoke-Tool $sevenZip $sevenZipArgs
        }
    } catch {
        # Windows refused to start 7z.exe at all (e.g. a 64-bit program on Windows without x64 support).
        $e = $_.Exception
        while ($e -and -not ($e -is [ComponentModel.Win32Exception])) { $e = $e.InnerException }
        if ($e) { throw "7-Zip could not start: $($e.Message) The included 7z.exe is a 64-bit (x64) program." }
        throw
    }
    if ($code -gt 1) { throw "7-Zip failed (exit code $code)." }
    $Source.Root = $dest
    return $true
}

# Drive letter of a mounted ISO without the Storage module: Get-DiskImage gives its device
# (\\.\CDROMn); the CD/DVD drive letter whose device number is n is that ISO.
function Get-CdRomLetterOf([string]$DevicePath) {
    if ($DevicePath -notmatch '(?i)CDROM([0-9]+)$') { return $null }
    $number = [int]$Matches[1]
    try {
        Initialize-DiskQuery
        foreach ($cd in @(Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType=5' -ErrorAction Stop)) {
            $l = ([string]$cd.DeviceID).TrimEnd(':').ToUpperInvariant()
            if ($l -notmatch '^[A-Z]$') { continue }
            $q = [InstallWindowsTool.DiskQuery]::GetVolume("\\.\${l}:")
            if ($q.DeviceType -eq 2 -and $q.Disk -eq $number) { return $l }   # 2 = FILE_DEVICE_CD_ROM
        }
    } catch { }
    return $null
}

function Open-InstallSource([string]$Iso) {
    Close-InstallSource
    $full = (Resolve-Path -LiteralPath $Iso -ErrorAction Stop).ProviderPath
    $source = [pscustomobject]@{
        IsoPath = $full; Root = $null; ImageFile = $null; SwmPattern = $null
        Unattend = $null; OemDir = $null; MountedByUs = $false; TempDir = $null
    }
    $Script:OpenSource = $source

    Write-Info "Opening $full ..."
    try {
        $image = Get-DiskImage -ImagePath $full -ErrorAction Stop
        if (-not $image.Attached) {
            $image = Mount-DiskImage -ImagePath $full -StorageType ISO -Access ReadOnly -PassThru -ErrorAction Stop
            $source.MountedByUs = $true
        }
        $letter = $null
        for ($i = 0; $i -lt 20 -and -not $letter; $i++) {
            $vol = $null
            try { $vol = Get-Volume -DiskImage $image -ErrorAction Stop | Select-Object -First 1 } catch { }
            if ($vol -and $vol.DriveLetter) { $letter = ([string]$vol.DriveLetter).Trim([char]0) }
            if (-not $letter) {
                if (-not [string]$image.DevicePath) { try { $image = Get-DiskImage -ImagePath $full -ErrorAction Stop } catch { } }
                $letter = Get-CdRomLetterOf ([string]$image.DevicePath)
            }
            if (-not $letter) { Start-Sleep -Milliseconds 500 }
        }
        if (-not $letter) { throw 'The mounted ISO did not get a drive letter.' }
        $source.Root = "${letter}:\"
        Write-Good "ISO mounted as ${letter}:"
    } catch {
        Write-Caution "Windows could not open the ISO ($($_.Exception.Message)). Using 7-Zip instead."
        [void](Expand-IsoWith7Zip $source)
    }

    Find-InstallImage $source
    if (-not $source.ImageFile) {
        throw 'This ISO has no sources\install.wim, install.esd or install.swm - it is not a Windows installation ISO.'
    }
    Write-Good ("Found {0}{1}{2}" -f (Split-Path -Leaf $source.ImageFile),
        $(if ($source.Unattend) { ', autounattend.xml' } else { '' }),
        $(if ($source.OemDir) { ', $OEM$ folder' } else { '' }))
    return $source
}

function Close-InstallSource {
    $source = $Script:OpenSource
    if (-not $source) { return }
    if ($source.MountedByUs) {
        try { Dismount-DiskImage -ImagePath $source.IsoPath -ErrorAction Stop | Out-Null } catch { }
    }
    if ($source.TempDir -and (Test-Path -LiteralPath $source.TempDir)) {
        try { Remove-Item -LiteralPath $source.TempDir -Recurse -Force -ErrorAction Stop } catch {
            Write-Caution "Could not delete $($source.TempDir); you can delete it yourself."
        }
    }
    $Script:OpenSource = $null
}

function Get-DefaultEditionIndex($Images) {
    $list = @($Images)
    $pro = @($list | Where-Object { [string]$_.ImageName -match '\bPro$' } | Select-Object -First 1)
    if ($pro.Count -gt 0) { return [int]$pro[0].ImageIndex }
    return [int]$list[0].ImageIndex
}

function Get-ArchitectureName($Code) {
    switch ([int]$Code) { 0 { 'x86' } 5 { 'ARM' } 9 { 'x64' } 12 { 'ARM64' } default { "unknown ($Code)" } }
}

function Get-HostArchitecture {
    $a = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
    switch ($a) { 'AMD64' { 'x64' } 'ARM64' { 'ARM64' } 'x86' { 'x86' } default { $a } }
}

function Select-WindowsEdition($Source) {
    Write-Info 'Reading the editions in the image...'
    $images = @(Get-WindowsImage -ImagePath $Source.ImageFile -ErrorAction Stop | Sort-Object ImageIndex)
    if ($images.Count -eq 0) { throw 'No Windows editions were found in the image.' }

    $index = [int]$images[0].ImageIndex
    if ($images.Count -gt 1) {
        $default = Get-DefaultEditionIndex $images
        Write-Host ''
        foreach ($img in $images) {
            $mark = if ([int]$img.ImageIndex -eq $default) { '  (default)' } else { '' }
            Write-Host ("   [{0,2}] {1}{2}" -f $img.ImageIndex, $img.ImageName, $mark)
        }
        Write-Host ''
        $valid = @($images | ForEach-Object { [int]$_.ImageIndex })
        $maxIndex = ($valid | Measure-Object -Maximum).Maximum
        while ($true) {
            $a = Read-Answer "Which edition? [Enter = $default, Q = back]"
            if ($a -eq '') { $index = $default; break }
            if ($a -match '^[qQ]$') { return $null }
            $n = ConvertTo-Choice $a $maxIndex
            if ($n -gt 0 -and $valid -contains $n) { $index = $n; break }
            Write-Caution 'Type one of the numbers in the list.'
        }
    }

    $edition = Get-WindowsImage -ImagePath $Source.ImageFile -Index $index -ErrorAction Stop
    $build = [int]$edition.Build
    $imgArch = Get-ArchitectureName $edition.Architecture
    Write-Good ("Edition: {0} ({1}, build {2}, needs about {3})" -f $edition.ImageName, $imgArch, $edition.Version, (Format-Size $edition.ImageSize))
    if (-not (Test-EditionCompatibility $imgArch $build ([int]$edition.SPBuild))) { return $null }
    return $edition
}

# Throws when the image can't work on this PC; returns $false when the user chose not to go on.
# Architecture 0 with build 0 means "no Windows metadata", not x86, so only known values are judged.
function Test-EditionCompatibility([string]$ImageArch, [int]$Build, [int]$Revision) {
    $hostArch = Get-HostArchitecture
    if ($Build -gt 0 -and $ImageArch -ne $hostArch) {
        # A 32-bit Windows can still start on a 64-bit PC with legacy BIOS; nothing else mixes.
        if ($ImageArch -eq 'x86' -and $hostArch -eq 'x64' -and $env:firmware_type -ne 'UEFI') {
            Write-Caution 'This is a 32-bit Windows; it will only be able to use 4 GB of memory.'
        } else {
            throw "This image is for $ImageArch processors but this PC is $hostArch - it could not start. Download the $hostArch ISO."
        }
    }

    # Windows 11 24H2 and newer need SSE4.2 / POPCNT (every CPU with SSE4.2 also has POPCNT).
    if ($Build -ge 26100 -and ($hostArch -eq 'x64' -or $hostArch -eq 'x86') -and [Environment]::OSVersion.Version.Build -ge 19041) {
        if (-not (Test-ProcessorFeature 38)) {
            throw 'This processor lacks SSE4.2/POPCNT, which Windows 11 24H2 and newer need to start. Use an older Windows 11 (23H2) or Windows 10 ISO.'
        }
    }

    # PCs that got the 2024-2026 Secure Boot updates (boot manager revocation, CVE-2023-24932)
    # may refuse to start Windows images that predate the July 2024 updates.
    $minimumRevision = @{ 19044 = 4651; 19045 = 4651; 22621 = 3880; 22631 = 3880 }
    $old = $Build -gt 0 -and $Build -lt 26100 -and -not ($minimumRevision.ContainsKey($Build) -and $Revision -ge $minimumRevision[$Build])
    if ($old -and $env:firmware_type -eq 'UEFI') {
        Write-Caution "This is an older Windows image (build $Build.$Revision, before July 2024)."
        Write-Info 'PCs with the latest Secure Boot updates may refuse to start it. A current Windows 11 ISO'
        Write-Info 'is the safest choice; if you continue, run Windows Update right after setup.'
        if (-not (Read-YesNo 'Continue with this image?' $true)) { return $false }
    }
    return $true
}

function Test-ProcessorFeature([int]$Feature) {
    try {
        if (-not ('InstallWindowsTool.Cpu' -as [type])) {
            Add-Type -Namespace 'InstallWindowsTool' -Name 'Cpu' -MemberDefinition '[DllImport("kernel32.dll")] public static extern bool IsProcessorFeaturePresent(uint feature);'
        }
        return [bool][InstallWindowsTool.Cpu]::IsProcessorFeaturePresent([uint32]$Feature)
    } catch {
        return $true   # can't tell: don't block
    }
}

# ---------------------------------------------------------------------------------------------
#  Choosing and checking the target partition
# ---------------------------------------------------------------------------------------------
function Get-DriveLetterOf([string]$Path) {
    if ($Path -match '^([A-Za-z]):') { return $Matches[1].ToUpperInvariant() }
    return ''
}

# Partition types Windows can be installed onto (after formatting it if needed). Unlike
# Test-DataPartition, MBR FAT partitions (0x06, 0x0B, 0x0C, 0x0E) count too.
function Test-TargetPartitionType($Disk, $Partition) {
    $style = [string]$Disk.PartitionStyle
    if ($style -eq 'GPT') { return ([string]$Partition.GptType).ToLowerInvariant() -eq $Script:GptBasicData }
    if ($style -eq 'MBR') { return @(0x06, 0x07, 0x0B, 0x0C, 0x0E) -contains [int]$Partition.MbrType }
    return $false
}

# Files and folders in the root of a volume, without Windows' own housekeeping folders.
# Throws when the root can't be listed, so an unreadable drive is never mistaken for an empty one.
function Get-VolumeContent([string]$Letter) {
    $ignore = @('System Volume Information', '$RECYCLE.BIN', 'Recovery')
    $items = @(Get-ChildItem -LiteralPath "${Letter}:\" -Force -ErrorAction Stop)
    return @($items | Where-Object { $ignore -notcontains $_.Name })
}

function Get-TargetInfo([string]$Letter, $Volume, $Partition, $Disk) {
    $readable = $true
    $content = @()
    try { $content = @(Get-VolumeContent $Letter) } catch { $readable = $false }
    $bl = Get-BitLockerState $Letter
    $fs = [string]$Volume.FileSystem
    $hasWindows = Test-Path -LiteralPath "${Letter}:\Windows\System32"
    return [pscustomobject]@{
        Letter     = $Letter
        Label      = [string]$Volume.FileSystemLabel
        FileSystem = $fs
        Size       = [int64]$Partition.Size
        Free       = [int64]$Volume.SizeRemaining
        DiskNumber = [int]$Partition.DiskNumber
        Speed      = (Get-DiskMedia $Disk).Speed
        IsDualBoot = ([string]$Volume.FileSystemLabel -eq $Script:Settings.PartitionLabel)
        HasWindows = $hasWindows
        Readable   = $readable
        FileCount  = $(if ($readable) { $content.Count } else { -1 })
        FirstItem  = $(if ($readable -and $content.Count -gt 0) { [string]$content[0].Name } else { '' })
        BitLocker  = [bool]($bl -and ($bl.Encrypted -or $bl.Converting -or $bl.Locked))
        IsEmpty    = ($fs -eq 'NTFS' -and $readable -and $content.Count -eq 0 -and -not $hasWindows)
    }
}

function Get-TargetTag($Target) {
    $tags = @()
    if ($Target.IsDualBoot) { $tags += '"' + $Script:Settings.PartitionLabel + '"' }
    if ($Target.BitLocker) { $tags += 'BitLocker - turn it off first' }
    elseif ($Target.FileSystem -ne 'NTFS') {
        $fs = if ($Target.FileSystem) { $Target.FileSystem } else { 'unformatted' }
        $tags += "$fs - will be formatted"
    }
    elseif ($Target.HasWindows) { $tags += 'contains Windows - will be formatted' }
    elseif (-not $Target.Readable) { $tags += 'unreadable - will be formatted' }
    elseif ($Target.FileCount -gt 0) { $tags += 'has files - will be formatted' }
    else { $tags += 'empty' }
    return ($tags -join ', ')
}

# Partitions Windows can be installed onto: fixed, lettered, regular data partitions that are not
# the running Windows, not where the ISO, its extracted files or this tool are, and not recovery
# or vendor partitions.
function Get-InstallTargets($Source) {
    Update-ToolDiskInfo
    $Script:WrongStyleTargets = @()
    $exclude = @($Script:SystemLetter, (Get-DriveLetterOf $Script:ScriptDir))
    if ($Source) { $exclude += @((Get-DriveLetterOf $Source.IsoPath), (Get-DriveLetterOf $Source.TempDir)) }
    $targets = @()
    foreach ($vol in @(Get-ToolVolumes)) {
        $letter = Get-PartitionLetter $vol
        if (-not $letter -or $exclude -contains $letter) { continue }
        if ([string]$vol.DriveType -ne 'Fixed') { continue }
        if ([string]$vol.FileSystemLabel -match $Script:RecoveryLabelPattern) { continue }
        $part = Get-ToolPartitionByLetter $letter
        if ($null -eq $part -or $part.IsBoot -or $part.IsSystem) { continue }
        $disk = $null
        try { $disk = Get-ToolDisk $part.DiskNumber } catch { }
        if ($null -eq $disk -or ($Script:UnbootableBusTypes -contains [string]$disk.BusType)) { continue }
        $styleProblem = Get-PartitionStyleProblem ([string]$disk.PartitionStyle)
        if ($styleProblem) {
            $Script:WrongStyleTargets += [pscustomobject]@{ Letter = $letter; Style = [string]$disk.PartitionStyle; Reason = $styleProblem }
            continue
        }
        if (-not (Test-TargetPartitionType $disk $part)) { continue }
        $targets += Get-TargetInfo $letter $vol $part $disk
    }
    return @($targets | Sort-Object @{ Expression = { [int]$_.IsDualBoot }; Descending = $true },
        @{ Expression = { [int]$_.IsEmpty }; Descending = $true }, Letter)
}

# Checks a target without changing anything. Returns a plan (Letter, NeedsFormat, Why, Relabel),
# or $null after saying why the partition can't be used.
function Get-InstallPlan([string]$Letter, $Edition, $Source) {
    $s = $Script:Settings
    if ($Letter -eq '?') {   # dry run: the partition does not exist yet
        return [pscustomobject]@{ Letter = '?'; NeedsFormat = $false; Why = ''; Relabel = $false }
    }
    $Letter = $Letter.ToUpperInvariant()
    if ($Letter -eq $Script:SystemLetter) { Write-Failure "${Letter}: is the Windows you are running right now."; return $null }
    if ($Source -and (Get-DriveLetterOf $Source.IsoPath) -eq $Letter) { Write-Failure "The ISO is stored on ${Letter}:. Move it to another drive first."; return $null }
    if ($Source -and (Get-DriveLetterOf $Source.TempDir) -eq $Letter) { Write-Failure "The extracted installation files are on ${Letter}:."; return $null }
    if ((Get-DriveLetterOf $Script:ScriptDir) -eq $Letter) { Write-Failure "This tool is running from ${Letter}:. Move its folder to another drive first."; return $null }
    Update-ToolDiskInfo
    $part = Get-ToolPartitionByLetter $Letter
    $vol = Get-ToolVolume $Letter
    if ($null -eq $part -or $null -eq $vol) { Write-Failure "There is no drive ${Letter}:."; return $null }
    if ($part.IsBoot -or $part.IsSystem) { Write-Failure "${Letter}: is a system partition."; return $null }
    if ([string]$vol.DriveType -ne 'Fixed') { Write-Failure "${Letter}: is not a fixed disk."; return $null }
    $disk = Get-ToolDisk $part.DiskNumber
    if ($Script:UnbootableBusTypes -contains [string]$disk.BusType) { Write-Failure "${Letter}: is on a $($disk.BusType) disk - Windows can't boot from it."; return $null }
    $styleProblem = Get-PartitionStyleProblem ([string]$disk.PartitionStyle)
    if ($styleProblem) {
        Write-Failure "${Letter}: can't be used: $styleProblem."
        Write-PartitionStyleHelp ([string]$disk.PartitionStyle)
        return $null
    }
    if (-not (Test-TargetPartitionType $disk $part)) { Write-Failure "${Letter}: is not a regular data partition (recovery or vendor partition?)."; return $null }

    $t = Get-TargetInfo $Letter $vol $part $disk
    if ($t.BitLocker) {
        Write-Failure "${Letter}: is BitLocker-encrypted; a Windows installed there could not start."
        Write-Info "Turn BitLocker off for it (manage-bde -off ${Letter}:  or Control Panel > BitLocker), wait until"
        Write-Info 'decryption has finished, then try again.'
        return $null
    }

    $why = ''
    if ($t.FileSystem -ne 'NTFS') { $why = 'it is not NTFS (' + $(if ($t.FileSystem) { $t.FileSystem } else { 'unformatted' }) + ')' }
    elseif ($t.HasWindows) { $why = 'it already contains a Windows installation' }
    elseif (-not $t.Readable) { $why = 'its contents could not be read' }
    elseif ($t.FileCount -gt 0) { $why = ('it is not empty ({0} files/folders, for example "{1}")' -f $t.FileCount, $t.FirstItem) }
    $needsFormat = [bool]$why

    # Formatting frees the whole partition except the NTFS overhead (kept on the safe side, so the
    # check after formatting can never refuse a partition that was already erased);
    # otherwise only the current free space counts.
    $free = if ($needsFormat) { [int64]$t.Size - 1GB } else { [int64]$t.Free }
    $needed = [int64]$Edition.ImageSize + [int64]$s.ImageHeadroomGB * 1GB
    if ($free -lt $needed) {
        $what = if ($needsFormat) { 'would have about {1} free after formatting' } else { 'has {1} free' }
        Write-Failure (("{0}: $what, the image needs at least {2}.") -f $Letter, (Format-Size ([math]::Max(0, $free))), (Format-Size $needed))
        return $null
    }
    # Compare the partition size: an NTFS volume is always a little smaller than its partition.
    if ($t.Size -lt ([int64]$s.MinSizeGB * 1GB)) {
        Write-Caution ("{0}: is {1}, below the {2} GB minimum; Windows updates may run out of space." -f $Letter, (Format-Size $t.Size), $s.MinSizeGB)
        if (-not (Read-YesNo 'Use it anyway?' $false)) { Write-Info 'Cancelled.'; return $null }
    }
    if ($t.Speed -eq 0) { Write-Caution "${Letter}: is on a hard disk (HDD); Windows will be slower than on an SSD." }
    return [pscustomobject]@{ Letter = $Letter; NeedsFormat = $needsFormat; Why = $why; Relabel = (-not $needsFormat -and -not $t.IsDualBoot) }
}

# Lists the partitions Get-InstallTargets left out because of their disk's MBR/GPT style.
function Show-WrongStyleTargets {
    $skipped = @($Script:WrongStyleTargets)
    if ($skipped.Count -eq 0) { return }
    foreach ($w in $skipped) { Write-Info ("{0}: is not offered: {1}." -f $w.Letter, $w.Reason) }
    Write-PartitionStyleHelp $skipped[0].Style
}

# Returns a drive letter, 'NEW' (create a "Dual Boot" partition first) or 'CANCEL'.
function Select-InstallTarget($Source) {
    $s = $Script:Settings
    $targets = @(Get-InstallTargets $Source)
    Write-Host ''
    Show-WrongStyleTargets
    if ($targets.Count -eq 0) {
        Write-Caution 'No existing partition can take Windows (your current Windows drive, the drive with the ISO,'
        Write-Caution 'recovery partitions, USB disks and disks this PC can''t start Windows from are never offered).'
        if (Read-YesNo ("Create a new ""{0}"" partition now?" -f $s.PartitionLabel) $true) { return 'NEW' }
        return 'CANCEL'
    }
    $i = 0
    foreach ($t in $targets) {
        $i++
        Write-Host ("   [{0}] {1}:  {2,-20} {3,10} total, {4,10} free   {5}" -f $i, $t.Letter, (Limit-Text $t.Label 20),
            (Format-Size $t.Size), (Format-Size $t.Free), (Get-TargetTag $t))
    }
    Write-Host ("   [N] Create a new ""{0}"" partition (shrinks one of your drives)" -f $s.PartitionLabel)
    Write-Host ''
    # Enter picks the first entry only when nothing on it would be erased.
    $hasDefault = $targets[0].IsEmpty -and -not $targets[0].BitLocker
    $hint = if ($hasDefault) { "[1-$($targets.Count), Enter = 1, N = new, Q = cancel]" } else { "[1-$($targets.Count), N = new, Q = cancel]" }
    while ($true) {
        $a = Read-Answer "Install onto which partition? $hint"
        if ($a -eq '' -and $hasDefault) { return $targets[0].Letter }
        if ($a -match '^[qQ]$') { return 'CANCEL' }
        if ($a -match '^[nN]$') { return 'NEW' }
        $n = ConvertTo-Choice $a $targets.Count
        if ($n -gt 0) { return $targets[$n - 1].Letter }
        Write-Caution 'Type one of the numbers in the list, N or Q.'
    }
}

# Formats (or just renames) the target as the plan says. Runs only after the final confirmation.
function Initialize-InstallTarget($Plan, $Edition) {
    $s = $Script:Settings
    $L = $Plan.Letter
    if ($L -eq '?') { return }
    if ($Plan.NeedsFormat) {
        if ($DryRun) { Write-DryRun "would format ${L}: as NTFS ""$($s.PartitionLabel)"""; return }
        Write-Step "Formatting ${L}: ..."
        Format-ToolVolume $L $s.PartitionLabel
        Write-Good "${L}: formatted."
        Update-ToolDiskInfo
        $vol = Get-ToolVolume $L
        if ($null -eq $vol) { throw "${L}: was not found after formatting." }
        $needed = [int64]$Edition.ImageSize + [int64]$s.ImageHeadroomGB * 1GB
        if ([int64]$vol.SizeRemaining -lt $needed) {
            throw ("{0}: has only {1} free after formatting, the image needs {2}." -f $L, (Format-Size $vol.SizeRemaining), (Format-Size $needed))
        }
    } elseif ($Plan.Relabel) {
        # So this tool (and you) recognize the partition later.
        if ($DryRun) { Write-DryRun "would rename ${L}: to ""$($s.PartitionLabel)"""; return }
        try { Set-ToolVolumeLabel $L $s.PartitionLabel } catch {
            Write-Caution "Could not rename ${L}: to ""$($s.PartitionLabel)"" ($($_.Exception.Message))."
        }
    }
}

# ---------------------------------------------------------------------------------------------
#  Installing
# ---------------------------------------------------------------------------------------------
function Copy-OemFolder([string]$From, [string]$To) {
    if (-not (Test-Path -LiteralPath $From)) { return }
    # /A-:R: files copied from an ISO are read-only, Setup needs to be able to change them.
    $code = Invoke-Tool (Get-SystemTool 'robocopy.exe') @($From, $To, '/E', '/A-:R', '/R:1', '/W:1', '/NFL', '/NDL', '/NJH', '/NJS', '/NP')
    if ($code -ge 8) { Write-Caution "Copying $From failed (robocopy exit code $code)." }
}

# Windows Setup asks for the storage driver (Intel RST/VMD, AMD or Intel RAID...) when the image
# lacks it; DISM does not, and the new Windows would then fail to start (INACCESSIBLE_BOOT_DEVICE).
# Copies the third-party drivers of this PC's storage controllers into the new Windows.
function Add-StorageDrivers([string]$Letter, $Edition) {
    if ((Get-ArchitectureName $Edition.Architecture) -ne (Get-HostArchitecture)) { return }
    try {
        $infs = @(Get-PnpDevice -PresentOnly -Class 'SCSIAdapter', 'HDC' -ErrorAction Stop | ForEach-Object {
                (Get-PnpDeviceProperty -InstanceId $_.InstanceId -KeyName 'DEVPKEY_Device_DriverInfPath' -ErrorAction SilentlyContinue).Data
            } | Where-Object { $_ -like 'oem*.inf' } | Sort-Object -Unique)
        if ($infs.Count -eq 0) { return }
        $packages = @(Get-WindowsDriver -Online -ErrorAction Stop | Where-Object { $infs -contains $_.Driver })
    } catch {
        Write-Caution "Could not list this PC's storage drivers ($($_.Exception.Message))."
        Write-Caution 'If the disks use RAID or Intel VMD, the new Windows may not start.'
        return
    }
    foreach ($pkg in $packages) {
        Write-Info ("Adding the storage driver {0} ({1}) to the new Windows..." -f (Split-Path -Leaf $pkg.OriginalFileName), $pkg.ProviderName)
        $code = Invoke-Tool (Get-SystemTool 'dism.exe') @("/Image:${Letter}:\", '/Add-Driver', "/Driver:$($pkg.OriginalFileName)")
        if ($code -ne 0) { Write-Caution "DISM could not add $($pkg.OriginalFileName) (exit code $code). If the new Windows does not start, this driver is missing." }
    }
}

# BitLocker (with a TPM) can ask for the recovery key after the partition table of the system
# disk or the boot files change. Offer once to suspend it until this Windows is started again.
function Suspend-BitLockerOnce {
    if ($Script:BitLockerHandled) { return }
    $Script:BitLockerHandled = $true
    $bl = Get-BitLockerState $Script:SystemLetter
    if (-not $bl -or -not $bl.ProtectionOn) { return }
    $sys = "$($Script:SystemLetter):"
    Write-Host ''
    Write-Caution "BitLocker protects $sys. Changing partitions and the boot menu can make it ask for the recovery key."
    Write-Info 'Make sure you have the recovery key before going on: https://aka.ms/myrecoverykey'
    Write-Info "Suspending keeps $sys encrypted but skips the key check (its key is stored unprotected meanwhile)."
    Write-Info "It stays suspended until you start THIS Windows again. The new Windows starts by default, so"
    Write-Info 'pick this Windows in the boot menu once the new one has finished its setup.'
    if (-not (Read-YesNo "Suspend BitLocker on $sys until this Windows is started again?" $true)) { return }
    $code = Invoke-Tool (Get-SystemTool 'manage-bde.exe') @('-protectors', '-disable', $sys, '-RebootCount', '1')
    if ($code -ne 0) { Write-Caution "manage-bde returned $code - keep your recovery key at hand." }
    elseif (-not $DryRun) {
        $Script:BitLockerSuspended = $true
        Write-Good "BitLocker suspended on $sys until this Windows is started again."
    }
}

function Backup-BootConfiguration {
    $name = 'BCD-backup-{0:yyyyMMdd-HHmmss}' -f (Get-Date)
    foreach ($dir in @($Script:ScriptDir, $env:TEMP)) {
        $file = Join-Path $dir $name
        $code = Invoke-Tool (Get-SystemTool 'bcdedit.exe') @('/export', $file)
        if ($code -eq 0) {
            if (-not $DryRun) { Write-Info "Boot menu backed up to $file  (undo with: bcdedit /import ""$file"")" }
            return
        }
    }
    Write-Caution 'Could not back up the boot menu.'
}

# The GUID of the boot entry {default} points to, if it boots the given partition.
function Get-DefaultEntryFor([string]$Letter) {
    $text = & (Get-SystemTool 'bcdedit.exe') /enum '{default}' /v | Out-String
    if ($LASTEXITCODE -ne 0) { return $null }
    if ($text -notmatch ('(?mi)^\s*device\s+partition={0}:\s*$' -f [regex]::Escape($Letter))) { return $null }
    if ($text -match '\{[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\}') { return $Matches[0] }
    return $null
}

# Fallback when bcdboot fails (e.g. an older image without the 2023-signed boot files): create the
# entry with bcdedit. The boot manager on the EFI partition stays as it is.
function Add-BootEntryWithBcdedit([string]$Letter, [string]$Description) {
    $bcdedit = Get-SystemTool 'bcdedit.exe'
    if ($DryRun) { Write-DryRun "would create the boot entry with bcdedit /create"; return }
    $out = & $bcdedit /create /d $Description /application osloader | Out-String
    if ($LASTEXITCODE -ne 0 -or $out -notmatch '\{[0-9a-fA-F-]{36}\}') { throw "bcdedit could not create a boot entry: $out" }
    $id = $Matches[0]
    $loader = if ($env:firmware_type -eq 'UEFI') { '\Windows\system32\winload.efi' } else { '\Windows\system32\winload.exe' }
    $steps = @(
        @('/set', $id, 'device', "partition=${Letter}:"),
        @('/set', $id, 'osdevice', "partition=${Letter}:"),
        @('/set', $id, 'path', $loader),
        @('/set', $id, 'systemroot', '\Windows'),
        @('/set', $id, 'inherit', '{bootloadersettings}'),
        @('/set', $id, 'nx', 'OptIn'),
        @('/set', $id, 'bootmenupolicy', 'Legacy'),
        @('/displayorder', $id, '/addlast'),
        @('/default', $id)
    )
    foreach ($step in $steps) {
        & $bcdedit @step | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "bcdedit $($step -join ' ') failed (exit code $LASTEXITCODE)." }
    }
    Write-Good "Boot menu entry ""$Description"" created."
}

function Add-BootEntry([string]$Letter, [string]$Description) {
    Backup-BootConfiguration
    $bcdArgs = @("${Letter}:\Windows")
    # /p keeps the position of "Windows Boot Manager" in the firmware boot order (e.g. behind GRUB).
    if ($env:firmware_type -eq 'UEFI') { $bcdArgs += '/p' }
    $code = Invoke-Tool (Get-SystemTool 'bcdboot.exe') $bcdArgs
    if ($code -ne 0) {
        Write-Caution "bcdboot failed (exit code $code). Adding the boot entry with bcdedit instead..."
        Add-BootEntryWithBcdedit $Letter $Description
        return
    }
    if ($DryRun) { Write-DryRun "would name the new boot menu entry ""$Description"" and use the text boot menu"; return }
    # bcdboot makes the new entry the default; change it only if it really boots our partition.
    $id = Get-DefaultEntryFor $Letter
    if (-not $id) { Write-Caution 'Could not identify the new boot menu entry to rename it (it works anyway).'; return }
    $bcdedit = Get-SystemTool 'bcdedit.exe'
    & $bcdedit /set $id description $Description | Out-Null
    if ($LASTEXITCODE -eq 0) { Write-Good "Boot menu entry named ""$Description""." }
    # The text menu is drawn by the boot manager before any Windows loads, so the current
    # Windows can still be chosen even if the new one fails to start.
    & $bcdedit /set $id bootmenupolicy Legacy | Out-Null
}

# With a boot menu timeout of 0-4 seconds the old Windows could not be picked any more.
function Confirm-BootMenuTimeout {
    if ($DryRun) { return }
    $text = & (Get-SystemTool 'bcdedit.exe') /enum '{bootmgr}' | Out-String
    if ($LASTEXITCODE -ne 0) { return }
    # No timeout element means the menu waits for a choice: leave that alone.
    if ($text -notmatch '(?mi)^\s*timeout\s+(\d+)\s*$') { return }
    $timeout = [int]$Matches[1]
    if ($timeout -ge 5) { return }
    & (Get-SystemTool 'bcdedit.exe') /timeout 10 | Out-Null
    if ($LASTEXITCODE -eq 0) { Write-Good "Boot menu time raised from $timeout to 10 seconds, so you can choose between both Windows." }
}

# Gives the new Windows its own recovery environment on its partition, so its first start does not
# go looking for another one (like the current Windows' recovery partition).
function Set-NewWindowsRecovery([string]$Letter) {
    $winre = "${Letter}:\Windows\System32\Recovery\Winre.wim"
    if (-not $DryRun -and -not [IO.File]::Exists($winre)) { return }
    $reDir = "${Letter}:\Recovery\WindowsRE"
    if ($DryRun) { Write-DryRun "would copy Winre.wim to $reDir and register it with reagentc /setreimage"; return }
    try {
        New-Item -ItemType Directory -Path $reDir -Force | Out-Null
        [IO.File]::Copy($winre, (Join-Path $reDir 'Winre.wim'), $true)
        $reagentc = "${Letter}:\Windows\System32\ReAgentc.exe"
        if (-not [IO.File]::Exists($reagentc)) { $reagentc = Get-SystemTool 'ReAgentc.exe' }
        $code = Invoke-Tool $reagentc @('/setreimage', '/path', $reDir, '/target', "${Letter}:\Windows")
        if ($code -ne 0) { Write-Caution "reagentc returned $code - the new Windows will set up its recovery tools itself." }
    } catch {
        Write-Caution "Could not prepare the recovery environment ($($_.Exception.Message)); the new Windows will set it up itself."
    }
}

# Fast Startup is on by default in a fresh Windows. Turned off in its registry before its first
# start, so it never leaves this Windows' drives half-hibernated.
function Disable-NewWindowsFastStartup([string]$Letter) {
    $hive = "${Letter}:\Windows\System32\config\SYSTEM"
    if ($DryRun) { Write-DryRun "would set HiberbootEnabled = 0 in the new Windows' registry ($hive)"; return }
    if (-not [IO.File]::Exists($hive)) { return }
    $reg = Get-SystemTool 'reg.exe'
    $mount = 'HKLM\InstallWindowsTool_SYSTEM'
    if ((Invoke-Tool $reg @('load', $mount, $hive)) -ne 0) {
        Write-Caution "Could not open the new Windows' registry; turn off Fast Startup in it yourself (Control Panel > Power Options)."
        return
    }
    try {
        $set = 1
        $query = & $reg query "$mount\Select" /v Current | Out-String
        if ($query -match 'Current\s+REG_DWORD\s+0x([0-9a-fA-F]+)') { $set = [Convert]::ToInt32($Matches[1], 16) }
        $key = "$mount\ControlSet{0:D3}\Control\Session Manager\Power" -f $set
        $code = Invoke-Tool $reg @('add', $key, '/v', 'HiberbootEnabled', '/t', 'REG_DWORD', '/d', '0', '/f')
        if ($code -eq 0) { Write-Good 'Fast Startup turned off in the new Windows.' }
        else { Write-Caution 'Could not turn off Fast Startup in the new Windows; do it there yourself (Control Panel > Power Options).' }
    } finally {
        [GC]::Collect()
        [GC]::WaitForPendingFinalizers()
        $unloaded = $false
        for ($i = 0; $i -lt 3 -and -not $unloaded; $i++) {
            if ($i -gt 0) { Start-Sleep -Seconds 2 }
            $unloaded = ((Invoke-Tool $reg @('unload', $mount)) -eq 0)
        }
        if (-not $unloaded) { Write-Caution "Could not close the new Windows' registry ($mount). Restart this PC before starting the new Windows." }
    }
}

function Disable-HostFastStartup {
    $key = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power'
    $current = (Get-ItemProperty -Path $key -Name 'HiberbootEnabled' -ErrorAction SilentlyContinue).HiberbootEnabled
    if ($current -eq 0) { return }
    if ($DryRun) { Write-DryRun 'would set HiberbootEnabled = 0 in this Windows'; return }
    Set-ItemProperty -Path $key -Name 'HiberbootEnabled' -Value 0 -Type DWord
    Write-Good 'Fast Startup turned off in this Windows.'
}

function Install-WindowsImage($Source, $Edition, [string]$Letter, [bool]$DisableFastStartup) {
    $s = $Script:Settings
    $target = "${Letter}:\"

    Write-Step ("Installing {0} onto {1} - this usually takes 5-20 minutes..." -f $Edition.ImageName, $target)
    $dismArgs = @('/Apply-Image', "/ImageFile:$($Source.ImageFile)", "/Index:$($Edition.ImageIndex)", "/ApplyDir:$target")
    if ($Source.SwmPattern) { $dismArgs += "/SWMFile:$($Source.SwmPattern)" }
    $code = Invoke-Tool (Get-SystemTool 'dism.exe') $dismArgs
    if ($code -ne 0) { throw "DISM failed (exit code $code). Details: $env:windir\Logs\DISM\dism.log" }
    if (-not $DryRun) { Write-Good 'Image applied.' }

    Add-StorageDrivers $Letter $Edition

    # Windows Setup is not involved, so the answer file goes where the first start looks for it
    # (DISM /Apply-Image has no /Apply-Unattend option; the old script's switch was ignored).
    if ($Source.Unattend) {
        $dest = "${Letter}:\Windows\Panther\unattend.xml"
        Write-Info 'Copying autounattend.xml so the first start uses it...'
        if ($DryRun) { Write-DryRun "would copy $($Source.Unattend) to $dest" }
        else {
            New-Item -ItemType Directory -Path (Split-Path -Parent $dest) -Force | Out-Null
            Copy-Item -LiteralPath $Source.Unattend -Destination $dest -Force
            (Get-Item -LiteralPath $dest -Force).Attributes = 'Normal'
        }
    }
    if ($Source.OemDir) {
        Write-Info 'Copying the $OEM$ files (setup scripts)...'
        Copy-OemFolder (Join-Path $Source.OemDir '$$') "${Letter}:\Windows"
        Copy-OemFolder (Join-Path $Source.OemDir '$1') $target
    }
    Set-NewWindowsRecovery $Letter
    if ($DisableFastStartup) {
        Disable-NewWindowsFastStartup $Letter
        Disable-HostFastStartup
    }

    Write-Step 'Adding the new Windows to the boot menu...'
    Suspend-BitLockerOnce
    Add-BootEntry $Letter ("{0} ({1})" -f $Edition.ImageName, $s.PartitionLabel)
    Confirm-BootMenuTimeout
}

# Full flow: ISO -> edition -> target -> plan -> one confirmation -> format -> apply -> boot menu.
function Start-IsoInstall([string]$TargetLetter) {
    $s = $Script:Settings
    Write-Header 'Install Windows from an ISO'

    $iso = $IsoPath
    if (-not $iso) {
        Write-Info 'Choose the Windows ISO in the window that opens...'
        $iso = Select-IsoFile
    }
    if (-not $iso) { Write-Info 'No ISO chosen.'; return }
    if (-not (Test-Path -LiteralPath $iso -PathType Leaf)) { Write-Failure "File not found: $iso"; return }

    try {
        $source = Open-InstallSource $iso
        if (-not $source.ImageFile) { return }
        $edition = Select-WindowsEdition $source
        if (-not $edition) { Write-Info 'Cancelled - Windows was not installed.'; return }

        $plan = $null
        while (-not $plan) {
            if (-not $TargetLetter) {
                $TargetLetter = Select-InstallTarget $source
                if ($TargetLetter -eq 'CANCEL') { Write-Info 'Cancelled - Windows was not installed.'; return }
                if ($TargetLetter -eq 'NEW') {
                    $TargetLetter = Start-CreateDualBootPartition
                    if (-not $TargetLetter) {
                        # Back to the partition list (or out, when there is nothing to choose from).
                        if (@(Get-InstallTargets $source).Count -eq 0) { Write-Info 'Cancelled - Windows was not installed.'; return }
                        Write-Info 'Choose another partition, or Q to cancel.'
                        continue
                    }
                }
            }
            $plan = Get-InstallPlan $TargetLetter $edition $source
            if (-not $plan) { $TargetLetter = $null; Write-Info 'Choose another partition, or Q to cancel.' }
        }

        # Formatting or filling a drive that a hibernated Windows has open is as risky as resizing it.
        $hibernated = @(Get-HibernatedWindowsLetters | Where-Object { $_ -ne $plan.Letter })
        if (-not (Confirm-NoHibernatedWindows $hibernated)) { Write-Info 'Cancelled - Windows was not installed.'; return }

        Write-Host ''
        Write-Info 'Fast Startup leaves Windows half-hibernated after "Shut down". With two Windows on one PC that'
        Write-Info 'can corrupt files on drives both of them use, so turning it off is recommended for dual boot.'
        $noFastStartup = Read-YesNo 'Turn off Fast Startup in both Windows?' $true

        $shownTarget = if ($plan.Letter -eq '?') { "the new ""$($s.PartitionLabel)"" partition" } else { "$($plan.Letter):" }
        Write-Step 'Ready to install'
        Write-Info ("Image   : {0}" -f $source.IsoPath)
        Write-Info ("Edition : {0}" -f $edition.ImageName)
        Write-Info ("Target  : {0}" -f $shownTarget)
        if ($plan.NeedsFormat) {
            Write-Caution ("Format  : {0}: as NTFS ""{1}"", because {2}." -f $plan.Letter, $s.PartitionLabel, $plan.Why)
            Write-Caution ("          EVERYTHING on {0}: will be erased." -f $plan.Letter)
        } elseif ($plan.Relabel) {
            Write-Info ("Label   : {0}: is renamed to ""{1}""" -f $plan.Letter, $s.PartitionLabel)
        }
        Write-Info 'Boot    : the new Windows is added to the boot menu (which is backed up first).'
        Write-Info '          The files of your current Windows are not touched; it stays in the boot menu.'
        if ($DryRun) { Write-DryRun 'nothing will be changed.' }
        if ($plan.NeedsFormat) {
            $a = Read-Answer "Type the drive letter $($plan.Letter) to erase it and install, or press Enter to cancel"
            if ($a.TrimEnd(':').ToUpperInvariant() -ne $plan.Letter) { Write-Info 'Cancelled - nothing was erased.'; return }
        } elseif (-not (Read-YesNo 'Start the installation?' $true)) {
            Write-Info 'Cancelled - Windows was not installed.'
            return
        }

        Suspend-BitLockerOnce
        Initialize-InstallTarget $plan $edition
        Install-WindowsImage $source $edition $plan.Letter $noFastStartup
    } finally {
        Close-InstallSource
    }

    if ($DryRun) {
        Write-Header 'Dry run finished'
        Write-DryRun 'nothing was formatted, installed or added to the boot menu.'
        return
    }
    Write-Header 'Done'
    Write-Good ("{0} is installed on {1}." -f $edition.ImageName, $shownTarget)
    Write-Info 'At every start a boot menu now lets you choose between both Windows. The new one is the default,'
    Write-Info 'so its first-time setup can finish (it restarts a few times on its own). Windows 11 Home/Pro may'
    Write-Info 'need internet and a Microsoft account during that setup. Afterwards run Windows Update in it.'
    Write-Info 'To change the default Windows or the menu time later: Win + R > msconfig > Boot'
    Write-Info '(or: System > Advanced system settings > Startup and Recovery).'
    Write-Info 'Switch between the two with that boot menu, not with the PC''s own (BIOS/F12) boot menu.'
    if ($Script:BitLockerSuspended) {
        Write-Caution ("BitLocker on {0}: stays suspended until you start THIS Windows again: choose it in the boot" -f $Script:SystemLetter)
        Write-Caution 'menu once the new Windows has finished its setup.'
    }
    Write-Host ''
    if (Read-YesNo 'Restart now?' $false) {
        if ($DryRun) { Write-DryRun 'would restart the PC' }
        else { $Script:RestartRequested = $true }
    }
}

# ---------------------------------------------------------------------------------------------
#  Main menu
# ---------------------------------------------------------------------------------------------
function Start-GuidedSetup {
    $s = $Script:Settings
    $existing = @(Get-InstallTargets | Where-Object { $_.IsDualBoot -and -not $_.BitLocker })
    if ($existing.Count -gt 0) {
        foreach ($e in $existing) {
            Write-Info ("A ""{0}"" partition already exists: {1}: ({2}, {3})." -f $s.PartitionLabel, $e.Letter, (Format-Size $e.Size), (Get-TargetTag $e))
        }
        $e = $existing[0]
        if (Read-YesNo ("Install Windows onto {0}: instead of creating a new partition?" -f $e.Letter) ([bool]$e.IsEmpty)) {
            Start-IsoInstall $e.Letter
            return
        }
        Write-Caution ("A second partition named ""{0}"" will be created; the existing one stays as it is." -f $s.PartitionLabel)
    }

    $letter = Start-CreateDualBootPartition
    if (-not $letter) { return }
    $shown = if ($letter -eq '?') { 'the new partition' } else { "${letter}:" }
    Write-Host ''
    if (Read-YesNo ("Install Windows from an ISO onto ""{0}"" ({1}) now?" -f $s.PartitionLabel, $shown) $true) {
        Start-IsoInstall $letter
    } else {
        Write-Info 'You can install later: run this tool again and choose option 2.'
    }
}

function Show-Analysis {
    Write-Step 'Analyzing your drives...'
    $ranked = Get-RankedCandidates (Get-SetupCandidates)
    Show-CandidateTable $ranked
    if (@($ranked | Where-Object { $_.Eligible }).Count -eq 0) {
        Write-Caution ("No partition can give the {0} GB minimum right now." -f $Script:Settings.MinSizeGB)
        if (@($ranked | Where-Object { $_.LimitedByFiles }).Count -gt 0) { Show-ShrinkTips $ranked }
    }
}

function Invoke-Main {
    $s = $Script:Settings
    try { $Host.UI.RawUI.WindowTitle = 'Install Windows without USB' } catch { }
    Write-Header 'Install Windows without USB  -  dual boot from inside Windows'
    $firmware = if ($env:firmware_type) { $env:firmware_type } else { 'unknown' }
    Write-Info ("Running Windows: {0}:   Firmware: {1}   Log: {2}" -f $Script:SystemLetter, $firmware, $Script:LogPath)
    if ($DryRun) { Write-DryRun 'DRY RUN - partitions, files and the boot menu are not changed.' }

    if ([Environment]::OSVersion.Version.Build -lt 9200) { throw 'Windows 8 or newer is required.' }
    Select-DiskBackend

    while ($true) {
        Write-Host ''
        Write-Host '   [1] Set up dual boot (recommended)' -ForegroundColor White
        Write-Host ("       Pick a partition to shrink, create ""{0}"" ({1}-{2} GB), install an ISO onto it" -f $s.PartitionLabel, $s.RecommendedMinGB, $s.RecommendedMaxGB) -ForegroundColor DarkGray
        Write-Host '   [2] Install an ISO onto an existing partition' -ForegroundColor White
        Write-Host '   [3] Only analyze my drives (changes nothing)' -ForegroundColor White
        Write-Host '   [Q] Quit' -ForegroundColor White
        $a = Read-Answer 'Choose'
        if ($a -match '^[qQ]$') { return }
        try {
            switch ($a) {
                '1'     { Start-GuidedSetup }
                '2'     { Start-IsoInstall $null }
                '3'     { Show-Analysis }
                default { Write-Caution 'Type 1, 2, 3 or Q.' }
            }
        } catch {
            Write-Host ''
            Write-Failure $_.Exception.Message
            Write-Info "More details are in the log: $($Script:LogPath)"
        }
        # The restart happens after the cleanup in the entry point (ISO, log).
        if ($Script:RestartRequested) { return }
    }
}

# ---------------------------------------------------------------------------------------------
#  Entry point (skipped when the file is dot-sourced, e.g. by the tests)
# ---------------------------------------------------------------------------------------------
if ($MyInvocation.InvocationName -ne '.') {
    if (-not (Test-IsAdministrator)) {
        Write-Host 'Administrator rights are needed - asking Windows for them...'
        try { Restart-Elevated } catch { Write-Host 'Administrator rights were not granted. Nothing was changed.' -ForegroundColor Red; Start-Sleep -Seconds 3 }
        exit
    }

    $Script:LogPath = Join-Path $Script:ScriptDir 'InstallWindows.log'
    try { Start-Transcript -Path $Script:LogPath -Append -ErrorAction Stop | Out-Null } catch {
        $Script:LogPath = Join-Path $env:TEMP 'InstallWindows.log'
        try { Start-Transcript -Path $Script:LogPath -Append -ErrorAction Stop | Out-Null } catch { $Script:LogPath = '(none)' }
    }
    try {
        Invoke-Main
    } catch {
        Write-Host ''
        Write-Failure $_.Exception.Message
        Write-Info "More details are in the log: $($Script:LogPath)"
    } finally {
        Close-InstallSource
        try { Stop-Transcript | Out-Null } catch { }
        Write-Host ''
        $restarting = $false
        if ($Script:RestartRequested) {
            & (Get-SystemTool 'shutdown.exe') /r /t 10 /c 'Restarting to finish installing Windows (Dual Boot)'
            $restarting = ($LASTEXITCODE -eq 0)
            if ($restarting) { Write-Host '   Restarting in 10 seconds...' -ForegroundColor Cyan; Start-Sleep -Seconds 3 }
            else { Write-Host '   Could not restart automatically - please restart the PC yourself.' -ForegroundColor Yellow }
        }
        if (-not $restarting) { Read-Host '   Press Enter to close' | Out-Null }
    }
}
