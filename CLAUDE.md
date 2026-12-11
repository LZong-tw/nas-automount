# nas-automount

PowerShell 7 tool that maps NAS SMB drives over the LAN at home and over Tailscale elsewhere.

- Logic lives in `src/NasAutomount.psm1`; the `.ps1` files at the root are thin entry points.
- `config.json` is personal (addresses, router MAC) and gitignored. Only `config.example.json`
  goes in the repo, with documentation-style placeholder values.
- Invariant: a host with `requireGatewayMac` must never be probed or mapped unless a current
  default gateway matches. Tests in `tests/` cover this; keep them failing if the gate is removed.
- Never pass passwords on a command line; credentials go through `Write-NasCredential` (CredWrite).
- Run `Invoke-Pester .\tests` (Pester 5+) before committing. Every bug fix gets a test.
- To show a new test fails on the old code, run Pester in a fresh `pwsh -NoProfile` process.
  In the same session, the newer module stays loaded and the old code appears to pass.
