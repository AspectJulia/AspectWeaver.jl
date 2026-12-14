// Prepare Documenter HTML for pfpdf; existing Playwright is supplied explicitly.
import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';
import { pathToFileURL } from 'node:url';
import { loadMermaid, validateMermaidFile, MERMAID } from './mermaid.mjs';
// Mermaid diagrams are rendered here, where Chromium measures labels with real fonts,
// and embedded as SVG images. The script is pinned by version and SHA-256.
// Mermaid labels are 16px, so a diagram drawn at scale s has 12s pt labels; the body
// text is 9.5pt. A diagram is drawn at 80% unless it would then take more than a
// quarter of the A4 body height (297mm less the technical template's 23mm and 21mm
// margins); then it shrinks to that height, but not below 7.5pt labels. A diagram is
// never split, so this caps the blank space it can leave at the end of a page.
// (Vivliostyle page floats would fill that space, but they can move a diagram above
// its section heading or into the next section.) Only a diagram wider than the text
// (210mm less 16mm margins) shrinks further; the build log lists each scale, so such
// a diagram can be turned from LR to TD.
const DIAGRAM = { scale: 0.8, minScale: 7.5 / 12, share: 0.25,
  height: (297 - 23 - 21) / 25.4 * 96, width: (210 - 2 * 16) / 25.4 * 96 };
