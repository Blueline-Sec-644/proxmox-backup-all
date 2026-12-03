#!/usr/bin/env bash
# =============================================================================
#  pve-backup-all.sh — interactive backup of VMs and LXC containers on Proxmox
#
#  Run on the Proxmox host shell as root. Every choice is asked in a menu:
#    1. Which LXC containers to back up (checklist, nothing ticked)
#    2. Which VMs to back up (checklist, nothing ticked)
#    3. Backup mode: snapshot (default) / suspend / stop
#    4. Where to save: any Proxmox backup storage or a custom directory
#    5. Compression
#    6. Retention (Proxmox storage only): keep everything or keep last N
#    7. Final confirmation — nothing runs before you say Yes
#
#  Each backup is labelled with guest NAME, ID and TIMESTAMP:
#    Proxmox storage  -> vzdump-<type>-<ID>-<timestamp>.<ext>, name in Notes,
#                        CSV manifest in /var/log/pve-backup-all/
#    Custom directory -> <dir>/pve-backup_<timestamp>/<ID>-<name>/vzdump-...
#                        + guest-info.txt per guest + manifest.csv per run
# =============================================================================
set -uo pipefail

VERSION="2.3.0"
TITLE="Proxmox Backup All v$VERSION"
LOG_DIR="/var/log/pve-backup-all"

# ---------- colours ----------
B=$'\e[1m'; R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; C=$'\e[36m'; N=$'\e[0m'
step() { printf '\n%s==> %s%s\n' "$B$C" "$*" "$N"; }
ok()   { printf '%s[OK]%s %s\n' "$G" "$N" "$*"; }
warn() { printf '%s[WARN]%s %s\n' "$Y" "$N" "$*"; }
die()  { printf '%s[ERROR]%s %s\n' "$R" "$N" "$*" >&2; exit 1; }
cancelled() { clear; printf '%sCancelled — nothing was backed up.%s\n' "$Y" "$N"; exit 0; }

# whiptail wrapper: answer on stdout, non-zero on Cancel/Esc.
# Always call as:  VAR=$(wt ...) || cancelled
wt() { whiptail --backtitle "$TITLE" "$@" 3>&1 1>&2 2>&3; }

