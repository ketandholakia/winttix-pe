# ---------------------------------------------------------------- choosing bcdboot

# The display language of the installed Windows, such as de-DE. bcdboot uses
# en-us unless told otherwise. $null when it cannot be read.
function Get-WindowsLocale([string]$Drive, [string]$Mode) {
    $name = Get-InstallLanguage $Drive
    $folder = if ($Mode -eq 'UEFI') { 'EFI' } else { 'PCAT' }
    if ($name -and (Test-Path -LiteralPath "$Drive\Windows\Boot\$folder\$name")) { return $name }
    return $null
}

# The bcdboot programs worth trying, in order: the installed Windows' own, this
# boot image's, then an older one built in with -LegacyBcdboot.
# Windows 7's bcdboot has no /f switch: it is only used when this USB was
# started in the same firmware mode as that Windows.
function Get-BcdbootPlan($Windows, $Sys, [string]$Mode, [string]$Firmware, [string]$Locale, [string]$HostArch = (Get-PeHostArchitecture)) {
    $folder = if ($HostArch -eq 'x86') { 'x86' } else { 'amd64' }
    $tools = @(
        @{ Name = 'bcdboot of the installed Windows'; Path = "$($Windows.Drive)\Windows\System32\bcdboot.exe" }
        @{ Name = 'bcdboot of this boot USB';         Path = "$env:SystemRoot\System32\bcdboot.exe" }
        @{ Name = 'bundled older bcdboot';            Path = "$($script:KitRoot)\bcdboot\$folder\bcdboot.exe" }
    )
    foreach ($tool in $tools) {
        if (-not (Test-Path -LiteralPath $tool.Path)) { continue }
        # There is no 32-bit on 64-bit support in WinPE, and no 64-bit on 32-bit.
        if ((Get-PeArchitecture $tool.Path) -ne $HostArch) { continue }

        $hasF = $true
        if ((Get-KernelVersion $tool.Path) -match '^(\d+)\.(\d+)') {
            $hasF = [version]"$($Matches[1]).$($Matches[2])" -ge [version]'6.2'
        }
        if (-not $hasF -and $Firmware -ne $Mode) { continue }

        $arguments = @("$($Windows.Drive)\Windows", '/s', $Sys.Letter)
        if ($hasF) { $arguments += @('/f', $Mode) }
        if ($Locale) { $arguments += @('/l', $Locale) }
        [pscustomobject]@{ Name = $tool.Name; Path = $tool.Path; Arguments = $arguments }
    }
}

# ---------------------------------------------------------------- backup

# The RESCUE partition when there is one, otherwise a drive the technician picks.
function Select-BackupDrive($Sys) {
    $drives = @(Get-DataDrive | Where-Object { $_.Drive -ne $Sys.Letter })
    $rescue = $drives | Where-Object { $_.Label -eq 'RESCUE' } | Select-Object -First 1
    if ($rescue) { return $rescue.Drive }
    $d = Select-Item 'No RESCUE partition found. Save the boot backup to which drive?' $drives { param($x) "$($x.Drive)  $($x.Label)  $($x.FreeGB) GB free" }
    if ($d) { return $d.Drive }
    return $null
}

# Copies everything boot repair may overwrite. Throws if the copy is not complete.
function Backup-BootFiles($Sys, [string]$Root) {
    $folder = '{0}\RepairKitBackup\{1:yyyyMMdd_HHmmss_fff}' -f $Root, (Get-Date)
    $folder = (New-Item -ItemType Directory -Path $folder -Force).FullName
    $items = if ($Sys.Style -eq 'GPT') { 'EFI\Microsoft\Boot', 'EFI\Boot' } else { 'Boot', 'bootmgr' }
    foreach ($item in $items) {
        $source = "$($Sys.Letter)\$item"
        if (-not (Test-Path -LiteralPath $source)) { continue }
        $target = "$folder\$item"
        New-Item -ItemType Directory -Path (Split-Path $target) -Force | Out-Null
        Copy-Item -LiteralPath $source -Destination $target -Recurse -Force
    }
    if (Test-Path -LiteralPath $Sys.Bcd) {
        $copy = $folder + $Sys.Bcd.Substring($Sys.Letter.Length)
        if ((Get-FileHash -LiteralPath $copy).Hash -ne (Get-FileHash -LiteralPath $Sys.Bcd).Hash) { throw 'The BCD copy does not match the original.' }
    }
    return $folder
}

# Asks where to save and makes the backup. Returns the folder, '' when the
# technician chose to go on without one, or $null to stop.
function Request-BootBackup($Sys) {
    try {
        $root = Select-BackupDrive $Sys
        if (-not $root) { throw 'No drive chosen.' }
        $folder = Backup-BootFiles $Sys $root
        Write-Good "Current boot files saved to $folder"
        return $folder
    } catch {
        Write-Warn "Could not back up the boot files: $($_.Exception.Message)"
        if (Confirm-Step 'Continue WITHOUT a backup?') { return '' }
        return $null
    }
}

