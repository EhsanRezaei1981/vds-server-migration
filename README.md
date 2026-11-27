# STARVEX server kit

Scripts and settings for the HostAfrica VDS (`vds1.starvex.co.za`, Ubuntu 26.04 LTS) that will run
IAM, PAVEX, Sprout, the Makeline shops and the two company websites.

The plan behind it is `G:\STARVEX\Projects\STARVEX-IAM\App\Plan\vds-move-runbook-v*.html` (§12: step by step).
Every step is one script plus its checks; a step is finished only when every check passes.

## Layout

| Folder | What | Runs on |
|---|---|---|
| `server/steps/` | One script per step (`01a-first-login.sh`, `01b-lockdown.sh`, …) | the server |
| `server/files/` | The settings files the steps install (SSH, firewall, fail2ban, updates, kernel, logs) | copied to the server |
| `server/check/` | `starvex-check` and one check file per step | the server (`sudo starvex-check 1`) |
| `server/lib/` | Helpers every step uses, and `apps.sh`: the list of apps (name, port, start file, health path) | the server |
| `server/bin/` | `starvex-release`: the only program the deploy login can run (step 7) | the server |
| `server/keys/` | **Public** SSH keys only | copied to the server |
| `pc/` | `push-kit.ps1`, `check-from-pc.ps1`, `setup-pc.ps1`, the pinned server fingerprint | your PC (Windows PowerShell 5.1) |
| `canary/` | The step-7 test apps (.NET and Node) and their own `deploy-canaries.ps1` | built on your PC, run on the server |

## Rules

- **No secrets in this repo.** No passwords, no private keys, no `.env` files. Public keys only.
- Files under `server/` must keep Linux line endings (`.gitattributes` enforces it; `push-kit.ps1` checks it).
- Nothing here runs on the server by itself: you copy it with `pc\push-kit.ps1` and run each step by hand.
- Each app deploys with its own script, kept in that app's own repo. They all talk to the same server-side
  release tool: `ssh deploy@vds "release <app> <version>"` with a .tar.gz as standard input, sent as a file
  (`Start-Process -RedirectStandardInput`), never through a PowerShell pipe, which changes the bytes.
