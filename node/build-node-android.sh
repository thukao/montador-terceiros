#!/usr/bin/env bash
# Node.js do Montador para Android (arm64-v8a, Android 10 ou mais novo): o
# runtime onde o engine do Montador roda no aparelho.
#
#   node/build-node-android.sh <pasta-de-trabalho> <pasta-de-saída>
#
# Baixa o fonte oficial de nodejs.org, confere o SHA-256 e compila com o NDK
# do Android pelo mesmo caminho do android-configure do Node (o patch do
# trap-handler do V8 e as variáveis do gyp), com o ccache quando houver.
#
# Roda no Linux x86_64, com o NDK do Android em $ANDROID_NDK_HOME, python3,
# make e g++ (o V8 compila ferramentas para a máquina que compila).
#
# Sai em <pasta-de-saída>: node (sem símbolos), LICENSE (a do Node, com as
# licenças das dependências embutidas), FONTES.txt e este script.
set -euo pipefail

if [ "$#" -ne 2 ]; then
  echo "uso: $0 <pasta-de-trabalho> <pasta-de-saída>" >&2
  exit 2
fi
[ "$(uname -s)-$(uname -m)" = Linux-x86_64 ] || { echo "Este script roda no Linux x86_64." >&2; exit 2; }
NDK=${ANDROID_NDK_HOME:?defina ANDROID_NDK_HOME com a pasta do NDK}

VERSION=v24.23.0
# De https://nodejs.org/dist/v24.23.0/SHASUMS256.txt
SHA256=762120ef4b869f99a4225f6b5c469a6f62e103569b4888ae0f56da82e14b404e
API=29 # Android 10
TRIPLE=aarch64-linux-android

mkdir -p "$1" "$2"
WORK=$(cd "$1" && pwd)
OUT=$(cd "$2" && pwd)
JOBS=$(nproc)
TC="$NDK/toolchains/llvm/prebuilt/linux-x86_64"
READELF="$TC/bin/llvm-readelf"
[ -x "$TC/bin/${TRIPLE}${API}-clang" ] || { echo "NDK sem o clang de $TRIPLE$API em $TC" >&2; exit 2; }
log() { echo "[node-android] $*"; }
# Este script pelo caminho completo: depois do cd para o fonte, "node/..." seria
# o link node -> out/Release/node que o make do Node cria lá.
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"

SRC="$WORK/node-$VERSION"
# O fonte é extraído de novo quando a versão ou as mudanças abaixo mudam.
MARCA="$SHA256 mudancas-2"
if [ ! -f "$SRC/.montador-fonte" ] || [ "$(cat "$SRC/.montador-fonte")" != "$MARCA" ]; then
  rm -rf "$SRC"
  tarball="$WORK/node-$VERSION.tar.xz"
  log "baixando o Node $VERSION"
  curl -fsSL --retry 3 -o "$tarball" "https://nodejs.org/dist/$VERSION/node-$VERSION.tar.xz"
  got=$(sha256sum "$tarball" | cut -d' ' -f1)
  [ "$got" = "$SHA256" ] || { echo "o SHA-256 de node-$VERSION.tar.xz é $got, esperado $SHA256" >&2; exit 1; }
  tar -xJf "$tarball" -C "$WORK"
  rm -f "$tarball"
  # O que o android-patches/trap-handler.h.patch do Node faz: o trap-handler
  # do V8 desligado (o GYP_DEFINES OS=android vale também para as ferramentas
  # que rodam na máquina que compila). O patch não aplica mais no V8 da 24
  # (o texto em volta mudou), então o desligamento vai logo depois da cadeia
  # de #if que o define, e a compilação para se o trecho não for achado.
  th="$SRC/deps/v8/src/trap-handler/trap-handler.h"
  awk '
    { print }
    /^\/\/ Everything else is unsupported\.$/ { tail = 1; next }
    tail && /^#endif/ {
      print "// Montador (Android): como o android-patches/trap-handler.h.patch do Node."
      print "#undef V8_TRAP_HANDLER_VIA_SIMULATOR"
      print "#undef V8_TRAP_HANDLER_SUPPORTED"
      print "#define V8_TRAP_HANDLER_SUPPORTED false"
      tail = 0; done = 1
    }
    END { if (!done) exit 1 }
  ' "$th" > "$th.novo" || { echo "o trecho do trap-handler mudou em $th" >&2; exit 1; }
  mv "$th.novo" "$th"
  # O zlib do Chromium, no Android, lê os recursos do processador pela
  # cpufeatures do NDK (android_getCpuFeatures), que o gyp do Node não compila:
  # o link para em "undefined symbol: android_getCpuFeatures". No arm64 o
  # caminho do Linux (getauxval, na libc do Android) dá a mesma resposta.
  zg="$SRC/deps/zlib/zlib.gyp"
  n=$(grep -c "'defines': \[ 'ARMV8_OS_ANDROID' \]" "$zg" || true)
  [ "$n" = 2 ] || { echo "esperava 2 defines ARMV8_OS_ANDROID em $zg, achei $n" >&2; exit 1; }
  sed -i "s/'defines': \[ 'ARMV8_OS_ANDROID' \]/'defines': [ 'ARMV8_OS_LINUX' ]/" "$zg"
  echo "$MARCA" > "$SRC/.montador-fonte"
