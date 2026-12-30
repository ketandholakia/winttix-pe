<#
.SYNOPSIS
  Builds the Windows Repair Kit as a bootable ISO, a bootable USB drive, or both.
.EXAMPLE
  .\Build-RepairMedia.ps1 -IsoPath C:\Temp\RepairKit.iso
.EXAMPLE
  .\Build-RepairMedia.ps1 -UsbDrive E: -DriverPath D:\Drivers\VMD
  ERASES the whole USB disk that holds E:, after asking.
.PARAMETER DriverPath
  Folder of extracted drivers (.inf) to build in, e.g. Intel RST/VMD or network.
.PARAMETER ExtraTools
  Folder of portable 64-bit tools; available as X:\Tools after booting.
.PARAMETER SecureBootCA
  Which Microsoft certificate signs the boot manager: 2011 (default) or 2023.
#>
#Requires -Version 5.1
#Requires -RunAsAdministrator
[CmdletBinding()]
param(
    [string]$IsoPath,
    [ValidatePattern('^[A-Za-z]:?\\?$')][string]$UsbDrive,
    [string]$DriverPath,
    [string]$ExtraTools,
    [ValidateSet('2011', '2023')][string]$SecureBootCA = '2011',
    [string]$WorkDir = (Join-Path $env:SystemDrive 'WinRepairKit_Build')
)
$ErrorActionPreference = 'Stop'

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

# ---------------------------------------------------------------- checks

if (-not $IsoPath -and -not $UsbDrive) { throw 'Say what to build: -IsoPath C:\Temp\RepairKit.iso and/or -UsbDrive E:' }

# Make every path absolute: DISM and cmd do not share PowerShell's current folder.
$resolve = { param($p) if ($p) { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($p) } }
$IsoPath    = & $resolve $IsoPath
$DriverPath = & $resolve $DriverPath
$ExtraTools = & $resolve $ExtraTools
$WorkDir    = & $resolve $WorkDir

$kits = (Get-ItemProperty 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows Kits\Installed Roots', 'HKLM:\SOFTWARE\Microsoft\Windows Kits\Installed Roots' -ErrorAction SilentlyContinue |
    Where-Object { $_.KitsRoot10 } | Select-Object -First 1).KitsRoot10
