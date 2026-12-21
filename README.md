<p align="center">
  <img src="assets/banner.jpg" alt="NimEcho — Mirror audio from one output to multiple headphones" width="840" />
</p>

<h1 align="center">NimEcho</h1>

<p align="center">
  <strong>One output. Multiple headphones. Zero bloat.</strong><br/>
  A tiny, native audio mirror written in <a href="https://nim-lang.org">Nim</a> — pick your main output device and echo it in real time to 1 or more targets.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Nim-2.2.16-FFE953?style=flat-square&logo=nim&logoColor=181a20" alt="Nim 2.2.16" />
  <img src="https://img.shields.io/badge/Windows-x64%20Tray%20App-2ecc71?style=flat-square" alt="Windows x64" />
  <img src="https://img.shields.io/badge/macOS-Apple%20Silicon-f1c40f?style=flat-square" alt="macOS ARM64" />
  <img src="https://img.shields.io/badge/Linux-x86__64%20%7C%20ARM64%20Tray%20App-38bdf8?style=flat-square" alt="Linux x64 & ARM64" />
  <img src="https://img.shields.io/badge/Contributions-PRs%20Only-a855f7?style=flat-square" alt="PRs Only" />
  <img src="https://img.shields.io/badge/License-MIT-94a3b8?style=flat-square" alt="MIT License" />
</p>

---

## Why NimEcho?

Ever wanted to plug in an audiophile DAC **and** a wireless gaming headset at the same time — or share movie audio across two pairs of headphones — without installing heavy virtual mixers or fighting driver reboots?

**NimEcho** keeps it dead simple:

```text
                      ┌───▶ Headphones A (Main Output — plays directly)
  PC Audio ──▶ Main ──┤
                      └───▶ NimEcho ──┬──▶ Headphones B (mirrored in real time)
                                      └──▶ Speakers / Headphones C (as many as you like!)
```

Select **one** main device in your OS, check **1 or more** targets to mirror to, and forget about it.

---

## Features

- **Tiny & native** — compiled straight to a standalone ~450 KB binary with Nim (`--mm:orc`) + `zig cc`. No runtimes, no Electron, no kernel drivers, no reboots.
- **Pick 1 Main + N Targets** — echo to one extra pair of headphones or five devices at once. Automatically blocks self-mirroring so you can never create a feedback loop.
- **Smooth clock-drift handling** — two USB DACs never have identical hardware clocks. NimEcho gently keeps mirrored outputs in sync (~15 ms target buffer on Windows, hardware drift compensation on macOS, PipeWire/PulseAudio loopback on Linux).
- **Zero-babysitting reconnects** — turn off a wireless headset or unplug a DAC, and NimEcho waits quietly and reconnects the moment it comes back.
- **Built locally, always** — reproducible local cross-compilation for Windows x64, macOS ARM64, Linux x86_64, and Linux ARM64 via `mise` + `zig cc`.

---

## Download & Quickstart

### One-line Install

**Windows (PowerShell):**
```powershell
irm https://raw.githubusercontent.com/Fruffel/nimecho/main/install.ps1 | iex
```

**Linux & macOS:**
```bash
curl -fsSL https://raw.githubusercontent.com/Fruffel/nimecho/main/install.sh | sh
```
> On Linux, pass `--autostart` to also enable and start the background `systemd` user service:
> ```bash
> curl -fsSL https://raw.githubusercontent.com/Fruffel/nimecho/main/install.sh | sh -s -- --autostart
> ```

### Manual Download

