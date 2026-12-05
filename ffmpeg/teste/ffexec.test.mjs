// O executor do FFmpeg no Node do iOS, de ponta a ponta, no simulador:
//   node-cli ffexec.test.mjs <.../FFExecNode.framework/FFExecNode>
// Roda no workflow ios.yml (xcrun simctl spawn). SPDX-License-Identifier: MIT
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';

const addon = process.argv[2];
assert.ok(addon, 'uso: ffexec.test.mjs <caminho do FFExecNode>');
const mod = { exports: {} };
process.dlopen(mod, addon);
const ffexec = mod.exports;
const work = fs.mkdtempSync(path.join(os.tmpdir(), 'ffexec-'));

function start(kind, args, opts = {}) {
  let done;
  const exited = new Promise((resolve) => (done = resolve));
  const h = ffexec.start(kind, args, { stdin: Boolean(opts.stdin) }, (code) => done(code));
  return {
    id: h.id,
    out: new net.Socket({ fd: h.stdout, readable: true, writable: false }),
    err: new net.Socket({ fd: h.stderr, readable: true, writable: false }),
    input: h.stdin >= 0 ? new net.Socket({ fd: h.stdin, readable: false, writable: true }) : null,
    exited,
  };
}

function collect(stream) {
  return new Promise((resolve, reject) => {
    const parts = [];
    stream.on('data', (b) => parts.push(b));
    stream.on('end', () => resolve(Buffer.concat(parts)));
    stream.on('error', reject);
  });
}

async function run(kind, args, opts) {
  const p = start(kind, args, opts);
  const [code, stdout, stderr] = await Promise.all([p.exited, collect(p.out), collect(p.err)]);
  return { code, stdout: stdout.toString('utf8'), stderr: stderr.toString('utf8') };
}

const clip = path.join(work, 'clipe.mp4');

