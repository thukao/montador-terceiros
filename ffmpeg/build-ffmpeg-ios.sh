#!/usr/bin/env bash
# FFmpeg do Montador para iOS (arm64, iOS 15.4 ou mais novo), LGPL, dentro do
# app: o iOS não deixa um app criar processos, então o ffmpeg e o ffprobe
# rodam como bibliotecas, pelo executor ffexec (pasta ffexec/ ao lado).
#
#   ffmpeg/build-ffmpeg-ios.sh <pasta-de-trabalho> <pasta-de-saída> aparelho|simulador
#
# Compila do fonte, cada parte num commit fixo e conferido, as bibliotecas que
# o engine do Montador usa e que são compatíveis com a LGPL (dav1d, MP3, Opus,
# zimg, FreeType, HarfBuzz e whisper.cpp com o Metal) e o FFmpeg com elas,
# com o VideoToolbox e o AudioToolbox (o chip do iPhone codifica H.264 e
# HEVC). Sem --enable-gpl: nada de x264, x265 nem dos filtros GPL; o conjunto
# é LGPL 2.1 ou mais nova. As bibliotecas do FFmpeg saem como frameworks
# dinâmicos (libavcodec.framework e as outras), que quem tem o app pode
# trocar.
#
# O executor: as fftools (o ffmpeg e o ffprobe) ligadas em várias cópias
# (FFmpegExec1..N, FFprobeExec1..M), uma por execução simultânea, com as
# mudanças de ffexec/ffexec.h no fonte do FFmpeg (o stdin, o stdout e o
# stderr de cada execução). O addon do Node que as chama sai do
# build-ffexec-node-ios.sh.
#
# Roda no macOS arm64 com o Xcode e as ferramentas de build:
#   brew install cmake meson ninja pkg-config autoconf automake libtool nasm
#
# Sai em <pasta-de-saída>: Frameworks/*.framework, include/ (os cabeçalhos do
# FFmpeg, para o addon), ffexec/ (o fonte do executor), FONTES.txt (de onde
# veio cada parte), licencas/ e este script. A pasta de trabalho guarda o que
# já foi compilado: rodar de novo só refaz o que mudou.
set -euo pipefail

if [ "$#" -ne 3 ]; then
  echo "uso: $0 <pasta-de-trabalho> <pasta-de-saída> aparelho|simulador" >&2
  exit 2
fi
[ "$(uname -s)-$(uname -m)" = Darwin-arm64 ] || { echo "Este script roda no macOS arm64." >&2; exit 2; }
IOS_MINIMO=15.4
case "$3" in
  aparelho) SDK=iphoneos; ALVO=arm64-apple-ios$IOS_MINIMO; PLATAFORMA=IOS; PLIST_PLATAFORMA=iPhoneOS ;;
  simulador) SDK=iphonesimulator; ALVO=arm64-apple-ios$IOS_MINIMO-simulator; PLATAFORMA=IOSSIMULATOR; PLIST_PLATAFORMA=iPhoneSimulator ;;
  *) echo "a fatia é aparelho ou simulador, não $3" >&2; exit 2 ;;
esac
FATIA=$3
# Quantas execuções ao mesmo tempo: o export do Montador roda duas (os
# quadros de um trecho e o encoder), a mixagem de áudio uma por grupo.
COPIAS_FFMPEG=6
COPIAS_FFPROBE=3

mkdir -p "$1" "$2"
WORK=$(cd "$1" && pwd)
OUT=$(cd "$2" && pwd)
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SELF="$HERE/$(basename "${BASH_SOURCE[0]}")"
FFEXEC="$HERE/ffexec"
SRC="$WORK/src"
PREFIX="$WORK/prefix-$FATIA"
JOBS=$(sysctl -n hw.ncpu)
mkdir -p "$SRC" "$PREFIX/lib/pkgconfig"
sha() { shasum -a 256 | cut -d' ' -f1; }

