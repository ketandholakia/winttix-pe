# ---------------------------------------------------------------- helpers

function Write-Log([string]$Text, [string]$Color = 'Gray') {
    Write-Host $Text -ForegroundColor $Color
    Add-Content -LiteralPath $script:LogFile -Value ('{0:HH:mm:ss}  {1}' -f (Get-Date), $Text) -ErrorAction SilentlyContinue
}
function Write-Good([string]$Text) { Write-Log "[ OK ] $Text" 'Green' }
function Write-Warn([string]$Text) { Write-Log "[WARN] $Text" 'Yellow' }
function Write-Bad([string]$Text)  { Write-Log "[FAIL] $Text" 'Red' }

function Confirm-Step([string]$Question) {
    $answer = Read-Host "$Question (y/N)"
    return ($answer -match '^\s*y(es)?\s*$')
}

# Runs a console tool and returns its exit code. Output goes to screen and log.
# -Private : do not log the command line or output (recovery keys)
# -Direct  : do not capture output (long, chatty tools)
function Invoke-Tool([string]$Exe, [string[]]$Arguments, [switch]$Private, [switch]$Direct) {
    if (-not (Get-Command $Exe -ErrorAction SilentlyContinue)) {
        Write-Bad "$Exe is not available in this boot environment."
        return -1
    }
    if (-not $Private) { Write-Log "> $Exe $($Arguments -join ' ')" 'Cyan' }
    $ErrorActionPreference = 'Continue'   # stderr text must not abort the script
    if ($Direct -or $Private) {
        & $Exe @Arguments | Out-Host
    } else {
        & $Exe @Arguments 2>&1 | ForEach-Object {
            $line = ("$_" -replace "`0", '').TrimEnd()   # sfc writes UTF-16
            if ($line) { Write-Log $line }
        }
    }
    return $LASTEXITCODE
}

function Select-Item([string]$Title, [object[]]$Items, [scriptblock]$Label) {
    Write-Host "`n$Title" -ForegroundColor White
    for ($i = 0; $i -lt $Items.Count; $i++) {
        Write-Host ("  {0}. {1}" -f ($i + 1), (& $Label $Items[$i]))
    }
    $answer = Read-Host 'Number (Enter to cancel)'
    $n = 0
    if ([int]::TryParse($answer, [ref]$n) -and $n -ge 1 -and $n -le $Items.Count) { return $Items[$n - 1] }
    return $null
}
