// Stands in for `xreal` as the native messaging host. Never opens a socket.
// An optional JSON state file (argv[3]) lets tests drive dynamic motion,
// USB-delayed timestamps, epochs, and tracking-loss events.
import { appendFileSync, existsSync, readFileSync } from 'node:fs';

const log = process.env.FAKE_HOST_LOG ?? process.argv[2];
const controlFile = process.argv[3];

const send = (message) => {
  if (!process.stdout.writable) return;
  const body = Buffer.from(JSON.stringify(message));
  const size = Buffer.alloc(4);
  size.writeUInt32LE(body.length);
  try { process.stdout.write(Buffer.concat([size, body])); } catch {}
};
process.stdout.on('error', () => {});

const YAW = Math.PI / 6; // Head turned 30 degrees left.
let seq = 0;
let epoch = 1;

function readScenario() {
  if (!controlFile || !existsSync(controlFile)) return null;
  try {
    const raw = readFileSync(controlFile, 'utf8').trim();
    return raw ? JSON.parse(raw) : null;
  } catch {
    return null;
  }
}

let lostSent = false;
const timer = setInterval(() => {
  const now = performance.now();
  const scenario = readScenario();
  if (!scenario) {
    lostSent = false;
    send({
      type: 'pose',
      t: now,
      q: [0, Math.sin(YAW / 2), 0, Math.cos(YAW / 2)],
      w: [0, 0, 0],
    });
    return;
  }
  if (scenario.lost) {
    if (!lostSent) {
      lostSent = true;
      send({ type: 'lost' });
    }
    return;
  }
  lostSent = false;
  seq += 1;
  if (typeof scenario.minEpoch === 'number' && scenario.minEpoch > epoch) {
    epoch = scenario.minEpoch;
  }
  const activeEpoch = typeof scenario.forceEpoch === 'number' ? scenario.forceEpoch : epoch;
  const delayMs = scenario.usbDelayMs ?? 0;
  send({
    type: 'pose',
    e: activeEpoch,
    seq,
    t: now - delayMs,
    s: now,
    q: scenario.q ?? [0, 0, 0, 1],
    w: scenario.w ?? [0, 0, 0],
    a: scenario.a ?? [0, 0, 0],
  });
}, 4);

let buffer = Buffer.alloc(0);
process.stdin.on('data', (chunk) => {
  buffer = Buffer.concat([buffer, chunk]);
  while (buffer.length >= 4 && buffer.length >= 4 + buffer.readUInt32LE(0)) {
    const end = 4 + buffer.readUInt32LE(0);
    const msg = JSON.parse(buffer.subarray(4, end));
    buffer = buffer.subarray(end);
    appendFileSync(log, msg.type + '\n');
    const scenario = readScenario();
    if (typeof scenario?.minEpoch === 'number' && scenario.minEpoch > epoch) {
      epoch = scenario.minEpoch;
    }
    if (msg.type === 'enter') {
      send({
        type: 'entered',
        id: msg.id,
        ok: true,
        name: scenario?.name ?? 'Fake',
        hz: scenario?.hz ?? 60,
        e: epoch,
      });
    } else if (msg.type === 'recenter') {
      if (scenario && !scenario.holdStaleEpochOnRecenter) {
        epoch += 1;
        send({ type: 'recentered', id: msg.id, e: epoch });
      }
    } else if (msg.type === 'exit') {
      clearInterval(timer);
      send({ type: 'exited', id: msg.id });
    }
  }
});
process.stdin.on('end', () => { appendFileSync(log, 'eof\n'); process.exit(); });
