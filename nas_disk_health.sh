#!/bin/sh
# NAS 磁盘健康检查脚本 (QNAP ZFS)
# 检查 ZFS 存储池状态、磁盘错误、SMART 健康，异常时通过企业微信告警

# ========== 配置 ==========
WEBHOOK_URL="https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=xxxxxxxxx"
NAS_NAME=$(hostname)
CAPACITY_WARN=80                      # 容量告警阈值（%）
LOG_FILE="/root/nas_disk_health.log"  # 日志文件路径
LOG_MAX_LINES=1000                    # 日志最大行数，超出自动截断
HEARTBEAT_FILE="/root/.nas_heartbeat_date"  # 记录上次心跳日期

# ========== 发送企业微信 Markdown 消息 ==========
send_wechat() {
    local content_file="$1"
    # 转义 JSON 特殊字符：\ 和 "，换行转为 \n
    local content
    content=$(sed 's/\\/\\\\/g; s/"/\\"/g' "$content_file" \
              | awk '{printf "%s\\n", $0}')
    curl -s -X POST "$WEBHOOK_URL" \
        -H "Content-Type: application/json" \
        -d "{\"msgtype\":\"markdown\",\"markdown\":{\"content\":\"${content}\"}}" \
        >> "$LOG_FILE" 2>&1
    echo "" >> "$LOG_FILE"  # 换行分隔 curl 输出
}

# ========== 日志轮转（超出最大行数则截断旧记录）==========
rotate_log() {
    if [ -f "$LOG_FILE" ]; then
        local lines
        lines=$(wc -l < "$LOG_FILE")
        if [ "$lines" -gt "$LOG_MAX_LINES" ]; then
            local tmp="/tmp/.log_rotate_$$.tmp"
            tail -n $((LOG_MAX_LINES / 2)) "$LOG_FILE" > "$tmp"
            mv "$tmp" "$LOG_FILE"
        fi
    fi
}

# ========== 每日心跳 ==========
send_heartbeat() {
    local now="$1"
    local today
    today=$(date '+%Y-%m-%d')

    # 今天已经发过心跳则跳过
    if [ -f "$HEARTBEAT_FILE" ] && [ "$(cat "$HEARTBEAT_FILE")" = "$today" ]; then
        return
    fi

    # 收集存储池状态摘要
    local pool_summary
    pool_summary=$(zpool list -H -o name,health,capacity | awk '{
        printf "- **%s**: %s  使用率 %s\n", $1, $2, $3
    }')

    local msg_file="/tmp/.nas_heartbeat_$$.txt"
    {
        printf '## ✅ NAS 脚本心跳\n'
        printf '**主机**: %s\n' "$NAS_NAME"
        printf '**时间**: %s\n\n' "$now"
        printf '**存储池状态**:\n'
        printf '%s\n' "$pool_summary"
    } > "$msg_file"

    send_wechat "$msg_file"
    echo "$today" > "$HEARTBEAT_FILE"
    echo "[${now}] HEARTBEAT: daily ping sent" >> "$LOG_FILE"
    rm -f "$msg_file"
}

# ========== 主检查逻辑 ==========
main() {
    local now
    now=$(date '+%Y-%m-%d %H:%M:%S')

    local alert_file="/tmp/.nas_alert_$$.txt"
    local msg_file="/tmp/.nas_msg_$$.txt"
    > "$alert_file"

    # --- 1. 检查 ZFS 存储池健康状态和容量 ---
    zpool list -H -o name,health,capacity | while IFS=$(printf '\t') read -r name health cap; do
        cap_num=$(echo "$cap" | tr -d '%')

        if [ "$health" != "ONLINE" ]; then
            printf '<font color="warning">⚠️ 存储池 **%s** 状态异常: **%s**</font>\n' \
                "$name" "$health" >> "$alert_file"
        fi

        if [ -n "$cap_num" ] && [ "$cap_num" -ge "$CAPACITY_WARN" ]; then
            printf '<font color="warning">⚠️ 存储池 **%s** 容量告警: **%s** (阈值 %s%%)</font>\n' \
                "$name" "$cap" "$CAPACITY_WARN" >> "$alert_file"
        fi
    done

    # --- 2. 检查磁盘 READ / WRITE / CKSUM 错误计数 ---
    zpool status -v | awk '
        /qzfs\// {
            name=$1; r=$3+0; w=$4+0; c=$5+0
            if (r > 0 || w > 0 || c > 0)
                printf "<font color=\"warning\">⚠️ 磁盘错误 %s  READ:%d WRITE:%d CKSUM:%d</font>\n",
                       name, r, w, c
        }
    ' >> "$alert_file"

    # --- 3. 检查物理磁盘 SMART 状态（hdparm） ---
    for disk in /dev/sd?; do
        [ -b "$disk" ] || continue
        result=$(hdparm -H "$disk" 2>&1)
        if echo "$result" | grep -qi "fail\|bad"; then
            model=$(hdparm -I "$disk" 2>/dev/null \
                    | awk -F: '/Model Number/ {gsub(/^ +| +$/, "", $2); print $2}')
            printf '<font color="warning">⚠️ %s (%s) SMART 健康检测失败</font>\n' \
                "$disk" "$model" >> "$alert_file"
        fi
    done

    # --- 4. 发送告警或记录正常 ---
    rotate_log
    send_heartbeat "$now"

    if [ -s "$alert_file" ]; then
        # 构建 Markdown 消息
        {
            printf '## 🔴 NAS 磁盘健康告警\n'
            printf '**主机**: %s\n' "$NAS_NAME"
            printf '**时间**: %s\n\n' "$now"
            cat "$alert_file"
        } > "$msg_file"

        local issue_count
        issue_count=$(wc -l < "$alert_file")
        echo "[${now}] ALERT: ${issue_count} issue(s) found, sending notification..." >> "$LOG_FILE"
        send_wechat "$msg_file"
    else
        echo "[${now}] OK: all pools and disks healthy" >> "$LOG_FILE"
    fi

    rm -f "$alert_file" "$msg_file"
}

main
