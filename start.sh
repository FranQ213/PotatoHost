#!/usr/bin/env bash
set -euo pipefail

# start.sh - bezpieczna wersja dla uruchamiania Minecraft server.jar
# - próba utworzenia swapu jeśli to możliwe (pomiń w kontenerze)
# - weryfikuje obecność Javy i podpowiada/instaluje OpenJDK 22 (kilka strategii)
# - pyta o przydział pamięci (1-15GB) i uruchamia JVM z zadanymi flagami

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRV_DIR="$SCRIPT_DIR/server"
CONF_FILE="$SRV_DIR/.mcserver.conf"
USER_AGENT="mc-server-setup/1.0 (https://example.invalid)"

log(){ printf "%s
" "$*"; }

mkdir -p "$SRV_DIR"
cd "$SRV_DIR" || { echo "❌ Nie mogę wejść do $SRV_DIR"; exit 1; }

# ===== helpers =====
get_mem_total_kb()    { awk '/MemTotal/ {print $2; exit}' /proc/meminfo 2>/dev/null || echo 0; }
get_mem_available_kb(){ awk '/MemAvailable/ {print $2; exit}' /proc/meminfo 2>/dev/null || echo 0; }
get_swap_total_kb()   { awk '/SwapTotal/ {print $2; exit}' /proc/meminfo 2>/dev/null || echo 0; }
get_disk_free_kb()    { df --output=avail -k "$SCRIPT_DIR" 2>/dev/null | tail -n1 || echo 0; }

# detect if running inside a container (docker / codespace / podman)
in_container=0
if grep -qE 'docker|lxc|kubepods|containerd' /proc/1/cgroup 2>/dev/null || [ -f /.dockerenv ] || [ -f /run/.containerenv ] 2>/dev/null; then
  in_container=1
fi

# read system values
total_kb=$(get_mem_total_kb)
avail_kb=$(get_mem_available_kb)
swap_kb=$(get_swap_total_kb)
disk_free_kb=$(get_disk_free_kb)

# convert to GB (integer)
total_gb=$(( total_kb / 1024 / 1024 ))
avail_gb=$(( avail_kb / 1024 / 1024 ))
swap_gb=$(( swap_kb / 1024 / 1024 ))
disk_free_gb=$(( disk_free_kb / 1024 / 1024 ))
[ "$avail_gb" -lt 1 ] && avail_gb=1
[ "$total_gb" -lt 1 ] && total_gb=1

log "🔎 System: MemTotal=${total_gb}G, MemAvailable=${avail_gb}G, SwapTotal=${swap_gb}G, DiskFree≈${disk_free_gb}G"

# ===== recommended swap heuristic =====
recommended_swap_gb=$(( (total_gb + 4) / 8 ))
if [ "$recommended_swap_gb" -lt 1 ]; then recommended_swap_gb=1; fi
if [ "$recommended_swap_gb" -gt 8 ]; then recommended_swap_gb=8; fi
log "ℹ️ Zalecany swap (heurystyka): ${recommended_swap_gb}G"

# ===== special rule: if total >=15 and no swap -> propose 2G =====
DEFAULT_SWAP_FOR_15GB=2
if [ "$total_gb" -ge 15 ] && [ "$swap_gb" -eq 0 ]; then
  propose_gb=$DEFAULT_SWAP_FOR_15GB
  log "⚠️ System ma >=15GB RAM i brak swapu. Proponuję utworzyć swap ${propose_gb}G (specjalna reguła)."
else
  propose_gb="$recommended_swap_gb"
fi

# If running inside a container, don't attempt swapon (usually impossible)
if [ "$in_container" -eq 1 ]; then
  log "ℹ️ Wykryto środowisko kontenerowe. Pominię próby aktywacji swapu (zwykle niedozwolone)."
  propose_gb=0
fi

# ensure disk space (leave ~1GB free)
if [ "$disk_free_gb" -lt $(( propose_gb + 1 )) ]; then
  if [ "$propose_gb" -gt 0 ]; then
    log "❌ Za mało miejsca na dysku aby utworzyć proponowany swap ${propose_gb}G (wolne: ${disk_free_gb}G)."
  fi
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

cleanup_swapfile_if_exists(){
  if [ -f "$SWAPFILE" ]; then
    sudo rm -f "$SWAPFILE" 2>/dev/null || true
  fi
}

# trap to cleanup if script interrupted during creation
trap 'cleanup_swapfile_if_exists' EXIT

if [[ "$yn" =~ ^[Yy]$ ]] && [ "$propose_gb" -gt 0 ]; then
  if [ "$SUDO_OK" -ne 1 ]; then
    log "❌ Brak 'sudo' w PATH — nie można utworzyć swapu automatycznie. Kontynuuję bez swap."
  else
    log "🔧 Tworzę plik swap ${propose_gb}G jako $SWAPFILE ..."
    # attempt fallocate then dd
    if sudo command -v fallocate >/dev/null 2>&1 && sudo fallocate -l "${propose_gb}G" "$SWAPFILE" 2>/dev/null; then
      :
    else
      sudo dd if=/dev/zero of="$SWAPFILE" bs=1M count=$(( propose_gb * 1024 )) status=progress || true
    fi
    sudo chmod 600 "$SWAPFILE"
    if ! sudo mkswap "$SWAPFILE" >/dev/null 2>&1; then
      log "❌ mkswap nie powiodło się. Usuwam plik i kontynuuję bez swap."
      sudo rm -f "$SWAPFILE" 2>/dev/null || true
    else
      if sudo swapon "$SWAPFILE" >/dev/null 2>&1; then
        FINAL_SWAP_CREATED=1
        log "✅ Swap ${propose_gb}G aktywowany jako $SWAPFILE"
        # odśwież wartości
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

# done with trap cleanup: if swap was created, we don't want trap to delete it
trap - EXIT

# ===== ensure java present (before asking RAM) =====
ensure_java_openjdk22(){
  # Try strategy 1: plain apt install openjdk-22-jre-headless
  if command -v apt >/dev/null 2>&1 && [ "$SUDO_OK" -eq 1 ]; then
    log "🔎 Próba instalacji 'openjdk-22-jre-headless' przez apt..."
    sudo apt update || true
    if sudo apt install -y openjdk-22-jre-headless >/dev/null 2>&1; then
      log "✅ openjdk-22 zainstalowane przez apt."
      return 0
    fi
    log "⚠️ openjdk-22 nie jest dostępne w standardowych repozytoriach lub instalacja nie powiodła się."

    # Strategy 2: Adoptium (Temurin) APT repo -> temurin-22-jre or temurin-22-jdk
    log "🔎 Próbuję dodać repozytorium Adoptium (Temurin) i zainstalować temurin-22..."
    sudo apt install -y wget gnupg ca-certificates >/dev/null 2>&1 || true
    # add key
    if wget -qO - https://packages.adoptium.net/artifactory/api/gpg/key/public | sudo gpg --dearmor -o /usr/share/keyrings/adoptium.gpg 2>/dev/null; then
      CODENAME=$(awk -F= '/^VERSION_CODENAME/{print $2}' /etc/os-release || echo "")
      echo "deb [signed-by=/usr/share/keyrings/adoptium.gpg] https://packages.adoptium.net/artifactory/deb ${CODENAME} main" | sudo tee /etc/apt/sources.list.d/adoptium.list >/dev/null
      sudo apt update || true
      if sudo apt install -y temurin-22-jre >/dev/null 2>&1 || sudo apt install -y temurin-22-jdk >/dev/null 2>&1; then
        log "✅ Temurin 22 zainstalowany przez repo Adoptium."
        return 0
      else
        log "⚠️ Instalacja Temurin 22 przez repo Adoptium nie powiodła się."
      fi
    else
      log "⚠️ Nie udało się pobrać klucza Adoptium lub wykonać gpg --dearmor."
    fi
  fi

  # Strategy 3: SDKMAN (user-install, nie wymaga sudo) - instaluje JDK w katalogu użytkownika
  if command -v curl >/dev/null 2>&1; then
    if [ ! -d "$HOME/.sdkman" ]; then
      log "🔎 Próba instalacji przez SDKMAN (user-local)."
      curl -s "https://get.sdkman.io" | bash >/dev/null 2>&1 || true
      # load sdkman into current shell if installed
      if [ -s "$HOME/.sdkman/bin/sdkman-init.sh" ]; then
        # shellcheck disable=SC1090
        source "$HOME/.sdkman/bin/sdkman-init.sh"
      fi
    fi
    if command -v sdk >/dev/null 2>&1; then
      if sdk install java 22.0.2-tem >/dev/null 2>&1 || sdk install java 22-open >/dev/null 2>&1 || sdk install java 22.0.2-temurin >/dev/null 2>&1; then
        log "✅ Java 22 zainstalowana przez SDKMAN."
        return 0
      else
        log "⚠️ SDKMAN zainstalowany, ale instalacja Java 22 nie powiodła się lub nie znaleziono identyfikatora."
      fi
    fi
  fi

  # Strategy 4: pobierz binarkę Temurin (tar.gz) i rozpakuj do /opt (wymaga sudo)
  if [ "$SUDO_OK" -eq 1 ]; then
    log "🔎 Próba pobrania binarki Temurin 22 i instalacji do /opt (wymaga sudo)."
    TMPDIR=$(mktemp -d)
    # attempt to fetch latest Temurin 22 tar.gz from Adoptium releases page (statyczny URL nie gwarantowany)
    # prefer manual install if automatic download fails
    # NOTE: automatyczne pobranie może zawieść w środowiskach bez internetu
    if command -v wget >/dev/null 2>&1; then
      # This URL is a best-effort placeholder; users may need to download manually if it fails
      WGET_URL="https://github.com/adoptium/temurin22-binaries/releases/latest/download/OpenJDK22U-jre_x64_linux_hotspot.tar.gz"
      if wget -qO "$TMPDIR/jre22.tar.gz" "$WGET_URL"; then
        sudo mkdir -p /opt/temurin-22
        sudo tar -xzf "$TMPDIR/jre22.tar.gz" -C /opt/temurin-22 --strip-components=1
        sudo ln -sfn /opt/temurin-22/bin/java /usr/bin/java || true
        if command -v java >/dev/null 2>&1; then
          log "✅ Temurin 22 zainstalowany do /opt/temurin-22 (symboliczne linki w /usr/bin)."
          rm -rf "$TMPDIR" || true
          return 0
        fi
      else
        log "⚠️ Nie udało się pobrać binarki Temurin automatycznie."
      fi
    fi
    rm -rf "$TMPDIR" || true
  fi

  return 1
}

if ! command -v java >/dev/null 2>&1; then
  log "❌ Nie znaleziono 'java' w PATH. Spróbuję zainstalować OpenJDK 22..."
  if ensure_java_openjdk22; then
    log "✅ Java 22 dostępna."
  else
    log "❌ Nie udało się automatycznie zainstalować Java 22."
    log "➡ Sprawdź dostępność pakietów w twojej dystrybucji (np. Ubuntu 'noble' może nie zawierać openjdk-22)."
    log "➡ Możesz zainstalować Temurin 22 ręcznie z https://adoptium.net lub dodać devcontainer z Javą."
    exit 1
  fi
fi

# ===== ask user how much RAM to assign (1-15) =====
# refresh available memory value (might have changed)
avail_kb=$(get_mem_available_kb)
avail_gb=$(( avail_kb / 1024 / 1024 ))
[ "$avail_gb" -lt 1 ] && avail_gb=1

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
