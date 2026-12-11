[CmdletBinding()]
param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.json'),
    [int]$Attempts = 12
)

Import-Module (Join-Path $PSScriptRoot 'src\NasAutomount.psm1') -Force
$config = Get-Content $ConfigPath -Raw | ConvertFrom-Json
Invoke-NasAutomount -Config $config -Attempts $Attempts
