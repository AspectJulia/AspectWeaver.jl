// Run with `node --test docs/pdf/links.test.mjs`; no browser is needed.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import test from 'node:test';
import vm from 'node:vm';
import { bytesToBase64, registerHeading, resolveLink } from './links.mjs';

const SOURCE = 'docs/src/en/index.md';
const CALLS = 'docs/src/en/calls.md';
const articles = new Map([[SOURCE, 'chapter-1'], [CALLS, 'chapter-2']]);

// Mirrors render.mjs: Documenter's ids are registered first, then the headings.
function register(source, articleId, headings, ids = new Map()) {
  const counts = new Map();
  const result = headings.map(([text, id]) =>
    registerHeading(ids, { source, articleId, counts, text, id: id && `${articleId}-${id}` }));
  return { ids, result };
}

test('repeated headings keep their own Documenter anchors', () => {
  const ids = new Map([[`${SOURCE}#repeat`, 'chapter-1-repeat'], [`${SOURCE}#repeat-1`, 'chapter-1-repeat-1']]);
  const { result } = register(SOURCE, 'chapter-1', [['Repeat', 'repeat'], ['Repeat', 'repeat-1']], ids);
  assert.deepEqual(result, ['chapter-1-repeat', 'chapter-1-repeat-1']);
  assert.equal(resolveLink('index.html#repeat', CALLS, articles, ids).id, 'chapter-1-repeat');
  assert.equal(resolveLink('#repeat', SOURCE, articles, ids).id, 'chapter-1-repeat');
  assert.equal(resolveLink('#repeat-1', SOURCE, articles, ids).id, 'chapter-1-repeat-1');
});

test('headings without Documenter ids get numbered fallback anchors', () => {
  const { ids, result } = register(SOURCE, 'chapter-1', [['Repeat'], ['Repeat'], ['Other Part']]);
  assert.deepEqual(result, ['chapter-1-repeat', 'chapter-1-repeat-1', 'chapter-1-other-part']);
  assert.equal(resolveLink('#repeat', SOURCE, articles, ids).id, 'chapter-1-repeat');
  assert.equal(resolveLink('#repeat-1', SOURCE, articles, ids).id, 'chapter-1-repeat-1');
});

test('only one repeated heading has a Documenter id', () => {
  const ids = new Map([[`${SOURCE}#repeat`, 'chapter-1-repeat']]);
  const { result } = register(SOURCE, 'chapter-1', [['Repeat', 'repeat'], ['Repeat']], ids);
  assert.deepEqual(result, ['chapter-1-repeat', 'chapter-1-repeat-1']);
  assert.equal(resolveLink('#repeat', SOURCE, articles, ids).id, 'chapter-1-repeat');
  assert.equal(resolveLink('#repeat-1', SOURCE, articles, ids).id, 'chapter-1-repeat-1');
});

test('a heading without a Documenter id never takes one that Documenter assigned', () => {
  for (const [order, expected] of [
    [[['Repeat'], ['Repeat', 'repeat']], ['chapter-1-repeat-1', 'chapter-1-repeat']],
    [[['Repeat', 'repeat'], ['Repeat']], ['chapter-1-repeat', 'chapter-1-repeat-1']],
    [[['Repeat'], ['Repeat'], ['Repeat', 'repeat']],
      ['chapter-1-repeat-1', 'chapter-1-repeat-2', 'chapter-1-repeat']]]) {
    const ids = new Map([[`${SOURCE}#repeat`, 'chapter-1-repeat']]);
    const { result } = register(SOURCE, 'chapter-1', order, ids);
    assert.deepEqual(result, expected);
    assert.equal(new Set(result).size, result.length);
    assert.equal(resolveLink('#repeat', SOURCE, articles, ids).id, 'chapter-1-repeat');
  }
});

test('reserved Documenter anchors on other elements and later numbers are skipped too', () => {
  const ids = new Map([[`${SOURCE}#repeat`, 'chapter-1-repeat'], [`${SOURCE}#repeat-1`, 'chapter-1-repeat-1']]);
  const { result } = register(SOURCE, 'chapter-1', [['Repeat'], ['Repeat', 'repeat'], ['Repeat']], ids);
  assert.deepEqual(result, ['chapter-1-repeat-2', 'chapter-1-repeat', 'chapter-1-repeat-4']);
});

test('each article numbers its own headings', () => {
  const ids = new Map([[`${SOURCE}#repeat`, 'chapter-1-repeat'], [`${CALLS}#repeat`, 'chapter-2-repeat']]);
  const first = register(SOURCE, 'chapter-1', [['Repeat'], ['Repeat', 'repeat']], ids).result;
  const second = register(CALLS, 'chapter-2', [['Repeat', 'repeat'], ['Repeat']], ids).result;
  assert.deepEqual(first, ['chapter-1-repeat-1', 'chapter-1-repeat']);
  assert.deepEqual(second, ['chapter-2-repeat', 'chapter-2-repeat-1']);
  assert.equal(new Set([...first, ...second]).size, 4);
});

