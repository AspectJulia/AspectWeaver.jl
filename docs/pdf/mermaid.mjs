import fs from 'node:fs';
import { createHash } from 'node:crypto';

export const MERMAID = {
  url: 'https://cdn.jsdelivr.net/npm/mermaid@11.16.1/dist/mermaid.min.js',
  sha256: '18327bef70d96fb505fe7287d9f6a7362ebf07ff6576ddfaffb1a06f3e1a2954',
};

function verify(script) {
  const sha256 = createHash('sha256').update(script).digest('hex');
  if (sha256 !== MERMAID.sha256) throw new Error('Mermaid SHA-256 mismatch: ' + sha256);
  return script;
}

export function validateMermaidFile(file) {
  if (!fs.statSync(file).isFile()) throw new Error('Mermaid script must be a regular file');
  return verify(fs.readFileSync(file));
}

export async function loadMermaid() {
  const response = await fetch(MERMAID.url);
  if (!response.ok) throw new Error('Mermaid download failed: ' + response.status);
  return verify(Buffer.from(await response.arrayBuffer()));
}