test('o -version e a licença saem pelo stdout da execução', async () => {
  const v = await run('ffmpeg', ['-hide_banner', '-version']);
  assert.equal(v.code, 0, v.stderr);
  assert.match(v.stdout, /^ffmpeg version /);
  assert.match(v.stdout, /--enable-videotoolbox/);
  assert.doesNotMatch(v.stdout, /--enable-gpl/);
  assert.equal(v.stderr, '');
  const l = await run('ffmpeg', ['-hide_banner', '-L']);
  assert.match(l.stdout, /GNU Lesser General Public/);
  const h = await run('ffprobe', ['-hide_banner', '-h']);
  assert.equal(h.code, 0, h.stderr);
  assert.match(h.stdout, /usage: ffprobe /);
  // A execução seguinte (na mesma cópia, a primeira livre) volta a ter o log no stderr.
  const depois = await run('ffmpeg', ['-hide_banner', '-f', 'lavfi', '-i', 'nullsrc=duration=0.04', '-f', 'null', '-']);
  assert.equal(depois.code, 0, depois.stderr);
  assert.equal(depois.stdout, '');
  assert.match(depois.stderr, /Output #0, null/);
});

test('os encoders e filtros do iPhone, sem os GPL', async () => {
  const e = await run('ffmpeg', ['-hide_banner', '-encoders']);
  for (const name of ['h264_videotoolbox', 'hevc_videotoolbox', 'aac_at', 'libopus', 'libmp3lame']) assert.match(e.stdout, new RegExp(` ${name} `));
  assert.doesNotMatch(e.stdout, / libx26[45] /);
  const f = await run('ffmpeg', ['-hide_banner', '-filters']);
  for (const name of ['whisper', 'zscale', 'drawtext', 'silencedetect', 'scdet', 'lut3d', 'quadwarp']) assert.match(f.stdout, new RegExp(` ${name} `));
  for (const name of ['perspective', 'hqdn3d', 'delogo']) assert.doesNotMatch(f.stdout, new RegExp(` ${name} `));
});

test('gera um clipe de vídeo e áudio num arquivo', async () => {
  const r = await run('ffmpeg', [
    '-hide_banner', '-y', '-f', 'lavfi', '-i', 'testsrc2=size=320x240:rate=30:duration=2',
    '-f', 'lavfi', '-i', 'sine=frequency=440:duration=2', '-c:v', 'mpeg4', '-q:v', '5', '-c:a', 'aac', '-shortest', clip,
  ]);
  assert.equal(r.code, 0, r.stderr);
  assert.ok(fs.statSync(clip).size > 10_000);
});

test('o ffprobe responde em JSON pelo stdout', async () => {
  const r = await run('ffprobe', ['-v', 'error', '-of', 'json', '-show_streams', '-show_format', clip]);
  assert.equal(r.code, 0, r.stderr);
  const j = JSON.parse(r.stdout);
  assert.deepEqual(j.streams.map((s) => s.codec_type).sort(), ['audio', 'video']);
  assert.ok(Math.abs(Number(j.format.duration) - 2) < 0.1, j.format.duration);
});

test('o ffprobe com arquivo que não existe falha sem derrubar o processo', async () => {
  const r = await run('ffprobe', ['-v', 'error', path.join(work, 'nao-existe.mp4')]);
  assert.equal(r.code, 1);
  assert.match(r.stderr, /No such file/);
});

test('muitas execuções curtas, cada uma pedida logo no fim da anterior', async () => {
  // O fim de uma execução libera o Run dela no JavaScript e a próxima, pedida
  // ali, pega memória do mesmo tamanho: a thread que avisou o fim não pode ler
  // o Run depois do aviso (o app do simulador caiu assim, com o abort no mutex
  // do napi_call_threadsafe_function). Depende da ordem das threads: são
  // muitas voltas para dar chance ao erro aparecer.
  const missing = path.join(work, 'nao-existe.mp4');
  const streams = [];
  for (let i = 0; i < 300; i++) {
    const p = start('ffprobe', ['-v', 'error', missing]);
    streams.push(Promise.all([collect(p.out), collect(p.err)]));
    assert.equal(await p.exited, 1);
  }
  await Promise.all(streams);
});

test('dois ffmpeg ao mesmo tempo, um alimentando o outro por pipe (como o export)', async () => {
  const frames = 60;
  const out = path.join(work, 'pipe.mp4');
  const enc = start('ffmpeg', [
    '-hide_banner', '-nostats', '-y', '-progress', 'pipe:1', '-f', 'rawvideo', '-pix_fmt', 'rgba', '-s', '160x120', '-r', '30',
    '-i', 'pipe:0', '-c:v', 'mpeg4', out,
  ], { stdin: true });
  const src = start('ffmpeg', [
    '-hide_banner', '-nostats', '-f', 'lavfi', '-i', 'testsrc2=size=160x120:rate=30', '-frames:v', String(frames),
    '-f', 'rawvideo', '-pix_fmt', 'rgba', '-',
  ]);
  src.out.pipe(enc.input);
  const [srcCode, encCode, progress, encErr, srcErr] = await Promise.all([
    src.exited, enc.exited, collect(enc.out), collect(enc.err), collect(src.err),
  ]);
  assert.equal(srcCode, 0, srcErr.toString());
  assert.equal(encCode, 0, encErr.toString());
  assert.match(progress.toString(), /progress=end/);
  const p = await run('ffprobe', ['-v', 'error', '-count_frames', '-select_streams', 'v:0', '-show_entries', 'stream=nb_read_frames', '-of', 'csv=p=0', out]);
  assert.equal(p.stdout.trim(), String(frames), p.stderr);
});

test('o log é de cada execução, no nível de cada uma', async () => {
  const silent = ['-f', 'lavfi', '-i', 'anullsrc=r=48000:cl=mono', '-t', '1', '-af', 'silencedetect=n=-50dB:d=0.2', '-f', 'null', '-'];
  const [info, quiet] = await Promise.all([run('ffmpeg', ['-hide_banner', ...silent]), run('ffmpeg', ['-hide_banner', '-v', 'error', ...silent])]);
  assert.equal(info.code, 0, info.stderr);
  assert.equal(quiet.code, 0, quiet.stderr);
  // O FFmpeg 9 dá à instância do filtro o nome do grafo (Parsed_silencedetect_0).
  assert.match(info.stderr, /\[Parsed_silencedetect_0 @ [^\]]+\] silence_start: 0/);
  assert.equal(quiet.stderr, '');
});

