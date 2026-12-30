# Using xreal

`xreal` controls the glasses and Mac display directly. The menu bar app can stay closed unless you want global keyboard shortcuts or its windows. The two programs share shortcut preferences and the last settings the glasses cannot report.

```sh
xreal --help
xreal status
xreal --json status
xreal --version
```

## Glasses

Run a setting without a value to read it. A write prints the resulting value. `xreal` with no arguments is equivalent to `xreal status`.

| Command | Accepted values | Behavior |
| --- | --- | --- |
| `brightness` | `0` through `9`, `up`, `down` | Relative changes stop at the limits. |
| `tint` | `clear`, `medium`, `dark`, `toggle`, `cycle` | Toggle returns to the last non-clear tint. Cycle uses all three. |
| `mode` | `follow`, `anchor`, `side-view`, `ultrawide`, `toggle` | Toggle switches between Follow and Anchor. |
| `recenter` | No argument | Center the virtual screen. |
| `stabilizer` | `on`, `off`, `toggle` | Control image stabilization. |
| `input` | `2d`, `sbs`, `real3d` | Select a single input mode. |
| `sbs` | `on`, `off`, `toggle` | Full side-by-side input. |
| `real3d` | `on`, `off`, `toggle` | Convert ordinary 2D content to 3D. |
| `depth` | `soft`, `natural`, `enhanced`, `furious` | Requires active REAL 3D and a readable strength. |
| `size` | `35` through `130` | Virtual screen size in percent, e.g. `95%`. |
| `distance` | `1` through `10` in steps of `0.1` | Virtual screen distance in metres, e.g. `3.5m`. |
| `wear` | `on`, `off`, `toggle` | Wear detection. |
| `buttons` | `on`, `off` | Enable or disable the physical buttons. |
| `firmware` | No argument | Read the installed version. |

Use `xreal toggle follow`, `xreal toggle side-view` or `xreal toggle ultrawide` to run the same actions as the corresponding global shortcuts. Side View and UltraWide return to Follow. If the spatial mode is unknown, the Follow shortcut selects Follow first. `toggle` also accepts `tint`, `stabilizer`, `sbs`, `real3d`, `wear` and `mirror`.

### Switching 3D modes

```sh
xreal sbs on           # Use full side-by-side content
xreal input            # sbs
xreal real3d on        # Replaces Full SBS
xreal sbs off          # Leaves active REAL 3D alone
xreal depth            # Read the current strength or show how to set it
xreal input 2d         # Leave either 3D mode
```

`xreal depth natural` changes only the strength. It never enables REAL 3D automatically. If the firmware refuses a depth read, use **Spatial Screen → 3D Effect** on the glasses. The command will decline the write. A normal desktop can appear split while Full SBS is active.

## XREAL Eye camera

With the Eye attached, capture straight to the Mac over USB:

```sh
xreal eye photo                      # xreal-eye-DATE.jpg in this folder
xreal eye photo ~/Desktop/desk.jpg
xreal eye record clip.mp4            # Control-C stops and saves
xreal eye record clip.mp4 --seconds 10
xreal eye stream | ffplay -f hevc -  # Live preview
```

The glasses send 1280×720 HEVC at about 30 fps, without sound. A photo is a frame of that video, so use the glasses’ own Quick Button for full-resolution photos. Setting changes from the app and `xreal` are declined while the camera runs, because overlapping them can make the glasses stop answering. Avoid the glasses’ own menu too. Existing files are never replaced. If the connection drops, the recording up to that point is saved.