if (-not $kits) { $kits = "${env:ProgramFiles(x86)}\Windows Kits\10\" }
$adk     = Join-Path $kits 'Assessment and Deployment Kit'
$peRoot  = Join-Path $adk 'Windows Preinstallation Environment'
$ocs     = Join-Path $peRoot 'amd64\WinPE_OCs'
$dism    = Join-Path $adk 'Deployment Tools\amd64\DISM\dism.exe'
$bootsect = Join-Path $adk 'Deployment Tools\amd64\BCDBoot\bootsect.exe'
$adkUrl  = 'https://learn.microsoft.com/windows-hardware/get-started/adk-install'
if (-not (Test-Path $dism)) { throw "Windows ADK (Deployment Tools) not found. Install it from $adkUrl" }
if (-not (Test-Path $ocs))  { throw "The Windows PE add-on for the ADK (amd64) not found. It is a separate download: $adkUrl" }
if ($SecureBootCA -eq '2023' -and -not (Select-String -Path "$peRoot\MakeWinPEMedia.cmd" -Pattern 'bootex' -Quiet)) {
    throw 'This ADK is too old for -SecureBootCA 2023. It needs ADK 10.1.26100.2454 or later.'
}
foreach ($p in $DriverPath, $ExtraTools) { if ($p -and -not (Test-Path -LiteralPath $p)) { throw "Folder not found: $p" } }
$payload = Join-Path $PSScriptRoot 'payload'
foreach ($f in 'Repair.ps1', 'startnet.cmd') { if (-not (Test-Path "$payload\$f")) { throw "Missing payload\$f. Extract the whole zip first." } }

# Validate and confirm the USB disk now, not after a ten minute build.
$usbDisk = $null
if ($UsbDrive) {
    $letter  = $UsbDrive.Substring(0, 1).ToUpper()
    $usbDisk = Get-Partition -DriveLetter $letter | Get-Disk
    if ("$($usbDisk.BusType)" -ne 'USB')            { throw "${letter}: is on a $($usbDisk.BusType) disk, not a USB drive. Refusing to erase it." }
    if ($usbDisk.IsBoot -or $usbDisk.IsSystem)      { throw "${letter}: is on the disk Windows runs from. Refusing to erase it." }
    if ($usbDisk.Size -lt 2GB)                      { throw 'The USB drive is too small (2 GB minimum).' }
    foreach ($p in $PSScriptRoot, $WorkDir, $IsoPath, $DriverPath, $ExtraTools) {
        if (-not $p) { continue }
        $q = Split-Path -Qualifier $p -ErrorAction SilentlyContinue
        if ($q) {
            $onDisk = (Get-Partition -DriveLetter $q[0] -ErrorAction SilentlyContinue).DiskNumber
            if ($onDisk -eq $usbDisk.Number) { throw "$p is on the USB drive that would be erased. Move it first." }
        }
    }
    Write-Host "`nEVERYTHING on this disk will be erased, including all its partitions:" -ForegroundColor Red
    Write-Host ("  Disk {0}: {1}, {2:N1} GB" -f $usbDisk.Number, $usbDisk.FriendlyName, ($usbDisk.Size / 1GB))
    Get-Partition -DiskNumber $usbDisk.Number | Get-Volume -ErrorAction SilentlyContinue |
        ForEach-Object { Write-Host ("    {0}: {1}  {2:N1} GB" -f $_.DriveLetter, $_.FileSystemLabel, ($_.Size / 1GB)) }
    if ((Read-Host 'Type ERASE to continue') -cne 'ERASE') { Write-Host 'Cancelled. Nothing was changed.'; return }
}

# ---------------------------------------------------------------- image

$marker = Join-Path $WorkDir '.winrepairkit'
if (Test-Path -LiteralPath $WorkDir) {
    if (-not (Test-Path -LiteralPath $marker)) { throw "$WorkDir already exists and was not made by this script. Choose another -WorkDir." }
    if (Test-Path "$WorkDir\pe\mount\Windows") {   # left over from an interrupted run
        & $dism /Unmount-Image "/MountDir:$WorkDir\pe\mount" /Discard | Out-Host
    }
    Remove-Item -LiteralPath $WorkDir -Recurse -Force
}
New-Item -ItemType Directory -Path $WorkDir | Out-Null
New-Item -ItemType File -Path $marker | Out-Null
$pe    = Join-Path $WorkDir 'pe'
$mount = Join-Path $pe 'mount'

Step 'Creating WinPE working files'
Invoke-AdkCommand "copype amd64 `"$pe`""
if (-not (Test-Path "$pe\media\sources\boot.wim")) { throw 'copype did not create boot.wim' }

Step 'Mounting the boot image'
Invoke-Native $dism @('/Mount-Image', "/ImageFile:$pe\media\sources\boot.wim", '/Index:1', "/MountDir:$mount")
$saved = $false
try {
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
    New-Item -ItemType Directory -Path "$mount\RepairKit" -Force | Out-Null
    Copy-Item "$payload\Repair.ps1", $bootsect -Destination "$mount\RepairKit"
    Copy-Item "$payload\startnet.cmd" -Destination "$mount\Windows\System32\startnet.cmd" -Force
    if ($ExtraTools) { Copy-Item -LiteralPath $ExtraTools -Destination "$mount\Tools" -Recurse }
    Invoke-Native $dism @("/Image:$mount", '/Set-ScratchSpace:512')

    Step 'Saving the boot image'
    Invoke-Native $dism @('/Unmount-Image', "/MountDir:$mount", '/Commit')
    $saved = $true
} finally {
    if (-not $saved) { & $dism /Unmount-Image "/MountDir:$mount" /Discard | Out-Host }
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
    # Disk numbers can change if something was plugged in meanwhile: check again.
    $now = Get-Disk -Number $usbDisk.Number
    if ($now.UniqueId -ne $usbDisk.UniqueId -or $now.Size -ne $usbDisk.Size -or "$($now.BusType)" -ne 'USB') {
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
    Step "Writing the USB drive ${letter}:"
    Invoke-AdkCommand "MakeWinPEMedia /UFD /F `"$pe`" ${letter}:$bootex"
    if (-not (Test-Path "${letter}:\sources\boot.wim")) { throw 'The USB drive was not written correctly.' }
}

Step 'Done'
if ($IsoPath) { Write-Host "ISO: $IsoPath" }
if ($usbDisk) { Write-Host "USB: ${letter}: is ready to boot" }
Write-Host "You can delete $WorkDir"
