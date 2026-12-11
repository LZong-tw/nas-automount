# nas-automount

Keeps Windows network drives pointed at your NAS whether you are at home or away.
At home it maps over the LAN; anywhere else it maps over Tailscale (or any other
VPN address). It runs at logon and every time a network connects.

## Why not just `net use /persistent:yes`?

A persistent mapping remembers one server address. When that address only works on
one network, the drive shows a red X everywhere else. This tool picks the address that
works right now and remaps the drive.

## The LAN address is only used on your own network

`192.168.1.10` at home can be a stranger's machine on a café network. Windows sends
your SMB credentials to whatever answers there. So a host can carry `requireGatewayMac`:
it is only probed when the current default gateway's MAC matches your router's. Away
from home the LAN address is never touched.

Find your router's MAC while at home:

```powershell
Get-NetNeighbor -IPAddress (Get-NetRoute 0.0.0.0/0 | Sort-Object RouteMetric | Select-Object -First 1).NextHop
```

## Setup

Requires PowerShell 7 on Windows 10/11.

```powershell
Copy-Item config.example.json config.json   # then edit it
.\Install.ps1
```

`config.json`:

| Key | Meaning |
|---|---|
| `username` | SMB account on the NAS |
| `drives` | drive letter and share to map; a share may include a subfolder (`photo\\2024`) |
| `aliases` | optional other names of the NAS (DDNS name, NetBIOS name), used only to find existing mappings |
| `hosts` | addresses to try in order; `requireGatewayMac` limits a host to networks with that gateway |

`Install.ps1`:

0. If `config.json` has no `drives`, or you pass `-ImportExisting`, it reads this PC's
   current drive mappings, keeps the ones pointing at a host address or alias, shows
   the list and, once you confirm, writes it to `drives`. Imported letters replace
   configured ones.
1. Asks for the NAS password once and logs in to the first reachable host with it. If the
   login fails, it stops and saves nothing. Otherwise it stores the password in Windows
   Credential Manager for every host address (via `CredWrite`, so the password never
   appears on a command line).
2. Removes existing mappings for the configured letters, including persistent ones.
   It refuses if files are open on them.
3. Registers the `nas-automount` scheduled task for the current user, without elevation,
   triggered at logon and on network connect.

Log: `%LOCALAPPDATA%\nas-automount\mount.log`

Run it by hand any time: `.\Mount-NasDrives.ps1 -Verbose`

## Switching networks

If the drive is still working through the other path (say you came home and it is on
Tailscale), it is moved to the preferred address only when nothing is open on it. A
drive whose server no longer answers is replaced right away.

## Uninstall

```powershell
.\Uninstall.ps1 -RemoveCredentials
```

## Tests

```powershell
Install-Module Pester -MinimumVersion 5.5 -Scope CurrentUser
Invoke-Pester .\tests
```

## License

MIT
