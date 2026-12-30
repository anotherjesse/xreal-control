// Isolated-world relay between page.js and the extension. Control messages
// travel over a private MessagePort; high-rate poses cross synchronously on a
// never-attached DOM node exchanged before any page script can run.
(() => {
  if (!isSecureContext) return;
  const policy = document.featurePolicy;
  if (policy?.features().includes('xr-spatial-tracking') && !policy.allowsFeature('xr-spatial-tracking')) return;

  const DEFAULTS = { diagonalFov: 52, ipd: 63, stereo: 'auto', lead: 20 };
  const FROM_PAGE = new Set(['place', 'enter', 'recenter', 'exit']);
  const poseEvent = new Event('p');
  let page, poseNode, session;

  const sendSettings = async () => {
    if (!page) return;
    const stored = await chrome.storage.local.get(null);
    const settings = {
      diagonalFov: stored.diagonalFov ?? DEFAULTS.diagonalFov,
      ipd: stored.ipd ?? DEFAULTS.ipd,
      stereo: stored.stereo ?? DEFAULTS.stereo,
      lead: stored.lead ?? DEFAULTS.lead,
    };
    page.postMessage({
      type: 'settings',
      settings,
      hasCustomFov: typeof stored.diagonalFov === 'number',
    });
  };

  function connect() {
    const port = (session = chrome.runtime.connect({ name: 'session' }));
    port.onMessage.addListener((message) => {
      if (message?.type === 'pose' && poseNode) {
        poseNode.setAttribute('d', JSON.stringify(message));
        poseNode.dispatchEvent(poseEvent);
      } else {
        page?.postMessage(message);
      }
    });
    port.onDisconnect.addListener(() => {
      if (session !== port) return;
      session = null;
      page?.postMessage({ type: 'unavailable', error: 'The extension stopped.' });
    });
  }

  function onPage({ data }) {
    if (data?.type === 'fov' && data.value >= 20 && data.value <= 110) {
      chrome.storage.local.set({ diagonalFov: data.value });
    } else if (data?.type === 'lead' && data.value >= 0 && data.value <= 85) {
      chrome.storage.local.set({ lead: data.value });
    } else if (FROM_PAGE.has(data?.type)) {
      if (data.type === 'enter' || data.type === 'place') {
        if (!navigator.userActivation?.hasBeenActive) return;
        if (!session) connect();
      }
      const out = { type: data.type, id: data.id };
      if (data.type === 'enter') out.stereo = data.stereo !== false;
      if (data.type === 'place') out.fullscreen = !!data.fullscreen;
      session?.postMessage(out);
      if (data.type === 'exit') session = null; // The background closes it.
    }
  }

  document.addEventListener('xreal-webxr:pose', function bindPose(event) {
    event.stopImmediatePropagation();
    if (event.relatedTarget instanceof Element) {
      document.removeEventListener('xreal-webxr:pose', bindPose, true);
      poseNode = event.relatedTarget;
    }
  }, true);

  document.addEventListener('xreal-webxr:port', function handshake(event) {
    event.stopImmediatePropagation();
    if (!event.ports?.[0]) return;
    document.removeEventListener('xreal-webxr:port', handshake, true);
    page = event.ports[0];
    page.onmessage = onPage;
    chrome.storage.onChanged.addListener(sendSettings);
    sendSettings();
  }, true);

  document.dispatchEvent(new Event('xreal-webxr:ready'));
})();
