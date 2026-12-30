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

# ---------------------------------------------------------------- version

# Architecture of an .exe or .dll from its PE header: x86, x64, ARM64 or $null.
function Get-PeArchitecture([string]$Path) {
    try {
        $stream = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
        try {
            $reader = New-Object IO.BinaryReader($stream)
            if ($reader.ReadUInt16() -ne 0x5A4D) { return $null }   # MZ
            $stream.Position = 0x3C
            $stream.Position = $reader.ReadInt32()
            if ($reader.ReadUInt32() -ne 0x4550) { return $null }   # PE
            switch ([int]$reader.ReadUInt16()) {
                0x014C  { 'x86' }
                0x8664  { 'x64' }
                0xAA64  { 'ARM64' }
                default { $null }
            }
        } finally { $stream.Dispose() }
    } catch { return $null }
}

function Get-KernelVersion([string]$Path) {
    try { return (Get-Item -LiteralPath $Path -Force).VersionInfo.ProductVersion } catch { return $null }
}

function Invoke-Reg([string[]]$Arguments) {
    $ErrorActionPreference = 'Continue'   # reg.exe writes errors to stderr
    $null = & reg.exe @Arguments 2>&1
    return $LASTEXITCODE
}

# Reads one key from a hive loaded under HKLM. Every handle is closed
# before returning, otherwise the hive cannot be unloaded.
function Read-HiveKey([string]$HiveName, [string]$SubKey) {
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey("$HiveName\$SubKey")
    if (-not $key) { return $null }
    try {
        $values = @{}
        foreach ($n in $key.GetValueNames()) { $values[$n] = $key.GetValue($n) }
        return $values
    } finally { $key.Close() }
}