# --- O que entra (nome | origem | versão | commit, ou sha256 de um .tar.gz) --
# As mesmas versões do FFmpeg do Montador para Android e Mac.
FFMPEG="ffmpeg|https://github.com/FFmpeg/FFmpeg.git|n9.0.3|76c070aa057b590b75343e848f8b98b03c496572"
LIBS=(
  "dav1d|https://code.videolan.org/videolan/dav1d.git|1.5.5|6c7bee685677fd997a431302be4fea8ea4017606"
  "lame|https://downloads.sourceforge.net/project/lame/lame/3.100/lame-3.100.tar.gz|3.100|sha256:ddfe36cab873794038ae2c1210557ad34857a4b6bdc515785d1da9e175b1da1e"
  "opus|https://downloads.xiph.org/releases/opus/opus-1.5.2.tar.gz|1.5.2|sha256:65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1"
  "zimg|https://github.com/sekrit-twc/zimg.git|release-3.0.6|f819b14e8f39d1282400b0d9543e8ef73c1b2bbd"
  "freetype|https://gitlab.freedesktop.org/freetype/freetype.git|VER-2-14-3|0a0221a1347e2f1e07c395263540026e9a0aa7c7"
  "harfbuzz|https://github.com/harfbuzz/harfbuzz.git|15.2.0|ed51d202cfd0c29372d3ee056eb0dc715688a410"
  "whisper|https://github.com/ggml-org/whisper.cpp.git|v1.9.6|96ec4d9823e9d0211944172da35f9f29134af990"
)

# --- Ambiente: o clang do Xcode para o iOS e só o que está em $PREFIX --------
SYSROOT=$(xcrun --sdk "$SDK" --show-sdk-path)
CC=$(xcrun --sdk "$SDK" -f clang)
CXX=$(xcrun --sdk "$SDK" -f clang++)
AR=$(xcrun --sdk "$SDK" -f ar)
RANLIB=$(xcrun --sdk "$SDK" -f ranlib)
STRIP=$(xcrun --sdk "$SDK" -f strip)
NM=$(xcrun --sdk "$SDK" -f nm)
export CC CXX AR RANLIB
# O preprocessador do autoconf ($CC -E) só recebe o CPPFLAGS: sem o SDK aqui ele
# não acha o string.h e o LAME troca o memcpy por bcopy.
export CPPFLAGS="-target $ALVO -isysroot $SYSROOT"
export CFLAGS="-target $ALVO -isysroot $SYSROOT -O2"
export CXXFLAGS="$CFLAGS"
export LDFLAGS="-target $ALVO -isysroot $SYSROOT"
export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig"
# O libtool do Homebrew vem com o prefixo g (o libtool da Apple é outro).
export LIBTOOLIZE=glibtoolize
unset PKG_CONFIG_PATH
CMAKE=(cmake -G Ninja -DCMAKE_BUILD_TYPE=Release "-DCMAKE_INSTALL_PREFIX=$PREFIX" -DCMAKE_INSTALL_LIBDIR=lib
  -DCMAKE_SYSTEM_NAME=iOS "-DCMAKE_OSX_SYSROOT=$SDK" -DCMAKE_OSX_ARCHITECTURES=arm64
  "-DCMAKE_OSX_DEPLOYMENT_TARGET=$IOS_MINIMO" -DBUILD_SHARED_LIBS=OFF -DCMAKE_POSITION_INDEPENDENT_CODE=ON
  "-DCMAKE_FIND_ROOT_PATH=$PREFIX" -DCMAKE_POLICY_VERSION_MINIMUM=3.5)
CROSS="$WORK/ios-$FATIA.meson"
cat > "$CROSS" <<MESON
[binaries]
c = ['$CC', '-target', '$ALVO', '-isysroot', '$SYSROOT']
cpp = ['$CXX', '-target', '$ALVO', '-isysroot', '$SYSROOT']
objc = ['$CC', '-target', '$ALVO', '-isysroot', '$SYSROOT']
ar = '$AR'
strip = '$STRIP'
pkg-config = 'pkg-config'

[host_machine]
system = 'darwin'
subsystem = '$([ "$FATIA" = simulador ] && echo ios-simulator || echo ios)'
kernel = 'xnu'
cpu_family = 'aarch64'
cpu = 'arm64'
endian = 'little'

[built-in options]
c_args = ['-O2']
cpp_args = ['-O2']

[properties]
pkg_config_libdir = '$PREFIX/lib/pkgconfig'
MESON
MESON=(env -u CC -u CXX -u AR -u RANLIB -u CFLAGS -u CPPFLAGS -u CXXFLAGS -u LDFLAGS
  meson setup --cross-file "$CROSS" --prefix "$PREFIX" --libdir lib --buildtype release --default-library static
  --wrap-mode nodownload)
AUTOCONF=(--prefix="$PREFIX" --host=aarch64-apple-darwin --disable-shared --enable-static --with-pic --disable-dependency-tracking)

field() { echo "$1" | cut -d'|' -f"$2"; }
log() { echo "[ffmpeg-ios:$FATIA] $*"; }

