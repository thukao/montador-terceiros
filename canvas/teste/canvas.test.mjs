// O @napi-rs/canvas no Node do iOS, de ponta a ponta, no simulador:
//   node-cli canvas.test.mjs <pasta do pacote npm @napi-rs/canvas> <.../NapiCanvas.framework/NapiCanvas>
// Confere o que as legendas do Montador usam: preenchimento, degradê, texto
// com fonte registrada, contorno, sombra com desfoque, filter blur, espaço
// entre letras, recorte, getImageData e o PNG. Roda no workflow ios.yml.
// SPDX-License-Identifier: MIT
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { createRequire } from 'node:module';
import path from 'node:path';

const [pacote, binario] = process.argv.slice(2);
assert.ok(pacote && binario, 'uso: canvas.test.mjs <pacote @napi-rs/canvas> <NapiCanvas>');
// O carregador do pacote faz require() do caminho em NAPI_RS_NATIVE_LIBRARY_PATH,
// e o require só trata como addon o que termina em .node (um link com esse nome
// não serve: o require segue o link e olha o nome do arquivo de verdade). O
// addon entra já carregado no cache do require, pelo caminho real.
const require = createRequire(import.meta.url);
const addon = fs.realpathSync(binario);
if (!addon.endsWith('.node')) {
  const Module = require('node:module');
  const m = new Module(addon);
  m.filename = addon;
  process.dlopen(m, addon);
  m.loaded = true;
  Module._cache[addon] = m;
}
process.env.NAPI_RS_NATIVE_LIBRARY_PATH = addon;
const { createCanvas, GlobalFonts, loadImage } = require(path.resolve(pacote));

const pixel = (ctx, x, y) => Array.from(ctx.getImageData(x, y, 1, 1).data);
const acesos = (ctx, w, h, limite = 128) => {
  const d = ctx.getImageData(0, 0, w, h).data;
  let n = 0;
  for (let i = 0; i < d.length; i += 4) if (d[i] > limite) n++;
  return n;
};

// Uma fonte TrueType do sistema (no simulador, a do macOS que hospeda).
const FONTES = [
  '/System/Library/Fonts/Supplemental/Arial.ttf',
  '/System/Library/Fonts/Supplemental/Verdana.ttf',
  '/Library/Fonts/Arial Unicode.ttf',
  'C:/Windows/Fonts/arial.ttf',
];
const fonte = FONTES.find((f) => fs.existsSync(f));
// Uma monoespaçada, para ver que a família escolhida é a que desenha.
const mono = ['/System/Library/Fonts/Supplemental/Courier New.ttf', 'C:/Windows/Fonts/cour.ttf'].find((f) => fs.existsSync(f));

test('preenche e lê o pixel', () => {
  const c = createCanvas(64, 32);
  const ctx = c.getContext('2d');
  ctx.fillStyle = '#ff0000';
  ctx.fillRect(0, 0, 64, 32);
  assert.deepEqual(pixel(ctx, 10, 10), [255, 0, 0, 255]);
});

