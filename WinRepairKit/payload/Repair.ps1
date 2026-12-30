# Windows Repair Kit - menu that runs inside WinPE (Windows PowerShell 5.1).
# Keep this file ASCII: PowerShell 5.1 reads files without a BOM as ANSI.
param([switch]$NoMenu)   # -NoMenu loads the functions only (used for testing)

$ErrorActionPreference = 'Stop'
$script:LogFile = Join-Path ([IO.Path]::GetTempPath()) 'WinRepairKit.log'
$script:EspType = '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'

# ---------------------------------------------------------------- helpers

function Write-Log([string]$Text, [string]$Color = 'Gray') {
    Write-Host $Text -ForegroundColor $Color
    Add-Content -LiteralPath $script:LogFile -Value ('{0:HH:mm:ss}  {1}' -f (Get-Date), $Text) -ErrorAction SilentlyContinue
}
function Write-Good([string]$Text) { Write-Log "[ OK ] $Text" 'Green' }
function Write-Warn([string]$Text) { Write-Log "[WARN] $Text" 'Yellow' }
function Write-Bad([string]$Text)  { Write-Log "[FAIL] $Text" 'Red' }

function Confirm-Step([string]$Question) {
    $answer = Read-Host "$Question (y/N)"
    return ($answer -match '^\s*y(es)?\s*$')
}

# Runs a console tool and returns its exit code. Output goes to screen and log.
# -Private : do not log the command line or output (recovery keys)
# -Direct  : do not capture output (long, chatty tools)
function Invoke-Tool([string]$Exe, [string[]]$Arguments, [switch]$Private, [switch]$Direct) {
    if (-not (Get-Command $Exe -ErrorAction SilentlyContinue)) {
        Write-Bad "$Exe is not available in this boot environment."
        return -1
    }
    if (-not $Private) { Write-Log "> $Exe $($Arguments -join ' ')" 'Cyan' }
    $ErrorActionPreference = 'Continue'   # stderr text must not abort the script
    if ($Direct -or $Private) {
        & $Exe @Arguments | Out-Host
    } else {
        & $Exe @Arguments 2>&1 | ForEach-Object {
            $line = ("$_" -replace "`0", '').TrimEnd()   # sfc writes UTF-16
            if ($line) { Write-Log $line }
        }
    }
    return $LASTEXITCODE
}

function Select-Item([string]$Title, [object[]]$Items, [scriptblock]$Label) {
    Write-Host "`n$Title" -ForegroundColor White
    for ($i = 0; $i -lt $Items.Count; $i++) {
        Write-Host ("  {0}. {1}" -f ($i + 1), (& $Label $Items[$i]))
    }
    $answer = Read-Host 'Number (Enter to cancel)'
    $n = 0
    if ([int]::TryParse($answer, [ref]$n) -and $n -ge 1 -and $n -le $Items.Count) { return $Items[$n - 1] }
    return $null
}

# ---------------------------------------------------------------- discovery

function Get-DataDrive {
    # Ready drives other than the WinPE RAM disk.
    [IO.DriveInfo]::GetDrives() |
        Where-Object { $_.DriveType -in 'Fixed', 'Removable' -and $_.IsReady } |
        ForEach-Object {
            [pscustomobject]@{
                Drive  = $_.Name.Substring(0, 2)
                Label  = $_.VolumeLabel
                SizeGB = [math]::Round($_.TotalSize / 1GB, 1)
                FreeGB = [math]::Round($_.AvailableFreeSpace / 1GB, 1)
            }
        } | Where-Object { $_.Drive -ne $env:SystemDrive }
}

function Get-LockedDrive {
    if (-not (Get-Command Get-CimInstance -ErrorAction SilentlyContinue)) { return }
    Get-CimInstance -Namespace 'root\cimv2\Security\MicrosoftVolumeEncryption' -ClassName Win32_EncryptableVolume -ErrorAction SilentlyContinue |
        Where-Object { $_.DriveLetter } |
        Where-Object {
            (Invoke-CimMethod -InputObject $_ -MethodName GetLockStatus -ErrorAction SilentlyContinue).LockStatus -eq 1
        } | ForEach-Object { $_.DriveLetter }
}

