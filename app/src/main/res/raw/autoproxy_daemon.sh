#!/system/bin/sh
# AutoProxyLSP: foreground detection and selected VPN backend control.
PIDFILE=/data/local/tmp/autoproxy_lsp.pid
if [ -f "$PIDFILE" ]; then
  oldpid=$(cat "$PIDFILE" 2>/dev/null)
  if [ -n "$oldpid" ] && kill -0 "$oldpid" 2>/dev/null; then exit 0; fi
fi
echo $$ > "$PIDFILE"

if [ "$(getprop sys.boot_completed)" != "1" ]; then
  while [ "$(getprop sys.boot_completed)" != "1" ]; do sleep 5; done
  sleep 15
fi

CONF=/data/data/com.autoproxy.lsp/files/autoproxy.conf
STATE=/data/local/tmp/autoproxy_lsp.state
LOG=/data/data/com.autoproxy.lsp/files/run.log
WD=com.autoproxy.lsp/com.autoproxy.lsp.WatchdogService
# Ownership is deliberately session-local: never trust an old persisted marker.
ever=0; ingrace=0; deadline=0; lastbytes=-1; lasttime=0; rate=0
ours=0; pending_until=0; next_attempt=0; fg=""; prev=""; previous_backend=""
vpn_iface=""; vpn_present=0; vpn_known=0; vpn_selected=0; attempted=0; last_probe=""
focus_candidate=""; focus_count=0; last_active=""

log() { echo "$(date '+%m-%d %H:%M:%S') [I] $1" >> "$LOG" 2>/dev/null; }

label() {
  case "$1" in
    com.google.android.apps.bard) echo "Gemini" ;;
    com.openai.chatgpt) echo "ChatGPT" ;;
    *) echo "$1" ;;
  esac
}

read_conf() {
  enabled=1; targets="com.google.android.apps.bard com.openai.chatgpt"; grace=60; idle=20; onlyours=1; backend=cmfa
  if [ -f "$CONF" ]; then
    v=$(grep '^enabled=' "$CONF" 2>/dev/null | cut -d= -f2); [ -n "$v" ] && enabled="$v"
    if grep -q '^targets=' "$CONF"; then targets=$(grep '^targets=' "$CONF" | cut -d= -f2); fi
    v=$(grep '^grace=' "$CONF" 2>/dev/null | cut -d= -f2); [ -n "$v" ] && grace="$v"
    v=$(grep '^idle=' "$CONF" 2>/dev/null | cut -d= -f2); [ -n "$v" ] && idle="$v"
    v=$(grep '^onlyours=' "$CONF" 2>/dev/null | cut -d= -f2); [ -n "$v" ] && onlyours="$v"
    v=$(grep '^backend=' "$CONF" 2>/dev/null | cut -d= -f2); [ "$v" = web3 ] && backend=web3
  fi
  case "$backend" in
    web3)
      pkg=com.web3jsq.web3jsq
      component=$pkg/com.web3jsq.web3jsq.QuickActionActivity
      start_action=com.web3jsq.quick.CONNECT
      receiver=$pkg/com.web3jsq.web3jsq.VpnDisconnectReceiver ;;
    *)
      pkg=com.github.metacubex.clash.meta
      component=$pkg/com.github.kr328.clash.ExternalControlActivity
      start_action=com.github.metacubex.clash.meta.action.START_CLASH
      stop_action=com.github.metacubex.clash.meta.action.STOP_CLASH ;;
  esac
}

