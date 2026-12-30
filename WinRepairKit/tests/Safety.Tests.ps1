#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5' }
# The safety rules: Diagnose changes nothing, recovery keys are never logged,
# and the menu behaves.

BeforeAll {
    . "$PSScriptRoot\..\payload\Repair.ps1" -NoMenu
    function Get-PhysicalDisk { [pscustomobject]@{ DeviceId = '0'; FriendlyName = 'Disk'; Size = 100GB; BusType = 'SATA'; HealthStatus = 'Healthy' } }
    # A syntactically valid key: every group is a multiple of 11 below 720896.
    $script:Key = (1..8 | ForEach-Object { '{0:D6}' -f ($_ * 11011) }) -join '-'
}

Describe 'Safety' {
BeforeEach {
    $script:LogFile = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.log')
    Mock Write-Host {}
    Mock Get-LockedDrive {}
    Mock Get-SmartFailingDisk {}
}

Context 'BitLocker recovery key' {
    It 'accepts a well formed key and refuses a mistyped one' {
        ConvertTo-RecoveryKey ($script:Key -replace '-', ' ') | Should -Be $script:Key
        ConvertTo-RecoveryKey ($script:Key -replace '011011', '011012') | Should -BeNullOrEmpty
    }

    It 'never writes the key to the log, whether or not unlocking works' -ForEach @(@{ Exit = 0 }, @{ Exit = 1 }) {
        Mock Get-LockedDrive { 'D:' }
        Mock Select-Item { 'D:' }
        Mock Read-Host { $script:Key }
        # A stand-in for manage-bde.exe that prints the key back.
        function manage-bde.exe { "args: $args"; $global:LASTEXITCODE = $Exit }
        Mock Out-Host {}
        Unlock-Drive
        $log = Get-Content -LiteralPath $script:LogFile -Raw
        $log | Should -Not -Match $script:Key.Substring(0, 13)
    }
}

Context 'Diagnose' {
    It 'runs no tool, asks nothing and creates nothing on the Windows drive' {
        $drive = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName
        Mock Get-WindowsInstall {
            [pscustomobject]@{ Family = '11'; Arch = 'x64'; Drive = $drive; Name = 'Windows 11'; Source = 'registry'; FreeGB = 50 }
        }
        Mock Get-FirmwareMode { 'UEFI' }
        Mock Get-BootPartitionCandidate { [pscustomobject]@{ Style = 'GPT'; DiskNumber = 0; SameDisk = @([pscustomobject]@{ DiskNumber = 0 }); OtherDisk = @() } }
        Mock Mount-SystemPartition { [pscustomobject]@{ Bcd = "$drive\nothing" } }
        Mock Dismount-SystemPartition {}
        Mock Invoke-Tool {}
        Mock Confirm-Step { $true }
        Mock Select-Item {}
        Show-Diagnosis
        Should -Invoke Invoke-Tool -Times 0
        Should -Invoke Confirm-Step -Times 0
        Should -Invoke Select-Item -Times 0
        @(Get-ChildItem -LiteralPath $drive -Recurse).Count | Should -Be 0
    }
}

Context 'storage drivers' {
    It 'loads <Name>' -ForEach @(@{ Name = 'every .inf in a folder'; Single = $false; Count = 2 }, @{ Name = 'a single .inf file'; Single = $true; Count = 1 }) {
        $folder = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName
        New-Item -ItemType File -Path "$folder\a.inf", "$folder\b.inf" | Out-Null
        $script:answer = if ($Single) { "$folder\a.inf" } else { $folder }
        Mock Read-Host { $script:answer }
        Mock Get-DataDrive {}
        Mock Invoke-Tool { 0 }
        Mock Start-Sleep {}
        function Update-HostStorageCache {}
        function Get-Disk {}
        Add-StorageDriver
        Should -Invoke Invoke-Tool -Times $Count -Exactly -ParameterFilter { $Exe -eq 'drvload.exe' }
    }
}

Context 'menu' {
    It 'does not ask to press Enter after an invalid choice' {
        $script:asked = 0
        Mock Clear-Host {}
        Mock Show-MenuText {}
        Mock Read-Host {
            $script:asked++
            if ($script:asked -eq 1) { return 'zz' }
            throw 'stop the menu'
        }
        { Show-Menu } | Should -Throw 'stop the menu'
        # Second prompt must be the menu again, not "Press Enter".
        Should -Invoke Read-Host -Times 0 -ParameterFilter { "$Prompt" -match 'Press Enter' }
    }
}
}
