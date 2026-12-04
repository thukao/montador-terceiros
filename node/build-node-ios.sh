#!/usr/bin/env bash
# Node.js do Montador para iOS: o runtime onde o shell e o engine do Montador
# rodam dentro do app do iPhone, como biblioteca (o iOS não deixa um app criar
# processos). Uma fatia por vez:
#
#   node/build-node-ios.sh <pasta-de-trabalho> <pasta-de-saída> aparelho|simulador
#
# Monta o fonte pela receita nodejs-mobile (github.com/fogtape/nodejs-mobile,
# ramo recipe, num commit fixo): a tag oficial do Node, os patches da receita
# e os arquivos só dela, conferidos pelo hash da árvore (expected-tree.txt da
# receita) antes de compilar. Compila com o tools/ios_framework_prepare.sh da
# receita: V8 sem JIT (o iOS não deixa), WebAssembly pelo polywasm que vem
# junto, sem TurboFan nem Maglev.
#
# Roda no macOS arm64 com o Xcode e o python3.12 (ou 3.13).
#
# Sai em <pasta-de-saída>: NodeMobile.framework (a fatia pedida), include/node
# (os cabeçalhos do Node, do N-API, do libuv e do V8, para os addons), LICENSE
# (a do Node, com as licenças das dependências embutidas), FONTES.txt e este
# script. As duas fatias viram um NodeMobile.xcframework no workflow ios.yml.
set -euo pipefail

if [ "$#" -ne 3 ]; then
  echo "uso: $0 <pasta-de-trabalho> <pasta-de-saída> aparelho|simulador" >&2
  exit 2
fi
[ "$(uname -s)-$(uname -m)" = Darwin-arm64 ] || { echo "Este script roda no macOS arm64." >&2; exit 2; }
case "$3" in
  aparelho) ARCH=arm64; SDK=iphoneos; PLATAFORMA=IOS ;;
  simulador) ARCH=arm64-simulator; SDK=iphonesimulator; PLATAFORMA=IOSSIMULATOR ;;
  *) echo "a fatia é aparelho ou simulador, não $3" >&2; exit 2 ;;
esac

RECEITA_REPO=https://github.com/fogtape/nodejs-mobile.git
# O commit do ramo recipe com o Node 24.22.1 (a Release v24.22.1-0 da receita).
RECEITA_COMMIT=d4aedf536d035bf4eeab7a7a6e18b73d154d0ea5
VERSAO=v24.22.1
# A versão mínima do iOS que o framework pode pedir: a do app do Montador.
IOS_MINIMO=15.4

mkdir -p "$1" "$2"
WORK=$(cd "$1" && pwd)
OUT=$(cd "$2" && pwd)
FATIA=$3
log() { echo "[node-ios:$FATIA] $*"; }
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
PY=$(command -v python3.12 || command -v python3.13 || true)
[ -n "$PY" ] || { echo "precisa do python3.12 ou python3.13" >&2; exit 2; }

RECEITA="$WORK/receita"
SRC="$WORK/fonte"
# O fonte é montado de novo quando a receita muda; o hash da árvore é
# conferido pelo prepare.sh da receita contra o expected-tree.txt dela.
if [ ! -f "$SRC/.montador-fonte" ] || [ "$(cat "$SRC/.montador-fonte")" != "$RECEITA_COMMIT" ]; then
  rm -rf "$RECEITA" "$SRC"
  log "baixando a receita $RECEITA_COMMIT"
  git init -q "$RECEITA"
  git -C "$RECEITA" remote add origin "$RECEITA_REPO"
  git -C "$RECEITA" fetch -q --depth 1 origin "$RECEITA_COMMIT"
  git -C "$RECEITA" checkout -q --detach FETCH_HEAD
  got=$(git -C "$RECEITA" rev-parse HEAD)
  [ "$got" = "$RECEITA_COMMIT" ] || { echo "a receita veio no commit $got, esperado $RECEITA_COMMIT" >&2; exit 1; }
  base=$(grep -Ev '^\s*(#|$)' "$RECEITA/upstream-base.txt" | head -n1 | tr -d '[:space:]')
  [ "$base" = "$VERSAO" ] || { echo "a receita é do Node $base, esperado $VERSAO" >&2; exit 1; }
  log "montando o fonte (tag oficial + patches + conferência da árvore)"
  GIT_AUTHOR_NAME=montador GIT_AUTHOR_EMAIL=montador@invalid "$RECEITA/scripts/prepare.sh" "$SRC"
  echo "$RECEITA_COMMIT" > "$SRC/.montador-fonte"
fi

cd "$SRC"
# O gyp-next precisa do setuptools, que um venv novo não traz.
if [ ! -x "$WORK/venv/bin/python3" ]; then
  "$PY" -m venv "$WORK/venv"
  "$WORK/venv/bin/python3" -m pip install -q setuptools
fi
# shellcheck disable=SC1091
source "$WORK/venv/bin/activate"