# Baixa uma parte e confere: git no commit fixo, ou .tar.gz pelo SHA-256.
fetch() {
  local name url ref pin dir got
  name=$(field "$1" 1); url=$(field "$1" 2); ref=$(field "$1" 3); pin=$(field "$1" 4)
  dir="$SRC/$name"
  if [ -f "$dir/.montador-fonte" ] && [ "$(cat "$dir/.montador-fonte")" = "$pin" ]; then return; fi
  rm -rf "$dir" "$dir.tmp"
  log "baixando $name $ref"
  if [[ "$pin" == sha256:* ]]; then
    local file="$SRC/$name.tar.gz"
    curl -fsSL --retry 3 -o "$file" "$url"
    got=$(sha < "$file")
    [ "sha256:$got" = "$pin" ] || { echo "$name: o SHA-256 de $url é $got, esperado ${pin#sha256:}" >&2; exit 1; }
    mkdir -p "$dir.tmp"
    tar -xzf "$file" -C "$dir.tmp" --strip-components 1
    rm -f "$file"
  else
    git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$ref" "$url" "$dir.tmp" 2>/dev/null ||
      { git init --quiet "$dir.tmp" && git -C "$dir.tmp" fetch --quiet --depth 1 "$url" "$pin" && git -C "$dir.tmp" checkout --quiet FETCH_HEAD; }
    got=$(git -C "$dir.tmp" rev-parse HEAD)
    if [ "$got" != "$pin" ]; then
      git -C "$dir.tmp" fetch --quiet --depth 1 origin "$pin" && git -C "$dir.tmp" checkout --quiet FETCH_HEAD
      got=$(git -C "$dir.tmp" rev-parse HEAD)
      [ "$got" = "$pin" ] || { echo "$name: $url $ref está em $got, esperado $pin" >&2; exit 1; }
    fi
    git -C "$dir.tmp" submodule update --quiet --init --recursive
  fi
  echo "$pin" > "$dir.tmp/.montador-fonte"
  mv "$dir.tmp" "$dir"
}

# Compila uma parte uma vez por versão fixada, receita e Xcode (o marcador
# guarda os três) e guarda o texto da licença dela em $PREFIX/licencas.
XCODE=$(xcodebuild -version | tr '\n' ' ')
build() {
  local entry=$1 pin=$2 name mark f
  name=$(field "$entry" 1)
  pin="$pin $(declare -f "build_$name" | sha) $XCODE"
  mark="$PREFIX/.montador-$name"
  if [ -f "$mark" ] && [ "$(cat "$mark")" = "$pin" ]; then log "$name já compilado"; return; fi
  fetch "$entry"
  log "compilando $name"
  ( cd "$SRC/$name"; "build_$name" )
  rm -rf "$PREFIX/licencas/$name"
  mkdir -p "$PREFIX/licencas/$name"
  for f in COPYING COPYING.LGPLv2.1 LICENSE LICENSE.md LICENSE.TXT PATENTS PATENTS.md docs/FTL.TXT; do
    if [ -f "$SRC/$name/$f" ]; then cp "$SRC/$name/$f" "$PREFIX/licencas/$name/"; fi
  done
  [ -n "$(ls "$PREFIX/licencas/$name")" ] || { echo "$name: texto da licença não encontrado" >&2; exit 1; }
  echo "$pin" > "$mark"
}

# O config.sub de 2017 do LAME não conhece aarch64-apple-darwin.
novo_config_sub() {
  local am
  am=$(ls -d "$(brew --prefix automake)"/share/automake-* | head -n1)
  cp "$am/config.sub" "$am/config.guess" .
}

build_dav1d() {
  rm -rf build
  "${MESON[@]}" -Denable_tools=false -Denable_tests=false build
  ninja -C build install
}

build_lame() {
  novo_config_sub
  ./configure "${AUTOCONF[@]}" --disable-frontend
  make -j"$JOBS" && make install
}

build_opus() {
  ./configure "${AUTOCONF[@]}" --disable-doc --disable-extra-programs
  make -j"$JOBS" && make install
}

build_zimg() {
  ./autogen.sh
  ./configure "${AUTOCONF[@]}"
  make -j"$JOBS" && make install
}

build_freetype() {
  rm -rf build
  "${CMAKE[@]}" -S . -B build -DFT_DISABLE_ZLIB=ON -DFT_DISABLE_BZIP2=ON -DFT_DISABLE_PNG=ON \
    -DFT_DISABLE_HARFBUZZ=ON -DFT_DISABLE_BROTLI=ON
  ninja -C build install
}