# Loads a COPY of an offline hive, never the original, and always unloads it.
# Returns a hashtable of the values of one key, or $null.
function Get-OfflineRegistry([string]$Drive, [string]$Hive = 'SOFTWARE', [string]$SubKey = 'Microsoft\Windows NT\CurrentVersion') {
    $source = "$Drive\Windows\System32\config\$Hive"
    if (-not (Test-Path -LiteralPath $source)) { return $null }
    $id = [guid]::NewGuid().ToString('N')
    $temp = Join-Path ([IO.Path]::GetTempPath()) "rkhive_$id"
    $name = "RepairKit_$id"
    $loaded = $false
    try {
        New-Item -ItemType Directory -Path $temp -Force | Out-Null
        # The .LOG files hold changes not yet written to the hive.
        foreach ($suffix in '', '.LOG1', '.LOG2') {
            if (Test-Path -LiteralPath "$source$suffix") {
                Copy-Item -LiteralPath "$source$suffix" -Destination "$temp\$Hive$suffix" -Force
                [IO.File]::SetAttributes("$temp\$Hive$suffix", 'Normal')
            }
        }
        if ((Invoke-Reg @('load', "HKLM\$name", "$temp\$Hive")) -ne 0) { return $null }
        $loaded = $true
        return (Read-HiveKey $name $SubKey)
    } catch {
        Write-Warn "Could not read the registry on ${Drive}: $($_.Exception.Message)"
        return $null
    } finally {
        if ($loaded) {
            $code = -1
            for ($i = 0; $i -lt 3 -and $code -ne 0; $i++) {
                [gc]::Collect()
                [gc]::WaitForPendingFinalizers()
                $code = Invoke-Reg @('unload', "HKLM\$name")
            }
            if ($code -ne 0) { Write-Warn "A temporary registry hive stayed loaded (HKLM\$name). Restart the repair USB before going on." }
        }
        Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Get-FamilyFromNumber([string]$MajorMinor, [int]$Build) {
    switch ($MajorMinor) {
        '10.0'  { if ($Build -ge 22000) { '11' } else { '10' } }
        '6.3'   { '8.1' }
        '6.2'   { '8' }
        '6.1'   { '7' }
        '6.0'   { 'Vista' }
        '5.2'   { 'XP' }
        '5.1'   { 'XP' }
        default { 'Unknown' }
    }
}

# Turns raw registry values and kernel facts into one description. No disk access.
function ConvertTo-WindowsInfo([hashtable]$Registry, [string]$KernelVersion, [string]$PeArchitecture) {
    if (-not $Registry) { $Registry = @{} }
    $build = 0; $ubr = $null; $majorMinor = ''; $source = 'registry'

    $number = "$($Registry['CurrentBuild'])"
    if (-not $number) { $number = "$($Registry['CurrentBuildNumber'])" }
    [void][int]::TryParse($number, [ref]$build)

    # Windows 10 and 11 still say CurrentVersion 6.3, so look at the major number first.
    if ($null -ne $Registry['CurrentMajorVersionNumber']) {
        $majorMinor = '{0}.{1}' -f $Registry['CurrentMajorVersionNumber'], [int]$Registry['CurrentMinorVersionNumber']
    } elseif ($Registry['CurrentVersion']) {
        $majorMinor = "$($Registry['CurrentVersion'])"
    }
    if ($null -ne $Registry['UBR']) { $ubr = [int]$Registry['UBR'] }

    $kernelMajorMinor = ''; $kernelBuild = 0
    if ($KernelVersion -match '^(\d+\.\d+)\.(\d+)') { $kernelMajorMinor = $Matches[1]; $kernelBuild = [int]$Matches[2] }

    if (-not $majorMinor -or -not $build) {
        $source = 'kernel'
        $majorMinor = $kernelMajorMinor
        $build = $kernelBuild
        $ubr = $null
    }

    $family = Get-FamilyFromNumber $majorMinor $build
    # An old kernel wins over the registry: it decides what is safe to run.
    if ($kernelMajorMinor -in '5.1', '5.2', '6.0') { $family = Get-FamilyFromNumber $kernelMajorMinor $kernelBuild }
    $product = "$($Registry['ProductName'])"
    if ("$($Registry['InstallationType'])" -like 'Server*' -or $product -match 'Server') { $family = 'Server' }
    elseif ($majorMinor -eq '5.2' -and $product -and $product -notmatch 'XP') { $family = 'Server' }

    $release = ''
    if ($family -in '10', '11' -and $source -eq 'registry') {
        $release = "$($Registry['DisplayVersion'])"
        if (-not $release) { $release = "$($Registry['ReleaseId'])" }
        if (-not $release -and $build -eq 10240) { $release = '1507' }
        if (-not $release -and $build -eq 10586) { $release = '1511' }
    } elseif ("$($Registry['CSDVersion'])" -match 'Service Pack (\d)') {
        $release = "SP$($Matches[1])"
    }

    $arch = $null
    if ("$($Registry['BuildLabEx'])" -match '\.(amd64|x86|arm64)(fre|chk)') {
        $arch = @{ amd64 = 'x64'; x86 = 'x86'; arm64 = 'ARM64' }[$Matches[1]]
    }
    if (-not $arch) { $arch = $PeArchitecture }
    if (-not $arch) { $arch = 'Unknown' }

    # 22H2 runs on the 19041 base, 25H2 on 26100: BuildLabEx keeps the base.
    $base = if ("$($Registry['BuildLabEx'])" -match '^(\d+)\.') { [int]$Matches[1] }
            elseif ($kernelBuild) { $kernelBuild } else { $build }

    $edition = "$($Registry['EditionID'])"
    $label = switch ($family) {
        'Server'  { 'Windows Server' }
        'Unknown' { 'Unknown Windows' }
        default   { "Windows $family" }
    }
    $full = if ($null -ne $ubr) { "$build.$ubr" } else { "$build" }
    $name = (@($label, $release, $edition, $arch) | Where-Object { $_ }) -join ' '

    [pscustomobject]@{
        Family = $family; Release = $release; Build = $build; BaseBuild = $base; UBR = $ubr
        Edition = $edition; Arch = $arch; Source = $source
        Version = $full; Name = "$name (build $full)"
    }
}

# ---------------------------------------------------------------- installations

function Get-WindowsInstall {
    foreach ($d in Get-DataDrive) {
        $system32 = "$($d.Drive)\Windows\System32"
        $kernel = "$system32\ntoskrnl.exe"
        if ((Test-Path "$system32\config\SYSTEM") -and (Test-Path $kernel)) {
            $info = ConvertTo-WindowsInfo (Get-OfflineRegistry $d.Drive) (Get-KernelVersion $kernel) (Get-PeArchitecture $kernel)
            $info | Add-Member -NotePropertyName Drive -NotePropertyValue $d.Drive
            $info | Add-Member -NotePropertyName SizeGB -NotePropertyValue $d.SizeGB
            $info | Add-Member -NotePropertyName FreeGB -NotePropertyValue $d.FreeGB
            $info
        }
    }
}

# Reading the registry takes a while, so the menu reuses the last result.
# Repairs never use this cache.
function Get-CachedWindowsInstall {
    if ($null -eq $script:WindowsCache) { $script:WindowsCache = @(Get-WindowsInstall) }
    return $script:WindowsCache
}

function Reset-WindowsCache { $script:WindowsCache = $null }

function Select-Windows {
    $found = @(Get-WindowsInstall)
    $script:WindowsCache = $found
    if ($found.Count -eq 0) {
        Write-Bad 'No Windows installation found.'
        foreach ($l in @(Get-LockedDrive)) { Write-Warn "$l is locked by BitLocker. Use menu option 2 first." }
        Write-Host 'If the internal disk is missing completely, load its storage driver (option 3).'
        return $null
    }
    if ($found.Count -eq 1) {
        Write-Log "Using $($found[0].Name) on $($found[0].Drive)"
        return $found[0]
    }
    Select-Item 'Which Windows installation?' $found { param($w) "$($w.Drive)  $($w.Name), $($w.SizeGB) GB" }
}
