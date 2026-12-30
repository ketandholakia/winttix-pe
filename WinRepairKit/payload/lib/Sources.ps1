# ---------------------------------------------------------------- repair sources

# The display language Windows was installed with, such as de-DE, or $null.
function Get-InstallLanguage([string]$Drive) {
    $values = Get-OfflineRegistry $Drive 'SYSTEM' 'ControlSet001\Control\Nls\Language'
    if (-not $values -or -not $values['InstallLanguage']) { return $null }
    try { return [Globalization.CultureInfo]::GetCultureInfo([Convert]::ToInt32($values['InstallLanguage'], 16)).Name }
    catch { return $null }
}

# Every ready drive, including DVDs and mounted ISOs, except the WinPE RAM disk.
function Get-SourceDrive {
    [IO.DriveInfo]::GetDrives() |
        Where-Object { $_.DriveType -in 'Fixed', 'Removable', 'CDRom' -and $_.IsReady } |
        ForEach-Object { [pscustomobject]@{ Drive = $_.Name.Substring(0, 2); Label = $_.VolumeLabel } } |
        Where-Object { $_.Drive -ne $env:SystemDrive }
}

# WIM, ESD and ISO files under RESCUE\Sources (up to three folders deep, so
# extracted ISOs are found), plus install.wim/esd on any setup USB or DVD.
function Find-SourceFile {
    $found = foreach ($d in Get-SourceDrive) {
        if ($d.Label -eq 'RESCUE' -and (Test-Path -LiteralPath "$($d.Drive)\Sources")) {
            Get-ChildItem -LiteralPath "$($d.Drive)\Sources" -Recurse -Depth 3 -File -ErrorAction SilentlyContinue |
                Where-Object { $_.Extension -in '.wim', '.esd', '.iso' -and $_.Name -notin 'boot.wim', 'winre.wim' } |
                ForEach-Object { $_.FullName }
        }
        foreach ($name in 'install.wim', 'install.esd') {
            $path = "$($d.Drive)\sources\$name"
            if (Test-Path -LiteralPath $path) { (Get-Item -LiteralPath $path).FullName }
        }
    }
    @($found | Sort-Object -Unique)
}

# One object per Windows image in a WIM or ESD file.
function Get-SourceImage([string]$Path) {
    foreach ($basic in Get-WindowsImage -ImagePath $Path) {
        $image = Get-WindowsImage -ImagePath $Path -Index $basic.ImageIndex
        [pscustomobject]@{
            Path     = $Path
            Index    = [int]$image.ImageIndex
            Name     = $image.ImageName
            Version  = "$($image.MajorVersion).$($image.MinorVersion)"
            Build    = [int]$image.Build
            Revision = [int]$image.SPBuild
            Arch     = @{ 0 = 'x86'; 9 = 'x64'; 12 = 'ARM64' }[[int]$image.Architecture]
            Edition  = $image.EditionId
            Languages = @($image.Languages | ForEach-Object { "$_" -replace '\s*\(.*\)$', '' })
        }
    }
}

# Returns '' when the image can repair this Windows, otherwise why not.
# Several releases share one set of files (Windows 10 2004 to 22H2 all report
# 19041), so the image may carry the installed build or the base build below it.
function Test-SourceImage($Image, $Windows, [string]$Language) {
    $version = @{ '7' = '6.1'; '8' = '6.2'; '8.1' = '6.3'; '10' = '10.0'; '11' = '10.0' }[$Windows.Family]
    if ($Image.Version -ne $version) { return "it is Windows version $($Image.Version), not $version" }
    if ($Image.Build -ne $Windows.Build -and $Image.Build -ne $Windows.BaseBuild) {
        return "it is build $($Image.Build), the installed Windows is build $($Windows.Build)"
    }
    if ($Image.Arch -ne $Windows.Arch) { return "it is $($Image.Arch), not $($Windows.Arch)" }
    if (-not $Windows.Edition) { return 'the installed edition could not be read' }
    if ($Image.Edition -ne $Windows.Edition) { return "it is the $($Image.Edition) edition, not $($Windows.Edition)" }
    if (-not $Language) { return 'the installed language could not be read' }
    if ($Language -notin $Image.Languages) { return "it is $($Image.Languages -join ', '), not $Language" }
    return ''
}

# Mounts an ISO read-only and returns its drive (such as F:), or $null.
function Mount-SourceIso([string]$Path) {
    try {
        $null = Mount-DiskImage -ImagePath $Path -ErrorAction Stop
        for ($i = 0; $i -lt 5; $i++) {
            $volume = Get-DiskImage -ImagePath $Path | Get-Volume
            if ($volume.DriveLetter) { return "$($volume.DriveLetter):" }
            Start-Sleep -Seconds 1
        }
    } catch { Write-Log "Mounting failed: $($_.Exception.Message)" }
    Dismount-SourceIso $Path
    return $null
}

function Dismount-SourceIso([string]$Path) {
    try { $null = Dismount-DiskImage -ImagePath $Path -ErrorAction Stop } catch { Write-Log "Could not dismount $Path" }
}

# Looks through all sources. Match is the best usable image or $null; Rejected
# says why the others did not fit; Mounted lists ISOs the caller must dismount.
function Find-RepairSource($Windows, [string]$Language) {
    $matching = @()
    $rejected = @()
    $mounted = @()
    foreach ($file in Find-SourceFile) {
        $path = $file
        if ($file -like '*.iso') {
            $drive = Mount-SourceIso $file
            if (-not $drive) {
                $rejected += "${file}: this boot USB could not open the ISO. Extract it into its own folder under RESCUE\Sources."
                continue
            }
            $mounted += $file
            $path = "$drive\sources\install.wim"
            if (-not (Test-Path -LiteralPath $path)) { $path = "$drive\sources\install.esd" }
            if (-not (Test-Path -LiteralPath $path)) { $rejected += "${file}: no install.wim or install.esd inside."; continue }
        }
        try { $images = @(Get-SourceImage $path) }
        catch { $rejected += "${file}: could not be read ($($_.Exception.Message))"; continue }
        $reasons = @()
        foreach ($image in $images) {
            $why = Test-SourceImage $image $Windows $Language
            if ($why) { $reasons += $why } else { $matching += $image }
        }
        if ($images.Count -gt 0 -and $reasons.Count -eq $images.Count) {
            # The image of the same edition explains the mismatch best.
            $best = $images | Where-Object { $_.Edition -eq $Windows.Edition } | Select-Object -First 1
            if (-not $best) { $best = $images[0] }
            $rejected += "${file}: $(Test-SourceImage $best $Windows $Language)"
        }
    }
    # Same build before base build, then the most updated.
    $match = $matching | Sort-Object @{ Expression = { $_.Build -eq $Windows.Build }; Descending = $true },
                                     @{ Expression = 'Revision'; Descending = $true } | Select-Object -First 1
    [pscustomobject]@{ Match = $match; Rejected = $rejected; Mounted = $mounted }
}
