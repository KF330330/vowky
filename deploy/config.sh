#!/bin/bash
# deploy/config.sh — VowKy 部署共享配置
# 用法: source deploy/config.sh

set -euo pipefail

# ============================================================
# 加载本地私有配置
# ============================================================
_CONFIG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ ! -f "${_CONFIG_DIR}/config.local.sh" ]]; then
    echo "✗ 缺少 deploy/config.local.sh" >&2
    echo "  请复制 config.local.sh.example 为 config.local.sh 并填入你的配置" >&2
    exit 1
fi
source "${_CONFIG_DIR}/config.local.sh"

# ============================================================
# 路径
# ============================================================
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VOWKY_DIR="${REPO_ROOT}/VowKy"
WEBSITE_DIR="${REPO_ROOT}/_local/website"
INFOPLIST="${VOWKY_DIR}/VowKy/Info.plist"
BUILD_DIR="${REPO_ROOT}/deploy/build"

# ============================================================
# 工具链（2026-08：需求「SpeechAnalyzer 极速引擎」要求 macOS 26 SDK）
# ============================================================
# 发版链路钉死 Xcode 26：目录缺失直接 fail，防止静默回落 16.2
# 打出不含 SpeechAnalyzer 功能的 DMG。回退构建用 VOWKY_DEVELOPER_DIR 覆盖。
VOWKY_XCODE26_DIR="/Applications/Xcode-26.app/Contents/Developer"
export DEVELOPER_DIR="${VOWKY_DEVELOPER_DIR:-${VOWKY_XCODE26_DIR}}"
if [[ ! -d "$DEVELOPER_DIR" ]]; then
    echo "✗ 工具链缺失: $DEVELOPER_DIR" >&2
    echo "  发版必须用 Xcode 26（SpeechAnalyzer 功能依赖 macOS 26 SDK）。" >&2
    echo "  安装到 /Applications/Xcode-26.app，或显式指定 VOWKY_DEVELOPER_DIR 覆盖。" >&2
    exit 1
fi

# ============================================================
# 签名 & 公证
# ============================================================
# Archive 默认用 Apple Development；本机没有该证书时可用环境变量覆盖
# （如 DEV_IDENTITY="Developer ID Application" make deploy）
DEV_IDENTITY="${DEV_IDENTITY:-Apple Development}"
# PROD_IDENTITY, TEAM_ID, NOTARY_PROFILE 从 config.local.sh 加载

# ============================================================
# Sparkle 增量更新工具
# ============================================================
# BinaryDelta 来自 Sparkle 官方分发包,锁在 2.8.1:增量包由用户手里旧版 app 内的框架来打(1.6.3 是 2.8.1),
# 工具不能比它新,免得生成旧框架认不得的格式。app 内框架 1.7.0 起是 2.10.1,认得旧格式。存放在独立目录,绝不放 ~/Library/Developer/Sparkle/bin
# ——避免连带引入 generate_appcast 被任何探测逻辑捡到、覆盖手写双语 appcast。
SPARKLE_TOOLS_DIR="${SPARKLE_TOOLS_DIR:-${HOME}/Library/Developer/VowKy/sparkle-tools-2.8.1}"
BINARY_DELTA_BIN="${SPARKLE_TOOLS_DIR}/bin/BinaryDelta"
# sign_update（给更新包、增量包、工具镜像清单盖 EdDSA 章）也取自这个目录，各脚本先找这里。
# 原先靠 ~/Library/Developer/Sparkle/bin 下一条指向 Xcode 构建缓存的软链：Sparkle 改成仓库内的预编译包后
# （2026-11-12），构建不再往缓存里放这个工具，缓存一清软链就断。
SIGN_UPDATE_FIXED="${SPARKLE_TOOLS_DIR}/bin/sign_update"

# ============================================================
# 服务器
# ============================================================
# SERVER 从 config.local.sh 加载
DOMAIN="vowky.com"
WEB_ROOT="/var/www/vowky/prod"

# ============================================================
# 环境变量（固定 prod）
# ============================================================
ENV="prod"
SIGN_IDENTITY="$PROD_IDENTITY"
NOTARIZE=true
export ENV SIGN_IDENTITY DOMAIN WEB_ROOT NOTARIZE

# ============================================================
# 辅助函数
# ============================================================

# 从 Info.plist 读取版本号 (CFBundleShortVersionString)
get_version() {
    /usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$INFOPLIST"
}

# 从 Info.plist 读取 build number (CFBundleVersion)
get_build() {
    /usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$INFOPLIST"
}

# 格式化输出
log_info()  { echo "▸ $*"; }
log_ok()    { echo "✓ $*"; }
log_warn()  { echo "⚠ $*"; }
log_error() { echo "✗ $*" >&2; }

# 断点续传 + 重试的 rsync。--partial-dir 把半成品放隐藏子目录，中断后下次只续传缺失部分
# （跨境大 DMG 必备）；--timeout 检测卡死好触发重试。rsync 会自动把 partial-dir 排除出 --delete。
# 用法: rsync_retry <rsync 参数...>
rsync_retry() {
    local attempt max=6
    for attempt in $(seq 1 "$max"); do
        rsync --partial-dir=.rsync-partial-vowky --timeout=120 "$@" && return 0
        log_warn "rsync 第 ${attempt}/${max} 次中断（断点已保留），$((attempt*5))s 后续传重试..."
        sleep $((attempt*5))
    done
    log_error "rsync 重试 ${max} 次仍失败"
    return 1
}
