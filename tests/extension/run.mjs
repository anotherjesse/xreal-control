// End-to-end check in a disposable Chromium profile with a fake helper.
// CHROMIUM=/path/to/chromium npm test   (Chrome itself ignores --load-extension)
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, extname, join, normalize } from 'node:path';
import { fileURLToPath } from 'node:url';
import { chromium } from 'playwright-core';

const here = dirname(fileURLToPath(import.meta.url));
const extension = join(here, '../../extension');
const profile = mkdtempSync(join(tmpdir(), 'xreal-webxr-'));
const log = join(profile, 'host.log');
const scenarioFile = join(profile, 'scenario.json');
writeFileSync(log, '');
const launcher = join(profile, 'host.sh');
writeFileSync(launcher, `#!/bin/sh\nexec "${process.execPath}" "${join(here, 'fake-host.mjs')}" "${log}" "${scenarioFile}"\n`);
chmodSync(launcher, 0o755);
mkdirSync(join(profile, 'NativeMessagingHosts'));
writeFileSync(join(profile, 'NativeMessagingHosts/local.xreal.control.json'), JSON.stringify({
  name: 'local.xreal.control', description: 'test', type: 'stdio', path: launcher,
  allowed_origins: ['chrome-extension://cpcgekfenngapdmnhbagjknolabhbfoe/'],
}));

const server = createServer((req, res) => {
  const path = normalize(new URL(req.url, 'http://x').pathname);
  const file = path === '/' || path === '/inline.html' ? join(here, path === '/' ? 'page.html' : 'inline.html') : path.startsWith('/three/') ? join(here, 'node_modules', path) : null;
  if (!file || !existsSync(file)) return res.writeHead(404).end();
  res.writeHead(200, { 'content-type': { '.html': 'text/html', '.js': 'text/javascript' }[extname(file)] ?? 'text/plain' });
  res.end(readFileSync(file));
});
await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
const url = `http://127.0.0.1:${server.address().port}/`;

