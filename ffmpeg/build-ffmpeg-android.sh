#!/usr/bin/env bash
# FFmpeg do Montador para Android (arm64-v8a, Android 10 ou mais novo).
#
#   ffmpeg/build-ffmpeg-android.sh <pasta-de-trabalho> <pasta-de-saída>
#
# Compila do fonte, cada parte num commit fixo e conferido, as bibliotecas que
# o engine do Montador usa (x264, x265, SVT-AV1, VP9, dav1d, MP3, Opus, zimg,
# FreeType, HarfBuzz e whisper.cpp) e o FFmpeg com elas, o MediaCodec (o chip
# de vídeo do aparelho, pela API do NDK) e o filtro whisper. As partes
# externas entram estáticas nas bibliotecas do FFmpeg (libavcodec.so e as
# outras), e o ffmpeg e o ffprobe são executáveis pequenos que as usam: dois
# executáveis estáticos dariam o dobro do tamanho no APK.
#
# Roda no Linux x86_64, com o NDK do Android em $ANDROID_NDK_HOME e as
# ferramentas de build: apt install cmake meson ninja-build pkg-config autoconf automake libtool
#
# Sai em <pasta-de-saída>: bin/ffmpeg, bin/ffprobe, lib/*.so, FONTES.txt (de
# onde veio cada parte, para a GPL), licencas/ (o texto da licença de cada
# uma) e este script. A pasta de trabalho guarda o que já foi compilado:
# rodar de novo só refaz o que mudou.
set -euo pipefail

if [ "$#" -ne 2 ]; then
  echo "uso: $0 <pasta-de-trabalho> <pasta-de-saída>" >&2
  exit 2
fi
[ "$(uname -s)-$(uname -m)" = Linux-x86_64 ] || { echo "Este script roda no Linux x86_64." >&2; exit 2; }
NDK=${ANDROID_NDK_HOME:?defina ANDROID_NDK_HOME com a pasta do NDK}

mkdir -p "$1" "$2"
WORK=$(cd "$1" && pwd)
OUT=$(cd "$2" && pwd)
API=29 # Android 10
ABI=arm64-v8a
TRIPLE=aarch64-linux-android
SRC="$WORK/src"
PREFIX="$WORK/prefix-$ABI"
JOBS=$(nproc)
mkdir -p "$SRC" "$PREFIX/lib/pkgconfig"

# --- O que entra (nome | origem | versão | commit, ou sha256 de um .tar.gz) --
# As mesmas versões do FFmpeg do Montador para Mac. Mudou uma linha daqui: só
# aquela parte e o FFmpeg compilam de novo (ver build()).
FFMPEG="ffmpeg|https://github.com/FFmpeg/FFmpeg.git|n9.0.3|76c070aa057b590b75343e848f8b98b03c496572"
LIBS=(
  "x264|https://code.videolan.org/videolan/x264.git|stable|b35605ace3ddf7c1a5d67a2eb553f034aef41d55"
  "x265|https://bitbucket.org/multicoreware/x265_git.git|4.2|e444744c03978c1fb4e037168967020cf2648427"
  "svtav1|https://gitlab.com/AOMediaCodec/SVT-AV1.git|v4.2.0|9292ec8e32bce26f781f277ec8739b53426c4300"
  "libvpx|https://github.com/webmproject/libvpx.git|v1.17.0|6df3ec34557879fff673706f4a1d9fbd0f3a6f0e"
  "dav1d|https://code.videolan.org/videolan/dav1d.git|1.5.5|6c7bee685677fd997a431302be4fea8ea4017606"
  "lame|https://downloads.sourceforge.net/project/lame/lame/3.100/lame-3.100.tar.gz|3.100|sha256:ddfe36cab873794038ae2c1210557ad34857a4b6bdc515785d1da9e175b1da1e"
  "opus|https://downloads.xiph.org/releases/opus/opus-1.5.2.tar.gz|1.5.2|sha256:65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1"
  "zimg|https://github.com/sekrit-twc/zimg.git|release-3.0.6|f819b14e8f39d1282400b0d9543e8ef73c1b2bbd"
  "freetype|https://gitlab.freedesktop.org/freetype/freetype.git|VER-2-14-3|0a0221a1347e2f1e07c395263540026e9a0aa7c7"
  "harfbuzz|https://github.com/harfbuzz/harfbuzz.git|15.2.0|ed51d202cfd0c29372d3ee056eb0dc715688a410"
  "whisper|https://github.com/ggml-org/whisper.cpp.git|v1.9.6|96ec4d9823e9d0211944172da35f9f29134af990"
)

