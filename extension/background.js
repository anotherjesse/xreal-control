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
      if (message.type === 'place') this.queue = this.queue.then(() => this.place());
      else if (message.type === 'exit') this.end();
      else if (message.type === 'enter' || message.type === 'recenter') this.native?.postMessage({ type: message.type });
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

  // When the desktop is extended, fullscreen must open on the glasses.
  async place() {
    try {
      const displays = await chrome.system.display.getInfo();
      const glasses = displays.find((d) => /xreal|nreal/i.test(d.name));
      const win = await chrome.windows.get(this.windowId);
      if (glasses && displays.length > 1 && win.state !== 'fullscreen') {
        const { left, top, width, height } = glasses.workArea;
        const inside = win.left >= left && win.left < left + width && win.top >= top && win.top < top + height;
        if (!inside) {
          this.previousWindow = { left: win.left, top: win.top, width: win.width, height: win.height, state: win.state };
          if (win.state !== 'normal') await chrome.windows.update(this.windowId, { state: 'normal' });
          await chrome.windows.update(this.windowId, { left, top, width, height });
        }
      }
    } catch (error) {
      console.warn('Could not move the window to the glasses', error);
    }
    this.port?.postMessage({ type: 'placed' });
  }

  end() {
    if (this.ending) return;
    this.ending = true;
    if (!this.native) return void this.finish();
    // The helper answers once 2D mode is back. Closing the pipe also restores.
    this.native.postMessage({ type: 'exit' });
    this.timer = setTimeout(() => this.finish(), 8000);
  }

  async finish() {
    if (session !== this) return;
    session = null;
    clearTimeout(this.timer);
    this.native?.disconnect();
    this.port?.disconnect();
    if (this.previousWindow) {
      const { state, ...bounds } = this.previousWindow;
      try {
        await chrome.windows.update(this.windowId, bounds);
        if (state === 'maximized') await chrome.windows.update(this.windowId, { state });
      } catch { /* The window was closed. */ }
    }
  }
}