# O ccache na frente do clang quando existe (o GitHub Actions guarda o cache
# entre rodadas). Por script de uma linha, não "ccache clang": o make separa
# as palavras, mas o xcodebuild (que liga o framework) quer um executável só.
if command -v ccache >/dev/null; then
  mkdir -p "$WORK/cc"
  printf '#!/bin/sh\nexec ccache clang "$@"\n' > "$WORK/cc/cc"
  printf '#!/bin/sh\nexec ccache clang++ "$@"\n' > "$WORK/cc/cxx"
  chmod +x "$WORK/cc/cc" "$WORK/cc/cxx"
  export CC="$WORK/cc/cc" CXX="$WORK/cc/cxx" CC_host="$WORK/cc/cc" CXX_host="$WORK/cc/cxx"
fi

log "compilando ($(sysctl -n hw.ncpu) processadores, $(xcodebuild -version | head -n1))"
NODEJS_MOBILE_FLAVOR=full ./tools/ios_framework_prepare.sh "$ARCH"

case "$3" in
  aparelho) FW="out_ios_$ARCH/iphoneos-arm64/Release-iphoneos/NodeMobile.framework" ;;
  simulador) FW="out_ios_$ARCH/iphonesimulator-arm64/Release-iphonesimulator/NodeMobile.framework" ;;
esac
[ -d "$FW" ] || { echo "o framework não saiu em $FW" >&2; exit 1; }
rm -rf "$OUT/NodeMobile.framework" "$OUT/include"
cp -R "$FW" "$OUT/NodeMobile.framework"
./tools/copy_libnode_headers.sh ios
cp -R out_ios/libnode/include "$OUT/include"

# --- Conferência ------------------------------------------------------------
log "conferindo"
BIN="$OUT/NodeMobile.framework/NodeMobile"
info=$(lipo -info "$BIN")
grep -q 'Non-fat file' <<< "$info" && grep -q 'arm64$' <<< "$info" \
  || { echo "o NodeMobile não é só arm64: $info" >&2; exit 1; }
# A plataforma e a versão mínima de cada fatia (LC_BUILD_VERSION).
build=$(xcrun vtool -show-build "$BIN")
grep -q "platform $PLATAFORMA\$" <<< "$build" || { echo "o NodeMobile não é da plataforma $PLATAFORMA:"$'\n'"$build" >&2; exit 1; }
minos=$(awk '$1=="minos" {print $2}' <<< "$build")
[ -n "$minos" ] || { echo "o NodeMobile não diz a versão mínima:"$'\n'"$build" >&2; exit 1; }
menor=$(printf '%s\n%s\n' "$minos" "$IOS_MINIMO" | sort -V | head -n1)
[ "$menor" = "$minos" ] || { echo "o NodeMobile pede o iOS $minos, mais que o $IOS_MINIMO do app" >&2; exit 1; }
# O que o app e os addons usam: o node_start e o N-API exportados.
exports=$(xcrun nm -gU "$BIN")
for sym in _node_start _napi_create_string_utf8 _napi_get_cb_info _napi_create_threadsafe_function _napi_throw_error; do
  grep -qE " T $sym\$" <<< "$exports" || { echo "o NodeMobile não exporta $sym" >&2; exit 1; }
done
# Só bibliotecas do sistema: nada que o .ipa não traga.
deps=$(xcrun otool -L "$BIN" | tail -n +2 | awk '{print $1}')
while read -r d; do
  case "$d" in
    /usr/lib/*|/System/Library/*|@rpath/NodeMobile.framework/NodeMobile) ;;
    *) echo "o NodeMobile depende de $d" >&2; exit 1 ;;
  esac
done <<< "$deps"
[ -f "$OUT/include/node/node_api.h" ] || { echo "faltou o node_api.h nos cabeçalhos" >&2; exit 1; }
grep -q "define NODE_MAJOR_VERSION 24" "$OUT/include/node/node_version.h" || { echo "os cabeçalhos não são do Node 24" >&2; exit 1; }

cp LICENSE "$OUT/LICENSE"
cp "$SELF" "$OUT/build-node-ios.sh"
{
  echo "Node.js $VERSAO para iOS ($3, arm64, iOS $minos ou mais novo), compilado pelo"
  echo "build-node-ios.sh desta pasta com $(xcodebuild -version | head -n1)."
  echo "Receita: $RECEITA_REPO, commit $RECEITA_COMMIT"
  echo "  (a tag $VERSAO de https://github.com/nodejs/node com os patches da receita;"
  echo "  árvore conferida: $(git rev-parse 'HEAD^{tree}'))"
  echo "Sem JIT (--jitless, --v8-lite-mode); WebAssembly pelo polywasm embutido."
  echo "Licença: MIT, com as licenças das dependências embutidas no LICENSE."
} > "$OUT/FONTES.txt"
log "pronto em $OUT"
ls -la "$OUT"
