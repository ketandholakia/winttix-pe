# Helpers for Build-RepairMedia.ps1. Kept apart so they can be tested without
# an elevated prompt or the ADK.

# The WinPE builds this kit is made for: ADK 10.1.26100 (64-bit) and the
# Windows 10 version 2004 add-on (32-bit). 28000 is for Windows 11 26H1.
$script:WinPEBuild = @{ amd64 = 26100; x86 = 19041 }

# Throws unless the boot image has the expected architecture and build.
function Assert-BootImage([string]$Wim, [string]$Architecture) {
    $image = Get-WindowsImage -ImagePath $Wim -Index 1
    $found = @{ 0 = 'x86'; 9 = 'amd64'; 12 = 'arm64' }[[int]$image.Architecture]
    if ($found -ne $Architecture) { throw "$Wim is a $found image, not $Architecture." }
    $want = $script:WinPEBuild[$Architecture]
    if ([int]$image.Build -ne $want) {
        $need = if ($Architecture -eq 'x86') { 'the WinPE add-on for Windows 10, version 2004' }
                else { 'ADK 10.1.26100.9457 and its matching WinPE add-on' }
        throw "$Wim is WinPE build $($image.Build), not $want. Use $need."
    }
}

function Invoke-Bcdedit([string]$Store, [string[]]$Arguments) {
    $ErrorActionPreference = 'Continue'
    $output = & "$env:SystemRoot\System32\bcdedit.exe" /store $Store @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) { throw "bcdedit $($Arguments -join ' ') failed: $output" }
    return "$output"
}

# Adds the 32-bit image to the legacy BIOS boot menu. Only the BIOS store
# (media\Boot\BCD) is given here: the UEFI store keeps starting 64-bit only.
function Add-BiosX86Entry([string]$Store) {
    $null = Invoke-Bcdedit $Store @('/set', '{default}', 'description', 'Windows Repair Kit (64-bit)')
    $output = Invoke-Bcdedit $Store @('/copy', '{default}', '/d', 'Windows Repair Kit (32-bit)')
    if ($output -notmatch '\{[0-9a-fA-F]{8}-[0-9a-fA-F-]{27}\}') { throw "bcdedit did not report the new entry: $output" }
    $id = $Matches[0]
    $ramdisk = 'ramdisk=[boot]\sources\boot_x86.wim,{7619dcc8-fafe-11d9-b411-000476eba25f}'
    $null = Invoke-Bcdedit $Store @('/set', $id, 'device', $ramdisk)
    $null = Invoke-Bcdedit $Store @('/set', $id, 'osdevice', $ramdisk)
    $null = Invoke-Bcdedit $Store @('/displayorder', $id, '/addlast')
    $null = Invoke-Bcdedit $Store @('/set', '{bootmgr}', 'displaybootmenu', 'yes')
    $null = Invoke-Bcdedit $Store @('/timeout', '30')
}

# Puts the menu, its modules and the startup script into a mounted image.
function Copy-RepairPayload([string]$Payload, [string]$Mount) {
    New-Item -ItemType Directory -Path "$Mount\RepairKit" -Force | Out-Null
    Remove-Item -LiteralPath "$Mount\RepairKit\lib" -Recurse -Force -ErrorAction SilentlyContinue
    Copy-Item -LiteralPath "$Payload\Repair.ps1" -Destination "$Mount\RepairKit" -Force
    Copy-Item -LiteralPath "$Payload\lib" -Destination "$Mount\RepairKit" -Recurse -Force
    Copy-Item -LiteralPath "$Payload\startnet.cmd" -Destination "$Mount\Windows\System32\startnet.cmd" -Force
}
