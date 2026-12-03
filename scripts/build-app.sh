#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
APP_NAME="TermFlow"
OUT_APP="${PROJECT_ROOT}/${APP_NAME}.app"
INSTALL_TO_APPLICATIONS=false

for arg in "$@"; do
    case "$arg" in
        --install)
            INSTALL_TO_APPLICATIONS=true
            ;;
        -h|--help)
            echo "用法: $0 [--install]"
            echo "  --install  构建完成后同步安装到 /Applications/${APP_NAME}.app 并刷新 LaunchServices"
            exit 0
            ;;
        *)
            echo "未知参数: $arg" >&2
            exit 1
            ;;
    esac
done

cd "${PROJECT_ROOT}"

echo "==> [1/5] 生成 macOS 应用图标..."
swift "${PROJECT_ROOT}/Packaging/generate_icon.swift"

echo "==> [2/5] 构建 Release 二进制..."
swift build -c release

BIN_DIR="$(swift build -c release --show-bin-path)"
EXECUTABLE_PATH="${BIN_DIR}/${APP_NAME}"
if [[ ! -x "${EXECUTABLE_PATH}" ]]; then
    echo "错误：未找到构建产物 ${EXECUTABLE_PATH}" >&2
    exit 1
fi

echo "==> [3/5] 在临时暂存目录组装 ${APP_NAME}.app..."
STAGE_DIR="$(mktemp -d "${PROJECT_ROOT}/.${APP_NAME}.stage.XXXXXX")"
INSTALL_STAGE_APP=""
cleanup() {
    if [[ -n "${STAGE_DIR:-}" && -e "${STAGE_DIR}" ]]; then
        rm -rf "${STAGE_DIR}"
    fi
    if [[ -n "${INSTALL_STAGE_APP:-}" && -e "${INSTALL_STAGE_APP}" ]]; then
        rm -rf "${INSTALL_STAGE_APP}"
    fi
}
trap cleanup EXIT

STAGE_APP="${STAGE_DIR}/${APP_NAME}.app"
mkdir -p "${STAGE_APP}/Contents/MacOS" "${STAGE_APP}/Contents/Resources"

cp "${EXECUTABLE_PATH}" "${STAGE_APP}/Contents/MacOS/${APP_NAME}"
chmod +x "${STAGE_APP}/Contents/MacOS/${APP_NAME}"
cp "${PROJECT_ROOT}/Packaging/Info.plist" "${STAGE_APP}/Contents/Info.plist"
cp "${PROJECT_ROOT}/Packaging/TermFlow.icns" "${STAGE_APP}/Contents/Resources/TermFlow.icns"
printf 'APPL????' > "${STAGE_APP}/Contents/PkgInfo"

echo "==> [4/5] 在暂存目录执行 Ad-Hoc 代码签名与完整性校验..."
codesign --force --deep --sign - "${STAGE_APP}"
plutil -lint "${STAGE_APP}/Contents/Info.plist"
codesign --verify --deep --strict "${STAGE_APP}"

OUT_BACKUP="${PROJECT_ROOT}/.${APP_NAME}.app.backup-$$"
rm -rf "${OUT_BACKUP}"
if [[ -e "${OUT_APP}" ]]; then
    mv "${OUT_APP}" "${OUT_BACKUP}"
fi
if ! mv "${STAGE_APP}" "${OUT_APP}"; then
    if [[ -e "${OUT_BACKUP}" ]]; then
        mv "${OUT_BACKUP}" "${OUT_APP}" || true
    fi
    echo "错误：原子替换 ${OUT_APP} 失败，已回滚旧版本" >&2
    exit 1
fi
rm -rf "${OUT_BACKUP}"

echo "==> [5/5] 构建完成：${OUT_APP}"

if [[ "${INSTALL_TO_APPLICATIONS}" == "true" ]]; then
    TARGET_APP="/Applications/${APP_NAME}.app"
    INSTALL_STAGE_APP="/Applications/.${APP_NAME}.app.staging-$$"
    INSTALL_BACKUP_APP="/Applications/.${APP_NAME}.app.backup-$$"
    echo "==> 安装到 ${TARGET_APP}（暂存验签后原子替换）..."
    rm -rf "${INSTALL_STAGE_APP}" "${INSTALL_BACKUP_APP}"
    ditto "${OUT_APP}" "${INSTALL_STAGE_APP}"
    plutil -lint "${INSTALL_STAGE_APP}/Contents/Info.plist"
    codesign --verify --deep --strict "${INSTALL_STAGE_APP}"
    if [[ -e "${TARGET_APP}" ]]; then
        mv "${TARGET_APP}" "${INSTALL_BACKUP_APP}"
    fi
    if ! mv "${INSTALL_STAGE_APP}" "${TARGET_APP}"; then
        if [[ -e "${INSTALL_BACKUP_APP}" ]]; then
            mv "${INSTALL_BACKUP_APP}" "${TARGET_APP}" || true
        fi
        echo "错误：替换 ${TARGET_APP} 失败，已回滚旧版本" >&2
        exit 1
    fi
    INSTALL_STAGE_APP=""
    rm -rf "${INSTALL_BACKUP_APP}"
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "${TARGET_APP}"
    echo "==> 已完成安装并注册：${TARGET_APP}"
fi
