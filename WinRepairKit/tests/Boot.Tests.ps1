#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5' }
# Boot repair with mocked disks. Boot partitions are folders under TestDrive and
# bcdboot, bcdedit and bootsect are never started.

BeforeAll {
    . "$PSScriptRoot\..\payload\Repair.ps1" -NoMenu
    $script:LogFile = Join-Path $TestDrive 'test.log'
    $script:RealSmart = ${function:Get-SmartFailingDisk}

    # Stand-ins for the CIM disk cmdlets, which Pester cannot mock.
    function Get-Disk { param($Number)
        if ($null -ne $Number) { $script:Disks | Where-Object { $_.Number -eq $Number } } else { $script:Disks } }
    function Get-Partition { param($DriveLetter)
        if ($DriveLetter) { $script:Partitions | Where-Object { "$($_.DriveLetter)" -eq "$DriveLetter" } } else { $script:Partitions } }
    function Get-PhysicalDisk { $script:Physical }

    function New-Disk($Number, $Style, $Bus = 'SATA') { [pscustomobject]@{ Number = $Number; PartitionStyle = $Style; BusType = $Bus } }
    function New-Part($Disk, $Number, $Letter = 0, [switch]$Esp, [switch]$Active) {
        [pscustomobject]@{ DiskNumber = $Disk; PartitionNumber = $Number; DriveLetter = [char]$Letter; Size = 100MB
                           GptType = $(if ($Esp) { $script:EspType } else { '{basic}' }); IsActive = [bool]$Active }
    }
    function New-Folder { (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName }
    function New-File([string]$Path, [string]$Content) {
        New-Item -ItemType Directory -Path (Split-Path $Path) -Force | Out-Null
        Set-Content -LiteralPath $Path -Value $Content
    }

    $script:DualBoot = @'

Windows Boot Manager
--------------------
identifier              {9dea862c-5cdd-4e70-acc1-f32b344d4795}
device                  partition=S:
description             Windows Boot Manager
default                 {11111111-1111-1111-1111-111111111111}

Windows Boot Loader
-------------------
identifier              {11111111-1111-1111-1111-111111111111}
device                  partition=E:
path                    \Windows\system32\winload.efi
description             Windows 10
osdevice                partition=E:

Windows Boot Loader
-------------------
identifier              {22222222-2222-2222-2222-222222222222}
device                  partition=C:
path                    \Windows\system32\winload.efi
description             Windows 11
osdevice                partition=C:

Resume from Hibernate
---------------------
identifier              {33333333-3333-3333-3333-333333333333}
device                  partition=C:
path                    \Windows\system32\winresume.efi
description             Windows Resume Application
'@ -split "`r?`n"
}

Describe 'Boot repair' {
BeforeEach {
    Mock Write-Host {}
    Mock Get-SmartFailingDisk {}
    Mock Get-LockedDrive {}
    $script:Disks = @(New-Disk 0 'GPT')
    $script:Partitions = @((New-Part 0 1 -Esp), (New-Part 0 3 'C'))
    $script:Physical = @([pscustomobject]@{ DeviceId = '0'; FriendlyName = 'Disk'; HealthStatus = 'Healthy'; Size = 100GB; BusType = 'SATA' })
}

Context 'finding the boot partition' {
    It 'takes the ESP of the Windows disk on GPT without asking' {
        Mock Select-Item { throw 'should not ask' }
        (Select-BootPartition 'C:').Partition.PartitionNumber | Should -Be 1
    }

    It 'takes the active partition on MBR' {
        $script:Disks = @(New-Disk 0 'MBR')
        $script:Partitions = @((New-Part 0 1 -Active), (New-Part 0 2 'C'))
        $pick = Select-BootPartition 'C:'
        $pick.Style | Should -Be 'MBR'
        $pick.Partition.PartitionNumber | Should -Be 1
    }

    It 'stops when there is no ESP anywhere' {
        $script:Partitions = @(New-Part 0 3 'C')
        { Select-BootPartition 'C:' } | Should -Throw '*No EFI system partition*'
    }

    It 'asks before using an ESP on another disk, and stops on cancel' {
        $script:Disks = @((New-Disk 0 'GPT'), (New-Disk 1 'GPT'))
        $script:Partitions = @((New-Part 0 3 'C'), (New-Part 1 1 -Esp))
        Mock Select-Item { $null }
        { Select-BootPartition 'C:' } | Should -Throw '*Cancelled*'
        Should -Invoke Select-Item -Times 1 -Exactly
    }

    It 'never offers the ESP of a USB disk' {
        $script:Disks = @((New-Disk 0 'GPT'), (New-Disk 1 'GPT' 'USB'))
        $script:Partitions = @((New-Part 0 3 'C'), (New-Part 1 1 -Esp))
        { Select-BootPartition 'C:' } | Should -Throw '*No EFI system partition*'
    }
}

Context 'reading the BCD' {
    BeforeEach { $bcd = Join-Path (New-Folder) 'BCD'; Set-Content -LiteralPath $bcd 'store' }

    It 'finds the loader of each Windows and ignores resume entries' {
        $entries = @(ConvertFrom-BcdText $script:DualBoot)
        @(Get-BcdOsEntry $entries).Count | Should -Be 2
        (Get-BcdEntryForDrive $entries 'C:').Id | Should -Be '{22222222-2222-2222-2222-222222222222}'
    }

    It 'does not count the Recovery Environment as another system (<Where>)' -ForEach @(
        @{ Where = 'C:' }, @{ Where = '\Device\HarddiskVolume4' }
    ) {
        $winre = @"

Windows Boot Loader
-------------------
identifier              {44444444-4444-4444-4444-444444444444}
device                  ramdisk=[$Where]\Recovery\WindowsRE\Winre.wim,{55555555-5555-5555-5555-555555555555}
path                    \windows\system32\winload.efi
description             Windows Recovery Environment
osdevice                ramdisk=[$Where]\Recovery\WindowsRE\Winre.wim,{55555555-5555-5555-5555-555555555555}
"@ -split "`r?`n"
        $entries = @(ConvertFrom-BcdText (@($script:DualBoot) + $winre))
        @(Get-BcdOsEntry $entries).Description | Should -Be 'Windows 10', 'Windows 11'
    }

    It 'reports <State>' -ForEach @(
        @{ State = 'OK'; Code = 0; Drive = 'C:' }
        @{ State = 'NoEntry'; Code = 0; Drive = 'F:' }
        @{ State = 'Damaged'; Code = 1; Drive = 'C:' }
    ) {
        Mock Get-BcdText { [pscustomobject]@{ Code = $Code; Lines = $script:DualBoot } }
        (Get-BcdState $bcd $Drive).State | Should -Be $State
    }

    It 'reports Missing' {
        (Get-BcdState "$bcd.nothere" 'C:').State | Should -Be 'Missing'
    }

    It 'hands bcdedit a copy, not the store itself' {
        Mock Copy-Item {}
        Mock Remove-Item {}
        Mock New-Item {}
        # Stops right after the copy step, before bcdedit would run.
        { Get-BcdText $bcd } | Should -Throw
        Should -Invoke Copy-Item -Times 1 -Exactly -ParameterFilter { $Destination -ne $bcd }
    }
}

Context 'choosing bcdboot' {
    BeforeEach {
        $drive = New-Folder
        New-File "$drive\Windows\System32\bcdboot.exe" 'old'
        $sys = [pscustomobject]@{ Letter = 'S:' }
        Mock Get-PeArchitecture { 'x64' }
        Mock Get-KernelVersion { if ($Path -like "$drive*") { '6.1.7601.1' } else { '10.0.26100.1' } }
    }

    It 'uses the Windows 7 bcdboot without /f when the firmware mode matches' {
        $plan = @(Get-BcdbootPlan ([pscustomobject]@{ Drive = $drive }) $sys 'BIOS' 'BIOS' $null 'x64')
        $plan[0].Path | Should -BeLike "$drive*"
        $plan[0].Arguments | Should -Not -Contain '/f'
        $plan[1].Arguments | Should -Contain '/f'
    }

    It 'skips the Windows 7 bcdboot when the firmware mode differs or is unknown' -ForEach @(@{ Fw = 'UEFI' }, @{ Fw = 'Unknown' }) {
        $plan = @(Get-BcdbootPlan ([pscustomobject]@{ Drive = $drive }) $sys 'BIOS' $Fw $null 'x64')
        $plan.Path | Should -Not -BeLike "$drive*"
    }

    It 'passes the language and tries a bundled bcdboot last' {
        $kit = New-Folder
        New-File "$kit\bcdboot\amd64\bcdboot.exe" 'bundled'
        $script:KitRoot = $kit
        $plan = @(Get-BcdbootPlan ([pscustomobject]@{ Drive = $drive }) $sys 'UEFI' 'UEFI' 'de-DE' 'x64')
        $plan[-1].Path | Should -BeLike "$kit*"
        $plan[-1].Arguments | Should -Contain 'de-DE'
    }

    It 'skips a program of the other architecture' {
        Mock Get-PeArchitecture { if ($Path -like "$drive*") { 'x86' } else { 'x64' } }
        $plan = @(Get-BcdbootPlan ([pscustomobject]@{ Drive = $drive }) $sys 'BIOS' 'BIOS' $null 'x64')
        $plan.Path | Should -Not -BeLike "$drive*"
    }
}

Context 'repairing' {
    BeforeEach {
        $esp = New-Folder
        $rescue = New-Folder
        New-File "$esp\EFI\Microsoft\Boot\BCD" 'original-bcd'
        New-File "$esp\EFI\Microsoft\Boot\bootmgfw.efi" 'original-manager'
        $script:sys = [pscustomobject]@{ Letter = $esp; Style = 'GPT'; Bcd = "$esp\EFI\Microsoft\Boot\BCD"; Added = $false; DiskNumber = 0; PartitionNumber = 1 }
        $script:WindowsCache = @()
        Mock Select-Windows { [pscustomobject]@{ Drive = 'C:'; Family = '11'; Arch = 'x64'; Name = 'Windows 11' } }
        Mock Mount-SystemPartition { $script:sys }
        Mock Dismount-SystemPartition {}
        Mock Get-FirmwareMode { 'UEFI' }
        Mock Get-WindowsLocale {}
        Mock Get-BcdbootPlan { [pscustomobject]@{ Name = 'test bcdboot'; Path = 'bcdboot.exe'; Arguments = @('C:\Windows') } }
        Mock Get-BcdState { [pscustomobject]@{ State = 'OK'; Entries = @(ConvertFrom-BcdText $script:DualBoot) } }
        Mock Get-DataDrive { [pscustomobject]@{ Drive = $rescue; Label = 'RESCUE'; FreeGB = 10 } }
        Mock Confirm-Step { $true }
        Mock Invoke-Tool { 0 }
    }

    It 'saves the old boot files to RESCUE first' {
        Repair-BootFiles
        $saved = Get-ChildItem -LiteralPath $rescue -Recurse -Force -Filter BCD
        Get-Content -LiteralPath $saved.FullName | Should -Be 'original-bcd'
        Should -Invoke Invoke-Tool -Times 1 -Exactly
    }

    It 'sets a damaged BCD aside, only after asking, and builds a new one' {
        $script:runs = 0
        Mock Invoke-Tool {
            $script:runs++
            if (Test-Path -LiteralPath $script:sys.Bcd) { return 1 }
            Set-Content -LiteralPath $script:sys.Bcd 'new-bcd'
            return 0
        }
        Repair-BootFiles
        Get-Content -LiteralPath $script:sys.Bcd | Should -Be 'new-bcd'
        Should -Invoke Confirm-Step -ParameterFilter { $Question -match 'Set the old BCD aside' }
    }

    It 'does not blame a BCD that is <State> when bcdboot fails' -ForEach @(@{ State = 'OK' }, @{ State = 'NoEntry' }) {
        Mock Get-BcdState { [pscustomobject]@{ State = $State; Entries = @() } }
        Mock Invoke-Tool { 1 }
        Repair-BootFiles
        Should -Invoke Write-Host -Times 0 -ParameterFilter { "$Object" -match 'may be damaged' }
        Should -Invoke Confirm-Step -ParameterFilter { $Question -match 'Set the old BCD aside.*anyway' }
    }

    It 'says a damaged BCD may be the cause' {
        Mock Get-BcdState { [pscustomobject]@{ State = 'Damaged'; Entries = @() } }
        Mock Invoke-Tool { 1 }
        Repair-BootFiles
        Should -Invoke Write-Host -ParameterFilter { "$Object" -match 'may be damaged' }
        Should -Invoke Confirm-Step -ParameterFilter { $Question -eq 'Set the old BCD aside and build a new one?' }
    }

    It 'keeps the BCD when every attempt fails' {
        Mock Invoke-Tool { 1 }
        Repair-BootFiles
        Get-Content -LiteralPath $script:sys.Bcd | Should -Be 'original-bcd'
    }

    It 'keeps the BCD when the technician refuses to set it aside' {
        Mock Invoke-Tool { 1 }
        Mock Confirm-Step { $Question -notmatch 'aside' }
        Repair-BootFiles
        Get-Content -LiteralPath $script:sys.Bcd | Should -Be 'original-bcd'
        Should -Invoke Invoke-Tool -Times 1 -Exactly
    }

    It 'restores files a failed bcdboot had already overwritten' {
        Mock Invoke-Tool {
            Set-Content -LiteralPath "$($script:sys.Letter)\EFI\Microsoft\Boot\bootmgfw.efi" 'half-written'
            return 1
        }
        Repair-BootFiles
        Get-Content -LiteralPath "$esp\EFI\Microsoft\Boot\bootmgfw.efi" | Should -Be 'original-manager'
    }

    It 'puts the BCD back even without a backup' {
        Mock Get-DataDrive {}
        Mock Select-Item { $null }
        Mock Invoke-Tool { 1 }
        Repair-BootFiles
        Get-Content -LiteralPath $script:sys.Bcd | Should -Be 'original-bcd'
    }

    It 'changes nothing on a failing disk unless the technician insists' {
        $script:Physical[0].HealthStatus = 'Warning'
        Mock Confirm-Step { $Question -ne 'Repair anyway?' }
        Repair-BootFiles
        Should -Invoke Mount-SystemPartition -Times 0
        Should -Invoke Invoke-Tool -Times 0
    }

    It 'treats a SMART prediction as a failing disk' {
        Mock Get-SmartFailingDisk { 0 }
        @(Get-DiskHealthProblem @(0))[0] | Should -Match 'SMART'
    }

    It 'does nothing when Windows is hidden behind BitLocker' {
        Mock Select-Windows { $null }
        Repair-BootFiles
        Should -Invoke Mount-SystemPartition -Times 0
        Should -Invoke Invoke-Tool -Times 0
    }

    It 'never touches the BCD for XP' {
        Mock Select-Windows { [pscustomobject]@{ Drive = 'C:'; Family = 'XP'; Arch = 'x86'; Name = 'Windows XP' } }
        Mock Select-BootPartition {}
        Repair-BootFiles
        Set-SafeMode
        Should -Invoke Select-BootPartition -Times 0
        Should -Invoke Invoke-Tool -Times 0
        Get-Content -LiteralPath $script:sys.Bcd | Should -Be 'original-bcd'
    }

    It 'sets Safe Mode on the chosen Windows, not {default}, after a backup' {
        Mock Select-Item { $Items[0] }
        Set-SafeMode
        Should -Invoke Invoke-Tool -Times 1 -Exactly -ParameterFilter {
            $Arguments -contains '{22222222-2222-2222-2222-222222222222}' -and $Arguments -notcontains '{default}'
        }
        @(Get-ChildItem -LiteralPath $rescue -Recurse -Force -Filter BCD).Count | Should -Be 1
    }
}

Context 'Diagnose' {
    BeforeEach {
        Mock Write-Log {}
        Mock Get-FirmwareMode { 'UEFI' }
        Mock Dismount-SystemPartition {}
        Mock Mount-SystemPartition { [pscustomobject]@{ Bcd = 'unused' } }
    }

    It 'suggests unlocking a BitLocker drive' {
        Mock Get-LockedDrive { 'D:' }
        Mock Get-WindowsInstall {}
        Show-Diagnosis
        Should -Invoke Write-Log -ParameterFilter { $Text -match 'Option 2: unlock D:' }
    }

    It 'reports a damaged BCD' {
        Mock Get-BcdState { [pscustomobject]@{ State = 'Damaged'; Entries = @() } }
        $next = New-Object System.Collections.Generic.List[string]
        Test-BootSetup 'C:' $next
        $next | Should -Contain 'Option 5: rebuild the boot files.'
    }

    It 'checks another disk and says so when the Windows disk has no ESP' {
        $script:Disks = @((New-Disk 0 'GPT'), (New-Disk 1 'GPT'))
        $script:Partitions = @((New-Part 0 3 'C'), (New-Part 1 1 -Esp))
        Mock Get-BcdState { [pscustomobject]@{ State = 'OK'; Entries = @() } }
        $next = New-Object System.Collections.Generic.List[string]
        Test-BootSetup 'C:' $next
        $next.Count | Should -Be 0
        Should -Invoke Write-Log -ParameterFilter { $Text -match 'checked disk 1' }
    }
}

Context 'hidden boot files and SMART' {
    It 'backs up and restores hidden, read-only BIOS boot files' {
        $disk = New-Folder
        $sys = [pscustomobject]@{ Letter = $disk; Style = 'MBR'; Bcd = "$disk\Boot\BCD" }
        New-File "$disk\Boot\BCD" 'bcd'
        New-File "$disk\bootmgr" 'manager'
        foreach ($f in "$disk\Boot\BCD", "$disk\bootmgr") { [IO.File]::SetAttributes($f, 'Hidden, System, ReadOnly') }
        $saved = Backup-BootFiles $sys (New-Folder)
        foreach ($f in "$disk\Boot\BCD", "$disk\bootmgr") {
            [IO.File]::SetAttributes($f, 'Normal'); Set-Content -LiteralPath $f 'broken'; [IO.File]::SetAttributes($f, 'Hidden, ReadOnly')
        }
        Restore-BootFiles $saved $sys
        Get-Content -LiteralPath "$disk\Boot\BCD" -Force | Should -Be 'bcd'
        Get-Content -LiteralPath "$disk\bootmgr" -Force | Should -Be 'manager'
    }

    It 'matches a SMART prediction to its disk number, brackets and all' {
        Mock Get-CimInstance {
            if ($ClassName -eq 'Win32_DiskDrive') {
                [pscustomobject]@{ Index = 0; PNPDeviceID = 'SCSI\DISK&VEN_A\1' }
                [pscustomobject]@{ Index = 1; PNPDeviceID = 'SCSI\DISK&VEN_B[2]\2' }
            } else {
                [pscustomobject]@{ InstanceName = 'SCSI\Disk&Ven_B[2]\2_0'; PredictFailure = $true }
            }
        }
        & $script:RealSmart | Should -Be 1
    }
}

Context 'boot sector backup' {
    It 'reads the first 8 KB through CreateFileW' {
        $file = Join-Path $TestDrive 'sector.bin'
        $bytes = New-Object byte[] 8192
        $bytes[510] = 0x55; $bytes[511] = 0xAA
        [IO.File]::WriteAllBytes($file, $bytes)
        $read = Read-RawStart $file
        $read.Length | Should -Be 8192
        $read[511] | Should -Be 0xAA
    }
}
}
