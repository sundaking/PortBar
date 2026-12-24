<p align="center">
  <img src="assets/icon.png" alt="PortBar icon" width="128" height="128">
</p>

<h1 align="center">PortBar</h1>

<p align="center">A zero-dependency native macOS menu bar monitor and process killer for local listening TCP dev ports.</p>

<p align="center">
  <img src="assets/screenshot-actions.png" alt="PortBar port actions" width="440">
  <img src="assets/screenshot.png" alt="PortBar options" width="440">
</p>

- **Zero external dependencies:** uses only built-in macOS tools (`lsof`, `ps`, POSIX `kill`)—works immediately on Apple Silicon and Intel Macs (macOS 12+)
- **Native Swift / AppKit** (`LSUIElement`, no Dock icon, ~20–25 MB RAM)
- **Smart dev-port focus:** deduplicates IPv4/IPv6 listeners, tags frameworks (`Next.js`, `Vite`, `Node`, `Python`, `Postgres`, `Redis`, `SSH`, `Docker`, `Go`, `Rust`, `Ruby`, `Java`), flags `[LAN]` wildcard binds, and hides noisy macOS system/AirPlay listeners by default
- **Seamless [TunnelBar](https://github.com/sundaking/TunnelBar) integration:** automatically inherits custom port names from `TunnelBar` when installed on the same Mac

## Features

- Live active port count right in the menu bar
- Per-port actions:
  - **Open `http://localhost:<port>`** in your default browser
  - **Copy URL** or **Copy Kill Command (`kill -9 <pid>`)**
  - **Show Command & Path…** (full command args, working directory, uptime, bind addresses, user)
  - **Pin / Unpin Port** & **Rename Port…**
  - **Kill Process (`SIGTERM`)** & **Force Kill (`SIGKILL`)** with root/PID-1 safety protection
- **Kill Port by Number…** quick prompt (type `3000` to stop whatever holds `:3000`)
- **Options:** Hide macOS System Ports, Hide AirPlay Ports, Hide SSH Forward Ports, Confirm Before Killing, Show Port Count in Menu Bar
- **Launch at Login** toggle and single-instance `flock`

## Install

### Option 1: Download from Releases
1. Download `PortBar-universal.zip` from the [Releases](https://github.com/sundaking/PortBar/releases) page (universal `arm64` + `x86_64`, macOS 12+).
2. Unzip and drag `PortBar.app` to `/Applications/`.
3. Because release builds are ad-hoc signed (not notarized with a paid Apple Developer ID), clear Gatekeeper quarantine once:
   ```sh
   xattr -cr /Applications/PortBar.app
   ```

### Option 2: Build from source
Requires Xcode Command Line Tools (`xcode-select --install`):

```sh
git clone https://github.com/sundaking/PortBar.git
cd PortBar
./build.sh
open -a PortBar
```

## Related menu bar apps

- **[ClamBar](https://github.com/sundaking/ClamBar)** — lightweight on-demand macOS menu bar wrapper for ClamAV + local SHA-256 VirusTotal hash lookup
- **[GDriveBar](https://github.com/sundaking/GDriveBar)** — lightweight native macOS menu bar wrapper for mounting Google Drive via `rclone` + FUSE-T
- **[TunnelBar](https://github.com/sundaking/TunnelBar)** — lightweight native macOS menu bar manager for persistent SSH port-forwarding tunnels from `~/.ssh/config`

## License

[MIT](LICENSE)
