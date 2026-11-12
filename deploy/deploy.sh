#!/bin/bash
# deploy/deploy.sh — VowKy 主部署入口
# 用法: ./deploy/deploy.sh
# 步骤: 构建 → 上传网站 → 上传 DMG → 生成 appcast.xml → 创建 GitHub Release

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# >>> ship-gate（上线闸 D2 段〇：固定副本）
# 部署只从「要发的提交 X」的固定分离副本构建：主仓工作区与别的会话共用，构建期间被改了再改回，前后核 HEAD 与干净都查不出。
# 主仓里运行：X＝HEAD → 建或复用 ~/Library/Caches/ship-gate/vowky-build/<X 前 12 位>（复用前核 HEAD 与干净，不符删掉重建）
# → 拷入构建要读的被忽略文件（deploy/config.local.sh 拷贝；_local/website 符号链接回主仓）→ 带 VOWKY_PINNED_SHA=X
# 转去执行副本里的本脚本。副本里运行（VOWKY_PINNED_SHA 已设）：核「本脚本所在仓就是该副本、HEAD 等于 X、副本干净」，
# 不符退出 6（VOWKY_PINNED_SHA 只在副本里有效，在别处手设即退 6）。部署成功后删副本；失败保留，供 make deploy-resume 续用。
# 本机没装上线闸（如别人克隆本仓）时跳过检查与副本，照旧在当前树构建；HEAD 为空或 ship_ci 不可执行一律退 6。
# SHIP_GATE_DRILL=1＝演练：不建副本、不读 config、不构建、不连网，只在当前树做入口 deploy 的检查（SHIP_GATE_DRILL_SHA
# 只在演练模式读），给了 SHIP_GATE_DRILL_ARTIFACT 再做入口 upload 的检查，然后一律退 6。运行器内部的 SHIP_GATE_RUN 照常透传。
if [ -z "${HOME:-}" ]; then
    echo "FAIL ship-gate HOME 为空，找不到上线闸，未部署" >&2
    exit 6
fi
SG_DIR="${HOME}/.claude/hooks/ship-gate"
SG_SHIP_CI="${SG_DIR}/ship_ci"
SG_CACHE="${HOME}/Library/Caches/ship-gate/vowky-build"
SG_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd -P)"
SG_ON=0
if [ -d "${SG_DIR}" ]; then
    if [ ! -f "${SG_SHIP_CI}" ] || [ ! -x "${SG_SHIP_CI}" ]; then
        echo "FAIL ship-gate 上线闸 ${SG_SHIP_CI} 不可执行，未部署" >&2
        exit 6
    fi
    SG_ON=1
elif [ "${SHIP_GATE_DRILL:-}" = "1" ]; then   # 演练永远不部署：没走到检查也一样
    echo "FAIL ship-gate 演练模式：本机没装上线闸 ${SG_DIR}，没做检查，未部署" >&2
    exit 6
fi
sg_is_sha() {   # $1 是 40 位小写十六进制提交号 → 0
    case "$1" in *[!0-9a-f]*|"") return 1 ;; esac
    [ "${#1}" -eq 40 ]
}
sg_base() {     # 远端 master 是 $1 的祖先时输出它（作 --base，相对公开版本的改动都要审过），否则输出空
    local rem
    if rem="$(git -C "${SG_ROOT}" rev-parse -q --verify refs/remotes/origin/master)" &&
       git -C "${SG_ROOT}" merge-base --is-ancestor "${rem}" "$1" 2>/dev/null; then
        echo "${rem}"
    fi
}
sg_tree_ok() {  # $1＝目录；它是某个 git 工作树的根、HEAD 等于 $2、git status --porcelain 为空 → 0
    local top head st
    top="$(git -C "$1" rev-parse --show-toplevel 2>/dev/null)" || return 1
    [ "$(cd "${top}" && pwd -P)" = "$(cd "$1" && pwd -P)" ] || return 1
    head="$(git -C "$1" rev-parse -q --verify 'HEAD^{commit}')" || return 1
    [ "${head}" = "$2" ] || return 1
    st="$(git -C "$1" status --porcelain --untracked-files=normal)" || return 1
    [ -z "${st}" ] || return 1
    # 只按仓内 .gitignore 忽略时也不许有未跟踪文件：副本共享主仓的 .git/info/exclude 与全局忽略，被它们藏起来的
    # .swift 等 status 看不到，xcodegen 却按目录照样收进包（config.local.sh、_local/、构建产物由仓内 .gitignore 忽略）
    st="$(git -C "$1" ls-files --others --exclude-per-directory=.gitignore)" || return 1
    [ -z "${st}" ] || return 1
    # 已跟踪文件被标 assume-unchanged（ls-files -v 小写标记）或 skip-worktree（S）后再改，status 也看不到：有这种条目即不干净
    st="$(git -C "$1" ls-files -v)" || return 1
    local rc=0
    grep -q '^[[:lower:]S] ' <<< "${st}" || rc=$?
    [ "${rc}" -eq 1 ]   # 1＝没有这种条目；0＝有；2＝grep 出错，都算不干净
}
if [ "${SHIP_GATE_DRILL:-}" = "1" ]; then
    if ! SG_SHA="$(git -C "${SG_ROOT}" rev-parse -q --verify 'HEAD^{commit}')"; then
        echo "FAIL ship-gate 演练模式：取不到 ${SG_ROOT} 的 HEAD 提交，未部署" >&2
        exit 6
    fi
    SG_SHA="${SHIP_GATE_DRILL_SHA:-${SG_SHA}}"   # 只在演练模式读
    SG_BASE="$(sg_base "${SG_SHA}")"
    if "${SG_SHIP_CI}" check vowky --entry deploy --sha "${SG_SHA}" ${SG_BASE:+--base "${SG_BASE}"}; then
        SG_RC=0
    else
        SG_RC=$?
    fi
    SG_RC2="未做（没给 SHIP_GATE_DRILL_ARTIFACT）"
    if [ -n "${SHIP_GATE_DRILL_ARTIFACT:-}" ]; then
        if "${SG_SHIP_CI}" check vowky --entry upload --sha "${SG_SHA}" --artifact "${SHIP_GATE_DRILL_ARTIFACT}"; then
            SG_RC2=0
        else
            SG_RC2=$?
        fi
    fi
    echo "FAIL ship-gate 演练模式：入口 deploy 检查 ${SG_SHA:0:12} 退出码 ${SG_RC}，入口 upload 检查退出码 ${SG_RC2}，未部署" >&2
    exit 6
