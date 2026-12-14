#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="MacOSAgent"
SRC_APP="${ROOT_DIR}/dist/${APP_NAME}.app"
TARGET_APP="/Applications/${APP_NAME}.app"

if [[ ! -d "${SRC_APP}" ]]; then
    echo "==> ${SRC_APP} not found, building first..."
    bash "${ROOT_DIR}/scripts/build_app.sh"
fi

echo "==> Stopping existing ${APP_NAME} if running..."
pkill -x "MacOSAgentApp" 2>/dev/null || true

echo "==> Installing to ${TARGET_APP}..."
rm -rf "${TARGET_APP}"
cp -R "${SRC_APP}" "${TARGET_APP}"
xattr -dr com.apple.quarantine "${TARGET_APP}" 2>/dev/null || true

echo "==> Launching ${APP_NAME}..."
open "${TARGET_APP}"

echo ""
echo "Installed ${TARGET_APP} successfully!"
echo "Tip: Grant Accessibility permission to '${APP_NAME}' in System Settings -> Privacy & Security -> Accessibility."
