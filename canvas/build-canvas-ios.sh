#!/usr/bin/env bash
# O @napi-rs/canvas (MIT, com o Skia, BSD-3-Clause) para o Node do iOS: o
# canvas com que o Montador desenha as legendas do export. Compila o Skia com
# a receita do próprio projeto (scripts/build-skia.js), com um caso a mais para
# o iOS, e o addon em Rust ligado ao NodeMobile.framework (o N-API vem dele,
# em ligação de dois níveis, como nos addons da receita do Node).
#
#   canvas/build-canvas-ios.sh <trabalho> <saída-do-node> <pasta-de-saída> aparelho|simulador
#
# A saída do node é a do node/build-node-ios.sh da mesma fatia; com "-" no
# lugar dela, só compila o Skia (para adiantar o ccache enquanto o Node não
# fica pronto). Roda no macOS arm64 com o Xcode, git, python3, node, cmake,
# ninja e o rustup; usa o ccache no Skia se houver. Sai em <pasta-de-saída>: NapiCanvas.framework, licencas/
# (do canvas, do Skia, de cada parte do Skia compilada e de cada crate do
# Rust), componentes.json, FONTES.txt e este script.
set -euo pipefail

if [ "$#" -ne 4 ]; then
  echo "uso: $0 <trabalho> <saída-do-node> <pasta-de-saída> aparelho|simulador" >&2
  exit 2
fi
IOS_MINIMO=15.4
FATIA=$4
case "$FATIA" in
  aparelho) RUST_ALVO=aarch64-apple-ios; PLATAFORMA=IOS; PLIST_PLATAFORMA=iPhoneOS ;;
  simulador) RUST_ALVO=aarch64-apple-ios-sim; PLATAFORMA=IOSSIMULATOR; PLIST_PLATAFORMA=iPhoneSimulator ;;
  *) echo "a fatia é aparelho ou simulador, não $FATIA" >&2; exit 2 ;;
esac
mkdir -p "$1" "$3"
WORK=$(cd "$1" && pwd)
NODE=""
if [ "$2" != "-" ]; then NODE=$(cd "$2" && pwd); fi
OUT=$(cd "$3" && pwd)
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
log() { echo "[canvas-ios:$FATIA] $*"; }
case "$NODE$WORK" in *' '*) echo "os caminhos não podem ter espaço (vão no RUSTFLAGS)" >&2; exit 2 ;; esac
[ -z "$NODE" ] || [ -d "$NODE/NodeMobile.framework" ] || { echo "sem o NodeMobile.framework em $NODE" >&2; exit 1; }

# --- O que entra ------------------------------------------------------------
# A mesma versão do @napi-rs/canvas que o engine do Montador usa no desktop e
# no Android; o Skia é o do submódulo dela, conferido pelo commit.
CANVAS_TAG=v1.0.9
CANVAS_COMMIT=b2723ffae4e74e8c9df752902b137ec4061530e9
SKIA_COMMIT=a9c42c9fce77cd748805df0ec67ef5718800b1e9
RUST=1.98.1
# As partes do Skia que entram com as opções do build-skia.js (o resto do DEPS
# é baixado, mas não compilado); a lista do que de fato compilou vai no
# FONTES.txt, para conferir contra esta.
SKIA_PARTES="brotli expat freetype harfbuzz highway icu libjpeg-turbo libjxl libpng libwebp wuffs zlib"

SRC="$WORK/canvas-$FATIA"
export IPHONEOS_DEPLOYMENT_TARGET=$IOS_MINIMO

# --- Fonte --------------------------------------------------------------------
if [ ! -f "$SRC/.montador-fonte" ] || [ "$(cat "$SRC/.montador-fonte")" != "$CANVAS_COMMIT $SKIA_COMMIT" ]; then
  rm -rf "$SRC" "$SRC.tmp"
  log "baixando o canvas $CANVAS_TAG"
  git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$CANVAS_TAG" \
    https://github.com/Brooooooklyn/canvas.git "$SRC.tmp"
  got=$(git -C "$SRC.tmp" rev-parse HEAD)
  [ "$got" = "$CANVAS_COMMIT" ] || { echo "o canvas $CANVAS_TAG está em $got, esperado $CANVAS_COMMIT" >&2; exit 1; }
  got=$(git -C "$SRC.tmp" ls-tree HEAD skia | awk '{print $3}')
  [ "$got" = "$SKIA_COMMIT" ] || { echo "o submódulo skia do canvas é $got, esperado $SKIA_COMMIT" >&2; exit 1; }
  git -C "$SRC.tmp" submodule update --quiet --init --depth 1 skia
  got=$(git -C "$SRC.tmp/skia" rev-parse HEAD)
  [ "$got" = "$SKIA_COMMIT" ] || { echo "o skia baixado está em $got, esperado $SKIA_COMMIT" >&2; exit 1; }
  log "baixando as dependências do Skia (DEPS, cada uma no commit fixo)"
  (cd "$SRC.tmp/skia" && GIT_SYNC_DEPS_QUIET=1 GIT_SYNC_DEPS_SKIP_EMSDK=1 python3 tools/git-sync-deps)
  echo "$CANVAS_COMMIT $SKIA_COMMIT" > "$SRC.tmp/.montador-fonte"
  mv "$SRC.tmp" "$SRC"
