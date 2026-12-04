// O pacote de teste do hospedeiro: roda dentro do Host.app no simulador e
// confere a conversa com o Swift, as pastas, o cookie da sessão, a ponte da
// página e o executor do FFmpeg carregado de Frameworks/. Grava o resultado em
// Documents/teste-host-<n>.json (n = a vez que o app abriu), que o workflow
// ios.yml lê pelo simctl. Nada aqui grava a chave: só um hash dela, para
// comparar duas aberturas.
//
// SPDX-License-Identifier: MIT
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import path from 'node:path';
import readline from 'node:readline';

const saida = new net.Socket({ fd: Number(process.env.HOST_FD_OUT), readable: false, writable: true });
const enviar = (m) => saida.write(`${JSON.stringify(m)}\n`);
const linhas = readline.createInterface({
  input: new net.Socket({ fd: Number(process.env.HOST_FD_IN), readable: true, writable: false }),
});

// O stdout do processo vai para o log do app, nunca para a conversa: se fosse,
// o app mostraria esta falha e a página não abriria.
console.log('{"type":"fatal","message":"isto é log do console, não é mensagem"}');

const r = { etapas: {}, erros: [], fim: false };
let gravar = () => {};
function etapa(nome, ok, detalhe) {
  r.etapas[nome] = detalhe === undefined ? ok : { ok, detalhe };
  if (!ok) r.erros.push(nome);
  gravar();
}

let inicio;
linhas.on('line', (linha) => {
  let m;
  try {
    m = JSON.parse(linha);
  } catch {
    etapa('mensagem do host em JSON', false, linha.slice(0, 200));
    return;
  }
  if (m.type === 'start' && !inicio) {
    inicio = m;
    comecar(m).catch((e) => {
      r.erros.push(`exceção: ${e?.stack ?? e}`);
      terminar();
      enviar({ type: 'fatal', message: String(e?.message ?? e) });
    });
  } else if (m.type === 'stop') {
    process.exit(0);
  }
});

function terminar() {
  r.fim = true;
  r.ok = r.erros.length === 0;
  gravar();
}

