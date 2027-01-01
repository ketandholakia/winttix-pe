# ---------------------------------------------------------------- reading the BCD

# Turns "bcdedit /enum all /v" output into one object per entry.
function ConvertFrom-BcdText([string[]]$Lines) {
    $entry = $null
    foreach ($line in @($Lines) + '') {
        if ($line -match '^\s*$') {
            if ($entry -and $entry.Id) { [pscustomobject]$entry }
            $entry = $null
        } elseif ($line -match '^-{3,}\s*$') {
            continue
        } elseif ($line -match '^(identifier|device|osdevice|path|description)\s+(.*\S)') {
            if (-not $entry) { $entry = [ordered]@{ Id = ''; Device = ''; OsDevice = ''; Path = ''; Description = '' } }
            $key = if ($Matches[1] -eq 'identifier') { 'Id' } else { $Matches[1] }
            $entry[$key] = $Matches[2]
        }
    }
}

# Runs bcdedit on a COPY of the store: opening a store writes to it, and looking
# must change nothing. Returns Code and Lines.
function Get-BcdText([string]$Bcd) {
    $temp = Join-Path ([IO.Path]::GetTempPath()) ('rkbcd_' + [guid]::NewGuid().ToString('N'))
    try {
        New-Item -ItemType Directory -Path $temp -Force | Out-Null
        Copy-Item -LiteralPath $Bcd -Destination "$temp\BCD" -Force
        [IO.File]::SetAttributes("$temp\BCD", 'Normal')
        $ErrorActionPreference = 'Continue'
        $lines = @(& bcdedit.exe /store "$temp\BCD" /enum all /v 2>&1 | ForEach-Object { "$_" })
        [pscustomobject]@{ Code = $LASTEXITCODE; Lines = $lines }
    } finally { Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue }
}

# Entries that start an operating system (Windows loaders and NTLDR). The
# Recovery Environment also uses winload, but it is part of a Windows, not
# another one.
function Get-BcdOsEntry($Entries) {
    @($Entries | Where-Object { $_.Path -match '(winload\.(exe|efi)|ntldr)$' -and $_.OsDevice -notmatch '^ramdisk=.*\\winre\.wim' })
}

function Get-BcdEntryForDrive($Entries, [string]$Drive) {
    @(Get-BcdOsEntry $Entries | Where-Object { $_.OsDevice -eq "partition=$Drive" -and $_.Path -notmatch 'ntldr$' })
}

# State is Missing, Damaged, NoEntry (nothing starts this Windows), OK or Unknown.
function Get-BcdState([string]$Bcd, [string]$Drive) {
    $state = [pscustomobject]@{ State = 'Missing'; Entries = @() }
    if (-not (Test-Path -LiteralPath $Bcd)) { return $state }
    try { $text = Get-BcdText $Bcd }
    catch { $state.State = 'Unknown'; return $state }
    if ($text.Code -ne 0) { $state.State = 'Damaged'; return $state }
    $state.Entries = @(ConvertFrom-BcdText $text.Lines)
    $state.State = if (@(Get-BcdEntryForDrive $state.Entries $Drive).Count -gt 0) { 'OK' } else { 'NoEntry' }
    return $state
}
