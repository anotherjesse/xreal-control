// Runs in the page's own world. Replaces navigator.xr with IWER, driven by
// the glasses' head pose, and prepares the display around each session.
(() => {
  const loadIWER = globalThis.__xrealLoadIWER;
  delete globalThis.__xrealLoadIWER;

  // Claim the extension's port and pose node even where WebXR is unavailable,
  // so a denied frame's own scripts can never claim them.
  const { port1: bridge, port2 } = new MessageChannel();
  const poseNode = document.createElement('span');
  const announce = () => {
    document.dispatchEvent(new FocusEvent('xreal-webxr:pose', { relatedTarget: poseNode }));
    document.dispatchEvent(new MessageEvent('xreal-webxr:port', { ports: [port2] }));
  };
  document.addEventListener('xreal-webxr:ready', announce, { once: true });
  announce();
  setTimeout(() => document.removeEventListener('xreal-webxr:ready', announce));

  if (!loadIWER || !isSecureContext || !navigator) return;
  const policy = document.featurePolicy;
  if (policy?.features().includes('xr-spatial-tracking') && !policy.allowsFeature('xr-spatial-tracking')) return;

  const settings = { diagonalFov: 52, ipd: 63, stereo: 'auto', lead: 20 };
  let hasCustomFov = false;
  let modelNominalFov = null;
  const EYE_HEIGHT = 1.6;
  const NECK_TO_EYES = [0, 0.075, -0.08];
  const RAD = Math.PI / 180;
  const PREDICTION_TAU = 0.05;
  const MAX_HORIZON_MS = 85;
  const ACCEL_CAP_RATIO = 0.6;
  const clamp = (v, low, high) => Math.min(high, Math.max(low, v));

  // --- Quaternions as [x, y, z, w] ---
  const multiply = ([ax, ay, az, aw], [bx, by, bz, bw]) => [
    aw * bx + ax * bw + ay * bz - az * by,
    aw * by - ax * bz + ay * bw + az * bx,
    aw * bz + ax * by - ay * bx + az * bw,
    aw * bw - ax * bx - ay * by - az * bz,
  ];
  const invertQuat = ([x, y, z, w]) => [-x, -y, -z, w];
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

  function nominalFovForModel(name) {
    if (typeof name !== 'string') return null;
    if (/one\s*pro/i.test(name)) return 57;
    if (/\bone\b/i.test(name)) return 50;
    if (/\b1s\b/i.test(name)) return 52;
    return null;
  }

  const effectiveDiagonalFov = () => (hasCustomFov || modelNominalFov == null ? settings.diagonalFov : modelNominalFov);

  // --- Bridge to the extension ---
  const waiting = new Map();
  let nextRequestId = 1;
  let pose = null;
  let poseLost = false;
  let hasReceivedPose = false;
  let lastHeadQuat = [0, 0, 0, 1];
  let lastPoseReceivedAt = 0;
  let clockOffset = Infinity;
  let lastClockUpdateAt = 0;
  let sustainedOffsetJumps = 0;
  let currentEpoch = 0;
  let pendingRecenterEpoch = 0;
  let localRecenterInverse = null;

  function onPose(data) {
    if (!data || !Array.isArray(data.q) || data.q.length !== 4) return;
    if (typeof data.e === 'number') {
      if (data.e < currentEpoch) return;
      if (data.e > currentEpoch) {
        currentEpoch = data.e;
        if (currentEpoch >= pendingRecenterEpoch) {
          pendingRecenterEpoch = 0;
          localRecenterInverse = null;
        }
      }
    }
    if (pose && typeof data.seq === 'number' && typeof pose.seq === 'number' &&
        data.e === pose.e && data.seq <= pose.seq) {
      return;
    }
    const now = performance.now();
    const sent = typeof data.s === 'number' ? data.s : data.t;
    const observedOffset = now - sent;
    if (!Number.isFinite(clockOffset) || observedOffset <= clockOffset) {
      clockOffset = observedOffset;
      sustainedOffsetJumps = 0;
    } else if (observedOffset - clockOffset > 1000) {
      // Only re-anchor upward after 10 consecutive shifted packets (e.g. system sleep/wake),
      // never on a single packet delayed by a 300-800 ms WebGL shader-compile stall.
      sustainedOffsetJumps += 1;
      if (sustainedOffsetJumps >= 10) {
        clockOffset = observedOffset;
        sustainedOffsetJumps = 0;
      }
    } else {
      sustainedOffsetJumps = 0;
      const dtSec = Math.max(0, (now - lastClockUpdateAt) / 1000);
      // Time-based 50 ppm upward relaxation, independent of pose emission rate.
      clockOffset = Math.min(clockOffset + 0.05 * dtSec, observedOffset);
    }
    lastClockUpdateAt = now;
    lastPoseReceivedAt = now;
    pose = data;
    poseLost = false;
    hasReceivedPose = true;
  }

  poseNode.addEventListener('p', () => {
    const raw = poseNode.getAttribute('d');
    if (!raw) return;
    try { onPose(JSON.parse(raw)); } catch { /* ignore malformed frame */ }
  });

  function settleReply(type, value, id) {
    if (id != null && waiting.has(id)) {
      const entry = waiting.get(id);
      clearTimeout(entry.timer);
      waiting.delete(id);
      entry.resolve(value);
      return;
    }
    for (const [key, entry] of waiting) {
      if (entry.reply === type) {
        clearTimeout(entry.timer);
        waiting.delete(key);
        entry.resolve(value);
        return;
      }
    }
  }

  function settleAllPending(value) {
    for (const [, entry] of waiting) {
      clearTimeout(entry.timer);
      entry.resolve(value);
    }
    waiting.clear();
  }

  bridge.onmessage = ({ data }) => {
    if (!data) return;
    switch (data.type) {
      case 'settings':
        Object.assign(settings, data.settings);
        if (typeof data.hasCustomFov === 'boolean') hasCustomFov = data.hasCustomFov;
        if (active) active.needsResize = true;
        applyOptics();
        break;
      case 'pose':
        onPose(data);
        break;
      case 'recentered':
        if (typeof data.e === 'number' && data.e >= currentEpoch) {
          currentEpoch = data.e;
          if (currentEpoch >= pendingRecenterEpoch) {
            pendingRecenterEpoch = 0;
            localRecenterInverse = null;
          }
        }
        settleReply('recentered', data, data.id);
        break;
      case 'lost':
        // Hold the last rendered orientation rather than snapping violently to mouse origin.
        poseLost = true;
        break;
      case 'unavailable':
        poseLost = true;
        console.warn('[XREAL WebXR]', data.error);
        settleAllPending({ ok: false, error: data.error });
        break;
      default:
        settleReply(data.type, data, data.id);
    }
  };

  const request = (type, reply, timeout, extra = {}) => new Promise((resolve) => {
    const id = nextRequestId++;
    const timer = setTimeout(() => {
      waiting.delete(id);
      resolve({ ok: false, error: `No reply to “${type}”.` });
    }, timeout);
    waiting.set(id, { reply, resolve, timer });
    bridge.postMessage({ ...extra, type, id });
  });

  // --- Emulated headset ---
  let iwerSymbols = null;
  let device, controller, active = null;

  /** Direct symbol lookup when exported by IWER, with fallback scan. */
  const internals = (object, key, sym) => {
    if (!object) return undefined;
    if (sym && object[sym]) return object[sym];
    const found = Object.getOwnPropertySymbols(object).find((s) => object[s] && key in Object(object[s]));
    return found ? object[found] : undefined;
  };

  function viewportMetrics() {
    if (active && !active.needsResize && active.metrics) return active.metrics;
    const w = innerWidth;
    const h = Math.max(1, innerHeight);
    const dpr = devicePixelRatio || 1;
    const metrics = {
      cssWidth: w,
      cssHeight: h,
      dpr,
      pixelWidth: Math.round(w * dpr),
      pixelHeight: Math.round(h * dpr),
    };
    if (active) active.metrics = metrics;
    return metrics;
  }

  function applyOptics() {
    if (!device) return;
    const { cssWidth, cssHeight } = viewportMetrics();
    device.ipd = settings.ipd / 1000;
    const eyeWidth = cssWidth * (device.stereoEnabled ? 0.5 : 1);
    const aspect = eyeWidth / cssHeight;
    device.fovy = 2 * Math.atan(Math.tan((effectiveDiagonalFov() * RAD) / 2) / Math.hypot(1, aspect));
  }

  const displaySize = () => {
    const { pixelWidth, pixelHeight } = viewportMetrics();
    return [pixelWidth, pixelHeight];
  };

  const isImmersiveLayer = (layer) =>
    !!active && !!layer && internals(layer, 'session', iwerSymbols?.P_WEBGL_LAYER)?.session === active.session;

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
  // with the preview's canvas and refuses an immersive session beside it, and
  // its default onBaseLayerSet resets canvas.width/height to CSS pixels on
  // every updateRenderState() call (including depthNear/depthFar changes).
  function allowInline(system) {
    const headset = internals(device, 'onBaseLayerSet', iwerSymbols?.P_DEVICE);
    const attach = headset.onBaseLayerSet;
    headset.onBaseLayerSet = (layer) => {
      if (!isImmersiveLayer(layer)) return;
      const canvas = layer?.context?.canvas;
      if (!canvas) return;
      if (active.canvas !== canvas) {
        if (typeof headset.attachCanvas === 'function') headset.attachCanvas(canvas);
        else attach(layer);
        active.canvas = canvas;
        active.needsResize = true;
      }
      fitCanvas();
    };
    return (session) => {
      system.activeSession = undefined;
      // Both sessions draw to the same canvas, so previews pause cleanly while active.
      const state = internals(session, 'onDeviceFrame', iwerSymbols?.P_SESSION);
      const drawFrame = state.onDeviceFrame;
      let pausedWhileActive = false;
      state.onDeviceFrame = (...args) => {
        if (active) {
          if (!pausedWhileActive) {
            pausedWhileActive = true;
            active.listeners.signal.addEventListener('abort', () => {
              pausedWhileActive = false;
              if (!internals(session, 'ended', iwerSymbols?.P_SESSION)?.ended) {
                state.deviceFrameHandle = requestAnimationFrame(state.onDeviceFrame);
              }
            }, { once: true });
          }
          return;
        }
        drawFrame(...args);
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

  /**
   * Wraps an immersive XRSession so:
   * 1. Browser VSync timestamps (`rafTs`) drive refresh-rate estimation, movement dt,
   *    app `XRFrameRequestCallback` timestamps, and `XRFrame.predictedDisplayTime`.
   * 2. Canvas dimensions and FOV optics update *before* IWER builds projection matrices.
   */
  function adoptImmersive(session, current) {
    const state = internals(session, 'onDeviceFrame', iwerSymbols?.P_SESSION);
    if (!state) return session;
    current.sessionState = state;
    if (current.refreshHz > 0) {
      state.nominalFrameRate = current.refreshHz;
    }

    const drawDeviceFrame = state.onDeviceFrame;
    state.onDeviceFrame = (rafTs) => {
      if (state.ended) return;
      const now = performance.now();
      const vsyncTs = typeof rafTs === 'number' && rafTs > 0 ? rafTs : now;
      if (active === current) {
        current.onVSync(vsyncTs, now);
        if (current.needsResize || !current.canvas) {
          fitCanvas();
          applyOptics();
        }
      }
      drawDeviceFrame();
    };

    // Rebind the already-scheduled first frame so frame 1 also receives rafTs.
    if (state.deviceFrameHandle) {
      cancelAnimationFrame(state.deviceFrameHandle);
      state.deviceFrameHandle = requestAnimationFrame(state.onDeviceFrame);
    }

    const origRAF = session.requestAnimationFrame.bind(session);
    session.requestAnimationFrame = (callback) => {
      if (typeof callback !== 'function') return origRAF(callback);
      return origRAF((fallbackTime, frame) => {
        callback(current.frameTime > 0 ? current.frameTime : fallbackTime, frame);
      });
    };
    return session;
  }

  function install() {
    if (device) return;
    const iwer = loadIWER();
    iwerSymbols = iwer;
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
    const adoptInline = allowInline(internals(xr, 'grantSession', iwer.P_SYSTEM));
    Object.defineProperty(xr, 'requestSession', {
      configurable: true, writable: true,
      value: async (mode, options = {}) => {
        if (mode === 'inline' && !active) return adoptInline(await requestSession(mode, options));
        const immersive = mode === 'immersive-vr' || mode === 'immersive-ar';
        if (immersive && active) {
          throw new DOMException('An immersive session is already active.', 'InvalidStateError');
        }
        // Let IWER reject what it would reject, before touching the display.
        if (!immersive || (options.requiredFeatures ?? []).some((f) => !supported.has(f))) {
          return requestSession(mode, options);
        }
        if (!navigator.userActivation.isActive) {
          throw new DOMException('An immersive session needs a click or key press.', 'SecurityError');
        }
        const current = (active = new Presentation());
        try {
          await current.begin();
          if (current.cancelled) throw new DOMException('The immersive session was cancelled.', 'AbortError');
          const session = await requestSession(mode, options);
          current.session = session;
          adoptImmersive(session, current);
          session.addEventListener('end', () => current.end(), { once: true });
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
    refreshHz = 60;
    periodMs = 1000 / 60;
    vsyncDeltas = [];
    lastVsyncTs = 0;
    frameTime = 0;
    frameDt = 1 / 60;
    predictedDisplayTime = 0;
    canvas = null;
    styled = null;
    metrics = null;
    needsResize = true;
    sessionState = null;

    onVSync(vsyncTs, now) {
      if (this.lastVsyncTs > 0) {
        const dt = vsyncTs - this.lastVsyncTs;
        if (dt > 250) {
          this.vsyncDeltas.length = 0;
          this.frameDt = this.periodMs / 1000;
        } else {
          this.frameDt = clamp(dt, 2, 100) / 1000;
          if (dt >= 4.0 && dt <= 40.0) {
            this.vsyncDeltas.push(dt);
            if (this.vsyncDeltas.length > 24) this.vsyncDeltas.shift();
            if (this.vsyncDeltas.length >= 6) {
              const sorted = [...this.vsyncDeltas].sort((a, b) => a - b);
              // 25th percentile resists isolated dropped frames (2*T) inflating periodMs.
              const p25 = sorted[Math.floor(sorted.length * 0.25)];
              this.periodMs += (p25 - this.periodMs) * 0.2;
              const estHz = Math.round(1000 / this.periodMs);
              for (const standard of [60, 72, 90, 120]) {
                if (Math.abs(estHz - standard) <= 3 && this.sessionState) {
                  this.sessionState.nominalFrameRate = standard;
                  break;
                }
              }
            }
          }
        }
      }
      this.lastVsyncTs = vsyncTs;
      this.frameTime = vsyncTs;

      const lateness = Math.max(0, now - vsyncTs);
      const framesAhead = Math.max(1, Math.ceil((lateness - 0.5) / this.periodMs));
      const nextVsync = vsyncTs + framesAhead * this.periodMs;
      this.predictedDisplayTime = settings.lead > 0
        ? nextVsync + 0.5 * this.periodMs + settings.lead
        : nextVsync;
    }

    async begin() {
      this.listen();
      const wantStereo = settings.stereo !== 'off';
      const reply = await request('enter', 'entered', 15_000, { stereo: wantStereo });
      if (this.cancelled) return;

      if (!reply.ok) {
        console.warn('[XREAL WebXR] Glasses unavailable:', reply.error);
      } else {
        if (typeof reply.e === 'number') currentEpoch = Math.max(currentEpoch, reply.e);
        if (typeof reply.hz === 'number' && reply.hz > 0) {
          this.refreshHz = reply.hz;
          this.periodMs = 1000 / reply.hz;
          this.frameDt = 1 / reply.hz;
        }
        modelNominalFov = nominalFovForModel(reply.name);
        // Move the window *after* Full SBS re-enumeration and Quartz un-mirroring.
        await request('place', 'placed', 2000);
        if (this.cancelled) return;
      }

      let domFullscreen = !!document.fullscreenElement;
      if (!domFullscreen) {
        await Promise.race([
          document.documentElement.requestFullscreen({ navigationUI: 'hide' })
            .then(() => { domFullscreen = true; }, () => {}),
          new Promise((resolve) => setTimeout(resolve, 1500)),
        ]);
      }
      if (this.cancelled) return;

      // If transient user activation expired during a slow display mode switch,
      // ask the extension to fullscreen the browser window on the glasses.
      if (!domFullscreen && !document.fullscreenElement && reply.ok) {
        await request('place', 'placed', 1500, { fullscreen: true });
        if (this.cancelled) return;
      }

      device.stereoEnabled = settings.stereo === 'on' || (settings.stereo === 'auto' && reply.ok === true);
      if (reply.ok && device.stereoEnabled) await this.wideDisplay();
      if (this.cancelled) return;

      this.needsResize = true;
      applyOptics();
      if (reply.ok) {
        if (pose && typeof pose.e === 'number') {
          localRecenterInverse = invertQuat(pose.q);
          pendingRecenterEpoch = (currentEpoch || pose.e) + 1;
        } else if (currentEpoch > 0) {
          pendingRecenterEpoch = currentEpoch + 1;
        }
        bridge.postMessage({ type: 'recenter', id: nextRequestId++ });
      }
      // Seed clean identity viewer pose before the app creates its reference spaces.
      lastHeadQuat = [0, 0, 0, 1];
      device.position.set(0, EYE_HEIGHT, 0);
      device.quaternion.set(0, 0, 0, 1);
      internals(device, 'updateViews', iwerSymbols?.P_DEVICE)?.updateViews?.();
      document.documentElement.requestPointerLock?.()?.catch?.(() => {});
    }

    /** macOS takes a moment to settle the side-by-side viewport bounds. */
    async wideDisplay() {
      const deadline = performance.now() + 4000;
      for (let steady = 0; steady < 4 && !this.cancelled && performance.now() < deadline;) {
        if (innerWidth / Math.max(1, innerHeight) > 2.5) {
          steady += 1;
          if (steady >= 4) break;
        } else {
          steady = 0;
        }
        await new Promise((resolve) => setTimeout(resolve, 50));
      }
    }

    stop() {
      this.cancelled = true;
      if (this.session) this.session.end().catch(() => {});
      else settleAllPending({ ok: false, error: 'Session cancelled.' });
    }

    end() {
      if (active !== this) return;
      active = null;
      this.cancelled = true;
      this.listeners.abort();
      settleAllPending({ ok: false, error: 'Session ended.' });
      for (const id of ['trigger', 'squeeze', 'a-button', 'b-button']) controller.updateButtonValue(id, 0);
      controller.updateAxes('thumbstick', 0, 0);
      pose = null;
      poseLost = false;
      hasReceivedPose = false;
      lastHeadQuat = [0, 0, 0, 1];
      lastPoseReceivedAt = 0;
      clockOffset = Infinity;
      lastClockUpdateAt = 0;
      sustainedOffsetJumps = 0;
      currentEpoch = 0;
      pendingRecenterEpoch = 0;
      localRecenterInverse = null;
      modelNominalFov = null;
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
        this.needsResize = true;
        if (document.fullscreenElement) wasFullscreen = true;
        else if (wasFullscreen) this.stop();
      }, { signal });
      addEventListener('resize', () => {
        this.needsResize = true;
        applyOptics();
      }, { signal });
      addEventListener('blur', () => {
        this.keys.clear();
        this.edges.push(['trigger', 0], ['squeeze', 0]);
      }, { signal });

      const buttons = ['trigger', 'b-button', 'squeeze'];
      on('mousedown', (event) => {
        if (!document.fullscreenElement) {
          document.documentElement.requestFullscreen({ navigationUI: 'hide' }).catch(() => {});
        }
        if (!document.pointerLockElement) document.documentElement.requestPointerLock?.()?.catch?.(() => {});
        if (buttons[event.button]) this.edges.push([buttons[event.button], 1]);
      });
      on('mouseup', (event) => { if (buttons[event.button]) this.edges.push([buttons[event.button], 0]); });
      on('mousemove', (event) => {
        const useAim = hasReceivedPose;
        const target = useAim ? this.aim : this.look;
        const [yaw, pitch] = useAim ? [22 * RAD, 13 * RAD] : [Infinity, 88 * RAD];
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
        else if (event.code === 'Minus') this.adjustLead(-2);
        else if (event.code === 'Equal') this.adjustLead(2);
        else return false;
      });
      on('keyup', (event) => {
        if (event.code === 'Space') this.edges.push(['a-button', 0]);
        else if (!this.keys.delete(event.code)) return false;
      });
    }

    recenter() {
      if (pose && typeof pose.e === 'number') {
        localRecenterInverse = invertQuat(pose.q);
        pendingRecenterEpoch = (currentEpoch || pose.e) + 1;
      }
      bridge.postMessage({ type: 'recenter', id: nextRequestId++ });
      this.look = { yaw: 0, pitch: 0 };
      this.aim = { yaw: 0, pitch: 0 };
      this.walked = [0, 0];
    }

    adjustFov(step) {
      hasCustomFov = true;
      settings.diagonalFov = clamp(effectiveDiagonalFov() + step, 20, 110);
      applyOptics();
      bridge.postMessage({ type: 'fov', value: settings.diagonalFov });
    }

    adjustLead(step) {
      settings.lead = clamp(settings.lead + step, 0, MAX_HORIZON_MS);
      bridge.postMessage({ type: 'lead', value: settings.lead });
    }
  }

  function headRotation(look, targetDisplayTime) {
    if (!hasReceivedPose) return yawPitch(look.yaw, look.pitch);
    if (!pose || poseLost) return lastHeadQuat;

    const now = performance.now();
    const staleMs = now - lastPoseReceivedAt;
    if (staleMs > 120) return lastHeadQuat;

    const displayTime = targetDisplayTime > 0 ? targetDisplayTime : now + settings.lead;
    let horizonMs = clamp(displayTime - (pose.t + clockOffset), 0, MAX_HORIZON_MS);
    if (staleMs > 50) horizonMs *= Math.exp(-(staleMs - 50) / 35);
    let h = horizonMs / 1000;

    const [wx, wy, wz] = pose.w;
    const speed = Math.hypot(wx, wy, wz);
    let q = pose.q;
    if (speed >= 1e-5 && h > 0) {
      const a = pose.a;
      let tx = wx * h;
      let ty = wy * h;
      let tz = wz * h;
      if (Array.isArray(a) && a.length === 3) {
        const [ax, ay, az] = a;
        const dot = wx * ax + wy * ay + wz * az;
        if (dot < 0) {
          // Brake extrapolation at the predicted stop apex so the view never rubber-bands backwards.
          const ratio = (speed * speed) / (-dot * PREDICTION_TAU);
          if (ratio < 1) {
            h = Math.min(h, -PREDICTION_TAU * Math.log(1 - ratio));
            tx = wx * h;
            ty = wy * h;
            tz = wz * h;
          }
        }
        const decay = PREDICTION_TAU * (h - PREDICTION_TAU * (1 - Math.exp(-h / PREDICTION_TAU)));
        let dax = ax * decay;
        let day = ay * decay;
        let daz = az * decay;
        if (dot >= 0) {
          const maxBoost = ACCEL_CAP_RATIO * speed * h;
          const boostMag = Math.hypot(dax, day, daz);
          if (boostMag > maxBoost && boostMag > 1e-9) {
            const scale = maxBoost / boostMag;
            dax *= scale;
            day *= scale;
            daz *= scale;
          }
        }
        tx += dax;
        ty += day;
        tz += daz;
      }
      const angle = Math.hypot(tx, ty, tz);
      if (angle >= 1e-7) {
        q = multiply(q, axisAngle(tx / angle, ty / angle, tz / angle, angle));
      }
    }
    if (localRecenterInverse && typeof pose.e === 'number' && pose.e < pendingRecenterEpoch) {
      q = multiply(localRecenterInverse, q);
    }
    lastHeadQuat = q;
    return q;
  }

  function updateFrame(fallbackElapsed) {
    if (!active) return;
    if (active.needsResize || !active.canvas) fitCanvas();

    const frameInternal = active.sessionState?.activeFrame
      ? internals(active.sessionState.activeFrame, 'predictedDisplayTime', iwerSymbols?.P_FRAME)
      : null;
    if (frameInternal && active.predictedDisplayTime > 0) {
      frameInternal.predictedDisplayTime = active.predictedDisplayTime;
    }

    const { keys, look, aim, walked, edges } = active;
    const dt = active.frameTime > 0 ? active.frameDt : fallbackElapsed;
    const q = headRotation(look, active.predictedDisplayTime);

    const strafe = keys.has('KeyD') - keys.has('KeyA');
    const advance = keys.has('KeyW') - keys.has('KeyS');
    if (strafe !== 0 || advance !== 0) {
      const forward = rotate(q, [0, 0, -1]);
      const heading = Math.atan2(-forward[0], -forward[2]);
      const step = 1.5 * dt;
      walked[0] += (strafe * Math.cos(heading) - advance * Math.sin(heading)) * step;
      walked[1] += (-strafe * Math.sin(heading) - advance * Math.cos(heading)) * step;
    }

    // "p" is optional: real position in metres, once the helper can supply it.
    let headX = walked[0];
    let headY = EYE_HEIGHT;
    let headZ = walked[1];
    if (pose?.p) {
      headX += pose.p[0];
      headY += pose.p[1];
      headZ += pose.p[2];
    } else {
      const neck = rotate(q, NECK_TO_EYES);
      headX += neck[0] - NECK_TO_EYES[0];
      headY += neck[1] - NECK_TO_EYES[1];
      headZ += neck[2] - NECK_TO_EYES[2];
    }
    device.position.set(headX, headY, headZ);
    device.quaternion.set(q[0], q[1], q[2], q[3]);

    // A controller held low on the right, aimed at the pointer 3 m ahead.
    const hand = [0.12, -0.18, -0.25];
    const target = rotate(yawPitch(aim.yaw, aim.pitch), [0, 0, -3]);
    const offset = rotate(q, hand);
    controller.position.set(headX + offset[0], headY + offset[1], headZ + offset[2]);
    const ray = pointAt([target[0] - hand[0], target[1] - hand[1], target[2] - hand[2]]);
    const ctrlQuat = multiply(q, ray);
    controller.quaternion.set(ctrlQuat[0], ctrlQuat[1], ctrlQuat[2], ctrlQuat[3]);

    // One change per button per frame, so a quick click is never lost.
    if (edges.length > 0) {
      const changed = new Set();
      for (let i = 0; i < edges.length;) {
        const [id, value] = edges[i];
        if (changed.has(id)) { i++; continue; }
        controller.updateButtonValue(id, value);
        changed.add(id);
        edges.splice(i, 1);
      }
    }
    controller.updateAxes('thumbstick', keys.has('ArrowRight') - keys.has('ArrowLeft'), keys.has('ArrowDown') - keys.has('ArrowUp'));
  }

  /** Sizes the cached presentation canvas only when viewport metrics actually change. */
  function fitCanvas() {
    if (!active) return;
    let canvas = active.canvas;
    if (!canvas || canvas.parentElement !== device.canvasContainer) {
      const candidate = device.canvasContainer.querySelector('canvas');
      if (!candidate || !(candidate.getContext('webgl2') || candidate.getContext('webgl'))) return;
      canvas = active.canvas = candidate;
    }
    const { pixelWidth, pixelHeight } = viewportMetrics();
    active.needsResize = false;
    if (canvas.width !== pixelWidth || canvas.height !== pixelHeight) {
      canvas.width = pixelWidth;
      canvas.height = pixelHeight;
    }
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