async function comecar(m) {
  const d = m.dirs ?? {};
  const contador = path.join(d.data, 'aberturas.txt');
  const n = (fs.existsSync(contador) ? Number(fs.readFileSync(contador, 'utf8')) : 0) + 1;
  fs.writeFileSync(contador, String(n));
  const arquivo = path.join(d.documents, `teste-host-${n}.json`);
  gravar = () => {
    fs.writeFileSync(`${arquivo}.tmp`, JSON.stringify(r, null, 2));
    fs.renameSync(`${arquivo}.tmp`, arquivo);
  };
  r.abertura = n;

  // --- A primeira mensagem ---------------------------------------------------
  const dek = Buffer.from(m.dek ?? '', 'base64');
  etapa('dek de 32 bytes', dek.length === 32, dek.length);
  r.dekHash = crypto.createHash('sha256').update(dek).digest('hex');
  etapa('sessão base64url de 32 bytes', /^[A-Za-z0-9_-]{43}$/.test(m.session ?? ''));
  r.sessaoHash = crypto.createHash('sha256').update(m.session ?? '').digest('hex');
  etapa('id do aparelho', /^[0-9a-f]{32}$/.test(m.device?.id ?? ''), m.device?.id?.length);
  r.aparelho = { id: m.device?.id, nome: m.device?.name, os: m.device?.os };
  etapa('nome do aparelho', /\(.+\)$/.test(m.device?.name ?? ''), m.device?.name);
  etapa('versão do sistema', /^iOS \d+\.\d+\.\d+$/.test(m.device?.os ?? ''), m.device?.os);
  etapa('versão do app', typeof m.version === 'string' && m.version.length > 0, m.version);

  // --- As pastas -------------------------------------------------------------
  for (const nome of ['data', 'cache', 'documents', 'tmp']) {
    try {
      const f = path.join(d[nome], `.teste-${process.pid}`);
      fs.writeFileSync(f, nome);
      const ok = fs.readFileSync(f, 'utf8') === nome;
      fs.unlinkSync(f);
      etapa(`pasta ${nome} grava`, ok);
    } catch (e) {
      etapa(`pasta ${nome} grava`, false, String(e));
    }
  }
  etapa('pasta app tem o script', fs.existsSync(path.join(d.app, 'index.mjs')));
  const addon = path.join(d.frameworks, 'FFExecNode.framework', 'FFExecNode');
  etapa('Frameworks tem o executor', fs.existsSync(addon));
  r.node = { versao: process.version, plataforma: process.platform, arch: process.arch, versoes: process.versions };
  etapa('Node 24', process.version.startsWith('v24.'), process.version);

  // --- O que a página vai pedir à ponte --------------------------------------
  fs.writeFileSync(path.join(d.data, 'segredo-teste.mp4'), 'não sai');
  fs.writeFileSync(path.join(d.data, 'nota.txt'), 'texto');
  const atalho = path.join(d.documents, 'atalho.mp4');
  try {
    fs.rmSync(atalho, { force: true });
    fs.symlinkSync('/etc/hosts', atalho);
  } catch (e) {
    etapa('cria o atalho para fora', false, String(e));
  }
  const caminhos = {
    subindo: `${d.documents}/../../../../../../../../../../etc/hosts`,
    doPacote: path.join(d.app, 'index.mjs'),
    atalho,
    protegido: path.join(d.data, 'segredo-teste.mp4'),
    texto: path.join(d.data, 'nota.txt'),
  };

  const pagina = new Promise((resolve) => {
    const srv = http.createServer((req, res) => {
      const cookies = (req.headers.cookie ?? '').split(/;\s*/);
      if (!cookies.includes(`sessao=${m.session}`)) {
        etapa(`cookie da sessão em ${req.method} ${req.url}`, false, req.headers.cookie ? 'outro cookie' : 'sem cookie');
        res.writeHead(401).end();
        return;
      }
      if (req.method === 'GET' && req.url === '/') {
        etapa('a página chegou com o cookie', true);
        res.writeHead(200, { 'content-type': 'text/html; charset=utf-8', 'cache-control': 'no-store' });
        res.end(html(caminhos));
        return;
      }
      if (req.method === 'POST' && req.url === '/resultado') {
        const partes = [];
        req.on('data', (b) => partes.push(b));
        req.on('end', () => {
          res.writeHead(204).end();
          conferirPagina(JSON.parse(Buffer.concat(partes).toString('utf8')), m);
          resolve();
        });
        return;
      }
      res.writeHead(404).end();
    });
    srv.listen(0, '127.0.0.1', () => enviar({ type: 'ready', port: srv.address().port }));
  });

  await Promise.all([pagina, ffmpeg(addon, d)]);
  terminar();
}

function conferirPagina(p, m) {
  r.pagina = p;
  etapa('a página tem a ponte', p.temPonte === true);
  etapa('versao() pela ponte', p.versao?.valor === m.version, p.versao);
  etapa('método desconhecido rejeita', /método desconhecido/.test(p.desconhecido?.erro ?? ''), p.desconhecido);
  for (const nome of ['subindo', 'doPacote', 'atalho', 'protegido']) {
    const v = p[nome]?.valor;
    etapa(`ponte recusa ${nome}`, v?.ok === false && v?.message === 'arquivo fora do app', p[nome]);
  }
  // O controle: um arquivo do app que pode sair passa da conferência do
  // caminho e só para no tipo (a galeria não guarda texto).
  const t = p.texto?.valor;
  etapa('ponte aceita arquivo do app', t?.ok === false && /só guarda vídeo/.test(t?.message ?? ''), p.texto);
  etapa('o cookie é HttpOnly', p.cookieNaPagina === false);
}

