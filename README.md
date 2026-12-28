# BlueFairy

A minimal, ultra-lightweight macOS menu bar Bluetooth battery monitor and one-click AirPods switcher written in Rust.

Lives only in the menu bar as a single monochrome icon (no Dock icon, adapts to Light and Dark Mode). Tracks battery levels for your mouse, keyboard, AirPods (Left, Right, Case), and other Bluetooth accessories, switches the menu bar icon to a doughnut ring when any device drops below 10%, and includes one-click AirPods-to-Mac switching right inside the menu.

## Download

Get the latest Apple Silicon (`M1`–`M4`, macOS 15+) build from **[Releases](https://github.com/RajatheBeast/blue-fairy/releases/latest)**:

- **`BlueFairy-1.3-macos-arm64.pkg`** (`201 KB`) — Double-click to install to Applications
- **`BlueFairy-1.3-macos-arm64.dmg`** (`223 KB`) — Open and drag **BlueFairy.app** to Applications

**Left-click** the menu bar icon for live device batteries and one-click audio switching. **Right-click** for Settings, quick-switch, or quit.

## Footprint

Built with Rust (`opt-level = "z"`, full LTO, stripped) directly to native `arm64` machine code — zero subprocess polling, no runtime VM, and zero background helper processes.

| Binary | `.app` Bundle | `.pkg` Installer | Idle CPU |
|---|---|---|---|
| `352 KB` | `396 KB` | `201 KB` | `0.0%` |

## Build from Source

Requires macOS 15+ (Apple Silicon) and the [Rust toolchain](https://www.rust-lang.org/tools/install):

```sh
sh build_app.sh            # test and build BlueFairy.app
sh build_app.sh --release  # also build .pkg, .dmg, and .zip in ./dist/
```