const context = await chromium.launchPersistentContext(profile, {
  executablePath: process.env.CHROMIUM ?? chromium.executablePath(), headless: false, viewport: null,
  args: ['--headless=new', `--disable-extensions-except=${extension}`, `--load-extension=${extension}`, '--window-size=1920,600'],
  ignoreDefaultArgs: ['--disable-extensions'],
});
const hostLog = () => readFileSync(log, 'utf8').trim().split('\n').filter(Boolean);
const until = async (check, what) => {
  for (let i = 0; i < 100; i++) { if (await check()) return; await new Promise((r) => setTimeout(r, 100)); }
  throw new Error(`Timed out: ${what}`);
};
const problems = [];
try {
  const worker = context.serviceWorkers()[0] ?? await context.waitForEvent('serviceworker');
  await until(() => worker.evaluate(async () => (await chrome.scripting.getRegisteredContentScripts()).length === 2), 'scripts registered');
  const page = await context.newPage();
  page.on('pageerror', (e) => problems.push(e.message));
  page.on('requestfailed', (r) => problems.push(r.url()));
  page.on('console', (m) => { if (['error', 'warning'].includes(m.type())) problems.push(m.text()); });
  await page.goto(url);

  assert.equal(await page.evaluate(() => typeof globalThis.__xrealLoadIWER), 'undefined', 'loader is not exposed');
  await until(() => page.getByText('ENTER VR').count(), 'three.js offers Enter VR');
  assert.equal(await page.evaluate(() => window.ungestured), 'SecurityError', 'needs a gesture');
  assert.deepEqual(hostLog(), [], 'the helper only runs during a session');

  await page.getByText('ENTER VR').click();
  await until(() => page.evaluate(() => window.pose && events.includes('start')), 'session starts');
  await until(() => page.evaluate(() => Math.abs(pose.q[1] - Math.sin(Math.PI / 12)) < 0.01), 'head pose reaches the page');
  assert.deepEqual(await page.evaluate(() => pose.eyes), ['left', 'right']);
  await until(() => page.evaluate(() => size[0] === size[2] && size[1] === size[3]), 'canvas fills the display');
  assert.deepEqual(await page.evaluate(() => size.slice(4)), await page.evaluate(() => size.slice(2, 4)), 'XR render target matches the display size');
  await until(() => page.evaluate(() => red?.every((v) => v !== null)), 'both eyes see the red ball');
  const [left, right] = await page.evaluate(() => red);
  console.log('red ball, fraction of each eye:', left.toFixed(3), right.toFixed(3));
  const [m0, m5] = await page.evaluate(() => [pose.proj[0], pose.proj[5]]);
  // 63 mm apart at 1 m. Turning left also swings the eyes 40 mm left about the neck.
  assert.ok(Math.abs(left - right - 0.063 * m0 / 2) < 0.006, 'crossed disparity matches the eye distance');
  assert.ok(Math.abs((left + right) / 2 - 0.5 - 0.04 * m0 / 2) < 0.012, 'the view turned left with the head');
  const diagonal = 2 * Math.atan(Math.hypot(1 / m0, 1 / m5)) * 180 / Math.PI;
  assert.ok(Math.abs(diagonal - 52) < 0.1, `diagonal view is ${diagonal}`);
  if (process.env.SCREENSHOT) await page.screenshot({ path: process.env.SCREENSHOT });

  await page.mouse.click(300, 200);
  await until(() => page.evaluate(() => events.includes('selectend')), 'click selects');
  assert.ok(await page.evaluate(() => events.filter((e) => e === 'page-click').length <= 1), 'session clicks stay out of the page');

  const second = await context.newPage();
  await second.goto(url);
  const clicked = Date.now();
  await second.getByText('ENTER VR').click();
  await until(() => second.evaluate(() => events.includes('start')), 'a second page still starts, without the glasses');
  assert.ok(Date.now() - clicked < 6000, 'a page without the glasses does not wait for a reply');
  await second.close();
  assert.equal(hostLog().filter((l) => l === 'enter').length, 1, 'only one page drives the glasses');

  await page.bringToFront();
  await page.keyboard.press('Escape');
  await until(() => page.evaluate(() => events.includes('end')), 'Escape ends the session');
  await until(() => hostLog().includes('eof'), 'the helper is released');
  assert.deepEqual(hostLog().filter((l) => l !== 'recenter'), ['enter', 'exit', 'eof']);
  assert.deepEqual(await page.evaluate(() => { const c = document.querySelector('canvas'); return [c.parentElement === document.body, c.style.width]; }), [true, '400px']);

  await page.evaluate(() => { events.length = 0; });
  await page.getByText('ENTER VR').click();
  await until(() => page.evaluate(() => events.includes('start')), 'a session can start again');
  await page.close();
  await until(() => hostLog().filter((l) => l === 'eof').length === 2, 'closing the tab restores the glasses');
  assert.equal(hostLog().filter((l) => l === 'exit').length, 2);

  // A frame denied WebXR must not be able to claim the extension's port.
  const denied = await context.newPage();
  await denied.goto(url + 'inline.html');
  await denied.evaluate(() => new Promise((resolve) => {
    document.body.append(Object.assign(document.createElement('iframe'), { src: '/inline.html', allow: "xr-spatial-tracking 'none'", onload: resolve }));
  }));
  assert.equal(await denied.frames()[1].evaluate(() => new Promise((resolve) => {
    const { port1, port2 } = new MessageChannel();
    port1.onmessage = ({ data }) => resolve(data.type);
    document.dispatchEvent(new MessageEvent('xreal-webxr:port', { ports: [port2] }));
    setTimeout(resolve, 1000, 'ignored');
  })), 'ignored', 'a denied frame cannot reach the extension');
  await denied.close();

  // An inline preview must neither cover the page nor block AR.
  const ar = await context.newPage();
  ar.on('pageerror', (e) => problems.push(e.message));
  await ar.goto(url + 'inline.html');
  await until(() => ar.evaluate(() => frames_.inline > 5 && views === 1), 'the preview draws');
  assert.ok(await ar.evaluate(() => document.querySelector('canvas').parentElement === document.body), 'the preview stays in the page');
  await ar.click('#enter', { timeout: 3000 });
  await until(() => ar.evaluate(() => frames_.ar > 5 && views === 2), 'AR starts beside the preview');
  assert.equal(await ar.evaluate(() => blend), 'additive');
  const paused = await ar.evaluate(() => frames_.inline);
  await ar.mouse.click(300, 200);
  await until(() => ar.evaluate(() => selects.length), 'AR receives the click');
  assert.deepEqual(await ar.evaluate(() => selects), ['ar']);
  assert.equal(await ar.evaluate(() => frames_.inline), paused, 'the preview is paused');
  await ar.keyboard.press('Escape');
  await until(() => ar.evaluate((n) => window.ended && frames_.inline > n && views === 1, paused), 'the preview resumes');
  assert.deepEqual(await ar.evaluate(() => { const c = document.querySelector('canvas'); return [c.parentElement === document.body, c.width]; }), [true, 300]);
  await ar.close();

  // Dynamic prediction, deceleration braking, tracking-loss hold, recenter
  // epoch protection, depth-only updateRenderState, concurrent requestSession
  // rejection, and private cross-world pose delivery.
  const setScenario = (obj) => writeFileSync(scenarioFile, obj ? JSON.stringify(obj) : '');
  const motion = await context.newPage();
  motion.on('pageerror', (e) => problems.push(e.message));
  await motion.goto(url + 'inline.html');

  // Spy for leaked pose events on document/window and test concurrent requestSession.
  await motion.evaluate(() => {
    window.leakedPoses = 0;
    for (const target of [window, document]) {
      for (const evt of ['p', 'message', 'xreal-webxr:pose', 'xreal-webxr:port']) {
        target.addEventListener(evt, (e) => {
          if (e?.data?.type === 'pose' || e?.relatedTarget) window.leakedPoses++;
        }, true);
      }
    }
    const btn = document.getElementById('enter');
    btn.onclick = async () => {
      const p1 = navigator.xr.requestSession('immersive-ar');
      const p2 = navigator.xr.requestSession('immersive-ar').then(() => 'unexpected', (err) => err.name);
      window.concurrentSecond = await p2;
      const session = (window.xrSession = await p1);
      const canvas = document.querySelector('canvas');
      const gl = canvas.getContext('webgl2');
      session.updateRenderState({ baseLayer: new XRWebGLLayer(session, gl) });
      const space = await session.requestReferenceSpace('local');
      let widthWrites = 0;
      const origDesc = Object.getOwnPropertyDescriptor(HTMLCanvasElement.prototype, 'width');
      Object.defineProperty(canvas, 'width', {
        get() { return origDesc.get.call(this); },
        set(v) { widthWrites++; return origDesc.set.call(this, v); },
        configurable: true,
      });
      window.getCanvasWidthWrites = () => widthWrites;
      window.resetCanvasWidthWrites = () => { widthWrites = 0; };
      session.requestAnimationFrame(function loop(time, frame) {
        session.requestAnimationFrame(loop);
        const vp = frame.getViewerPose(space);
        if (vp) {
          const o = vp.transform.orientation;
          window.livePose = {
            q: [o.x, o.y, o.z, o.w],
            time,
            predicted: frame.predictedDisplayTime,
          };
        }
      });
    };
  });

  // 1. Constant yaw velocity (2 rad/s) + 12 ms simulated USB burst delay (`t = s - 12`):
  //    predicted orientation must extrapolate forward significantly past q=[0,0,0,1].
  setScenario({ minEpoch: 5, q: [0, 0, 0, 1], w: [0, 2.0, 0], a: [0, 0, 0], usbDelayMs: 12, hz: 120 });
  await motion.click('#enter', { timeout: 3000 });
  await until(() => motion.evaluate(() => window.livePose?.q[1] > 0.03), 'nonzero gyro + USB delay extrapolates forward');
  assert.equal(await motion.evaluate(() => window.concurrentSecond), 'InvalidStateError', 'concurrent immersive requestSession is rejected');
  const unbrakedY = await motion.evaluate(() => window.livePose.q[1]);
  const timing = await motion.evaluate(() => ({ time: window.livePose.time, predicted: window.livePose.predicted }));
  assert.ok(timing.predicted > timing.time, 'predictedDisplayTime leads VSync frame timestamp');

  // 2. Strong deceleration (`a = -120 rad/s^2` against `w = +2 rad/s`):
  //    brake must reduce forward angle compared to unbraked AND never reverse (< 0).
  setScenario({ minEpoch: 5, q: [0, 0, 0, 1], w: [0, 2.0, 0], a: [0, -120.0, 0], usbDelayMs: 12, hz: 120 });
  await until(() => motion.evaluate((prev) => window.livePose.q[1] > 0.005 && window.livePose.q[1] < prev * 0.75, unbrakedY), 'deceleration brake engages on live stream');
  const brakedY = await motion.evaluate(() => window.livePose.q[1]);
  assert.ok(brakedY > 0 && brakedY < unbrakedY, `deceleration brake prevents overshoot and reversal (${brakedY} vs ${unbrakedY})`);

  // 3. Depth-only updateRenderState must not re-assign canvas.width (no buffer wipe),
  //    and a 350 ms main-thread freeze (e.g. shader compilation) must not corrupt clockOffset.
  await motion.evaluate(() => {
    window.resetCanvasWidthWrites();
    window.xrSession.updateRenderState({ depthNear: 0.25, depthFar: 250 });
    const freezeUntil = performance.now() + 350;
    while (performance.now() < freezeUntil) { /* simulate shader compile */ }
  });
  await new Promise((r) => setTimeout(r, 60));
  assert.equal(await motion.evaluate(() => window.getCanvasWidthWrites()), 0, 'depth-only updateRenderState does not reset canvas width');
  assert.ok(await motion.evaluate(() => window.livePose.q[1] > 0.005), 'prediction recovers cleanly after 350 ms main-thread stall');

  // 4. Recenter while stale epoch-6 packets are still arriving: instant local recenter
  //    must zero out the 30-deg offset without popping back on in-flight epoch-6 poses.
  setScenario({
    forceEpoch: 6,
    q: [0, Math.sin(Math.PI / 12), 0, Math.cos(Math.PI / 12)],
    w: [0, 0, 0],
    a: [0, 0, 0],
    holdStaleEpochOnRecenter: true,
  });
  await until(() => motion.evaluate(() => Math.abs(window.livePose.q[1] - Math.sin(Math.PI / 12)) < 0.015), '30-deg pose active');
  await motion.keyboard.press('KeyR');
  await until(() => motion.evaluate(() => Math.abs(window.livePose.q[1]) < 0.015), 'instant local recenter zeroes stale-epoch poses');
  // Now host advances to epoch 7 with recentered identity pose: stays seamlessly at 0.
  setScenario({ minEpoch: 7, q: [0, 0, 0, 1], w: [0, 0, 0], a: [0, 0, 0] });
  await new Promise((r) => setTimeout(r, 50));
  assert.ok(await motion.evaluate(() => Math.abs(window.livePose.q[1]) < 0.015), 'new recenter epoch lands without pop');

  // 5. Tracking loss (`lost`) holds the last head orientation even when moving mouse.
  setScenario({ minEpoch: 7, q: [0, Math.sin(Math.PI / 10), 0, Math.cos(Math.PI / 10)], w: [0, 0, 0], a: [0, 0, 0] });
  await until(() => motion.evaluate(() => Math.abs(window.livePose.q[1] - Math.sin(Math.PI / 10)) < 0.015), 'turned before loss');
  setScenario({ lost: true });
  await new Promise((r) => setTimeout(r, 60));
  await motion.mouse.move(100, 100);
  await motion.mouse.move(260, 180);
  await new Promise((r) => setTimeout(r, 50));
  assert.ok(
    await motion.evaluate(() => Math.abs(window.livePose.q[1] - Math.sin(Math.PI / 10)) < 0.015),
    'tracking loss holds last head orientation instead of snapping to mouse origin'
  );

  // 6. Zero poses leaked to page event listeners on window/document.
  assert.equal(await motion.evaluate(() => window.leakedPoses), 0, 'poses are invisible to page listeners');

  await motion.keyboard.press('Escape');
  await motion.close();
  setScenario(null);
  console.log('PASS');
} finally {
  if (problems.length) console.log('page messages:', problems);
  await context.close();
  server.close();
  rmSync(profile, { recursive: true, force: true });
}