# --- Ambiente: o compilador do NDK e só o que está em $PREFIX ----------------
TC="$NDK/toolchains/llvm/prebuilt/linux-x86_64"
SYSROOT="$TC/sysroot"
READELF="$TC/bin/llvm-readelf"
[ -x "$TC/bin/${TRIPLE}${API}-clang" ] || { echo "NDK sem o clang de $TRIPLE$API em $TC" >&2; exit 2; }
export CC="$TC/bin/${TRIPLE}${API}-clang"
export CXX="$TC/bin/${TRIPLE}${API}-clang++"
export AS="$CC"
export AR="$TC/bin/llvm-ar" NM="$TC/bin/llvm-nm" RANLIB="$TC/bin/llvm-ranlib" STRIP="$TC/bin/llvm-strip"
export LD="$TC/bin/ld.lld"
# Há partes que chamam as ferramentas do LLVM pelo nome (o SVT-AV1 chama o llvm-ar).
export PATH="$TC/bin:$PATH"
# Tudo com -fPIC: as partes entram nas bibliotecas compartilhadas do FFmpeg.
# Páginas de 16 KB: o Android 15 em diante pode usá-las, e o Google Play exige.
export CFLAGS="-O2 -fPIC"
export CXXFLAGS="$CFLAGS"
export LDFLAGS="-Wl,-z,max-page-size=16384"
export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig"
unset PKG_CONFIG_PATH
CMAKE=(cmake -G Ninja -DCMAKE_BUILD_TYPE=Release "-DCMAKE_INSTALL_PREFIX=$PREFIX" -DCMAKE_INSTALL_LIBDIR=lib
  "-DCMAKE_TOOLCHAIN_FILE=$NDK/build/cmake/android.toolchain.cmake" "-DANDROID_ABI=$ABI" "-DANDROID_PLATFORM=android-$API"
  -DANDROID_STL=c++_static -DBUILD_SHARED_LIBS=OFF -DCMAKE_POSITION_INDEPENDENT_CODE=ON
  "-DCMAKE_FIND_ROOT_PATH=$PREFIX" -DCMAKE_POLICY_VERSION_MINIMUM=3.5)
# O meson recebe o compilador pelo arquivo de cross; as variáveis de ambiente
# acima seriam tomadas como o compilador da máquina que compila.
CROSS="$WORK/android-$ABI.meson"
cat > "$CROSS" <<MESON
[binaries]
c = '$CC'
cpp = '$CXX'
ar = '$AR'
strip = '$STRIP'
pkg-config = 'pkg-config'

[host_machine]
system = 'android'
cpu_family = 'aarch64'
cpu = 'armv8-a'
endian = 'little'

[built-in options]
c_args = ['-O2', '-fPIC']
cpp_args = ['-O2', '-fPIC']
c_link_args = ['-Wl,-z,max-page-size=16384']
cpp_link_args = ['-Wl,-z,max-page-size=16384']

[properties]
pkg_config_libdir = '$PREFIX/lib/pkgconfig'
MESON
MESON=(env -u CC -u CXX -u AS -u AR -u NM -u RANLIB -u STRIP -u LD -u CFLAGS -u CXXFLAGS -u LDFLAGS
  meson setup --cross-file "$CROSS" --prefix "$PREFIX" --libdir lib --buildtype release --default-library static
  -Db_staticpic=true --wrap-mode nodownload)
AUTOCONF=(--prefix="$PREFIX" --host="$TRIPLE" --disable-shared --enable-static --with-pic --disable-dependency-tracking)

field() { echo "$1" | cut -d'|' -f"$2"; }
log() { echo "[ffmpeg-android] $*"; }