test('an unrelated slug collision keeps the existing mapping', () => {
  const ids = new Map([[`${SOURCE}#a-b`, 'chapter-1-a-b']]);
  register(SOURCE, 'chapter-1', [['A  B']], ids);
  assert.equal(ids.get(`${SOURCE}#a-b`), 'chapter-1-a-b');
});

test('external links never reach the internal tables', () => {
  const ids = new Map([[`${CALLS}#inputs`, 'chapter-2-inputs']]);
  for (const href of ['https://external.example/docs/src/en/calls.html#inputs',
    '//external.example/docs/src/en/calls.html#inputs', '//external.example/no-such.html',
    '\\\\external.example\\calls.html','tel:+81312345678', 'mailto:a@example.org',
    'HTTP://example.org/', 'file:///tmp/a.md',
    '/\t/external.example/docs/src/en/calls.html#inputs', '/\\external.example/calls.html',
    '/\n/external.example/calls.html', '\t//external.example/calls.html', '/\\\\external.example/x',
    'ht\ttps://external.example/calls.html', 'mail\nto:a@example.org',
    '/\t/source.invalid/docs/src/en/calls.html#inputs', '/\t/other-source.invalid/docs/src/en/calls.html#inputs',
    '/\\source.invalid/docs/src/en/calls.html#inputs', 'https://source.invalid/docs/src/en/calls.html#inputs',
    'ht\ttps://source.invalid/docs/src/en/calls.html#inputs']) {
    assert.equal(resolveLink(href, SOURCE, articles, ids).kind, 'external', href);
  }
});

test('internal links resolve and unknown ones stay unresolved', () => {
  const ids = new Map([[`${CALLS}#inputs`, 'chapter-2-inputs']]);
  assert.deepEqual(resolveLink('calls.html#inputs', SOURCE, articles, ids), { kind: 'internal', id: 'chapter-2-inputs' });
  assert.deepEqual(resolveLink('calls.html', SOURCE, articles, ids), { kind: 'internal', id: 'chapter-2' });
  assert.equal(resolveLink('calls.html#missing', SOURCE, articles, ids).kind, 'unresolved');
  assert.equal(resolveLink('missing.html', SOURCE, articles, ids).kind, 'unresolved');
  for (const href of ['javascript:alert(1)', 'java\tscript:alert(1)', 'JavaScript:alert(1)',
    'data:text/html,x', 'ftp://example.org/x']) {
    assert.equal(resolveLink(href, SOURCE, articles, ids).kind, 'unresolved', href);
  }
  assert.deepEqual(resolveLink('/\t/docs/src/en/calls.html#inputs', SOURCE, articles, ids), { kind: 'external' });
  assert.deepEqual(resolveLink('/docs/src/en/calls.html#inputs', SOURCE, articles, ids),
    { kind: 'internal', id: 'chapter-2-inputs' });
});

test('the injected page script exposes the same functions', () => {
  const links = fs.readFileSync(new URL('./links.mjs', import.meta.url), 'utf8').replace(/^export /gm, '');
  const injected = vm.runInNewContext(`(() => {\n${links}\nreturn { registerHeading, resolveLink, bytesToBase64 };\n})()`, { URL });
  assert.equal(injected.resolveLink('//example.org/x.html', SOURCE, articles, new Map()).kind, 'external');
  assert.equal(typeof injected.registerHeading, 'function');
});

test('bytesToBase64 matches the per-byte expression and round-trips', () => {
  const unit = 'abc XYZ <svg/> 日本語のテキスト 😀🎉 ';
  const lengths = [0, 1, 2, 3, 8191, 8192, 8193, 16384, 16385, 1024 * 1024 + 5];
  for (const length of lengths) {
    const bytes = new TextEncoder().encode(unit.repeat(Math.ceil(length / 10) + 1)).subarray(0, length);
    assert.equal(bytes.length, length);
    const old = btoa(Array.from(bytes, b => String.fromCharCode(b)).join(''));
    const actual = bytesToBase64(bytes);
    assert.equal(actual, old, `length ${length}`);
    assert.deepEqual(Uint8Array.from(atob(actual), c => c.charCodeAt(0)), bytes, `round trip ${length}`);
  }
});

test('bytesToBase64 round-trips text with supplementary-plane characters', () => {
  const text = 'ASCII 日本語 😀'.repeat(5000);
  const encoded = bytesToBase64(new TextEncoder().encode(text));
  const decoded = new TextDecoder().decode(Uint8Array.from(atob(encoded), c => c.charCodeAt(0)));
  assert.equal(decoded, text);
});
