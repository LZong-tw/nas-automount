[CmdletBinding()]
param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.json'),
    [string]$TaskName = 'nas-automount'
)
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'src\NasAutomount.psm1') -Force
if (-not (Test-Path $ConfigPath)) {
    throw "Missing $ConfigPath. Copy config.example.json to config.json and edit it first."
}
$config = Get-Content $ConfigPath -Raw | ConvertFrom-Json

$cred = Get-Credential -UserName $config.username -Message 'NAS SMB account'
$checked = Save-NasCredential -Config $config -Credential $cred
Write-Host "Password verified against $($checked.address); saved for $(($config.hosts.address) -join ', ')"

# Old persistent mappings make Windows retry a dead path at every logon.
foreach ($d in $config.drives) {
    $letter = '{0}:' -f $d.letter.TrimEnd(':').ToUpperInvariant()
    if (Get-SmbMapping -LocalPath $letter -ErrorAction SilentlyContinue) {
        $out = 'N' | net.exe use $letter /delete 2>&1
        if ($LASTEXITCODE -ne 0) { throw "Could not remove existing $letter (files open?): $out" }
        Write-Host "Removed existing $letter mapping"
    }
    Remove-Item "HKCU:\Network\$($letter.TrimEnd(':'))" -Recurse -ErrorAction SilentlyContinue
}

$xml = New-NasTaskXml -UserId "$env:USERDOMAIN\$env:USERNAME" `
    -PwshPath (Resolve-StablePwshPath (Get-Process -Id $PID).Path) `
    -ScriptPath (Join-Path $PSScriptRoot 'Mount-NasDrives.ps1')
Register-ScheduledTask -TaskName $TaskName -Xml $xml -Force | Out-Null
Write-Host "Registered scheduled task '$TaskName' (at logon and on network connect)"

Start-ScheduledTask -TaskName $TaskName
Write-Host "Started. Log: $env:LOCALAPPDATA\nas-automount\mount.log"