test('o PNG sai e volta igual', async () => {
  const c = createCanvas(40, 20);
  const ctx = c.getContext('2d');
  ctx.fillStyle = 'rgb(0, 128, 255)';
  ctx.fillRect(0, 0, 40, 20);
  const png = await c.encode('png');
  assert.deepEqual([...png.subarray(0, 8)], [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
  const img = await loadImage(png);
  const d = createCanvas(40, 20);
  const dctx = d.getContext('2d');
  dctx.drawImage(img, 0, 0);
  assert.deepEqual(pixel(dctx, 20, 10), [0, 128, 255, 255]);
});

test('degradê linear', () => {
  const c = createCanvas(100, 10);
  const ctx = c.getContext('2d');
  const g = ctx.createLinearGradient(0, 0, 100, 0);
  g.addColorStop(0, '#000000');
  g.addColorStop(1, '#ffffff');
  ctx.fillStyle = g;
  ctx.fillRect(0, 0, 100, 10);
  const [r0] = pixel(ctx, 2, 5);
  const [r1] = pixel(ctx, 50, 5);
  const [r2] = pixel(ctx, 97, 5);
  assert.ok(r0 < 20 && r1 > 100 && r1 < 160 && r2 > 235, `${r0} ${r1} ${r2}`);
});

test('texto com fonte registrada, contorno e espaço entre letras', { skip: !fonte && 'sem fonte TrueType no sistema' }, () => {
  assert.ok(GlobalFonts.registerFromPath(fonte, 'Teste'), `não registrou ${fonte}`);
  assert.ok(GlobalFonts.has('Teste'));
  const c = createCanvas(240, 60);
  const ctx = c.getContext('2d');
  ctx.fillStyle = '#000';
  ctx.fillRect(0, 0, 240, 60);
  ctx.font = 'bold 32px Teste';
  ctx.textBaseline = 'middle';
  const largura = ctx.measureText('Montador').width;
  assert.ok(largura > 80 && largura < 230, `largura ${largura}`);
  ctx.fillStyle = '#fff';
  ctx.fillText('Montador', 10, 30);
  const soTexto = acesos(ctx, 240, 60);
  assert.ok(soTexto > 300, `${soTexto} pixels acesos`);
  // O contorno engrossa a letra.
  ctx.fillStyle = '#000';
  ctx.fillRect(0, 0, 240, 60);
  ctx.strokeStyle = '#fff';
  ctx.lineWidth = 6;
  ctx.lineJoin = 'round';
  ctx.strokeText('Montador', 10, 30);
  ctx.fillStyle = '#fff';
  ctx.fillText('Montador', 10, 30);
  assert.ok(acesos(ctx, 240, 60) > soTexto * 1.3, 'o contorno não engrossou o texto');
  // O espaço entre letras alarga a palavra.
  ctx.letterSpacing = '8px';
  assert.ok(ctx.measureText('Montador').width > largura + 40, 'letterSpacing sem efeito');
  ctx.letterSpacing = '0px';
  // Outra família registrada muda a medida (a fonte pedida é a usada).
  if (mono) {
    assert.ok(GlobalFonts.registerFromPath(mono, 'TesteMono'));
    ctx.font = 'bold 32px TesteMono';
    const m = ctx.measureText('Montador').width;
    assert.ok(Math.abs(m - largura) > 5, `a mono mede ${m}, a outra ${largura}`);
  }
});

test('sombra com desfoque e filter blur espalham a cor', () => {
  const c = createCanvas(100, 100);
  const ctx = c.getContext('2d');
  ctx.shadowColor = '#ffffff';
  ctx.shadowBlur = 12;
  ctx.fillStyle = '#ffffff';
  ctx.fillRect(40, 40, 20, 20);
  // Fora do quadrado, só a sombra pinta.
  assert.ok(pixel(ctx, 34, 50)[3] > 10, 'a sombra não desfocou');
  const d = createCanvas(100, 100);
  const dctx = d.getContext('2d');
  dctx.filter = 'blur(6px)';
  dctx.fillStyle = '#ffffff';
  dctx.fillRect(40, 40, 20, 20);
  assert.ok(pixel(dctx, 36, 50)[3] > 10, 'o filter blur não espalhou');
  assert.ok(pixel(dctx, 50, 50)[3] > 150, 'o centro sumiu com o blur');
});

test('recorte com roundRect e transformações', () => {
  const c = createCanvas(100, 100);
  const ctx = c.getContext('2d');
  ctx.save();
  ctx.beginPath();
  ctx.roundRect(20, 20, 60, 60, 10);
  ctx.clip();
  ctx.fillStyle = '#00ff00';
  ctx.fillRect(0, 0, 100, 100);
  ctx.restore();
  assert.deepEqual(pixel(ctx, 50, 50), [0, 255, 0, 255]);
  assert.equal(pixel(ctx, 10, 10)[3], 0);
  assert.equal(pixel(ctx, 21, 21)[3], 0, 'o canto arredondado não recortou');
  ctx.save();
  ctx.translate(50, 50);
  ctx.rotate(Math.PI / 4);
  ctx.scale(2, 2);
  const t = ctx.getTransform();
  assert.ok(Math.abs(t.a - Math.SQRT2) < 1e-6 && Math.abs(t.e - 50) < 1e-6, JSON.stringify(t));
  ctx.restore();
});

test('um quadro de 1080x1920 no tempo', () => {
  const c = createCanvas(1080, 1920);
  const ctx = c.getContext('2d');
  const t0 = performance.now();
  for (let i = 0; i < 10; i++) {
    ctx.clearRect(0, 0, 1080, 1920);
    ctx.shadowColor = 'rgba(0,0,0,0.6)';
    ctx.shadowBlur = 20;
    ctx.fillStyle = '#ffcc00';
    ctx.fillRect(100, 1500, 880, 160);
    ctx.getImageData(0, 0, 1080, 1920);
  }
  const ms = (performance.now() - t0) / 10;
  console.log(`# um quadro 1080x1920 com sombra e getImageData: ${ms.toFixed(1)} ms`);
  assert.ok(ms < 2000, `${ms} ms por quadro`);
});

test('fontes do sistema (diagnóstico)', () => {
  console.log(`# famílias: ${GlobalFonts.families.length}; fonte do teste: ${fonte ?? 'nenhuma'}`);
});
