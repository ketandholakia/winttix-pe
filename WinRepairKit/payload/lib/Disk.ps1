# ---------------------------------------------------------------- boot partition

function Test-HasLetter($Partition) {
    return ($Partition.DriveLetter -and [int][char]$Partition.DriveLetter -ne 0)
}

# Lists the partitions that could hold the boot files of a Windows drive: EFI
# system partitions for GPT, active partitions for MBR. No prompts, no changes.
function Get-BootPartitionCandidate([string]$WindowsDrive) {
    $winPart = Get-Partition -DriveLetter $WindowsDrive[0]
    $winDisk = Get-Disk -Number $winPart.DiskNumber
    $style   = "$($winDisk.PartitionStyle)"

    # Never consider USB disks: that is where this kit itself boots from.
    $disks = @(Get-Disk | Where-Object { "$($_.BusType)" -ne 'USB' -or $_.Number -eq $winDisk.Number })
    $all = @(Get-Partition | Where-Object { $_.DiskNumber -in $disks.Number } | Where-Object {
        if ($style -eq 'GPT') { "$($_.GptType)" -eq $script:EspType } else { $_.IsActive }
    })
    [pscustomobject]@{
        Style      = $style
        DiskNumber = $winPart.DiskNumber
        SameDisk   = @($all | Where-Object { $_.DiskNumber -eq $winPart.DiskNumber })
        OtherDisk  = @($all | Where-Object { $_.DiskNumber -ne $winPart.DiskNumber })
    }
}

# Picks the boot partition, asking whenever the answer is not certain. A
# partition on another disk is never used without the technician choosing it.
function Select-BootPartition([string]$WindowsDrive) {
    $c = Get-BootPartitionCandidate $WindowsDrive
    $what = if ($c.Style -eq 'GPT') { 'EFI system partition' } else { 'active partition' }
    $label = { param($p) "Disk $($p.DiskNumber), partition $($p.PartitionNumber), $([math]::Round($p.Size / 1MB)) MB" }

    $part = $null
    if ($c.SameDisk.Count -eq 1) {
        $part = $c.SameDisk[0]
    } elseif ($c.SameDisk.Count -gt 1) {
        $part = Select-Item "Several boot partitions on disk $($c.DiskNumber). Which one belongs to $WindowsDrive?" $c.SameDisk $label
    } elseif ($c.OtherDisk.Count -gt 0) {
        Write-Warn "Disk $($c.DiskNumber), which holds $WindowsDrive, has no $what."
        Write-Warn 'Only other disks have one. Choose it only if you know this PC starts Windows from that disk.'
        $part = Select-Item 'Use a boot partition on ANOTHER disk?' $c.OtherDisk $label
    } else {
        throw "No $what found for $WindowsDrive. This kit does not create partitions or change partition flags. Copy your files off first (option 4)."
    }
    if (-not $part) { throw 'Cancelled. Nothing was changed.' }
    [pscustomobject]@{ Partition = $part; Style = $c.Style; WindowsDisk = $c.DiskNumber }
}