human_kib() {
  awk -v k="${1:-0}" 'BEGIN{ split("KiB MiB GiB TiB PiB",u," "); i=1; v=k+0;
    while (v>=1024 && i<5) { v/=1024; i++ } printf "%.1f %s", v, u[i] }'
}
sanitize() { printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_'; }

# ---------- sanity checks ----------
[[ $EUID -eq 0 ]] || die "Run this as root on the Proxmox host."
for bin in vzdump qm pct pvesm whiptail; do
  command -v "$bin" >/dev/null 2>&1 || die "'$bin' not found — run this on a Proxmox VE host."
done
[[ -t 0 ]] || exec </dev/tty   # make menus work even when piped through curl

NODE="$(hostname)"

# =============================================================================
# Discover guests
# =============================================================================
declare -A G_TYPE=() G_NAME=() G_STATUS=()
declare -a G_IDS=()

while read -r id name status; do
  [[ "$id" =~ ^[0-9]+$ ]] || continue
  G_IDS+=("$id"); G_TYPE[$id]="qemu"; G_NAME[$id]="$name"; G_STATUS[$id]="$status"
done < <(qm list 2>/dev/null | awk 'NR>1 {print $1, $2, $3}')

# pct list: VMID Status [Lock] Name  -> name is the last column
while read -r id status name; do
  [[ "$id" =~ ^[0-9]+$ ]] || continue
  G_IDS+=("$id"); G_TYPE[$id]="lxc"; G_NAME[$id]="$name"; G_STATUS[$id]="$status"
done < <(pct list 2>/dev/null | awk 'NR>1 {print $1, $2, $NF}')

[[ ${#G_IDS[@]} -gt 0 ]] || die "No VMs or LXC containers found on node $NODE."
mapfile -t G_IDS < <(printf '%s\n' "${G_IDS[@]}" | sort -n)

# =============================================================================
# Menus
# =============================================================================
whiptail --backtitle "$TITLE" --title "Proxmox Backup All" --yesno \
"This will back up VMs and LXC containers on node: $NODE

Found ${#G_IDS[@]} guest(s).

You'll choose:
  • which LXC containers to back up
  • which virtual machines to back up
  • backup mode (snapshot / suspend / stop)
  • where to save the backups
  • compression and retention

Nothing runs until you confirm at the end.

Continue?" 20 64 || cancelled

# ---- 1 & 2. guest selection: LXC containers first, then VMs ----
# select_guests <qemu|lxc> <title> <label>  -> prints selected IDs, one per line
select_guests() {
  local want="$1" title="$2" label="$3" id items=() count=0 h sel
  for id in "${G_IDS[@]}"; do
    [[ "${G_TYPE[$id]}" == "$want" ]] || continue
    items+=("$id" "$(printf '%-24s %s' "${G_NAME[$id]}" "${G_STATUS[$id]}")" "OFF")
    count=$((count+1))
  done
  if [[ $count -eq 0 ]]; then
    whiptail --backtitle "$TITLE" --title "$title" --msgbox "No $label found on this node — skipping." 8 56 >&2
    return 0
  fi
  h=$(( count > 12 ? 12 : count ))
  sel=$(wt --title "$title" --separate-output --checklist \
"$count $label found (running and stopped).
SPACE = tick/untick, ENTER = continue.
Nothing is ticked. Tick the ones you WANT backed up." \
    $((h + 11)) 72 "$h" "${items[@]}") || return 1
  printf '%s\n' "${sel//\"/}"
}

while true; do
  SEL_LXC=$(select_guests lxc  "1/6  LXC containers"  "LXC containers") || cancelled
  SEL_VM=$(select_guests  qemu "2/6  Virtual machines" "virtual machines") || cancelled
  RUN_IDS=()
  while read -r id; do [[ -n "$id" ]] && RUN_IDS+=("$id"); done <<< "$SEL_LXC"$'\n'"$SEL_VM"
  [[ ${#RUN_IDS[@]} -gt 0 ]] && break
  whiptail --backtitle "$TITLE" --title "Nothing selected" --yesno \
"You didn't tick any containers or VMs.

Go back and choose?  (No = exit)" 10 56 || cancelled
done

# ---- 3. mode ----
MODE=$(wt --title "3/6  Backup mode" --radiolist \
"Choose the backup mode (SPACE to select, ENTER to continue):" 16 76 3 \
  "snapshot" "Live backup, no downtime (default)" ON \
  "suspend"  "Pause briefly during backup, short downtime" OFF \
  "stop"     "Shut down, back up, start again (most consistent)" OFF) || cancelled

# ---- 3. destination ----
STORAGE=""; DUMPDIR=""; ST_TYPE=""
declare -A S_TYPE=() S_AVAIL=()
MENU_ITEMS=()
while read -r name type status total used avail _; do
  [[ "$status" == "active" ]] || continue
  S_TYPE[$name]="$type"; S_AVAIL[$name]="$avail"
  MENU_ITEMS+=("$name" "$(printf '%-8s free: %s' "$type" "$(human_kib "$avail")")")
done < <(pvesm status --content backup 2>/dev/null | awk 'NR>1')
MENU_ITEMS+=("custom" "Custom directory path (USB, NFS mount, ...)")

n_items=$(( ${#MENU_ITEMS[@]} / 2 )); h=$(( n_items > 10 ? 10 : n_items ))
DEST=$(wt --title "4/6  Where to save" --menu \
"Choose where to save the backups.
(Only storages with 'VZDump backup file' content are listed.)" \
  $((h + 10)) 72 "$h" "${MENU_ITEMS[@]}") || cancelled

if [[ "$DEST" == "custom" ]]; then
  while true; do
    DUMPDIR=$(wt --title "4/6  Custom directory" --inputbox \
"Full path of the directory to save to (e.g. /mnt/usb/backups).
A folder pve-backup_<timestamp> will be created inside it." 11 72 "/mnt/backups") || cancelled
    DUMPDIR="${DUMPDIR%/}"
    if [[ "$DUMPDIR" != /* ]]; then
      whiptail --backtitle "$TITLE" --msgbox "Path must start with /" 8 40; continue
    fi
    if [[ ! -d "$DUMPDIR" ]]; then
      whiptail --backtitle "$TITLE" --yesno "'$DUMPDIR' does not exist. Create it?" 8 64 || continue
      mkdir -p "$DUMPDIR" || { whiptail --backtitle "$TITLE" --msgbox "Could not create $DUMPDIR" 8 60; continue; }
    fi
    break
  done
  DEST_FREE="$(human_kib "$(df -Pk "$DUMPDIR" | awk 'NR==2{print $4}')")"
  DEST_LABEL="Directory: $DUMPDIR"
else
  STORAGE="$DEST"; ST_TYPE="${S_TYPE[$DEST]}"
  DEST_FREE="$(human_kib "${S_AVAIL[$DEST]}")"
  DEST_LABEL="Storage: $STORAGE ($ST_TYPE)"
fi

# ---- 4. compression ----
if [[ "$ST_TYPE" == "pbs" ]]; then
  COMPRESS="zstd"   # PBS always compresses/deduplicates itself
else
  COMPRESS=$(wt --title "5/6  Compression" --radiolist \
"Choose compression:" 14 70 4 \
    "zstd" "Fast and small (recommended)" ON \
    "gzip" "Slower, widely compatible" OFF \
    "lzo"  "Fastest, larger files" OFF \
    "0"    "No compression" OFF) || cancelled
fi

# ---- 5. retention ----
PRUNE=""
if [[ -n "$STORAGE" ]]; then
  RET=$(wt --title "6/6  Retention" --radiolist \
"What to do with OLDER backups of the selected guests on '$STORAGE'?" 13 76 2 \
    "keep-all" "Keep all old backups (delete nothing)" ON \
    "keep-last" "Keep only the newest N backups per guest" OFF) || cancelled
  if [[ "$RET" == "keep-last" ]]; then
    while true; do
      KEEP=$(wt --title "6/6  Retention" --inputbox "Keep how many backups per guest (including this one)?" 9 64 "3") || cancelled
      [[ "$KEEP" =~ ^[1-9][0-9]*$ ]] && break
      whiptail --backtitle "$TITLE" --msgbox "Enter a whole number, 1 or more." 8 44
    done
    PRUNE="keep-last=$KEEP"
  fi
fi

# ---- review (scrollable, full list) + confirmation ----
TS="$(date +%Y-%m-%d_%H-%M-%S)"

# terminal size -> dialog size
read -r T_LINES T_COLS < <(stty size </dev/tty 2>/dev/null || echo "24 80")
[[ "$T_LINES" =~ ^[0-9]+$ && "$T_LINES" -ge 15 ]] || T_LINES=24
[[ "$T_COLS"  =~ ^[0-9]+$ && "$T_COLS"  -ge 60 ]] || T_COLS=80

# one guest entry, fixed width (40 chars)
fmt_guest() { printf '%-5s %-22.22s %-8s' "$1" "${G_NAME[$1]}" "${G_STATUS[$1]}"; }

# print a list of IDs in two columns (if the terminal is wide enough), else one
print_cols() {
  local ids=("$@") n=${#ids[@]} half i
  if (( T_COLS >= 92 && n > 1 )); then
    half=$(( (n + 1) / 2 ))
    for (( i=0; i<half; i++ )); do
      if (( i + half < n )); then
        printf '  %s   %s\n' "$(fmt_guest "${ids[$i]}")" "$(fmt_guest "${ids[$((i+half))]}")"
      else
        printf '  %s\n' "$(fmt_guest "${ids[$i]}")"
      fi
    done
  else
    for i in "${ids[@]}"; do printf '  %s\n' "$(fmt_guest "$i")"; done
  fi
}

R_LXC=(); R_VM=()
for id in "${RUN_IDS[@]}"; do
  [[ "${G_TYPE[$id]}" == lxc ]] && R_LXC+=("$id") || R_VM+=("$id")
done

REVIEW="$(mktemp)"
{
  echo "SETTINGS"
  echo "  Mode:         $MODE"
  echo "  Destination:  $DEST_LABEL"
  echo "  Free space:   $DEST_FREE"
  echo "  Compression:  $COMPRESS"
  echo "  Retention:    ${PRUNE:-keep all}"
  echo
  echo "LXC CONTAINERS (${#R_LXC[@]})"
  if [[ ${#R_LXC[@]} -gt 0 ]]; then print_cols "${R_LXC[@]}"; else echo "  (none)"; fi
  echo
  echo "VIRTUAL MACHINES (${#R_VM[@]})"
  if [[ ${#R_VM[@]} -gt 0 ]]; then print_cols "${R_VM[@]}"; else echo "  (none)"; fi
  echo
  echo "TOTAL: ${#RUN_IDS[@]} guest(s)"
} > "$REVIEW"

need_h=$(( $(wc -l < "$REVIEW") + 7 ))
box_h=$(( need_h < T_LINES - 2 ? need_h : T_LINES - 2 ))
box_w=$(( T_COLS >= 92 ? (T_COLS - 4 < 100 ? T_COLS - 4 : 100) : T_COLS - 4 ))

whiptail --backtitle "$TITLE" --title "Review: ${#RUN_IDS[@]} guest(s)  (arrows / PgUp / PgDn to scroll, ENTER when done)" \
  --scrolltext --textbox "$REVIEW" "$box_h" "$box_w" || { rm -f "$REVIEW"; cancelled; }
rm -f "$REVIEW"

EXTRA=""
[[ "$MODE" == "stop" ]] && EXTRA+=$'\n\n'"Running guests will be shut down one at a time, then started again."
[[ -n "$PRUNE" ]] && EXTRA+=$'\n\n'"OLDER backups beyond the newest $KEEP per guest WILL BE DELETED."

whiptail --backtitle "$TITLE" --title "Confirm" --yesno \
"Back up ${#RUN_IDS[@]} guest(s): ${#R_LXC[@]} LXC, ${#R_VM[@]} VM

Mode:         $MODE
Destination:  $DEST_LABEL$EXTRA

Start the backup now?" 16 72 || cancelled

clear

# =============================================================================
# Run backups
# =============================================================================
mkdir -p "$LOG_DIR"
LOGFILE="$LOG_DIR/backup_$TS.log"
exec > >(tee -a "$LOGFILE") 2>&1

if [[ -n "$DUMPDIR" ]]; then
  RUN_DIR="$DUMPDIR/pve-backup_$TS"
  mkdir -p "$RUN_DIR" || die "Could not create $RUN_DIR"
  MANIFEST="$RUN_DIR/manifest.csv"
else
  MANIFEST="$LOG_DIR/manifest_$TS.csv"
fi
echo "id,name,type,node,timestamp,mode,result,duration_s,backup" > "$MANIFEST"

step "Backing up ${#RUN_IDS[@]} guest(s) — mode: $MODE — $DEST_LABEL"
declare -a FAILED=()
total=${#RUN_IDS[@]}; n=0; START_ALL=$(date +%s)

for id in "${RUN_IDS[@]}"; do
  n=$((n+1))
  type="${G_TYPE[$id]}"; name="${G_NAME[$id]}"; safe="$(sanitize "$name")"
  label="[$n/$total] ${type/qemu/VM} $id ($name)"

  cmd=(vzdump "$id" --mode "$MODE" --compress "$COMPRESS")
  [[ "$COMPRESS" == "zstd" ]] && cmd+=(--zstd 0)
  if [[ -n "$STORAGE" ]]; then
    cmd+=(--storage "$STORAGE" --notes-template "{{guestname}} | ID {{vmid}} | {{node}} | $MODE")
    [[ -n "$PRUNE" ]] && cmd+=(--prune-backups "$PRUNE")
  else
    guest_dir="$RUN_DIR/${id}-${safe}"
    mkdir -p "$guest_dir"
    cmd+=(--dumpdir "$guest_dir")
  fi

  step "$label"
  t0=$(date +%s)
  if "${cmd[@]}"; then result="OK"; ok "$label done"
  else result="FAILED"; FAILED+=("$id ($name)"); warn "$label FAILED — continuing"; fi
  dur=$(( $(date +%s) - t0 ))

  backup=""
  if [[ "$result" == "OK" ]]; then
    if [[ -n "$STORAGE" ]]; then
      backup=$(pvesm list "$STORAGE" --content backup --vmid "$id" 2>/dev/null | awk 'NR>1{print $1}' | sort | tail -n1)
    else
      backup=$(ls -1t "$guest_dir"/vzdump-* 2>/dev/null | grep -vE '\.(log|notes)$' | head -n1)
      printf 'name=%s\nid=%s\ntype=%s\nnode=%s\nmode=%s\ntimestamp=%s\nfile=%s\n' \
        "$name" "$id" "$type" "$NODE" "$MODE" "$TS" "$(basename "${backup:-none}")" > "$guest_dir/guest-info.txt"
    fi
  fi
  printf '%s,"%s",%s,%s,%s,%s,%s,%s,"%s"\n' "$id" "$name" "$type" "$NODE" "$TS" "$MODE" "$result" "$dur" "$backup" >> "$MANIFEST"
done

elapsed=$(( $(date +%s) - START_ALL ))
step "Finished in $((elapsed/60))m $((elapsed%60))s"
printf '  Succeeded: %s / %s\n' "$(( total - ${#FAILED[@]} ))" "$total"
[[ ${#FAILED[@]} -gt 0 ]] && warn "Failed: ${FAILED[*]}"
printf '  Manifest:  %s\n  Log:       %s\n' "$MANIFEST" "$LOGFILE"
[[ -n "$DUMPDIR" ]] && printf '  Backups:   %s\n' "$RUN_DIR"

[[ ${#FAILED[@]} -eq 0 ]] || exit 2
exit 0
