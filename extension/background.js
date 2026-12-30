// Owns everything a page must not reach directly: the native helper, the
// browser window and the content-script registration.
const HOST = 'local.xreal.control';
const SCRIPTS = [
  { id: 'xreal-bridge', js: ['content.js'], world: 'ISOLATED' },
  { id: 'xreal-page', js: ['vendor/iwer.js', 'page.js'], world: 'MAIN' },
];

async function applyEnabled() {
  const { enabled = true } = await chrome.storage.local.get('enabled');
  const present = new Set((await chrome.scripting.getRegisteredContentScripts()).map((s) => s.id));
  const stale = SCRIPTS.filter((s) => present.has(s.id)).map((s) => s.id);
  if (stale.length) await chrome.scripting.unregisterContentScripts({ ids: stale });
  if (!enabled) return;
  await chrome.scripting.registerContentScripts(SCRIPTS.map((s) => ({
    ...s, matches: ['<all_urls>'], allFrames: true, matchOriginAsFallback: true, runAt: 'document_start',
  })));
}

let applying = Promise.resolve();
const queueApply = () => (applying = applying.then(applyEnabled, applyEnabled));
chrome.runtime.onInstalled.addListener(queueApply);
chrome.runtime.onStartup.addListener(queueApply);
chrome.storage.onChanged.addListener((changes) => { if (changes.enabled) queueApply(); });

let session = null; // One set of glasses, so one immersive session at a time.

chrome.runtime.onConnect.addListener((port) => {
  if (port.name !== 'session') return;
  if (session) {
    port.postMessage({ type: 'entered', ok: false, error: 'Another page is already using the glasses.' });
    port.disconnect();
    return;
  }
  session = new Session(port);
});

class Session {
  constructor(port) {
    this.port = port;
    this.windowId = port.sender?.tab?.windowId;
    this.queue = Promise.resolve();
    port.onMessage.addListener((message) => {
      if (this.ending) return;
      if (message.type === 'place') {
        this.queue = this.queue.then(() => this.place(message.id, !!message.fullscreen));
      } else if (message.type === 'exit') {
        this.end();
      } else if (message.type === 'enter') {
        this.native?.postMessage({ type: 'enter', id: message.id, stereo: message.stereo !== false });
      } else if (message.type === 'recenter') {
        this.native?.postMessage({ type: 'recenter', id: message.id });
      }
    });
    port.onDisconnect.addListener(() => { this.port = null; this.end(); });
    this.native = chrome.runtime.connectNative(HOST);
    this.native.onMessage.addListener((message) => {
      if (message.type === 'exited') this.finish();
      else this.port?.postMessage(message);
    });
    this.native.onDisconnect.addListener(() => {
      this.native = null;
      this.port?.postMessage({ type: 'unavailable', error: chrome.runtime.lastError?.message ?? 'The xreal helper stopped.' });
      if (this.ending) this.finish();
    });
  }

  // Moves the browser window onto the glasses after Full SBS re-enumeration.
  async place(id, wantFullscreen) {
    if (this.ending || session !== this) return;
    try {
      const displays = await chrome.system.display.getInfo();
      const glasses = displays.find((d) => /xreal|nreal/i.test(d.name))
        ?? (displays.length > 1
          ? displays.find((d) => !d.isPrimary && d.bounds.width / Math.max(1, d.bounds.height) > 2.5)
          : null);
      const win = this.windowId != null ? await chrome.windows.get(this.windowId) : null;
      if (glasses && win && displays.length > 1) {
        const { left, top, width, height } = glasses.workArea ?? glasses.bounds;
        const inside = win.left >= left && win.left < left + width && win.top >= top && win.top < top + height;
        if (!inside) {
          this.previousWindow ??= {
            left: win.left, top: win.top, width: win.width, height: win.height, state: win.state,
          };
          if (win.state !== 'normal') await chrome.windows.update(this.windowId, { state: 'normal' });
          await chrome.windows.update(this.windowId, { left, top, width, height });
        }
        if (wantFullscreen) {
          this.previousWindow ??= {
            left: win.left, top: win.top, width: win.width, height: win.height, state: win.state,
          };
          await chrome.windows.update(this.windowId, { state: 'fullscreen' });
        }
      } else if (win && wantFullscreen && win.state !== 'fullscreen') {
        this.previousWindow ??= {
          left: win.left, top: win.top, width: win.width, height: win.height, state: win.state,
        };
        await chrome.windows.update(this.windowId, { state: 'fullscreen' });
      }
    } catch (error) {
      console.warn('Could not move the window to the glasses', error);
    }
    if (!this.ending) this.port?.postMessage({ type: 'placed', id });
  }

  end() {
    if (this.ending) return;
    this.ending = true;
    if (!this.native) return void this.finish();
    // The helper answers once 2D mode is back. Closing the pipe also restores.
    this.native.postMessage({ type: 'exit' });
    this.timer = setTimeout(() => this.finish(), 10_000);
  }

  async finish() {
    if (session !== this) return;
    session = null;
    clearTimeout(this.timer);
    this.native?.disconnect();
    this.port?.disconnect();
    if (this.previousWindow && this.windowId != null) {
      const { state, ...bounds } = this.previousWindow;
      try {
        if (state !== 'normal') await chrome.windows.update(this.windowId, { state: 'normal' });
        await chrome.windows.update(this.windowId, bounds);
        if (state === 'maximized' || state === 'fullscreen') {
          await chrome.windows.update(this.windowId, { state });
        }
      } catch { /* The window was closed. */ }
    }
  }
}
