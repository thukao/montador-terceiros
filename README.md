# Montador: componentes de terceiros

Receitas de compilação dos programas de código aberto que o Montador (editor de
vídeo) leva no app para Android. Só os scripts e os binários que eles geram
ficam aqui; o código do Montador não.

| Parte | Script | Saída |
|---|---|---|
| Node.js 24 LTS para Android (arm64-v8a, Android 10+) | `node/build-node-android.sh` | `node` |
| FFmpeg 9 para Android (arm64-v8a, Android 10+), com x264, x265 (8 e 10 bits), SVT-AV1, libvpx, dav1d, LAME, Opus, zimg, FreeType, HarfBuzz, whisper.cpp e MediaCodec | `ffmpeg/build-ffmpeg-android.sh` | `bin/ffmpeg`, `bin/ffprobe`, `lib/*.so` |

Cada parte vem do fonte oficial num commit fixo, ou num arquivo conferido pelo
SHA-256, e cada script confere o que gerou: só bibliotecas do próprio Android,
sem relocação de texto e com segmentos alinhados a 16 KB (o Android 15 em
diante pode usar páginas de 16 KB).

## Compilar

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

## Licenças

- Os scripts deste repositório: GPLv3 ou mais nova (`LICENSE`).
- FFmpeg: compilado com `--enable-gpl --enable-version3`, o conjunto é
  distribuído sob a GPLv3. O pacote leva o `FONTES.txt` (de onde veio cada
  parte), a pasta `licencas` (o texto da licença de cada uma) e o script que
  o compilou.
- Node.js: MIT; o `LICENSE` do pacote traz também as licenças das
  dependências embutidas (V8, OpenSSL, ICU, libuv e outras).
