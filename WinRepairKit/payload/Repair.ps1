# Windows Repair Kit - menu that runs inside WinPE (Windows PowerShell 5.1).
# Keep this file ASCII: PowerShell 5.1 reads files without a BOM as ANSI.
param([switch]$NoMenu)   # -NoMenu loads the functions only (used for testing)

$ErrorActionPreference = 'Stop'
$script:LogFile = Join-Path ([IO.Path]::GetTempPath()) 'WinRepairKit.log'
$script:EspType = '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'
$script:KitRoot = $PSScriptRoot

foreach ($part in 'Common', 'Detect', 'Support', 'Disk', 'Bcd', 'Diagnose', 'Boot', 'Sources', 'SystemFiles', 'Tools') {
    . (Join-Path $PSScriptRoot "lib\$part.ps1")
}

# ---------------------------------------------------------------- menu

# Prints the menu, naming the Windows found and why an entry does not apply.
function Show-MenuText([string]$Text) {
    $installs = @()
    try { $installs = @(Get-CachedWindowsInstall) }
    catch { Write-Warn "Could not look for Windows: $($_.Exception.Message)" }
    $bits = if ((Get-PeHostArchitecture) -eq 'x86') { '32-bit' } else { '64-bit' }
    Write-Host "  This is the $bits boot image."
    foreach ($w in $installs) { Write-Host "  Found: $($w.Name) on $($w.Drive)" }
    foreach ($line in $Text -split "`r?`n") {
        if ($line -match '^\s*(\d+)\.\s') { $line += Get-MenuNote $Matches[1] $installs }
        Write-Host $line
    }
}

function Show-Menu {
    while ($true) {
        Clear-Host
        Write-Host '=== Windows Repair Kit ===' -ForegroundColor White
        $text = @'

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
        Show-MenuText $text
        $choice = (Read-Host 'Choose').Trim()
        $pause = $true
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
                'c'  { Write-Host 'Type EXIT to come back.'; & cmd.exe; $pause = $false }
                'n'  { Start-Process notepad.exe; $pause = $false }
                'r'  { if (Confirm-Step 'Restart now?') { & wpeutil.exe reboot } }
                's'  { if (Confirm-Step 'Shut down now?') { & wpeutil.exe shutdown } }
                default { $pause = $false }
            }
        } catch { Write-Bad $_.Exception.Message }
        if ($pause) { Read-Host "`nPress Enter for the menu" | Out-Null }
    }
}

if (-not $NoMenu) { Show-Menu }