fi

# --- O caso do iOS no build-skia.js e o Skia só em arm64 ------------------------
# O build-skia.js não conhece o iOS; o caso novo põe o target_os do Skia, o
# simulador e o iOS mínimo (o gn do Skia já sabe o resto: o SDK pelo xcrun,
# -miphoneos-version-min, a libc++). O gn do Skia compila o iOS arm64 também
# para arm64e (o dobro do tempo, e o iPhone roda o arm64); sai o arm64e. A
# pasta das fontes do sistema (GlobalFonts.loadSystemFonts) só existe para o
# Windows, o macOS, o Linux e o Android: no iOS é a mesma do macOS.
git -C "$SRC" checkout -q -- scripts/build-skia.js src/global_fonts.rs
git -C "$SRC/skia" checkout -q -- gn/skia/BUILD.gn
node - "$SRC/scripts/build-skia.js" "$SRC/skia/gn/skia/BUILD.gn" "$SRC/src/global_fonts.rs" <<'JS'
const fs = require('node:fs')
const [script, gn, fontes] = process.argv.slice(2)
function trocar(file, antes, depois) {
  const s = fs.readFileSync(file, 'utf8')
  const n = s.split(antes).length - 1
  if (n !== 1) throw new Error(`${file}: esperava 1 ocorrência de ${JSON.stringify(antes)}, achei ${n}`)
  fs.writeFileSync(file, s.replace(antes, depois))
}
trocar(script, "  case 'aarch64-linux-android':\n", `  case 'aarch64-apple-ios':
  case 'aarch64-apple-ios-sim': {
    // Acrescentado pelo montador-terceiros (canvas/build-canvas-ios.sh).
    const minimo = process.env.IOS_MINIMO
    if (!minimo) throw new TypeError('IOS_MINIMO must be specified')
    const sim = TARGET_TRIPLE.endsWith('-sim')
    ExtraSkiaBuildFlag += \` target_cpu="arm64" target_os="ios" ios_use_simulator=\${sim} ios_min_target="\${minimo}"\`
    if (process.env.SKIA_CC_WRAPPER) ExtraSkiaBuildFlag += \` cc_wrapper="\${process.env.SKIA_CC_WRAPPER}"\`
    break
  }
  case 'aarch64-linux-android':
`)
trocar(gn, '        "-arch",\n        "arm64",\n        "-arch",\n        "arm64e",\n', '        "-arch",\n        "arm64",\n')
trocar(fontes, '#[cfg(target_os = "macos")]\nconst FONT_PATH', '#[cfg(any(target_os = "macos", target_os = "ios"))]\nconst FONT_PATH')
JS

# --- Skia ---------------------------------------------------------------------
CC_WRAPPER=""
if command -v ccache > /dev/null; then CC_WRAPPER=ccache; fi
log "compilando o Skia (${CC_WRAPPER:-sem ccache})"
# SKIP_SYNC_SK_DEPS=0: as dependências já vieram acima (o script chamaria
# "python", que o macOS não tem).
(cd "$SRC" && IOS_MINIMO=$IOS_MINIMO SKIP_SYNC_SK_DEPS=0 SKIA_CC_WRAPPER=$CC_WRAPPER \
  node scripts/build-skia.js "--target=$RUST_ALVO")
if [ -n "$CC_WRAPPER" ]; then ccache --show-stats || true; fi
if [ -z "$NODE" ]; then
  log "pronto (só o Skia, em $SRC/skia/out/Static)"
  exit 0
fi

