#!/bin/bash
# NFR-06 72h soak — 主机侧采样脚本（在 host 机上与 veild-host-agent 并行跑）。
#   agent 本身由 LaunchAgent/run-host.command 常驻；本脚本只做长时观察：
#     · 每 60s 采 veild-host-agent / WindowServer / guardian 的 CPU+RSS
#     · 每 10min 记录一次 WindowServer 是否仍在本 PID（意外重启 = 拖挂事故）
#     · agent 进程消失 / 重生的时刻记一条事件（无人值守可靠性信号）
#   产物：$SOAK_OUT/{host-rss.csv,ws-pid.csv,host-events.csv}
#
# 用法：bash soak-host.sh [小时数=72]
# 环境变量：SOAK_OUT / SOAK_EXTRA_PROCS="名字1,名字2"
set -u
HOURS="${1:-72}"
OUT="${SOAK_OUT:-/tmp/veild-soak}"
EXTRA="${SOAK_EXTRA_PROCS:-}"
mkdir -p "$OUT"
echo "ts,process,pid,cpu_pct,rss_kb" > "$OUT/host-rss.csv"
echo "ts,ws_pid" > "$OUT/ws-pid.csv"
echo "ts,event,detail" > "$OUT/host-events.csv"

# 宿主睡眠会触发钥匙串 lock-on-sleep（agent 已能在唤醒后换库重建监听，但
# 无人值守 soak 直接阻止睡眠更省事）。SOAK_NO_CAFFEINATE=1 可关闭。
CAFF_PID=""
if [ "${SOAK_NO_CAFFEINATE:-0}" != "1" ]; then
    caffeinate -d -i -s -u -t $((HOURS * 3600 + 600)) >/dev/null 2>&1 &
    CAFF_PID=$!
    trap 'kill "$CAFF_PID" 2>/dev/null' EXIT
    echo "已起 caffeinate(-d -i -s -u) pid=${CAFF_PID}，阻止宿主睡眠/屏睡/空闲锁屏"
fi

echo "=== soak-host $(date '+%F %T') | $(sw_vers -productVersion) / $(sysctl -n hw.model) | 目标 ${HOURS}h | 输出 $OUT"

HOST_PROCS="veild-host-agent WindowServer"
for extra in ${EXTRA//,/ }; do HOST_PROCS="$HOST_PROCS $extra"; done

# agent 会派生 guardian 子进程（同进程名、PID 更大）；pgrep -n 会采到 guardian，
# 让「主 agent 是否消失/重启」的判定失真。主 agent 是最早启动的那个（PID 最小）。
pick_pid() {
    if [ "$1" = "veild-host-agent" ]; then
        pgrep -x "$1" 2>/dev/null | sort -n | head -1
    else
        pgrep -n -x "$1" 2>/dev/null || true
    fi
}

sample() {
    for name in $HOST_PROCS; do
        p=$(pick_pid "$name")
        [ -z "$p" ] && continue
        # ps 的字段带前导空格，用 awk 取，别用 ${line%% *}（会取到空串）。
        vals=$(ps -o %cpu=,rss= -p "$p" 2>/dev/null | awk '{print $1","$2}')
        [ -z "$vals" ] && continue
        echo "$(date +%s),$name,$p,$vals" >> "$OUT/host-rss.csv"
    done
}

DEADLINE=$(( $(date +%s) + HOURS*3600 ))
LAST_WS_LOG=0
LAST_AGENT_PID=""
# 队列卡死/日志停更监测：agent 活着但不再处理包时，日志也会停止增长
# （等待对端每 10s 一条的心跳）。6 分钟不增长即记事件，配合 agent 内的
# m1.quic.transport 阻塞自检，避免再次出现「跑满 72h 才发现全失败」。
AGENT_LOG="${SOAK_AGENT_LOG:-/tmp/veild-host.log}"
LAST_LOG_SIZE=0
LAST_GROW_TS=$(date +%s)
LAST_STALL_NOTE=0
while [ "$(date +%s)" -lt "$DEADLINE" ]; do
    sample
    now=$(date +%s)
    agent_pid=$(pick_pid veild-host-agent)
    if [ -z "$agent_pid" ]; then
        echo "$now,agent_missing," >> "$OUT/host-events.csv"
    elif [ "$agent_pid" != "$LAST_AGENT_PID" ]; then
        [ -n "$LAST_AGENT_PID" ] && echo "$now,agent_restarted,pid=$agent_pid prev=$LAST_AGENT_PID" >> "$OUT/host-events.csv"
        LAST_AGENT_PID="$agent_pid"
    fi
    log_size=0
    if [ -f "$AGENT_LOG" ]; then
        log_size=$(stat -f %z "$AGENT_LOG" 2>/dev/null || echo 0)
        if [ "$log_size" -gt "$LAST_LOG_SIZE" ]; then
            LAST_LOG_SIZE=$log_size
            LAST_GROW_TS=$now
        fi
        if grep -q "队列阻塞" "$AGENT_LOG" 2>/dev/null; then
            if [ $((now - LAST_STALL_NOTE)) -ge 600 ]; then
                LAST_STALL_NOTE=$now
                echo "$now,queue_stalled,agent_pid=$agent_pid" >> "$OUT/host-events.csv"
            fi
        fi
        if [ -n "$agent_pid" ] && [ $((now - LAST_GROW_TS)) -ge 360 ] \
           && [ $((now - LAST_STALL_NOTE)) -ge 600 ]; then
            LAST_STALL_NOTE=$now
            echo "$now,agent_log_stalled,no_growth_s=$((now - LAST_GROW_TS)) bytes=$log_size" \
                >> "$OUT/host-events.csv"
        fi
    fi
    accepts=$(grep -c "已接受连接" "$AGENT_LOG" 2>/dev/null || true)
    accepts=${accepts:-0}
    printf 'time=%s agent_pid=%s accepts=%s log_bytes=%s ws_pid=%s\n' \
        "$(date '+%F %T')" "${agent_pid:-0}" "$accepts" "$log_size" \
        "$(pgrep -n -x WindowServer || echo 0)" > "$OUT/host-status.txt"
    if [ $((now - LAST_WS_LOG)) -ge 600 ]; then
        echo "$now,$(pgrep -n -x WindowServer || echo 0)" >> "$OUT/ws-pid.csv"
        LAST_WS_LOG=$now
    fi
    sleep 60
done
echo "=== soak-host 采样结束 $(date '+%F %T')"
