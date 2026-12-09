# 种田物语 · 阶段 2 APK 构建仓库

把单文件 HTML 游戏封装成**可直接在 Android 手机安装**的 APK。

## 它是怎么出包的
`push` 到 `main` 会自动触发 `.github/workflows/build-apk.yml`，在 GitHub 托管的
`ubuntu-latest` runner 上用其自带的 Android SDK 命令行工具构建：

`aapt2 link` → `javac` → `d8` → 合入 `classes.dex` → `zipalign` → `apksigner`

不需要 Gradle、不需要 gradle-wrapper.jar、不需要联网下载依赖。
产物在 Actions 页面的 **Artifacts → farm-game-apk**，解压即 `app-debug.apk`。

## 目录
- `app/src/main/assets/game.html`：游戏本体（当前为阶段 2）
- `app/src/main/java/.../MainActivity.java`：全屏 WebView 壳
- `app/src/main/AndroidManifest.xml`：强制横屏、全屏主题
- `scripts/build.sh`：手工构建脚本

## 换成下一阶段
只需把新的单文件 HTML 覆盖到 `app/src/main/assets/game.html` 再 push，
Actions 会自动产出新 APK，Java / Manifest / 脚本都不用改。

## 安装
把 `app-debug.apk` 传到手机，允许「安装未知来源应用」后点击安装即可。
调试签名仅用于自测分发，不要用于应用商店上架。

## 安全
本仓库不包含任何访问令牌。用于推送代码的凭据只存在于本地，
不要把它写进任何文件、提交记录或 workflow。
