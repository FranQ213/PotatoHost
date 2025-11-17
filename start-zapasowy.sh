#!/usr/bin/env bash
set -euo pipefail

# start.sh - bezpieczna wersja: próba utworzenia swapu (jeśli możliwe),
# potem uruchomienie Minecraft JVM z -Xmx równym żądaniu lub fallbackiem do dostępnej pamięci.
# Uruchamiaj w katalogu, w którym jest podkatalog "server" z server.jar

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRV_DIR="$SCRIPT_DIR/server"
CONF_FILE="$SRV_DIR/.mcserver.conf"
USER_AGENT="mc-server-setup/1.0 (https://example.invalid)"

log(){ echo -e "$@"; }

mkdir -p "$SRV_DIR"
cd "$SRV_DIR" || { echo "❌ Nie mogę wejść do $SRV_DIR"; exit 1; }

# ===== helpers =====
get_mem_total_kb()    { awk '/MemTotal/ {print $2; exit}' /proc/meminfo 2>/dev/null || echo 0; }
get_mem_available_kb(){ awk '/MemAvailable/ {print $2; exit}' /proc/meminfo 2>/dev/null || echo 0; }
get_swap_total_kb()   { awk '/SwapTotal/ {print $2; exit}' /proc/meminfo 2>/dev/null || echo 0; }
get_disk_free_kb()    { df --output=avail -k "$SCRIPT_DIR" 2>/dev/null | tail -n1 || echo 0; }

total_kb=$(get_mem_total_kb)
avail_kb=$(get_mem_available_kb)
swap_kb=$(get_swap_total_kb)
disk_free_kb=$(get_disk_free_kb)

total_gb=$(( total_kb / 1024 / 1024 ))
avail_gb=$(( avail_kb / 1024 / 1024 ))
swap_gb=$(( swap_kb / 1024 / 1024 ))
disk_free_gb=$(( disk_free_kb / 1024 / 1024 ))
[ "$avail_gb" -lt 1 ] && avail_gb=1
[ "$total_gb" -lt 1 ] && total_gb=1

log "🔎 System: MemTotal=${total_gb}G, MemAvailable=${avail_gb}G, SwapTotal=${swap_gb}G, DiskFree≈${disk_free_gb}G"

# ===== recommended swap heuristic =====
# Heurystyka: recommended_swap ≈ round(total_gb / 8), min 1GB, max 8GB
recommended_swap_gb=$(( (total_gb + 4) / 8 ))
if [ "$recommended_swap_gb" -lt 1 ]; then recommended_swap_gb=1; fi
if [ "$recommended_swap_gb" -gt 8 ]; then recommended_swap_gb=8; fi
log "ℹ️ Zalecany swap (heurystyka): ${recommended_swap_gb}G"

# ===== special rule: if total >=15 and no swap -> propose 2G (twoja prośba) =====
DEFAULT_SWAP_FOR_15GB=2
if [ "$total_gb" -ge 15 ] && [ "$swap_gb" -eq 0 ]; then
  propose_gb=$DEFAULT_SWAP_FOR_15GB
  log "⚠️ System ma >=15GB RAM i brak swapu. Proponuję utworzyć swap ${propose_gb}G (specjalna reguła)."
else
  propose_gb="$recommended_swap_gb"
fi

# ensure disk space (leave ~1GB free)
if [ "$disk_free_gb" -lt $(( propose_gb + 1 )) ]; then
  log "❌ Za mało miejsca na dysku aby utworzyć proponowany swap ${propose_gb}G (wolne: ${disk_free_gb}G)."
  propose_gb=0
fi

# ===== ask user to create swap if needed =====
SWAPFILE="/swapfile_mc_auto"
FINAL_SWAP_CREATED=0
SUDO_OK=0
if command -v sudo >/dev/null 2>&1; then SUDO_OK=1; fi

if [ "$propose_gb" -gt 0 ] && [ "$swap_gb" -eq 0 ]; then
  read -rp "🔧 Utworzyć plik swap ${propose_gb}G (wymaga sudo)? (Y/n) [Y]: " yn
  yn=${yn:-Y}
else
  yn="n"
fi