# Puts the saved files back over the boot partition.
function Restore-BootFiles([string]$Folder, $Sys) {
    foreach ($file in Get-ChildItem -LiteralPath $Folder -Recurse -Force -File) {
        $target = "$($Sys.Letter)$($file.FullName.Substring($Folder.Length))"
        if ($target -match '\\(mbr|vbr)\.bin$') { continue }
        New-Item -ItemType Directory -Path (Split-Path $target) -Force | Out-Null
        if (Test-Path -LiteralPath $target) { [IO.File]::SetAttributes($target, 'Normal') }
        Copy-Item -LiteralPath $file.FullName -Destination $target -Force
    }
}

# Saves the start of the disk and of the boot volume before bootsect changes them.
function Backup-BootSector($Sys, [string]$Folder) {
    [IO.File]::WriteAllBytes("$Folder\mbr.bin", (Read-RawStart "\\.\PhysicalDrive$($Sys.DiskNumber)"))
    [IO.File]::WriteAllBytes("$Folder\vbr.bin", (Read-RawStart "\\.\$($Sys.Letter)"))
}

# ---------------------------------------------------------------- 5 boot files

# True when the boot manager is in place and the store can be read.
function Test-BootResult($Sys, [string]$Drive) {
    $manager = if ($Sys.Style -eq 'GPT') { "$($Sys.Letter)\EFI\Microsoft\Boot\bootmgfw.efi" } else { "$($Sys.Letter)\bootmgr" }
    if (-not (Test-Path -LiteralPath $manager)) { return $false }
    $state = (Get-BcdState $Sys.Bcd $Drive).State
    if ($state -in 'Missing', 'Damaged') { return $false }
    if ($state -eq 'NoEntry') { Write-Warn "No boot entry for $Drive can be seen. Check by restarting." }
    return $true
}

function Invoke-BcdbootPlan([object[]]$Plan, $Sys, [string]$Drive) {
    foreach ($step in $Plan) {
        Write-Log "Trying the $($step.Name)"
        if ((Invoke-Tool $step.Path $step.Arguments) -ne 0) { continue }
        if (Test-BootResult $Sys $Drive) { return $true }
        Write-Warn 'It reported success but the boot files are not usable.'
    }
    return $false
}

function Repair-BootFiles {
    $win = Select-Windows
    if (-not $win -or -not (Test-RepairAllowed 'BootRepair' $win)) { return }
    $pick = Select-BootPartition $win.Drive
    if (-not (Confirm-DiskHealth @($pick.WindowsDisk, $pick.Partition.DiskNumber))) { return }
    $sys = $null
    try {
        $sys = Mount-SystemPartition $pick.Partition $pick.Style
        $mode = if ($sys.Style -eq 'GPT') { 'UEFI' } else { 'BIOS' }
        $fw = Get-FirmwareMode
        if ($fw -ne 'Unknown' -and $fw -ne $mode) {
            Write-Warn "This USB was started in $fw mode but Windows is installed for $mode. Restarting the USB in $mode mode first is better."
        }
        $plan = @(Get-BcdbootPlan $win $sys $mode $fw (Get-WindowsLocale $win.Drive $mode))
        if ($plan.Count -eq 0) {
            Write-Bad "No bcdboot here can repair this Windows. Restart the USB in $mode mode and try again."
            return
        }

        $before = Get-BcdState $sys.Bcd $win.Drive
        $others = @(Get-BcdOsEntry $before.Entries | Where-Object { $_.OsDevice -ne "partition=$($win.Drive)" -or $_.Path -match 'ntldr$' })
        if ($others.Count -gt 0) {
            Write-Warn 'The boot menu also starts:'
            foreach ($o in $others) { Write-Host "    $($o.Description)  ($($o.OsDevice)$($o.Device))" }
        }
        Write-Host "`nThis rewrites the $mode boot files for $($win.Name) on disk $($sys.DiskNumber), partition $($sys.PartitionNumber)."
        Write-Host 'Your files are not touched. If BitLocker is on, Windows may ask for the recovery key at next start.'
        if (-not (Confirm-Step 'Continue?')) { return }

        $backup = Request-BootBackup $sys
        if ($null -eq $backup) { return }

        $ok = $false
        $aside = $null
        try {
            $ok = Invoke-BcdbootPlan $plan $sys $win.Drive
            if (-not $ok -and (Test-Path -LiteralPath $sys.Bcd)) {
                Write-Warn 'The boot files could not be written.'
                $question = 'Set the old BCD aside and build a new one?'
                if ($before.State -in 'OK', 'NoEntry') {
                    Write-Warn 'The boot configuration (BCD) could be read, so it is probably not the cause.'
                    Write-Warn 'A full or faulty boot partition is more likely.'
                    $question = 'Set the old BCD aside and build a new one anyway?'
                } else {
                    Write-Warn 'The boot configuration (BCD) may be damaged.'
                }
                if ($others.Count -gt 0) { Write-Warn 'A new BCD will NOT list the other systems shown above.' }
                if (Confirm-Step $question) {
                    [IO.File]::SetAttributes($sys.Bcd, 'Normal')
                    $aside = '{0}.old_{1:HHmmss}' -f $sys.Bcd, (Get-Date)
                    Move-Item -LiteralPath $sys.Bcd -Destination $aside
                    $ok = Invoke-BcdbootPlan $plan $sys $win.Drive
                }
            }
        } finally {
            # Never leave the PC worse off than it was.
            if (-not $ok) {
                if ($aside -and (Test-Path -LiteralPath $aside)) {
                    Remove-Item -LiteralPath $sys.Bcd -Force -ErrorAction SilentlyContinue
                    Move-Item -LiteralPath $aside -Destination $sys.Bcd
                }
                if ($backup) {
                    try { Restore-BootFiles $backup $sys; Write-Good 'The previous boot files were put back.' }
                    catch { Write-Bad "Restoring failed: $($_.Exception.Message). The copy is in $backup" }
                }
            }
        }
        if (-not $ok) { Write-Bad 'Boot files could not be written. Check that the boot partition has free space, check the disk with option 9, then try again.'; return }

        if ($mode -eq 'BIOS') {
            if (@($script:WindowsCache | Where-Object { $_.Family -eq 'XP' }).Count -gt 0) {
                Write-Warn 'Windows XP was also found. A new boot sector starts XP only if the boot menu lists it.'
            }
            if (Confirm-Step 'Also rewrite the boot sector/MBR? (Say no if this PC uses GRUB or another boot manager)') {
                if ($backup) {
                    try { Backup-BootSector $sys $backup; Write-Good "Old boot sectors saved to $backup" }
                    catch {
                        Write-Warn "Could not save the boot sectors: $($_.Exception.Message)"
                        if (-not (Confirm-Step 'Rewrite them without a copy?')) { return }
                    }
                }
                $code = Invoke-Tool (Join-Path $script:KitRoot 'bootsect.exe') @('/nt60', $sys.Letter, '/mbr')
                if ($code -ne 0) { Write-Bad 'The boot sector was not updated.'; return }
            }
        }
        Write-Good 'Boot files rebuilt. Restart without the USB to test.'
    } finally { Dismount-SystemPartition $sys }
}