# Gives the partition a drive letter. Pass the result to Dismount-SystemPartition.
function Mount-SystemPartition($Partition, [string]$Style) {
    $added = $false
    if (Test-HasLetter $Partition) {
        $letter = "$($Partition.DriveLetter):"
    } else {
        $used = @([IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name.Substring(0, 1) })
        $free = @('S', 'T', 'U', 'V', 'Q', 'P', 'O') | Where-Object { $_ -notin $used } | Select-Object -First 1
        if (-not $free) { throw 'No free drive letter for the boot partition.' }
        $letter = "${free}:"
        Add-PartitionAccessPath -DiskNumber $Partition.DiskNumber -PartitionNumber $Partition.PartitionNumber -AccessPath $letter
        $added = $true
    }
    $bcd = if ($Style -eq 'GPT') { "$letter\EFI\Microsoft\Boot\BCD" } else { "$letter\Boot\BCD" }
    [pscustomobject]@{
        Letter = $letter; Style = $Style; Bcd = $bcd; Added = $added
        DiskNumber = $Partition.DiskNumber; PartitionNumber = $Partition.PartitionNumber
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

# ---------------------------------------------------------------- disk health

# Disk numbers for which SMART predicts a failure. Empty when nothing is
# predicted or the disks do not report it.
function Get-SmartFailingDisk {
    try {
        $failing = @(Get-CimInstance -Namespace 'root\wmi' -ClassName MSStorageDriver_FailurePredictStatus -ErrorAction Stop |
            Where-Object { $_.PredictFailure })
        if ($failing.Count -eq 0) { return }
        foreach ($drive in Get-CimInstance -ClassName Win32_DiskDrive -ErrorAction Stop) {
            # InstanceName is the plug and play ID followed by _0.
            $pattern = [Management.Automation.WildcardPattern]::Escape($drive.PNPDeviceID) + '*'
            if ($failing | Where-Object { $_.InstanceName -like $pattern }) { [int]$drive.Index }
        }
    } catch { return }
}

# One line for each health problem on the given disks.
function Get-DiskHealthProblem([int[]]$DiskNumber) {
    $smart = @(Get-SmartFailingDisk)
    try { $physical = @(Get-PhysicalDisk) } catch { $physical = @() }
    foreach ($n in $DiskNumber | Select-Object -Unique) {
        $disk = $physical | Where-Object { "$($_.DeviceId)" -eq "$n" } | Select-Object -First 1
        if ($disk -and "$($disk.HealthStatus)" -ne 'Healthy') { "Disk $n ($($disk.FriendlyName)) reports health: $($disk.HealthStatus)" }
        if ($n -in $smart) { "Disk $n predicts its own failure (SMART)" }
    }
}

# Before any repair: warns about a sick disk and asks whether to go on anyway.
function Confirm-DiskHealth([int[]]$DiskNumber) {
    $problems = @(Get-DiskHealthProblem $DiskNumber)
    if ($problems.Count -eq 0) { return $true }
    foreach ($p in $problems) { Write-Bad $p }
    Write-Warn 'Copy the files off first (option 4). A repair can finish off a failing disk.'
    return (Confirm-Step 'Repair anyway?')
}

# The same, for repairs that only know the Windows drive.
function Confirm-DriveHealth([string]$Drive) {
    try { $number = (Get-Partition -DriveLetter $Drive[0]).DiskNumber }
    catch { Write-Warn "The disk health of $Drive could not be checked."; return $true }
    return (Confirm-DiskHealth @($number))
}

# ---------------------------------------------------------------- raw sectors

# CreateFileW without a compiler (WinPE cannot run Add-Type with source code).
function Get-CreateFileMethod {
    if (-not $script:CreateFile) {
        $assembly = [AppDomain]::CurrentDomain.DefineDynamicAssembly(
            (New-Object Reflection.AssemblyName('RepairKitNative')), [Reflection.Emit.AssemblyBuilderAccess]::Run)
        $type = $assembly.DefineDynamicModule('RepairKitNative').DefineType('RepairKit.Native', 'Public, Class')
        $method = $type.DefinePInvokeMethod('CreateFileW', 'kernel32.dll', 'Public, Static, PinvokeImpl',
            [Reflection.CallingConventions]::Standard, [Microsoft.Win32.SafeHandles.SafeFileHandle],
            [type[]]@([string], [uint32], [uint32], [IntPtr], [uint32], [uint32], [IntPtr]),
            [Runtime.InteropServices.CallingConvention]::Winapi, [Runtime.InteropServices.CharSet]::Unicode)
        $method.SetImplementationFlags('PreserveSig')
        $script:CreateFile = $type.CreateType().GetMethod('CreateFileW')
    }
    return $script:CreateFile
}

# Reads the first 8 KB of a disk (\\.\PhysicalDrive0) or volume (\\.\S:). Read only.
function Read-RawStart([string]$Path) {
    $read = [uint32]2147483648   # GENERIC_READ
    $handle = (Get-CreateFileMethod).Invoke($null, [object[]]@($Path, $read, [uint32]3, [IntPtr]::Zero, [uint32]3, [uint32]0, [IntPtr]::Zero))
    if ($handle.IsInvalid) { throw "Could not open $Path for reading." }
    $stream = New-Object IO.FileStream($handle, [IO.FileAccess]::Read)
    try {
        $buffer = New-Object byte[] 8192
        $count = $stream.Read($buffer, 0, $buffer.Length)
        if ($count -lt 512) { throw "Could not read $Path." }
        return , $buffer
    } finally { $stream.Dispose() }
}
