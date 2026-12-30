// Isolated-world relay between page.js and the extension. The two meet over
// a private MessagePort before any of the page's own scripts can run.
(() => {
  const DEFAULTS = { diagonalFov: 52, ipd: 63, stereo: 'auto', lead: 20 };
  const FROM_PAGE = new Set(['place', 'enter', 'recenter', 'exit']);
  let page, session;

  const sendSettings = async () => {
    page.postMessage({ type: 'settings', settings: await chrome.storage.local.get(DEFAULTS) });
  };

  function connect() {
    const port = (session = chrome.runtime.connect({ name: 'session' }));
    port.onMessage.addListener((message) => page.postMessage(message));
    port.onDisconnect.addListener(() => {
      if (session !== port) return;
      session = null;
      page.postMessage({ type: 'unavailable', error: 'The extension stopped.' });
    });
  }

  function onPage({ data }) {
    if (data?.type === 'fov' && data.value >= 20 && data.value <= 110) {
      chrome.storage.local.set({ diagonalFov: data.value });
    } else if (FROM_PAGE.has(data?.type)) {
      if (data.type === 'place') {
        if (!navigator.userActivation?.hasBeenActive) return;
        if (!session) connect();
      }
      session?.postMessage({ type: data.type });
      if (data.type === 'exit') session = null; // The background closes it.
    }
  }

  document.addEventListener('xreal-webxr:port', function handshake(event) {
    document.removeEventListener('xreal-webxr:port', handshake);
    page = event.ports[0];
    page.onmessage = onPage;
    chrome.storage.onChanged.addListener(sendSettings);
    sendSettings();
  });
  document.dispatchEvent(new Event('xreal-webxr:ready'));
})();
