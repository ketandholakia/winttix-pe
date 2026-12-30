# Runs the checks for this kit: ASCII and CRLF, the Pester tests and
# PSScriptAnalyzer. Needs no admin rights and touches no disk.
#   Install-Module Pester -MinimumVersion 5.5 -Scope CurrentUser -Force -SkipPublisherCheck
#   Install-Module PSScriptAnalyzer -Scope CurrentUser -Force
$kit = Split-Path $PSScriptRoot
$bad = 0

foreach ($file in Get-ChildItem -LiteralPath $kit -Recurse -File -Include *.ps1, *.cmd, *.md) {
    $bytes = [IO.File]::ReadAllBytes($file.FullName)
    if (@($bytes | Where-Object { $_ -gt 127 }).Count) { Write-Host "Not ASCII: $($file.Name)"; $bad++ }
    if ([Text.Encoding]::ASCII.GetString($bytes) -match "(?<!`r)`n") { Write-Host "Not CRLF: $($file.Name)"; $bad++ }
}

Import-Module Pester -MinimumVersion 5.5 -ErrorAction Stop
$result = Invoke-Pester -Path $PSScriptRoot -PassThru -Output Normal
$bad += $result.FailedCount + $result.FailedContainersCount

Import-Module PSScriptAnalyzer -ErrorAction Stop
$found = @(Invoke-ScriptAnalyzer -Path $kit -Recurse)
$errors = @($found | Where-Object { "$($_.Severity)" -in 'Error', 'ParseError' })
$errors | Format-Table ScriptName, Line, Message -Wrap | Out-Host
$bad += $errors.Count

Write-Host "Tests: $($result.PassedCount) passed, $($result.FailedCount) failed. Analyzer: $($errors.Count) errors, $($found.Count - $errors.Count) warnings and notes."
if ($bad) { exit 1 }
