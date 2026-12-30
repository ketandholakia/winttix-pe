#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5' }
# Build helpers. bcdedit and DISM are mocked; nothing is built.

BeforeAll {
    . "$PSScriptRoot\..\build\BuildFunctions.ps1"
    . "$PSScriptRoot\..\payload\Repair.ps1" -NoMenu
    $script:LogFile = Join-Path $TestDrive 'test.log'
    $script:NewId = '{aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee}'
}

Describe 'Assert-BootImage' {
    It 'accepts <Arch> WinPE build <Build>' -ForEach @(
        @{ Arch = 'amd64'; Code = 9; Build = 26100 }, @{ Arch = 'x86'; Code = 0; Build = 19041 }
    ) {
        Mock Get-WindowsImage { [pscustomobject]@{ Architecture = $Code; Build = $Build } }
        { Assert-BootImage 'x.wim' $Arch } | Should -Not -Throw
    }

    It 'refuses <Name>' -ForEach @(
        @{ Name = 'the 26H1 ADK'; Arch = 'amd64'; Code = 9; Build = 28000; Message = '*build 28000*' }
        @{ Name = 'a 64-bit image as -X86BootWim'; Arch = 'x86'; Code = 9; Build = 26100; Message = '*amd64 image*' }
        @{ Name = 'an older 32-bit WinPE'; Arch = 'x86'; Code = 0; Build = 18362; Message = '*version 2004*' }
    ) {
        Mock Get-WindowsImage { [pscustomobject]@{ Architecture = $Code; Build = $Build } }
        { Assert-BootImage 'x.wim' $Arch } | Should -Throw $Message
    }
}

Describe 'Add-BiosX86Entry' {
    BeforeEach {
        $script:calls = New-Object System.Collections.Generic.List[string]
        Mock Invoke-Bcdedit {
            $script:calls.Add("$Store|$($Arguments -join ' ')")
            if ($Arguments[0] -eq '/copy') { "The entry was successfully copied to $script:NewId." } else { 'OK' }
        }
    }

    It 'adds a second entry that boots boot_x86.wim' {
        Add-BiosX86Entry 'M:\Boot\BCD'
        $all = $script:calls -join "`n"
        $all | Should -Match ([regex]::Escape("/set $script:NewId device ramdisk=[boot]\sources\boot_x86.wim"))
        $all | Should -Match ([regex]::Escape("/set $script:NewId osdevice ramdisk=[boot]\sources\boot_x86.wim"))
        $all | Should -Match ([regex]::Escape("/displayorder $script:NewId /addlast"))
        $all | Should -Match 'displaybootmenu yes'
    }

    It 'only ever writes the store it was given' {
        Add-BiosX86Entry 'M:\Boot\BCD'
        $script:calls | ForEach-Object { $_ | Should -BeLike 'M:\Boot\BCD|*' }
    }

    It 'stops when bcdedit reports no new entry' {
        Mock Invoke-Bcdedit { 'something else' }
        { Add-BiosX86Entry 'M:\Boot\BCD' } | Should -Throw '*new entry*'
    }
}

Describe 'Copy-RepairPayload' {
    It 'replaces old modules with the current ones' {
        $mount = Join-Path $TestDrive 'mount'
        New-Item -ItemType Directory -Path "$mount\Windows\System32", "$mount\RepairKit\lib" -Force | Out-Null
        New-Item -ItemType File -Path "$mount\RepairKit\lib\Gone.ps1" | Out-Null
        Copy-RepairPayload "$PSScriptRoot\..\payload" $mount
        Test-Path "$mount\RepairKit\Repair.ps1" | Should -BeTrue
        Test-Path "$mount\RepairKit\lib\Sources.ps1" | Should -BeTrue
        Test-Path "$mount\RepairKit\lib\Gone.ps1" | Should -BeFalse
        Test-Path "$mount\Windows\System32\startnet.cmd" | Should -BeTrue
    }
}

Describe 'The 32-bit boot image' {
    It 'leaves 64-bit Windows DISM repairs to the 64-bit image' {
        $win = [pscustomobject]@{ Family = '11'; Arch = 'x64' }
        (Get-RepairSupport 'SystemFiles' $win 'x86').Reason | Should -Match '64-bit boot image'
        (Get-RepairSupport 'BootRepair' $win 'x86').Allowed | Should -BeTrue
    }

    It 'can run DISM repairs on 32-bit Windows 8.1' {
        (Get-RepairSupport 'RemoveUpdate' ([pscustomobject]@{ Family = '8.1'; Arch = 'x86' }) 'x86').Allowed | Should -BeTrue
    }
}
