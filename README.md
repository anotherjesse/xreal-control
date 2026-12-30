# XREAL Control

A native macOS menu bar app and a command-line tool for XREAL One-series glasses. Adjust brightness and tint, switch spatial modes, toggle Full SBS or REAL 3D, and manage the Mac display from one panel. The `xreal` command works even when the app is closed.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/control-panel-dark.png">
  <img src="docs/images/control-panel-light.png" alt="XREAL Control showing brightness, lens tint, spatial modes, Full SBS, REAL 3D, mirroring and resolution" width="358">
</picture>

## Install

Build on macOS 14 or later with Xcode and Swift 6. Connect the glasses with a USB-C cable that carries both video and data. Hardware testing has focused on the XREAL 1S. Available controls depend on the model and firmware.

```sh
git clone https://github.com/anotherjesse/xreal-control.git
cd xreal-control
Scripts/install.sh
open "$HOME/Applications/XREAL Control.app"
"$HOME/.local/bin/xreal" status
```

Click the sunglasses in the menu bar. Use **… → Open at Login** to start the app automatically. If macOS asks for Local Network access, allow it so the app or terminal can reach the glasses over USB.

The installer builds both products, signs them locally and installs them for your account. Quit the app before reinstalling. If `xreal` is missing from your shell’s search path, add `export PATH="$HOME/.local/bin:$PATH"` to `~/.zshrc` and open a new terminal.

To build without installing, run `Scripts/package.sh`. It produces `dist/XREAL Control.app`, `dist/xreal` and a ZIP containing both. For just the CLI, run `swift build -c release --product xreal` and use `.build/release/xreal`.

## Quick controls

```sh
xreal                         # Read the glasses and Mac display
xreal brightness 6
xreal tint toggle             # Clear ↔ last non-clear tint
xreal mode follow
xreal stabilizer on
xreal sbs toggle              # Full side-by-side ↔ 2D
xreal real3d toggle           # On-device conversion ↔ 2D
xreal input 2d                # Return to normal input
xreal resolutions
xreal eye photo               # With an XREAL Eye attached
xreal eye record clip.mp4
xreal status --json
```

Run `xreal --help` for the command list or see the **[CLI reference](docs/CLI.md)** for all controls, shortcuts, JSON output and exit codes. Omit the value of a setting to read it.

### 3D input and depth

- **Full SBS** displays separate left and right views from full side-by-side content. A regular desktop will look split. Press **⌃⌥⌘3** again to return to 2D. The screen can blink as macOS detects the new mode. [XREAL’s 3D mode guide](https://tutorials.xreal.com/docs/glasses/one-series/osd/3d-mode/)
- **REAL 3D** adds depth to ordinary 2D content on the glasses. Press **⌃⌥⌘D** to toggle it. Full SBS and REAL 3D share one hardware setting, so switching one on replaces the other. [XREAL’s REAL 3D guide](https://tutorials.xreal.com/docs/glasses/one-series/osd/real-3d/)
- **3D depth** appears while REAL 3D is active. If the glasses report a valid strength, choose **Soft**, **Natural**, **Enhanced** or **Furious**. The app verifies each change with a second read. On the 1S with firmware 1.8.0, mode switching works but the depth read is unsupported. In that case double-click **X** on the glasses and choose **Spatial Screen → 3D Effect**. The strength controls have been tested with a simulated device.

### Spatial screen and Mac display

- **Follow**, **Anchor**, **Side View** and **UltraWide** control where the glasses put the screen. Firmware that only reports UltraWide gets a **Last set** label for the other modes. The app and CLI share that choice for the current USB connection. The physical buttons can change it independently.
- **More controls** adjusts screen size, distance, wear detection and the physical frame buttons. The frame button control also shows the last successful command. Screen distance and REAL 3D depth are independent.
- **Display mirroring** switches between a shared desktop and an extended desktop. In mirror mode, **Shared resolution** resizes the desktop on the screen macOS uses as the source. In extended mode, **Resolution** changes only the glasses. HiDPI sizes describe the usable desktop.
- **Refresh rate** targets the glasses. Confirm a new resolution or refresh rate within 15 seconds to keep it for the current login session. Use **… → Mac Display Settings…** for complex multi-screen arrangements.

## Global shortcuts

Open **Shortcuts…** in the panel. Click a key combination or **Record**, then press your preferred keys. **Escape** cancels recording and **Delete** clears a binding. Pause an individual shortcut or all shortcuts without losing your assignments. The menu bar app must be running for global shortcuts to work.

| Default keys | Action |
| --- | --- |
| ⌃⌥⌘3 | Toggle Full SBS |
| ⌃⌥⌘D | Toggle REAL 3D |
| ⌃⌥⌘T | Toggle lens tint |
| ⌃⌥⌘↑ / ⌃⌥⌘↓ | Raise or lower brightness |
| ⌃⌥⌘F | Switch between Follow and Anchor |
| ⌃⌥⌘S | Toggle stabilization |
| ⌃⌥⌘R | Recenter the screen |
| ⌃⌥⌘X | Show or hide the panel |

Hold **Control + Option + Command** for the defaults. You can also assign keys to cycle tint levels, toggle Side View or UltraWide, switch wear detection and toggle mirroring.

## WebXR in Chrome

The **[XREAL WebXR extension](extension/README.md)** makes the glasses appear as a headset to sites that support WebXR, with head tracking.

## Development

Both executables share a Swift package with no external dependencies. You can open `Package.swift` in Xcode.

```sh
swift test
swift run XrealControl --demo
```

The debug preview uses simulated glasses, simulated displays and separate preferences. Quit the live app first to try the same global shortcuts. To build a standalone preview, run `Scripts/package.sh --preview`.

With glasses attached, `XREAL_LIVE=1 swift test` adds a hardware read and a Quartz configuration check. The latter stages and cancels changes before they take effect. All glasses writes in the test suite go to simulated devices.

The app and CLI talk to the glasses over their local USB network interface at `169.254.2.1:52999`. They use the macOS display APIs for mirroring and display modes. The app registers only the configured global key combinations. The `xreal eye` commands also read the Eye’s video from port `52995` while they run. The WebXR extension’s helper reads head motion from port `52998` while Chrome has it open. Nothing here uploads data or flashes firmware. The firmware menu item opens [XREAL’s update page](https://www.xreal.com/ota/).

## Credits

This project grew out of the hardware controls in **[GarfDev/xreal-one-control-panel](https://github.com/GarfDev/xreal-one-control-panel)**. Its [protocol notes](https://github.com/GarfDev/xreal-one-control-panel/blob/main/docs/REVERSE_ENGINEERING.md) and original MIT license are the starting point for this Swift implementation.

- [georgehorrell/xreal-one-cli](https://github.com/georgehorrell/xreal-one-cli) provided a working command-line reference for the One Pro.
- [btolfa/xreal-deck](https://github.com/btolfa/xreal-deck/blob/main/docs/protocol.md) documents individual controls and the evidence behind them.
- [kevindurb/xreal-linux](https://github.com/kevindurb/xreal-linux/blob/main/docs/xreal-link-messages.md) documents XrealLink message IDs and TCP framing.

Independent community software, unaffiliated with XREAL. Released under the [MIT License](LICENSE).