# --- O addon em Rust ----------------------------------------------------------
log "compilando o addon (Rust $RUST, $RUST_ALVO)"
rustup toolchain install "$RUST" --profile minimal --no-self-update
rustup target add --toolchain "$RUST" "$RUST_ALVO"
# O N-API do NodeMobile; o Skia pede estes frameworks no iOS (CoreText para as
# fontes, ImageIO para o SkImageGeneratorCG, UIKit para os pesos de fonte) e
# a libc++ (o build.rs do canvas só a liga no macOS, no Linux e no Android).
LINK=(-F"$NODE" -framework NodeMobile
  -framework CoreFoundation -framework CoreGraphics -framework CoreText -framework Foundation
  -framework ImageIO -framework MobileCoreServices -framework UIKit -lobjc -lc++
  -Wl,-install_name,@rpath/NapiCanvas.framework/NapiCanvas
  -Wl,-rpath,@loader_path/.. -Wl,-rpath,@executable_path/Frameworks)
FLAGS=""
for a in "${LINK[@]}"; do FLAGS+=" -C link-arg=$a"; done
VAR="CARGO_TARGET_$(echo "$RUST_ALVO" | tr 'a-z-' 'A-Z_')_RUSTFLAGS"
export "$VAR=${FLAGS# }"
(cd "$SRC" && cargo +"$RUST" build --release --locked --target "$RUST_ALVO")
BIN="$SRC/target/$RUST_ALVO/release/libcanvas.dylib"
[ -f "$BIN" ] || { echo "o cargo não gerou $BIN" >&2; exit 1; }