Or grab the latest pre-built binary from [**GitHub Releases**](https://github.com/Fruffel/nimecho/releases/latest):

| Platform | Binary | Audio Engine |
| :--- | :--- | :--- |
| **Windows (x64)** | `nimecho-windows-x64.exe` | Native WASAPI Loopback + Win32 System Tray |
| **macOS (Apple Silicon)** | `nimecho-macos-arm64` | Native CoreAudio Stacked Multi-Output |
| **Linux (x86_64)** | `nimecho-linux-x64` | Static musl + PipeWire / PulseAudio (`pactl`) + Native D-Bus System Tray |
| **Linux (ARM64)** | `nimecho-linux-arm64` | Static musl + PipeWire / PulseAudio (`pactl`) + Native D-Bus System Tray |

### Windows

1. Run `nimecho-windows-x64.exe` — it starts silently in your system tray (green headphone icon).
2. **Right-click** the tray icon:
   - **Main Output (Source)** — pick the playback device you use in Windows.
   - **Mirror To (Targets)** — check one or more devices to duplicate audio to.
   - **Start with Windows** — toggle automatic startup on login.
3. **Left-click** the tray icon anytime to pause/resume mirroring.
   - 🟢 **Green**: Active mirroring
   - ⚪ **Gray**: Paused (or no targets checked)
   - 🟠 **Amber**: Waiting for a device to wake up / reconnect

> **Tip:** Launching NimEcho again while it's already running pops open the device menu right at your cursor!

Config & logs live at `%LOCALAPPDATA%\NimEcho\config.json` and `%LOCALAPPDATA%\NimEcho\nimecho.log`.

### macOS (Apple Silicon)

```bash
chmod +x nimecho-macos-arm64
./nimecho-macos-arm64 --pick
```

NimEcho creates a live CoreAudio **`NimEcho Multi-Output`** device with your main output as clock master and hardware drift compensation on every target. Select `NimEcho Multi-Output` in macOS Sound settings, and press `Ctrl+C` when done to remove it cleanly.

### Linux (x86_64 & ARM64)

Works on **PipeWire** (`pipewire-pulse`) and **PulseAudio**, with a built-in, zero-dependency **StatusNotifierItem (SNI) + D-Bus menu** system tray icon (works in Omarchy / Quickshell, KDE Plasma, Waybar, GNOME AppIndicator, XFCE, and more):

```bash
chmod +x nimecho-linux-x64   # or nimecho-linux-arm64
./nimecho-linux-x64          # starts with system tray icon (or pass --pick)
```

- **Right-click** the tray icon to pick **Main Output (Source)**, check 1 or more **Mirror To (Targets)**, reconnect devices, or toggle **Start at Login** (`systemd --user` / XDG autostart).
- **Left-click** the tray icon to pause/resume mirroring.
  - 🟢 **Green**: Active mirroring
  - ⚪ **Gray**: Paused (or no targets checked)
  - 🟠 **Amber**: Waiting for a device to wake up / reconnect
- NimEcho attaches real-time `module-loopback` streams from your main output's `.monitor` to each target sink, automatically reconnects when USB/wireless audio devices come back, and cleans up loopbacks on `Ctrl+C`, `SIGTERM`, or **Exit**.
- Pass `--no-tray` to run headless in CLI-only mode.

Config lives at `~/.config/nimecho/config.json`.

---

## CLI Flags

```text
--list                List active playback devices
--pick                Interactively pick Main Output and Mirror Target(s) (macOS / Linux)
--source:"<name>"     Set main output device (full name or substring)
--target:"<name>"     Add a mirror target device (repeatable for multiple targets)
--latency:<ms>        Loopback latency in ms (Linux, default: 15)
--no-tray              Run headless without a system tray icon (Linux)
--enable-autostart    Add NimEcho to login startup (Windows / Linux)
--disable-autostart   Remove NimEcho from login startup (Windows / Linux)
--smoke-test          Run a 2.5s live WASAPI check and exit (Windows)
--version             Print version
```

---

## Building Locally

We always build all release binaries **locally** — Nim's version is pinned in [`.mise.toml`](.mise.toml) and [`zig cc`](https://ziglang.org/) handles cross-compilation for every target with zero external SDK downloads.

**Prerequisites:** [`mise`](https://mise.jdx.dev/) and [`zig`](https://ziglang.org/) on your `PATH`.

```powershell
# Install the pinned Nim toolchain
mise trust
mise install

# Build for your Windows machine
mise run build

# Cross-compile ALL 4 release binaries + SHA256SUMS into dist/
mise run build-all
```

That produces:
- `dist/nimecho-windows-x64.exe`
- `dist/nimecho-macos-arm64`
- `dist/nimecho-linux-x64`
- `dist/nimecho-linux-arm64`
- `dist/SHA256SUMS.txt`

---

## Contributing

To keep maintenance focused and noise-free, Issues, Wikis, Projects, Discussions, and direct pushes to `main` are disabled — **we accept Pull Requests only**.

Found a bug or want to add a feature? Fork the repo, test your change, and open a clean PR! See [CONTRIBUTING.md](CONTRIBUTING.md) for quick guidelines.

---

## License

MIT — see [LICENSE](LICENSE).