if [[ "$yn" =~ ^[Yy]$ ]] && [ "$propose_gb" -gt 0 ]; then
  if [ "$SUDO_OK" -ne 1 ]; then
    log "❌ Brak 'sudo' w PATH — nie można utworzyć swapu automatycznie. Kontynuuję bez swap."
  else
    log "🔧 Tworzę plik swap ${propose_gb}G jako $SWAPFILE ..."
    # spróbuj utworzyć plik swap (fallocate, fallback dd)
    if sudo fallocate -l "${propose_gb}G" "$SWAPFILE" 2>/dev/null; then
      :
    else
      sudo dd if=/dev/zero of="$SWAPFILE" bs=1M count=$(( propose_gb * 1024 )) status=none
    fi
    sudo chmod 600 "$SWAPFILE"
    if ! sudo mkswap "$SWAPFILE" >/dev/null 2>&1; then
      log "❌ mkswap nie powiodło się. Usuwam plik i kontynuuję bez swap."
      sudo rm -f "$SWAPFILE" 2>/dev/null || true
    else
      # spróbuj włączyć swap, ale jeśli nie pójdzie - nie przerywamy działania
      if sudo swapon "$SWAPFILE" >/dev/null 2>&1; then
        FINAL_SWAP_CREATED=1
        log "✅ Swap ${propose_gb}G aktywowany jako $SWAPFILE"
        # odswież wartości
        swap_kb=$(get_swap_total_kb)
        swap_gb=$(( swap_kb / 1024 / 1024 ))
        avail_kb=$(get_mem_available_kb)
        avail_gb=$(( avail_kb / 1024 / 1024 ))
      else
        log "❌ Nie udało się włączyć swapu (Operation not permitted lub brak uprawnień)."
        log "➡ Usuwam nieaktywny plik swap (jeśli utworzony)."
        sudo rm -f "$SWAPFILE" 2>/dev/null || true
        FINAL_SWAP_CREATED=0
      fi
    fi
  fi
fi

# ===== ask user how much RAM to assign (1-15) =====
while true; do
  echo
  read -rp "⚙️ Ile GB RAM chcesz przydzielić JVM dla Minecraft (1-15)? [zalecane=${avail_gb}G]: " RAM_CHOICE
  RAM_CHOICE=${RAM_CHOICE:-$avail_gb}
  if ! [[ "$RAM_CHOICE" =~ ^[0-9]+$ ]]; then
    echo "❌ Podaj liczbę całkowitą."
    continue
  fi
  if [ "$RAM_CHOICE" -lt 1 ] || [ "$RAM_CHOICE" -gt 15 ]; then
    echo "❌ Zakres dozwolony to 1–15 GB."
    continue
  fi
  break
done

# if requested > available, warn and allow force or fallback to available
if [ "$RAM_CHOICE" -gt "$avail_gb" ]; then
  echo
  echo "⚠️ Uwaga: MemAvailable=${avail_gb}G, a żądasz ${RAM_CHOICE}G."
  read -rp "Chcesz wymusić ${RAM_CHOICE}G (może spowodować OOM/freeze) czy ustawić na ${avail_gb}G? (f = force / a = ustaw dostępne) [a]: " choice
  choice=${choice:-a}
  if [[ "$choice" =~ ^[Ff]$ ]]; then
    ALLOC_GB="$RAM_CHOICE"
  else
    ALLOC_GB="$avail_gb"
  fi
else
  ALLOC_GB="$RAM_CHOICE"
fi

# final clamp & info
if [ "$ALLOC_GB" -lt 1 ]; then ALLOC_GB=1; fi
if [ "$ALLOC_GB" -gt 15 ]; then ALLOC_GB=15; fi

MEM_ARG="${ALLOC_GB}G"
log
log "🚀 Uruchamiam serwer: java -Xms1G -Xmx${MEM_ARG} (GC log -> logs/gc.log)"
if [ "$FINAL_SWAP_CREATED" -eq 1 ]; then
  log "ℹ️ Swap utworzony jako $SWAPFILE. Aby usunąć później: sudo swapoff $SWAPFILE && sudo rm -f $SWAPFILE"
fi

# ===== prepare & run JVM =====
if [ ! -f server.jar ]; then
  echo "❌ Nie znaleziono server.jar w $SRV_DIR. Umieść go tam i uruchom skrypt ponownie."
  exit 1
fi

mkdir -p logs
GC_LOG_FILE="logs/gc.log"

JAVA_CMD=(java
  -Xms1G
  -Xmx"${MEM_ARG}"
  -XX:+UseG1GC
  -XX:MaxGCPauseMillis=200
  -XX:+UnlockExperimentalVMOptions
  -XX:+ParallelRefProcEnabled
  -XX:InitiatingHeapOccupancyPercent=45
  -XX:+OptimizeStringConcat
  -XX:+AlwaysPreTouch
  -XX:+DisableExplicitGC
  -Xlog:gc*:file="${GC_LOG_FILE}":time,uptime,level,tags
  -XX:+HeapDumpOnOutOfMemoryError
  -XX:HeapDumpPath=./heapdump.hprof
  -jar server.jar
  nogui
)

# exec JVM (zastąpi proces skryptu)
exec "${JAVA_CMD[@]}"