To use the Eye as a webcam, relay the stream to OBS with [ffmpeg](https://ffmpeg.org):

```sh
xreal eye stream | ffmpeg -framerate 30 -f hevc -i - -c:v h264_videotoolbox -realtime 1 \
  -b:v 8M -g 30 -bf 0 -f mpegts "udp://127.0.0.1:5999?pkt_size=1316"
```

In OBS, add a **Media Source**, turn off **Local File**, and enter `udp://127.0.0.1:5999` with the format `mpegts`. Then click **Start Virtual Camera** and choose **OBS Virtual Camera** in the video call.

## Mac display

```sh
xreal display
xreal mirror on       # Also accepts off and toggle
xreal resolutions     # Lists available desktop sizes, with * on the current one
xreal resolution 1440x900 hidpi
xreal rates           # Lists refresh rates for the glasses
xreal rate 90
xreal display-settings
```

Choose sizes and rates from your own lists. The examples depend on the attached screens. `resolution WIDTHxHEIGHT` accepts an optional `hidpi` or `standard`. If you omit that qualifier, the CLI prefers the current scaling type. `rate` takes Hz, including decimal values, or `auto` if macOS offers automatic timing.

While mirroring, a resolution change resizes the shared desktop. With an extended desktop it only affects the glasses. A refresh rate change always targets the glasses. Run `resolutions` and `rates` again after changing the input or mirroring.

For a new resolution or rate, type `y` and press Return within 15 seconds. An empty reply, timeout or Control-C requests a rollback. The app leaves a newer, independent display change alone. To apply a setting from a script without a prompt, pass `--keep` explicitly, as in `xreal rate 90 --keep`. Mirroring changes immediately.

## Shortcuts and app

```sh
xreal panel                          # Launch or reveal the menu bar app
xreal shortcuts                      # List all action names, bindings and switches
xreal shortcuts edit                 # Open the graphical editor
xreal shortcut sbs                   # Inspect one assignment
xreal shortcut sbs ctrl+opt+cmd+3    # Set and enable a binding
xreal shortcut sbs off               # Pause it and retain the assigned keys
xreal shortcut sbs on
xreal shortcut sbs clear             # Remove the binding
xreal shortcuts off                  # Pause all global shortcuts
xreal shortcuts on
xreal shortcuts reset                # Restore default bindings
xreal login                          # Read Open at Login
xreal login on                       # Also accepts off
xreal firmware-updates               # Open XREAL’s website in the browser
xreal quit                           # Quit the menu bar app
```

The editable actions are `panel`, `brighter`, `dimmer`, `tint`, `cycle-tint`, `follow`, `recenter`, `side-view`, `ultrawide`, `sbs`, `real3d`, `stabilizer`, `wear` and `mirror`.

The login command queries [macOS Service Management](https://developer.apple.com/documentation/servicemanagement/smappservice/mainapp) through the installed app. If it prints `unavailable`, macOS could not find the login service. Check **System Settings → General → Login Items**. Reading the status leaves the registration unchanged.

Combine `ctrl`, `opt`, `shift` and `cmd` with a physical key. Use at least one of Control, Option or Command, except for function keys `f1` through `f20`. Examples include `ctrl+shift+t`, `opt+up` and `f16`. The CLI uses physical US key names. The graphical editor displays the current keyboard layout. Duplicate bindings are rejected.

## Scripts and JSON

Add `--json` before or after a command. Output goes to standard output, including a structured error if a command fails. In text mode, errors go to standard error. The interactive display confirmation always uses standard error.

```sh
xreal --json sbs
# { "ok": true, "sbs": false }

xreal status --json | jq '.device | {input, brightness, tint, depth, depthSource}'
xreal resolutions --json | jq '.resolutions[] | select(.hiDPI)'
```

`jq` is optional. The full status object contains `device`, `display` and `ok`. A missing value is `null`. The `modeSource` and `buttonsSource` fields distinguish a reported value from `last-set` or `unknown`. `depthSource` is `live`, `inactive`, `on-glasses` or `unknown`. `display.resolution` contains `width`, `height` and `hiDPI`. `display.refreshHz` describes the glasses.

| Exit code | Meaning |
| --- | --- |
| `0` | Command completed |
| `1` | Device, display or application operation failed |
| `2` | Invalid command or missing confirmation option |
| `3` | Display change was declined, interrupted or timed out |

See [the README](../README.md) for installation, hardware notes and default shortcuts.
