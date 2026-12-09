#!/usr/bin/env bash
# 用 Android SDK 命令行工具手工构建可安装的 APK。
# 优点：不需要 Gradle、不需要 gradle-wrapper.jar、不需要联网下载依赖。
# 流程：aapt2 link -> javac -> d8 -> 合入 classes.dex -> zipalign -> apksigner
set -euo pipefail

SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-/usr/local/lib/android/sdk}}"
BT=$(ls -d "$SDK"/build-tools/*/ 2>/dev/null | sort -V | tail -1)
BT="${BT%/}"
PLATFORM="$SDK/platforms/android-34"
if [ ! -d "$PLATFORM" ]; then
  PLATFORM=$(ls -d "$SDK"/platforms/android-*/ 2>/dev/null | sort -V | tail -1)
  PLATFORM="${PLATFORM%/}"
fi
AJAR="$PLATFORM/android.jar"

echo "ANDROID SDK : $SDK"
echo "build-tools : $BT"
echo "platform    : $PLATFORM"
[ -f "$AJAR" ]    || { echo "找不到 android.jar"; exit 1; }
[ -x "$BT/aapt2" ] || { echo "找不到 aapt2"; exit 1; }

rm -rf build
mkdir -p build/gen build/classes build/dex

# 1) Manifest + assets(game.html) -> 基础 APK
"$BT/aapt2" link \
  -o build/base.apk \
  -I "$AJAR" \
  --manifest app/src/main/AndroidManifest.xml \
  -A app/src/main/assets \
  --java build/gen \
  --min-sdk-version 21 --target-sdk-version 34

# 2) 编译 Java（源码不引用任何 R 资源，因此无需处理 aapt2 生成的 R.java）
javac -nowarn -source 8 -target 8 \
  -classpath "$AJAR" \
  -d build/classes \
  app/src/main/java/com/yuanbao/farm/MainActivity.java

# 3) class -> classes.dex
mapfile -d '' CLASSES < <(find build/classes -name '*.class' -print0)
"$BT/d8" --lib "$AJAR" --min-api 21 --output build/dex "${CLASSES[@]}"

# 4) 把 classes.dex 加入 APK 根目录
cp build/base.apk build/unsigned.apk
( cd build/dex && zip -q ../unsigned.apk classes.dex )

# 5) 四字节对齐（必须在签名之前）
"$BT/zipalign" -f 4 build/unsigned.apk build/aligned.apk

# 6) 生成调试密钥并签名（v1 + v2，Android 5.0+ 均可安装）
keytool -genkeypair -v -keystore build/debug.keystore \
  -alias androiddebugkey -storepass android -keypass android \
  -keyalg RSA -keysize 2048 -validity 10000 \
  -dname "CN=Android Debug,O=Android,C=US" > /dev/null 2>&1

"$BT/apksigner" sign \
  --ks build/debug.keystore \
  --ks-pass pass:android --key-pass pass:android \
  --out app-debug.apk build/aligned.apk

"$BT/apksigner" verify --verbose app-debug.apk
echo "--- 产物 ---"
ls -lh app-debug.apk
