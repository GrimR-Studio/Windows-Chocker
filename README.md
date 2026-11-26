# Window's Chocker

A small, local Windows utility that chokes unnecessary background drag off your machine — without “optimizer” scams, tele­metry, or registry roulette.

![Platform](https://img.shields.io/badge/platform-Windows%2010%2F11-blue)
![Shell](https://img.shields.io/badge/powershell-5.1%2B-lightgrey)
![License](https://img.shields.io/badge/license-MIT-green)

## What it does

- Switches to a **High / Ultimate Performance** power plan **without forcing brightness to 100%**
- Live **brightness slider** (fixes the common High Performance brightness lock)
- Prefers **performance visuals**, turns off transparency where possible
- Enables **Game Mode**, disables Game DVR / capture hooks
- Restricts **background apps**, mutes toasts / suggestion spam
- Strips a short list of **known-bloat startup** entries (leaves security / common apps alone)
- Clears **temp** folders
- Optionally stops **telemetry / search / Xbox** services (admin)
- Optional **Delivery Optimization** → no P2P (admin)
- **Reclaim RAM**: trims working sets of common background hosts and shows top consumers
- Uses Task Manager–style **Available** memory (not the harsher “strict free” number)

Everything stays on your PC. No accounts, no cloud, no phone-home.

## Requirements

- Windows 10 or 11
- PowerShell 5.1+ (built in)
- For service / Delivery Optimization tweaks: **Run as administrator**

## Quick start

1. Download or clone this repo.
2. Double-click **`Start Window's Chocker.cmd`**
3. Or use **`Start Window's Chocker (Admin).cmd`** when you want service-level tweaks.

If Windows blocks the script: right-click → Properties → unblock, or run:

```powershell
Set-ExecutionPolicy -Scope Process Bypass
.\WindowsChocker.ps1
```

## Screenshots

_Add your own screenshots here after first run._

## Safety

Window's Chocker will **not**:

- Wipe browsers, documents, or drivers
- Force-uninstall random programs
- Persistently disable Windows Update
- Send data anywhere

Logs and last-run state are stored locally next to the script (`chocker.log`, `chocker-state.json`) and are gitignored.

## Project layout

```
Window's Chocker/
├── WindowsChocker.ps1              # UI + actions
├── Start Window's Chocker.cmd       # Normal launch
├── Start Window's Chocker (Admin).cmd
├── README.md
├── LICENSE
└── .gitignore
```

## Contributing

PRs welcome for:

- Better brightness backends on odd OEM panels
- Extra **opt-in** reclaim targets (keep defaults conservative)
- UI polish that stays dependency-free (WinForms only)

Please keep the tool **offline**, **reversible where possible**, and free of “ debloat 500 services ” rage-patches.

## License

MIT — see [LICENSE](LICENSE).