# Only accept a VPN network explicitly associated with the selected package's UID.
# Android/OEM dump formats vary: ambiguous VPNs are never stopped or replaced.
probe_vpn() {
  vpn_iface=""; vpn_present=0; vpn_known=0; vpn_selected=0
  user=$(am get-current-user 2>/dev/null)
  case "$user" in ''|*[!0-9]*) return ;; esac
  uid=$(cmd package list packages -U --user "$user" "$pkg" 2>/dev/null | awk -v p="package:$pkg" '$1==p {sub(/^uid:/,"",$2); print $2; exit}')
  out=$(dumpsys connectivity 2>/dev/null) || return
  [ -n "$out" ] || return
  all_agents=$(printf '%s\n' "$out" | grep 'NetworkAgentInfo')
  [ -n "$all_agents" ] || return
  vpn_known=1
  agents=$(printf '%s\n' "$all_agents" | awk '
    /Transports:/ {
      t=$0; sub(/^.*Transports:[[:space:]]*/,"",t); sub(/[[:space:]].*$/,"",t)
      if (t ~ /(^|\|)VPN(\||$)/) print
    }')
  [ -n "$agents" ] && vpn_present=1
  # A live tunnel without a recognized network is ambiguous; never launch over it.
  tunnels=$(ip link show 2>/dev/null | awk '$2 ~ /^(tun|ppp)[0-9]+[:@]/ {sub(/[:@].*$/,"",$2); print $2}')
  [ -n "$tunnels" ] && vpn_present=1
  case "$uid" in ''|*[!0-9]*) return ;; esac
  selected=$(printf '%s\n' "$agents" | awk -v u="$uid" '
    $0 ~ ("OwnerUid:[[:space:]]*" u "([^0-9]|$)") ||
    $0 ~ ("AdminUids:[[:space:]]*\\[[[:space:]]*" u "[[:space:]]*\\]") {print}
  ')
  [ -n "$selected" ] || return
  vpn_selected=1
  vpn_iface=$(printf '%s\n' "$selected" | awk '
    /InterfaceName: / {sub(/^.*InterfaceName: /,""); sub(/[^a-zA-Z0-9_.-].*$/,""); print; exit}
  ')
  if [ -n "$vpn_iface" ]; then
    ip link show dev "$vpn_iface" >/dev/null 2>&1 || vpn_iface=""
  fi
  # Connection state is independent of interface resolution.
  # If the interface is unavailable, keep VPN up rather than assume idle.
}

start_proxy() {
  [ "$now" -ge "$next_attempt" ] || return
  if [ "$backend" = web3 ] && [ "$attempted" = 1 ]; then return; fi
  next_attempt=$((now + 20))
  [ "$vpn_known" = 1 ] && [ "$vpn_present" = 0 ] || return
  [ -n "$uid" ] || { log "所选代理未安装或无法识别 UID: $pkg"; return; }
  attempted=1
  log "请求启动 $backend 代理"
  result=$(am start --user current -n "$component" -a "$start_action" 2>&1)
  if [ $? -eq 0 ] && ! printf '%s\n' "$result" | grep -qiE 'error|exception|denial|not allowed'; then
    pending_until=$((now + 30))
  else
    log "启动请求失败: $result"
  fi
}

stop_proxy() {
  [ "$vpn_selected" = 1 ] && [ -n "$vpn_iface" ] || return 1
  log "后台空闲已确认，请求关闭 $backend 代理"
  if [ "$backend" = web3 ]; then
    result=$(am broadcast --user current -n "$receiver" 2>&1)
  else
    result=$(am start --user current -n "$component" -a "$stop_action" 2>&1)
  fi
  if [ $? -eq 0 ] && ! printf '%s\n' "$result" | grep -qiE 'error|exception|denial|not allowed'; then
    log "停止指令已发送，等待 VPN 状态确认"
    return 0
  fi
  log "停止请求失败: $result"
  return 1
}

# Extract only a component from an authoritative focus field. Never scan task
# affinity/base intents or every resumed activity (multiple tasks may be resumed).
focus_package() {
  awk -v field="$1" '
    $0 ~ ("^[[:space:]]*" field "[[:space:]]*[:=]") {
      for (i=1; i<NF; i++) {
        if ($i ~ /^u[0-9]+$/ && $(i+1) ~ /^[a-zA-Z0-9_.]+\//) {
          p=$(i+1); sub(/\/.*/, "", p); print p; exit
        }
      }
    }'
}

detect() {
  # Current focused window is preferable on HyperOS recents/launcher transitions.
  window_dump=$(dumpsys window displays 2>/dev/null)
  active=$(printf '%s\n' "$window_dump" | focus_package 'mCurrentFocus')
  source=window
  if [ -z "$active" ]; then
    activity_dump=$(dumpsys activity activities 2>/dev/null)
    active=$(printf '%s\n' "$activity_dump" | focus_package '(mTopResumedActivity|topResumedActivity)')
    source=top-resumed
  fi
  if [ -z "$active" ]; then
    # Unknown is not foreground or background. Do not reset a grace timer.
    focus_candidate=""; focus_count=0
    return 1
  fi
  if [ "$active" != "$last_active" ]; then
    log "当前焦点: $active ($source)"
    last_active="$active"
  fi
  candidate=""
  for tg in $targets; do
    [ "$active" = "$tg" ] && { candidate="$tg"; break; }
  done
  # Require two consecutive matching polls before changing session state.
  if [ "$candidate" != "$focus_candidate" ]; then
    focus_candidate="$candidate"; focus_count=1
  elif [ "$focus_count" -lt 2 ]; then
    focus_count=$((focus_count + 1))
  fi
  if [ "$focus_count" -ge 2 ]; then fg="$candidate"; fi
  # While a transition is being confirmed, avoid both start and stop actions.
  [ "$focus_count" -ge 2 ]
}

sample_traffic() {
  [ -n "$vpn_iface" ] || { lastbytes=-1; rate=0; return; }
  bytes=$(awk -v i="$vpn_iface:" '$1==i {printf "%.0f\n", $2+$10}' /proc/net/dev 2>/dev/null)
  case "$bytes" in ''|*[!0-9]*) lastbytes=-1; rate=0; deadline=$((now + 30)); return ;; esac
  if [ "$lastbytes" -ge 0 ] && [ "$now" -gt "$lasttime" ]; then
    dt=$((now - lasttime)); delta=$((bytes - lastbytes))
    [ "$delta" -lt 0 ] && delta=0
    rate=$((delta / 1024 / dt))
  else
    rate=0
  fi
  lastbytes=$bytes; lasttime=$now
}

