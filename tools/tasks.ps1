<#
Windows equivalent of the Makefile site targets, for machines without GNU make.

  powershell -File tools\tasks.ps1 venv
  powershell -File tools\tasks.ps1 serve
  powershell -File tools\tasks.ps1 build
  powershell -File tools\tasks.ps1 linkcheck
  powershell -File tools\tasks.ps1 flashcards
  powershell -File tools\tasks.ps1 check

Lab targets are bash scripts; run them from WSL2 or Git Bash (see LABS.md).
#>
param([Parameter(Position = 0)][string]$Task = 'help')

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Set-Location $root
$py = Join-Path $root '.venv\Scripts\python.exe'

function Invoke-Step([string[]]$Cmd) {
    & $Cmd[0] $Cmd[1..($Cmd.Length - 1)]
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}

switch ($Task) {
    'venv' {
        Invoke-Step @('py', '-3', '-m', 'venv', '.venv')
        Invoke-Step @($py, '-m', 'pip', 'install', '--upgrade', 'pip')
        Invoke-Step @($py, '-m', 'pip', 'install', '-r', 'requirements.txt')
    }
    'serve' { Invoke-Step @($py, '-m', 'mkdocs', 'serve') }
    'build' { Invoke-Step @($py, '-m', 'mkdocs', 'build', '--strict') }
    'linkcheck' { Invoke-Step @($py, 'tools\check_links.py') }
    'flashcards' { Invoke-Step @($py, 'tools\check_flashcards.py') }
    'check' {
        Invoke-Step @($py, '-m', 'mkdocs', 'build', '--strict')
        Invoke-Step @($py, 'tools\check_links.py')
        Invoke-Step @($py, 'tools\check_flashcards.py')
    }
    default { Get-Content $PSCommandPath -TotalCount 12 | Select-Object -Skip 1 }
}
