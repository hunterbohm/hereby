import assert from 'node:assert/strict';
import test from 'node:test';
import { tileScript } from '../container/tile.mjs';

test('tileScript draws full tile on init and updates, and uses 1px keepalive ticks when idle', () => {
  const fills = [];
  let measureCalls = 0;
  let intervalCb = null;
  let intervalMs = 0;
  const g = {
    fillStyle: '', strokeStyle: '', lineWidth: 1, font: '', textBaseline: '', textAlign: '',
    fillRect(x, y, w, h) { fills.push([x, y, w, h]); },
    measureText(text) { measureCalls += 1; return { width: text.length * 10 }; },
    beginPath() {}, arc() {}, stroke() {}, fill() {}, fillText() {}, roundRect() {},
  };
  const origLocation = Object.getOwnPropertyDescriptor(globalThis, 'location');
  const origDocument = Object.getOwnPropertyDescriptor(globalThis, 'document');
  const origWindow = Object.getOwnPropertyDescriptor(globalThis, 'window');
  const origNavigator = Object.getOwnPropertyDescriptor(globalThis, 'navigator');
  const origSetInterval = globalThis.setInterval;
  try {
    Object.defineProperty(globalThis, 'location', { value: { origin: 'https://meet.google.com' }, configurable: true });
    Object.defineProperty(globalThis, 'document', {
      value: {
        createElement: () => ({ width: 0, height: 0, getContext: () => g, captureStream: () => ({ getVideoTracks: () => [{ clone: () => ({}) }] }) }),
        fonts: { add() {} },
      },
      configurable: true,
    });
    Object.defineProperty(globalThis, 'window', { value: {}, configurable: true });
    Object.defineProperty(globalThis, 'navigator', {
      value: { mediaDevices: { getUserMedia: async () => ({ getAudioTracks: () => [] }), enumerateDevices: async () => [] } },
      configurable: true,
    });
    globalThis.setInterval = (cb, ms) => { intervalCb = cb; intervalMs = ms; return 1; };

    tileScript({ fonts: [] });
    assert.deepEqual(fills[0], [0, 0, 960, 960]);
    assert.ok(measureCalls > 0);
    assert.equal(intervalMs, 500);

    fills.length = 0;
    measureCalls = 0;
    intervalCb();
    intervalCb();
    assert.deepEqual(fills, [[0, 0, 1, 1], [0, 0, 1, 1]]);
    assert.equal(measureCalls, 0);

    fills.length = 0;
    globalThis.window.hermesTile({ tone: 'listening', title: 'Listening', lead: 'Say', say: 'Hey Hermes', caption: '', board: true });
    assert.deepEqual(fills[0], [0, 0, 960, 960]);
    assert.ok(measureCalls > 0);
  } finally {
    globalThis.setInterval = origSetInterval;
    const restore = (name, desc) => (desc ? Object.defineProperty(globalThis, name, desc) : delete globalThis[name]);
    restore('location', origLocation);
    restore('document', origDocument);
    restore('window', origWindow);
    restore('navigator', origNavigator);
  }
});