build_harfbuzz() {
  rm -rf build
  "${MESON[@]}" -Dfreetype=enabled -Dglib=disabled -Dgobject=disabled -Dcairo=disabled -Dchafa=disabled \
    -Dicu=disabled -Dgraphite2=disabled -Dcoretext=disabled -Dtests=disabled -Ddocs=disabled \
    -Dutilities=disabled -Dintrospection=disabled build
  ninja -C build install
}

build_whisper() {
  rm -rf build
  # O Metal (a GPU do iPhone), com os shaders dentro da biblioteca, e o
  # Accelerate (BLAS da Apple) na CPU.
  "${CMAKE[@]}" -S . -B build -DWHISPER_BUILD_EXAMPLES=OFF -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_SERVER=OFF \
    -DGGML_NATIVE=OFF -DGGML_OPENMP=OFF -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON \
    -DGGML_BLAS=ON -DGGML_BLAS_VENDOR=Apple -DGGML_ACCELERATE=ON -DGGML_VULKAN=OFF -DGGML_OPENCL=OFF
  ninja -C build install
  # O whisper.pc de fábrica não lista as partes do ggml nem o que o link
  # estático precisa: o FFmpeg não acharia o whisper.
  local libs="-lwhisper -lggml" lib version
  for lib in cpu blas metal; do
    [ -f "$PREFIX/lib/libggml-$lib.a" ] && libs="$libs -lggml-$lib"
  done
  libs="$libs -lggml-base"
  version=$(sed -n 's/^Version: //p' "$PREFIX/lib/pkgconfig/whisper.pc")
  cat > "$PREFIX/lib/pkgconfig/whisper.pc" <<PC
prefix=$PREFIX
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: whisper
Description: whisper.cpp (estático, para o FFmpeg do Montador)
Version: $version
Libs: -L\${libdir} $libs -lc++ -framework Accelerate -framework Metal -framework Foundation
Cflags: -I\${includedir}
PC
}

# As mudanças do executor no fonte do FFmpeg (ver ffexec/ffexec.h). Cada uma
# confere que o trecho de antes estava lá: um FFmpeg novo que mudou o texto
# para a compilação aqui, e não sai um executor pela metade.
muda_fonte_ffmpeg() {
  cp "$FFEXEC/ffexec.h" "$FFEXEC/ffexec.c" libavutil/
  grep -q '^OBJS = adler32.o' libavutil/Makefile || { echo "libavutil/Makefile mudou" >&2; exit 1; }
  printf '\n# ffexec (build-ffmpeg-ios.sh)\nOBJS += ffexec.o\nHEADERS += ffexec.h\n' >> libavutil/Makefile
  # O protocolo pipe: e o fd: trocam os descritores 0, 1 e 2 pelos da execução.
  local n
  n=$(grep -c '^    c->fd = fd_dup(h, c->fd);$' libavformat/file.c || true)
  [ "$n" = 2 ] || { echo "esperava 2 fd_dup no libavformat/file.c, achei $n" >&2; exit 1; }
  awk '
    /^#include "libavutil\/error.h"$/ { print; print "#include \"libavutil/ffexec.h\""; inc = 1; next }
    /^    c->fd = fd_dup\(h, c->fd\);$/ { print "    c->fd = avpriv_ffexec_fd(c->fd);"; mapped++ }
    { print }
    END { if (!inc || mapped != 2) exit 1 }
  ' libavformat/file.c > libavformat/file.c.novo || { echo "libavformat/file.c mudou" >&2; exit 1; }
  mv libavformat/file.c.novo libavformat/file.c
  # O quadwarp (ffexec/vf_quadwarp.c, LGPL): o transform do clip no export,
  # que no desktop vai pelo perspective (GPL, fora daqui).
  cp "$FFEXEC/vf_quadwarp.c" libavfilter/
  awk '
    { print }
    $0 == "extern const FFFilter ff_vf_rotate;" { print "extern const FFFilter ff_vf_quadwarp;"; n++ }
    END { if (n != 1) exit 1 }
  ' libavfilter/allfilters.c > libavfilter/allfilters.c.novo || { echo "libavfilter/allfilters.c mudou" >&2; exit 1; }
  mv libavfilter/allfilters.c.novo libavfilter/allfilters.c
  grep -qE '^OBJS-\$\(CONFIG_ROTATE_FILTER\) +\+= vf_rotate\.o$' libavfilter/Makefile || { echo "libavfilter/Makefile mudou" >&2; exit 1; }
  printf '\n# ffexec (build-ffmpeg-ios.sh)\nOBJS-$(CONFIG_QUADWARP_FILTER) += vf_quadwarp.o\n' >> libavfilter/Makefile
}