fi
if [ -n "${VOWKY_PINNED_SHA:-}" ]; then
    SG_EXPECT=""
    if sg_is_sha "${VOWKY_PINNED_SHA}"; then
        SG_EXPECT="$(cd "${SG_CACHE}/${VOWKY_PINNED_SHA:0:12}" 2>/dev/null && pwd -P || true)"
    fi
    if [ -z "${SG_EXPECT}" ] || [ "${SG_ROOT}" != "${SG_EXPECT}" ]; then
        echo "FAIL ship-gate VOWKY_PINNED_SHA 只在固定副本 ${SG_CACHE}/<提交前 12 位> 里有效，本脚本在 ${SG_ROOT}，未部署" >&2
        exit 6
    fi
    if ! sg_tree_ok "${SG_ROOT}" "${VOWKY_PINNED_SHA}"; then
        echo "FAIL ship-gate 固定副本 ${SG_ROOT} 的 HEAD 不是 ${VOWKY_PINNED_SHA:0:12} 或不干净，未部署（回主仓重跑会删掉重建）" >&2
        exit 6
    fi
    sg_remove_copy() {   # 部署成功（退出码 0）才删副本；失败保留，供 make deploy-resume 续用
        local rc=$? gd
        [ "${rc}" -eq 0 ] || return 0
        cd /
        if gd="$(git -C "${SG_ROOT}" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" &&
           git --git-dir="${gd}" worktree remove --force "${SG_ROOT}"; then
            echo "✓ 已删除固定副本 ${SG_ROOT}"
        else
            echo "⚠ 固定副本 ${SG_ROOT} 没删掉，可手动 git worktree remove --force" >&2
        fi
    }
    trap sg_remove_copy EXIT
    echo "▸ 上线闸：在固定副本 ${SG_ROOT} 里部署 ${VOWKY_PINNED_SHA:0:12}"
elif [ "${SG_ON}" = "1" ]; then
    if ! SG_X="$(git -C "${SG_ROOT}" rev-parse -q --verify 'HEAD^{commit}')" || ! sg_is_sha "${SG_X}"; then
        echo "FAIL ship-gate 取不到 ${SG_ROOT} 的 HEAD 提交，未部署" >&2
        exit 6
    fi
    SG_COPY="${SG_CACHE}/${SG_X:0:12}"
    if [ -e "${SG_COPY}" ] || [ -L "${SG_COPY}" ]; then
        if sg_tree_ok "${SG_COPY}" "${SG_X}" &&
           [ "$(git -C "${SG_COPY}" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" = \
             "$(git -C "${SG_ROOT}" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" ]; then
            echo "▸ 上线闸：复用固定副本 ${SG_COPY}"
        else
            echo "▸ 上线闸：固定副本 ${SG_COPY} 的 HEAD 不是 ${SG_X:0:12}、不干净或不属于本仓，删掉重建"
            git -C "${SG_ROOT}" worktree remove --force --force "${SG_COPY}" >/dev/null 2>&1 || true
            rm -rf "${SG_COPY}"
        fi
    fi
    if [ ! -e "${SG_COPY}" ]; then
        mkdir -p "${SG_CACHE}"
        if ! git -C "${SG_ROOT}" worktree add -f --detach "${SG_COPY}" "${SG_X}"; then
            echo "FAIL ship-gate 建固定副本 ${SG_COPY} 失败，未部署" >&2
            exit 6
        fi
        echo "▸ 上线闸：已建固定副本 ${SG_COPY}（${SG_X:0:12}）"
    fi
    if [ -f "${SG_ROOT}/deploy/config.local.sh" ]; then
        cp -p "${SG_ROOT}/deploy/config.local.sh" "${SG_COPY}/deploy/config.local.sh"
    fi
    if [ -e "${SG_ROOT}/_local/website" ]; then   # _local 须是真目录（.gitignore 的 _local/ 只认目录），里面再链回主仓
        mkdir -p "${SG_COPY}/_local"
        ln -sfn "${SG_ROOT}/_local/website" "${SG_COPY}/_local/website"
    fi
    if ! sg_tree_ok "${SG_COPY}" "${SG_X}"; then
        echo "FAIL ship-gate 拷入被忽略文件后固定副本 ${SG_COPY} 不干净，未部署" >&2
        exit 6
    fi
    cd "${SG_COPY}"
    exec env VOWKY_PINNED_SHA="${SG_X}" RESUME="${RESUME:-}" SKIP_NOTARIZE="${SKIP_NOTARIZE:-}" \
        /bin/bash "${SG_COPY}/deploy/deploy.sh" "$@"