test('o file=- do filtro metadata vai para o stdout da execução', async () => {
  const r = await run('ffmpeg', [
    '-hide_banner', '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=size=64x64:rate=10:duration=1',
    '-vf', 'signalstats,metadata=mode=print:key=lavfi.signalstats.YAVG:file=-', '-f', 'null', '-',
  ]);
  assert.equal(r.code, 0, r.stderr);
  assert.equal((r.stdout.match(/lavfi\.signalstats\.YAVG=/g) ?? []).length, 10);
});

test('cancel para a execução como um SIGTERM, rodando ou recém-pedida', async () => {
  const long = ['-hide_banner', '-f', 'lavfi', '-i', 'testsrc2=size=320x240:rate=30', '-f', 'null', '-'];
  const p = start('ffmpeg', long);
  const streams = Promise.all([collect(p.out), collect(p.err)]);
  await new Promise((r) => setTimeout(r, 800));
  const t0 = Date.now();
  assert.equal(ffexec.cancel(p.id), true);
  assert.equal(await p.exited, 255);
  await streams;
  assert.ok(Date.now() - t0 < 5000, `${Date.now() - t0} ms`);
  assert.equal(ffexec.cancel(p.id), false);

  // Antes de o ffmpeg registrar o tratador de SIGTERM.
  const q = start('ffmpeg', long);
  assert.equal(ffexec.cancel(q.id), true);
  const [code] = await Promise.all([q.exited, collect(q.out), collect(q.err)]);
  assert.equal(code, 255);
});

test('mais execuções que cópias esperam na fila; a da fila também é cancelável', async () => {
  const n = ffexec.copies.ffmpeg + 3;
  const short = ['-hide_banner', '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=duration=0.5', '-f', 'null', '-'];
  const rs = await Promise.all(Array.from({ length: n }, () => run('ffmpeg', short)));
  assert.deepEqual(rs.map((r) => r.code), Array(n).fill(0));

  const long = ['-hide_banner', '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2', '-f', 'null', '-'];
  const ps = Array.from({ length: ffexec.copies.ffmpeg + 1 }, () => start('ffmpeg', long));
  const all = ps.map((p) => Promise.all([p.exited, collect(p.out), collect(p.err)]));
  const last = ps.at(-1);
  assert.equal(ffexec.cancel(last.id), true);
  assert.equal(await last.exited, 255);
  for (const p of ps) ffexec.cancel(p.id);
  const codes = (await Promise.all(all)).map(([c]) => c);
  assert.deepEqual(codes, Array(ps.length).fill(255));
});