# Baixa uma parte e confere: git no commit fixo, ou .tar.gz pelo SHA-256.
fetch() {
  local name url ref pin dir
  name=$(field "$1" 1); url=$(field "$1" 2); ref=$(field "$1" 3); pin=$(field "$1" 4)
  dir="$SRC/$name"
  if [ -f "$dir/.montador-fonte" ] && [ "$(cat "$dir/.montador-fonte")" = "$pin" ]; then return; fi
  rm -rf "$dir" "$dir.tmp"
  log "baixando $name $ref"
  if [[ "$pin" == sha256:* ]]; then
    local file="$SRC/$name.tar.gz"
    curl -fsSL --retry 3 -o "$file" "$url"
    local got
    got=$(sha256sum "$file" | cut -d' ' -f1)
    if [ "sha256:$got" != "$pin" ]; then
      echo "$name: o SHA-256 de $url é $got, esperado ${pin#sha256:}" >&2
      exit 1
    fi
    mkdir -p "$dir.tmp"
    tar -xzf "$file" -C "$dir.tmp" --strip-components 1
    rm -f "$file"
  else
    git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$ref" "$url" "$dir.tmp" 2>/dev/null ||
      { git init --quiet "$dir.tmp" && git -C "$dir.tmp" fetch --quiet --depth 1 "$url" "$pin" && git -C "$dir.tmp" checkout --quiet FETCH_HEAD; }
    local got
    got=$(git -C "$dir.tmp" rev-parse HEAD)
    if [ "$got" != "$pin" ]; then
      # A versão andou (um ramo como o stable do x264): busca o commit fixo.
      git -C "$dir.tmp" fetch --quiet --depth 1 origin "$pin" && git -C "$dir.tmp" checkout --quiet FETCH_HEAD
      got=$(git -C "$dir.tmp" rev-parse HEAD)
      [ "$got" = "$pin" ] || { echo "$name: $url $ref está em $got, esperado $pin" >&2; exit 1; }
    fi
    git -C "$dir.tmp" submodule update --quiet --init --recursive
  fi
  echo "$pin" > "$dir.tmp/.montador-fonte"
  mv "$dir.tmp" "$dir"
}

# Compila uma parte uma vez por versão fixada, receita e NDK (o marcador guarda
# os três: a função build_<nome> entra pelo hash) e guarda o texto da licença
# dela em $PREFIX/licencas, que o cache leva junto.
build() {
  local entry=$1 pin=$2
  local name
  name=$(field "$entry" 1)
  pin="$pin $(declare -f "build_$name" | sha256sum | cut -d' ' -f1) ndk:$(basename "$NDK")"
  local mark="$PREFIX/.montador-$name"
  if [ -f "$mark" ] && [ "$(cat "$mark")" = "$pin" ]; then log "$name já compilado"; return; fi
  fetch "$entry"
  log "compilando $name"
  ( cd "$SRC/$name"; "build_$name" )
  rm -rf "$PREFIX/licencas/$name"
  mkdir -p "$PREFIX/licencas/$name"
  local f
  for f in COPYING COPYING.GPLv3 COPYING.LGPLv2.1 LICENSE LICENSE.md LICENSE.TXT PATENTS PATENTS.md docs/FTL.TXT docs/GPLv2.TXT; do
    if [ -f "$SRC/$name/$f" ]; then cp "$SRC/$name/$f" "$PREFIX/licencas/$name/"; fi
  done
  [ -n "$(ls "$PREFIX/licencas/$name")" ] || { echo "$name: texto da licença não encontrado" >&2; exit 1; }
  echo "$pin" > "$mark"
}

build_x264() {
  ./configure --prefix="$PREFIX" --host="$TRIPLE" --cross-prefix="$TC/bin/llvm-" --sysroot="$SYSROOT" \
    --enable-static --enable-pic --disable-cli \
    --disable-lavf --disable-swscale --disable-ffms --disable-gpac --disable-lsmash \
    --extra-cflags="$CFLAGS" --extra-ldflags="$LDFLAGS"
  make -j"$JOBS" && make install
}