else
    echo "（本机没装上线闸 ${SG_DIR}，跳过部署前检查与固定副本，在当前树构建）" >&2
fi
# <<< ship-gate
source "${SCRIPT_DIR}/config.sh"
# >>> ship-gate（上线闸 D2 段一：入口 deploy）
# 构建之前查「要发的提交（固定副本的 HEAD）测过、审过、主仓干净没有」（登记入口 vowky/deploy），早拦免得白跑构建与公证。
# 远端 master 是它的祖先时作 --base。不过退 6。本机没装上线闸时段〇已提示跳过。
if [ "${SG_ON}" = "1" ]; then
    if ! SG_SHA="$(git -C "${SG_ROOT}" rev-parse -q --verify 'HEAD^{commit}')"; then
        echo "FAIL ship-gate 取不到 ${SG_ROOT} 的 HEAD 提交，未部署" >&2
        exit 6
    fi
    SG_BASE="$(sg_base "${SG_SHA}")"
    if "${SG_SHIP_CI}" check vowky --entry deploy --sha "${SG_SHA}" ${SG_BASE:+--base "${SG_BASE}"}; then
        SG_RC=0
    else
        SG_RC=$?
    fi
    if [ "${SG_RC}" -ne 0 ]; then
        echo "FAIL ship-gate 上线闸拒绝部署 ${SG_SHA:0:12}（ship_ci check 入口 deploy 退出码 ${SG_RC}，原因见上方 [上线闸] 行），未构建" >&2
        exit 6
    fi
fi
# <<< ship-gate

log_info "部署 VowKy → ${DOMAIN}"

# ============================================================
# 1. 构建
# ============================================================
log_info "开始构建..."
"${SCRIPT_DIR}/build.sh"

VERSION="$(get_version)"
BUILD="$(get_build)"
DMG_NAME="VowKy-${VERSION}.dmg"
DMG_PATH="${BUILD_DIR}/dmg/${DMG_NAME}"
RELEASE_NOTES_PATH="${VOWKY_DIR}/VowKy/Resources/ReleaseNotes/${VERSION}.md"          # 中文
EN_RELEASE_NOTES_PATH="${VOWKY_DIR}/VowKy/Resources/ReleaseNotes/${VERSION}.en.md"    # 英文

if [ ! -f "${DMG_PATH}" ]; then
    log_error "DMG 不存在: ${DMG_PATH}"
    exit 1
fi
# >>> ship-gate（上线闸 D2 段二：入口 upload）
# 第一次远端写之前查「要传的这个 DMG 就是测过的提交打的」（登记入口 vowky/upload）：DMG 旁来源记录
# （build.sh 写的 <DMG>.provenance.json）的提交等于段一的提交、不脏、大小与 sha256 和文件实算相同。不过退 6。
if [ "${SG_ON}" = "1" ]; then
    if "${SG_SHIP_CI}" check vowky --entry upload --sha "${SG_SHA}" --artifact "${DMG_PATH}"; then
        SG_RC=0
    else
        SG_RC=$?
    fi
    if [ "${SG_RC}" -ne 0 ]; then
        echo "FAIL ship-gate 上线闸拒绝上传 ${DMG_NAME}（${SG_SHA:0:12}，ship_ci check 入口 upload 退出码 ${SG_RC}，原因见上方 [上线闸] 行），未上传" >&2
        exit 6
    fi
fi
# <<< ship-gate

# 版本说明强制要求存在且非空（中英双语）：appcast 与 GitHub Release 都需要它
for rn_path in "${RELEASE_NOTES_PATH}" "${EN_RELEASE_NOTES_PATH}"; do
    if [ ! -f "${rn_path}" ]; then
        log_error "缺少版本说明文件: ${rn_path}"
        log_error "每个版本都必须有中英两份 release notes（{ver}.md=中文，{ver}.en.md=英文；用户在 Sparkle 弹窗里能看到）"
        exit 1
    fi
    if [ ! -s "${rn_path}" ]; then
        log_error "版本说明文件为空: ${rn_path}"
        exit 1
    fi
