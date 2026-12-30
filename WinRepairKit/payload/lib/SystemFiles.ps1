# ---------------------------------------------------------------- 8 system files

# DISM needs more room than the WinPE RAM disk has, so it works on the Windows
# drive. The folder is removed afterwards.
function Invoke-DismImage($Windows, [string[]]$Arguments) {
    $scratch = "$($Windows.Drive)\RepairKitScratch"
    New-Item -ItemType Directory -Path $scratch -Force | Out-Null
    try { Invoke-Tool 'dism.exe' (@("/Image:$($Windows.Drive)\") + $Arguments + "/ScratchDir:$scratch") }
    finally { Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue }
}

function Invoke-SfcOffline($Windows) {
    $sfc = Invoke-Tool 'sfc.exe' @('/scannow', "/offbootdir=$($Windows.Drive)\", "/offwindir=$($Windows.Drive)\Windows")
    if ($sfc -eq 0) { Write-Good 'SFC finished. Read its message above for the result.' }
    else { Write-Warn 'SFC did not complete here. Start the PC from a Windows setup USB of the same release, press Shift+F10, and run sfc /scannow with the same /offbootdir and /offwindir.' }
}

function Show-RepairSource($Source, $Windows) {
    $image = $Source.Match
    if ($image) {
        Write-Good "Repair source: $($image.Path), index $($image.Index) ($($image.Name), build $($image.Build).$($image.Revision))"
        if ($image.Build -ne $Windows.Build) {
            Write-Warn "The source reports base build $($image.Build); the installed Windows is $($Windows.Build). Releases that share a base cannot be told apart from the image."
        }
        if ($null -ne $Windows.UBR -and $image.Revision -lt $Windows.UBR) {
            Write-Warn 'The source is older than the installed updates. DISM may not find every file it needs.'
        }
        return
    }
    Write-Bad 'No matching repair source was found.'
    foreach ($r in $Source.Rejected) { Write-Log "  $r" }
    Write-Host "Put an ISO, WIM or ESD of $($Windows.Name), in the same language, into RESCUE\Sources."
}

function Repair-SystemFiles {
    $win = Select-Windows
    if (-not $win) { return }
    $support = Get-RepairSupport 'SystemFiles' $win
    if (-not $support.Allowed) { Write-Bad "Not done. $($support.Reason)"; return }
    if (-not (Confirm-DriveHealth $win.Drive)) { return }

    if ($support.SfcOnly) {
        Write-Host "DISM here cannot repair Windows $($win.Family), so only SFC will run."
        Write-Host "This checks and replaces damaged Windows system files on $($win.Drive). Your files are not touched."
        if (-not (Confirm-Step 'Continue?')) { return }
        Write-Log 'Checking protected system files' 'White'
        Invoke-SfcOffline $win
        return
    }

    Write-Log 'Looking for repair sources...'
    $source = $null
    try {
        $source = Find-RepairSource $win (Get-InstallLanguage $win.Drive)
        Show-RepairSource $source $win

        Write-Host "`nThis checks and replaces damaged Windows system files on $($win.Drive). Your files are not touched."
        $question = if ($source.Match) { 'Continue?' }
                    else { 'Continue WITHOUT a source? DISM can then only use what is already on this PC' }
        if (-not (Confirm-Step $question)) { return }

        Write-Log 'Step 1 of 3: checking the component store (can take 20 minutes or more)' 'White'
        $null = Invoke-DismImage $win @('/Cleanup-Image', '/ScanHealth')

        Write-Log 'Step 2 of 3: repairing the component store' 'White'
        $restore = @('/Cleanup-Image', '/RestoreHealth', '/LimitAccess')
        if ($source.Match) {
            $kind = if ($source.Match.Path -like '*.esd') { 'esd' } else { 'wim' }
            $restore += "/Source:${kind}:$($source.Match.Path):$($source.Match.Index)"
        }
        if ((Invoke-DismImage $win $restore) -in 0, 3010) { Write-Good 'Component store is healthy.' }
        else { Write-Bad 'Component store was not repaired.' }

        Write-Log 'Step 3 of 3: checking protected system files' 'White'
        Invoke-SfcOffline $win
    } finally {
        if ($source) { foreach ($iso in $source.Mounted) { Dismount-SourceIso $iso } }
    }
}