function Get-WindowsInstall {
    foreach ($d in Get-DataDrive) {
        $kernel = "$($d.Drive)\Windows\System32\ntoskrnl.exe"
        if ((Test-Path "$($d.Drive)\Windows\System32\config\SYSTEM") -and (Test-Path $kernel)) {
            [pscustomobject]@{
                Drive   = $d.Drive
                Version = (Get-Item -LiteralPath $kernel -Force).VersionInfo.ProductVersion
                SizeGB  = $d.SizeGB
                FreeGB  = $d.FreeGB
            }
        }
    }
}

function Select-Windows {
    $found = @(Get-WindowsInstall)
    if ($found.Count -eq 0) {
        Write-Bad 'No Windows installation found.'
        foreach ($l in @(Get-LockedDrive)) { Write-Warn "$l is locked by BitLocker. Use menu option 2 first." }
        Write-Host 'If the internal disk is missing completely, load its storage driver (option 3).'
        return $null
    }
    if ($found.Count -eq 1) {
        Write-Log "Using Windows on $($found[0].Drive) (version $($found[0].Version))"
        return $found[0]
    }
    Select-Item 'Which Windows installation?' $found { param($w) "$($w.Drive)  version $($w.Version), $($w.SizeGB) GB" }
}

function Test-HasLetter($Partition) {
    return ($Partition.DriveLetter -and [int][char]$Partition.DriveLetter -ne 0)
}

# Finds the partition holding the boot files for a Windows drive and gives it a
# letter. The caller must pass the result to Dismount-SystemPartition.
function Mount-SystemPartition([string]$WindowsDrive) {
    $winPart = Get-Partition -DriveLetter $WindowsDrive[0]
    $winDisk = Get-Disk -Number $winPart.DiskNumber
    $style   = "$($winDisk.PartitionStyle)"

    # Never consider USB disks: that is where this kit itself boots from.
    $disks = @(Get-Disk | Where-Object { "$($_.BusType)" -ne 'USB' -or $_.Number -eq $winDisk.Number })
    $candidates = @(Get-Partition | Where-Object { $_.DiskNumber -in $disks.Number } | Where-Object {
        if ($style -eq 'GPT') { "$($_.GptType)" -eq $script:EspType } else { $_.IsActive }
    })
    $same = @($candidates | Where-Object { $_.DiskNumber -eq $winDisk.Number })
    if ($same.Count -gt 0) { $candidates = $same }

    if ($candidates.Count -eq 0) {
        $what = if ($style -eq 'GPT') { 'EFI system partition' } else { 'active partition' }
        throw "No $what found for $WindowsDrive. It may have been deleted. This kit does not create partitions; back up your files before going further."
    }
    $part = $candidates[0]
    if ($candidates.Count -gt 1) {
        $part = Select-Item 'Several boot partitions found. Which one belongs to this Windows?' $candidates {
            param($p) "Disk $($p.DiskNumber), partition $($p.PartitionNumber), $([math]::Round($p.Size / 1MB)) MB"
        }
        if (-not $part) { throw 'Cancelled.' }
    }

    $added = $false
    if (Test-HasLetter $part) {
        $letter = "$($part.DriveLetter):"
    } else {
        $used = @([IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name.Substring(0, 1) })
        $free = @('S', 'T', 'U', 'V', 'Q', 'P', 'O') | Where-Object { $_ -notin $used } | Select-Object -First 1
        if (-not $free) { throw 'No free drive letter for the boot partition.' }
        $letter = "${free}:"
        Add-PartitionAccessPath -DiskNumber $part.DiskNumber -PartitionNumber $part.PartitionNumber -AccessPath $letter
        $added = $true
    }
    $bcd = if ($style -eq 'GPT') { "$letter\EFI\Microsoft\Boot\BCD" } else { "$letter\Boot\BCD" }
    [pscustomobject]@{
        Letter = $letter; Style = $style; Bcd = $bcd; Added = $added
        DiskNumber = $part.DiskNumber; PartitionNumber = $part.PartitionNumber
    }
}

function Dismount-SystemPartition($Sys) {
    if ($Sys -and $Sys.Added) {
        Remove-PartitionAccessPath -DiskNumber $Sys.DiskNumber -PartitionNumber $Sys.PartitionNumber -AccessPath $Sys.Letter -ErrorAction SilentlyContinue
    }
}

