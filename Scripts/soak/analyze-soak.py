#!/usr/bin/env python3
"""汇总 72h soak 产物（NFR-06）：会话统计 + 内存斜率 + WindowServer 稳定性。

用法：python3 analyze-soak.py /tmp/veilrd-soak [/tmp/veild-soak]

注意：客户端 JSON 只在正常退出时落盘；握手失败轮次没有 JSON。必须同时扫描
client-*.log 统计成功/失败轮次，否则会把「几乎全失败」误报成少量轮次 PASS。
"""
import glob, json, os, sys, statistics

def load(path):
    try:
        with open(path) as f:
            return json.load(f)
    except Exception:
        return None

def rss_slope(csv_path, process=None):
    """线性回归 RSS(KB)→per-hour 斜率，返回 (首值, 末值, KB/h)。"""
    if not os.path.exists(csv_path):
        return None
    xs, ys = [], []
    with open(csv_path) as f:
        next(f)
        for line in f:
            parts = line.strip().split(",")
            if len(parts) < 3:
                continue
            if process and process not in parts:
                continue
            try:
                xs.append(int(parts[0])); ys.append(int(parts[-1]))
            except ValueError:
                continue
    if len(xs) < 3:
        return None
    n = len(xs); mx = sum(xs)/n; my = sum(ys)/n
    den = sum((x-mx)**2 for x in xs)
    if den == 0:
        return None
    slope_per_s = sum((x-mx)*(y-my) for x, y in zip(xs, ys)) / den
    return ys[0], ys[-1], slope_per_s * 3600 / 1024

def rss_pids(csv_path, process):
    """同名多进程时，旧版采样脚本用 pgrep -n -x 会取到 guardian 而非主 agent。"""
    pids = set()
    if not os.path.exists(csv_path):
        return pids
    with open(csv_path) as f:
        next(f, None)
        for line in f:
            parts = line.strip().split(",")
            if len(parts) >= 3 and parts[1] == process:
                pids.add(parts[2])
    return pids

def scan_client_logs(cdir):
    """按 client-*.log 判定每轮会话成败。

    JSON 只在客户端正常退出时落盘；握手失败轮次没有 JSON。只看 JSON 会把
    「9 千轮全失败、仅 1 轮成功」误报成 1 轮 PASS。
    """
    paths = sorted(glob.glob(os.path.join(cdir, "client-*.log")))
    if not paths:
        return None
    success = fail = 0
    samples = []
    for p in paths:
        try:
            with open(p, errors="replace") as f:
                text = f.read()
        except OSError:
            continue
        if "握手失败" in text or "连接失败" in text or "握手未在" in text:
            fail += 1
            if len(samples) < 3:
                samples.append(os.path.basename(p))
        elif "收齐=" in text or "重组完成=" in text:
            success += 1
    return {"rounds": len(paths), "success": success, "fail": fail, "samples": samples}

