#!/usr/bin/env bash
# O app hospedeiro para iOS (host/Fontes, MIT): Host.app com o Node, o FFmpeg
# LGPL, as cópias do executor e o addon dele em Frameworks/. A pasta app/ (o
# pacote JavaScript) vem do 6º argumento ou fica vazia, para quem usa o
# hospedeiro pôr a dele antes de assinar.
#
#   host/build-host-ios.sh <saída-do-node> <saída-do-ffmpeg> <saída-do-addon> <pasta-de-saída> aparelho|simulador [pasta-do-app]
#
# As saídas são as do node/build-node-ios.sh, do ffmpeg/build-ffmpeg-ios.sh e
# do ffmpeg/build-ffexec-node-ios.sh, da mesma fatia. As duas fatias saem
# assinadas ad hoc. No aparelho, a assinatura só reserva o lugar: quem instala
# (Sideloadly, ESign) assina de novo com o certificado dele. Com os Mach-O sem
# assinatura, o ESign assinou o .ipa e o iPhone recusou a instalação. O do simulador
# leva os direitos do Keychain numa seção do executável, como o Xcode faz para o
# simulador.
#
# Roda no macOS arm64 com o Xcode. Sai em <pasta-de-saída>: Host.app e
# licencas/ (a do hospedeiro e a de cada parte), FONTES.txt e este script.
set -euo pipefail

if [ "$#" -ne 5 ] && [ "$#" -ne 6 ]; then
  echo "uso: $0 <saída-do-node> <saída-do-ffmpeg> <saída-do-addon> <pasta-de-saída> aparelho|simulador [pasta-do-app]" >&2
  exit 2
fi
IOS_MINIMO=15.4
BUNDLE_ID=io.github.thukao.terceiros.host
FATIA=$5
case "$FATIA" in
  aparelho) SDK=iphoneos; ALVO=arm64-apple-ios$IOS_MINIMO; PLATAFORMA=IOS; PLIST_PLATAFORMA=iPhoneOS ;;
  simulador) SDK=iphonesimulator; ALVO=arm64-apple-ios$IOS_MINIMO-simulator; PLATAFORMA=IOSSIMULATOR; PLIST_PLATAFORMA=iPhoneSimulator ;;
  *) echo "a fatia é aparelho ou simulador, não $FATIA" >&2; exit 2 ;;
esac
NODE=$(cd "$1" && pwd)
FF=$(cd "$2" && pwd)
FX=$(cd "$3" && pwd)
mkdir -p "$4"
OUT=$(cd "$4" && pwd)
PACOTE=""
if [ "$#" -eq 6 ]; then PACOTE=$(cd "$6" && pwd); fi
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SYSROOT=$(xcrun --sdk "$SDK" --show-sdk-path)
SDK_VERSAO=$(xcrun --sdk "$SDK" --show-sdk-version)
log() { echo "[host-ios:$FATIA] $*"; }

APP="$OUT/Host.app"
rm -rf "$APP" "$OUT/licencas"
mkdir -p "$APP/Frameworks" "$APP/app"

DIREITOS=()
if [ "$FATIA" = simulador ]; then
  # Sem application-identifier e keychain-access-groups o Keychain do simulador
  # responde errSecMissingEntitlement. O aparelho recebe os direitos de quem
  # assina (o Sideloadly põe os da conta Apple).
  ENT="$OUT/simulador.entitlements"
  cat > "$ENT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>application-identifier</key><string>SIMULADOR.$BUNDLE_ID</string>
  <key>keychain-access-groups</key><array><string>SIMULADOR.$BUNDLE_ID</string></array>
</dict></plist>
PLIST
  plutil -lint "$ENT" > /dev/null
  derq query -f xml -i "$ENT" -o "$ENT.der" --raw
  DIREITOS=(-Xlinker -sectcreate -Xlinker __TEXT -Xlinker __entitlements -Xlinker "$ENT"
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __ents_der -Xlinker "$ENT.der")
fi

