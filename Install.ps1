[CmdletBinding()]
param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.json'),
    [string]$TaskName = 'nas-automount',
    [switch]$ImportExisting
)
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'src\NasAutomount.psm1') -Force
if (-not (Test-Path $ConfigPath)) {
    throw "Missing $ConfigPath. Copy config.example.json to config.json and edit it first."
}
$config = Get-Content $ConfigPath -Raw | ConvertFrom-Json

$configured = @($config.PSObject.Properties['drives'].Value | Where-Object { $_ })
if ($ImportExisting -or -not $configured) {
    $names = Get-NasName -Config $config
    $found = @(Find-NasDrive -Mapping @(Get-DriveMapping) -NasName $names)
    if (-not $found) {
        if (-not $configured) { throw "No drives in $ConfigPath and no existing mapping points at $($names -join ', ')." }
        Write-Host 'No existing NAS mappings found; keeping drives from config.json'
    } else {
        $foundLetters = $found.letter
        $merged = @($configured | Where-Object { $foundLetters -notcontains $_.letter.TrimEnd(':').ToUpperInvariant() }) + $found |
            Sort-Object { $_.letter.TrimEnd(':').ToUpperInvariant() }
        Write-Host 'Drives to manage:'
        $merged | ForEach-Object { Write-Host ("  {0}: {1}" -f $_.letter.TrimEnd(':'), $_.share) }
        if ((Read-Host "Save these to $ConfigPath ? [y/N]") -notmatch '^[yY]') { throw 'Cancelled; nothing changed.' }
        $config | Add-Member -NotePropertyName drives -NotePropertyValue @($merged) -Force
        $config | ConvertTo-Json -Depth 5 | Set-Content $ConfigPath -Encoding utf8
    }
}

$cred = Get-Credential -UserName $config.username -Message 'NAS SMB account'
$checked = Save-NasCredential -Config $config -Credential $cred
Write-Host "Password verified against $($checked.address); saved for $(($config.hosts | ForEach-Object { $_.address }) -join ', ')"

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