function Get-FirmwareMode {
    $v = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control' -ErrorAction SilentlyContinue).PEFirmwareType
    if ($v -eq 2) { 'UEFI' } elseif ($v -eq 1) { 'BIOS' } else { 'Unknown' }
}

# ---------------------------------------------------------------- 1 diagnose

function Show-Diagnosis {
    $next = New-Object System.Collections.Generic.List[string]
    Write-Log "`nBooted in $(Get-FirmwareMode) mode" 'White'

    Write-Log "`nPhysical disks" 'White'
    $internal = 0
    foreach ($p in Get-PhysicalDisk) {
        $line = "$($p.FriendlyName)  $([math]::Round($p.Size / 1GB)) GB  $($p.BusType)  health: $($p.HealthStatus)"
        if ("$($p.BusType)" -ne 'USB') { $internal++ }
        if ("$($p.HealthStatus)" -eq 'Healthy') { Write-Good $line }
        else { Write-Bad $line; $next.Add('Option 4: copy your files off BEFORE any repair. A disk reports a problem.') }
    }
    if ($internal -eq 0) {
        Write-Bad 'No internal disk is visible.'
        $next.Add('Option 3: load the storage driver (often Intel RST/VMD). If still missing, check the disk and BIOS.')
    }

    foreach ($l in @(Get-LockedDrive)) {
        Write-Warn "$l is locked by BitLocker"
        $next.Add("Option 2: unlock $l with its 48-digit recovery key.")
    }

    foreach ($w in @(Get-WindowsInstall)) {
        Write-Log "`nWindows on $($w.Drive)  (version $($w.Version))" 'White'
        if ($w.FreeGB -lt 1) {
            Write-Warn "Only $($w.FreeGB) GB free"
            $next.Add("Free some space on $($w.Drive). A full drive can stop Windows from starting.")
        }
        $sys = $null
        try {
            $sys = Mount-SystemPartition $w.Drive
            if (Test-Path -LiteralPath $sys.Bcd) { Write-Good 'Boot configuration (BCD) is present' }
            else { Write-Bad 'Boot configuration (BCD) is missing'; $next.Add('Option 5: rebuild the boot files.') }
        } catch {
            Write-Bad $_.Exception.Message
            $next.Add("Option 4: copy your files off. The boot partition for $($w.Drive) could not be opened.")
        }
        finally { Dismount-SystemPartition $sys }

        if (Test-Path "$($w.Drive)\Windows\WinSxS\pending.xml") {
            Write-Warn 'A Windows update is only partly installed'
            $next.Add('Option 6: undo the pending update, if the trouble began after an update.')
        }
        $srt = "$($w.Drive)\Windows\System32\LogFiles\Srt\SrtTrail.txt"
        if (Test-Path $srt) {
            $cause = Get-Content $srt | Select-String 'Root cause found' -Context 0, 3 | Select-Object -Last 1
            if ($cause) { Write-Log ("Startup Repair said: " + (($cause.Context.PostContext | Where-Object { $_ -match '\w' }) -join ' ')) }
        }
    }

    Write-Log "`nSuggested next steps" 'White'
    if ($next.Count -eq 0) {
        Write-Log 'Nothing obvious found. Try in this order: 9 (disk check, read-only), 5 (boot files), 8 (system files).'
    } else { $next | Select-Object -Unique | ForEach-Object { Write-Log "  - $_" 'Yellow' } }
}

# ---------------------------------------------------------------- 2 BitLocker

# Returns the key as 8 dashed groups, or $null when it cannot be valid.
# Every group of a real recovery key is a multiple of 11 below 720896.
function ConvertTo-RecoveryKey([string]$Text) {
    $digits = $Text -replace '[\s-]', ''
    if ($digits -notmatch '^[0-9]{48}$') { return $null }
    $groups = for ($i = 0; $i -lt 48; $i += 6) { $digits.Substring($i, 6) }
    foreach ($g in $groups) { if ([int]$g % 11 -ne 0 -or [int]$g -ge 720896) { return $null } }
    return ($groups -join '-')
}