fi

# O que o android_configure.py do Node faz, com o ccache na frente do
# compilador quando ele existe (o GitHub Actions guarda o cache entre rodadas).
cc_prefix=""
if command -v ccache >/dev/null; then cc_prefix="ccache "; fi
export CC="${cc_prefix}$TC/bin/${TRIPLE}${API}-clang"
export CXX="${cc_prefix}$TC/bin/${TRIPLE}${API}-clang++"
export CC_host="${cc_prefix}gcc"
export CXX_host="${cc_prefix}g++"
export PATH="$TC/bin:$PATH"
export GYP_DEFINES="target_arch=arm64 v8_target_arch=arm64 android_target_arch=arm64 host_os=linux OS=android android_ndk_path=$NDK"
# Páginas de 16 KB: o Android 15 em diante pode usá-las, e o Google Play exige.
export LDFLAGS="-Wl,-z,max-page-size=16384"

cd "$SRC"
log "configurando"
./configure --dest-cpu=arm64 --dest-os=android --openssl-no-asm --cross-compiling
log "compilando com $JOBS processos"
make -j"$JOBS"

rm -rf "$OUT/node"
cp out/Release/node "$OUT/node"
"$TC/bin/llvm-strip" --strip-unneeded "$OUT/node"

# --- Conferência ------------------------------------------------------------
log "conferindo"
SYSTEM_LIBS="libc.so libm.so libdl.so liblog.so libz.so libandroid.so"
dyn=$("$READELF" -d "$OUT/node")
needed=$(sed -nE 's/.*Shared library: \[([^]]+)\].*/\1/p' <<< "$dyn")
rm -f "$OUT/libc++_shared.so"
for n in $needed; do
  case " $SYSTEM_LIBS " in
    *" $n "*) ;;
    *)
      # A libc++ do NDK vai junto, se o gyp ligou a compartilhada.
      if [ "$n" = libc++_shared.so ]; then
        cp "$TC/sysroot/usr/lib/$TRIPLE/libc++_shared.so" "$OUT/"
      else
        echo "node depende de $n, que não vem no Android" >&2; exit 1
      fi
      ;;
  esac
done
if grep -q TEXTREL <<< "$dyn"; then echo "node tem TEXTREL" >&2; exit 1; fi
heads=$("$READELF" -lW "$OUT/node")
aligns=$(awk '$1=="LOAD" {print $NF}' <<< "$heads")
[ -n "$aligns" ] || { echo "node sem segmento LOAD" >&2; exit 1; }
for a in $aligns; do
  (( a >= 16384 )) || { echo "node tem segmento LOAD alinhado a $a, menos que 16 KB" >&2; exit 1; }
done
header=$("$READELF" -h "$OUT/node")
grep -q AArch64 <<< "$header" || { echo "node não é AArch64" >&2; exit 1; }
# O llvm-readelf mostra todo PIE como "DYN"; o que distingue é a flag PIE.
grep -qE 'FLAGS_1.*PIE' <<< "$dyn" || { echo "node não é PIE" >&2; exit 1; }

cp LICENSE "$OUT/LICENSE"
cp "$SELF" "$OUT/build-node-android.sh"
{
  echo "Node.js $VERSION para Android (arm64-v8a, Android 10 ou mais novo), compilado"
  echo "pelo build-node-android.sh desta pasta com o NDK $(basename "$NDK")."
  echo "Fonte: https://nodejs.org/dist/$VERSION/node-$VERSION.tar.xz"
  echo "SHA-256: $SHA256"
  echo "Licença: MIT, com as licenças das dependências embutidas no LICENSE."
} > "$OUT/FONTES.txt"
log "pronto em $OUT"
ls -la "$OUT"
