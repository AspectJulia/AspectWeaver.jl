import { test, beforeEach, mock } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { createRequire } from 'node:module';
import { MERMAID, loadMermaid, validateMermaidFile } from './mermaid.mjs';
import { render } from './render.mjs';

let inputs;
function testInputs() {
  const nodeModules = process.env.PDF_TEST_NODE_MODULES;
  const chromiumPath = process.env.PDF_TEST_CHROMIUM;
  const mermaidPath = process.env.PDF_TEST_MERMAID;
  if (!nodeModules) throw new Error('Missing input PDF_TEST_NODE_MODULES');
  if (!chromiumPath) throw new Error('Missing input PDF_TEST_CHROMIUM');
  if (!mermaidPath) throw new Error('Missing input PDF_TEST_MERMAID');
  if (!fs.statSync(nodeModules, { throwIfNoEntry: false })?.isDirectory()) {
    throw new Error(`PDF_TEST_NODE_MODULES must name a directory: ${nodeModules}`);
  }
  if (!fs.statSync(chromiumPath, { throwIfNoEntry: false })?.isFile()) {
    throw new Error(`PDF_TEST_CHROMIUM must name a file: ${chromiumPath}`);
  }
  if (!fs.statSync(mermaidPath, { throwIfNoEntry: false })?.isFile()) {
    throw new Error(`PDF_TEST_MERMAID must name a file: ${mermaidPath}`);
  }
  let bytes;
  try {
    bytes = fs.readFileSync(mermaidPath);
  } catch (error) {
    throw new Error(`Cannot read PDF_TEST_MERMAID input ${mermaidPath}`, { cause: error });
  }
  return { modules: nodeModules, chromium: chromiumPath, pinned: mermaidPath, bytes };
}
beforeEach(() => { inputs = testInputs(); });
function fixture(diagram = true) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'pdf-mermaid-'));
  const input = path.join(dir, 'input.json');
  const output = path.join(dir, 'document.md');
  fs.writeFileSync(input, JSON.stringify({ title: 'Fixture', lang: 'en', sources: [
    { path: 'docs/src/en/index.md', html: '<article id="documenter-page"><h1>Fixture</h1>'
      + (diagram ? '<div class="mermaid">graph TD; A--&gt;B</div>' : '<p>No diagram</p>') + '</article>' },
  ] }));
  return { dir, input, output, args: [input, inputs.modules, inputs.chromium, output] };
}
async function localFailure(file, pattern, diagram = false) {
  const f = fixture(diagram);
  let fetches = 0;
  const fetchMock = mock.method(globalThis, 'fetch', () => { fetches++; throw new Error('No fetch'); });
  try {
    await assert.rejects(render([...f.args, '--mermaid-js', file]), pattern);
    assert.equal(fetches, 0);
    assert.equal(fs.existsSync(f.output), false);
    assert.equal(fs.existsSync(path.join(f.dir, 'dom-checks.json')), false);
  } finally { fetchMock.mock.restore(); fs.rmSync(f.dir, { recursive: true }); }
}

