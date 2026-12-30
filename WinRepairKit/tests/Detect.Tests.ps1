#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5' }
# Version detection and the support table. No disk, hive or tool is touched:
# reg.exe is mocked and the "Windows drive" is a folder under TestDrive.

BeforeAll {
    . "$PSScriptRoot\..\payload\Repair.ps1" -NoMenu
    $script:LogFile = Join-Path $TestDrive 'test.log'
    Mock Write-Host {}

    function New-PeFile([string]$Path, [int]$Machine) {
        $bytes = New-Object byte[] 256
        $bytes[0] = 0x4D; $bytes[1] = 0x5A; $bytes[0x3C] = 0x80
        $bytes[0x80] = 0x50; $bytes[0x81] = 0x45
        $bytes[0x84] = $Machine -band 0xFF; $bytes[0x85] = $Machine -shr 8
        [IO.File]::WriteAllBytes($Path, $bytes)
    }
}

Describe 'ConvertTo-WindowsInfo' {
    It 'reads <Name> from the registry' -ForEach @(
        @{ Name = '11 24H2'; Reg = @{ CurrentMajorVersionNumber = 10; CurrentVersion = '6.3'; CurrentBuild = '26100'; UBR = 4000; DisplayVersion = '24H2'; EditionID = 'Professional'; BuildLabEx = '26100.1.amd64fre.ge_release.240331-1435'; InstallationType = 'Client' }; Kernel = '10.0.26100.1'; Family = '11'; Release = '24H2'; Build = 26100; Arch = 'x64' }
        # 25H2 is an enablement package: the kernel file still says 26100.
        @{ Name = '11 25H2'; Reg = @{ CurrentMajorVersionNumber = 10; CurrentBuild = '26200'; UBR = 1; DisplayVersion = '25H2'; BuildLabEx = '26100.1.amd64fre.ge_release.240331-1435' }; Kernel = '10.0.26100.1'; Family = '11'; Release = '25H2'; Build = 26200; Arch = 'x64' }
        @{ Name = '10 22H2 x86'; Reg = @{ CurrentMajorVersionNumber = 10; CurrentBuild = '19045'; DisplayVersion = '22H2'; ReleaseId = '2009'; BuildLabEx = '19041.1.x86fre.vb_release.191206-1406' }; Kernel = '10.0.19041.1'; Family = '10'; Release = '22H2'; Build = 19045; Arch = 'x86' }
        @{ Name = '10 1809'; Reg = @{ CurrentMajorVersionNumber = 10; CurrentBuild = '17763'; ReleaseId = '1809'; BuildLabEx = '17763.1.amd64fre.rs5_release.180914-1434' }; Kernel = '10.0.17763.1'; Family = '10'; Release = '1809'; Build = 17763; Arch = 'x64' }
        @{ Name = '10 1507'; Reg = @{ CurrentMajorVersionNumber = 10; CurrentBuild = '10240' }; Kernel = '10.0.10240.1'; Family = '10'; Release = '1507'; Build = 10240; Arch = 'Unknown' }
        @{ Name = '8.1'; Reg = @{ CurrentVersion = '6.3'; CurrentBuild = '9600'; BuildLabEx = '9600.17415.amd64fre.winblue_r4.141028-1500' }; Kernel = '6.3.9600.1'; Family = '8.1'; Release = ''; Build = 9600; Arch = 'x64' }
        @{ Name = '8'; Reg = @{ CurrentVersion = '6.2'; CurrentBuild = '9200' }; Kernel = '6.2.9200.1'; Family = '8'; Release = ''; Build = 9200; Arch = 'Unknown' }
        @{ Name = '7 SP1'; Reg = @{ CurrentVersion = '6.1'; CurrentBuild = '7601'; CSDVersion = 'Service Pack 1'; BuildLabEx = '7601.17514.x86fre.win7sp1_rtm.101119-1850' }; Kernel = '6.1.7601.1'; Family = '7'; Release = 'SP1'; Build = 7601; Arch = 'x86' }
        @{ Name = 'Vista'; Reg = @{ CurrentVersion = '6.0'; CurrentBuild = '6002' }; Kernel = '6.0.6002.1'; Family = 'Vista'; Release = ''; Build = 6002; Arch = 'Unknown' }
        @{ Name = 'XP'; Reg = @{ CurrentVersion = '5.1'; CurrentBuildNumber = '2600'; CSDVersion = 'Service Pack 3'; ProductName = 'Microsoft Windows XP' }; Kernel = '5.1.2600.5512'; Family = 'XP'; Release = 'SP3'; Build = 2600; Arch = 'Unknown' }
        @{ Name = 'XP x64'; Reg = @{ CurrentVersion = '5.2'; CurrentBuild = '3790'; ProductName = 'Microsoft Windows XP' }; Kernel = '5.2.3790.1'; Family = 'XP'; Release = ''; Build = 3790; Arch = 'Unknown' }
        @{ Name = 'Server 2003'; Reg = @{ CurrentVersion = '5.2'; CurrentBuild = '3790'; ProductName = 'Microsoft Windows Server 2003' }; Kernel = '5.2.3790.1'; Family = 'Server'; Release = ''; Build = 3790; Arch = 'Unknown' }
        @{ Name = 'Server 2025'; Reg = @{ CurrentMajorVersionNumber = 10; CurrentBuild = '26100'; InstallationType = 'Server' }; Kernel = '10.0.26100.1'; Family = 'Server'; Release = ''; Build = 26100; Arch = 'Unknown' }
    ) {
        $info = ConvertTo-WindowsInfo $Reg $Kernel $null
        $info.Family  | Should -Be $Family
        $info.Release | Should -Be $Release
        $info.Build   | Should -Be $Build
        $info.Arch    | Should -Be $Arch
        $info.Source  | Should -Be 'registry'
    }

    It 'falls back to the kernel and PE header when the registry is unreadable' {
        $info = ConvertTo-WindowsInfo $null '10.0.26100.1' 'x64'
        $info.Family | Should -Be '11'
        $info.Arch | Should -Be 'x64'
        $info.Source | Should -Be 'kernel'
        $info.Release | Should -BeNullOrEmpty
    }

    It 'lets an XP kernel overrule a registry that says otherwise' {
        $reg = @{ CurrentMajorVersionNumber = 10; CurrentBuild = '19045' }
        (ConvertTo-WindowsInfo $reg '5.1.2600.1' 'x86').Family | Should -Be 'XP'
    }

    It 'says Unknown when there is nothing to go on' {
        (ConvertTo-WindowsInfo $null $null $null).Family | Should -Be 'Unknown'
    }

    It 'reports ARM64' {
        $reg = @{ CurrentMajorVersionNumber = 10; CurrentBuild = '28000'; BuildLabEx = '28000.1.arm64fre.br_release.251001-1000' }
        (ConvertTo-WindowsInfo $reg '10.0.28000.1' 'ARM64').Arch | Should -Be 'ARM64'
    }
}

