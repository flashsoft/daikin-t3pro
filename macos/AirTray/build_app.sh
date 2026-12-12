#!/usr/bin/env bash
# 一键编译并打包 macOS 菜单栏应用 AirTray.app（原生 Swift，无需第三方依赖）
# 用法:
#   ./build_app.sh            # 仅编译打包到 build/AirTray.app
#   ./build_app.sh --install  # 编译打包并安装到 /Applications/AirTray.app 后重启
set -euo pipefail

cd "$(dirname "$0")"
APP_DIR="build/AirTray.app"
SIGN_IDENTITY="${AIRTRAY_SIGN_IDENTITY:-AirTray Local Codesign}"

echo "==> Building Swift package (release)..."
swift build -c release

echo "==> Packaging ${APP_DIR}..."
rm -rf "${APP_DIR}"
mkdir -p "${APP_DIR}/Contents/MacOS"
cp ".build/release/AirTray" "${APP_DIR}/Contents/MacOS/AirTray"
cp "Info.plist" "${APP_DIR}/Contents/Info.plist"

# 优先使用固定的本地自签名证书：Bundle ID + 证书不变，重新编译不会反复弹蓝牙权限。
if security find-certificate -c "${SIGN_IDENTITY}" "$HOME/Library/Keychains/login.keychain-db" >/dev/null 2>&1; then
    echo "==> Signing with persistent identity: ${SIGN_IDENTITY}"
    if ! codesign --force --deep --sign "${SIGN_IDENTITY}" --identifier com.daikin.airtray "${APP_DIR}" 2>&1; then
        echo "!! 证书签名失败，回退到 adhoc 签名"
        codesign --force --deep --sign - --identifier com.daikin.airtray "${APP_DIR}"
    fi
else
    echo "==> Signing ad-hoc (no persistent certificate found)"
    codesign --force --deep --sign - --identifier com.daikin.airtray "${APP_DIR}"
fi

echo "==> Done: $(pwd)/${APP_DIR}"

if [[ "${1:-}" == "--install" ]]; then
    echo "==> Installing to /Applications/AirTray.app..."
    pkill -x AirTray 2>/dev/null || true
    sleep 1
    rm -rf /Applications/AirTray.app
    cp -R "${APP_DIR}" /Applications/AirTray.app
    # 去除可能存在的下载隔离属性
    xattr -dr com.apple.quarantine /Applications/AirTray.app 2>/dev/null || true
    open /Applications/AirTray.app
    echo "==> Installed and launched /Applications/AirTray.app"
fi