done
log_ok "Release notes（中英双语）: ${RELEASE_NOTES_PATH} + ${EN_RELEASE_NOTES_PATH}"

# ============================================================
# 1.5 给更新包盖 EdDSA 章（在第一次往远端写之前做完）
# ============================================================
# appcast 里没有 sparkle:edSignature 的更新，用户端的 Sparkle 会直接拒装。所以工具找不到、盖章失败都在这里停下，
# 不再警告一句照发；这时还没往服务器和 GitHub 写过任何东西。
SIGN_UPDATE_BIN=""
for candidate in \
    "${SIGN_UPDATE_FIXED}" \
    "$(which sign_update 2>/dev/null || true)" \
    "/usr/local/bin/sign_update" \
    "${HOME}/Library/Developer/Sparkle/bin/sign_update" \
    "$(find /Applications -name sign_update -maxdepth 5 2>/dev/null | head -1)" \
    "$(find "${HOME}/Library/Developer" -name sign_update -maxdepth 5 2>/dev/null | head -1)"; do
    if [ -n "$candidate" ] && [ -x "$candidate" ]; then
        SIGN_UPDATE_BIN="$candidate"
        break
    fi
done
if [ -z "$SIGN_UPDATE_BIN" ]; then
    log_error "未找到 Sparkle sign_update，没法给更新包盖章（先找的是 ${SIGN_UPDATE_FIXED}）"
    log_error "把 Sparkle 官方分发包里的 bin/ 放到 ${SPARKLE_TOOLS_DIR}/bin/ 后重跑；什么都还没上传"
    exit 1
fi
log_info "使用 Sparkle sign_update: ${SIGN_UPDATE_BIN}"
# sign_update 输出格式: sparkle:edSignature="xxx" length="yyy"
SPARKLE_SIGNATURE=$("${SIGN_UPDATE_BIN}" "${DMG_PATH}" 2>/dev/null || true)
if [[ "$SPARKLE_SIGNATURE" != *'sparkle:edSignature="'* ]]; then
    log_error "sign_update 没盖上章（多半是钥匙串里的 Sparkle 私钥没放行：弹框时点「始终允许」后重跑）；什么都还没上传"
    exit 1
fi
log_ok "EdDSA 签名成功"

# ============================================================
# 2. 上传网站（替换下载链接为带版本号的文件名）
# ============================================================
log_info "上传网站到 ${SERVER}:${WEB_ROOT}/site/..."
ssh "${SERVER}" "mkdir -p ${WEB_ROOT}/site ${WEB_ROOT}/downloads"

# 创建临时目录，替换下载链接后上传
SITE_STAGING="${BUILD_DIR}/site-staging"
rm -rf "${SITE_STAGING}"
cp -R "${WEBSITE_DIR}" "${SITE_STAGING}"
# 下载链接已改为指向 GitHub Releases，无需替换文件名

# --exclude appcast.xml：appcast 不属于网站源（在 step 5 单独上传）。
# 若被 --delete 误删，而后续步骤（如 GitHub 上传）中断没走到 step 5，
# 服务器 appcast 就会缺失 → 线上 /appcast.xml 404 → 所有用户自动更新全挂。
rsync_retry -avz --delete --exclude='appcast.xml' \
    "${SITE_STAGING}/" \
    "${SERVER}:${WEB_ROOT}/site/"
rm -rf "${SITE_STAGING}"
log_ok "网站上传完成"

# ============================================================
# 3. 上传 DMG
# ============================================================
log_info "上传 DMG 到 ${SERVER}:${WEB_ROOT}/downloads/..."
rsync_retry -avz \
    "${DMG_PATH}" \
    "${SERVER}:${WEB_ROOT}/downloads/"
log_ok "DMG 上传完成: ${DMG_NAME}"

# 创建 latest 符号链接
log_info "创建 VowKy-latest.dmg 符号链接..."
ssh "${SERVER}" "cd ${WEB_ROOT}/downloads && ln -sf '${DMG_NAME}' VowKy-latest.dmg"
log_ok "符号链接已创建"

# ============================================================
# 4. 生成 appcast.xml
# ============================================================
log_info "生成 appcast.xml..."

DMG_SIZE_BYTES=$(wc -c < "${DMG_PATH}" | tr -d ' ')
PUB_DATE=$(date -u +"%a, %d %b %Y %H:%M:%S %z")
DOWNLOAD_URL="https://github.com/KF330330/vowky/releases/download/v${VERSION}/${DMG_NAME}"
GITHUB_RELEASES_URL="https://github.com/KF330330/vowky/releases/latest"

