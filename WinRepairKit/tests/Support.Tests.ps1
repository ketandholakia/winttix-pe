#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5' }
# The support table and the repairs that obey it. Every tool and disk function
# is mocked; "drives" are folders under TestDrive.

BeforeAll {
    . "$PSScriptRoot\..\payload\Repair.ps1" -NoMenu
    $script:LogFile = Join-Path $TestDrive 'test.log'

    function New-Windows([string]$Family, [string]$Arch = 'x64', [string]$Drive = 'C:') {
        [pscustomobject]@{ Family = $Family; Arch = $Arch; Drive = $Drive; Name = "Windows $Family $Arch"
                           Source = 'registry'; FreeGB = 50; SizeGB = 100 }
    }
}

Describe 'Support' {
BeforeEach {
    Mock Write-Host {}
    Mock Invoke-Tool { 0 }
    Mock Confirm-Step { $true }
    Mock Mount-SystemPartition { throw 'should not be reached' }
    Mock Dismount-SystemPartition {}
    Mock Get-DataDrive {}
    Mock Get-LockedDrive {}
    Mock Get-SmartFailingDisk {}
    Mock Confirm-DriveHealth { $true }
    Mock Select-BootPartition { throw 'should not be reached' }
    Mock Get-InstallLanguage { 'en-US' }
    Mock Find-RepairSource { [pscustomobject]@{ Match = $null; Rejected = @(); Mounted = @() } }
}

Describe 'Get-RepairSupport' {
    It '<Family> allows only rescue, disk check and logs' -ForEach @(
        @{ Family = 'XP' }, @{ Family = 'Vista' }, @{ Family = 'Server' }, @{ Family = 'Unknown' }
    ) {
        $win = New-Windows $Family
        foreach ($r in 'Rescue', 'DiskCheck', 'SaveLogs') { (Get-RepairSupport $r $win 'x64').Allowed | Should -BeTrue }
        foreach ($r in 'BootRepair', 'UndoPending', 'RemoveUpdate', 'SystemFiles', 'SafeMode') {
            $support = Get-RepairSupport $r $win 'x64'
            $support.Allowed | Should -BeFalse
            $support.Reason | Should -Not -BeNullOrEmpty
        }
    }

    It 'allows every repair on 64-bit Windows <Family>' -ForEach @(
        @{ Family = '11' }, @{ Family = '10' }, @{ Family = '8.1' }
    ) {
        foreach ($r in $script:SupportTable.Keys) { (Get-RepairSupport $r (New-Windows $Family) 'x64').Allowed | Should -BeTrue }
    }

    It 'gives 64-bit Windows <Family> SFC only and no DISM repairs' -ForEach @(@{ Family = '7' }, @{ Family = '8' }) {
        $win = New-Windows $Family
        (Get-RepairSupport 'SystemFiles' $win 'x64').SfcOnly | Should -BeTrue
        (Get-RepairSupport 'RemoveUpdate' $win 'x64').Allowed | Should -BeFalse
        (Get-RepairSupport 'UndoPending' $win 'x64').Allowed | Should -BeFalse
        (Get-RepairSupport 'BootRepair' $win 'x64').Allowed | Should -BeTrue
    }

    It 'sends DISM repairs for 32-bit Windows to the 32-bit image' {
        $win = New-Windows '10' 'x86'
        (Get-RepairSupport 'SystemFiles' $win 'x64').Reason | Should -Match '32-bit boot image'
        (Get-RepairSupport 'SystemFiles' $win 'x86').Allowed | Should -BeTrue
        (Get-RepairSupport 'BootRepair' $win 'x64').Allowed | Should -BeTrue
    }

    It 'blocks repairs on ARM64 but not file rescue' {
        $win = New-Windows '11' 'ARM64'
        (Get-RepairSupport 'BootRepair' $win 'x64').Allowed | Should -BeFalse
        (Get-RepairSupport 'Rescue' $win 'x64').Allowed | Should -BeTrue
    }
}

Describe 'Repairs on XP and Vista' {
    It '<Command> touches nothing on <Family>' -ForEach @(
        foreach ($f in 'XP', 'Vista') {
            foreach ($c in 'Repair-BootFiles', 'Set-SafeMode', 'Undo-PendingUpdate', 'Remove-RecentUpdate', 'Repair-SystemFiles') {
                @{ Command = $c; Family = $f }
            }
        }
    ) {
        Mock Select-Windows { New-Windows $Family 'x86' }
        Mock Get-WindowsPackage {}
        & $Command
        Should -Invoke Mount-SystemPartition -Times 0
        Should -Invoke Invoke-Tool -Times 0
        Should -Invoke Get-WindowsPackage -Times 0
    }
}

Describe 'Repair-SystemFiles' {
    BeforeEach { $drive = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName }

    It 'writes nothing when the technician says no' {
        Mock Select-Windows { New-Windows '11' 'x64' $drive }
        Mock Confirm-Step { $false }
        Mock New-Item {}
        Repair-SystemFiles
        Should -Invoke New-Item -Times 0
        Should -Invoke Invoke-Tool -Times 0
    }

    It 'runs only SFC on 64-bit Windows 7' {
        Mock Select-Windows { New-Windows '7' 'x64' $drive }
        Mock Get-PeHostArchitecture { 'x64' }
        Repair-SystemFiles
        Should -Invoke Invoke-Tool -Times 1 -Exactly
        Should -Invoke Invoke-Tool -Times 1 -Exactly -ParameterFilter { $Exe -eq 'sfc.exe' }
        Test-Path -LiteralPath "$drive\RepairKitScratch" | Should -BeFalse
    }

    It 'runs DISM then SFC on Windows 11 and removes its scratch folder' {
        Mock Select-Windows { New-Windows '11' 'x64' $drive }
        Mock Get-PeHostArchitecture { 'x64' }
        Repair-SystemFiles
        Should -Invoke Invoke-Tool -Times 2 -Exactly -ParameterFilter { $Exe -eq 'dism.exe' }
        Should -Invoke Invoke-Tool -Times 0 -ParameterFilter { "$Arguments" -match '/Source:' }
        Should -Invoke Invoke-Tool -Times 1 -Exactly -ParameterFilter { $Exe -eq 'sfc.exe' }
        Test-Path -LiteralPath "$drive\RepairKitScratch" | Should -BeFalse
    }
}

Describe 'Copy-UserFiles' {
    It 'copies <Folder>' -ForEach @(
        @{ Folder = 'Users'; Excluded = 'AppData' }
        @{ Folder = 'Documents and Settings'; Excluded = 'Application Data' }
    ) {
        $drive = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName
        New-Item -ItemType Directory -Path "$drive\$Folder" | Out-Null
        Mock Select-Windows { New-Windows 'XP' 'x86' $drive }
        Mock Get-DataDrive { [pscustomobject]@{ Drive = 'Z:'; Label = 'RESCUE'; SizeGB = 10; FreeGB = 9 } }
        Mock Select-Item { $Items[0] }
        Mock Confirm-Step { $false }
        Copy-UserFiles
        Should -Invoke Invoke-Tool -Times 1 -Exactly -ParameterFilter {
            $Arguments[0] -eq "$drive\$Folder" -and $Arguments -contains '/XD' -and $Arguments -contains $Excluded
        }
    }
}

Describe 'Show-Diagnosis' {
    BeforeEach {
        # A stand-in function: Pester cannot mock the CIM cmdlet itself.
        function Get-PhysicalDisk { [pscustomobject]@{ FriendlyName = 'Disk'; Size = 100GB; BusType = 'SATA'; HealthStatus = 'Healthy' } }
        Mock Get-FirmwareMode { 'BIOS' }
        Mock Write-Log {}
    }

    It 'does not suggest boot repair when no Windows is found' {
        Mock Get-WindowsInstall {}
        Show-Diagnosis
        Should -Invoke Write-Log -Times 0 -ParameterFilter { $Text -match 'Nothing obvious' }
        Should -Invoke Write-Log -ParameterFilter { $Text -match 'No Windows was found' }
    }

    It 'neither opens the boot partition nor suggests option 5 for XP' {
        Mock Get-WindowsInstall { New-Windows 'XP' 'x86' }
        Show-Diagnosis
        Should -Invoke Mount-SystemPartition -Times 0
        Should -Invoke Write-Log -Times 0 -ParameterFilter { $Text -match 'Option 5|Nothing obvious' }
    }
}

Describe 'Menu notes' {
    It 'explains an entry that fits no installation found' {
        Get-MenuNote '5' @(New-Windows 'XP' 'x86') | Should -Match 'not available'
        Get-MenuNote '4' @(New-Windows 'XP' 'x86') | Should -BeNullOrEmpty
    }

    It 'stays quiet when one installation can use the entry' {
        Get-MenuNote '5' @((New-Windows 'XP' 'x86'), (New-Windows '11')) | Should -BeNullOrEmpty
    }

    It 'stays quiet when nothing was found' {
        Get-MenuNote '5' @() | Should -BeNullOrEmpty
    }
}
}
