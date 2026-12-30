# XREAL WebXR

A Chrome extension that makes XREAL One-series glasses appear as a WebXR headset on macOS. Sites that support WebXR show their usual **Enter VR** button. Entering switches the glasses to Full SBS, goes fullscreen and follows your head. Leaving puts the display settings back.

## Install

1. Run `extension/install.sh`. It builds the `xreal` helper and registers it with Chrome, Brave, Edge or Chromium.
2. Open `chrome://extensions`, turn on **Developer mode**, choose **Load unpacked** and select this folder.
3. Click the extension and choose **Check glasses**. When macOS asks, allow **XREAL WebXR** to use the local network, then check again.

Reload pages that were already open. Run the install script again after changing the Swift code.

## Controls during a session

| Input | Action |
| --- | --- |
| Head | Look around. Your pose on entry is forward, even when reclined. |
| Mouse | Aim the pointer. Without the glasses, it turns the view. |
| Left / right / middle click | Trigger / squeeze / B |
| Space | A |
| W A S D | Move |
| Arrow keys | Thumbstick |
| R | Recenter |
| [ and ] | Narrow or widen the field of view |
| - and = | Decrease or increase motion prediction |
| Esc | Leave |

If the scene seems to swim as you turn your head, adjust the field of view until objects stay put. The right value depends on the screen size and distance set in the glasses. It is saved.

## Limits

- Rotation only. Leaning does not move the view, and heading can drift slowly. Press R to recenter.
- One emulated controller, so two-handed games are not playable. No hand tracking, hit testing or anchors.
- AR sessions draw over black, which the lenses show as transparent. Content is not locked to the room's position.
- Embedded players need the embedding page to allow `xr-spatial-tracking` and fullscreen.

## How it works

`page.js` replaces `navigator.xr` with [IWER](https://github.com/meta-quest/immersive-web-emulation-runtime), loaded the first time a page asks for it. `content.js` relays control messages to `background.js` (which starts `xreal` through native messaging for the length of one session) and hands poses to `page.js` synchronously over a detached DOM node. The helper reads the IMU at 1000 Hz and sends about 250 poses a second:

```json
{ "type": "pose", "e": 1, "seq": 42, "t": 1234.5, "s": 1235.1, "q": [0, 0, 0, 1], "w": [0, 0, 0], "a": [0, 0, 0] }
```

`t` is the hardware-mapped sample time in milliseconds, `s` the host send time, `q` the rotation, `w` the angular velocity (rad/s) and `a` the angular acceleration (rad/s²), in WebXR axes. The page also accepts `p`, an eye position in metres relative to the starting point, for a future 6DoF source. The helper does not send it yet.

## Test

```sh
swift test --filter BrowserHostTests
cd tests/extension && npm install && npx playwright-core install chromium && npm test
```

The browser test uses a temporary profile and a fake helper. It never contacts the glasses.
