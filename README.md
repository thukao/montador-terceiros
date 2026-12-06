# Montador: componentes de terceiros

Receitas de compilação dos programas de código aberto que o Montador (editor de
vídeo) leva nos apps para Android e iOS. Só os scripts, as partes nativas
genéricas e os binários que eles geram ficam aqui; o código do Montador não.

## Android

| Parte | Script | Saída |
|---|---|---|
| Node.js 24 LTS para Android (arm64-v8a, Android 10+) | `node/build-node-android.sh` | `node` |
| FFmpeg 9 para Android (arm64-v8a, Android 10+), com x264, x265 (8 e 10 bits), SVT-AV1, libvpx, dav1d, LAME, Opus, zimg, FreeType, HarfBuzz, whisper.cpp e MediaCodec | `ffmpeg/build-ffmpeg-android.sh` | `bin/ffmpeg`, `bin/ffprobe`, `lib/*.so` |

Cada parte vem do fonte oficial num commit fixo, ou num arquivo conferido pelo
SHA-256, e cada script confere o que gerou: só bibliotecas do próprio Android,
sem relocação de texto e com segmentos alinhados a 16 KB (o Android 15 em
diante pode usar páginas de 16 KB).

No GitHub: **Actions** → **Android** → **Run workflow**. O workflow
(`.github/workflows/android.yml`) compila as duas partes no Linux, com o NDK
r30, e publica uma **Release** `android-arm64-r<rodada>` com os pacotes e o
SHA-256 de cada um.

Num Linux x86_64 com o NDK:

```sh
export ANDROID_NDK_HOME=/caminho/do/android-ndk-r30
node/build-node-android.sh /tmp/node-work saida/node
ffmpeg/build-ffmpeg-android.sh /tmp/ffmpeg-work saida/ffmpeg
```

O do FFmpeg precisa de `cmake meson ninja-build pkg-config autoconf automake libtool`;
o do Node, de `python3`, `make` e `g++`.

## iOS (arm64, iOS 15.4 ou mais novo)

O iOS não deixa um app abrir outro processo: o Node roda como biblioteca
dentro do app e o FFmpeg também, pelo executor `ffexec`.

| Parte | Script | Saída |
|---|---|---|
| Node.js 24 LTS para iOS, da receita [nodejs-mobile](https://github.com/fogtape/nodejs-mobile) num commit fixo | `node/build-node-ios.sh` | `NodeMobile.framework`, `include/` |
| FFmpeg 9 LGPL para iOS, em frameworks dinâmicos, com VideoToolbox, AudioToolbox, dav1d, LAME, Opus, zimg, FreeType, HarfBuzz e whisper.cpp (Metal); da libavdevice, só a entrada `lavfi` (os geradores como entrada) | `ffmpeg/build-ffmpeg-ios.sh` | `Frameworks/lib*.framework` e as cópias do executor |
| `ffexec`: as `fftools` do FFmpeg como biblioteca, várias execuções ao mesmo tempo, cada uma com o seu stdin, stdout, stderr, nível de log e cancelamento; e o addon N-API que o Node chama | `ffmpeg/ffexec/`, `ffmpeg/build-ffexec-node-ios.sh` | `FFExecNode.framework` |
| `quadwarp`: filtro LGPL que leva os quatro cantos da imagem para quatro pontos; dá, pixel a pixel, o que o Montador pede ao `perspective` (GPL, fora do FFmpeg do iOS) | `ffmpeg/ffexec/vf_quadwarp.c` | dentro da `libavfilter` |
| `@napi-rs/canvas` 1.0.9 (com o Skia) para o Node do iOS | `canvas/build-canvas-ios.sh` | `NapiCanvas.framework` |
| App hospedeiro: abre um pacote JavaScript no Node do app e mostra a página dele num WKWebView, com Keychain, galeria, app Arquivos e compartilhar | `host/build-host-ios.sh` | `Host.app` (assinado ad hoc; quem instala assina de novo) |

No GitHub: **Actions** → **iOS** → **Run workflow** (macOS com o Xcode). O
workflow (`.github/workflows/ios.yml`) compila cada parte para o iPhone e para
o simulador e testa no simulador do iPhone: o executor do FFmpeg no Node do
iOS (`ffmpeg/teste`), o canvas (`canvas/teste`) e o app hospedeiro aberto duas
vezes com um pacote de teste (`host/teste`).

## Licenças

- Os scripts deste repositório: GPLv3 ou mais nova (`LICENSE`).
- O app hospedeiro (`host/`) e os testes: MIT (`host/LICENSE`).
- O executor `ffexec` e o filtro `quadwarp` (`ffmpeg/ffexec/`): LGPL 2.1 ou
  mais nova, como o FFmpeg em que eles entram.
- FFmpeg para Android: compilado com `--enable-gpl --enable-version3`, o
  conjunto é distribuído sob a GPLv3. FFmpeg para iOS: sem `--enable-gpl`,
  em frameworks dinâmicos, sob a LGPL 2.1 ou mais nova. Cada pacote leva o
  `FONTES.txt` (de onde veio cada parte), a pasta `licencas` (o texto da
  licença de cada uma) e o script que o compilou.
- Node.js: MIT; o `LICENSE` do pacote traz também as licenças das
  dependências embutidas (V8, OpenSSL, ICU, libuv e outras).
- `@napi-rs/canvas`: MIT; Skia: BSD-3-Clause. O pacote leva o texto de cada
  parte do Skia compilada e de cada crate do Rust (`licencas/`,
  `componentes.json`).