function Unlock-Drive {
    $locked = @(Get-LockedDrive)
    if ($locked.Count -eq 0) { Write-Good 'No locked BitLocker drives found.'; return }
    $drive = Select-Item 'Which drive?' $locked { param($d) $d }
    if (-not $drive) { return }
    Invoke-Tool 'manage-bde.exe' @('-protectors', '-get', $drive, '-Type', 'RecoveryPassword') -Private | Out-Null
    Write-Host 'Find the key matching the ID above at https://aka.ms/myrecoverykey (or ask your IT admin).'
    $key = ConvertTo-RecoveryKey (Read-Host '48-digit recovery key')
    if (-not $key) { Write-Bad 'That key has a typing mistake. Check each group of 6 digits.'; return }
    if ((Invoke-Tool 'manage-bde.exe' @('-unlock', $drive, '-RecoveryPassword', $key) -Private) -eq 0) { Write-Good "$drive unlocked." }
    else { Write-Bad "$drive was not unlocked." }
}

# ---------------------------------------------------------------- 3 drivers

function Add-StorageDriver {
    Write-Host 'Give the folder (or .inf file) with the EXTRACTED driver, e.g. E:\Drivers\VMD'
    Get-DataDrive | Format-Table -AutoSize | Out-Host
    $path = (Read-Host 'Path').Trim('"', ' ')
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { Write-Bad 'Path not found.'; return }
    $infs = @(Get-ChildItem -LiteralPath $path -Filter *.inf -Recurse)
    if ($infs.Count -eq 0) { Write-Bad 'No .inf files there. A driver .exe has to be extracted first.'; return }
    foreach ($inf in $infs) { Invoke-Tool 'drvload.exe' @($inf.FullName) | Out-Null }
    Start-Sleep -Seconds 3
    Update-HostStorageCache
    Get-Disk | Format-Table Number, FriendlyName, BusType, PartitionStyle -AutoSize | Out-Host
}

# ---------------------------------------------------------------- 4 rescue files

function Copy-UserFiles {
    $win = Select-Windows
    if (-not $win) { return }
    $targets = @(Get-DataDrive | Where-Object { $_.Drive -ne $win.Drive })
    if ($targets.Count -eq 0) { Write-Bad 'No other drive to copy to. Plug one in and try again.'; return }
    $target = Select-Item 'Copy to which drive?' $targets { param($d) "$($d.Drive)  $($d.Label)  $($d.FreeGB) GB free of $($d.SizeGB) GB" }
    if (-not $target) { return }
    $dest = '{0}\Rescue_{1:yyyyMMdd_HHmm}' -f $target.Drive, (Get-Date)
    $log  = Join-Path ([IO.Path]::GetTempPath()) 'rescue.log'
    $toolArgs = @("$($win.Drive)\Users", "$dest\Users", '/E', '/B', '/XJ', '/COPY:DAT', '/DCOPY:T', '/R:1', '/W:1', '/NP', '/NDL', '/TEE', "/LOG:$log")
    if (-not (Confirm-Step 'Include AppData (browser profiles, Outlook data; much slower)?')) { $toolArgs += @('/XD', 'AppData') }
    $code = Invoke-Tool 'robocopy.exe' $toolArgs -Direct
    if (Test-Path -LiteralPath $dest) { Copy-Item -LiteralPath $log -Destination "$dest\rescue.log" -ErrorAction SilentlyContinue }
    if ($code -ge 0 -and $code -lt 8) { Write-Good "Files copied to $dest" }
    else { Write-Bad "Some files were NOT copied (robocopy code $code). See $dest\rescue.log" }
    Write-Host 'Only the Users folder was copied. OneDrive files that were online-only are not on this disk.'
}

# ---------------------------------------------------------------- 5 boot files

