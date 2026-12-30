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
    if ((Invoke-Tool 'manage-bde.exe' @('-unlock', $drive, '-RecoveryPassword', $key) -Private) -eq 0) { Reset-WindowsCache; Write-Good "$drive unlocked." }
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
    Reset-WindowsCache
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
    # XP keeps user files in Documents and Settings and has other AppData names.
    $folder = 'Users'
    $appData = @('AppData')
    if (-not (Test-Path -LiteralPath "$($win.Drive)\Users")) {
        $folder = 'Documents and Settings'
        $appData = @('Application Data', 'Local Settings')
    }
    $toolArgs = @("$($win.Drive)\$folder", "$dest\$folder", '/E', '/B', '/XJ', '/COPY:DAT', '/DCOPY:T', '/R:1', '/W:1', '/NP', '/NDL', '/TEE', "/LOG:$log")
    if (-not (Confirm-Step 'Include AppData (browser profiles, Outlook data; much slower)?')) { $toolArgs += @('/XD') + $appData }
    $code = Invoke-Tool 'robocopy.exe' $toolArgs -Direct
    if (Test-Path -LiteralPath $dest) { Copy-Item -LiteralPath $log -Destination "$dest\rescue.log" -ErrorAction SilentlyContinue }
    if ($code -ge 0 -and $code -lt 8) { Write-Good "Files copied to $dest" }
    else { Write-Bad "Some files were NOT copied (robocopy code $code). See $dest\rescue.log" }
    Write-Host "Only the $folder folder was copied. OneDrive files that were online-only are not on this disk."
}

# ---------------------------------------------------------------- 6/7 updates

function Undo-PendingUpdate {
    $win = Select-Windows
    if (-not $win -or -not (Test-RepairAllowed 'UndoPending' $win)) { return }
    if (-not (Confirm-DriveHealth $win.Drive)) { return }
    Write-Host 'Use this when Windows loops or fails to start after an update. The next start can take a long time.'
    if (-not (Confirm-Step 'Undo pending update actions?')) { return }
    if ((Invoke-DismImage $win @('/Cleanup-Image', '/RevertPendingActions')) -eq 0) { Write-Good 'Done. Restart and let Windows finish.' }
    else { Write-Bad 'DISM could not undo the pending actions.' }
}

function Remove-RecentUpdate {
    $win = Select-Windows
    if (-not $win -or -not (Test-RepairAllowed 'RemoveUpdate' $win)) { return }
    if (-not (Confirm-DriveHealth $win.Drive)) { return }
    Write-Log 'Reading installed updates...'
    $updates = @(Get-WindowsPackage -Path "$($win.Drive)\" |
        Where-Object { $_.PackageName -like 'Package_for_*' -and $_.PackageName -notlike '*ServicingStack*' -and "$($_.PackageState)" -in 'Installed', 'InstallPending' } |
        Sort-Object InstallTime -Descending | Select-Object -First 10)
    if ($updates.Count -eq 0) { Write-Warn 'No removable updates found.'; return }
    $u = Select-Item 'Which update should be removed? (newest first)' $updates { param($p) "$($p.InstallTime)  $($p.PackageState)  $($p.PackageName)" }
    if (-not $u -or -not (Confirm-Step "Remove $($u.PackageName)?")) { return }
    $code = Invoke-DismImage $win @('/Remove-Package', "/PackageName:$($u.PackageName)")
    if ($code -in 0, 3010) { Write-Good 'Update removed.' } else { Write-Bad 'The update was not removed. Some updates are permanent.' }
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
