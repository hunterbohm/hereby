// The driver run as its own process with a stand-in for Chrome: a call that cannot start must end and say so, and one
// that was ended must stay out of the call. Run: node --test bot/container/
import test from 'node:test';
import assert from 'node:assert/strict';
import { once } from 'node:events';
import { spawn } from 'node:child_process';
import { createInterface } from 'node:readline';
import { fileURLToPath } from 'node:url';

// Loaded before the driver: `launch` in place of Chrome's, and any free port in place of the container's 8080.
const setup = (launch) => `data:text/javascript,${encodeURIComponent(`
import http from 'node:http';
import { register } from 'node:module';
const chrome = ${JSON.stringify(`export const chromium = { launch: ${launch} };`)};
register('data:text/javascript,' + encodeURIComponent(\`export const resolve = (name, context, next) => name === 'playwright-core'
  ? { shortCircuit: true, url: \${JSON.stringify('data:text/javascript,' + encodeURIComponent(chrome))} } : next(name, context);\`));
const { listen } = http.Server.prototype;
http.Server.prototype.listen = function () { return listen.call(this, 0, '127.0.0.1', () => console.log('port', this.address().port)); };
`)}`;

async function driver(t, launch) {
  const child = spawn(process.execPath, ['--import', setup(launch), fileURLToPath(new URL('driver.mjs', import.meta.url))],
    { stdio: ['ignore', 'pipe', 'inherit'] });
  t.after(async () => {
    if (child.exitCode !== null || child.signalCode !== null) return;
    child.kill('SIGKILL');
    await once(child, 'exit');
  });
  const lines = createInterface({ input: child.stdout });
  const line = (wanted) => new Promise((done, fail) => {
    const seen = (text) => { if (wanted.test(text)) { lines.off('line', seen); done(text); } };
    lines.on('line', seen);
    child.once('exit', () => fail(new Error(`the driver stopped before ${wanted}`)));
  });
  const port = (await line(/^port /)).split(' ')[1];
  const ask = (path, body) => fetch(`http://127.0.0.1:${port}${path}`,
    { method: body ? 'POST' : 'GET', body: body && JSON.stringify(body), signal: AbortSignal.timeout(5000) });
  return { line, ask, status: async () => (await ask('/status')).json() };
}

const call = { meeting_url: 'https://meet.google.com/abc-defg-hij', bot_name: 'Notetaker' };

test('a Meet call whose Chrome never starts ends as failed and says why', { timeout: 10000 }, async (t) => {
  const { ask, line, status } = await driver(t, 'async () => { throw new Error("no usable sandbox"); }');
  const ended = line(/^(state failed|unhandled)/);
  assert.equal((await ask('/start', call)).status, 200);
  await ended;
  const { state, error } = await status();
  assert.deepEqual({ state, error }, { state: 'failed', error: 'join: no usable sandbox' });
  assert.equal((await ask('/leave', {})).status, 200, 'and leaving it is no error');
});

test('a call ended while Chrome is still opening stays ended: Chrome closes and never goes to the meeting', { timeout: 10000 }, async (t) => {
  const { ask, line, status } = await driver(t, `() => new Promise((opened) => setTimeout(() => opened({
    close: async () => console.log('chrome closed'), newContext: async () => console.log('chrome used') }), 1000))`);
  const next = line(/^chrome/);
  await ask('/start', call);
  assert.equal((await ask('/leave', {})).status, 200);
  assert.equal((await status()).state, 'ended');
  assert.equal(await next, 'chrome closed');
});
