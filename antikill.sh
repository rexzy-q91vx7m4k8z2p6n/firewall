#!/bin/bash
# Installer monitor anti-abuse Pterodactyl (perbaikan false positive)

if [[ $EUID -ne 0 ]]; then
  echo "Jalankan sebagai root"
  exit 1
fi

# Hentikan versi lama dulu
systemctl stop monitor.service 2>/dev/null
pkill -f "/usr/local/bin/monitor.sh" 2>/dev/null

chattr -i /usr/local/bin/monitor.sh 2>/dev/null

cat > /usr/local/bin/monitor.sh << 'EOF'
#!/bin/bash

# ================= CONFIG =================
VOLUMES=/var/lib/pterodactyl/volumes
STATE=/var/lib/monitor
LOG=/var/log/monitor-host.log

MAX_DISK_BYTES=$((5 * 1024 * 1024 * 1024))   # 5 GiB
MAX_FILES=500000                             # batas jumlah file (file flood)
MAX_NET_IN=1073741824                        # 1 GB per window
MAX_NET_OUT=1073741824                       # 1 GB per window
NET_WINDOW=3600
INTERVAL=10
MAX_JOBS=8
WARN_COOLDOWN=600                            # jeda minimal antar warning sejenis (detik)
WARN_TTL=86400                               # warning hangus jika 24 jam tanpa pelanggaran
DELETE_DATA=0                                # 1 = hapus file saat suspend (permanen!)
META_ADDR='(169\.254\.169\.254|2852039166|0[xX][aA]9[fF][eE][aA]9[fF][eE]|0251\.0376\.0251\.0376)'
# ==========================================

RED='\033[0;31m'
YELLOW='\033[1;33m'
BOLD='\033[1m'
NC='\033[0m'

log() { echo "$(date '+%F %T') $*" >> "$LOG"; }

# ---------- DETEKSI SCRIPT METADATA ----------
# Hanya file kode (ekstensi script, atau tanpa ekstensi tapi ada shebang)
is_script() {
  local name="${1##*/}"
  case "${name,,}" in
    *.sh|*.bash|*.zsh|*.py|*.js|*.mjs|*.cjs|*.ts|*.php|*.rb|*.pl|*.lua|*.go|*.java|*.ps1) return 0 ;;
    *.*) return 1 ;;
    *) [[ "$(head -c 2 "$1" 2>/dev/null | tr -d '\0')" == '#!' ]] ;;
  esac
}

# Harus ada indikasi REQUEST ke metadata, bukan sekadar menyebut IP-nya
is_meta_script() {
  local f="$1" code
  is_script "$f" || return 1
  # buang baris komentar
  code=$(grep -avE '^[[:space:]]*(#|//|/\*|\*|--)' "$f" 2>/dev/null | tr -d '\0')
  grep -qE "$META_ADDR" <<< "$code" || return 1

  # 1) URL http://IP-metadata atau curl/wget/nc langsung ke IP-nya
  grep -qE "(https?://([^/@ \"']*@)?|(^|[^[:alnum:]_])(curl|wget|nc|ncat|telnet)[[:space:]]+([^;|&]*[[:space:]\"'=])?)$META_ADDR" <<< "$code" && return 0

  # 2) IP di variabel + path khas API metadata
  grep -qE '(latest/(meta-data|user-data|api/token)|computeMetadata/v1|metadata/v1|metadata/instance|openstack/latest)' <<< "$code"
}

# Cetak (dipisah NUL) semua file yang terdeteksi. Argumen tambahan diteruskan ke find
find_meta() {
  local dir="$1" f
  shift
  find "$dir" \( -type d \( -name node_modules -o -name site-packages -o -name vendor -o -name .git \) -prune \) \
       -o \( -type f -size -5M "$@" -print0 \) 2>/dev/null \
    | xargs -0 -r grep -IlsZE "$META_ADDR" 2>/dev/null \
    | while IFS= read -r -d '' f; do
        is_meta_script "$f" && printf '%s\0' "$f"
      done
}

# Mode uji: monitor.sh --test /path  (hanya menampilkan, tanpa tindakan)
if [[ "$1" == "--test" ]]; then
  find_meta "${2:-$VOLUMES}" | tr '\0' '\n'
  exit 0
fi

mkdir -p "$STATE/warn" "$STATE/net" "$STATE/seen"

# Satu instance saja
exec 9>/var/run/monitor.lock
flock -n 9 || exit 0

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

  log "SUSPEND $UUID reason=$REASON delete_data=$DELETE_DATA"

  send_console "$CONTAINER_ID" "‼️ Kamu telah melanggar aturan $REASON" "$RED"
  send_console "$CONTAINER_ID" "‼️ Server kamu akan di SUSPEND!" "$RED"

  docker ps -a --filter "name=$UUID" -q | xargs -r docker rm -f >/dev/null 2>&1

  mysql -u root -D panel -e "
    UPDATE servers
    SET status='suspended'
    WHERE uuid='$UUID' OR uuidShort='$UUID';
  " 2>>"$LOG"

  (( DELETE_DATA == 1 )) && find "$dir" -mindepth 1 -delete 2>/dev/null

  rm -f "$STATE/warn/$UUID" "$STATE/warn/$UUID".* "$STATE/net/$UUID" "$STATE/seen/$UUID"
}

