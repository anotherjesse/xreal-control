// Runs in the page's own world. Replaces navigator.xr with IWER, driven by
// the glasses' head pose, and prepares the display around each session.
(() => {
  const loadIWER = globalThis.__xrealLoadIWER;
  delete globalThis.__xrealLoadIWER;

  // Claim the extension's port even where WebXR is unavailable. Otherwise
  // the page's own scripts could claim it.
  const { port1: bridge, port2 } = new MessageChannel();
  const announce = () => document.dispatchEvent(new MessageEvent('xreal-webxr:port', { ports: [port2] }));
  document.addEventListener('xreal-webxr:ready', announce, { once: true });
  announce();
  setTimeout(() => document.removeEventListener('xreal-webxr:ready', announce));

  if (!loadIWER || !isSecureContext || !navigator) return;
  const policy = document.featurePolicy;
  if (policy?.features().includes('xr-spatial-tracking') && !policy.allowsFeature('xr-spatial-tracking')) return;

  const settings = { diagonalFov: 52, ipd: 63, stereo: 'auto', lead: 20 };
  const EYE_HEIGHT = 1.6;
  const NECK_TO_EYES = [0, 0.075, -0.08];
  const RAD = Math.PI / 180;
  const clamp = (v, low, high) => Math.min(high, Math.max(low, v));

  // --- Quaternions as [x, y, z, w] ---
  const multiply = ([ax, ay, az, aw], [bx, by, bz, bw]) => [
    aw * bx + ax * bw + ay * bz - az * by,
    aw * by - ax * bz + ay * bw + az * bx,
    aw * bz + ax * by - ay * bx + az * bw,
    aw * bw - ax * bx - ay * by - az * bz,
  ];
  const axisAngle = (x, y, z, angle) => {
    const s = Math.sin(angle / 2);
    return [x * s, y * s, z * s, Math.cos(angle / 2)];
  };
  const rotate = (q, [x, y, z]) => {
    const [rx, ry, rz] = multiply(multiply(q, [x, y, z, 0]), [-q[0], -q[1], -q[2], q[3]]);
    return [rx, ry, rz];
  };
  const yawPitch = (yaw, pitch) => multiply(axisAngle(0, 1, 0, yaw), axisAngle(1, 0, 0, pitch));
  /** Shortest rotation taking -z to a direction in front of the viewer. */
  const pointAt = ([x, y, z]) => {
    const length = Math.hypot(x, y, z);
    const q = [y / length, -x / length, 0, 1 - z / length];
    const n = Math.hypot(...q);
    return q.map((v) => v / n);
  };

  // --- Bridge to the extension ---
  const waiting = new Map();
  let pose = null;
  let clockOffset = Infinity;

  bridge.onmessage = ({ data }) => {
    switch (data.type) {
      case 'settings': Object.assign(settings, data.settings); applyOptics(); break;
      case 'pose':
        // The smallest offset seen is the one with the least queueing delay.
        clockOffset = Math.min(clockOffset + 0.001, performance.now() - data.t);
        pose = data;
        break;
      case 'lost': pose = null; break;
      case 'unavailable':
        pose = null;
        console.warn('[XREAL WebXR]', data.error);
        settle('placed', data);
        // This can arrive before the session asks to enter.
        if (active) active.unavailable = { ok: false, error: data.error };
        settle('entered', { ok: false, error: data.error });
        break;
      default: settle(data.type, data);
    }
  };
  const settle = (type, value) => { waiting.get(type)?.(value); waiting.delete(type); };
  const request = (type, reply, timeout) => new Promise((resolve) => {
    waiting.set(reply, resolve);
    setTimeout(resolve, timeout, { ok: false, error: `No reply to “${type}”.` });
    bridge.postMessage({ type });
  });

  // --- Emulated headset ---
  let device, controller, active = null;

  function applyOptics() {
    if (!device) return;
    device.ipd = settings.ipd / 1000;
    const width = innerWidth * (device.stereoEnabled ? 0.5 : 1);
    const aspect = width / Math.max(1, innerHeight);
    device.fovy = 2 * Math.atan(Math.tan((settings.diagonalFov * RAD) / 2) / Math.hypot(1, aspect));
  }

  /** IWER keeps its state under symbols. Finds the one holding a given key. */
  const internals = (object, key) =>
    object[Object.getOwnPropertySymbols(object).find((symbol) => object[symbol] && key in Object(object[symbol]))];

  const displaySize = () => [Math.round(innerWidth * devicePixelRatio), Math.round(innerHeight * devicePixelRatio)];
  const isImmersiveLayer = (layer) => !!active && !!layer && internals(layer, 'session')?.session === active.session;

  // IWER reports the canvas's live drawingBuffer size as XRWebGLLayer's dimensions,
  // which breaks renderers like Three.js that call setPixelRatio(1) before reading
  // framebufferWidth/Height to allocate their XR render target and post-processing buffers.
  function matchLayerToDisplay() {
    const proto = globalThis.XRWebGLLayer?.prototype;
    if (!proto) return;
    for (const [prop, index] of [['framebufferWidth', 0], ['framebufferHeight', 1]]) {
      const descriptor = Object.getOwnPropertyDescriptor(proto, prop);
      if (!descriptor?.get) continue;
      Object.defineProperty(proto, prop, {
        ...descriptor,
        get() { return isImmersiveLayer(this) ? displaySize()[index] : descriptor.get.call(this); },
      });
    }
  }

  // IWER treats an inline preview like a headset session: it covers the page
  // with the preview's canvas and refuses an immersive session beside it.
  // Browsers leave previews in the page, so undo both.
  function allowInline(system) {
    const headset = internals(device, 'onBaseLayerSet');
    const attach = headset.onBaseLayerSet;
    headset.onBaseLayerSet = (layer) => {
      if (!isImmersiveLayer(layer)) return;
      attach(layer);
      fitCanvas();
    };
    return (session) => {
      system.activeSession = undefined;
      // Both sessions draw to the same canvas, so previews wait their turn.
      const state = internals(session, 'onDeviceFrame');
      const drawFrame = state.onDeviceFrame;
      state.onDeviceFrame = (...args) => {
        if (active) state.deviceFrameHandle = requestAnimationFrame(state.onDeviceFrame);
        else drawFrame(...args);
      };
      const end = session.end.bind(session);
      session.end = async () => {
        if (!active) return end();
        // Ending now would tear down the headset's canvas.
        active.listeners.signal.addEventListener('abort', () => setTimeout(end));
      };
      return session;
    };
  }

  function install() {
    if (device) return;
    const iwer = loadIWER();
    device = new iwer.XRDevice({
      ...iwer.metaQuest3,
      name: 'XREAL',
      // Black is transparent on these lenses, so AR blends additively.
      environmentBlendModes: { 'immersive-vr': 'opaque', 'immersive-ar': 'additive' },
      supportedFeatures: ['viewer', 'local', 'local-floor', 'bounded-floor', 'unbounded'],
      supportedFrameRates: [60, 72, 90, 120],
      internalNominalFrameRate: 60,
      visibilityMask: undefined,
      userAgent: navigator.userAgent,
    }, { stereoEnabled: false });
    device.installRuntime({ forceInstall: true });
    matchLayerToDisplay();
    device.canvasContainer.style.zIndex = '2147483647';
    device.canvasContainer.style.background = '#000';
    device.canvasContainer.style.cursor = 'none';
    controller = device.controllers.right;
    device.controllers.left.connected = false;

    // IWER calls this first in each frame, just before it samples the views.
    const updateRemote = device.remote.update.bind(device.remote);
    device.remote.update = (elapsed) => { updateRemote(elapsed); updateFrame(elapsed / 1000); };

    const xr = navigator.xr;
    const requestSession = xr.requestSession.bind(xr);
    const supported = new Set(device.supportedFeatures);
    const adoptInline = allowInline(internals(xr, 'grantSession'));
    Object.defineProperty(xr, 'requestSession', {
      configurable: true, writable: true,
      value: async (mode, options = {}) => {
        if (mode === 'inline' && !active) return adoptInline(await requestSession(mode, options));
        const immersive = mode === 'immersive-vr' || mode === 'immersive-ar';
        // Let IWER reject what it would reject, before touching the display.
        if (!immersive || active || (options.requiredFeatures ?? []).some((f) => !supported.has(f))) {
          return requestSession(mode, options);
        }
        if (!navigator.userActivation.isActive) {
          throw new DOMException('An immersive session needs a click or key press.', 'SecurityError');
        }
        const current = (active = new Presentation());
        try {
          await current.begin();
          const session = await requestSession(mode, options);
          session.addEventListener('end', () => current.end(), { once: true });
          current.session = session;
          if (current.cancelled) session.end();
          return session;
        } catch (error) {
          current.end();
          throw error;
        }
      },
    });
  }

  // --- One immersive session: display, window and input ---
  class Presentation {
    keys = new Set();
    edges = [];
    look = { yaw: 0, pitch: 0 };   // Mouse view, without head tracking.
    aim = { yaw: 0, pitch: 0 };    // Pointer offset from the view centre.
    walked = [0, 0];
    listeners = new AbortController();

    async begin() {
      await request('place', 'placed', 1500);
      await Promise.race([
        document.documentElement.requestFullscreen({ navigationUI: 'hide' }).catch(() => {}),
        new Promise((resolve) => setTimeout(resolve, 2000)),
      ]);
      this.listen();
      const reply = this.unavailable ?? await request('enter', 'entered', 10_000);
      if (!reply.ok) console.warn('[XREAL WebXR] Glasses unavailable:', reply.error);
      device.stereoEnabled = settings.stereo === 'on' || (settings.stereo === 'auto' && reply.ok === true);
      if (reply.ok) await this.wideDisplay();
      applyOptics();
      bridge.postMessage({ type: 'recenter' });
      document.documentElement.requestPointerLock?.()?.catch?.(() => {});
    }

    /** macOS takes a moment to notice the side-by-side display mode. */
    async wideDisplay() {
      const deadline = performance.now() + 5000;
      for (let steady = 0; steady < 4 && performance.now() < deadline;) {
        await new Promise((resolve) => setTimeout(resolve, 100));
        steady = innerWidth / innerHeight > 2.5 ? steady + 1 : 0;
      }
    }

    stop() {
      this.cancelled = true;
      this.session?.end().catch(() => {});
    }

    end() {
      if (active !== this) return;
      active = null;
      this.listeners.abort();
      for (const id of ['trigger', 'squeeze', 'a-button', 'b-button']) controller.updateButtonValue(id, 0);
      controller.updateAxes('thumbstick', 0, 0);
      pose = null;
      clockOffset = Infinity;
      bridge.postMessage({ type: 'exit' });
      if (document.pointerLockElement) document.exitPointerLock();
      if (document.fullscreenElement) document.exitFullscreen().catch(() => {});
    }

    listen() {
      const { signal } = this.listeners;
      const on = (type, handler) => addEventListener(type, (event) => {
        if (handler(event) === false) return;
        event.preventDefault();
        event.stopImmediatePropagation();
      }, { capture: true, passive: false, signal });

      let wasFullscreen = !!document.fullscreenElement;
      document.addEventListener('fullscreenchange', () => {
        if (document.fullscreenElement) wasFullscreen = true;
        else if (wasFullscreen) this.stop();
      }, { signal });
      addEventListener('resize', applyOptics, { signal });
      addEventListener('blur', () => {
        this.keys.clear();
        this.edges.push(['trigger', 0], ['squeeze', 0]);
      }, { signal });

      const buttons = ['trigger', 'b-button', 'squeeze'];
      on('mousedown', (event) => {
        if (!document.pointerLockElement) document.documentElement.requestPointerLock?.()?.catch?.(() => {});
        if (buttons[event.button]) this.edges.push([buttons[event.button], 1]);
      });
      on('mouseup', (event) => { if (buttons[event.button]) this.edges.push([buttons[event.button], 0]); });
      on('mousemove', (event) => {
        const target = pose ? this.aim : this.look;
        const [yaw, pitch] = pose ? [22 * RAD, 13 * RAD] : [Infinity, 88 * RAD];
        target.yaw = clamp(target.yaw - event.movementX * 0.0015, -yaw, yaw);
        target.pitch = clamp(target.pitch - event.movementY * 0.0015, -pitch, pitch);
      });
      for (const type of ['click', 'dblclick', 'auxclick', 'contextmenu', 'wheel', 'pointerdown', 'pointerup', 'pointermove']) {
        on(type, () => {});
      }

      const held = new Set(['KeyW', 'KeyA', 'KeyS', 'KeyD', 'ArrowUp', 'ArrowDown', 'ArrowLeft', 'ArrowRight']);
      on('keydown', (event) => {
        if (event.metaKey || event.ctrlKey || event.altKey) return false;
        if (held.has(event.code)) this.keys.add(event.code);
        else if (event.code === 'Escape') this.stop();
        else if (event.code === 'Space') { if (!event.repeat) this.edges.push(['a-button', 1]); }
        else if (event.code === 'KeyR') this.recenter();
        else if (event.code === 'BracketLeft') this.adjustFov(-1);
        else if (event.code === 'BracketRight') this.adjustFov(1);
        else return false;
      });
      on('keyup', (event) => {
        if (event.code === 'Space') this.edges.push(['a-button', 0]);
        else if (!this.keys.delete(event.code)) return false;
      });
    }

    recenter() {
      bridge.postMessage({ type: 'recenter' });
      this.look = { yaw: 0, pitch: 0 };
      this.aim = { yaw: 0, pitch: 0 };
      this.walked = [0, 0];
    }

    adjustFov(step) {
      settings.diagonalFov = clamp(settings.diagonalFov + step, 20, 110);
      applyOptics();
      bridge.postMessage({ type: 'fov', value: settings.diagonalFov });
    }
  }

  function headRotation(look) {
    if (!pose) return yawPitch(look.yaw, look.pitch);
    // Carry the last sample forward to roughly when this frame is visible.
    const age = clamp(performance.now() - pose.t - clockOffset + settings.lead, 0, 60) / 1000;
    const speed = Math.hypot(...pose.w);
    if (speed < 1e-6) return pose.q;
    return multiply(pose.q, axisAngle(...pose.w.map((v) => v / speed), speed * age));
  }

  function updateFrame(elapsed) {
    if (!active) return;
    fitCanvas();
    const { keys, look, aim, walked, edges } = active;
    const q = headRotation(look);

    const forward = rotate(q, [0, 0, -1]);
    const heading = Math.atan2(-forward[0], -forward[2]);
    const strafe = keys.has('KeyD') - keys.has('KeyA');
    const advance = keys.has('KeyW') - keys.has('KeyS');
    const step = 1.5 * elapsed;
    walked[0] += (strafe * Math.cos(heading) - advance * Math.sin(heading)) * step;
    walked[1] += (-strafe * Math.sin(heading) - advance * Math.cos(heading)) * step;

    // "p" is optional: real position in metres, once the helper can supply it.
    const eyes = pose?.p ?? rotate(q, NECK_TO_EYES).map((v, i) => v - NECK_TO_EYES[i]);
    const head = [eyes[0] + walked[0], eyes[1] + EYE_HEIGHT, eyes[2] + walked[1]];
    device.position.set(...head);
    device.quaternion.set(...q);

    // A controller held low on the right, aimed at the pointer 3 m ahead.
    const hand = [0.12, -0.18, -0.25];
    const target = rotate(yawPitch(aim.yaw, aim.pitch), [0, 0, -3]);
    const offset = rotate(q, hand);
    controller.position.set(...head.map((v, i) => v + offset[i]));
    controller.quaternion.set(...multiply(q, pointAt(target.map((v, i) => v - hand[i]))));
    // One change per button per frame, so a quick click is never lost.
    const changed = new Set();
    for (let i = 0; i < edges.length;) {
      const [id, value] = edges[i];
      if (changed.has(id)) { i++; continue; }
      controller.updateButtonValue(id, value);
      changed.add(id);
      edges.splice(i, 1);
    }
    controller.updateAxes('thumbstick', keys.has('ArrowRight') - keys.has('ArrowLeft'), keys.has('ArrowDown') - keys.has('ArrowUp'));
  }

  /** IWER sizes the canvas once, but the display can change mid-session. */
  function fitCanvas() {
    const canvas = device.canvasContainer.querySelector('canvas');
    if (!canvas || !(canvas.getContext('webgl2') || canvas.getContext('webgl'))) return;
    const [width, height] = displaySize();
    if (canvas.width !== width || canvas.height !== height) Object.assign(canvas, { width, height });
    if (active.styled !== canvas) {
      active.styled = canvas;
      const previous = canvas.style.cssText;
      canvas.style.cssText += ';width:100%!important;height:100%!important;max-width:none!important;max-height:none!important;';
      active.listeners.signal.addEventListener('abort', () => { canvas.style.cssText = previous; });
    }
  }

  // Loading IWER replaces the XR globals, so wait until a page looks for them.
  Object.defineProperty(navigator, 'xr', {
    configurable: true, enumerable: true,
    get() {
      delete navigator.xr; // IWER looks at the native value while installing.
      install();
      return navigator.xr;
    },
  });
})();