function Repair-BootFiles {
    $win = Select-Windows
    if (-not $win) { return }
    $sys = $null
    try {
        $sys = Mount-SystemPartition $win.Drive
        $mode = if ($sys.Style -eq 'GPT') { 'UEFI' } else { 'BIOS' }
        $fw = Get-FirmwareMode
        if ($fw -ne 'Unknown' -and $fw -ne $mode) {
            Write-Warn "This USB was started in $fw mode but Windows is installed for $mode. Restarting the USB in $mode mode first is better."
        }
        Write-Host "`nThis rewrites the $mode boot files on disk $($sys.DiskNumber), partition $($sys.PartitionNumber)."
        Write-Host 'Your files are not touched. If BitLocker is on, Windows may ask for the recovery key at next start.'
        if (-not (Confirm-Step 'Continue?')) { return }

        if (Test-Path -LiteralPath $sys.Bcd) {
            $backup = '{0}\RepairKitBackup\{1:yyyyMMdd_HHmmss}' -f $win.Drive, (Get-Date)
            try {
                New-Item -ItemType Directory -Path $backup -Force | Out-Null
                Copy-Item -LiteralPath $sys.Bcd -Destination "$backup\BCD" -Force
                Write-Good "Old boot configuration saved to $backup"
            } catch {
                Write-Warn "Could not back up the old boot configuration: $($_.Exception.Message)"
                if (-not (Confirm-Step 'Continue without a backup?')) { return }
            }
        }

        # The installed Windows' own bcdboot matches its boot files; WinPE's is the fallback.
        $tools = @("$($win.Drive)\Windows\System32\bcdboot.exe", 'bcdboot.exe')
        $bootArgs = @("$($win.Drive)\Windows", '/s', $sys.Letter, '/f', $mode)
        $ok = $false
        foreach ($t in $tools) { if ((Invoke-Tool $t $bootArgs) -eq 0) { $ok = $true; break } }
        if (-not $ok -and (Test-Path -LiteralPath $sys.Bcd)) {
            Write-Warn 'The existing boot configuration looks damaged. Renaming it and trying again.'
            (Get-Item -LiteralPath $sys.Bcd -Force).Attributes = 'Normal'
            Rename-Item -LiteralPath $sys.Bcd -NewName ('BCD.old_{0:HHmmss}' -f (Get-Date)) -Force
            foreach ($t in $tools) { if ((Invoke-Tool $t $bootArgs) -eq 0) { $ok = $true; break } }
        }
        if (-not $ok) { Write-Bad 'Boot files could not be written. Run option 9 on the disk, then try again.'; return }

        if ($mode -eq 'BIOS' -and (Confirm-Step 'Also rewrite the boot sector/MBR? (Say no if this PC uses GRUB or another boot manager)')) {
            $code = Invoke-Tool (Join-Path $PSScriptRoot 'bootsect.exe') @('/nt60', $sys.Letter, '/mbr')
            if ($code -ne 0) { Write-Bad 'The boot sector was not updated.'; return }
        }
        Write-Good 'Boot files rebuilt. Restart without the USB to test.'
    } finally { Dismount-SystemPartition $sys }
}

# ---------------------------------------------------------------- 6/7 updates