write_state() {
  p=$vpn_selected
  rem=0; [ "$ingrace" = 1 ] && rem=$((deadline - now))
  [ "$rem" -lt 0 ] && rem=0
  {
    echo "backend=$backend"
    echo "fg=$fg"
    echo "proxy=$p"
    echo "vpn_present=$vpn_present"
    echo "vpn_iface=$vpn_iface"
    echo "attempted=$attempted"
    echo "pending_until=$pending_until"
    echo "ingrace=$ingrace"
    echo "rate=$rate"
    echo "remain=$rem"
  } > "$STATE" 2>/dev/null
}

log "Root 守护已启动（前台轮询 2s）"
n=0; stop_pending=0
while true; do
  n=$((n + 1))
  if [ $((n % 3)) -eq 0 ]; then am start-foreground-service -n "$WD" >/dev/null 2>&1; fi
  read_conf
  now=$(date +%s)
  if [ "$backend" != "$previous_backend" ]; then
    ours=0; pending_until=0; next_attempt=0; ever=0; ingrace=0; prev=""; stop_pending=0
    previous_backend=$backend; attempted=0; last_probe=""
    fg=""; focus_candidate=""; focus_count=0; last_active=""
    log "当前代理后端: $backend"
  fi
  probe_vpn
  probe="$vpn_known/$vpn_present/$vpn_selected/$vpn_iface"
  if [ "$probe" != "$last_probe" ]; then
    log "VPN 探测: known=$vpn_known present=$vpn_present selected=$vpn_selected iface=${vpn_iface:-unknown}"
    last_probe="$probe"
  fi
  if [ "$vpn_selected" = 1 ]; then
    if [ "$pending_until" -gt 0 ] && [ "$now" -le "$pending_until" ]; then
      ours=1; pending_until=0
      log "已确认所选代理 VPN 建立"
    fi
  else
    # Lost attribution, so do not retain ownership across ambiguous VPN state.
    if [ "$vpn_known" = 1 ] && [ "$vpn_present" = 0 ] && [ "$stop_pending" = 1 ]; then
      log "已确认 VPN 断开"
    fi
    ours=0; stop_pending=0
  fi
  [ "$now" -gt "$pending_until" ] && pending_until=0
  if [ "$enabled" != 1 ]; then
    fg=""; prev=""; ever=0; ingrace=0; pending_until=0; ours=0; stop_pending=0; attempted=0
    focus_candidate=""; focus_count=0; last_active=""
    write_state; sleep 2; continue
  fi
  if ! detect; then write_state; sleep 2; continue; fi
  if [ "$fg" != "$prev" ]; then
    for p in $fg; do
      case " $prev " in *" $p "*) ;; *) log "$(label "$p") 进入前台" ;; esac
    done
    for p in $prev; do
      case " $fg " in *" $p "*) ;; *) log "$(label "$p") 退到后台" ;; esac
    done
    prev="$fg"
  fi
  if [ -n "$fg" ]; then
    ever=1; ingrace=0; stop_pending=0
    if [ "$vpn_selected" = 0 ] && [ "$pending_until" = 0 ]; then start_proxy; fi
  else
    if [ "$ever" = 1 ] && [ "$ingrace" = 0 ]; then
      ingrace=1; deadline=$((now + grace)); lastbytes=-1; rate=0
      log "全部监控应用已退到后台，开始宽限期"
    fi
    if [ "$ingrace" = 1 ]; then
      sample_traffic
      if [ "$rate" -gt "$idle" ] && [ "$deadline" -lt $((now + 30)) ]; then deadline=$((now + 30)); fi
      if [ "$now" -ge "$deadline" ]; then
        if [ -z "$vpn_iface" ]; then
          if [ "$vpn_present" = 0 ] && [ "$vpn_known" = 1 ] && [ "$pending_until" = 0 ]; then ever=0; ingrace=0; attempted=0; else deadline=$((now + 30)); fi
        elif [ "$ours" = 1 ] || [ "$onlyours" != 1 ]; then
          stop_proxy && stop_pending=1
          deadline=$((now + 30))
        else
          log "未确认代理由本守护启动，保持运行"
          ever=0; ingrace=0; attempted=0
        fi
      fi
    fi
  fi
  write_state
  sleep 2
done
