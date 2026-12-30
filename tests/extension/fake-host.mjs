// Stands in for `xreal` as the native messaging host. Never opens a socket.
import { appendFileSync } from 'node:fs';
const log = process.env.FAKE_HOST_LOG ?? process.argv[2];
const send = (message) => {
  const body = Buffer.from(JSON.stringify(message)), size = Buffer.alloc(4);
  size.writeUInt32LE(body.length);
  process.stdout.write(Buffer.concat([size, body]));
};
const YAW = Math.PI / 6; // Head turned 30 degrees left.
setInterval(() => send({ type: 'pose', t: performance.now(), q: [0, Math.sin(YAW / 2), 0, Math.cos(YAW / 2)], w: [0, 0, 0] }), 8);
let buffer = Buffer.alloc(0);
process.stdin.on('data', (chunk) => {
  buffer = Buffer.concat([buffer, chunk]);
  while (buffer.length >= 4 && buffer.length >= 4 + buffer.readUInt32LE(0)) {
    const end = 4 + buffer.readUInt32LE(0), { type } = JSON.parse(buffer.subarray(4, end));
    buffer = buffer.subarray(end);
    appendFileSync(log, type + '\n');
    if (type === 'enter') send({ type: 'entered', ok: true, name: 'Fake' });
    if (type === 'exit') send({ type: 'exited' });
  }
});
process.stdin.on('end', () => { appendFileSync(log, 'eof\n'); process.exit(); });
