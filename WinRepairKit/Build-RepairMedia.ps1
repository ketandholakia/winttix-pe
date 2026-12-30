<#
.SYNOPSIS
  Builds the Windows Repair Kit as a bootable ISO, a bootable USB drive, or both.
.EXAMPLE
  .\Build-RepairMedia.ps1 -IsoPath C:\Temp\RepairKit.iso
  64-bit media.
.EXAMPLE
  .\Build-RepairMedia.ps1 -UsbDrive E: -X86BootWim D:\boot_x86.wim
  ERASES the whole USB disk that holds E:, after asking. Legacy BIOS PCs get a
  menu with both images; 64-bit UEFI PCs start the 64-bit image.
.EXAMPLE
  .\Build-RepairMedia.ps1 -Architecture x86 -BootWimPath C:\Temp\boot_x86.wim
  Run on a PC or VM with the Windows 10 2004 ADK and WinPE add-on. Makes the
  file to pass as -X86BootWim.
.EXAMPLE
  .\Build-RepairMedia.ps1 -Architecture x86 -UsbDrive E:
  A 32-bit only stick, for 32-bit UEFI PCs.
.PARAMETER Architecture
  amd64 (default, needs ADK 10.1.26100.9457) or x86 (needs the 2004 ADK).
.PARAMETER BootWimPath
  Also save the finished boot.wim here.
.PARAMETER X86BootWim
  A 32-bit boot.wim made with -Architecture x86. Without it the media is 64-bit only.
.PARAMETER DriverPath
  Folder of extracted drivers (.inf) to build in, e.g. Intel RST/VMD or network.
.PARAMETER LegacyBcdboot
  Folder holding amd64\bcdboot.exe (or x86\bcdboot.exe) from an older Windows ADK.
  Boot repair tries it when newer versions fail on an old Windows.
.PARAMETER ExtraTools
  Folder of portable tools; available as X:\Tools after booting.
.PARAMETER SecureBootCA
  Which Microsoft certificate signs the boot manager: 2011 (default) or 2023.
#>
#Requires -Version 5.1
#Requires -RunAsAdministrator
[CmdletBinding()]
param(
    [string]$IsoPath,
    [ValidatePattern('^[A-Za-z]:?\\?$')][string]$UsbDrive,
    [ValidateSet('amd64', 'x86')][string]$Architecture = 'amd64',
    [string]$BootWimPath,
    [string]$X86BootWim,
    [string]$DriverPath,
    [string]$ExtraTools,
    [string]$LegacyBcdboot,
    [ValidateSet('2011', '2023')][string]$SecureBootCA = '2011',
    [string]$WorkDir = (Join-Path $env:SystemDrive 'WinRepairKit_Build')
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'build\BuildFunctions.ps1')

function Step([string]$Text) { Write-Host "`n== $Text" -ForegroundColor Cyan }

function Invoke-Native([string]$Exe, [string[]]$Arguments) {
    $ErrorActionPreference = 'Continue'
    & $Exe @Arguments | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "$(Split-Path $Exe -Leaf) failed with code $LASTEXITCODE" }
}

