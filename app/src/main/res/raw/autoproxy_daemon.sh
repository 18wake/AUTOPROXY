#!/system/bin/sh
# Experimental dual backend. Treat unknown VPN ownership as unsafe to control.
PIDFILE=/data/local/tmp/autoproxy_lsp.pid
if [ -f "$PIDFILE" ]; then
  oldpid=$(cat "$PIDFILE" 2>/dev/null)
  if [ -n "$oldpid" ] && kill -0 "$oldpid" 2>/dev/null; then exit 0; fi
fi
echo $$ > "$PIDFILE"
if [ "$(getprop sys.boot_completed)" != 1 ]; then
  while [ "$(getprop sys.boot_completed)" != 1 ]; do sleep 5; done
  sleep 15
fi
CONF=/data/data/com.autoproxy.lsp/files/autoproxy.conf
STATE=/data/local/tmp/autoproxy_lsp.state
LOG=/data/data/com.autoproxy.lsp/files/run.log
WD=com.autoproxy.lsp/com.autoproxy.lsp.WatchdogService
previous_backend=""
ever=0; ingrace=0; deadline=0; lastbytes=-1; lasttime=0; lastiface=""; rate=0
ours=0; owned_id=""; pending_until=0; retry_at=0; stop_retry_at=0; idle_since=0
fg=""; prev=""
log() { echo "$(date '+%m-%d %H:%M:%S') [I] $1" >> "$LOG" 2>/dev/null; }
read_conf() {
  enabled=1; targets="com.google.android.apps.bard com.openai.chatgpt"; grace=60; idle=20; onlyours=1; backend=cmfa
  if [ -f "$CONF" ]; then
    v=$(grep '^enabled=' "$CONF" | cut -d= -f2); [ -n "$v" ] && enabled="$v"
    v=$(grep '^targets=' "$CONF"); [ -n "$v" ] && targets=$(echo "$v" | cut -d= -f2-)
    v=$(grep '^grace=' "$CONF" | cut -d= -f2); case "$v" in ''|*[!0-9]*) ;; *) grace="$v";; esac
    v=$(grep '^idle=' "$CONF" | cut -d= -f2); case "$v" in ''|*[!0-9]*) ;; *) idle="$v";; esac
    v=$(grep '^onlyours=' "$CONF" | cut -d= -f2); [ "$v" = 0 ] && onlyours=0
    v=$(grep '^backend=' "$CONF" | cut -d= -f2); [ "$v" = web3 ] && backend=web3
  fi
  case "$backend" in
    web3)
      pkg=com.web3jsq.web3jsq
      component=$pkg/com.web3jsq.web3jsq.QuickActionActivity
      start_action=com.web3jsq.quick.CONNECT
      stop_action=com.web3jsq.quick.DISCONNECT ;;
    *)
      pkg=com.github.metacubex.clash.meta
      component=$pkg/com.github.kr328.clash.ExternalControlActivity
      start_action=com.github.metacubex.clash.meta.action.START_CLASH
      stop_action=com.github.metacubex.clash.meta.action.STOP_CLASH ;;
  esac
}
# Connectivity dump varies by Android version: unknown => no automatic actions.
refresh_vpn() {
  vpn_status=unknown; iface=""; vpn_id=""
  dump=$(dumpsys connectivity 2>/dev/null) || return
  echo "$dump" | grep -q 'Current Networks:' || return
  agents=$(printf '%s\n' "$dump" | grep 'NetworkAgentInfo{' | grep -E 'Transports: ([A-Z_]+\|)*VPN([|[:space:]]|$)')
  if [ -z "$agents" ]; then
    links=$(ip -o link show 2>/dev/null) || return
    if echo "$links" | grep -qE '[[:space:]]tun[0-9]+:'; then return; fi
    vpn_status=none; return
  fi
  [ "$(printf '%s\n' "$agents" | wc -l | tr -d ' ')" = 1 ] || return
  uid=$(pm list packages -U --user 0 "$pkg" 2>/dev/null | awk -v p="package:$pkg" '$1==p {sub(/^uid:/,"",$2);print $2;exit}')
  case "$uid" in ''|*[!0-9]*) return;; esac
  owner=$(printf '%s\n' "$agents" | sed -n 's/.*OwnerUid: \([0-9][0-9]*\).*/\1/p')
  case "$owner" in ''|*[!0-9]*) return;; esac
  if [ "$owner" != "$uid" ]; then vpn_status=other; return; fi
  iface=$(printf '%s\n' "$agents" | sed -n 's/.*InterfaceName: \([a-zA-Z0-9_.-][a-zA-Z0-9_.-]*\).*/\1/p')
  [ -n "$iface" ] && ip link show "$iface" >/dev/null 2>&1 || return
  vpn_id=$(printf '%s\n' "$agents" | sed -n 's/.*network[{(]\([0-9][0-9]*\)[})].*/\1/p')
  [ -n "$vpn_id" ] || return
  vpn_status=selected
}
send_action() {
  result=$(am start --user 0 -n "$component" -a "$1" 2>&1)
  rc=$?
  [ "$rc" = 0 ] || { log "代理指令失败: $result"; return 1; }
  if echo "$result" | grep -qiE 'error|exception|permission denial'; then log "代理指令失败: $result"; return 1; fi
}
start_proxy() {
  retry_at=$((now+30))
  if ! pm path --user 0 "$pkg" >/dev/null 2>&1; then log "未安装代理客户端: $pkg"; return; fi
  if send_action "$start_action"; then
    pending_until=$((now+25))
    log "已发送 $backend 连接指令，等待 VPN 确认"
  fi
}
stop_proxy() {
  stop_retry_at=$((now+30))
  refresh_vpn
  [ "$vpn_status" = selected ] || return
  if [ "$onlyours" = 1 ] && { [ "$ours" != 1 ] || [ "$owned_id" != "$vpn_id" ]; }; then return; fi
  if send_action "$stop_action"; then log "已发送 $backend 断开指令，等待 VPN 确认"; fi
}
detect() {
  out=$(dumpsys activity activities 2>/dev/null) || return 1
  [ -n "$out" ] || return 1
  focused=$(echo "$out" | grep "topDisplayFocusedRootTask=")
  fg=""
  for tg in $targets; do
    [ "$tg" = "$pkg" ] && continue
    if echo "$out" | grep -F "ResumedActivity: ActivityRecord{" | grep -Fq " $tg/"; then fg="$fg $tg"
    elif echo "$focused" | grep -Fq "I=$tg/"; then fg="$fg $tg"
    elif echo "$focused" | grep -Fq ":$tg}"; then fg="$fg $tg"; fi
  done
  fg=$(echo $fg)
  return 0
}
sample_traffic() {
  bytes=$(awk -v i="$iface:" '$1==i {printf "%.0f\n",$2+$10}' /proc/net/dev 2>/dev/null)
  case "$bytes" in ''|*[!0-9]*) lastbytes=-1; return 1;; esac
  valid=0
  if [ "$lastiface" = "$iface" ] && [ "$lastbytes" -ge 0 ] && [ "$now" -gt "$lasttime" ] && [ "$bytes" -ge "$lastbytes" ]; then
    rate=$(((bytes-lastbytes)/1024/(now-lasttime))); valid=1
  else rate=0; fi
  lastbytes=$bytes; lasttime=$now; lastiface=$iface
  [ "$valid" = 1 ]
}
write_state() {
  p=0; [ "$vpn_status" = selected ] && p=1
  rem=0; [ "$ingrace" = 1 ] && rem=$((deadline-now))
  [ "$rem" -lt 0 ] && rem=0
  {
    echo "fg=$fg"; echo "proxy=$p"; echo "backend=$backend"; echo "vpn_status=$vpn_status"
    echo "ingrace=$ingrace"; echo "rate=$rate"; echo "remain=$rem"
  } > "$STATE.tmp" && mv "$STATE.tmp" "$STATE"
}
log "Root 守护已启动（双后端）"
n=0
while true; do
  n=$((n+1))
  if [ $((n%3)) = 0 ]; then am start-foreground-service -n "$WD" >/dev/null 2>&1; fi
  read_conf
  now=$(date +%s)
  if [ "$backend" != "$previous_backend" ]; then
    ours=0; owned_id=""; pending_until=0; retry_at=0; stop_retry_at=0
    ever=0; ingrace=0; lastbytes=-1; prev=""; rate=0
    previous_backend=$backend
    log "代理后端: $backend"
  fi
  refresh_vpn
  if [ "$vpn_status" = selected ]; then
    if [ "$pending_until" -gt 0 ] && [ "$now" -le "$pending_until" ]; then
      ours=1; owned_id=$vpn_id; pending_until=0; log "VPN 已确认连接 ($backend)"
    elif [ "$owned_id" != "$vpn_id" ]; then ours=0; owned_id=""; fi
  elif [ "$vpn_status" = none ] || [ "$vpn_status" = other ]; then
    ours=0; owned_id=""
  fi
  if [ "$pending_until" -gt 0 ] && [ "$now" -gt "$pending_until" ]; then
    pending_until=0; log "VPN 连接未确认，检查授权、登录及初始化"
  fi
  if [ "$enabled" != 1 ]; then
    fg=""; prev=""; ever=0; ingrace=0; pending_until=0; rate=0
    write_state; sleep 2; continue
  fi
  if ! detect; then idle_since=0; lastbytes=-1; write_state; sleep 2; continue; fi
  if [ "$fg" != "$prev" ]; then
    for p in $fg; do case " $prev " in *" $p "*) ;; *) log "$p 进入前台";; esac; done
    for p in $prev; do case " $fg " in *" $p "*) ;; *) log "$p 退到后台";; esac; done
    prev=$fg
  fi
  if [ -n "$fg" ]; then
    ever=1; ingrace=0; idle_since=0
    if [ "$vpn_status" = none ] && [ "$now" -ge "$retry_at" ] && [ "$pending_until" = 0 ]; then start_proxy; fi
  else
    if [ "$ever" = 1 ] && [ "$ingrace" = 0 ]; then
      ingrace=1; deadline=$((now+grace)); lastbytes=-1; rate=0; idle_since=0
      log "全部监控应用已退到后台，开始宽限期 $grace 秒"
    fi
    if [ "$ingrace" = 1 ]; then
      case "$vpn_status" in
        selected)
          if sample_traffic; then
            if [ "$rate" -gt "$idle" ]; then
              idle_since=0
              [ "$deadline" -lt $((now+30)) ] && deadline=$((now+30))
            elif [ "$idle_since" = 0 ]; then idle_since=$now; fi
            if [ "$idle_since" -gt 0 ] && [ $((now-idle_since)) -ge 30 ] &&
                [ "$now" -ge "$deadline" ] && [ "$now" -ge "$stop_retry_at" ]; then
              if [ "$ours" = 1 ] || [ "$onlyours" = 0 ]; then stop_proxy
              else log "代理非本次守护启动，保持运行"; ever=0; ingrace=0; fi
            fi
          else idle_since=0; fi ;;
        none|other)
          if [ "$pending_until" = 0 ]; then ever=0; ingrace=0; rate=0; fi ;;
        unknown) lastbytes=-1; idle_since=0 ;;
      esac
    fi
  fi
  write_state
  sleep 2
done