# ---------------------------------------------------------------- 10 safe mode

function Set-SafeMode {
    $win = Select-Windows
    if (-not $win -or -not (Test-RepairAllowed 'SafeMode' $win)) { return }
    $pick = Select-BootPartition $win.Drive
    if (-not (Confirm-DiskHealth @($pick.WindowsDisk, $pick.Partition.DiskNumber))) { return }
    $sys = $null
    try {
        $sys = Mount-SystemPartition $pick.Partition $pick.Style
        $state = Get-BcdState $sys.Bcd $win.Drive
        if ($state.State -ne 'OK') {
            Write-Bad "The boot configuration has no usable entry for $($win.Drive) (state: $($state.State)). Run option 5 first."
            return
        }
        # Never {default}: on a dual boot PC that can be another Windows.
        $entries = @(Get-BcdEntryForDrive $state.Entries $win.Drive)
        $entry = $entries[0]
        if ($entries.Count -gt 1) {
            $entry = Select-Item 'Which boot entry?' $entries { param($e) "$($e.Description)  $($e.Id)" }
            if (-not $entry) { return }
        }
        $modes = @(
            [pscustomobject]@{ Name = 'Turn Safe Mode ON'; Args = @('/set', $entry.Id, 'safeboot', 'minimal') }
            [pscustomobject]@{ Name = 'Turn Safe Mode ON with networking'; Args = @('/set', $entry.Id, 'safeboot', 'network') }
            [pscustomobject]@{ Name = 'Turn Safe Mode OFF (normal start)'; Args = @('/deletevalue', $entry.Id, 'safeboot') }
        )
        $m = Select-Item "Safe Mode for '$($entry.Description)' on $($win.Drive)" $modes { param($x) $x.Name }
        if (-not $m) { return }
        if (-not (Confirm-Step "$($m.Name)?")) { return }
        if ($null -eq (Request-BootBackup $sys)) { return }
        if ((Invoke-Tool 'bcdedit.exe' (@('/store', $sys.Bcd) + $m.Args)) -eq 0) {
            Write-Good "$($m.Name): done."
            if ($m.Args[0] -eq '/set') {
                Write-Host 'Windows will start in Safe Mode EVERY time until you turn it off here or in msconfig.'
                Write-Host 'A PIN may not work in Safe Mode, so have the account password ready.'
            }
        } else { Write-Bad 'The setting was not changed (it may already be off).' }
    } finally { Dismount-SystemPartition $sys }
}