# copype and MakeWinPEMedia only work inside the ADK command environment.
function Invoke-AdkCommand([string]$CommandLine) {
    $cmdFile = Join-Path $env:TEMP "repairkit_$PID.cmd"
    Set-Content -LiteralPath $cmdFile -Encoding Default -Value @(
        '@echo off'
        "call `"$adk\Deployment Tools\DandISetEnv.bat`" >nul"
        "call $CommandLine"
        'exit /b %errorlevel%'
    )
    try { Invoke-Native "$env:SystemRoot\System32\cmd.exe" @('/d', '/c', $cmdFile) }
    finally { Remove-Item -LiteralPath $cmdFile -Force -ErrorAction SilentlyContinue }
}

# Mounts a boot image, runs the change, and saves it. Any failure discards it.
function Update-BootImage([string]$Wim, [string]$Mount, [scriptblock]$Change) {
    New-Item -ItemType Directory -Path $Mount -Force | Out-Null
    Invoke-Native $dism @('/Mount-Image', "/ImageFile:$Wim", '/Index:1', "/MountDir:$Mount")
    $saved = $false
    try {
        & $Change $Mount
        Step 'Saving the boot image'
        Invoke-Native $dism @('/Unmount-Image', "/MountDir:$Mount", '/Commit')
        $saved = $true
    } finally {
        if (-not $saved) { & $dism /Unmount-Image "/MountDir:$Mount" /Discard | Out-Host }
    }
}

# ---------------------------------------------------------------- checks

if (-not $IsoPath -and -not $UsbDrive -and -not $BootWimPath) {
    throw 'Say what to build: -IsoPath C:\Temp\RepairKit.iso, -UsbDrive E: and/or -BootWimPath C:\Temp\boot_x86.wim'
}
if ($X86BootWim -and $Architecture -ne 'amd64') { throw '-X86BootWim only applies to the 64-bit build.' }
if ($Architecture -eq 'x86' -and $SecureBootCA -eq '2023') { throw 'The 32-bit WinPE add-on cannot make 2023 CA media. Leave out -SecureBootCA.' }

# Make every path absolute: DISM and cmd do not share PowerShell's current folder.
$resolve = { param($p) if ($p) { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($p) } }
$IsoPath       = & $resolve $IsoPath
$BootWimPath   = & $resolve $BootWimPath
$X86BootWim    = & $resolve $X86BootWim
$DriverPath    = & $resolve $DriverPath
$ExtraTools    = & $resolve $ExtraTools
$LegacyBcdboot = & $resolve $LegacyBcdboot
$WorkDir       = & $resolve $WorkDir

$kits = (Get-ItemProperty 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows Kits\Installed Roots', 'HKLM:\SOFTWARE\Microsoft\Windows Kits\Installed Roots' -ErrorAction SilentlyContinue |
    Where-Object { $_.KitsRoot10 } | Select-Object -First 1).KitsRoot10
if (-not $kits) { $kits = "${env:ProgramFiles(x86)}\Windows Kits\10\" }
$adk     = Join-Path $kits 'Assessment and Deployment Kit'
$peRoot  = Join-Path $adk 'Windows Preinstallation Environment'
$ocs     = Join-Path $peRoot "$Architecture\WinPE_OCs"
$hostDir = if ($env:PROCESSOR_ARCHITECTURE -eq 'x86') { 'x86' } else { 'amd64' }
$dism    = Join-Path $adk "Deployment Tools\$hostDir\DISM\dism.exe"
$bootsect = Join-Path $adk "Deployment Tools\$Architecture\BCDBoot\bootsect.exe"
$adkUrl  = 'https://learn.microsoft.com/windows-hardware/get-started/adk-install'
if (-not (Test-Path $dism)) { throw "Windows ADK (Deployment Tools) not found. Install it from $adkUrl" }
if (-not (Test-Path $ocs))  { throw "The Windows PE add-on ($Architecture) was not found. It is a separate download: $adkUrl" }
if (-not (Test-Path $bootsect)) { throw "Not found: $bootsect" }
if ($SecureBootCA -eq '2023' -and -not (Select-String -Path "$peRoot\MakeWinPEMedia.cmd" -Pattern 'bootex' -Quiet)) {
    throw 'This ADK is too old for -SecureBootCA 2023. It needs ADK 10.1.26100.2454 or later.'
}
foreach ($p in $DriverPath, $ExtraTools, $X86BootWim) { if ($p -and -not (Test-Path -LiteralPath $p)) { throw "Not found: $p" } }
if ($X86BootWim) { Assert-BootImage $X86BootWim 'x86' }
$payload = Join-Path $PSScriptRoot 'payload'
$modules = 'Common', 'Detect', 'Support', 'Disk', 'Bcd', 'Diagnose', 'Boot', 'Sources', 'SystemFiles', 'Tools' | ForEach-Object { "lib\$_.ps1" }
foreach ($f in @('Repair.ps1', 'startnet.cmd') + $modules) { if (-not (Test-Path "$payload\$f")) { throw "Missing payload\$f. Extract the whole zip first." } }

$oldBcdboot = $null
if ($LegacyBcdboot) {
    $oldBcdboot = Join-Path $LegacyBcdboot "$Architecture\bcdboot.exe"
    if (-not (Test-Path -LiteralPath $oldBcdboot)) { throw "Not found: $oldBcdboot" }
    $signature = Get-AuthenticodeSignature -LiteralPath $oldBcdboot
    if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') {
        throw "$oldBcdboot is not signed by Microsoft. It will not be put on the repair media."
    }
}

# Check the USB disk now, so a wrong drive fails before a ten minute build.
# ERASE is asked for later, right before the disk is wiped.
$usbDisk = $null
if ($UsbDrive) {
    $letter  = $UsbDrive.Substring(0, 1).ToUpper()
    $usbDisk = Get-Partition -DriveLetter $letter | Get-Disk
    if ("$($usbDisk.BusType)" -ne 'USB')            { throw "${letter}: is on a $($usbDisk.BusType) disk, not a USB drive. Refusing to erase it." }
    if ($usbDisk.IsBoot -or $usbDisk.IsSystem)      { throw "${letter}: is on the disk Windows runs from. Refusing to erase it." }
    if ($usbDisk.Size -lt 2GB)                      { throw 'The USB drive is too small (2 GB minimum).' }
    foreach ($p in $PSScriptRoot, $WorkDir, $IsoPath, $BootWimPath, $X86BootWim, $DriverPath, $ExtraTools, $LegacyBcdboot) {
        if (-not $p) { continue }
        $q = Split-Path -Qualifier $p -ErrorAction SilentlyContinue
        if ($q) {
            $onDisk = (Get-Partition -DriveLetter $q[0] -ErrorAction SilentlyContinue).DiskNumber
            if ($onDisk -eq $usbDisk.Number) { throw "$p is on the USB drive that would be erased. Move it first." }
        }
    }
}

# ---------------------------------------------------------------- image

$marker = Join-Path $WorkDir '.winrepairkit'
if (Test-Path -LiteralPath $WorkDir) {
    if (-not (Test-Path -LiteralPath $marker)) { throw "$WorkDir already exists and was not made by this script. Choose another -WorkDir." }
    foreach ($left in "$WorkDir\pe\mount", "$WorkDir\mount_x86") {   # from an interrupted run
        if (-not (Test-Path "$left\Windows")) { continue }
        & $dism /Unmount-Image "/MountDir:$left" /Discard | Out-Host
        # Deleting a folder that is still mounted would delete inside the image.
        if (Test-Path "$left\Windows") { throw "$left is still mounted. Run: dism /Cleanup-Mountpoints, then try again." }
    }
    Remove-Item -LiteralPath $WorkDir -Recurse -Force
}
New-Item -ItemType Directory -Path $WorkDir | Out-Null
New-Item -ItemType File -Path $marker | Out-Null
$pe = Join-Path $WorkDir 'pe'

Step "Creating WinPE working files ($Architecture)"
Invoke-AdkCommand "copype $Architecture `"$pe`""
$bootWim = "$pe\media\sources\boot.wim"
if (-not (Test-Path $bootWim)) { throw 'copype did not create boot.wim' }
Assert-BootImage $bootWim $Architecture

Step 'Mounting the boot image'
Update-BootImage $bootWim "$pe\mount" {
    param($mount)
    Step 'Adding PowerShell, storage, DISM and BitLocker support'
    # Order matters: each component depends on the ones before it.
    foreach ($name in 'WinPE-WMI', 'WinPE-NetFx', 'WinPE-Scripting', 'WinPE-PowerShell', 'WinPE-StorageWMI',
                      'WinPE-DismCmdlets', 'WinPE-SecureStartup', 'WinPE-EnhancedStorage') {
        Write-Host "-- $name"
        Invoke-Native $dism @("/Image:$mount", '/Add-Package', "/PackagePath:$ocs\$name.cab")
        $lang = "$ocs\en-us\${name}_en-us.cab"
        if (Test-Path $lang) { Invoke-Native $dism @("/Image:$mount", '/Add-Package', "/PackagePath:$lang") }
    }
    if ($DriverPath) {
        Step 'Adding drivers'
        Invoke-Native $dism @("/Image:$mount", '/Add-Driver', "/Driver:$DriverPath", '/Recurse')
    }
    Step 'Adding the repair menu'
    Copy-RepairPayload $payload $mount
    Copy-Item -LiteralPath $bootsect -Destination "$mount\RepairKit"
    if ($oldBcdboot) {
        New-Item -ItemType Directory -Path "$mount\RepairKit\bcdboot\$Architecture" -Force | Out-Null
        Copy-Item -LiteralPath $oldBcdboot -Destination "$mount\RepairKit\bcdboot\$Architecture"
    }
    if ($ExtraTools) { Copy-Item -LiteralPath $ExtraTools -Destination "$mount\Tools" -Recurse }
    Invoke-Native $dism @("/Image:$mount", '/Set-ScratchSpace:512')
    if (-not (Test-Path "$mount\Windows\System32\sfc.exe")) {
        Write-Warning 'This boot image has no sfc.exe. Option 8 will run DISM only.'
    }
}

if ($BootWimPath) {
    Step "Saving $BootWimPath"
    $dir = Split-Path $BootWimPath
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
    Copy-Item -LiteralPath $bootWim -Destination $BootWimPath -Force
}

if ($X86BootWim) {
    Step 'Adding the 32-bit image'
    $x86 = "$pe\media\sources\boot_x86.wim"
    Copy-Item -LiteralPath $X86BootWim -Destination $x86
    [IO.File]::SetAttributes($x86, 'Normal')
    # Bring its menu up to the same version as the 64-bit one.
    Update-BootImage $x86 "$WorkDir\mount_x86" {
        param($mount)
        foreach ($need in 'Windows\System32\WindowsPowerShell\v1.0\powershell.exe', 'RepairKit\bootsect.exe') {
            if (-not (Test-Path "$mount\$need")) { throw "$X86BootWim has no $need. Make it with -Architecture x86 -BootWimPath." }
        }
        Copy-RepairPayload $payload $mount
    }
    Add-BiosX86Entry "$pe\media\Boot\BCD"
}

# ---------------------------------------------------------------- media

$bootex = if ($SecureBootCA -eq '2023') { ' /bootex' } else { '' }

if ($IsoPath) {
    Step "Writing $IsoPath"
    $isoDir = Split-Path $IsoPath
    if (-not (Test-Path -LiteralPath $isoDir)) { New-Item -ItemType Directory -Path $isoDir | Out-Null }
    Invoke-AdkCommand "MakeWinPEMedia /ISO /F `"$pe`" `"$IsoPath`"$bootex"
    if (-not (Test-Path -LiteralPath $IsoPath)) { throw 'The ISO was not created.' }
}

if ($usbDisk) {
    Step "Preparing USB disk $($usbDisk.Number)"
    Write-Host "`nEVERYTHING on this disk will be erased, including all its partitions:" -ForegroundColor Red
    Write-Host ("  Disk {0}: {1}, {2:N1} GB" -f $usbDisk.Number, $usbDisk.FriendlyName, ($usbDisk.Size / 1GB))
    Get-Partition -DiskNumber $usbDisk.Number | Get-Volume -ErrorAction SilentlyContinue |
        ForEach-Object { Write-Host ("    {0}: {1}  {2:N1} GB" -f $_.DriveLetter, $_.FileSystemLabel, ($_.Size / 1GB)) }
    if ((Read-Host 'Type ERASE to continue') -cne 'ERASE') { Write-Host 'Cancelled. The USB drive was not changed.'; return }
    # Disk numbers can change if something was plugged in meanwhile: check again.
    $now = Get-Disk -Number $usbDisk.Number
    if ($now.UniqueId -ne $usbDisk.UniqueId -or $now.Size -ne $usbDisk.Size -or "$($now.BusType)" -ne 'USB' -or
        $now.IsBoot -or $now.IsSystem -or (Get-Partition -DriveLetter $letter).DiskNumber -ne $usbDisk.Number) {
        throw 'The USB drives changed during the build. Nothing was erased. Run the script again.'
    }
    $lines = @("select disk $($usbDisk.Number)", 'clean', 'convert mbr noerr')
    if ($usbDisk.Size -ge 7GB) {
        $lines += 'create partition primary size=4096', 'format fs=fat32 quick label=REPAIR', 'active', "assign letter=$letter",
                  'create partition primary', 'format fs=ntfs quick label=RESCUE', 'assign'
    } else {
        $lines += 'create partition primary', 'format fs=fat32 quick label=REPAIR', 'active', "assign letter=$letter"
    }
    $dp = Join-Path $WorkDir 'diskpart.txt'
    Set-Content -LiteralPath $dp -Value $lines -Encoding Ascii
    Invoke-Native "$env:SystemRoot\System32\diskpart.exe" @('/s', $dp)
    $rescue = Get-Partition -DiskNumber $usbDisk.Number | Get-Volume -ErrorAction SilentlyContinue |
        Where-Object { $_.FileSystemLabel -eq 'RESCUE' -and $_.DriveLetter } | Select-Object -First 1
    if ($rescue) { New-Item -ItemType Directory -Path "$($rescue.DriveLetter):\Sources" -Force | Out-Null }
    elseif ($usbDisk.Size -ge 7GB) { Write-Warning 'Create a Sources folder on the RESCUE partition yourself.' }
    Step "Writing the USB drive ${letter}:"
    Invoke-AdkCommand "MakeWinPEMedia /UFD /F `"$pe`" ${letter}:$bootex"
    if (-not (Test-Path "${letter}:\sources\boot.wim")) { throw 'The USB drive was not written correctly.' }
    # MakeWinPEMedia formats the partition again, under its own label.
    Set-Volume -DriveLetter $letter -NewFileSystemLabel 'REPAIR'
}

Step 'Done'
if ($BootWimPath) { Write-Host "Boot image: $BootWimPath" }
if ($IsoPath) { Write-Host "ISO: $IsoPath" }
if ($usbDisk) { Write-Host "USB: ${letter}: is ready to boot" }
Write-Host "You can delete $WorkDir"