test('cada execução começa limpa: uma cópia reaproveitada não herda nada', async () => {
  for (let i = 0; i < ffexec.copies.ffmpeg + 2; i++) {
    const quiet = await run('ffmpeg', ['-hide_banner', '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=duration=0.1', '-f', 'lavfi', '-i', 'sine=duration=0.1', '-f', 'null', '-']);
    assert.equal(quiet.code, 0, quiet.stderr);
    assert.equal(quiet.stderr, '');
    const loud = await run('ffmpeg', ['-hide_banner', '-f', 'lavfi', '-i', 'testsrc2=duration=0.1', '-f', 'null', '-']);
    assert.equal(loud.code, 0, loud.stderr);
    assert.match(loud.stderr, /Output #0, null/);
    assert.doesNotMatch(loud.stderr, /Input #1/);
  }
  for (let i = 0; i < ffexec.copies.ffprobe + 2; i++) {
    const r = await run('ffprobe', ['-v', 'error', '-of', 'json', '-show_format', clip]);
    assert.equal(r.code, 0, r.stderr);
    assert.equal(JSON.parse(r.stdout).format.nb_streams, 2);
  }
});

// --- quadwarp ---------------------------------------------------------------
// O modelo do filtro: a homografia do quadrado unitário para os cantos, a
// coordenada na imagem arredondada para 1/256 de pixel e a interpolação em
// inteiros. Ele foi comparado com o perspective (sense=destination) do FFmpeg
// GPL em centenas de cantos sem diferir em nenhum pixel; aqui o quadwarp
// compilado tem que dar exatamente o mesmo.
function squareToQuad([x0, y0, x1, y1, x2, y2, x3, y3]) {
  const sx = x0 - x1 + x3 - x2;
  const sy = y0 - y1 + y3 - y2;
  let g = 0, h = 0;
  if (sx !== 0 || sy !== 0) {
    const dx1 = x1 - x3, dx2 = x2 - x3, dy1 = y1 - y3, dy2 = y2 - y3;
    const det = dx1 * dy2 - dx2 * dy1;
    g = (sx * dy2 - dx2 * sy) / det;
    h = (dx1 * sy - sx * dy1) / det;
  }
  return [x1 - x0 + g * x1, x2 - x0 + h * x2, x0, y1 - y0 + g * y1, y2 - y0 + h * y2, y0, g, h, 1];
}

function invert3([a, b, c, d, e, f, g, h, i]) {
  const A = e * i - f * h, B = -(d * i - f * g), C = d * h - e * g;
  const det = a * A + b * B + c * C;
  return [A / det, -(b * i - c * h) / det, (b * f - c * e) / det, B / det, (a * i - c * g) / det, -(a * f - c * d) / det, C / det, -(a * h - b * g) / det, (a * e - b * d) / det];
}

/** Um quadro RGBA levado pelos cantos, plano a plano. */
function warpModel(rgba, w, h, corners) {
  const m = invert3(squareToQuad(corners));
  const out = Buffer.alloc(w * h * 4);
  const clip = (k, n) => Math.min(Math.max(k, 0), n - 1);
  const lim = (q, n) => (q >= -256 ? Math.min(q, n * 256) : -256);
  for (let y = 0; y < h; y++)
    for (let x = 0; x < w; x++) {
      const den = m[6] * x + m[7] * y + m[8];
      const U = Math.floor(lim(((m[0] * x + m[1] * y + m[2]) / den) * w * 256 + 0.5, w)) + 256;
      const V = Math.floor(lim(((m[3] * x + m[4] * y + m[5]) / den) * h * 256 + 0.5, h)) + 256;
      const fx = U & 255, fy = V & 255, ix = (U >> 8) - 1, iy = (V >> 8) - 1;
      const l = clip(ix, w), r = clip(ix + 1, w), t = clip(iy, h), b = clip(iy + 1, h);
      for (let ch = 0; ch < 4; ch++) {
        const p = (xx, yy) => rgba[(yy * w + xx) * 4 + ch];
        const top = p(l, t) * (256 - fx) + p(r, t) * fx;
        const bot = p(l, b) * (256 - fx) + p(r, b) * fx;
        out[(y * w + x) * 4 + ch] = (top * (256 - fy) + bot * fy + (1 << 15)) >> 16;
      }
    }
  return out;
}

const QW = 97, QH = 61;
function seeded(seed) {
  let s = seed >>> 0;
  return () => (s = (s * 1664525 + 1013904223) >>> 0) / 2 ** 32;
}
const qwInput = (() => {
  const rnd = seeded(987654321);
  const b = Buffer.alloc(QW * QH * 4);
  for (let i = 0; i < b.length; i++) b[i] = Math.floor(rnd() * 256);
  return b;
})();

async function quadwarp(frames, filter) {
  const p = start('ffmpeg', [
    '-hide_banner', '-v', 'error', '-f', 'rawvideo', '-pix_fmt', 'rgba', '-s', `${QW}x${QH}`, '-r', '25', '-i', 'pipe:0',
    '-vf', `format=gbrap,${filter},format=rgba`, '-f', 'rawvideo', '-pix_fmt', 'rgba', '-',
  ], { stdin: true });
  p.input.end(Buffer.concat(frames));
  const [code, out, err] = await Promise.all([p.exited, collect(p.out), collect(p.err)]);
  assert.equal(code, 0, err.toString());
  return out;
}

const qwArgs = (c) => ['x0', 'y0', 'x1', 'y1', 'x2', 'y2', 'x3', 'y3'].map((n, i) => `${n}=${c[i]}`).join(':');

function firstDiff(a, b) {
  for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) return { pixel: Math.floor(i / 4) % (QW * QH), canal: i % 4, filtro: a[i], modelo: b[i] };
  return null;
}

test('quadwarp: o mesmo pixel do modelo (e do perspective), em cantos fixos e aleatórios', async () => {
  const r2 = (v) => Math.round(v * 1000) / 1000;
  const cases = [
    [0, 0, QW, 0, 0, QH, QW, QH],
    [0.5, 0.25, QW + 0.5, 0.25, 0.5, QH + 0.25, QW + 0.5, QH + 0.25],
    [-40, -40, -20, -40, -40, -20, -20, -20],
    [3, 2, QW - 9, 6, 1, QH - 3, QW - 2, QH - 11],
  ];
  const rnd = seeded(20261204);
  for (let n = 0; n < 24; n++) {
    const t = (rnd() - 0.5) * 4, k = 0.3 + rnd() * 1.8, ox = (rnd() - 0.5) * QW, oy = (rnd() - 0.5) * QH;
    const at = (x, y) => [
      r2(QW / 2 + ox + k * ((x - QW / 2) * Math.cos(t) - (y - QH / 2) * Math.sin(t))),
      r2(QH / 2 + oy + k * ((x - QW / 2) * Math.sin(t) + (y - QH / 2) * Math.cos(t))),
    ];
    let c = [...at(0, 0), ...at(QW, 0), ...at(0, QH), ...at(QW, QH)];
    if (n % 2) c = c.map((v, i) => r2(v + (rnd() - 0.5) * (i % 2 ? QH : QW) * 0.25));
    cases.push(c);
  }
  for (const c of cases) {
    const got = await quadwarp([qwInput], `quadwarp=${qwArgs(c)}`);
    const want = warpModel(qwInput, QW, QH, c);
    assert.equal(got.length, want.length);
    assert.equal(firstDiff(got, want), null, `cantos ${c.join(',')}`);
  }
});

test('quadwarp: eval=frame conta o quadro a partir de 1', async () => {
  // O quadro k (in = k) vai k − 1 px para a direita e (k − 1)/4 px para baixo.
  const filter = "quadwarp=x0='in-1':y0='(in-1)/4':x1='W+in-1':y1='(in-1)/4':x2='in-1':y2='H+(in-1)/4':x3='W+in-1':y3='H+(in-1)/4':eval=frame";
  const n = 4;
  const got = await quadwarp(Array(n).fill(qwInput), filter);
  assert.equal(got.length, n * QW * QH * 4);
  for (let k = 1; k <= n; k++) {
    const d = k - 1;
    const want = warpModel(qwInput, QW, QH, [d, d / 4, QW + d, d / 4, d, QH + d / 4, QW + d, QH + d / 4]);
    assert.equal(firstDiff(got.subarray((k - 1) * want.length, k * want.length), want), null, `quadro ${k}`);
  }
});

test('quadwarp: cantos que não formam quadrilátero falham com mensagem', async () => {
  const p = start('ffmpeg', [
    '-hide_banner', '-v', 'error', '-f', 'lavfi', '-i', 'color=size=32x32:duration=0.1', '-vf', 'format=gbrap,quadwarp=x1=0:y1=0:x3=0:y3=H', '-f', 'null', '-',
  ]);
  const [code, , err] = await Promise.all([p.exited, collect(p.out), collect(p.err)]);
  assert.notEqual(code, 0);
  assert.match(err.toString(), /não formam um quadrilátero/);
});

test('VideoToolbox no simulador (só informa)', async (t) => {
  const r = await run('ffmpeg', ['-hide_banner', '-v', 'error', '-y', '-f', 'lavfi', '-i', 'testsrc2=duration=1', '-c:v', 'h264_videotoolbox', path.join(work, 'vt.mp4')]);
  t.diagnostic(`h264_videotoolbox: código ${r.code}${r.stderr ? `, ${r.stderr.trim().split('\n').at(-1)}` : ''}`);
});