Describe 'Get-PeArchitecture' {
    It 'reads <Arch>' -ForEach @(
        @{ Arch = 'x86'; Machine = 0x14C }, @{ Arch = 'x64'; Machine = 0x8664 }, @{ Arch = 'ARM64'; Machine = 0xAA64 }
    ) {
        $path = Join-Path $TestDrive "$Arch.exe"
        New-PeFile $path $Machine
        Get-PeArchitecture $path | Should -Be $Arch
    }

    It 'returns nothing for a file that is not a program' {
        $path = Join-Path $TestDrive 'junk.exe'
        Set-Content -LiteralPath $path 'not a program'
        Get-PeArchitecture $path | Should -BeNullOrEmpty
    }
}

Describe 'Get-OfflineRegistry' {
    BeforeEach {
        $drive = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $config = New-Item -ItemType Directory -Path "$drive\Windows\System32\config" -Force
        Set-Content -LiteralPath "$config\SOFTWARE" 'hive'
        Set-Content -LiteralPath "$config\SOFTWARE.LOG1" 'log'
        $script:loadedFrom = $null
        Mock Invoke-Reg {
            if ($Arguments[0] -eq 'load') {
                $script:loadedFrom = $Arguments[2]
                $script:logWasCopied = Test-Path -LiteralPath "$($Arguments[2]).LOG1"
            }
            0
        }
    }

    It 'loads a copy with its log, never the original, then unloads and deletes it' {
        Mock Read-HiveKey { @{ CurrentBuild = '26200' } }
        (Get-OfflineRegistry $drive).CurrentBuild | Should -Be '26200'
        $script:loadedFrom | Should -Not -BeLike "$drive*"
        $script:logWasCopied | Should -BeTrue
        Test-Path -LiteralPath $script:loadedFrom | Should -BeFalse
        Should -Invoke Invoke-Reg -Times 1 -Exactly -ParameterFilter { $Arguments[0] -eq 'unload' }
        Get-Content -LiteralPath "$drive\Windows\System32\config\SOFTWARE" | Should -Be 'hive'
    }

    It 'unloads even when reading fails' {
        Mock Read-HiveKey { throw 'damaged' }
        Get-OfflineRegistry $drive | Should -BeNullOrEmpty
        Should -Invoke Invoke-Reg -Times 1 -Exactly -ParameterFilter { $Arguments[0] -eq 'unload' }
    }

    It 'does not unload a hive that never loaded' {
        Mock Invoke-Reg { 1 }
        Mock Read-HiveKey {}
        Get-OfflineRegistry $drive | Should -BeNullOrEmpty
        Should -Invoke Read-HiveKey -Times 0
        Should -Invoke Invoke-Reg -Times 0 -ParameterFilter { $Arguments[0] -eq 'unload' }
    }

    It 'returns nothing when there is no SOFTWARE hive' {
        Remove-Item -LiteralPath "$drive\Windows\System32\config\SOFTWARE"
        Get-OfflineRegistry $drive | Should -BeNullOrEmpty
        Should -Invoke Invoke-Reg -Times 0
    }
}

Describe 'Read-HiveKey' {
    # Real read-only check against the registry of the PC running the tests.
    It 'reads real values that describe this PC' {
        $info = ConvertTo-WindowsInfo (Read-HiveKey 'SOFTWARE' 'Microsoft\Windows NT\CurrentVersion') $null $null
        $info.Build | Should -Be ([Environment]::OSVersion.Version.Build)
        $info.Family | Should -Not -Be 'Unknown'
    }
}