async function ffmpeg(addon, d) {
  const mod = { exports: {} };
  try {
    process.dlopen(mod, addon);
  } catch (e) {
    etapa('carrega o executor', false, String(e));
    return;
  }
  etapa('carrega o executor', true);
  const ff = mod.exports;
  r.copias = ff.copies;
  const ler = (fd) =>
    new Promise((resolve, reject) => {
      const s = new net.Socket({ fd, readable: true, writable: false });
      const partes = [];
      s.on('data', (b) => partes.push(b));
      s.on('end', () => resolve(Buffer.concat(partes).toString('utf8')));
      s.on('error', reject);
    });
  const executar = async (kind, args) => {
    let fim;
    const saiu = new Promise((resolve) => (fim = resolve));
    const h = ff.start(kind, args, { stdin: false }, (code) => fim(code));
    const [code, out, err] = await Promise.all([saiu, ler(h.stdout), ler(h.stderr)]);
    return { code, out, err };
  };
  const v = await executar('ffmpeg', ['-hide_banner', '-version']);
  etapa('ffmpeg -version no app', v.code === 0 && /^ffmpeg version /.test(v.out) && !/--enable-gpl/.test(v.out), v.code);
  const clipe = path.join(d.tmp, 'teste-host.mp4');
  const g = await executar('ffmpeg', [
    '-hide_banner', '-y', '-f', 'lavfi', '-i', 'testsrc2=size=320x240:rate=30:duration=1',
    '-c:v', 'mpeg4', '-q:v', '5', clipe,
  ]);
  etapa('ffmpeg grava no tmp do app', g.code === 0 && fs.existsSync(clipe), g.code === 0 ? g.code : g.err.slice(-400));
  const p = await executar('ffprobe', ['-v', 'error', '-of', 'json', '-show_streams', clipe]);
  let frames;
  try {
    frames = JSON.parse(p.out).streams?.[0]?.nb_frames;
  } catch {}
  etapa('ffprobe lê o clipe', p.code === 0 && frames === '30', frames ?? p.err.slice(-400));
  // O VideoToolbox no simulador é só diagnóstico (o do iPhone é o que vale).
  const vt = await executar('ffmpeg', [
    '-hide_banner', '-y', '-f', 'lavfi', '-i', 'testsrc2=size=320x240:rate=30:duration=1',
    '-c:v', 'h264_videotoolbox', '-b:v', '1M', path.join(d.tmp, 'teste-vt.mp4'),
  ]);
  r.videotoolbox = { code: vt.code, fim: vt.err.slice(-300) };
}

function html(caminhos) {
  return `<!doctype html>
<html lang="pt-BR"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Teste do hospedeiro</title></head>
<body style="background:#000;color:#fff;font:16px -apple-system,sans-serif;padding:24px">
<p id="estado">Testando a ponte…</p>
<script>
const P = ${JSON.stringify(caminhos)};
(async () => {
  const r = {};
  const h = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.host;
  const chamar = (metodo, ...args) => h.postMessage({ metodo, args });
  const tentar = async (f) => {
    try { return { valor: await f() }; } catch (e) { return { erro: String((e && e.message) || e) }; }
  };
  r.temPonte = Boolean(h);
  if (h) {
    r.versao = await tentar(() => chamar('versao'));
    r.desconhecido = await tentar(() => chamar('naoExiste'));
    for (const nome of ['subindo', 'doPacote', 'atalho', 'protegido', 'texto']) {
      r[nome] = await tentar(() => chamar('salvarNaGaleria', P[nome], 'teste'));
    }
    r.permissao = await tentar(() => chamar('permissaoMidia'));
  }
  r.cookieNaPagina = document.cookie.includes('sessao=');
  await fetch('/resultado', { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(r) });
  document.getElementById('estado').textContent = 'Pronto.';
})();
</script>
</body></html>`;
}
