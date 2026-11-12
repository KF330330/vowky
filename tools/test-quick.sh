#!/bin/bash
# 改代码时按类快测（给大总管派出去的会话用；自己边改边测也用它）。
# 用法：tools/test-quick.sh <类名>…        例：tools/test-quick.sh AppStateTests HotkeyLogicTests
#       也可以写「类名/用例名」只跑一条。
# 做什么：源码有改动就先构建（第一次也是），然后不起 App、一个类一个进程地跑，每类最多 120 秒。
# 输出：每类一行「类名：过 N 条，挂 M 条，跳过 K 条」，或「类名：卡住……」；挂的逐条列原因。
# 退出码：0 = 全过；1 = 有挂的、卡住的或没找到的；2 = 用法不对或构建不了。
# 不起 App 所以快，也所以有些类在这里跑不了：要从 App 包里取模型和文案的，要窗口、剪贴板这类系统服务的。
# 哪些类能在这里跑见项目说明；跑不了的由 tools/test-unattended.sh 那一遍覆盖。
# 完整日志在 .st-build/st-logs/。隔离、环境、不留痕的约定见 tools/_test-common.sh。

. "$(dirname "$0")/_test-common.sh"

CLASS_SECONDS=120

if [ $# -eq 0 ]; then
    echo "用法：tools/test-quick.sh <类名>…（例：tools/test-quick.sh AppStateTests）" >&2
    exit 2
fi
for class in "$@"; do
    case $class in
        *[!A-Za-z0-9_/]* | */*/* | /* | */ | "")
            echo "不像测试类的名字：${class}（要「类名」或「类名/用例名」）" >&2
            exit 2
            ;;
    esac
done

trap st_unregister_apps EXIT
st_build if-stale || exit 2
st_fresh_home

status=0
for class in "$@"; do
    log=$ST_LOGS/quick-$(printf '%s' "$class" | tr / -).log
    st_run_hostless "$class" >"$log" 2>&1 &
    stuck=0
    st_wait $! "$log" 0 "$CLASS_SECONDS" || stuck=1

    results=$(st_parse "$log")
    passed=$(printf '%s\n' "$results" | awk -F'\t' '$1 == "passed"' | wc -l | tr -d ' ')
    failed=$(printf '%s\n' "$results" | awk -F'\t' '$1 == "failed"' | wc -l | tr -d ' ')
    skipped=$(printf '%s\n' "$results" | awk -F'\t' '$1 == "skipped"' | wc -l | tr -d ' ')
    unfinished=$(printf '%s\n' "$results" | awk -F'\t' '$1 == "unfinished" { print $2 }' | tail -1)
    complete=$(printf '%s\n' "$results" | awk -F'\t' '$1 == "total" { print $3 }')
    counts="过 $passed 条，挂 $failed 条，跳过 $skipped 条"

    if [ "$stuck" -eq 1 ]; then
        status=1
        echo "${class}：卡住（$CLASS_SECONDS 秒没跑完，停在 ${unfinished:-还没开始跑用例}）；已跑的：$counts"
    elif [ "$complete" != complete ]; then
        status=1
        echo "${class}：测试进程中途退出（停在 ${unfinished:-还没开始跑用例}，日志 ${log}）；已跑的：$counts"
    elif [ $((passed + failed + skipped)) -eq 0 ]; then
        status=1
        echo "${class}：没找到这个测试类，一条用例都没跑"
    else
        [ "$failed" -eq 0 ] || status=1
        echo "${class}：$counts"
    fi
    printf '%s\n' "$results" | awk -F'\t' '$1 == "failed" { printf "  挂：%s：%s\n", $2, $3 }'
done
exit $status