def main():
    cdir = sys.argv[1] if len(sys.argv) > 1 else "/tmp/veilrd-soak"
    hdir = sys.argv[2] if len(sys.argv) > 2 else "/tmp/veild-soak"

    hard_fail = []
    review = []
    logstat = scan_client_logs(cdir)
    runs = [load(p) for p in sorted(glob.glob(os.path.join(cdir, "client-*.json")))]
    runs = [r for r in runs if r]
    print(f"客户端 JSON 轮次: {len(runs)}")
    abort = os.path.join(cdir, "SOAK_ABORTED")
    if os.path.exists(abort):
        try:
            with open(abort, errors="replace") as f:
                reason = f.read().strip()
        except OSError:
            reason = ""
        print(f"客户端中止标记: {reason or 'SOAK_ABORTED 存在'}")
        hard_fail.append("客户端中途中止（SOAK_ABORTED）")
    if logstat:
        print(f"客户端日志轮次: {logstat['rounds']}（成功 {logstat['success']}，失败 {logstat['fail']}）")
        if logstat["rounds"] != len(runs):
            print(f"  注意: JSON 只在客户端正常退出时落盘；以日志轮次为准判定会话成败")
        if logstat["fail"]:
            print(f"  失败样例: {', '.join(logstat['samples'])}")
            hard_fail.append(f"客户端 {logstat['fail']}/{logstat['rounds']} 轮握手/连接失败")
    if runs:
        reconnects = sum(r.get("reconnects", 0) for r in runs)
        decoded = sum(r.get("framesDecoded", 0) for r in runs)
        dropped = sum(r.get("framesDropped", 0) for r in runs)
        gaps = [r.get("maxControlGapMs", 0) for r in runs if "maxControlGapMs" in r]
        print(f"  断线重连合计: {reconnects}")
        print(f"  帧 decoded={decoded} dropped={dropped} 丢帧率={dropped/max(decoded+dropped,1):.4%}")
        if gaps:
            print(f"  控制面最大间隔: max={max(gaps):.0f}ms median={statistics.median(gaps):.0f}ms")
        bad = [r for r in runs if r.get("framesDecoded", 0) == 0]
        print(f"  零解码轮次（连上没出图）: {len(bad)}")
        if bad:
            hard_fail.append(f"零解码轮次 {len(bad)}")
    elif not logstat:
        review.append("缺客户端产物")

    cslope = rss_slope(os.path.join(cdir, "client-rss.csv"))
    if cslope:
        print(f"客户端 RSS: {cslope[0]}KB → {cslope[1]}KB（{cslope[2]:+.1f} KB/h）")

    hcsv = os.path.join(hdir, "host-rss.csv")
    if os.path.exists(hcsv):
        a = rss_slope(hcsv, "veild-host-agent")
        w = rss_slope(hcsv, "WindowServer")
        if a: print(f"agent RSS: {a[0]}KB → {a[1]}KB（{a[2]:+.1f} KB/h）")
        if w: print(f"WindowServer RSS: {w[0]}KB → {w[1]}KB（{w[2]:+.1f} KB/h）")
        apids = rss_pids(hcsv, "veild-host-agent")
        if len(apids) > 1:
            print(f"  注意: host-rss.csv 中 veild-host-agent 有多个 PID: {sorted(apids)}")
            print("  pgrep -n -x 可能采到 guardian 而非主 agent，RSS 斜率/事件不能证明主 agent 存活")
            review.append("host agent PID 多值，需结合 /tmp/veild-host.log 复核")
    wcsv = os.path.join(hdir, "ws-pid.csv")
    if os.path.exists(wcsv):
        pids = set()
        with open(wcsv) as f:
            next(f)
            for line in f:
                pids.add(line.strip().split(",")[-1])
        print(f"WindowServer PID 变化: {len(pids)} 个（>1 即发生过重启）: {sorted(pids)}")
        if len(pids) > 1:
            hard_fail.append(f"WindowServer PID 变化 {len(pids)} 个")

    # 无人值守可靠性：agent 消失或重生都算事件（判据要求 0 条）
    ecsv = os.path.join(hdir, "host-events.csv")
    if os.path.exists(ecsv):
        events = []
        with open(ecsv) as f:
            next(f, None)
            for line in f:
                parts = line.strip().split(",")
                if len(parts) >= 2 and parts[1]:
                    events.append(parts[1])
        missing = events.count("agent_missing")
        restarted = events.count("agent_restarted")
        # 队列卡死 / 日志停更：进程还在但不处理包，之前就是这样空转满 72h。
        queue_stalled = events.count("queue_stalled")
        log_stalled = events.count("agent_log_stalled")
        host_verdict = "PASS" if (missing == 0 and restarted == 0
                                  and queue_stalled == 0 and log_stalled == 0) else "FAIL"
        print(f"host 事件: agent_missing={missing} agent_restarted={restarted} "
              f"queue_stalled={queue_stalled} log_stalled={log_stalled} → {host_verdict}")
        if host_verdict == "FAIL":
            hard_fail.append(f"agent_missing={missing} agent_restarted={restarted} "
                             f"queue_stalled={queue_stalled} log_stalled={log_stalled}")

    if hard_fail:
        print("总判定: FAIL（" + "；".join(hard_fail) + "）")
    elif review:
        print("总判定: 需复核（" + "；".join(review) + "）")
    else:
        print("总判定: PASS")

if __name__ == "__main__":
    main()