# 构建 sparkle:edSignature 属性（章在 1.5 盖好了）
# 只提取 edSignature，length 已在模板中由 DMG_SIZE_BYTES 提供
EDDSA_SIG=$(echo "$SPARKLE_SIGNATURE" | grep -o 'sparkle:edSignature="[^"]*"')
EDDSA_ATTR=" ${EDDSA_SIG}"

# ============================================================
# 4.5 生成 delta 增量包(best-effort:任一环失败只降级为全量更新,绝不阻塞发版)
# ============================================================
# 老用户更新时模型(261M)跨版本字节不变,delta 只含真实变化(几十 MB 量级)。
# before/after 两棵树都取自 DMG 挂载点:before=服务器上一版(用户实际拿到的字节),
# after=本次待发 DMG —— 保证 delta 路径与全量路径装出的 app 逐字节一致,下一版才能接力。
DELTAS_BLOCK=""
DELTA_WORK_DIR="${BUILD_DIR}/delta"
DELTA_MOUNT_OLD="${DELTA_WORK_DIR}/mnt-old"
DELTA_MOUNT_NEW="${DELTA_WORK_DIR}/mnt-new"

cleanup_delta_mounts() {
    hdiutil detach "${DELTA_MOUNT_OLD}" -quiet 2>/dev/null || true
    hdiutil detach "${DELTA_MOUNT_NEW}" -quiet 2>/dev/null || true
}

