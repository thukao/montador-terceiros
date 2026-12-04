#!/usr/bin/env bash
# O addon do Node que chama o executor do FFmpeg no iOS (ffexec/node.c):
# FFExecNode.framework, carregado com process.dlopen.
#
#   ffmpeg/build-ffexec-node-ios.sh <saída-do-ffmpeg> <saída-do-node> <pasta-de-saída> aparelho|simulador
#
# <saída-do-ffmpeg> é a do build-ffmpeg-ios.sh e <saída-do-node> a do
# node/build-node-ios.sh, da mesma fatia.
#
# Roda no macOS arm64 com o Xcode. Sai em <pasta-de-saída>/FFExecNode.framework.
set -euo pipefail

if [ "$#" -ne 4 ]; then
  echo "uso: $0 <saída-do-ffmpeg> <saída-do-node> <pasta-de-saída> aparelho|simulador" >&2
  exit 2
fi
IOS_MINIMO=15.4
case "$4" in
  aparelho) SDK=iphoneos; ALVO=arm64-apple-ios$IOS_MINIMO; PLIST_PLATAFORMA=iPhoneOS ;;
  simulador) SDK=iphonesimulator; ALVO=arm64-apple-ios$IOS_MINIMO-simulator; PLIST_PLATAFORMA=iPhoneSimulator ;;
  *) echo "a fatia é aparelho ou simulador, não $4" >&2; exit 2 ;;
esac
FF=$(cd "$1" && pwd)
NODE=$(cd "$2" && pwd)
mkdir -p "$3"
OUT=$(cd "$3" && pwd)
SYSROOT=$(xcrun --sdk "$SDK" --show-sdk-path)
CC=$(xcrun --sdk "$SDK" -f clang)

copias() { find "$FF/Frameworks" -maxdepth 1 -name "$1*.framework" | wc -l | tr -d ' '; }
N_FFMPEG=$(copias FFmpegExec)
N_FFPROBE=$(copias FFprobeExec)
[ "$N_FFMPEG" -ge 1 ] && [ "$N_FFPROBE" -ge 1 ] || { echo "sem as cópias do executor em $FF/Frameworks" >&2; exit 1; }

D="$OUT/FFExecNode.framework"
rm -rf "$D" && mkdir -p "$D"
"$CC" -target "$ALVO" -isysroot "$SYSROOT" -O2 -Wall -dynamiclib \
  -DFFEXEC_COPIAS_FFMPEG="$N_FFMPEG" -DFFEXEC_COPIAS_FFPROBE="$N_FFPROBE" \
  -I"$NODE/include/node" -I"$FF/include" "$FF/ffexec/node.c" \
  -F"$FF/Frameworks" -framework libavutil -F"$NODE" -framework NodeMobile \
  -install_name @rpath/FFExecNode.framework/FFExecNode \
  -Wl,-rpath,@loader_path/.. -Wl,-rpath,@executable_path/Frameworks \
  -o "$D/FFExecNode"
cat > "$D/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>FFExecNode</string>
  <key>CFBundleIdentifier</key><string>io.github.thukao.terceiros.FFExecNode</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>FFExecNode</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleSupportedPlatforms</key><array><string>$PLIST_PLATAFORMA</string></array>
  <key>MinimumOSVersion</key><string>$IOS_MINIMO</string>
</dict>
</plist>
PLIST
plutil -lint "$D/Info.plist" > /dev/null

# O N-API vem do NodeMobile (ligação de dois níveis), o resto do sistema e da libavutil.
deps=$(xcrun otool -L "$D/FFExecNode" | awk 'NR > 2 {print $1}' | tr '\n' ' ')
for want in @rpath/NodeMobile.framework/NodeMobile @rpath/libavutil.framework/libavutil; do
  case " $deps" in *" $want "*) ;; *) echo "o FFExecNode não liga em $want: $deps" >&2; exit 1 ;; esac
done
binds=$(xcrun nm -m "$D/FFExecNode")
grep -qE '\(undefined\) external _napi_create_threadsafe_function \(from NodeMobile\)' <<< "$binds" \
  || { echo "o napi_* do FFExecNode não vem do NodeMobile" >&2; exit 1; }
exp=$(xcrun nm -gU "$D/FFExecNode")
grep -qE ' _napi_register_module_v1$' <<< "$exp" || { echo "o FFExecNode não exporta o napi_register_module_v1" >&2; exit 1; }
xcrun strip -x "$D/FFExecNode"
echo "[ffexec-node:$4] pronto: $D ($N_FFMPEG cópias do ffmpeg, $N_FFPROBE do ffprobe)"
