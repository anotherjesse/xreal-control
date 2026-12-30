const DEFAULTS = { enabled: true, diagonalFov: 52, ipd: 63, stereo: 'auto', lead: 20 };
const field = (id) => document.getElementById(id);

chrome.storage.local.get(DEFAULTS).then((settings) => {
  for (const [key, value] of Object.entries(settings)) {
    const input = field(key);
    if (!input) continue;
    if (input.type === 'checkbox') input.checked = value; else input.value = value;
    input.addEventListener('change', () => {
      if (!input.checkValidity() || input.value === '') return;
      const next = input.type === 'checkbox' ? input.checked : input.type === 'number' ? Number(input.value) : input.value;
      chrome.storage.local.set({ [key]: next });
    });
  }
});

field('test').addEventListener('click', () => {
  const status = field('status');
  status.textContent = 'Checking…';
  const native = chrome.runtime.connectNative('local.xreal.control');
  let name, problem, moving = false;
  const timer = setTimeout(() => finish(name ? `${name} connected, but no motion data arrived.` : problem ?? 'The glasses did not reply.'), 30_000);
  let done = false;
  function finish(text) { done = true; clearTimeout(timer); status.textContent = text; native.disconnect(); }
  native.onMessage.addListener((message) => {
    if (message.type === 'pose') moving = true;
    if (message.type === 'hello') {
      if (message.ok) name = message.name;
      else {
        // The first attempt makes macOS ask for permission, and only while
        // the helper is still running. Keep trying until it is answered.
        status.textContent = problem = message.error;
        setTimeout(() => { if (!done) native.postMessage({ type: 'hello' }); }, 1500);
      }
    }
    if (name && moving) finish(`${name} connected with head tracking.`);
  });
  native.onDisconnect.addListener(() => {
    done = true;
    clearTimeout(timer);
    status.textContent = `Helper unavailable: ${chrome.runtime.lastError?.message ?? 'it stopped.'} Run extension/install.sh.`;
  });
  native.postMessage({ type: 'hello' });
});
