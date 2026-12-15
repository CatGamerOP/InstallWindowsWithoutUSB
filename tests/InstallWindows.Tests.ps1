# Unit tests for the pure logic in InstallWindows.ps1 (no disks are touched).
# Run:  powershell -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -MaximumVersion 4.99.99; Invoke-Pester .\tests"
# Needs Pester 3.4 (ships with Windows) or 4.x. Pester 5 does not support this test syntax.

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $here '..\InstallWindows.ps1')

function New-TestCandidate {
    param([string]$Kind = 'Shrink', [int]$Speed = 2, [double]$MaxGB = 300, [bool]$IsWindows = $false,
          [bool]$Eligible = $true, [string]$Letter = 'D', [int]$Disk = 0, [int64]$Offset = 0,
          [bool]$IsOtherWindows = $false)
    $c = New-Candidate -Disk ([pscustomobject]@{ Number = $Disk; FriendlyName = 'Test'; PartitionStyle = 'GPT' }) `
        -Media ([pscustomobject]@{ Label = 'SSD'; Speed = $Speed }) -Kind $Kind
    $c.MaxBytes = [int64]($MaxGB * 1GB); $c.IsWindows = $IsWindows; $c.Eligible = $Eligible
    $c.Letter = $Letter; $c.Offset = $Offset; $c.IsOtherWindows = $IsOtherWindows
    return $c
}

Describe 'Get-SuggestedSizeGB' {
    It 'suggests 250 GB when plenty of space can be freed' { Get-SuggestedSizeGB (900GB) | Should Be 250 }
    It 'suggests everything available between 200 and 250 GB' { Get-SuggestedSizeGB (230GB + 500MB) | Should Be 230 }
    It 'suggests everything available below the recommended range' { Get-SuggestedSizeGB (120GB) | Should Be 120 }
    It 'accepts exactly the 70 GB minimum' { Get-SuggestedSizeGB (70GB) | Should Be 70 }
    It 'returns 0 below the 70 GB minimum' { Get-SuggestedSizeGB (69GB + 900MB) | Should Be 0 }
}

Describe 'Get-CapacityTier' {
    It 'gives 300 GB or more no extra credit (the suggestion never exceeds 250 GB)' { Get-CapacityTier (600GB) | Should Be 2 }
    It 'tier 2 from 200 GB' { Get-CapacityTier (200GB) | Should Be 2 }
    It 'tier 1 from 70 GB' { Get-CapacityTier (70GB) | Should Be 1 }
    It 'tier 0 below 70 GB' { Get-CapacityTier (69GB) | Should Be 0 }
}

Describe 'Get-RankedCandidates' {
    It 'prefers an SSD over a bigger HDD' {
        $hdd = New-TestCandidate -Speed 0 -MaxGB 900 -Letter 'E'
        $ssd = New-TestCandidate -Speed 2 -MaxGB 150 -Letter 'C' -IsWindows $true
        (Get-RankedCandidates @($hdd, $ssd))[0].Letter | Should Be 'C'
    }
    It 'prefers room for 200-300 GB over NVMe speed' {
        $nvmeSmall = New-TestCandidate -Speed 3 -MaxGB 100 -Letter 'C'
        $ssdBig    = New-TestCandidate -Speed 2 -MaxGB 400 -Letter 'D'
        (Get-RankedCandidates @($nvmeSmall, $ssdBig))[0].Letter | Should Be 'D'
    }
    It 'prefers NVMe when both have room' {
        $sata = New-TestCandidate -Speed 2 -MaxGB 400 -Letter 'D'
        $nvme = New-TestCandidate -Speed 3 -MaxGB 350 -Letter 'C' -IsWindows $true
        (Get-RankedCandidates @($sata, $nvme))[0].Letter | Should Be 'C'
    }
    It 'prefers existing unallocated space over shrinking' {
        $shrink = New-TestCandidate -Speed 3 -MaxGB 400 -Letter 'C'
        $free   = New-TestCandidate -Speed 3 -MaxGB 350 -Kind 'Unallocated' -Letter '-'
        (Get-RankedCandidates @($shrink, $free))[0].Kind | Should Be 'Unallocated'
    }
    It 'prefers leaving the running Windows volume alone when otherwise equal' {
        $win  = New-TestCandidate -Speed 3 -MaxGB 400 -Letter 'C' -IsWindows $true
        $data = New-TestCandidate -Speed 3 -MaxGB 350 -Letter 'D'
        (Get-RankedCandidates @($win, $data))[0].Letter | Should Be 'D'
    }
    It 'prefers unallocated space with room for 250 GB over shrinking Windows by more' {
        $win  = New-TestCandidate -Speed 3 -MaxGB 600 -Letter 'C' -IsWindows $true
        $free = New-TestCandidate -Speed 3 -MaxGB 250 -Kind 'Unallocated' -Letter '-'
        (Get-RankedCandidates @($win, $free))[0].Kind | Should Be 'Unallocated'
    }
    It 'prefers a data drive with room for 250 GB over a Windows drive with more room' {
        $win  = New-TestCandidate -Speed 3 -MaxGB 500 -Letter 'C' -IsWindows $true
        $data = New-TestCandidate -Speed 3 -MaxGB 260 -Letter 'D'
        (Get-RankedCandidates @($win, $data))[0].Letter | Should Be 'D'
    }
    It 'treats a drive with another Windows on it like the running Windows drive' {
        $other = New-TestCandidate -Speed 3 -MaxGB 500 -Letter 'E' -IsOtherWindows $true
        $data  = New-TestCandidate -Speed 3 -MaxGB 260 -Letter 'D'
        (Get-RankedCandidates @($other, $data))[0].Letter | Should Be 'D'
    }
    It 'puts ineligible volumes last' {
        $bad  = New-TestCandidate -Speed 3 -MaxGB 900 -Letter 'C' -Eligible $false
        $good = New-TestCandidate -Speed 0 -MaxGB 80 -Letter 'D'
        $r = Get-RankedCandidates @($bad, $good)
        $r[0].Letter | Should Be 'D'
        $r[1].Letter | Should Be 'C'
    }
}

Describe 'Get-ShrinkLayout' {
    $off = [int64]16MB + 1MB
    It 'shrinks by at least the requested size and keeps the end 1 MiB aligned' {
        $l = Get-ShrinkLayout $off (500GB + 123456) (250GB) (100GB)
        ($l.NewSize % 1MB) | Should Be 0
        ($l.ShrinkBy -ge 250GB) | Should Be $true
        ($l.NewPartOffset % 1MB) | Should Be 0
        $l.NewPartOffset | Should Be ($off + $l.NewSize)
        $l.NewPartSize | Should Be (250GB)
    }
    It 'refuses to go below the supported minimum' {
        { Get-ShrinkLayout $off (300GB) (250GB) (100GB) } | Should Throw
    }
}

Describe 'Get-FreeExtents' {
    $disk = [pscustomobject]@{ Size = [int64]1000GB; PartitionStyle = 'GPT' }
    It 'finds the gap between partitions and at the end of the disk' {
        $parts = @(
            [pscustomobject]@{ Offset = [int64]1MB;   Size = [int64]100MB },
            [pscustomobject]@{ Offset = [int64]200MB; Size = [int64]500GB },
            [pscustomobject]@{ Offset = [int64]700GB; Size = [int64]1GB }
        )
        $e = @(Get-FreeExtents $disk $parts)
        $big = @($e | Where-Object { $_.Size -ge 100GB })
        $big.Count | Should Be 2
        $big[0].Offset | Should Be ([int64]200MB + 500GB)
        $big[0].Size | Should Be ([int64]700GB - (200MB + 500GB))
        ($big[1].Offset + $big[1].Size) | Should Be ([int64]1000GB - 1MB)
    }
    It 'aligns extents to 1 MiB' {
        $parts = @([pscustomobject]@{ Offset = [int64]1MB; Size = [int64]100GB + 12345 })
        $e = @(Get-FreeExtents $disk $parts)
        ($e[0].Offset % 1MB) | Should Be 0
        ($e[0].Size % 1MB) | Should Be 0
    }
}

Describe 'Get-DiskProblem' {
    $gptDisk = [pscustomobject]@{ BusType = 'NVMe'; IsOffline = $false; IsReadOnly = $false; PartitionStyle = 'GPT' }
    It 'accepts a normal internal GPT disk' {
        Get-DiskProblem $gptDisk @([pscustomobject]@{ GptType = '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}'; MbrType = $null }) | Should BeNullOrEmpty
    }
    It 'rejects USB disks' {
        $usb = [pscustomobject]@{ BusType = 'USB'; IsOffline = $false; IsReadOnly = $false; PartitionStyle = 'GPT' }
        Get-DiskProblem $usb @() | Should Match 'USB'
    }
    It 'rejects dynamic GPT disks' {
        Get-DiskProblem $gptDisk @([pscustomobject]@{ GptType = '{5808C8AA-7E8F-42E0-85D2-E1E90434CFB3}'; MbrType = $null }) | Should Match 'Dynamic'
    }
    It 'rejects full MBR disks (BIOS PC)' {
        $Script:FirmwareType = 'Legacy'
        $mbr = [pscustomobject]@{ BusType = 'SATA'; IsOffline = $false; IsReadOnly = $false; PartitionStyle = 'MBR' }
        $p = 1..4 | ForEach-Object { [pscustomobject]@{ GptType = $null; MbrType = 7 } }
        Get-DiskProblem $mbr $p | Should Match '4 partitions'
        $Script:FirmwareType = [string]$env:firmware_type
    }
    It 'rejects an MBR disk on a UEFI PC' {
        $Script:FirmwareType = 'UEFI'
        $mbr = [pscustomobject]@{ BusType = 'NVMe'; IsOffline = $false; IsReadOnly = $false; PartitionStyle = 'MBR' }
        Get-DiskProblem $mbr @([pscustomobject]@{ GptType = $null; MbrType = 7 }) | Should Match 'needs a GPT disk'
        $Script:FirmwareType = [string]$env:firmware_type
    }
    It 'rejects a GPT disk on a BIOS PC' {
        $Script:FirmwareType = 'Legacy'
        Get-DiskProblem $gptDisk @() | Should Match 'needs an MBR disk'
        $Script:FirmwareType = [string]$env:firmware_type
    }
}

Describe 'Get-DiskProblem (MBR details from the diskpart way)' {
    It 'refuses a disk with an extended partition, although the container is not listed' {
        $Script:FirmwareType = 'Legacy'
        $mbr = [pscustomobject]@{ BusType = 'SATA'; IsOffline = $false; IsReadOnly = $false; PartitionStyle = 'MBR'; HasExtended = $true; PrimarySlotsUsed = 2 }
        $p = 1..2 | ForEach-Object { [pscustomobject]@{ GptType = $null; MbrType = 7 } }
        Get-DiskProblem $mbr $p | Should Match 'extended partition'
        $Script:FirmwareType = [string]$env:firmware_type
    }
    It 'counts used slots of the partition table, not partitions' {
        $Script:FirmwareType = 'Legacy'
        $mbr = [pscustomobject]@{ BusType = 'SATA'; IsOffline = $false; IsReadOnly = $false; PartitionStyle = 'MBR'; HasExtended = $false; PrimarySlotsUsed = 4 }
        Get-DiskProblem $mbr @([pscustomobject]@{ GptType = $null; MbrType = 7 }) | Should Match '4 partitions'
        $Script:FirmwareType = [string]$env:firmware_type
    }
}

Describe 'Show-WrongStyleTargets' {
    It 'says which partitions were left out and how to fix it' {
        Mock Write-Info { }
        Mock Write-PartitionStyleHelp { }
        $Script:WrongStyleTargets = @([pscustomobject]@{ Letter = 'G'; Style = 'MBR'; Reason = 'MBR disk - test' })
        Show-WrongStyleTargets
        Assert-MockCalled Write-Info -Times 1 -Exactly -Scope It -ParameterFilter { $Text -match '^G: is not offered' }
        Assert-MockCalled Write-PartitionStyleHelp -Times 1 -Exactly -Scope It
        $Script:WrongStyleTargets = @()
    }
    It 'is silent when nothing was left out' {
        Mock Write-Info { }
        $Script:WrongStyleTargets = @()
        Show-WrongStyleTargets
        Assert-MockCalled Write-Info -Times 0 -Exactly -Scope It
    }
}

Describe 'Invoke-CreateDualBoot (shrink path, all disk access mocked)' {
    $cand = New-TestCandidate -Kind 'Shrink' -MaxGB 300 -Letter 'E' -Disk 0 -Offset ([int64]1GB)
    $cand.PartitionNumber = 4; $cand.Size = [int64]500GB; $cand.DiskId = ''
    function Set-Mocks {
        $Script:FakeSize = [int64]500GB
        Mock Update-ToolDiskInfo { }
        Mock Get-ToolDisk { [pscustomobject]@{ Number = 0; UniqueId = ''; Size = [int64]1000GB; PartitionStyle = 'GPT' } }
        Mock Get-ToolPartition { [pscustomobject]@{ DiskNumber = 0; PartitionNumber = 4; Offset = [int64]1GB; Size = $Script:FakeSize; DriveLetter = 'E' } }
        Mock Get-ToolPartitions { @([pscustomobject]@{ DiskNumber = 0; PartitionNumber = 4; Offset = [int64]1GB; Size = $Script:FakeSize; DriveLetter = 'E' }) }
        Mock Get-BitLockerState { $null }
        Mock Get-ToolVolume { [pscustomobject]@{ SizeRemaining = [int64]400GB } }
        Mock Get-ShrinkMinimum { [int64]50GB }
        Mock Get-SystemDiskNumber { 1 }
        Mock Resize-ToolPartition { $Script:FakeSize = $NewSize }
        Mock Remove-NewPartition { $true }
        Mock Start-Sleep { }
        foreach ($w in 'Write-Step', 'Write-Info', 'Write-Good', 'Write-Caution', 'Write-Failure', 'Write-StoppedWhileChanging') { Mock $w { } }
    }
    It 'returns the new letter and does not report a stop' {
        Set-Mocks
        Mock New-DualBootVolume { [pscustomobject]@{ DriveLetter = 'Z' } }
        Invoke-CreateDualBoot $cand 200 | Should Be 'Z'
        Assert-MockCalled Resize-ToolPartition -Times 1 -Exactly -Scope It -ParameterFilter { $NewSize -eq 300GB }
        Assert-MockCalled Write-StoppedWhileChanging -Times 0 -Exactly -Scope It
    }
    It 'gives the space back when creating fails, and does not report a stop' {
        Set-Mocks
        Mock New-DualBootVolume { throw 'create failed' }
        { Invoke-CreateDualBoot $cand 200 } | Should Throw 'create failed'
        Assert-MockCalled Resize-ToolPartition -Times 1 -Exactly -Scope It -ParameterFilter { $NewSize -eq 500GB }
        Assert-MockCalled Write-StoppedWhileChanging -Times 0 -Exactly -Scope It
    }
    It 'tries the shrink twice, then fails without reporting a stop' {
        Set-Mocks
        Mock Resize-ToolPartition { throw 'shrink failed' }
        Mock New-DualBootVolume { [pscustomobject]@{ DriveLetter = 'Z' } }
        { Invoke-CreateDualBoot $cand 200 } | Should Throw 'shrink failed'
        Assert-MockCalled Resize-ToolPartition -Times 2 -Exactly -Scope It
        Assert-MockCalled New-DualBootVolume -Times 0 -Exactly -Scope It
        Assert-MockCalled Write-StoppedWhileChanging -Times 0 -Exactly -Scope It
    }
}

Describe 'Expand-IsoWith7Zip on 32-bit Windows' {
    It 'says clearly that the included 7-Zip is 64-bit, before touching anything' {
        Mock Test-Path { $true }
        Mock Get-HostArchitecture { 'x86' }
        Mock Get-Item { throw 'must not get this far' }
        { Expand-IsoWith7Zip ([pscustomobject]@{ IsoPath = 'X:\test.iso'; TempDir = $null; Root = $null }) } | Should Throw '64-bit'
        Assert-MockCalled Get-Item -Times 0 -Exactly -Scope It
    }
}

Describe 'Expand-IsoWith7Zip needs its own 7z.dll' {
    It 'refuses to run 7z.exe without the 7z.dll next to it' {
        Mock Test-Path { $LiteralPath -notlike '*7z.dll' }
        Mock Get-Item { throw 'must not get this far' }
        { Expand-IsoWith7Zip ([pscustomobject]@{ IsoPath = 'X:\test.iso'; TempDir = $null; Root = $null }) } | Should Throw '7z.dll was not found'
        Assert-MockCalled Get-Item -Times 0 -Exactly -Scope It
    }
}

Describe 'Get-CdRomLetterOf' {
    It 'ignores a device path that is not a CD-ROM' { Get-CdRomLetterOf '\\.\PhysicalDrive1' | Should BeNullOrEmpty }
    It 'ignores an empty device path' { Get-CdRomLetterOf '' | Should BeNullOrEmpty }
}

Describe 'Get-PartitionStyleProblem' {
    It 'accepts GPT on UEFI' { $Script:FirmwareType = 'UEFI'; Get-PartitionStyleProblem 'GPT' | Should BeNullOrEmpty }
    It 'accepts MBR on BIOS' { $Script:FirmwareType = 'Legacy'; Get-PartitionStyleProblem 'MBR' | Should BeNullOrEmpty }
    It 'does not guess when the firmware type is unknown' { $Script:FirmwareType = ''; Get-PartitionStyleProblem 'MBR' | Should BeNullOrEmpty }
    $Script:FirmwareType = [string]$env:firmware_type
}

Describe 'Get-KeepFreeBytes' {
    It 'keeps 10% of a mid-size data volume' { Get-KeepFreeBytes (300GB) $false | Should Be (30GB) }
    It 'never asks more than 50 GB as the share (1 TB volume)' { Get-KeepFreeBytes (1000GB) $false | Should Be (50GB) }
    It 'keeps at least 40 GB on a Windows volume' { Get-KeepFreeBytes (150GB) $true | Should Be (40GB) }
    It 'keeps at least 20 GB on a small data volume' { Get-KeepFreeBytes (100GB) $false | Should Be (20GB) }
}

Describe 'Get-DefaultEditionIndex' {
    It 'picks Pro when present' {
        $imgs = @(
            [pscustomobject]@{ ImageIndex = 1; ImageName = 'Windows 11 Home' },
            [pscustomobject]@{ ImageIndex = 5; ImageName = 'Windows 11 Pro N' },
            [pscustomobject]@{ ImageIndex = 6; ImageName = 'Windows 11 Pro' }
        )
        Get-DefaultEditionIndex $imgs | Should Be 6
    }
    It 'falls back to the first image' {
        Get-DefaultEditionIndex @([pscustomobject]@{ ImageIndex = 1; ImageName = 'Custom' }) | Should Be 1
    }
}

Describe 'Get-PartitionLetter' {
    It 'returns null for a partition without a letter' { Get-PartitionLetter ([pscustomobject]@{ DriveLetter = [char]0 }) | Should BeNullOrEmpty }
    It 'returns the upper-case letter' { Get-PartitionLetter ([pscustomobject]@{ DriveLetter = [char]'d' }) | Should Be 'D' }
}

Describe 'Find-InstallImage' {
    function New-Source([string]$Root) {
        [pscustomobject]@{ Root = $Root; ImageFile = $null; SwmPattern = $null; Unattend = $null; OemDir = $null }
    }
    It 'finds sources\install.esd and autounattend.xml' {
        $root = Join-Path $TestDrive 'plain'
        New-Item -ItemType Directory -Path (Join-Path $root 'sources') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $root 'sources\install.esd') -Value 'x'
        Set-Content -LiteralPath (Join-Path $root 'autounattend.xml') -Value '<x/>'
        $s = New-Source $root; Find-InstallImage $s
        $s.ImageFile | Should Be (Join-Path $root 'sources\install.esd')
        $s.Unattend | Should Be (Join-Path $root 'autounattend.xml')
        $s.SwmPattern | Should BeNullOrEmpty
    }
    It 'finds split images and sets the /SWMFile pattern' {
        $root = Join-Path $TestDrive 'split'
        New-Item -ItemType Directory -Path (Join-Path $root 'sources') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $root 'sources\install.swm') -Value 'x'
        Set-Content -LiteralPath (Join-Path $root 'sources\install2.swm') -Value 'x'
        $s = New-Source $root; Find-InstallImage $s
        $s.ImageFile | Should Be (Join-Path $root 'sources\install.swm')
        $s.SwmPattern | Should Be (Join-Path $root 'sources\install*.swm')
    }
    It 'finds the image and $OEM$ folder of a dual-architecture ISO' {
        $root = Join-Path $TestDrive 'dual'
        New-Item -ItemType Directory -Path (Join-Path $root 'x64\sources\$OEM$\$$') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $root 'x86\sources') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $root 'x64\sources\install.wim') -Value 'x'
        Set-Content -LiteralPath (Join-Path $root 'x86\sources\install.wim') -Value 'x'
        $s = New-Source $root; Find-InstallImage $s
        $s.ImageFile | Should Be (Join-Path $root 'x64\sources\install.wim')
        $s.OemDir | Should Be (Join-Path $root 'x64\sources\$OEM$')
    }
    It 'finds nothing in a non-Windows ISO' {
        $root = Join-Path $TestDrive 'other'
        New-Item -ItemType Directory -Path $root -Force | Out-Null
        $s = New-Source $root; Find-InstallImage $s
        $s.ImageFile | Should BeNullOrEmpty
    }
}

Describe 'Test-EditionCompatibility' {
    It 'blocks an image for another processor type' {
        $other = if ((Get-HostArchitecture) -eq 'ARM64') { 'x64' } else { 'ARM64' }
        { Test-EditionCompatibility $other 26100 1742 } | Should Throw
    }
    It 'does not judge images without Windows metadata (build 0)' {
        { Test-EditionCompatibility 'x86' 0 0 } | Should Not Throw
    }
    It 'accepts a current image for this processor' {
        Test-EditionCompatibility (Get-HostArchitecture) 26200 1 | Should Be $true
    }
}

Describe 'ConvertTo-Choice' {
    It 'accepts a number in the list' { ConvertTo-Choice '3' 5 | Should Be 3 }
    It 'accepts surrounding spaces' { ConvertTo-Choice ' 2 ' 5 | Should Be 2 }
    It 'rejects 0 and numbers past the end' {
        ConvertTo-Choice '0' 5 | Should Be 0
        ConvertTo-Choice '6' 5 | Should Be 0
    }
    It 'rejects very long numbers without throwing' { ConvertTo-Choice '99999999999999999999' 5 | Should Be 0 }
    It 'rejects text' {
        ConvertTo-Choice 'abc' 5 | Should Be 0
        ConvertTo-Choice '' 5 | Should Be 0
    }
}

Describe 'Install target helpers' {
    $gpt = [pscustomobject]@{ PartitionStyle = 'GPT' }
    $mbr = [pscustomobject]@{ PartitionStyle = 'MBR' }
    It 'accepts basic data and MBR NTFS/FAT partitions as targets' {
        Test-TargetPartitionType $gpt ([pscustomobject]@{ GptType = '{EBD0A0A2-B9E5-4433-87C0-68B6B72699C7}'; MbrType = $null }) | Should Be $true
        Test-TargetPartitionType $mbr ([pscustomobject]@{ GptType = $null; MbrType = 0x0C }) | Should Be $true
        Test-TargetPartitionType $mbr ([pscustomobject]@{ GptType = $null; MbrType = 0x07 }) | Should Be $true
    }
    It 'rejects recovery partitions' {
        Test-TargetPartitionType $gpt ([pscustomobject]@{ GptType = '{de94bba4-06d1-4d40-a16a-bfd50179d6ac}'; MbrType = $null }) | Should Be $false
        Test-TargetPartitionType $mbr ([pscustomobject]@{ GptType = $null; MbrType = 0x27 }) | Should Be $false
    }
    It 'recognizes recovery and vendor volume labels' {
        foreach ($l in @('Recovery', 'RECOVERY', 'Windows RE tools', 'Restore', 'Image', 'LENOVO_PART', 'OEM')) {
            ($l -match $Script:RecoveryLabelPattern) | Should Be $true
        }
        foreach ($l in @('Dual Boot', 'Data', 'Games', 'Backup', '')) {
            ($l -match $Script:RecoveryLabelPattern) | Should Be $false
        }
    }
    It 'reads the drive letter of a path' {
        Get-DriveLetterOf 'd:\isos\win11.iso' | Should Be 'D'
        Get-DriveLetterOf '\\server\share\win11.iso' | Should Be ''
        Get-DriveLetterOf $null | Should Be ''
    }
    It 'tags targets by what would happen to them' {
        $base = @{ IsDualBoot = $false; BitLocker = $false; FileSystem = 'NTFS'; HasWindows = $false; Readable = $true; FileCount = 0 }
        Get-TargetTag ([pscustomobject]$base) | Should Be 'empty'
        $t = $base.Clone(); $t.IsDualBoot = $true
        Get-TargetTag ([pscustomobject]$t) | Should Be '"Dual Boot", empty'
        $t = $base.Clone(); $t.FileCount = 3
        Get-TargetTag ([pscustomobject]$t) | Should Match 'has files - will be formatted'
        $t = $base.Clone(); $t.Readable = $false; $t.FileCount = -1
        Get-TargetTag ([pscustomobject]$t) | Should Match 'unreadable'
        $t = $base.Clone(); $t.FileSystem = ''
        Get-TargetTag ([pscustomobject]$t) | Should Match 'unformatted - will be formatted'
        $t = $base.Clone(); $t.HasWindows = $true
        Get-TargetTag ([pscustomobject]$t) | Should Match 'contains Windows'
        $t = $base.Clone(); $t.BitLocker = $true
        Get-TargetTag ([pscustomobject]$t) | Should Match 'BitLocker'
    }
}

Describe 'Confirm-NoHibernatedWindows' {
    It 'does not ask when no Windows is hibernated' {
        Mock Read-YesNo { $false }
        Confirm-NoHibernatedWindows @() | Should Be $true
        Assert-MockCalled Read-YesNo -Times 0 -Exactly -Scope It
    }
    It 'stops when the user declines' {
        Mock Read-YesNo { $false }
        Mock Write-Caution { }
        Mock Write-Info { }
        $Script:HibernationAcknowledged = $false
        Confirm-NoHibernatedWindows @('E') | Should Be $false
    }
    It 'asks only once per run' {
        Mock Read-YesNo { $true }
        Mock Write-Caution { }
        Mock Write-Info { }
        $Script:HibernationAcknowledged = $false
        Confirm-NoHibernatedWindows @('E') | Should Be $true
        Confirm-NoHibernatedWindows @('E') | Should Be $true
        Assert-MockCalled Read-YesNo -Times 1 -Exactly -Scope It
        $Script:HibernationAcknowledged = $false
    }
}

Describe 'Get-InstallPlan' {
    It 'needs no checks for the not-yet-created partition of a dry run' {
        $p = Get-InstallPlan '?' $null $null
        $p.Letter | Should Be '?'
        $p.NeedsFormat | Should Be $false
    }
    It 'refuses the running Windows drive' {
        Mock Write-Failure { }
        Get-InstallPlan $env:SystemDrive.TrimEnd(':') $null $null | Should BeNullOrEmpty
    }
}

Describe 'diskpart output parsing' {
    $banner = "`r`nMicrosoft DiskPart version 10.0.26100.1150`r`n`r`nCopyright (C) Microsoft Corporation.`r`nOn computer: PC`r`n`r`n"
    It 'reads the MB figure of shrink querymax' {
        $out = $banner + "Volume 1 is the selected volume.`r`n`r`nThe maximum number of reclaimable bytes is:   48 GB (49152 MB)`r`n`r`nLeaving DiskPart...`r`n"
        ConvertFrom-DiskpartQueryMax $out | Should Be 49152
    }
    It 'reads it in another language too (digits only)' {
        ConvertFrom-DiskpartQueryMax ($banner + "Maximale Anzahl: 155 GB (158720 MB)`r`n") | Should Be 158720
    }
    It 'refuses an answer that is not there exactly once' {
        ConvertFrom-DiskpartQueryMax ($banner + "You may not shrink OEM, ESP, or recovery partitions.`r`n") | Should BeNullOrEmpty
        ConvertFrom-DiskpartQueryMax ($banner + "a: 1 GB (1024 MB)`r`nb: 2 GB (2048 MB)`r`n") | Should BeNullOrEmpty
    }
    It 'reads the offset of detail partition (GPT)' {
        $out = $banner + "Disk 0 is now the selected disk.`r`n`r`nPartition 4 is now the selected partition.`r`n`r`nPartition 4`r`n" +
            "Type    : ebd0a0a2-b9e5-4433-87c0-68b6b72699c7`r`nHidden  : No`r`nRequired: No`r`nAttrib  : 0000000000000000`r`n" +
            "Offset in Bytes: 1074790400`r`n`r`n  Volume ###  Ltr  Label        Fs     Type        Size     Status     Info`r`n" +
            "  ----------  ---  -----------  -----  ----------  -------  ---------  --------`r`n* Volume 1     E   Data         NTFS   Partition    100 GB  Healthy`r`n"
        ConvertFrom-DiskpartOffset $out | Should Be 1074790400
    }
    It 'reads the offset of detail partition (MBR, numeric type)' {
        $out = $banner + "Partition 1`r`nType  : 07`r`nHidden: No`r`nActive: Yes`r`nOffset in Bytes: 1048576`r`n`r`nThere is no volume associated with this partition.`r`n"
        ConvertFrom-DiskpartOffset $out | Should Be 1048576
    }
}

Describe 'Invoke-Diskpart guard' {
    It 'refuses commands that are not on the list' {
        Mock Get-SystemTool { throw 'diskpart must not run in tests' }
        { Invoke-Diskpart @('select disk 0', 'clean') } | Should Throw 'refusing'
    }
    It 'refuses a command with a line break in it' {
        Mock Get-SystemTool { throw 'diskpart must not run in tests' }
        { Invoke-Diskpart @("select volume E`r`nclean") } | Should Throw 'refusing'
    }
    It 'refuses changes in a dry run' {
        Mock Get-SystemTool { throw 'diskpart must not run in tests' }
        $DryRun = $true
        { Invoke-Diskpart @('select volume E', 'shrink desired=1 minimum=1') } | Should Throw 'dry run'
    }
}

Describe 'Resize-ToolPartition (diskpart)' {
    It 'shrinks by whole MB, rounding the shrink up' {
        $Script:Backend = 'Diskpart'
        Mock Invoke-Diskpart { [pscustomobject]@{ ExitCode = 0; Output = '' } }
        Mock Get-ToolPartitionByLetter { [pscustomobject]@{ DiskNumber = 0; PartitionNumber = 4; Size = [int64]100GB } }
        Resize-ToolPartition 0 4 'E' (100GB - 1.5MB)
        Assert-MockCalled Invoke-Diskpart -Times 1 -Exactly -Scope It -ParameterFilter {
            $Commands[0] -eq 'select volume E' -and $Commands[1] -eq 'shrink desired=2 minimum=2' }
        $Script:Backend = 'Storage'
    }
    It 'grows by whole MB, rounding down' {
        $Script:Backend = 'Diskpart'
        Mock Invoke-Diskpart { [pscustomobject]@{ ExitCode = 0; Output = '' } }
        Mock Get-ToolPartitionByLetter { [pscustomobject]@{ DiskNumber = 0; PartitionNumber = 4; Size = [int64](100GB - 1.5MB) } }
        Resize-ToolPartition 0 4 'E' (100GB)
        Assert-MockCalled Invoke-Diskpart -Times 1 -Exactly -Scope It -ParameterFilter { $Commands[1] -eq 'extend size=1' }
        $Script:Backend = 'Storage'
    }
    It 'reports a diskpart failure' {
        $Script:Backend = 'Diskpart'
        Mock Invoke-Diskpart { [pscustomobject]@{ ExitCode = -2147211916; Output = 'The specified shrink size is too large.' } }
        Mock Get-ToolPartitionByLetter { [pscustomobject]@{ DiskNumber = 0; PartitionNumber = 4; Size = [int64]100GB } }
        { Resize-ToolPartition 0 4 'E' (50GB) } | Should Throw 'try a smaller size'
        $Script:Backend = 'Storage'
    }
}

Describe 'Resize-ToolPartition safety' {
    It 'refuses when the letter now points to another partition' {
        $Script:Backend = 'Diskpart'
        Mock Invoke-Diskpart { [pscustomobject]@{ ExitCode = 0; Output = '' } }
        Mock Get-ToolPartitionByLetter { [pscustomobject]@{ DiskNumber = 0; PartitionNumber = 5; Size = [int64]100GB } }
        { Resize-ToolPartition 0 4 'E' (50GB) } | Should Throw 'no longer'
        Assert-MockCalled Invoke-Diskpart -Times 0 -Exactly -Scope It
        $Script:Backend = 'Storage'
    }
    It 'does nothing when the size is already right' {
        $Script:Backend = 'Diskpart'
        Mock Invoke-Diskpart { [pscustomobject]@{ ExitCode = 0; Output = '' } }
        Mock Get-ToolPartitionByLetter { [pscustomobject]@{ DiskNumber = 0; PartitionNumber = 4; Size = [int64]100GB } }
        Resize-ToolPartition 0 4 'E' (100GB)
        Assert-MockCalled Invoke-Diskpart -Times 0 -Exactly -Scope It
        $Script:Backend = 'Storage'
    }
}

Describe 'Get-BlockerAdvice' {
    It 'explains the NTFS change journal' {
        $a = Get-BlockerAdvice '\$Extend\$UsnJrnl:$J:$DATA' 'E'
        $a[0] | Should Match 'change journal'
        $a[1] | Should Match 'fsutil usn deletejournal /n E:'
    }
    It 'explains the page file' { (Get-BlockerAdvice '\pagefile.sys' 'C')[0] | Should Be 'the page file' }
    It 'names unknown files as they are' { (Get-BlockerAdvice '\Games\big.pak' 'F')[0] | Should Be '\Games\big.pak' }
}

Describe 'ConvertTo-ArgumentString' {
    It 'escapes embedded quotes' { ConvertTo-ArgumentString @('a "b"') | Should Be '"a \"b\""' }
    It 'leaves simple arguments alone' { ConvertTo-ArgumentString @('/Apply-Image', '/ApplyDir:X:\') | Should Be '/Apply-Image /ApplyDir:X:\' }
    It 'quotes arguments with spaces and doubles trailing backslashes' {
        ConvertTo-ArgumentString @('C:\my folder\') | Should Be '"C:\my folder\\"'
    }
}