build_x265() {
  # 8 e 10 bits num libx265.a só (o "multilib" do x265), como no Windows e no
  # Mac: o export HDR sai em HEVC de 10 bits. Primeiro o de 10 bits, sem a API
  # pública; o de 8 bits o encontra pelo LINKED_10BIT e o llvm-ar junta os dois.
  #
  # Sem o toolchain do NDK: o x265 monta o assembly chamando o
  # CMAKE_CXX_COMPILER direto, e o do toolchain é o clang++ puro (o alvo vai
  # em outra variável), que monta para x86. O clang++ do NDK com a API no
  # nome já leva o --target do Android. O dotprod e o i8mm são escolhidos em
  # tempo de execução (getauxval): os Cortex-A53 não os têm; SVE fica fora.
  local cmake=(cmake -G Ninja -DCMAKE_BUILD_TYPE=Release "-DCMAKE_INSTALL_PREFIX=$PREFIX" -DCMAKE_INSTALL_LIBDIR=lib
    -DCMAKE_SYSTEM_NAME=Linux -DCMAKE_SYSTEM_PROCESSOR=aarch64 "-DCMAKE_C_COMPILER=$CC" "-DCMAKE_CXX_COMPILER=$CXX"
    "-DCMAKE_AR=$AR" "-DCMAKE_RANLIB=$RANLIB" -DCMAKE_POLICY_VERSION_MINIMUM=3.5)
  local opts=(-DENABLE_SHARED=OFF -DENABLE_CLI=OFF -DENABLE_PIC=ON -DENABLE_LIBNUMA=OFF
    -DAARCH64_RUNTIME_CPU_DETECT=ON -DENABLE_SVE=OFF -DENABLE_SVE2=OFF)
  rm -rf build build-10
  "${cmake[@]}" -S source -B build-10 "${opts[@]}" -DHIGH_BIT_DEPTH=ON -DEXPORT_C_API=OFF
  ninja -C build-10
  mkdir -p build
  cp build-10/libx265.a build/libx265_main10.a
  "${cmake[@]}" -S source -B build "${opts[@]}" -DEXTRA_LIB=x265_main10.a -DEXTRA_LINK_FLAGS=-L. -DLINKED_10BIT=ON
  ninja -C build install
  rm -f "$PREFIX/lib/libx265.a"
  printf 'CREATE %s\nADDLIB build/libx265.a\nADDLIB build/libx265_main10.a\nSAVE\nEND\n' "$PREFIX/lib/libx265.a" | "$AR" -M
  # O x265.pc de fábrica copia as bibliotecas implícitas do clang++ do NDK
  # (-lc++, -l:libunwind.a) num formato que o link não aceita
  # ("-l-l:libunwind.a"), e o FFmpeg não acha o x265. O C++ entra estático.
  sed -i 's/^Libs.private:.*/Libs.private: -lc++_static -lc++abi -lm -ldl/' "$PREFIX/lib/pkgconfig/x265.pc"
  grep -q '^Libs.private: -lc++_static -lc++abi -lm -ldl$' "$PREFIX/lib/pkgconfig/x265.pc"
}

build_svtav1() {
  rm -rf build
  "${CMAKE[@]}" -S . -B build -DBUILD_APPS=OFF -DBUILD_TESTING=OFF -DSVT_AV1_LTO=OFF -DENABLE_SVE=OFF -DENABLE_SVE2=OFF
  ninja -C build install
}

build_libvpx() {
  # O AS é o clang do NDK: o configure do libvpx põe o -c (o NDK não tem o as do GNU).
  ./configure --prefix="$PREFIX" --target=arm64-android-gcc --enable-static --disable-shared --enable-pic \
    --disable-examples --disable-tools --disable-docs --disable-unit-tests --extra-cflags="$CFLAGS"
  make -j"$JOBS" && make install
}

build_dav1d() {
  rm -rf build
  "${MESON[@]}" -Denable_tools=false -Denable_tests=false build
  ninja -C build install
}

build_lame() {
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
  # Sem as bibliotecas opcionais: nada além do NDK entra.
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
  # ARMv8.0 com NEON, sem dotprod: os celulares de entrada (Cortex-A53) não
  # têm as extensões do ARMv8.2, e uma instrução que falta derruba o processo.
  "${CMAKE[@]}" -S . -B build -DWHISPER_BUILD_EXAMPLES=OFF -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_SERVER=OFF \
    -DGGML_NATIVE=OFF -DGGML_OPENMP=OFF -DGGML_BLAS=OFF -DGGML_METAL=OFF -DGGML_VULKAN=OFF -DGGML_OPENCL=OFF \
    -DGGML_CPU_ARM_ARCH=armv8-a
  ninja -C build install
  # O whisper.pc de fábrica não lista as partes do ggml nem o C++ que o link
  # estático precisa: o FFmpeg não acharia o whisper.
  local libs="-lwhisper -lggml" lib
  for lib in cpu; do
    [ -f "$PREFIX/lib/libggml-$lib.a" ] && libs="$libs -lggml-$lib"
  done
  libs="$libs -lggml-base"
  local version
  version=$(sed -n 's/^Version: //p' "$PREFIX/lib/pkgconfig/whisper.pc")
  cat > "$PREFIX/lib/pkgconfig/whisper.pc" <<PC
prefix=$PREFIX
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: whisper
Description: whisper.cpp (estático, para o FFmpeg do Montador)
Version: $version
Libs: -L\${libdir} $libs -lc++_static -lc++abi
Cflags: -I\${includedir}
PC
}

