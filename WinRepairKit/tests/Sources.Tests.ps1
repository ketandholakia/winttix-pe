#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5' }
# Repair source search and matching. DISM and ISO mounting are mocked.

BeforeAll {
    . "$PSScriptRoot\..\payload\Repair.ps1" -NoMenu
    $script:LogFile = Join-Path $TestDrive 'test.log'

    function New-Windows([string]$Family = '10', [int]$Build = 19045, [int]$Base = 19041) {
        [pscustomobject]@{ Family = $Family; Build = $Build; BaseBuild = $Base; UBR = 4000; Arch = 'x64'
                           Edition = 'Professional'; Name = "Windows $Family"; Drive = 'C:' }
    }
    function New-Image([int]$Build = 19041, [string]$Edition = 'Professional', [string]$Arch = 'x64',
                       [string]$Language = 'en-US', [int]$Revision = 1, [string]$Version = '10.0', [string]$Path = 'R:\Sources\a.wim') {
        [pscustomobject]@{ Path = $Path; Index = 1; Name = $Edition; Version = $Version; Build = $Build
                           Revision = $Revision; Arch = $Arch; Edition = $Edition; Languages = @($Language) }
    }
}

Describe 'Repair sources' {
BeforeEach { Mock Write-Host {} }

Context 'matching one image' {
    It 'accepts the same build, edition, architecture and language' {
        Test-SourceImage (New-Image -Build 19045) (New-Windows) 'en-US' | Should -BeNullOrEmpty
    }

    It 'accepts the base build shared by several releases' {
        Test-SourceImage (New-Image -Build 19041) (New-Windows) 'en-US' | Should -BeNullOrEmpty
    }

    It 'rejects a wrong <Name>' -ForEach @(
        @{ Name = 'build'; Change = @{ Build = 17763 }; Match = 'build 17763' }
        @{ Name = 'version'; Change = @{ Version = '6.3' }; Match = 'version 6.3' }
        @{ Name = 'architecture'; Change = @{ Arch = 'x86' }; Match = 'x86' }
        @{ Name = 'edition'; Change = @{ Edition = 'Core' }; Match = 'Core edition' }
        @{ Name = 'language'; Change = @{ Language = 'de-DE' }; Match = 'de-DE' }
    ) {
        $image = New-Image @Change
        Test-SourceImage $image (New-Windows) 'en-US' | Should -Match $Match
    }

    It 'matches nothing when the installed language is unknown' {
        Test-SourceImage (New-Image) (New-Windows) $null | Should -Match 'language could not be read'
    }
}

Context 'reading the base build' {
    It 'takes it from BuildLabEx' {
        $reg = @{ CurrentMajorVersionNumber = 10; CurrentBuild = '26200'; BuildLabEx = '26100.1.amd64fre.ge_release.240331-1435' }
        (ConvertTo-WindowsInfo $reg '10.0.26100.1' 'x64').BaseBuild | Should -Be 26100
    }
}

Context 'searching' {
    BeforeEach {
        $root = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName
        foreach ($f in 'Sources\one.wim', 'Sources\two.esd', 'Sources\extracted\sources\install.wim',
                       'Sources\extracted\sources\boot.wim', 'Sources\media.iso', 'Sources\notes.txt') {
            New-Item -ItemType File -Path "$root\$f" -Force | Out-Null
        }
        Mock Get-SourceDrive { [pscustomobject]@{ Drive = $root; Label = 'RESCUE' } }
    }

    It 'finds WIM, ESD, ISO and extracted folders but not boot.wim' {
        $names = Find-SourceFile | ForEach-Object { Split-Path $_ -Leaf } | Sort-Object
        $names | Should -Be 'install.wim', 'media.iso', 'one.wim', 'two.esd'
    }

    It 'looks only at setup media on drives not labelled RESCUE' {
        Mock Get-SourceDrive { [pscustomobject]@{ Drive = $root; Label = 'DATA' } }
        @(Find-SourceFile).Count | Should -Be 0
    }
}

Context 'choosing the best source' {
    BeforeEach { Mock Mount-SourceIso {} ; Mock Dismount-SourceIso {} }

    It 'prefers the same build, then the newest revision' {
        Mock Find-SourceFile { 'R:\a.wim', 'R:\b.wim', 'R:\c.wim' }
        Mock Get-SourceImage {
            switch ($Path) {
                'R:\a.wim' { New-Image -Build 19041 -Revision 900 -Path $Path }
                'R:\b.wim' { New-Image -Build 19045 -Revision 10 -Path $Path }
                'R:\c.wim' { New-Image -Build 19045 -Revision 20 -Path $Path }
            }
        }
        (Find-RepairSource (New-Windows) 'en-US').Match.Path | Should -Be 'R:\c.wim'
    }

    It 'returns no match and says why' {
        Mock Find-SourceFile { 'R:\a.wim' }
        Mock Get-SourceImage { New-Image -Edition 'Core' -Path $Path; New-Image -Language 'fr-FR' -Path $Path }
        $result = Find-RepairSource (New-Windows) 'en-US'
        $result.Match | Should -BeNullOrEmpty
        $result.Rejected | Should -HaveCount 1
        $result.Rejected[0] | Should -Match 'fr-FR'
    }

    It 'survives a damaged file' {
        Mock Find-SourceFile { 'R:\bad.wim', 'R:\good.wim' }
        Mock Get-SourceImage { if ($Path -like '*bad*') { throw 'corrupt' }; New-Image -Path $Path }
        (Find-RepairSource (New-Windows) 'en-US').Match.Path | Should -Be 'R:\good.wim'
    }

    It 'tells the technician to extract an ISO that cannot be mounted' {
        Mock Find-SourceFile { 'R:\win.iso' }
        $result = Find-RepairSource (New-Windows) 'en-US'
        $result.Rejected[0] | Should -Match 'Extract it'
        $result.Mounted | Should -HaveCount 0
    }

    It 'reads install.wim inside a mounted ISO and reports it for dismounting' {
        $iso = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName
        New-Item -ItemType File -Path "$iso\sources\install.wim" -Force | Out-Null
        Mock Find-SourceFile { 'R:\win.iso' }
        Mock Mount-SourceIso { $iso }
        Mock Get-SourceImage { New-Image -Path $Path }
        $result = Find-RepairSource (New-Windows) 'en-US'
        $result.Match.Path | Should -Be "$iso\sources\install.wim"
        $result.Mounted | Should -Be 'R:\win.iso'
    }
}

Context 'repairing' {
    BeforeEach {
        $drive = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName
        Mock Select-Windows { $w = New-Windows; $w.Drive = $drive; $w }
        Mock Confirm-DriveHealth { $true }
        Mock Confirm-Step { $true }
        Mock Get-InstallLanguage { 'en-US' }
        Mock Get-PeHostArchitecture { 'x64' }
        Mock Invoke-Tool { 0 }
        Mock Dismount-SourceIso {}
    }

    It 'passes the matched <Kind> index to DISM and dismounts the ISO' -ForEach @(@{ Kind = 'wim' }, @{ Kind = 'esd' }) {
        Mock Find-RepairSource { [pscustomobject]@{ Match = (New-Image -Path "F:\sources\install.$Kind"); Rejected = @(); Mounted = @('R:\win.iso') } }
        Repair-SystemFiles
        Should -Invoke Invoke-Tool -Times 1 -Exactly -ParameterFilter { $Arguments -contains "/Source:${Kind}:F:\sources\install.${Kind}:1" }
        Should -Invoke Dismount-SourceIso -Times 1 -Exactly
        Test-Path -LiteralPath "$drive\RepairKitScratch" | Should -BeFalse
    }

    It 'dismounts the ISO when the technician declines' {
        Mock Find-RepairSource { [pscustomobject]@{ Match = $null; Rejected = @('x'); Mounted = @('R:\win.iso') } }
        Mock Confirm-Step { $false }
        Repair-SystemFiles
        Should -Invoke Invoke-Tool -Times 0
        Should -Invoke Dismount-SourceIso -Times 1 -Exactly
    }

    It 'runs update <Command> with its scratch space on the Windows drive' -ForEach @(
        @{ Command = 'Undo-PendingUpdate'; Switch = '/RevertPendingActions' }
        @{ Command = 'Remove-RecentUpdate'; Switch = '/Remove-Package' }
    ) {
        Mock Get-WindowsPackage { [pscustomobject]@{ PackageName = 'Package_for_RollupFix~1'; PackageState = 'Installed'; InstallTime = Get-Date } }
        Mock Select-Item { $Items[0] }
        & $Command
        Should -Invoke Invoke-Tool -Times 1 -Exactly -ParameterFilter {
            $Arguments -contains $Switch -and $Arguments -contains "/ScratchDir:$drive\RepairKitScratch"
        }
        Test-Path -LiteralPath "$drive\RepairKitScratch" | Should -BeFalse
    }

    It 'never runs DISM repair on Windows 7' {
        Mock Select-Windows { $w = New-Windows '7' 7601 7601; $w.Arch = 'x86'; $w }
        Mock Get-PeHostArchitecture { 'x86' }
        Mock Find-RepairSource {}
        Repair-SystemFiles
        Should -Invoke Find-RepairSource -Times 0
        Should -Invoke Invoke-Tool -Times 1 -Exactly -ParameterFilter { $Exe -eq 'sfc.exe' }
    }
}
}
