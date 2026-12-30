# ---------------------------------------------------------------- 1 diagnose

# Reports the state of the boot files for one Windows drive. Reads only.
function Test-BootSetup([string]$Drive, $Next) {
    try {
        $c = Get-BootPartitionCandidate $Drive
        $parts = if ($c.SameDisk.Count -gt 0) { $c.SameDisk } else { $c.OtherDisk }
        if ($parts.Count -eq 0) {
            Write-Bad "No boot partition found for $Drive"
            $Next.Add("Option 4: copy your files off. $Drive has no boot partition and this kit does not create one.")
            return
        }
        # Best result over all candidates: one good boot partition is enough.
        $rank = 'OK', 'Unknown', 'NoEntry', 'Damaged', 'Missing'
        $best = 'Missing'; $disk = $parts[0].DiskNumber
        foreach ($p in $parts) {
            $sys = $null
            try {
                $sys = Mount-SystemPartition $p $c.Style
                $state = (Get-BcdState $sys.Bcd $Drive).State
                if ($rank.IndexOf($state) -lt $rank.IndexOf($best)) { $best = $state; $disk = $p.DiskNumber }
            } finally { Dismount-SystemPartition $sys }
        }
        if ($c.SameDisk.Count -eq 0) { Write-Warn "The disk holding $Drive has no boot partition; checked disk $disk instead." }
        switch ($best) {
            'OK'      { Write-Good "Boot configuration (BCD) on disk $disk starts $Drive" }
            'Unknown' { Write-Warn 'The boot configuration (BCD) could not be checked.' }
            'NoEntry' { Write-Bad "The BCD has no entry that starts $Drive"; $Next.Add('Option 5: rebuild the boot files.') }
            'Damaged' { Write-Bad 'Boot configuration (BCD) is damaged'; $Next.Add('Option 5: rebuild the boot files.') }
            'Missing' { Write-Bad 'Boot configuration (BCD) is missing'; $Next.Add('Option 5: rebuild the boot files.') }
        }
    } catch {
        Write-Bad $_.Exception.Message
        $Next.Add("Option 4: copy your files off. The boot partition for $Drive could not be opened.")
    }
}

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

    foreach ($n in @(Get-SmartFailingDisk)) {
        Write-Bad "Disk $n predicts its own failure (SMART)"
        $next.Add('Option 4: copy your files off BEFORE any repair. A disk reports a problem.')
    }

    foreach ($l in @(Get-LockedDrive)) {
        Write-Warn "$l is locked by BitLocker"
        $next.Add("Option 2: unlock $l with its 48-digit recovery key.")
    }

    $installs = @(Get-WindowsInstall)
    $script:WindowsCache = $installs
    if ($installs.Count -eq 0) {
        Write-Bad 'No Windows installation found.'
        $next.Add('No Windows was found. Check for a locked drive (option 2) or a missing storage driver (option 3).')
    }

    foreach ($w in $installs) {
        Write-Log "`n$($w.Name) on $($w.Drive)" 'White'
        if ($w.Source -eq 'kernel') { Write-Warn 'The registry could not be read. The version is taken from the kernel file and may be older than the real one.' }
        $boot = Get-RepairSupport 'BootRepair' $w
        if (-not $boot.Allowed) {
            Write-Warn $boot.Reason
            $next.Add("Option 4: copy your files off $($w.Drive). Option 9 can check the disk. $($boot.Reason)")
        }
        if ($w.FreeGB -lt 1) {
            Write-Warn "Only $($w.FreeGB) GB free"
            $next.Add("Free some space on $($w.Drive). A full drive can stop Windows from starting.")
        }
        if ($boot.Allowed) { Test-BootSetup $w.Drive $next }

        if ((Get-RepairSupport 'UndoPending' $w).Allowed -and (Test-Path "$($w.Drive)\Windows\WinSxS\pending.xml")) {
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