build_ffmpeg() {
  # No Android, a pthread e o rt estão na libc: um .pc que ainda pede -lpthread
  # ou -lrt (o NDK não os tem) acha estas bibliotecas vazias.
  "$AR" rcs "$PREFIX/lib/libpthread.a"
  "$AR" rcs "$PREFIX/lib/librt.a"
  # O C++ entra estático (-lc++_static -lc++abi, abaixo). Um -lc++ ou -lstdc++
  # vindo de um .pc puxaria uma libc++ compartilhada que o app não leva.
  local pc
  for pc in "$PREFIX"/lib/pkgconfig/*.pc; do
    sed -i -E 's/ -l(c|std[c])[+][+]( |$)/\2/g; s/ -l(c|std[c])[+][+]( |$)/\2/g' "$pc"
  done
  # As bibliotecas do FFmpeg saem sem versão no nome (o configure faz isso no
  # Android): o APK só leva arquivos lib*.so. O ffmpeg e o ffprobe as acham na
  # própria pasta ($ORIGIN), que no app é a pasta das bibliotecas nativas. O
  # $ORIGIN vai num arquivo de resposta do clang (@arquivo), lido sem passar
  # por shell nem make: escrito direto na opção, o eval do configure o apagava.
  printf '%s\n' '-Wl,-rpath,$ORIGIN' > "$PREFIX/rpath-origin.rsp"
  ./configure --prefix="$PREFIX" --target-os=android --arch=aarch64 --cpu=armv8-a --enable-cross-compile \
    --cc="$CC" --cxx="$CXX" --ar="$AR" --nm="$NM" --ranlib="$RANLIB" --strip="$STRIP" \
    --pkg-config=pkg-config --pkg-config-flags=--static \
    --extra-cflags="-I$PREFIX/include $CFLAGS" \
    --extra-ldflags="-L$PREFIX/lib $LDFLAGS" --extra-ldexeflags="@$PREFIX/rpath-origin.rsp" \
    --extra-libs="-lc++_static -lc++abi -lm" \
    --enable-gpl --enable-version3 --disable-autodetect --enable-shared --disable-static --enable-pic \
    --disable-doc --disable-ffplay --disable-debug --disable-stripping \
    --enable-pthreads --enable-zlib --enable-iconv --enable-jni --enable-mediacodec --disable-indev=android_camera \
    --enable-libx264 --enable-libx265 --enable-libsvtav1 --enable-libvpx --enable-libdav1d \
    --enable-libmp3lame --enable-libopus --enable-libzimg --enable-libfreetype --enable-libharfbuzz --enable-whisper ||
    { tail -n 80 ffbuild/config.log >&2; exit 1; }
  make -j"$JOBS" && make install
}

for entry in "${LIBS[@]}"; do
  build "$entry" "$(field "$entry" 4)"
done
# O FFmpeg é refeito quando qualquer parte muda de versão ou de receita.
build "$FFMPEG" "$({ printf '%s\n' "${LIBS[@]}" "$FFMPEG"; declare -f; } | sha256sum | cut -d' ' -f1)"

# --- Conferência ------------------------------------------------------------
log "conferindo"
# Os encoders, decoders e filtros estão nas bibliotecas: confere pela tabela de
# símbolos antes do strip (os ff_* são locais e saem nele; por isso o
# --disable-stripping no configure: o make install tiraria). A saída vai para
# uma variável antes do grep: com pipefail, um grep -q que acha e sai cedo
# mataria o readelf por SIGPIPE. O binário só roda no aparelho; lá o
# conferir-aparelho.sh confere de verdade.
check_syms() {
  local lib=$1; shift
  local syms sym
  syms=$("$READELF" -sW "$PREFIX/lib/$lib")
  for sym in "$@"; do
    grep -qE " $sym\$" <<< "$syms" || { echo "falta $sym na $lib" >&2; exit 1; }
  done
}
check_syms libavcodec.so ff_libx264_encoder ff_libx265_encoder ff_libsvtav1_encoder ff_libvpx_vp9_encoder \
  ff_libmp3lame_encoder ff_libopus_encoder ff_h264_mediacodec_encoder ff_hevc_mediacodec_encoder ff_libdav1d_decoder
check_syms libavfilter.so ff_af_whisper ff_vf_zscale ff_vf_drawtext

rm -rf "$OUT/bin" "$OUT/lib" "$OUT/licencas"
mkdir -p "$OUT/bin" "$OUT/lib"
cp "$PREFIX/bin/ffmpeg" "$PREFIX/bin/ffprobe" "$OUT/bin/"
for lib in avcodec avdevice avfilter avformat avutil postproc swresample swscale; do
  if [ -f "$PREFIX/lib/lib$lib.so" ]; then cp "$PREFIX/lib/lib$lib.so" "$OUT/lib/"; fi
done
"$STRIP" --strip-unneeded "$OUT"/bin/* "$OUT"/lib/*.so

# Só bibliotecas do próprio Android (as públicas do NDK) e as do FFmpeg; sem
# TEXTREL (o Android recusa); segmentos alinhados a 16 KB; AArch64.
SYSTEM_LIBS="libc.so libm.so libdl.so liblog.so libz.so libmediandk.so libandroid.so libnativewindow.so"
ours=$(cd "$OUT/lib" && ls | tr '\n' ' ')
for f in "$OUT"/bin/* "$OUT"/lib/*.so; do
  name=$(basename "$f")
  dyn=$("$READELF" -d "$f")
  needed=$(sed -nE 's/.*Shared library: \[([^]]+)\].*/\1/p' <<< "$dyn")
  for n in $needed; do
    case " $SYSTEM_LIBS $ours " in
      *" $n "*) ;;
      *) echo "$name depende de $n, que não vem no Android nem na saída" >&2; exit 1 ;;
    esac
  done
  if grep -q TEXTREL <<< "$dyn"; then echo "$name tem TEXTREL" >&2; exit 1; fi
  heads=$("$READELF" -lW "$f")
  aligns=$(awk '$1=="LOAD" {print $NF}' <<< "$heads")
  [ -n "$aligns" ] || { echo "$name sem segmento LOAD" >&2; exit 1; }
  for a in $aligns; do
    (( a >= 16384 )) || { echo "$name tem segmento LOAD alinhado a $a, menos que 16 KB" >&2; exit 1; }
  done
  header=$("$READELF" -h "$f")
  grep -q AArch64 <<< "$header" || { echo "$name não é AArch64" >&2; exit 1; }