build_ffmpeg() {
  # O fonte volta ao commit: as mudanças abaixo entram de novo a cada compilação.
  git checkout -q -- . && git clean -qfdx -e .montador-fonte
  muda_fonte_ffmpeg
  # O iconv (conversão do texto das legendas, -sub_charenc) vem da libiconv do
  # iOS; o configure acha a função, mas não põe a biblioteca na ligação. Da
  # libavdevice, só a entrada lavfi (os geradores, como o testsrc2 e o
  # anullsrc, como entrada: o engine confere os encoders com eles); nenhuma
  # câmera, microfone ou saída de som.
  ./configure --prefix="$PREFIX" --enable-cross-compile --target-os=darwin --arch=aarch64 \
    --cc="$CC" --cxx="$CXX" --ar="$AR" --ranlib="$RANLIB" --nm="$NM" --strip="$STRIP" --sysroot="$SYSROOT" \
    --extra-cflags="-target $ALVO -I$PREFIX/include" --extra-cxxflags="-target $ALVO" \
    --extra-objcflags="-target $ALVO" --extra-ldflags="-target $ALVO -L$PREFIX/lib" --extra-libs="-lc++ -liconv" \
    --pkg-config=pkg-config --pkg-config-flags=--static --install-name-dir='@rpath' \
    --disable-autodetect --enable-shared --disable-static --enable-pic \
    --disable-doc --disable-ffplay --disable-indevs --enable-indev=lavfi --disable-outdevs --disable-network --disable-debug --disable-stripping \
    --enable-pthreads --enable-zlib --enable-iconv --enable-videotoolbox --enable-audiotoolbox \
    --enable-libdav1d --enable-libmp3lame --enable-libopus --enable-libzimg --enable-libfreetype --enable-libharfbuzz \
    --enable-whisper ||
    { tail -n 80 ffbuild/config.log >&2; exit 1; }
  # Todo pthread_create do FFmpeg (bibliotecas e fftools) passa o contexto da
  # execução para a thread nova. Fora do assembly, que também lê o config.h.
  cat >> config.h <<'H'

/* ffexec (build-ffmpeg-ios.sh): o contexto da execução passa para as threads. */
#ifndef __ASSEMBLER__
#include <pthread.h>
int avpriv_ffexec_pthread_create(pthread_t *, const pthread_attr_t *, void *(*)(void *), void *);
#define pthread_create avpriv_ffexec_pthread_create
#endif
H
  make -j"$JOBS" install-libs install-headers

  # As fftools como objetos (sem ligar executáveis): o main vira ffexec_main e
  # o que é do processo passa a ser da execução (ffexec_fftools.h).
  printf 'print-%%:\n\t@echo $($*)\n' > "$WORK/print.mak"
  local objs_ffmpeg objs_ffprobe extra
  objs_ffmpeg=$(make -s -f Makefile -f "$WORK/print.mak" print-OBJS-ffmpeg)
  objs_ffprobe=$(make -s -f Makefile -f "$WORK/print.mak" print-OBJS-ffprobe)
  extra="-include $FFEXEC/ffexec_fftools.h -Dmain=ffexec_main"
  # shellcheck disable=SC2086
  make -j"$JOBS" "CFLAGS-ffmpeg=$extra" "CFLAGS-ffprobe=$extra" $objs_ffmpeg $objs_ffprobe
  # Toda thread do próprio FFmpeg passa pelo executor: só o ffexec.o chama o
  # pthread_create de verdade. (O dav1d, estático dentro da libavcodec, cria as
  # dele direto: o log delas, sem a execução, cai no log do app.) Conferido aqui,
  # onde estão os objetos; falhou, o FFmpeg não fica marcado como compilado.
  local diretos
  diretos=$(find . -name '*.o' ! -path './libavutil/ffexec.o' -exec "$NM" -A -u {} + | grep -E '[: ]_pthread_create$' || true)
  [ -z "$diretos" ] || { printf 'o FFmpeg ainda chama o pthread_create direto:\n%s\n' "$diretos" >&2; exit 1; }
  "$NM" -A -u libavutil/ffexec.o | grep -qE '[: ]_pthread_create$' || { echo "a conferência do pthread_create não acha nem o do ffexec.o" >&2; exit 1; }
  mkdir -p "$PREFIX/fftools"
  echo "$objs_ffmpeg" > "$PREFIX/fftools/ffmpeg.objs"
  echo "$objs_ffprobe" > "$PREFIX/fftools/ffprobe.objs"
  make -s -f Makefile -f "$WORK/print.mak" print-EXTRALIBS print-EXTRALIBS-ffmpeg print-EXTRALIBS-ffprobe \
    | tr '\n' ' ' > "$PREFIX/fftools/extralibs"
  # Os objetos vão junto no cache (a ligação das cópias é refeita sempre).
  tar -cf "$PREFIX/fftools/objs.tar" $objs_ffmpeg $objs_ffprobe
  grep -E '^#define (CONFIG_GPL|CONFIG_VERSION3|CONFIG_NONFREE|FFMPEG_LICENSE)' config.h > "$PREFIX/fftools/licenca.h"
  cp COPYING.LGPLv2.1 "$PREFIX/fftools/"
}