function Undo-PendingUpdate {
    $win = Select-Windows
    if (-not $win) { return }
    Write-Host 'Use this when Windows loops or fails to start after an update. The next start can take a long time.'
    if (-not (Confirm-Step 'Undo pending update actions?')) { return }
    if ((Invoke-Tool 'dism.exe' @("/Image:$($win.Drive)\", '/Cleanup-Image', '/RevertPendingActions')) -eq 0) { Write-Good 'Done. Restart and let Windows finish.' }
    else { Write-Bad 'DISM could not undo the pending actions.' }
}

function Remove-RecentUpdate {
    $win = Select-Windows
    if (-not $win) { return }
    Write-Log 'Reading installed updates...'
    $updates = @(Get-WindowsPackage -Path "$($win.Drive)\" |
        Where-Object { $_.PackageName -like 'Package_for_*' -and $_.PackageName -notlike '*ServicingStack*' -and "$($_.PackageState)" -in 'Installed', 'InstallPending' } |
        Sort-Object InstallTime -Descending | Select-Object -First 10)
    if ($updates.Count -eq 0) { Write-Warn 'No removable updates found.'; return }
    $u = Select-Item 'Which update should be removed? (newest first)' $updates { param($p) "$($p.InstallTime)  $($p.PackageState)  $($p.PackageName)" }
    if (-not $u -or -not (Confirm-Step "Remove $($u.PackageName)?")) { return }
    $code = Invoke-Tool 'dism.exe' @("/Image:$($win.Drive)\", '/Remove-Package', "/PackageName:$($u.PackageName)")
    if ($code -in 0, 3010) { Write-Good 'Update removed.' } else { Write-Bad 'The update was not removed. Some updates are permanent.' }
}

# ---------------------------------------------------------------- 8 system files

function Repair-SystemFiles {
    $win = Select-Windows
    if (-not $win) { return }
    $image = "/Image:$($win.Drive)\"
    $scratch = "$($win.Drive)\RepairKitScratch"
    New-Item -ItemType Directory -Path $scratch -Force | Out-Null
    try {
        Write-Log 'Step 1 of 3: checking the component store (can take 20 minutes or more)' 'White'
        $null = Invoke-Tool 'dism.exe' @($image, '/Cleanup-Image', '/ScanHealth', "/ScratchDir:$scratch")

        Write-Log 'Step 2 of 3: repairing the component store' 'White'
        $source = Get-DataDrive | ForEach-Object { "$($_.Drive)\sources\install.wim"; "$($_.Drive)\sources\install.esd" } |
            Where-Object { Test-Path $_ } | Select-Object -First 1
        $restore = @($image, '/Cleanup-Image', '/RestoreHealth', '/LimitAccess', "/ScratchDir:$scratch")
        if ($source) {
            Write-Log "Found Windows setup files: $source"
            Write-Host "They must be the same release and language as the installed Windows ($($win.Version))."
            $null = Invoke-Tool 'dism.exe' @('/Get-ImageInfo', "/ImageFile:$source")
            $index = Read-Host 'Index of the matching edition (Enter to repair without it)'
            if ($index -match '^\d+$') {
                $kind = if ($source -like '*.esd') { 'esd' } else { 'wim' }
                $restore += "/Source:${kind}:${source}:$index"
            }
        } else {
            Write-Warn 'No Windows setup USB/ISO found. Plug one in for a better chance if this step fails.'
        }
        $dism = Invoke-Tool 'dism.exe' $restore
        if ($dism -eq 0) { Write-Good 'Component store is healthy.' } else { Write-Bad 'Component store was not repaired.' }

        Write-Log 'Step 3 of 3: checking protected system files' 'White'
        $sfc = Invoke-Tool 'sfc.exe' @('/scannow', "/offbootdir=$($win.Drive)\", "/offwindir=$($win.Drive)\Windows")
        if ($sfc -eq 0) { Write-Good 'SFC finished. Read its message above for the result.' }
        else { Write-Warn 'SFC did not complete here. Run "sfc /scannow" once Windows starts, or from the Windows setup USB (Shift+F10).' }
    } finally { Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue }
}

# ---------------------------------------------------------------- 9 disk check

function Test-DiskErrors {
    $drives = @(Get-DataDrive)
    if ($drives.Count -eq 0) { Write-Bad 'No drives found.'; return }
    $d = Select-Item 'Check which drive?' $drives { param($x) "$($x.Drive)  $($x.Label)  $($x.SizeGB) GB" }
    if (-not $d) { return }
    $sick = @(Get-PhysicalDisk | Where-Object { "$($_.HealthStatus)" -ne 'Healthy' })
    $modes = @(
        [pscustomobject]@{ Name = 'Check only (changes nothing)'; Args = @() }
        [pscustomobject]@{ Name = 'Fix file system errors'; Args = @('/f', '/x') }
        [pscustomobject]@{ Name = 'Fix errors and scan for bad sectors (can take hours)'; Args = @('/r', '/x') }
    )
    $m = Select-Item 'How?' $modes { param($x) $x.Name }
    if (-not $m) { return }
    if ($m.Args.Count -gt 0) {
        if ($sick.Count -gt 0) { Write-Bad "Failing disk: $($sick.FriendlyName -join ', '). Heavy repair can finish it off. Copy your files first (option 4)." }
        if (-not (Confirm-Step "Change the file system on $($d.Drive)?")) { return }
    }
    $code = Invoke-Tool 'chkdsk.exe' (@($d.Drive) + $m.Args)
    switch ($code) {
        0 { Write-Good 'No errors found.' }
        1 { Write-Good 'Errors were found and fixed.' }
        2 { Write-Warn 'Minor clean-up is possible; it was not done.' }
        default { Write-Bad "Errors remain or the check could not run (chkdsk code $code)." }
    }
}

# ---------------------------------------------------------------- 10 safe mode

function Set-SafeMode {
    $win = Select-Windows
    if (-not $win) { return }
    $sys = $null
    try {
        $sys = Mount-SystemPartition $win.Drive
        if (-not (Test-Path -LiteralPath $sys.Bcd)) { Write-Bad 'No boot configuration. Run option 5 first.'; return }
        $modes = @(
            [pscustomobject]@{ Name = 'Turn Safe Mode ON'; Args = @('/set', '{default}', 'safeboot', 'minimal') }
            [pscustomobject]@{ Name = 'Turn Safe Mode ON with networking'; Args = @('/set', '{default}', 'safeboot', 'network') }
            [pscustomobject]@{ Name = 'Turn Safe Mode OFF (normal start)'; Args = @('/deletevalue', '{default}', 'safeboot') }
        )
        $m = Select-Item 'Safe Mode for the default boot entry' $modes { param($x) $x.Name }
        if (-not $m) { return }
        if ((Invoke-Tool 'bcdedit.exe' (@('/store', $sys.Bcd) + $m.Args)) -eq 0) {
            Write-Good "$($m.Name): done."
            if ($m.Args[0] -eq '/set') {
                Write-Host 'Windows will start in Safe Mode EVERY time until you turn it off here or in msconfig.'
                Write-Host 'A PIN may not work in Safe Mode, so have the account password ready.'
            }
        } else { Write-Bad 'The setting was not changed (it may already be off).' }
    } finally { Dismount-SystemPartition $sys }
}

# ---------------------------------------------------------------- 11 logs

function Save-Logs {
    $targets = @(Get-DataDrive)
    if ($targets.Count -eq 0) { Write-Bad 'No drive to save to.'; return }
    $t = Select-Item 'Save logs to which drive?' $targets { param($d) "$($d.Drive)  $($d.Label)  $($d.FreeGB) GB free" }
    if (-not $t) { return }
    $dest = '{0}\RepairLogs_{1:yyyyMMdd_HHmm}' -f $t.Drive, (Get-Date)
    New-Item -ItemType Directory -Path $dest -Force | Out-Null
    Copy-Item -LiteralPath $script:LogFile -Destination $dest -ErrorAction SilentlyContinue
    foreach ($w in @(Get-WindowsInstall)) {
        $sub = New-Item -ItemType Directory -Path (Join-Path $dest ('Windows_' + $w.Drive[0])) -Force
        foreach ($f in 'System32\LogFiles\Srt\SrtTrail.txt', 'Logs\CBS\CBS.log', 'Logs\DISM\dism.log',
                       'System32\winevt\Logs\System.evtx', 'System32\winevt\Logs\Application.evtx', 'Minidump\*.dmp') {
            Copy-Item -Path "$($w.Drive)\Windows\$f" -Destination $sub.FullName -Force -ErrorAction SilentlyContinue
        }
    }
    Write-Good "Logs saved to $dest"
}

# ---------------------------------------------------------------- menu

function Show-Menu {
    while ($true) {
        Clear-Host
        Write-Host '=== Windows Repair Kit ===' -ForegroundColor White
        Write-Host @'

  START HERE
   1. Diagnose (changes nothing)
   2. Unlock a BitLocker drive
   3. Load a storage driver (disk not visible)
   4. Copy personal files to another drive

  REPAIR
   5. Rebuild boot files
   6. Undo a half-installed Windows update
   7. Remove a recent update
   8. Repair system files (DISM + SFC)
   9. Check a disk for errors
  10. Safe Mode on/off

  OTHER
  11. Save logs to a drive
   C. Command prompt     N. Notepad (browse files with File > Open)
   R. Restart            S. Shut down
'@
        $choice = (Read-Host 'Choose').Trim()
        try {
            switch ($choice) {
                '1'  { Show-Diagnosis }
                '2'  { Unlock-Drive }
                '3'  { Add-StorageDriver }
                '4'  { Copy-UserFiles }
                '5'  { Repair-BootFiles }
                '6'  { Undo-PendingUpdate }
                '7'  { Remove-RecentUpdate }
                '8'  { Repair-SystemFiles }
                '9'  { Test-DiskErrors }
                '10' { Set-SafeMode }
                '11' { Save-Logs }
                'c'  { Write-Host 'Type EXIT to come back.'; & cmd.exe; continue }
                'n'  { Start-Process notepad.exe; continue }
                'r'  { if (Confirm-Step 'Restart now?') { & wpeutil.exe reboot } }
                's'  { if (Confirm-Step 'Shut down now?') { & wpeutil.exe shutdown } }
                default { continue }
            }
        } catch { Write-Bad $_.Exception.Message }
        Read-Host "`nPress Enter for the menu" | Out-Null
    }
}

if (-not $NoMenu) { Show-Menu }
