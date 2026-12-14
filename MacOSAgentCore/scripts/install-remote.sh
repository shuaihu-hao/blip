#!/usr/bin/env bash
set -euo pipefail

REPO="shuaihu-hao/macos-agent"
APP_NAME="MacOSAgent"
TMP_DIR="$(mktemp -d)"
DMG_FILE="${TMP_DIR}/${APP_NAME}.dmg"
MOUNT_POINT="${TMP_DIR}/mnt"

cleanup() {
    hdiutil detach "${MOUNT_POINT}" -quiet 2>/dev/null || true
    rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

echo "==> Fetching latest release from ${REPO}..."
DMG_URL="$(curl -fsSL "https://api.github.com/repos/${REPO}/releases/latest" \
    | grep -Eo 'https://[^"]+\.dmg' | head -n 1)"

if [[ -z "${DMG_URL}" ]]; then
    echo "Error: Could not find a .dmg asset in the latest GitHub release." >&2
    exit 1
fi

echo "==> Downloading ${DMG_URL}..."
curl -fL --progress-bar "${DMG_URL}" -o "${DMG_FILE}"

echo "==> Mounting and installing to /Applications/${APP_NAME}.app..."
mkdir -p "${MOUNT_POINT}"
hdiutil attach "${DMG_FILE}" -mountpoint "${MOUNT_POINT}" -nobrowse -quiet

pkill -x "MacOSAgentApp" 2>/dev/null || true
rm -rf "/Applications/${APP_NAME}.app"
cp -R "${MOUNT_POINT}/${APP_NAME}.app" "/Applications/${APP_NAME}.app"
xattr -dr com.apple.quarantine "/Applications/${APP_NAME}.app" 2>/dev/null || true

echo "==> Launching ${APP_NAME}..."
open "/Applications/${APP_NAME}.app"

echo ""
echo "${APP_NAME} installed successfully!"
echo "Tip: Enable '${APP_NAME}' in System Settings -> Privacy & Security -> Accessibility."