for entry in "${LIBS[@]}"; do
  build "$entry" "$(field "$entry" 4)"
done
# O FFmpeg é refeito quando qualquer parte ou o executor muda.
build "$FFMPEG" "$({ printf '%s\n' "${LIBS[@]}" "$FFMPEG"; declare -f; cat "$FFEXEC"/ffexec.h "$FFEXEC"/ffexec.c "$FFEXEC"/ffexec_fftools.h "$FFEXEC"/vf_quadwarp.c; } | sha)"

# --- Frameworks -------------------------------------------------------------
log "montando os frameworks"
FW="$OUT/Frameworks"
rm -rf "$FW" "$OUT/include" "$OUT/ffexec" "$OUT/licencas"
mkdir -p "$FW"
FFVERSAO=$(field "$FFMPEG" 3); FFVERSAO=${FFVERSAO#n}

plist() { # <framework> <nome>
  cat > "$1/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>$2</string>
  <key>CFBundleIdentifier</key><string>io.github.thukao.terceiros.$2</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>$2</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>$FFVERSAO</string>
  <key>CFBundleVersion</key><string>$FFVERSAO</string>
  <key>CFBundleSupportedPlatforms</key><array><string>$PLIST_PLATAFORMA</string></array>
  <key>MinimumOSVersion</key><string>$IOS_MINIMO</string>
</dict>
</plist>
PLIST
  plutil -lint "$1/Info.plist" > /dev/null
}

FFLIBS="avutil swresample swscale avcodec avformat avfilter avdevice"
for l in $FFLIBS; do
  src=$(ls "$PREFIX"/lib/lib$l.[0-9]*.dylib | awk 'length < min || !min {min = length; s = $0} END {print s}')
  [ -f "$src" ] || { echo "não achei a lib$l.<versão>.dylib em $PREFIX/lib" >&2; exit 1; }
  d="$FW/lib$l.framework"
  mkdir -p "$d"
  cp "$src" "$d/lib$l"
  install_name_tool -id "@rpath/lib$l.framework/lib$l" "$d/lib$l"
  for dep in $(xcrun otool -L "$d/lib$l" | awk 'NR > 1 && $1 ~ /^@rpath\/lib[a-z]+\.[0-9]+\.dylib$/ {print $1}'); do
    base=${dep#@rpath/}; base=${base%%.*}
    install_name_tool -change "$dep" "@rpath/$base.framework/$base" "$d/lib$l"
  done
  plist "$d" "lib$l"
done

# As cópias das fftools.
TMP="$WORK/copias-$FATIA"
rm -rf "$TMP" && mkdir -p "$TMP"
tar -C "$TMP" -xf "$PREFIX/fftools/objs.tar"
# shellcheck disable=SC2086
"$CC" $CFLAGS -I"$PREFIX/include" -c "$FFEXEC/copia.c" -o "$TMP/copia.o"
EXTRALIBS=$(cat "$PREFIX/fftools/extralibs")
# O resman das fftools descompacta o CSS e o HTML do -print_graphs com o zlib,
# que fica nas extralibs das bibliotecas e não nas das fftools: o do sistema.
EXTRALIBS="$EXTRALIBS -lz"
FRAMEWORKS=()
for l in $FFLIBS; do FRAMEWORKS+=(-framework "lib$l"); done
liga_copia() { # <nome> <lista de objetos>
  local nome=$1 d="$FW/$1.framework"
  mkdir -p "$d"
  # shellcheck disable=SC2086
  "$CC" $LDFLAGS -dynamiclib -o "$d/$nome" -install_name "@rpath/$nome.framework/$nome" \
    -Wl,-exported_symbol,_ffexec_copia_executar -Wl,-exported_symbol,_ffexec_copia_restaurar -Wl,-dead_strip_dylibs \
    "$TMP/copia.o" $(cd "$TMP" && for o in $2; do echo "$TMP/$o"; done) -F"$FW" "${FRAMEWORKS[@]}" $EXTRALIBS
  plist "$d" "$nome"
}
for i in $(seq 1 "$COPIAS_FFMPEG"); do liga_copia "FFmpegExec$i" "$(cat "$PREFIX/fftools/ffmpeg.objs")"; done
for i in $(seq 1 "$COPIAS_FFPROBE"); do liga_copia "FFprobeExec$i" "$(cat "$PREFIX/fftools/ffprobe.objs")"; done

# --- Conferência ------------------------------------------------------------
log "conferindo"
# LGPL 2.1 ou mais nova, sem nada GPL, versão 3 ou não livre.
lic=$(cat "$PREFIX/fftools/licenca.h")
for want in '#define CONFIG_GPL 0' '#define CONFIG_VERSION3 0' '#define CONFIG_NONFREE 0' '#define FFMPEG_LICENSE "LGPL version 2.1 or later"'; do
  grep -qxF "$want" <<< "$lic" || { echo "o FFmpeg não saiu LGPL 2.1: falta '$want' no config.h"$'\n'"$lic" >&2; exit 1; }
done
# Os encoders, decoders e filtros pela tabela de símbolos de antes do strip
# (os ff_* são locais). Em variável antes do grep: com pipefail, um grep -q que
# acha e sai cedo mataria o nm por SIGPIPE.
check_syms() { # <lib> <tem|não-tem> <símbolos...>
  local lib=$1 mode=$2 syms sym
  shift 2
  syms=$("$NM" "$PREFIX/lib/lib$lib.dylib")
  for sym in "$@"; do
    if grep -qE " _$sym\$" <<< "$syms"; then
      [ "$mode" = tem ] || { echo "a lib$lib tem $sym, que é GPL" >&2; exit 1; }
    else
      [ "$mode" = "não-tem" ] || { echo "falta $sym na lib$lib" >&2; exit 1; }
    fi
  done
}
check_syms avcodec tem ff_h264_videotoolbox_encoder ff_hevc_videotoolbox_encoder ff_aac_at_encoder \
  ff_libdav1d_decoder ff_libmp3lame_encoder ff_libopus_encoder ff_h264_decoder ff_hevc_decoder ff_aac_encoder
check_syms avfilter tem ff_af_whisper ff_vf_zscale ff_vf_drawtext ff_vf_overlay ff_af_silencedetect ff_vf_scdet ff_vf_lut3d ff_vf_quadwarp
check_syms avfilter não-tem ff_vf_perspective ff_vf_hqdn3d ff_vf_eq ff_vf_delogo ff_vf_boxblur ff_vf_smartblur ff_vf_cropdetect
check_syms avdevice tem ff_lavfi_demuxer
check_syms avdevice não-tem ff_avfoundation_demuxer ff_audiotoolbox_muxer
# Os ganchos do executor: exportados pela libavutil e usados pelas outras.
exp=$("$NM" -gU "$FW/libavutil.framework/libavutil")
for sym in avpriv_ffexec_pthread_create avpriv_ffexec_fd avpriv_ffexec_install_log avpriv_ffexec_cancel avpriv_ffexec_stdout avpriv_ffexec_exit; do
  grep -qE " _$sym\$" <<< "$exp" || { echo "a libavutil não exporta $sym" >&2; exit 1; }
done
und=$("$NM" -u "$FW/libavformat.framework/libavformat")
grep -qx '_avpriv_ffexec_fd' <<< "$und" || { echo "o libavformat não usa o avpriv_ffexec_fd (o pipe: sem a mudança)" >&2; exit 1; }
und=$("$NM" -u "$FW/libavcodec.framework/libavcodec")
grep -qx '_avpriv_ffexec_pthread_create' <<< "$und" || { echo "o libavcodec cria threads sem o avpriv_ffexec_pthread_create" >&2; exit 1; }

ours=" "
for d in "$FW"/*.framework; do ours="$ours$(basename "$d" .framework) "; done
for d in "$FW"/*.framework; do
  nome=$(basename "$d" .framework)
  bin="$d/$nome"
  info=$(lipo -info "$bin")
  grep -q 'Non-fat file' <<< "$info" && grep -q 'arm64$' <<< "$info" || { echo "$nome não é só arm64: $info" >&2; exit 1; }
  build=$(xcrun vtool -show-build "$bin")
  grep -q "platform $PLATAFORMA\$" <<< "$build" || { echo "$nome não é da plataforma $PLATAFORMA:"$'\n'"$build" >&2; exit 1; }
  minos=$(awk '$1=="minos" {print $2}' <<< "$build")
  menor=$(printf '%s\n%s\n' "$minos" "$IOS_MINIMO" | sort -V | head -n1)
  [ -n "$minos" ] && [ "$menor" = "$minos" ] || { echo "$nome pede o iOS ${minos:-?}, mais que o $IOS_MINIMO" >&2; exit 1; }
  # Só bibliotecas do sistema e os frameworks desta saída.
  idline=$(xcrun otool -D "$bin" | tail -n 1)
  [ "$idline" = "@rpath/$nome.framework/$nome" ] || { echo "$nome tem o id $idline" >&2; exit 1; }
  for dep in $(xcrun otool -L "$bin" | awk 'NR > 2 {print $1}'); do
    case "$dep" in
      /usr/lib/*|/System/Library/*) ;;
      @rpath/*.framework/*)
        dn=${dep#@rpath/}; dn=${dn%%.framework/*}
        case "$ours" in *" $dn "*) ;; *) echo "$nome depende de $dep, que não está na saída" >&2; exit 1 ;; esac ;;
      *) echo "$nome depende de $dep" >&2; exit 1 ;;
    esac
  done
done
# Cada cópia: só os dois símbolos do executor exportados, e nenhum segmento
# com dados graváveis além do __DATA (que o copia.c restaura).
for d in "$FW"/FF*Exec*.framework; do
  nome=$(basename "$d" .framework)
  exp=$("$NM" -gU "$d/$nome" | awk '{print $NF}' | sort | tr '\n' ' ')
  [ "$exp" = "_ffexec_copia_executar _ffexec_copia_restaurar " ] || { echo "$nome exporta: $exp" >&2; exit 1; }
  segs=$(xcrun otool -l "$d/$nome" | awk '$1=="segname" {print $2}' | sort -u | tr '\n' ' ')
  [ "$segs" = "__DATA __DATA_CONST __LINKEDIT __TEXT " ] || { echo "$nome tem os segmentos: $segs" >&2; exit 1; }
done

# Sem os símbolos locais (os exportados ficam).
for d in "$FW"/*.framework; do "$STRIP" -x "$d/$(basename "$d" .framework)"; done

mkdir -p "$OUT/include" "$OUT/ffexec"
cp -R "$PREFIX/include/libavutil" "$OUT/include/"
cp "$FFEXEC"/*.c "$FFEXEC"/*.h "$OUT/ffexec/"
mkdir -p "$OUT/licencas/ffmpeg"
cp "$PREFIX/fftools/COPYING.LGPLv2.1" "$OUT/licencas/ffmpeg/"
for d in "$PREFIX"/licencas/*; do cp -R "$d" "$OUT/licencas/"; done
cp "$SELF" "$OUT/build-ffmpeg-ios.sh"
{
  echo "FFmpeg do Montador para iOS ($FATIA, arm64, iOS $IOS_MINIMO ou mais novo), compilado pelo"
  echo "build-ffmpeg-ios.sh desta pasta com $XCODE, sem --enable-gpl: o conjunto é"
  echo "distribuído sob a LGPL versão 2.1 ou mais nova (licencas/ffmpeg/COPYING.LGPLv2.1)."
  echo "O fonte de cada parte é o commit (ou o arquivo, pelo SHA-256) abaixo; as opções de"
  echo "compilação e as mudanças no fonte do FFmpeg (o executor ffexec, na pasta ffexec/)"
  echo "estão no build-ffmpeg-ios.sh. Os frameworks das bibliotecas do FFmpeg podem ser"
  echo "trocados por outros compilados do mesmo fonte."
  echo
  for entry in "$FFMPEG" "${LIBS[@]}"; do
    echo "$(field "$entry" 1) $(field "$entry" 3): $(field "$entry" 2) $(field "$entry" 4)"
  done
} > "$OUT/FONTES.txt"
log "pronto em $OUT"
du -sh "$FW"/*.framework
