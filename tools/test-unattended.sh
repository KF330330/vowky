#!/bin/bash
# 无人值守跑整套测试（给大总管的试合、验收、独立验收用；自己想不被打扰地跑一遍也用它）。
# 用法：tools/test-unattended.sh        无参数
# 做什么：生成工程、关签名构建、直接启动 App 带测试跑整套；挂的用例各自单独重跑一遍。
# 输出：跳过的、重跑才过的、挂的逐条列名字和原因；最后一行「过 N 条，挂 M 条，跳过 K 条，其中重跑才过 R 条」。
# 退出码：0 = 没有挂的；1 = 有挂的或整套没跑完；2 = 构建不了。
# 「重跑才过」不等于没毛病：单独重跑去掉了整套的先后顺序和负载，同一条反复要靠重跑才过，就该去查用例或代码。
# 完整日志在 .st-build/st-logs/。隔离、环境、不留痕的约定见 tools/_test-common.sh。

. "$(dirname "$0")/_test-common.sh"

STALL_SECONDS=300   # 整套里日志连续这么久不长，算卡住（最慢的单条用例在满载降档时也就几十秒）
RETRY_SECONDS=300   # 单条重跑最多等这么久
RETRY_MAX=20        # 首轮挂得比这还多就不是偶发，不逐条重跑

trap st_unregister_apps EXIT

started=$(date +%s)
st_build always || exit 2
echo "构建通过，用时 $(($(date +%s) - started)) 秒"

st_fresh_home
full_log=$ST_LOGS/unattended-full.log
started=$(date +%s)
st_run_hosted All >"$full_log" 2>&1 &
stalled=0
st_wait $! "$full_log" "$STALL_SECONDS" 0 || stalled=1

results=$ST_LOGS/unattended-results.tsv
st_parse "$full_log" >"$results"
total=$(awk -F'\t' '$1 == "total" { print $2 }' "$results")
complete=$(awk -F'\t' '$1 == "total" { print $3 }' "$results")
echo "整套跑了 $total 条，用时 $(($(date +%s) - started)) 秒（${full_log}）"

# 首轮挂的（含开始了没跑完的）各自单独重跑一遍
failed_first=$(awk -F'\t' '$1 == "failed" || $1 == "unfinished" { print $2 }' "$results")
failed_count=$(printf '%s\n' "$failed_first" | grep -c .)
retry_passed=""
if [ "$failed_count" -gt 0 ] && [ "$failed_count" -le "$RETRY_MAX" ]; then
    n=0
    for t in $failed_first; do
        n=$((n + 1))
        retry_log=$ST_LOGS/unattended-retry-$n.log
        st_run_hosted "$t" >"$retry_log" 2>&1 &
        st_wait $! "$retry_log" 0 "$RETRY_SECONDS"
        if [ "$(st_parse "$retry_log" | awk -F'\t' -v t="$t" '$2 == t { print $1 }')" = passed ]; then
            retry_passed="$retry_passed $t"
        fi
    done
fi

is_retry_passed() {
    case " $retry_passed " in *" $1 "*) return 0 ;; esac
    return 1
}

skipped=$(awk -F'\t' '$1 == "skipped"' "$results" | wc -l | tr -d ' ')
passed=$(awk -F'\t' '$1 == "passed"' "$results" | wc -l | tr -d ' ')
retried=0
failed=0
failed_lines=""
retried_lines=""
while IFS=$'\t' read -r state name note; do
    case $state in failed | unfinished) ;; *) continue ;; esac
    if is_retry_passed "$name"; then
        retried=$((retried + 1))
        retried_lines="$retried_lines  ${name}：首轮报错：$note"$'\n'
    else
        failed=$((failed + 1))
        failed_lines="$failed_lines  ${name}：$note"$'\n'
    fi
done <"$results"
passed=$((passed + retried))

echo "跳过 $skipped 条："
awk -F'\t' '$1 == "skipped" { printf "  %s：%s\n", $2, $3 }' "$results"
echo "重跑才过 $retried 条："
printf '%s' "$retried_lines"
echo "挂 $failed 条："
printf '%s' "$failed_lines"
if [ "$failed_count" -gt "$RETRY_MAX" ]; then
    echo "首轮挂了 $failed_count 条，超过 $RETRY_MAX 条，没有逐条重跑"
fi

status=0
[ "$failed" -eq 0 ] || status=1
if [ "$complete" != complete ]; then
    status=1
    if [ "$stalled" -eq 1 ]; then
        echo "整套没跑完：日志 $STALL_SECONDS 秒没有新输出，已停掉；上面标「开始了没跑完」的那条之后的用例没跑"
    else
        echo "整套没跑完：测试进程中途退出；上面标「开始了没跑完」的那条之后的用例没跑"
    fi
fi
echo "过 $passed 条，挂 $failed 条，跳过 $skipped 条，其中重跑才过 $retried 条"
exit $status