done
for exe in ffmpeg ffprobe; do
  dyn=$("$READELF" -d "$OUT/bin/$exe")
  grep -qE '(RUNPATH|RPATH).*\[\$ORIGIN\]' <<< "$dyn" || { echo "$exe sem o RUNPATH \$ORIGIN: $(grep -E 'RUNPATH|RPATH' <<< "$dyn" || echo nenhum)" >&2; exit 1; }
done

cp -R "$PREFIX/licencas" "$OUT/licencas"
# O próprio script vai junto: para a GPL, o fonte correspondente inclui o que
# controla a compilação (as opções de cada parte estão aqui).
cp "${BASH_SOURCE[0]}" "$OUT/build-ffmpeg-android.sh"
{
  echo "FFmpeg do Montador para Android ($ABI, Android 10 ou mais novo), compilado pelo"
  echo "build-ffmpeg-android.sh desta pasta com o NDK $(basename "$NDK"), com"
  echo "--enable-gpl --enable-version3: o conjunto é distribuído sob a GPLv3."
  echo "O fonte de cada parte é o commit (ou o arquivo, pelo SHA-256) abaixo; as"
  echo "opções de compilação de cada uma estão no build-ffmpeg-android.sh."
  echo
  for entry in "$FFMPEG" "${LIBS[@]}"; do
    echo "$(field "$entry" 1) $(field "$entry" 3): $(field "$entry" 2) $(field "$entry" 4)"
  done
} > "$OUT/FONTES.txt"
log "pronto em $OUT"
ls -la "$OUT/bin" "$OUT/lib"