test('local matching raw bytes satisfy the existing pin', () => {
  assert.deepEqual(validateMermaidFile(inputs.pinned), inputs.bytes);
});
test('missing local input fails before browser even without diagrams', async () => {
  await localFailure(path.join(os.tmpdir(), 'missing-mermaid-E06.js'), /ENOENT/);
});
test('directory local input fails before browser even without diagrams', async () => {
  await localFailure(os.tmpdir(), /regular file/);
});
test('mismatched local bytes never fall back', async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'pdf-bad-pin-'));
  const file = path.join(dir, 'bad.js'); fs.writeFileSync(file, 'invalid');
  try { await localFailure(file, /SHA-256 mismatch/, true); }
  finally { fs.rmSync(dir, { recursive: true }); }
});
test('unreadable local input never falls back', async () => {
  const read = fs.readFileSync;
  const readMock = mock.method(fs, 'readFileSync', (file, ...args) => {
    if (file === inputs.pinned) throw new Error('EACCES fixture');
    return read(file, ...args);
  });
  try { await localFailure(inputs.pinned, /EACCES fixture/); }
  finally { readMock.mock.restore(); }
});
test('controlled CDN checks the URL and pinned bytes', async () => {
  const fetchMock = mock.method(globalThis, 'fetch', async url => {
    assert.equal(url, MERMAID.url);
    return { ok: true, arrayBuffer: async () => inputs.bytes };
  });
  try { assert.deepEqual(await loadMermaid(), inputs.bytes); assert.equal(fetchMock.mock.callCount(), 1); }
  finally { fetchMock.mock.restore(); }
});
test('controlled CDN mismatched bytes fail', async () => {
  const fetchMock = mock.method(globalThis, 'fetch', async () => ({ ok: true, arrayBuffer: async () => Buffer.from('bad') }));
  try { await assert.rejects(loadMermaid(), /SHA-256 mismatch/); }
  finally { fetchMock.mock.restore(); }
});
test('controlled CDN failure is explicit', async () => {
  const fetchMock = mock.method(globalThis, 'fetch', async () => ({ ok: false, status: 503 }));
  try { await assert.rejects(loadMermaid(), /download failed: 503/); }
  finally { fetchMock.mock.restore(); }
});
for (const local of [true, false]) {
  test(local ? 'real Chromium local Mermaid produces SVG with zero network requests' : 'real Chromium omitted input uses controlled pinned CDN', async () => {
    const f = fixture();
    let fetches = 0;
    const fetchMock = mock.method(globalThis, 'fetch', async url => {
      fetches++;
      if (local) throw new Error('Local input must never fetch');
      assert.equal(url, MERMAID.url);
      return { ok: true, arrayBuffer: async () => inputs.bytes };
    });
    let result;
    const logMock = mock.method(console, 'log', text => { result = JSON.parse(text); });
    try {
      await render(local ? [...f.args, '--mermaid-js', inputs.pinned] : f.args);
      const markdown = fs.readFileSync(f.output, 'utf8');
      const svg = /data:image\/svg\+xml;base64,([^"\s]+)/.exec(markdown);
      assert.ok(svg, 'rendered image is present');
      const decoded = Buffer.from(svg[1], 'base64').toString('utf8');
      assert.match(decoded, /<svg/); assert.match(decoded, /A/); assert.match(decoded, /B/);
      assert.equal(result.mermaid.diagrams, 1);
      assert.equal(result.network_requests, 0);
      assert.equal(fetches, local ? 0 : 1);
      assert.ok(fs.existsSync(path.join(f.dir, 'document.html')));
    } finally {
      fetchMock.mock.restore(); logMock.mock.restore(); fs.rmSync(f.dir, { recursive: true });
    }
  });
}
test('browser closes on a post-launch preparation failure', async () => {
  const f = fixture(false);
  const data = JSON.parse(fs.readFileSync(f.input));
  data.sources[0].html = '<article id="documenter-page"><h1>Fixture</h1><a href="missing.md">Missing</a></article>';
  fs.writeFileSync(f.input, JSON.stringify(data));
  const require = createRequire(path.join(inputs.modules, 'package.json'));
  const { chromium: engine } = require('playwright');
  const launch = engine.launch.bind(engine);
  let closes = 0;
  let closeMock;
  const launchMock = mock.method(engine, 'launch', async options => {
    const browser = await launch(options);
    const close = browser.close.bind(browser);
    closeMock = mock.method(browser, 'close', async () => { closes++; return close(); });
    return browser;
  });
  try {
    await assert.rejects(render(f.args), /Unresolved internal link/);
    assert.equal(closes, 1, 'finally closes the launched browser exactly once');
  } finally {
    launchMock.mock.restore(); closeMock?.mock.restore(); fs.rmSync(f.dir, { recursive: true });
  }
});
