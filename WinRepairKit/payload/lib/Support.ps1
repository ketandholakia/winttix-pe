# ---------------------------------------------------------------- support table

# The one place that says which repairs each Windows version gets.
# BitLocker unlock and driver loading do not depend on the installed Windows.
$script:ClientModern = @('7', '8', '8.1', '10', '11')
$script:AllFamilies  = @('XP', 'Vista', '7', '8', '8.1', '10', '11', 'Server', 'Unknown')

$script:SupportTable = [ordered]@{
    Rescue       = @{ Menu = '4';  Families = $script:AllFamilies }
    BootRepair   = @{ Menu = '5';  Families = $script:ClientModern }
    UndoPending  = @{ Menu = '6';  Families = $script:ClientModern }
    RemoveUpdate = @{ Menu = '7';  Families = $script:ClientModern }
    SystemFiles  = @{ Menu = '8';  Families = $script:ClientModern }
    DiskCheck    = @{ Menu = '9';  Families = $script:AllFamilies }
    SafeMode     = @{ Menu = '10'; Families = $script:ClientModern }
    SaveLogs     = @{ Menu = '11'; Families = $script:AllFamilies }
}

# Architecture of the running WinPE: x64 or x86.
function Get-PeHostArchitecture {
    if ($env:PROCESSOR_ARCHITECTURE -eq 'x86') { 'x86' } else { 'x64' }
}

function Get-RepairSupport([string]$Repair, $Windows, [string]$HostArch = (Get-PeHostArchitecture)) {
    $row = $script:SupportTable[$Repair]
    if (-not $row) { throw "Unknown repair: $Repair" }
    $result = [pscustomobject]@{ Allowed = $true; Reason = ''; SfcOnly = $false }
    $deny = { param($why) $result.Allowed = $false; $result.Reason = $why; $result }

    if ($Windows.Family -notin $row.Families) {
        switch ($Windows.Family) {
            { $_ -in 'XP', 'Vista' } { return (& $deny "On Windows $_ only file rescue and disk check are safe.") }
            'Server'                 { return (& $deny 'Windows Server is not supported by this kit.') }
            default                  { return (& $deny 'The Windows version could not be identified.') }
        }
    }

    if ($row.Families.Count -eq $script:AllFamilies.Count) { return $result }   # harmless everywhere

    if ($Windows.Arch -notin 'x86', 'x64') { return (& $deny "$($Windows.Arch) Windows is not supported.") }

    $usesDism = $Repair -in 'UndoPending', 'RemoveUpdate', 'SystemFiles'
    if ($usesDism -and $Windows.Arch -eq 'x86' -and $HostArch -eq 'x64') {
        return (& $deny 'This 32-bit Windows needs the 32-bit boot image; the 64-bit one cannot service it.')
    }
    if ($usesDism -and $Windows.Arch -eq 'x64' -and $HostArch -eq 'x86') {
        return (& $deny 'This 64-bit Windows needs the 64-bit boot image.')
    }
    # Windows 7 has no /RestoreHealth, whichever DISM is used.
    if ($Repair -eq 'SystemFiles' -and $Windows.Family -eq '7') { $result.SfcOnly = $true }
    if ($usesDism -and $Windows.Family -in '7', '8' -and $HostArch -eq 'x64') {
        if ($Repair -ne 'SystemFiles') { return (& $deny "DISM in this boot image cannot service Windows $($Windows.Family).") }
        $result.SfcOnly = $true
    }
    return $result
}

# Used by every repair after a Windows installation has been chosen.
function Test-RepairAllowed([string]$Repair, $Windows) {
    $support = Get-RepairSupport $Repair $Windows
    if (-not $support.Allowed) { Write-Bad "Not done. $($support.Reason)" }
    return $support.Allowed
}

# Text to add to a menu entry that fits none of the installations found.
function Get-MenuNote([string]$Menu, [object[]]$Installs) {
    $repair = $script:SupportTable.Keys | Where-Object { $script:SupportTable[$_].Menu -eq $Menu } | Select-Object -First 1
    if (-not $repair -or -not $Installs) { return '' }
    $reason = ''
    foreach ($w in $Installs) {
        $support = Get-RepairSupport $repair $w
        if ($support.Allowed) { return '' }
        $reason = $support.Reason
    }
    return "  [not available: $reason]"
}