# --- O framework --------------------------------------------------------------
FW="$OUT/NapiCanvas.framework"
rm -rf "$FW" "$OUT/licencas"
mkdir -p "$FW"
cp "$BIN" "$FW/NapiCanvas"
install_name_tool -id @rpath/NapiCanvas.framework/NapiCanvas "$FW/NapiCanvas"
cat > "$FW/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>NapiCanvas</string>
  <key>CFBundleIdentifier</key><string>io.github.thukao.terceiros.NapiCanvas</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>NapiCanvas</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>${CANVAS_TAG#v}</string>
  <key>CFBundleVersion</key><string>${CANVAS_TAG#v}</string>
  <key>CFBundleSupportedPlatforms</key><array><string>$PLIST_PLATAFORMA</string></array>
  <key>MinimumOSVersion</key><string>$IOS_MINIMO</string>
</dict>
</plist>
PLIST
plutil -lint "$FW/Info.plist" > /dev/null

# --- Conferência --------------------------------------------------------------
log "conferindo"
B="$FW/NapiCanvas"
[ "$(xcrun lipo -archs "$B")" = arm64 ] || { echo "o NapiCanvas não é só arm64: $(xcrun lipo -archs "$B")" >&2; exit 1; }
build=$(xcrun vtool -show-build "$B")
grep -q "platform $PLATAFORMA\$" <<< "$build" || { echo "o NapiCanvas não é da plataforma $PLATAFORMA:"$'\n'"$build" >&2; exit 1; }
minos=$(awk '$1=="minos" {print $2}' <<< "$build")
awk -v a="$minos" -v b="$IOS_MINIMO" 'BEGIN {split(a, x, "."); split(b, y, "."); exit !(x[1] < y[1] || (x[1] == y[1] && x[2] <= y[2]))}' ||
  { echo "o NapiCanvas pede o iOS $minos, acima do $IOS_MINIMO" >&2; exit 1; }
for dep in $(xcrun otool -L "$B" | awk 'NR > 2 {print $1}'); do
  case "$dep" in
    /usr/lib/*|/System/Library/*|@rpath/NodeMobile.framework/NodeMobile) ;;
    *) echo "o NapiCanvas depende de $dep" >&2; exit 1 ;;
  esac
done
binds=$(xcrun nm -m "$B")
grep -qE '\(undefined\) external _napi_create_function \(from NodeMobile\)' <<< "$binds" ||
  { echo "o napi_* do NapiCanvas não vem do NodeMobile" >&2; exit 1; }
if grep -q 'dynamically looked up' <<< "$binds"; then
  echo "o NapiCanvas tem símbolos sem dono (dynamic_lookup):" >&2
  grep 'dynamically looked up' <<< "$binds" | head -20 >&2
  exit 1
fi
grep -qE ' _napi_register_module_v1$' <<< "$(xcrun nm -gU "$B")" ||
  { echo "o NapiCanvas não exporta o napi_register_module_v1" >&2; exit 1; }
# Só as partes do Skia esperadas foram compiladas.
compiladas=$(find "$SRC/skia/out/Static/obj/third_party" -mindepth 1 -maxdepth 1 -type d -exec basename {} \; | sort | tr '\n' ' ')
log "partes do Skia compiladas: $compiladas"
xcrun strip -x "$B"

# --- Licenças -----------------------------------------------------------------
L="$OUT/licencas"
mkdir -p "$L/canvas" "$L/skia"
cp "$SRC/LICENSE" "$L/canvas/"
cp "$SRC/skia/LICENSE" "$L/skia/"
# Os crates que vão no binário (sem os de compilação), cada um com a licença
# que declara e os textos que traz (os que embutem C, com os do fonte vendido).
(cd "$SRC" && cargo +"$RUST" metadata --format-version 1 --locked --filter-platform "$RUST_ALVO") > "$WORK/metadata-$FATIA.json"
python3 - "$WORK/metadata-$FATIA.json" "$L" "$OUT/componentes.json" "$SKIA_PARTES" "$CANVAS_TAG" "$SRC/skia/third_party/externals" <<'PY'
import json, os, shutil, sys
meta_path, lic_dir, out_json, skia_partes, canvas_tag, externals = sys.argv[1:]
meta = json.load(open(meta_path))
pkgs = {p["id"]: p for p in meta["packages"]}
nodes = {n["id"]: n for n in meta["resolve"]["nodes"]}
root = meta["resolve"]["root"]
# Só as dependências normais (as de build e de teste não vão no binário).
vistos, fila = set(), [root]
while fila:
    i = fila.pop()
    if i in vistos:
        continue
    vistos.add(i)
    for d in nodes[i]["deps"]:
        if any(k["kind"] is None for k in d["dep_kinds"]):
            fila.append(d["pkg"])
nomes = ("license", "licence", "copying", "notice", "patents", "unlicense", "ftl.txt", "readme.ijg")


def copiar_textos(base, destino, fundo):
    """Copia os textos de licença até `fundo` pastas abaixo; devolve os caminhos relativos."""
    os.makedirs(destino, exist_ok=True)
    textos = []
    for raiz, dirs, arquivos in os.walk(base):
        prof = raiz[len(base):].count(os.sep)
        dirs[:] = sorted(d for d in dirs if prof < fundo and d not in ("tests", "test", "testdata", "examples", "benches", "target", ".git"))
        for a in sorted(arquivos):
            if a.lower().startswith(nomes):
                rel = os.path.relpath(os.path.join(raiz, a), base)
                shutil.copyfile(os.path.join(raiz, a), os.path.join(destino, rel.replace(os.sep, "__")))
                textos.append(rel)
    if not textos:
        os.rmdir(destino)
    return textos


componentes = [{"nome": "@napi-rs/canvas", "versao": canvas_tag.lstrip("v"), "licenca": "MIT"},
               {"nome": "skia", "licenca": "BSD-3-Clause"}]
for p in skia_partes.split():
    textos = copiar_textos(os.path.join(externals, p), os.path.join(lic_dir, f"skia-{p}"), 1)
    if not textos:
        sys.exit(f"skia/third_party/{p}: texto da licença não encontrado")
    componentes.append({"nome": f"skia/third_party/{p}", "textos": textos})
for i in sorted(vistos - {root}, key=lambda i: pkgs[i]["name"]):
    p = pkgs[i]
    base = os.path.dirname(p["manifest_path"])
    textos = copiar_textos(base, os.path.join(lic_dir, "crates", f"{p['name']}-{p['version']}"), 3)
    componentes.append({"nome": p["name"], "versao": p["version"], "licenca": p.get("license"), "textos": sorted(textos)})
    if not p.get("license") and not textos:
        sys.exit(f"o crate {p['name']} não declara licença nem traz o texto")
json.dump(componentes, open(out_json, "w"), indent=1, ensure_ascii=False)
print(f"{len(componentes)} componentes")
PY

cp "$SELF" "$OUT/build-canvas-ios.sh"
{
  echo "@napi-rs/canvas $CANVAS_TAG ($CANVAS_COMMIT), https://github.com/Brooooooklyn/canvas"
  echo "Skia $SKIA_COMMIT, https://skia.googlesource.com/skia (dependências pelo DEPS desse commit)"
  echo "Rust $RUST, alvo $RUST_ALVO, iOS $IOS_MINIMO ou mais novo; crates pelo Cargo.lock do canvas"
  echo "Partes do Skia compiladas: $compiladas"
  echo "Mudanças: um caso aarch64-apple-ios(-sim) no scripts/build-skia.js e o Skia sem a fatia arm64e (ver o script)."
  echo "Licenças: canvas MIT, Skia BSD-3-Clause; as das partes e dos crates em licencas/ e componentes.json."
} > "$OUT/FONTES.txt"
log "pronto: $FW ($(du -sh "$FW" | cut -f1))"
