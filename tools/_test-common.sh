# shellcheck shell=bash
# tools/test-unattended.sh、tools/test-quick.sh、tools/ui-shots.sh 共用的部分。只被 source，不单独跑。
#
# 三个脚本的共同约定：
# - 构建目录 .st-build/、临时家目录 .st-home/ 都在工作副本内（已进 .gitignore），测完副本是干净的。
# - 关签名构建，不读钥匙串。测试进程只拿到 PATH、TMPDIR 和这里显式给的变量，家目录指到 .st-home/。
# - 不往副本外留东西：偏好、历史库、剪贴板、合成按键由 TestHostSandbox 收在测试进程内；构建时系统自动记进
#   应用登记的测试版 VowKy，收尾时注销。
# - 不经 xcodebuild 的测试执行器：测试进程套了沙箱时，它等的「测试服务就绪」系统通知不来，会一直卡到超时。

ST_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd) || exit 2
cd "$ST_ROOT" || exit 2
ST_BUILD=$ST_ROOT/.st-build
ST_HOME=$ST_ROOT/.st-home
ST_LOGS=$ST_BUILD/st-logs
ST_APP=$ST_BUILD/Build/Products/Debug/VowKy.app
ST_BUNDLE=$ST_APP/Contents/PlugIns/VowKyTests.xctest

# 工具链和 Makefile 同一口径：VOWKY_DEVELOPER_DIR 指定的优先，其次 Xcode-26.app，都没有用系统默认。
if [ -n "${VOWKY_DEVELOPER_DIR:-}" ]; then
    DEVELOPER_DIR=$VOWKY_DEVELOPER_DIR
elif [ -d /Applications/Xcode-26.app/Contents/Developer ]; then
    DEVELOPER_DIR=/Applications/Xcode-26.app/Contents/Developer
else
    DEVELOPER_DIR=$(xcode-select -p 2>/dev/null)
fi
export DEVELOPER_DIR
ST_PLATFORM=$DEVELOPER_DIR/Platforms/MacOSX.platform/Developer

# xcodegen 从环境变量 USER 认用户名，没有就报「Couldn't find current username」。
# 大总管独立验收给的环境里只有 PATH、HOME、TMPDIR，这里补上。
if [ -z "${USER:-}" ]; then
    USER=$(id -un)
    export USER
fi

