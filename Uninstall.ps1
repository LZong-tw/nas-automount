[CmdletBinding()]
param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.json'),
    [string]$TaskName = 'nas-automount',
    [switch]$RemoveCredentials
)

Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
Write-Host "Removed scheduled task '$TaskName'"

if ($RemoveCredentials -and (Test-Path $ConfigPath)) {
    $config = Get-Content $ConfigPath -Raw | ConvertFrom-Json
    foreach ($h in $config.hosts) {
        cmdkey.exe /delete:$($h.address) | Out-Null
        Write-Host "Removed credential for $($h.address)"
    }
}
