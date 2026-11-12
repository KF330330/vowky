#!/bin/bash
# 出界面图（大总管验收改界面的活时，对改前、改后两个版本各跑一遍，得到一对对照图）。
# 用法：tools/ui-shots.sh <输出目录> [场景名…]        不给场景名 = 全部场景
# 做什么：构建，直接启动 App 跑出图用例（名字以 ScreenshotTests 结尾的测试类），每个场景往输出目录写一张「场景名.png」。
# 场景就是出图用例写出的图片名，同一场景每次出同名文件。给了不存在的场景名：退出非 0，并列出现有的场景。
# 加一个场景：在某个 …ScreenshotTests 类里照 UpdateProgressScreenshotTests 的写法，把图写进环境变量 VOWKY_SCREENSHOT_DIR 指的目录。
# 画的是窗口内容本身（不截屏），不用录屏授权。
# 退出码：0 = 要的场景都出了；1 = 有场景没出（不存在，或出图用例挂了）；2 = 用法不对或构建不了。
# 完整日志在 .st-build/st-logs/。隔离、环境、不留痕的约定见 tools/_test-common.sh。

caller_dir=$PWD
. "$(dirname "$0")/_test-common.sh"

if [ $# -eq 0 ]; then
    echo "用法：tools/ui-shots.sh <输出目录> [场景名…]" >&2
    exit 2
fi
out=$1
shift
case $out in /*) ;; *) out=$caller_dir/$out ;; esac
for scene in "$@"; do
    case $scene in
        *[!A-Za-z0-9_.-]* | "" | .*)
            echo "不像场景名：$scene" >&2
            exit 2
            ;;
    esac
done
mkdir -p "$out" || exit 2

classes=$(grep -rhoE 'class [A-Za-z0-9_]+ScreenshotTests' VowKy/VowKyTests | awk '{ print $2 }' | sort -u | paste -sd, -)
if [ -z "$classes" ]; then
    echo "这个版本里没有出图用例（没有名字以 ScreenshotTests 结尾的测试类）"
    exit 1
fi

trap st_unregister_apps EXIT
st_build always || exit 2
st_fresh_home
shots=$ST_HOME/shots
mkdir -p "$shots"
log=$ST_LOGS/ui-shots.log
st_run_hosted "$classes" VOWKY_SCREENSHOT_DIR="$shots" >"$log" 2>&1 &
st_wait $! "$log" 120 600 || echo "出图用例卡住，已停掉（${log}）"
st_parse "$log" | awk -F'\t' '$1 == "failed" || $1 == "unfinished" { printf "出图用例挂了：%s：%s\n", $2, $3 }'

available=$(cd "$shots" && ls | sed -n 's/\.png$//p')
if [ $# -eq 0 ]; then
    # shellcheck disable=SC2086  # 场景名不含空白（上面校验的同一套字符），按词拆开正是要的
    set -- $available
    if [ $# -eq 0 ]; then
        echo "一张图都没出（${log}）"
        exit 1
    fi
fi

status=0
for scene in "$@"; do
    if [ -f "$shots/$scene.png" ]; then
        cp "$shots/$scene.png" "$out/$scene.png" || exit 2
        echo "出图：$out/$scene.png"
    else
        status=1
        echo "没有这个场景：$scene"
    fi
done
if [ "$status" -ne 0 ]; then
    echo "现有场景：$(printf '%s' "$available" | paste -sd' ' -)"
fi
exit $status
