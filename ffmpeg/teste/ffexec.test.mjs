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
  const l = await run('ffmpeg', ['-hide_banner', '-L']);
  assert.match(l.stdout, /GNU Lesser General Public/);
});

test('os encoders e filtros do iPhone, sem os GPL', async () => {
  const e = await run('ffmpeg', ['-hide_banner', '-encoders']);
  for (const name of ['h264_videotoolbox', 'hevc_videotoolbox', 'aac_at', 'libopus', 'libmp3lame']) assert.match(e.stdout, new RegExp(` ${name} `));
  assert.doesNotMatch(e.stdout, / libx26[45] /);
  const f = await run('ffmpeg', ['-hide_banner', '-filters']);
  for (const name of ['whisper', 'zscale', 'drawtext', 'silencedetect', 'scdet', 'lut3d']) assert.match(f.stdout, new RegExp(` ${name} `));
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
  assert.match(info.stderr, /\[silencedetect @ [^\]]+\] silence_start: 0/);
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

test('VideoToolbox no simulador (só informa)', async (t) => {
  const r = await run('ffmpeg', ['-hide_banner', '-v', 'error', '-y', '-f', 'lavfi', '-i', 'testsrc2=duration=1', '-c:v', 'h264_videotoolbox', path.join(work, 'vt.mp4')]);
  t.diagnostic(`h264_videotoolbox: código ${r.code}${r.stderr ? `, ${r.stderr.trim().split('\n').at(-1)}` : ''}`);
});
