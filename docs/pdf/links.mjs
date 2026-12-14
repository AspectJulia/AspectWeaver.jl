// Anchor registration and link classification for render.mjs. render.mjs injects this
// file's source into the page, so it must not use imports or anything but plain functions.
const SOURCE_BASES = ['https://source.invalid/', 'https://other-source.invalid/'];
const EXTERNAL_SCHEMES = ['http:', 'https:', 'mailto:', 'tel:', 'file:'];

export const slug = s => s.toLowerCase().replace(/[^\p{L}\p{N}_ -]/gu, '').replace(/ /g, '-');

// Map `source#anchor` to the prefixed id and return the id the heading ends up with.
// Ids that Documenter assigned are registered first and are never replaced here. A
// heading without one takes the first numbered anchor nobody registered, so a repeated
// heading cannot take over the id of another heading, whatever their order.
export function registerHeading(ids, { source, articleId, counts, text, id }) {
  const key = slug(text);
  let count = counts.get(key) || 0;
  let anchor = key + (count ? '-' + count : '');
  while (!id && ids.has(source + '#' + anchor)) anchor = key + '-' + ++count;
  counts.set(key, count + 1);
  const result = id || `${articleId}-${anchor}`;
  if (!ids.has(source + '#' + anchor)) ids.set(source + '#' + anchor, result);
  return result;
}

// Classify an href found in the article of `source`. `articles` maps each source path to
// its article id and `ids` maps `source#anchor` to a heading or element id.
export function resolveLink(href, source, articles, ids) {
  const text = href.trim();
  // `//host/path` and `\\host\path` leave the document just like an absolute URL.
  if (/^[\\/]{2}/.test(text)) return { kind: 'external' };
  const scheme = /^([a-z][a-z0-9+.-]*:)/i.exec(text);
  if (scheme) return { kind: EXTERNAL_SCHEMES.includes(scheme[1].toLowerCase()) ? 'external' : 'unresolved' };
  try {
    const [url, other] = SOURCE_BASES.map(base => new URL(text, new URL(source, base)));
    // The parser drops tabs and line breaks and reads `\` as `/`, so a host can hide from
    // the checks above. A relative reference moves with its base; one that keeps its origin
    // under both bases names it itself, even when that is the origin of one of the bases.
    if (url.origin === other.origin) {
      return { kind: EXTERNAL_SCHEMES.includes(url.protocol) ? 'external' : 'unresolved' };
    }
    const target = decodeURIComponent(url.pathname.slice(1)).replace(/\.html$/, '.md');
    const article = articles.get(target);
    if (!article) return { kind: 'unresolved' };
    const id = url.hash ? ids.get(target + '#' + decodeURIComponent(url.hash.slice(1))) : article;
    return id ? { kind: 'internal', id } : { kind: 'unresolved' };
  } catch {
    return { kind: 'unresolved' };
  }
}

// Base64 of raw bytes. Spreading a whole large array into fromCharCode overflows the
// argument limit, so the bytes are converted in fixed-size chunks.
export function bytesToBase64(bytes) {
  let binary = '';
  for (let i = 0; i < bytes.length; i += 8192) {
    binary += String.fromCharCode(...bytes.subarray(i, i + 8192));
  }
  return btoa(binary);
}