export async function render(args) {
const [input, modules, executablePath, output, ...optional] = args;
if (args.length !== 4 && !(args.length === 6 && optional[0] === '--mermaid-js')) {
  throw new Error('Expected four positional arguments followed by optional --mermaid-js PATH');
}
const localScript = optional.length ? validateMermaidFile(optional[1]) : null;
let networkRequests = 0;
const require = createRequire(path.join(modules, 'package.json'));
const { chromium } = require('playwright');
const data = JSON.parse(fs.readFileSync(input, 'utf8'));
const browser = await chromium.launch({ executablePath, headless: true });
const chapters = [];
let html;
try {
  for (const [i, source] of data.sources.entries()) {
    const extract = await browser.newPage();
    try {
      await extract.route('**/*', route => { networkRequests++; return route.abort(); });
      await extract.setContent(source.html);
      const body = await extract.locator('article#documenter-page').innerHTML();
      chapters.push({ ...source, html: body, id: `chapter-${i + 1}` });
    } finally {
      await extract.close();
    }
  }
  html = `<!doctype html><html lang="${data.lang}"><head><meta charset="utf-8"></head><body>${chapters.map(s => `<article id="${s.id}" data-source="${s.path}">${s.html}</article>`).join('')}</body></html>`;
  const page = await browser.newPage();
  await page.route('**/*', route => { networkRequests++; return route.abort(); });
  await page.setContent(html, { waitUntil: 'load' });
  // The page cannot import modules, so the shared link logic is injected as a script.
  const links = fs.readFileSync(new URL('./links.mjs', import.meta.url), 'utf8').replace(/^export /gm, '');
  await page.addScriptTag({ content: `window.pdfLinks = (() => {
${links}
return { registerHeading, resolveLink, bytesToBase64 };
})();` });
  const diagnostics = await page.evaluate(() => {
    const articles = [...document.querySelectorAll('article[data-source]')];
    for (const detail of document.querySelectorAll('details')) detail.open = true;
    // Page scripts (the HTML site's Mermaid loader) do not belong in the PDF.
    for (const script of document.querySelectorAll('article script')) script.remove();
    for (const anchor of document.querySelectorAll('.docs-heading-anchor')) anchor.replaceWith(...anchor.childNodes);
    for (const decoration of document.querySelectorAll('.docs-heading-anchor-permalink,.docs-icon')) decoration.remove();
    // Documenter emits header cells in an ordinary first row. Give Chromium
    // the semantic header group required to repeat them on continuation pages.
    for (const table of document.querySelectorAll('table')) {
      if (!table.tHead && table.rows[0] && [...table.rows[0].cells].every(c => c.tagName === 'TH')) {
        table.createTHead().append(table.rows[0]);
      }
    }
    const { registerHeading, resolveLink } = window.pdfLinks;
    const ids = new Map();
    const articleIds = new Map(articles.map(a => [a.dataset.source, a.id]));
    for (const article of articles) {
      for (const element of article.querySelectorAll('[id]')) {
        const old = element.id;
        element.id = article.id + '-' + old;
        ids.set(article.dataset.source + '#' + old, element.id);
      }
    }
    for (const article of articles) {
      const counts = new Map();
      for (const h of article.querySelectorAll('h1,h2,h3,h4,h5,h6')) {
        h.id = registerHeading(ids, { source: article.dataset.source, articleId: article.id,
          counts, text: h.textContent, id: h.id });
      }
    }
    const unresolved = [];
    for (const a of document.querySelectorAll('article a[href]')) {
      const href = a.getAttribute('href');
      const link = resolveLink(href, a.closest('article[data-source]').dataset.source, articleIds, ids);
      if (link.kind === 'internal') a.setAttribute('href', '#' + link.id);
      else if (link.kind === 'unresolved') unresolved.push(href);
    }
    return { unresolved, sources: articles.map(a => ({ path: a.dataset.source,
      text: a.innerText, code: [...a.querySelectorAll('pre code')].map(c => c.textContent) })) };
  });
  fs.writeFileSync(path.join(path.dirname(input), 'dom-checks.json'), JSON.stringify(diagnostics, null, 2) + '\n');
  if (diagnostics.unresolved.length) throw new Error('Unresolved internal link; see dom-checks.json');
  let mermaid = null;
  if (await page.locator('div.mermaid').count()) {
    const script = localScript ?? await loadMermaid();
    await page.addScriptTag({ content: script.toString('utf8') });
    const diagrams = await page.evaluate(async DIAGRAM => {
      // Each diagram becomes an SVG image, so the PDF stylesheet cannot restyle its
      // labels, and the labels are drawn with the system fonts they were measured with.
      window.mermaid.initialize({ startOnLoad: false, securityLevel: 'strict', theme: 'neutral',
        fontFamily: '"Noto Sans JP", "Noto Sans", sans-serif',
        flowchart: { htmlLabels: false, wrappingWidth: 1000 },
        // A PDF reader sees the participants at the top; drop the repeated row.
        sequence: { mirrorActors: false } });
      const blocks = [...document.querySelectorAll('div.mermaid')];
      const scales = [];
      for (const [i, block] of blocks.entries()) {
        const { svg } = await window.mermaid.render(`pdf-mermaid-${i + 1}`, block.textContent);
        const holder = document.createElement('div');
        holder.innerHTML = svg;
        const root = holder.querySelector('svg');
        const [, , width, height] = root.getAttribute('viewBox').split(/\s+/).map(Number);
        const scale = Math.min(DIAGRAM.width / width, Math.max(DIAGRAM.minScale,
          Math.min(DIAGRAM.scale, DIAGRAM.share * DIAGRAM.height / height)));
        scales.push(Math.round(scale * 1000) / 1000);
        root.setAttribute('width', String(Math.ceil(width * scale)));
        root.setAttribute('height', String(Math.ceil(height * scale)));
        root.removeAttribute('style');
        const bytes = new TextEncoder().encode(new XMLSerializer().serializeToString(root));
        const image = document.createElement('img');
        image.src = 'data:image/svg+xml;base64,' + window.pdfLinks.bytesToBase64(bytes);
        image.alt = 'diagram';
        image.setAttribute('style', 'max-width: 100%; height: auto;');
        const figure = document.createElement('div');
        figure.className = 'pdf-mermaid';
        figure.setAttribute('style', 'break-inside: avoid; margin: 1em 0; text-align: center;');
        figure.append(image);
        block.replaceWith(figure);
      }
      return { count: blocks.length, scales };
    }, DIAGRAM);
    mermaid = { ...MERMAID, source: optional.length ? path.resolve(optional[1]) : MERMAID.url, diagrams: diagrams.count, scales: diagrams.scales };
  }
  // A justified line cannot break inside long inline code, so the template spreads
  // the slack between its letters. Mark break points after , ; ( = and :: instead.
  await page.evaluate(() => {
    for (const code of document.querySelectorAll('article code')) {
      if (code.closest('pre, h1, h2, h3, h4, h5, h6') || code.textContent.length < 24) continue;
      const walker = document.createTreeWalker(code, NodeFilter.SHOW_TEXT);
      const texts = [];
      while (walker.nextNode()) texts.push(walker.currentNode);
      for (const text of texts) {
        const pieces = text.data.split(/(?<=::|[,;(]|=(?![=>]))(?=\S)/);
        if (pieces.length > 1) text.replaceWith(...pieces.flatMap((piece, i) =>
          i ? [document.createElement('wbr'), piece] : [piece]));
      }
    }
  });
  fs.writeFileSync(path.join(path.dirname(input), 'document.html'), await page.content());
  // pfpdf builds the table of contents and PDF bookmarks from Markdown headings, so
  // chapter-level headings are emitted as Markdown and everything else stays HTML.
  // Heading ids become spans; the first one also carries the chapter link target.
  const content = await page.locator('body > article').evaluateAll(articles => articles.map(article => {
    const escape = s => s.replace(/[\\`*_[\]#+!|~-]/g, c => '\\' + c);
    const inline = node => [...node.childNodes].map(child => child.nodeType === Node.TEXT_NODE
      ? escape(new Option(child.textContent).innerHTML) : child.outerHTML).join('');
    let first = true;
    return [...article.children].map(element => {
      const level = /^H([1-6])$/.exec(element.tagName);
      if (!level) return element.outerHTML;
      const anchors = (first ? `<span id="${article.id}"></span>` : '') + `<span id="${element.id}"></span>`;
      first = false;
      return '#'.repeat(Number(level[1])) + ' ' + anchors + inline(element).replace(/\s*\n\s*/g, ' ');
    }).join('\n\n');
  }).join('\n\n'));
  // Keep blank code lines inside one raw HTML block in the Markdown parser.
  const markdownHtml = content.replace(/<pre\b[^>]*>[\s\S]*?<\/pre>/g, block =>
    block.replace(/\r/g, '&#13;').replace(/\n/g, '&#10;'));
  // The rest of such a line's slack goes to the surrounding text, never into the code,
  // and English lines are justified between words, not between letters.
  const style = '<style>:not(pre) > code { text-justify: none; } '
    + ':lang(en) :is(p, li, dd) { text-justify: inter-word; }</style>';
  fs.writeFileSync(output, `---\ntitle: ${data.title}\nlang: ${data.lang}\ntoc: true\n---\n\n${style}\n\n` + markdownHtml + '\n');
  console.log(JSON.stringify({ chromium: browser.version(), network_requests: networkRequests, mermaid, ...diagnostics, sources: diagnostics.sources.map(s => ({ path: s.path, code_blocks: s.code.length })) }, null, 2));
} finally { await browser.close(); }
}

if (process.argv[1] && import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href) {
  await render(process.argv.slice(2));
}