log "compilando o Swift"
xcrun --sdk "$SDK" swiftc -target "$ALVO" -sdk "$SYSROOT" -O -parse-as-library -swift-version 5 \
  -import-objc-header "$HERE/Fontes/Host-Ponte.h" "$HERE"/Fontes/*.swift \
  -F "$NODE" -framework NodeMobile -Xlinker -rpath -Xlinker @executable_path/Frameworks \
  ${DIREITOS[@]+"${DIREITOS[@]}"} -o "$APP/Host"

sed -e "s/@PLATAFORMA@/$PLIST_PLATAFORMA/" -e "s/@IOS_MINIMO@/$IOS_MINIMO/" "$HERE/Info.plist" > "$APP/Info.plist"
# O que o Xcode grava sobre o SDK; o iOS confere a plataforma na instalação.
plutil -insert DTPlatformName -string "$SDK" "$APP/Info.plist"
plutil -insert DTPlatformVersion -string "$SDK_VERSAO" "$APP/Info.plist"
plutil -insert DTSDKName -string "$SDK$SDK_VERSAO" "$APP/Info.plist"
plutil -convert xml1 "$APP/Info.plist"
plutil -lint "$APP/Info.plist" > /dev/null
[ "$(plutil -extract CFBundleIdentifier raw "$APP/Info.plist")" = "$BUNDLE_ID" ] ||
  { echo "o Info.plist não tem o id $BUNDLE_ID" >&2; exit 1; }
printf 'APPL????' > "$APP/PkgInfo"

cp -R "$NODE/NodeMobile.framework" "$APP/Frameworks/"
cp -R "$FF"/Frameworks/*.framework "$APP/Frameworks/"
cp -R "$FX/FFExecNode.framework" "$APP/Frameworks/"
# O NodeMobile.framework traz os cabeçalhos e o módulo, que no app não servem.
rm -rf "$APP/Frameworks/NodeMobile.framework/Headers" "$APP/Frameworks/NodeMobile.framework/Modules"
if [ -n "$PACOTE" ]; then cp -R "$PACOTE/." "$APP/app/"; fi

# --- Conferência ------------------------------------------------------------
log "conferindo"
build=$(xcrun vtool -show-build "$APP/Host")
grep -q "platform $PLATAFORMA\$" <<< "$build" || { echo "o Host não é da plataforma $PLATAFORMA:"$'\n'"$build" >&2; exit 1; }
minos=$(awk '$1=="minos" {print $2}' <<< "$build")
[ "$minos" = "$IOS_MINIMO" ] || { echo "o Host pede o iOS $minos, esperado $IOS_MINIMO" >&2; exit 1; }
# Toda dependência @rpath do app e dos frameworks está em Frameworks/.
for bin in "$APP/Host" "$APP"/Frameworks/*.framework/*; do
  [ -f "$bin" ] || continue
  case "$(file -b "$bin")" in Mach-O*) ;; *) continue ;; esac
  for dep in $(xcrun otool -L "$bin" | awk 'NR > 1 {print $1}'); do
    case "$dep" in
      /usr/lib/*|/System/Library/*) ;;
      @rpath/*) [ -f "$APP/Frameworks/${dep#@rpath/}" ] || { echo "$(basename "$bin") pede $dep, que não está no app" >&2; exit 1; } ;;
      *) echo "$(basename "$bin") depende de $dep" >&2; exit 1 ;;
    esac
  done
done
# Cada framework com o Info.plist que o iOS exige.
for d in "$APP"/Frameworks/*.framework; do
  plutil -lint "$d/Info.plist" > /dev/null || { echo "$(basename "$d") sem Info.plist válido" >&2; exit 1; }
done

log "assinando ad hoc"
for d in "$APP"/Frameworks/*.framework; do codesign -f -s - --timestamp=none "$d"; done
codesign -f -s - --timestamp=none "$APP"
codesign --verify --deep --strict "$APP"
# Cada Mach-O do app com a assinatura dele (o --deep não olha um binário solto).
for bin in "$APP/Host" "$APP"/Frameworks/*.framework/*; do
  [ -f "$bin" ] || continue
  case "$(file -b "$bin")" in Mach-O*) ;; *) continue ;; esac
  codesign -d "$bin" 2> /dev/null || { echo "$(basename "$bin") ficou sem assinatura" >&2; exit 1; }
done
if [ "$FATIA" = simulador ]; then
  xcrun otool -s __TEXT __entitlements "$APP/Host" | grep -q '^[0-9a-f]' ||
    { echo "o Host do simulador ficou sem a seção dos direitos" >&2; exit 1; }
fi

mkdir -p "$OUT/licencas/host" "$OUT/licencas/node" "$OUT/licencas/ffmpeg"
cp "$HERE/LICENSE" "$OUT/licencas/host/"
cp "$NODE/LICENSE" "$NODE/FONTES.txt" "$OUT/licencas/node/"
cp -R "$FF/licencas/." "$OUT/licencas/ffmpeg/"
cp "$FF/FONTES.txt" "$OUT/licencas/ffmpeg/"
cp "${BASH_SOURCE[0]}" "$OUT/build-host-ios.sh"
log "pronto: $APP ($(du -sh "$APP" | cut -f1))"