generate_delta() {
    if [ ! -x "${BINARY_DELTA_BIN}" ]; then
        log_warn "BinaryDelta 不在位(${BINARY_DELTA_BIN}),跳过 delta 生成"
        return 1
    fi
    if [ -z "${SIGN_UPDATE_BIN}" ]; then
        log_warn "sign_update 不在位,delta 无法签名,跳过 delta 生成"
        return 1
    fi

    cleanup_delta_mounts
    rm -rf "${DELTA_WORK_DIR}"
    mkdir -p "${DELTA_MOUNT_OLD}" "${DELTA_MOUNT_NEW}"

    # 找服务器上一版 DMG(严格版本号命名,排除当前版本与 latest 符号链接,版本排序取最高)
    local prev_dmg_name
    prev_dmg_name="$(ssh "${SERVER}" "ls ${WEB_ROOT}/downloads/" 2>/dev/null \
        | grep -E '^VowKy-[0-9]+\.[0-9]+\.[0-9]+\.dmg$' \
        | grep -v "^VowKy-${VERSION}\.dmg$" \
        | sort -V | tail -1 || true)"
    if [ -z "${prev_dmg_name}" ]; then
        log_warn "服务器无上一版 DMG,跳过 delta 生成"
        return 1
    fi
    log_info "delta 基线: ${prev_dmg_name}(从服务器拉取)"
    rsync_retry -az "${SERVER}:${WEB_ROOT}/downloads/${prev_dmg_name}" "${DELTA_WORK_DIR}/" || return 1

    hdiutil attach "${DELTA_WORK_DIR}/${prev_dmg_name}" -nobrowse -readonly -mountpoint "${DELTA_MOUNT_OLD}" -quiet || return 1
    hdiutil attach "${DMG_PATH}" -nobrowse -readonly -mountpoint "${DELTA_MOUNT_NEW}" -quiet || { cleanup_delta_mounts; return 1; }

    local old_app="${DELTA_MOUNT_OLD}/VowKy.app" new_app="${DELTA_MOUNT_NEW}/VowKy.app"
    if [ ! -d "${old_app}" ] || [ ! -d "${new_app}" ]; then
        log_warn "DMG 挂载点里找不到 VowKy.app,跳过 delta 生成"
        cleanup_delta_mounts
        return 1
    fi

    # deltaFrom 以老包 Info.plist 的 CFBundleVersion 为准(即用户已装版本的 build 号)
    local old_build
    old_build="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "${old_app}/Contents/Info.plist" 2>/dev/null || true)"
    if [ -z "${old_build}" ]; then
        log_warn "读不到老包 CFBundleVersion,跳过 delta 生成"
        cleanup_delta_mounts
        return 1
    fi

    DELTA_NAME="VowKy-${VERSION}-from-${old_build}.delta"
    local delta_path="${DELTA_WORK_DIR}/${DELTA_NAME}"
    log_info "生成 delta: build ${old_build} → ${BUILD} ..."
    "${BINARY_DELTA_BIN}" create "${old_app}" "${new_app}" "${delta_path}" || { cleanup_delta_mounts; return 1; }
    cleanup_delta_mounts

    # 护栏:delta 接近全量(如模型本身更新的版本)就不值得发,自动退回全量
    local delta_size
    delta_size=$(wc -c < "${delta_path}" | tr -d ' ')
    if [ "${delta_size}" -gt $((DMG_SIZE_BYTES * 70 / 100)) ]; then
        log_warn "delta(${delta_size}B)超过全量 70%,放弃 delta,本版走全量更新"
        return 1
    fi

    local delta_sig delta_sig_attr
    delta_sig="$("${SIGN_UPDATE_BIN}" "${delta_path}" 2>/dev/null || true)"
    delta_sig_attr="$(echo "${delta_sig}" | grep -o 'sparkle:edSignature="[^"]*"' || true)"
    if [ -z "${delta_sig_attr}" ]; then
        log_warn "delta EdDSA 签名失败,跳过 delta 生成"
        return 1
    fi

    rsync_retry -az "${delta_path}" "${SERVER}:${WEB_ROOT}/downloads/" || return 1

    # delta 走 vowky.com(阿里云香港):体积小带宽可忽略,国内用户比 GitHub 快;全量仍走 GitHub
    DELTAS_BLOCK="      <sparkle:deltas>
        <enclosure url=\"https://${DOMAIN}/downloads/${DELTA_NAME}\" sparkle:version=\"${BUILD}\" sparkle:shortVersionString=\"${VERSION}\" sparkle:deltaFrom=\"${old_build}\" length=\"${delta_size}\" type=\"application/octet-stream\" ${delta_sig_attr} />
      </sparkle:deltas>"
    log_ok "delta 就绪: ${DELTA_NAME} ($((delta_size / 1024 / 1024))MB, deltaFrom=${old_build})"
    return 0
}

if ! generate_delta; then
    DELTAS_BLOCK=""
    log_warn "本次 appcast 不含 delta(老用户走全量更新,行为同以往)"
fi

# 把 release notes 渲染成「清晰、暗色适配、带『新版本可更新』框定」的 HTML，嵌入 appcast description。
# Sparkle 更新弹窗的 WebView 直接渲染这段 HTML（弹窗标题栏/按钮是 Sparkle 自带，不可改）。
# 不依赖 pandoc：内置 awk 转换器对 release notes 的 markdown 子集（标题/列表/段落/链接/加粗）
# 确定性产出合规 HTML —— 杜绝旧版「没装 pandoc 就退化成 <pre> 等宽纯文本」的丑排版。

# .md 子集 → HTML 片段（剥掉冗余的「VowKy x.y 更新内容」首行，因为下面自带 <h1>）
md_to_html_fragment() {
    awk '
    function esc(s){ gsub(/&/,"\\&amp;",s); gsub(/</,"\\&lt;",s); gsub(/>/,"\\&gt;",s); return s }
    function inl(s,  out,rest,url,inner,m,tb,txt,prev){
        while (match(s,/\*\*[^*]+\*\*/)){ inner=substr(s,RSTART+2,RLENGTH-4); s=substr(s,1,RSTART-1) "<strong>" inner "</strong>" substr(s,RSTART+RLENGTH) }
        # markdown 链接 [text](url)
        out=""; rest=s
        while (match(rest,/\[[^]]+\]\([^)]+\)/)){ m=substr(rest,RSTART,RLENGTH); tb=index(m,"]("); txt=substr(m,2,tb-2); url=substr(m,tb+2,length(m)-tb-2); out=out substr(rest,1,RSTART-1) "<a href=\"" url "\">" txt "</a>"; rest=substr(rest,RSTART+RLENGTH) }
        s=out rest
        # 裸 URL（跳过已在 href="..." 里的）
        out=""; rest=s
        while (match(rest,/https?:\/\/[^ \t"<>]+/)){ url=substr(rest,RSTART,RLENGTH); prev=(RSTART>1)?substr(rest,RSTART-1,1):""; if(prev=="\""){ out=out substr(rest,1,RSTART-1+RLENGTH) } else { out=out substr(rest,1,RSTART-1) "<a href=\"" url "\">" url "</a>" } rest=substr(rest,RSTART+RLENGTH) }
        return out rest
    }
    BEGIN{ inlist=0; started=0 }
    {
        line=$0
        if(!started && line ~ /^#{0,3}[ ]*VowKy /){ next }   # 剥掉首行版本标题(窗口已提供)
        if(!started && line ~ /^[ \t]*$/){ next }             # 跳过开头空行
        started=1
        if(line ~ /^[ \t]*$/){ if(inlist){ print "</ul>"; inlist=0 } next }
        if(line ~ /^[ \t]*[-*] /){ sub(/^[ \t]*[-*] /,"",line); if(!inlist){ print "<ul>"; inlist=1 } print "<li>" inl(esc(line)) "</li>"; next }
        if(inlist){ print "</ul>"; inlist=0 }
        if(line ~ /^### /){ sub(/^### /,"",line); print "<h3>" inl(esc(line)) "</h3>"; next }
        if(line ~ /^#{1,2} /){ sub(/^#{1,2} /,"",line); print "<h2>" inl(esc(line)) "</h2>"; next }
        print "<p>" inl(esc(line)) "</p>"
    }
    END{ if(inlist) print "</ul>" }
    ' "$1"
}

build_release_notes_html() {
    # 输出「.md 文档风(等宽)」发布说明 HTML —— 进 appcast <description>,运行时显示在 VowKy 更新弹窗的 WebView 里。
    # 不含标题/标语/按钮(那些由自绘窗口提供);等宽字体 + 纸张底色 + 纯文档排版,像在看一份 markdown 文件。暗色适配。
    local md="$1" body
    body="$(md_to_html_fragment "$md")"
    cat <<HTMLDOC
<style>
:root{color-scheme:light dark}
*{box-sizing:border-box}
body{margin:0;padding:18px 20px;font-family:ui-monospace,"SF Mono",Menlo,Monaco,"Courier New",monospace;font-size:12px;line-height:1.75;color:#1d1d1f;background:#fcfcfb;-webkit-font-smoothing:antialiased}
h2,h3{font-size:12px;font-weight:700;margin:15px 0 7px;letter-spacing:.2px}
h2:first-child,h3:first-child{margin-top:0}
p{margin:0 0 11px}
ul{margin:0 0 13px;padding:0;list-style:none}
li{margin:0 0 5px;padding-left:1.5em;text-indent:-1.5em}
li::before{content:"•  "}
li strong{font-weight:700}
a{color:#0a66c2;text-decoration:none}
@media (prefers-color-scheme:dark){
  body{color:#e4e4e6;background:#1d1d1f}
  a{color:#6cb4ff}
}
::-webkit-scrollbar{width:11px}
::-webkit-scrollbar-thumb{background:rgba(0,0,0,.22);border-radius:6px;border:3px solid transparent;background-clip:padding-box}
::-webkit-scrollbar-thumb:hover{background:rgba(0,0,0,.36);background-clip:padding-box}
@media (prefers-color-scheme:dark){::-webkit-scrollbar-thumb{background:rgba(255,255,255,.22)}}
</style>
${body}
HTMLDOC
}

RELEASE_NOTES_CONTENT_ZH="$(build_release_notes_html "${RELEASE_NOTES_PATH}" "${VERSION}")"
RELEASE_NOTES_CONTENT_EN="$(build_release_notes_html "${EN_RELEASE_NOTES_PATH}" "${VERSION}")"
log_info "release notes 已生成中英双语样式化 HTML（内置渲染，无需 pandoc）"

# 生成 appcast.xml
APPCAST_PATH="${BUILD_DIR}/appcast.xml"
cat > "${APPCAST_PATH}" <<APPCAST_EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">
  <channel>
    <title>VowKy Updates</title>
    <link>https://${DOMAIN}/appcast.xml</link>
    <description>VowKy 更新</description>
    <language>zh-cn</language>
    <item>
      <title>VowKy ${VERSION}</title>
      <pubDate>${PUB_DATE}</pubDate>
      <sparkle:version>${BUILD}</sparkle:version>
      <sparkle:shortVersionString>${VERSION}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>13.0</sparkle:minimumSystemVersion>
      <description xml:lang="en"><![CDATA[
${RELEASE_NOTES_CONTENT_EN}
]]></description>
      <description xml:lang="zh-Hans"><![CDATA[
${RELEASE_NOTES_CONTENT_ZH}
]]></description>
      <enclosure url="${DOWNLOAD_URL}" length="${DMG_SIZE_BYTES}" type="application/octet-stream"${EDDSA_ATTR} />
${DELTAS_BLOCK}
    </item>
  </channel>
</rss>
APPCAST_EOF

log_ok "appcast.xml 已生成: ${APPCAST_PATH}"

# 注意:这里绝不要用 Sparkle generate_appcast「重新生成」appcast——它会整个覆盖上面
# 手写的中英双语 <description> 模板(此坑曾以休眠分支形式存在,2026-08-04 移除)。

# ============================================================
# 5. 上传 appcast.xml
# ============================================================
log_info "上传 appcast.xml..."
rsync_retry -avz \
    "${APPCAST_PATH}" \
    "${SERVER}:${WEB_ROOT}/site/appcast.xml"
# Nginx 期望 appcast.xml 在 WEB_ROOT 根目录，创建软链接
ssh "${SERVER}" "ln -sf ${WEB_ROOT}/site/appcast.xml ${WEB_ROOT}/appcast.xml"
log_ok "appcast.xml 上传完成"

# ============================================================
# 6. 创建 GitHub Release（DMG 经服务器中转上传）
# ============================================================
# 本机→GitHub 直传 268MB DMG 跨境极易超时（历史上多次中断，留下空 Release）。
# DMG 已在 step 3 传到服务器，这里只在本机创建 Release 元数据（极小），
# 大文件改由服务器侧 curl 直传 GitHub（server→GitHub 带宽稳定，实测 ~11MB/s）。
log_info "创建 GitHub Release v${VERSION}..."
GH_REPO="KF330330/vowky"

if gh release view "v${VERSION}" &>/dev/null; then
    log_warn "Release v${VERSION} 已存在，复用并覆盖 DMG asset"
else
    gh release create "v${VERSION}" \
        --title "VowKy ${VERSION}" \
        --notes-file "${RELEASE_NOTES_PATH}" \
        --latest
fi

RELEASE_ID="$(gh api "repos/${GH_REPO}/releases/tags/v${VERSION}" --jq '.id')"

# 经服务器中转上传 DMG 到 GitHub Release，带重试。
# GitHub 上传 API 不支持续传，只能整体重传；每次重试前先删同名旧 asset（模拟 --clobber，
# 避免半成品导致 422 already_exists）。curl 自身也带 --retry/超时，先吃掉瞬时网络抖动。
gh_delete_asset() {   # $1 = asset 名
    local aid
    aid="$(gh api "repos/${GH_REPO}/releases/${RELEASE_ID}/assets" \
        --jq ".[] | select(.name==\"$1\") | .id" 2>/dev/null | head -1)"
    [ -n "${aid}" ] && gh api -X DELETE "repos/${GH_REPO}/releases/assets/${aid}" >/dev/null 2>&1 || true
}

upload_dmg_to_github() {
    local attempt max=3
    for attempt in $(seq 1 "$max"); do
        gh_delete_asset "${DMG_NAME}"
        gh_delete_asset "VowKy.dmg"
        # 同时上传带版本号 + 不带版本号两个名字（后者支撑 /releases/latest/download/VowKy.dmg）。
        # 远端 'REMOTE_UPLOAD'（单引号）heredoc：所有 ${..} 在远端展开，避免本机/远端引号混淆。
        # token 不进 argv/环境注入（远端 ps 不可见）：curl 用 -H @file 从 0600 头文件读。
        if ssh "${SERVER}" \
            "GH_REPO='${GH_REPO}' RELEASE_ID='${RELEASE_ID}' DMG_NAME='${DMG_NAME}' WEB_ROOT='${WEB_ROOT}' bash -s" <<'REMOTE_UPLOAD'
set -e
cd "${WEB_ROOT}/downloads"
for upload_name in "${DMG_NAME}" "VowKy.dmg"; do
    curl -fsS --connect-timeout 30 --max-time 1800 --retry 3 --retry-delay 10 \
        -X POST \
        -H @"${HOME}/.vowky_gh_header" \
        -H "Content-Type: application/octet-stream" \
        -T "${DMG_NAME}" \
        "https://uploads.github.com/repos/${GH_REPO}/releases/${RELEASE_ID}/assets?name=${upload_name}" >/dev/null
done
REMOTE_UPLOAD
        then
            return 0
        fi
        log_warn "GitHub 中转上传第 ${attempt}/${max} 次失败，$((attempt*10))s 后清理并重试..."
        sleep $((attempt*10))
    done
    log_error "GitHub 中转上传重试 ${max} 次仍失败"
    return 1
}

log_info "经服务器中转上传 DMG 到 GitHub Release..."
# token 经 stdin 写入服务器 0600 头文件，全程不出现在本机/远端任何进程的 argv 或环境里（ps 不可见）
gh auth token | ssh "${SERVER}" 'umask 077 && { printf "Authorization: token "; cat; } > "$HOME/.vowky_gh_header"'
GH_UPLOAD_RC=0
upload_dmg_to_github || GH_UPLOAD_RC=$?
ssh "${SERVER}" 'rm -f "$HOME/.vowky_gh_header"' || true
[ "${GH_UPLOAD_RC}" -eq 0 ] || exit "${GH_UPLOAD_RC}"

# 确保该版本为 latest（两个 tag 指向同一 commit 时 GitHub 的 latest 判定会有歧义）
gh release edit "v${VERSION}" --latest >/dev/null

# 校验两个 asset 均已就绪——服务器中转上传若某个 asset 静默漏传，这里会拦下。
# 注意：GitHub 上传完成后 API/CDN 同步有数十秒延迟，立即查可能误判缺失，故带重试。
log_info "校验 Release assets（含同步延迟重试）..."
for verify_name in "${DMG_NAME}" "VowKy.dmg"; do
    asset_ok=false
    for _attempt in 1 2 3 4 5 6; do
        asset_state="$(gh api "repos/${GH_REPO}/releases/${RELEASE_ID}/assets" \
            --jq ".[] | select(.name==\"${verify_name}\") | .state" 2>/dev/null | head -1)"
        if [ "${asset_state}" = "uploaded" ]; then asset_ok=true; break; fi
        sleep 10
    done
    if [ "${asset_ok}" = true ]; then
        log_ok "asset 就绪: ${verify_name}"
    else
        log_error "asset 缺失或未就绪: ${verify_name} (state='${asset_state:-none}')，请手动补传后再发布"
        exit 1
    fi
done
log_ok "GitHub Release 完成（DMG 经服务器中转）"

# ============================================================
# 输出摘要
# ============================================================
echo ""
echo "============================================"
echo "  部署完成"
echo "============================================"
echo "  版本:     ${VERSION} (${BUILD})"
echo "  环境:     ${ENV}"
echo "  网站:     https://${DOMAIN}/"
echo "  下载:     ${GITHUB_RELEASES_URL}"
echo "  Appcast:  https://${DOMAIN}/appcast.xml"
echo "============================================"