# Return 1 jika warning ditahan oleh cooldown
warn_user() {
  local UUID="$1"
  local CONTAINER_ID="$2"
  local VIOLATION="$3"
  local f="$STATE/warn/$UUID"
  local last="$f.${VIOLATION//[^A-Z]/_}"
  local now COUNT=0

  now=$(date +%s)
  (( now - $(cat "$last" 2>/dev/null || echo 0) < WARN_COOLDOWN )) && return 1

  if [[ -f "$f" ]] && (( now - $(stat -c %Y "$f") < WARN_TTL )); then
    COUNT=$(cat "$f")
  fi
  COUNT=$((COUNT + 1))
  echo "$COUNT" > "$f"
  echo "$now" > "$last"
  log "WARN $UUID $VIOLATION ($COUNT/3)"

  send_console "$CONTAINER_ID" "🚫 Terdeteksi $VIOLATION: WARNING ($COUNT/3)" "$YELLOW"

  (( COUNT >= 3 )) && nuke "$VOLUMES/$UUID" "$CONTAINER_ID" "$VIOLATION"
  return 0
}

check_server() {
  local dir="$1"
  local UUID CID out rc SIZE count f sum rx tx
  UUID=$(basename "$dir")

  # Abaikan folder yang bukan UUID server
  [[ "$UUID" =~ ^[0-9a-f]{8}-([0-9a-f]{4}-){3}[0-9a-f]{12}$ ]] || return

  CID=$(docker ps -a --filter "name=$UUID" -q | head -n1)

  # ---- DISK ----
  out=$(timeout 60 du -sx --block-size=1 "$dir" 2>/dev/null)
  rc=$?
  if (( rc == 124 )); then
    # du lambat belum tentu abuse (disk sibuk), pastikan dari jumlah file
    count=$(timeout 60 find "$dir" -xdev 2>/dev/null | head -n $((MAX_FILES + 1)) | wc -l)
    if (( count > MAX_FILES )); then
      warn_user "$UUID" "$CID" "FILE FLOOD"
    else
      log "INFO $UUID du timeout, terhitung $count file (tanpa sanksi)"
    fi
  else
    SIZE=${out%%[[:space:]]*}
    if [[ "$SIZE" =~ ^[0-9]+$ ]] && (( SIZE >= MAX_DISK_BYTES )); then
      nuke "$dir" "$CID" "KILL DISK PANEL"
      return
    fi
  fi

  # ---- METADATA (satu file yang sama hanya dihitung sekali) ----
  local fargs=()
  (( FULL_SCAN )) || fargs=(-mmin -3)
  while IFS= read -r -d '' f; do
    sum=$(sha256sum < "$f" | cut -d' ' -f1)
    grep -qxF "$sum" "$STATE/seen/$UUID" 2>/dev/null && continue
    log "META $UUID file=$(printf '%q' "$f")"
    if warn_user "$UUID" "$CID" "SCRIPT METADATA"; then
      [[ -d "$STATE/seen" ]] && echo "$sum" >> "$STATE/seen/$UUID"
    fi
    break
  done < <(find_meta "$dir" "${fargs[@]}")

  # ---- NETWORK ----
  [[ -n "$CID" ]] || return
  rx=$(docker exec "$CID" cat /sys/class/net/eth0/statistics/rx_bytes 2>/dev/null)
  tx=$(docker exec "$CID" cat /sys/class/net/eth0/statistics/tx_bytes 2>/dev/null)
  [[ "$rx" =~ ^[0-9]+$ && "$tx" =~ ^[0-9]+$ ]] || return

  local nf="$STATE/net/$UUID" now prx ptx trx ttx tstart drx dtx hit=""
  now=$(date +%s)
  if ! { [[ -f "$nf" ]] && read -r prx ptx trx ttx tstart < "$nf" && [[ -n "$tstart" ]]; }; then
    prx=$rx; ptx=$tx; trx=0; ttx=0; tstart=$now
  fi

  if (( now - tstart >= NET_WINDOW )); then
    trx=0; ttx=0; tstart=$now
  fi

  if (( rx >= prx )); then drx=$((rx - prx)); else drx=$rx; fi
  if (( tx >= ptx )); then dtx=$((tx - ptx)); else dtx=$tx; fi
  trx=$((trx + drx))
  ttx=$((ttx + dtx))

  if (( trx > MAX_NET_IN )); then
    hit="NETWORK ABUSE (INBOUND)"
  elif (( ttx > MAX_NET_OUT )); then
    hit="NETWORK ABUSE (OUTBOUND)"
  fi
  # Reset hitungan setelah kena, supaya 1x lonjakan tidak jadi 3 warning
  [[ -n "$hit" ]] && { trx=0; ttx=0; tstart=$now; }
  echo "$rx $tx $trx $ttx $tstart" > "$nf"

  [[ -n "$hit" ]] && warn_user "$UUID" "$CID" "$hit"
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

# Reset warning lama (kemungkinan berasal dari salah deteksi)
rm -rf /var/lib/monitor/warn /var/lib/monitor/net /var/lib/monitor/seen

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

systemctl daemon-reload
systemctl enable --now monitor.service
sleep 2

chattr +i /usr/local/bin/monitor.sh 2>/dev/null

if systemctl is-active --quiet monitor.service; then
  echo -e "\033[0;32m✅ MONITOR AKTIF (systemd)\033[0m"
else
  echo -e "\033[0;31m❌ MONITOR TIDAK AKTIF, cek: journalctl -u monitor -n 50\033[0m"
fi
