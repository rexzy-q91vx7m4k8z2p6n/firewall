#!/bin/bash
# Installer monitor anti-abuse Pterodactyl (versi diperkuat)

if [[ $EUID -ne 0 ]]; then
  echo "Jalankan sebagai root"
  exit 1
fi

chattr -i /usr/local/bin/monitor.sh 2>/dev/null

cat > /usr/local/bin/monitor.sh << 'EOF'
#!/bin/bash

# ================= CONFIG =================
VOLUMES=/var/lib/pterodactyl/volumes
STATE=/var/lib/monitor
LOG=/var/log/monitor-host.log

MAX_DISK_BYTES=$((5 * 1024 * 1024 * 1024))   # 5 GiB (dihitung dari pemakaian disk asli)
MAX_NET_IN=1073741824                        # 1 GB per window
MAX_NET_OUT=1073741824                       # 1 GB per window
NET_WINDOW=3600                              # window network (detik)
INTERVAL=10
MAX_JOBS=8
META_REGEX='169\.254\.169\.254|2852039166|0[xX][aA]9[fF][eE][aA]9[fF][eE]|0251\.0376\.0251\.0376'
# ==========================================

RED='\033[0;31m'
YELLOW='\033[1;33m'
BOLD='\033[1m'
NC='\033[0m'

mkdir -p "$STATE/warn" "$STATE/net"

# Satu instance saja
exec 9>/var/run/monitor.lock
flock -n 9 || exit 0

log() { echo "$(date '+%F %T') $*" >> "$LOG"; }

# Blok akses container ke metadata endpoint di level network
block_metadata() {
  command -v iptables >/dev/null 2>&1 || return
  iptables -C DOCKER-USER -d 169.254.0.0/16 -j DROP 2>/dev/null \
    || iptables -I DOCKER-USER 1 -d 169.254.0.0/16 -j DROP 2>/dev/null
}

send_console() {
  local CONTAINER_ID="$1"
  local MESSAGE="$2"
  local COLOR="$3"
  [[ -z "$CONTAINER_ID" ]] && return

  docker exec "$CONTAINER_ID" sh -c "
    echo '${COLOR}${BOLD}[MONITOR] ${MESSAGE}${NC}' > /dev/console 2>/dev/null
    echo '[MONITOR] $MESSAGE' >> /var/log/monitor.log 2>/dev/null
    printf '${COLOR}${BOLD}[MONITOR] %s${NC}\\n' '$MESSAGE' > /proc/1/fd/1 2>/dev/null
    echo '[MONITOR] $MESSAGE' | wall 2>/dev/null
  " 2>/dev/null
}

nuke() {
  local dir="$1"
  local CONTAINER_ID="$2"
  local REASON="$3"
  local UUID
  UUID=$(basename "$dir")

  log "NUKE $UUID reason=$REASON"

  send_console "$CONTAINER_ID" "‼️ Kamu telah melanggar aturan $REASON" "$RED"
  send_console "$CONTAINER_ID" "‼️ Server kamu akan di SUSPEND PERMANEN!" "$RED"
  send_console "$CONTAINER_ID" "💀 Container akan dihapus" "$RED"

  docker ps -a --filter "name=$UUID" -q | xargs -r docker rm -f >/dev/null 2>&1

  mysql -u root -D panel -e "
    UPDATE servers
    SET status='suspended'
    WHERE uuid='$UUID' OR uuidShort='$UUID';
  " 2>>"$LOG"

  find "$dir" -mindepth 1 -delete 2>/dev/null

  rm -f "$STATE/warn/$UUID" "$STATE/net/$UUID"
}

# Counter warning disimpan di file, jadi tidak reset saat monitor restart
warn_user() {
  local UUID="$1"
  local CONTAINER_ID="$2"
  local VIOLATION="$3"
  local f="$STATE/warn/$UUID"
  local COUNT

  COUNT=$(( $(cat "$f" 2>/dev/null || echo 0) + 1 ))
  echo "$COUNT" > "$f"
  log "WARN $UUID $VIOLATION ($COUNT/3)"

  send_console "$CONTAINER_ID" "🚫 Terdeteksi menjalankan $VIOLATION: WARNING ($COUNT/3)" "$YELLOW"

  if (( COUNT >= 3 )); then
    send_console "$CONTAINER_ID" "‼️ Kamu telah menjalankan $VIOLATION sebanyak 3x" "$RED"
    nuke "$VOLUMES/$UUID" "$CONTAINER_ID" "$VIOLATION"
  fi
}

instant_suspend() {
  local UUID="$1"
  local CONTAINER_ID="$2"
  local VIOLATION="$3"

  send_console "$CONTAINER_ID" "🚫 Terdeteksi $VIOLATION" "$RED"
  send_console "$CONTAINER_ID" "‼️ Server kamu akan di SUSPEND PERMANEN!" "$RED"

  nuke "$VOLUMES/$UUID" "$CONTAINER_ID" "$VIOLATION"
}