# 生成工程并构建 App 和测试包。$1 = always（每次都交给 xcodebuild 判断）| if-stale（上次构建之后源码没动就不碰 xcodebuild）。
st_build() {
    local mode=$1 stamp=$ST_BUILD/.st-built
    mkdir -p "$ST_BUILD" "$ST_LOGS"
    if [ "$mode" = if-stale ] && [ -e "$stamp" ] && [ -d "$ST_BUNDLE" ] \
        && [ -z "$(find VowKy -path VowKy/VowKy.xcodeproj -prune -o -newer "$stamp" -print -quit)" ]; then
        return 0
    fi
    if ! command -v xcodegen >/dev/null 2>&1; then
        echo "构建不了：PATH 里找不到 xcodegen" >&2
        return 2
    fi
    rm -f "$stamp"
    if ! (cd VowKy && xcodegen generate) >"$ST_LOGS/xcodegen.log" 2>&1; then
        echo "构建不了：xcodegen 生成工程失败（$ST_LOGS/xcodegen.log）" >&2
        tail -5 "$ST_LOGS/xcodegen.log" >&2
        return 2
    fi
    touch "$stamp.new"   # 记在 xcodebuild 开始之前：构建期间改的文件下次仍算新
    if ! st_xcodebuild; then
        local failed=1
        # 仓库里预编译的库（Libraries/ 下的 xcframework）换过版本后，旧构建目录里的模块缓存不会自己失效，
        # xcodebuild 会一直报这一句。只有这种情况清掉旧产物从头再构建一次；别的构建错误不重试。
        if grep -q "has been modified since the module file" "$ST_LOGS/build.log"; then
            echo "构建目录里的模块缓存过期了（预编译的库换过版本），清掉旧产物从头构建一次" >&2
            rm -rf "$ST_BUILD/Build" "$ST_BUILD"/*.noindex
            st_xcodebuild && failed=0
        fi
        if [ "$failed" -ne 0 ]; then
            echo "构建失败（$ST_LOGS/build.log）：" >&2
            grep -E "error:|BUILD FAILED" "$ST_LOGS/build.log" | cut -c1-400 | sort -u | tail -20 >&2
            rm -f "$stamp.new"
            return 2
        fi
    fi
    mv "$stamp.new" "$stamp"
}

st_xcodebuild() {
    xcodebuild build-for-testing -project VowKy/VowKy.xcodeproj -scheme VowKy -destination 'platform=macOS' \
        -derivedDataPath "$ST_BUILD" CODE_SIGNING_ALLOWED=NO >"$ST_LOGS/build.log" 2>&1
}

# 每次运行用一个空的临时家目录。
st_fresh_home() {
    rm -rf "$ST_HOME"
    mkdir -p "$ST_HOME"
}

# 在后台起一个测试进程：输出写进 $1，进程号放进 ST_PID；其余参数 = 追加的环境变量（NAME=value）和要跑的命令。
# 环境只给 PATH、TMPDIR、指到 .st-home/ 的家目录和无人值守标记，调用方环境里别的变量不带进去。
# NSUnbufferedIO 让 App 的打印不攒缓冲（Xcode 跑测试时也设），日志才按发生的先后排。
# env 直接换身成测试进程，中间不夹外壳：ST_PID 就是测试进程本身，卡住时 st_wait 才杀得到它。
# 起完就从作业表里摘掉（disown）：测试进程崩了或被杀时，bash 不往脚本的输出里插「Trace/BPT trap」「Killed」这类提示。
st_spawn() {
    local log=$1
    shift
    local base=(PATH="$PATH" HOME="$ST_HOME" CFFIXED_USER_HOME="$ST_HOME" VOWKY_TEST_UNATTENDED=1 NSUnbufferedIO=YES)
    [ -n "${TMPDIR:-}" ] && base+=(TMPDIR="$TMPDIR")
    env -i "${base[@]}" "$@" >"$log" 2>&1 &
    ST_PID=$!
    disown "$ST_PID"
}

# 直接启动 App、用 Xcode 自带的注入库把测试包带进去跑。
# $1 = 日志，$2 = 范围（All，或逗号分隔的「类」「类/用例」），其余 = 追加的环境变量。
st_start_hosted() {
    local log=$1 scope=$2
    shift 2
    st_spawn "$log" "$@" \
        DYLD_LIBRARY_PATH="$ST_PLATFORM/usr/lib" \
        DYLD_FRAMEWORK_PATH="$ST_PLATFORM/Library/Frameworks:$ST_PLATFORM/Library/PrivateFrameworks" \
        DYLD_INSERT_LIBRARIES="$ST_APP/Contents/Frameworks/libXCTestBundleInject.dylib" \
        XCInjectBundleInto="$ST_APP/Contents/MacOS/VowKy" \
        XCTestBundlePath="$ST_BUNDLE" \
        "$ST_APP/Contents/MacOS/VowKy" -XCTest "$scope"
}

# 不起 App：测试包链接着 App 的调试动态库，用 Xcode 自带的 xctest 工具直接加载。$1 = 日志，$2 = 范围。
st_start_hostless() {
    st_spawn "$1" \
        DYLD_LIBRARY_PATH="$ST_APP/Contents/MacOS:$ST_PLATFORM/usr/lib" \
        DYLD_FRAMEWORK_PATH="$ST_APP/Contents/Frameworks:$ST_PLATFORM/Library/Frameworks:$ST_PLATFORM/Library/PrivateFrameworks" \
        "$ST_PLATFORM/Library/Xcode/Agents/xctest" -XCTest "$2" "$ST_BUNDLE"
}

# 等 ST_PID 跑完。$1 = 它的日志，$2 = 日志连续多少秒不长算卡住（0 = 不看），$3 = 总共最多等多少秒（0 = 不限）。
# 卡住或超时就把它连同它起的辅助进程一起杀掉，返回 1。
st_wait() {
    local log=$1 idle_limit=$2 total_limit=$3 pid=$ST_PID last=-1 idle=0 total=0 size children
    while kill -0 "$pid" 2>/dev/null; do
        sleep 1
        total=$((total + 1))
        size=$(wc -c <"$log" 2>/dev/null | tr -d ' ')
        if [ "$size" = "$last" ]; then idle=$((idle + 1)); else idle=0; last=$size; fi
        if { [ "$idle_limit" -gt 0 ] && [ "$idle" -ge "$idle_limit" ]; } \
            || { [ "$total_limit" -gt 0 ] && [ "$total" -ge "$total_limit" ]; }; then
            children=$(pgrep -P "$pid" 2>/dev/null)
            kill -9 "$pid" 2>/dev/null
            # shellcheck disable=SC2086  # 进程号列表，按词拆开正是要的
            [ -n "$children" ] && kill -9 $children 2>/dev/null
            for _ in 1 2 3 4 5 6 7 8 9 10; do   # 等它真的退掉再返回，最多 5 秒
                kill -0 "$pid" 2>/dev/null || break
                sleep 0.5
            done
            return 1
        fi
    done
    return 0
}

# 把 XCTest 的输出整理成每条用例一行：「状态<TAB>类/用例<TAB>说明」。
# 状态：passed、failed、skipped、unfinished（开始了没结果：进程中途退出或被杀）。最后一行「total<TAB>条数<TAB>complete|incomplete」。
# App 自己的打印和 XCTest 的输出写进同一个文件，偶尔会接在同一行上，所以用例名在行内任意位置找，不认行首。
st_parse() {
    awk '
    function locate(line) {   # 找到「-[模块.类 用例]」就把「类/用例」放进 T、它后面的部分放进 REST
        if (!match(line, /-\[[A-Za-z0-9_]+\.[A-Za-z0-9_]+ [A-Za-z0-9_]+\]/)) return 0
        T = substr(line, RSTART + 2, RLENGTH - 3)
        REST = substr(line, RSTART + RLENGTH)
        sub(/^[^.]+\./, "", T); sub(/ /, "/", T)
        if (!(T in state)) { order[++n] = T; state[T] = "unfinished"; note[T] = "" }
        return 1
    }
    /Test Case .-\[/ && locate($0) {
        if (REST ~ /^. started\./) { state[T] = "unfinished"; note[T] = "" }
        else if (REST ~ /^. passed \(/) state[T] = "passed"
        else if (REST ~ /^. failed \(/) state[T] = "failed"
        else if (REST ~ /^. skipped \(/) state[T] = "skipped"
        next
    }
    (/: error: -\[/ || / : Test skipped - /) && locate($0) {
        m = REST; sub(/^ : /, "", m); sub(/^Test skipped - /, "", m)
        if (note[T] == "") note[T] = m
        next
    }
    /Test Suite .(All tests|Selected tests). (passed|failed) at / { complete = 1 }
    END {
        for (i = 1; i <= n; i++) {
            t = order[i]; m = note[t]
            if (state[t] == "unfinished") m = "开始了没跑完（进程中途退出、卡住或被杀）"
            printf "%s\t%s\t%s\n", state[t], t, m
        }
        printf "total\t%d\t%s\n", n, (complete ? "complete" : "incomplete")
    }' "$1"
}

# 构建时系统会把测试版 VowKy 和它内嵌的更新程序记进应用登记，收尾时注销，免得「用 VowKy 打开」之类指到测试版。
st_unregister_apps() {
    local lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
    [ -x "$lsregister" ] && [ -d "$ST_BUILD/Build/Products" ] || return 0
    find "$ST_BUILD/Build/Products" -name '*.app' -type d -exec "$lsregister" -u {} \; >/dev/null 2>&1
    return 0
}