check_server() {
  local dir="$1"
  local UUID CID out rc SIZE hit rx tx
  UUID=$(basename "$dir")

  # Container boleh kosong (server offline): disk & file tetap dicek
  CID=$(docker ps -a --filter "name=$UUID" -q | head -n1)

  # ---- DISK (byte asli, dengan timeout) ----
  out=$(timeout 20 du -sx --block-size=1 "$dir" 2>/dev/null)
  rc=$?
  if (( rc == 124 )); then
    warn_user "$UUID" "$CID" "KILL DISK PANEL (FILE FLOOD)"
    return
  fi
  SIZE=${out%%[[:space:]]*}
  if [[ "$SIZE" =~ ^[0-9]+$ ]] && (( SIZE >= MAX_DISK_BYTES )); then
    instant_suspend "$UUID" "$CID" "KILL DISK PANEL"
    return
  fi

  # ---- METADATA (file baru tiap loop, full scan tiap ~5 menit) ----
  local fargs=(-type f -size -5M)
  (( FULL_SCAN )) || fargs+=(-mmin -3)
  hit=$(find "$dir" "${fargs[@]}" -print0 2>/dev/null \
        | xargs -0 -r grep -IlsE "$META_REGEX" 2>/dev/null | head -n1)
  if [[ -n "$hit" ]]; then
    warn_user "$UUID" "$CID" "SCRIPT METADATA"
    return
  fi

  # ---- NETWORK (hanya kalau container jalan) ----
  [[ -n "$CID" ]] || return
  rx=$(docker exec "$CID" cat /sys/class/net/eth0/statistics/rx_bytes 2>/dev/null)
  tx=$(docker exec "$CID" cat /sys/class/net/eth0/statistics/tx_bytes 2>/dev/null)
  [[ "$rx" =~ ^[0-9]+$ && "$tx" =~ ^[0-9]+$ ]] || return

  local nf="$STATE/net/$UUID" now prx ptx trx ttx tstart drx dtx
  now=$(date +%s)
  if [[ -f "$nf" ]] && read -r prx ptx trx ttx tstart < "$nf" && [[ -n "$tstart" ]]; then
    :
  else
    prx=$rx; ptx=$tx; trx=0; ttx=0; tstart=$now
  fi

  # Kalau counter turun (container restart), anggap mulai dari 0 tapi total tetap dihitung
  if (( rx >= prx )); then drx=$((rx - prx)); else drx=$rx; fi
  if (( tx >= ptx )); then dtx=$((tx - ptx)); else dtx=$tx; fi
  trx=$((trx + drx))
  ttx=$((ttx + dtx))

  if (( now - tstart >= NET_WINDOW )); then
    trx=0; ttx=0; tstart=$now
  fi
  echo "$rx $tx $trx $ttx $tstart" > "$nf"

  if (( trx > MAX_NET_IN )); then
    warn_user "$UUID" "$CID" "NETWORK ABUSE (INBOUND)"
    return
  fi
  if (( ttx > MAX_NET_OUT )); then
    warn_user "$UUID" "$CID" "NETWORK ABUSE (OUTBOUND)"
    return
  fi
}

n=0
while true; do
  block_metadata

  FULL_SCAN=0
  (( n % 30 == 0 )) && FULL_SCAN=1

  for dir in "$VOLUMES"/*; do
    [[ -d "$dir" ]] || continue
    while (( $(jobs -rp | wc -l) >= MAX_JOBS )); do sleep 0.2; done
    check_server "$dir" &
  done
  wait

  n=$((n + 1))
  sleep "$INTERVAL"
done
EOF

chmod 700 /usr/local/bin/monitor.sh

# Service systemd: auto-restart, auto-start saat reboot, kebal OOM killer
cat > /etc/systemd/system/monitor.service << 'UNIT'
[Unit]
Description=Pterodactyl Abuse Monitor
After=docker.service network-online.target
Wants=docker.service

[Service]
Type=simple
ExecStart=/usr/local/bin/monitor.sh
Restart=always
RestartSec=2
OOMScoreAdjust=-900
Nice=-5

[Install]
WantedBy=multi-user.target
UNIT

# Matikan instance lama (versi nohup)
pkill -f "/usr/local/bin/monitor.sh" 2>/dev/null
sleep 1

systemctl daemon-reload
systemctl enable --now monitor.service
sleep 2

# Kunci file supaya tidak bisa diubah/dihapus tanpa chattr -i
chattr +i /usr/local/bin/monitor.sh 2>/dev/null

if systemctl is-active --quiet monitor.service; then
  echo -e "\033[0;32m✅ MONITOR AKTIF (systemd)\033[0m"
else
  echo -e "\033[0;31m❌ MONITOR TIDAK AKTIF, cek: journalctl -u monitor -n 50\033[0m"
fi
