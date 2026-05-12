cat > /tmp/check-xdp-ready.sh <<'EOF' && chmod +x /tmp/check-xdp-ready.sh && /tmp/check-xdp-ready.sh
#!/usr/bin/env bash
# check-xdp-ready.sh — определить пригодность сервера к XDP по гайду Anza.
set -u

G=$'\033[32m'; R=$'\033[31m'; Y=$'\033[33m'; B=$'\033[34m'
M=$'\033[35m'; C=$'\033[36m'; D=$'\033[2m'; N=$'\033[0m'; BO=$'\033[1m'

echo
echo "##########################################################################"
echo "########## OUTPUT BELOW — copy from here when pasting back ###############"
echo "##########################################################################"
echo

printf "${BO}${M}═══════════════════════════════════════════════════════════════════════${N}\n"
printf "${BO}${M}  XDP READINESS CHECK — $(hostname) — $(date '+%Y-%m-%d %H:%M:%S')${N}\n"
printf "${BO}${M}═══════════════════════════════════════════════════════════════════════${N}\n\n"

DEFIFACE=$(ip route show default 2>/dev/null | awk '/default/ {print $5; exit}')
if [ -z "$DEFIFACE" ]; then
    printf "${R}✘ Не нашёл default route${N}\n"; exit 1
fi

xdp_grade() {
    case "$1" in
        mlx5_core)        echo "A+|Mellanox ConnectX-4/5/6 — эталонный native XDP, AF_XDP zero-copy полностью" ;;
        mlx4_core)        echo "A|Mellanox ConnectX-3 — native XDP, проверенная связка" ;;
        ice)              echo "A+|Intel E810 (100G) — native XDP_DRV + zero-copy" ;;
        i40e)             echo "A|Intel X710/XL710 (10/40G) — native XDP, рекомендуется Anza" ;;
        ixgbe)            echo "A-|Intel 82599/X550 (10G) — native XDP, классика" ;;
        igb)              echo "C|Intel I210/I350 (1G) — только generic mode (медленнее)" ;;
        igc)              echo "C|Intel I225/I226 (2.5G) — generic XDP, выигрыш минимальный" ;;
        bnxt_en)          echo "B|Broadcom NetXtreme-E — native XDP работает, НО запрещён --xdp-zero-copy" ;;
        sfc)              echo "A|Solarflare — native XDP" ;;
        nfp)              echo "A|Netronome Agilio — native XDP с hardware offload" ;;
        r8169|r8125)      echo "D|Realtek — только generic mode, профита ~0" ;;
        virtio_net)       echo "C-|Виртуальная карта — generic XDP только" ;;
        vmxnet3)          echo "C-|VMware — generic XDP" ;;
        e1000|e1000e)     echo "D|Старый Intel 1G — generic mode only" ;;
        tg3)              echo "D|Старый Broadcom — generic mode only" ;;
        *)                echo "?|Драйвер '$1' не в списке. Гугли '<drv> xdp native support'" ;;
    esac
}

# ----- UPLINK -----
printf "${BO}${C}▌ ACTIVE UPLINK${N}\n"
printf "  iface: ${BO}%s${N}\n" "$DEFIFACE"

DRIVER=$(ethtool -i "$DEFIFACE" 2>/dev/null | awk -F': ' '/^driver:/ {print $2}' | tr -d ' \r\n')
DRV_VER=$(ethtool -i "$DEFIFACE" 2>/dev/null | awk -F': ' '/^version:/ {print $2}')
FW_VER=$(ethtool -i "$DEFIFACE" 2>/dev/null | awk -F': ' '/^firmware-version:/ {print $2}')
[ -z "$DRIVER" ] && { printf "${R}✘ ethtool -i не работает${N}\n"; exit 1; }

printf "  driver: ${BO}%s${N}\n" "$DRIVER"
printf "  driver version: %s\n" "$DRV_VER"
printf "  firmware: %s\n" "$FW_VER"

LINK_SPEED=$(ethtool "$DEFIFACE" 2>/dev/null | awk -F': ' '/Speed:/ {print $2}' | tr -d ' \r\n')
LINK_DUPLEX=$(ethtool "$DEFIFACE" 2>/dev/null | awk -F': ' '/Duplex:/ {print $2}' | tr -d ' \r\n')
printf "  link: %s %s\n" "$LINK_SPEED" "$LINK_DUPLEX"

PROD=$(lshw -c network 2>/dev/null | awk -v iface="$DEFIFACE" '
    /logical name:/ {if ($NF == iface) found=1; else found=0}
    /product:/ {if (found) {sub(/^[ \t]*product:[ \t]*/, ""); print; exit}}
    ' )
[ -n "$PROD" ] && printf "  product: %s\n" "$PROD"
echo

# ----- VERDICT -----
printf "${BO}${C}▌ XDP VERDICT${N}\n"
RES=$(xdp_grade "$DRIVER")
GRADE="${RES%%|*}"; COMMENT="${RES#*|}"
case "$GRADE" in
    "A+") printf "  ${G}${BO}GRADE: A+  ★★★★★${N}  %s\n" "$COMMENT" ;;
    "A")  printf "  ${G}${BO}GRADE: A   ★★★★☆${N}  %s\n" "$COMMENT" ;;
    "A-") printf "  ${G}GRADE: A-  ★★★★☆${N}  %s\n" "$COMMENT" ;;
    "B")  printf "  ${G}GRADE: B   ★★★☆☆${N}  %s\n" "$COMMENT" ;;
    "C")  printf "  ${Y}GRADE: C   ★★☆☆☆${N}  %s\n" "$COMMENT" ;;
    "C-") printf "  ${Y}GRADE: C-  ★★☆☆☆${N}  %s\n" "$COMMENT" ;;
    "D")  printf "  ${R}GRADE: D   ★☆☆☆☆${N}  %s\n" "$COMMENT" ;;
    "?")  printf "  ${Y}GRADE: ?   ${N}  %s\n" "$COMMENT" ;;
esac
echo

# ----- RING BUFFERS (правильный парсинг) -----
printf "${BO}${C}▌ RING BUFFERS${N}\n"
RING_OUT=$(ethtool -g "$DEFIFACE" 2>/dev/null)
if [ -n "$RING_OUT" ]; then
    # Гениально простой подход: первая пара RX:/TX: после "Pre-set maximums:" = max,
    # вторая пара после "Current hardware settings:" = current. Берём по очереди.
    MAX_RX=$(echo "$RING_OUT" | awk '/Pre-set maximums:/{f=1;next} f && /^RX:/ {print $2; exit}')
    MAX_TX=$(echo "$RING_OUT" | awk '/Pre-set maximums:/{f=1;next} f && /^TX:/ {print $2; exit}')
    CUR_RX=$(echo "$RING_OUT" | awk '/Current hardware settings:/{f=1;next} f && /^RX:/ {print $2; exit}')
    CUR_TX=$(echo "$RING_OUT" | awk '/Current hardware settings:/{f=1;next} f && /^TX:/ {print $2; exit}')

    printf "  RX: current=${BO}%s${N} / max=%s\n" "${CUR_RX:-?}" "${MAX_RX:-?}"
    printf "  TX: current=${BO}%s${N} / max=%s\n" "${CUR_TX:-?}" "${MAX_TX:-?}"

    is_pow2() {
        local n="$1"
        [[ "$n" =~ ^[0-9]+$ ]] || { echo "no"; return; }
        [ "$n" -gt 0 ] && [ $((n & (n-1))) -eq 0 ] && echo "yes" || echo "no"
    }
    P1=$(is_pow2 "$CUR_RX"); P2=$(is_pow2 "$CUR_TX")
    if [ "$P1" = "no" ] || [ "$P2" = "no" ]; then
        printf "  ${Y}⚠ RX/TX не power-of-2${N} — Anza рекомендует:\n"
        # Подбираем ближайший power-of-2 ≤ max
        suggest=512
        for s in 4096 2048 1024 512; do
            if [ "${MAX_RX:-0}" -ge "$s" ] 2>/dev/null && [ "${MAX_TX:-0}" -ge "$s" ] 2>/dev/null; then
                suggest=$s; break
            fi
        done
        printf "    ${C}ethtool -G %s rx %s tx %s${N}\n" "$DEFIFACE" "$suggest" "$suggest"
    else
        printf "  ${G}✔ size is power-of-2${N}\n"
    fi
else
    printf "  ${Y}ethtool -g не вернул данных${N}\n"
fi
echo

# ----- MULTI-QUEUE (правильный парсинг) -----
printf "${BO}${C}▌ MULTI-QUEUE${N}\n"
CHAN_OUT=$(ethtool -l "$DEFIFACE" 2>/dev/null)
if [ -n "$CHAN_OUT" ]; then
    MAX_CMB=$(echo "$CHAN_OUT" | awk '/Pre-set maximums:/{f=1;next} f && /^Combined:/ {print $2; exit}')
    CUR_CMB=$(echo "$CHAN_OUT" | awk '/Current hardware settings:/{f=1;next} f && /^Combined:/ {print $2; exit}')
    MAX_RXQ=$(echo "$CHAN_OUT" | awk '/Pre-set maximums:/{f=1;next} f && /^RX:/ {print $2; exit}')
    MAX_TXQ=$(echo "$CHAN_OUT" | awk '/Pre-set maximums:/{f=1;next} f && /^TX:/ {print $2; exit}')

    printf "  combined channels: current=${BO}%s${N} / max=%s\n" "${CUR_CMB:-?}" "${MAX_CMB:-?}"
    [ -n "$MAX_RXQ" ] && [ "$MAX_RXQ" != "n/a" ] && printf "  RX queues max: %s\n" "$MAX_RXQ"
    [ -n "$MAX_TXQ" ] && [ "$MAX_TXQ" != "n/a" ] && printf "  TX queues max: %s\n" "$MAX_TXQ"

    Q_USABLE="${CUR_CMB:-0}"
    [ "${MAX_CMB:-0}" -gt "$Q_USABLE" ] 2>/dev/null && Q_USABLE="${CUR_CMB:-0}"
    if [ "${MAX_CMB:-0}" -le 1 ] 2>/dev/null && [ "${MAX_RXQ:-0}" -le 1 ] 2>/dev/null; then
        printf "  ${R}✘ Single queue NIC — XDP-параллелизм невозможен${N}\n"
    elif [ "${CUR_CMB:-0}" -ge 4 ] 2>/dev/null; then
        printf "  ${G}✔ multi-queue (≥4) — XDP отлично масштабируется по ядрам${N}\n"
    elif [ "${CUR_CMB:-0}" -ge 2 ] 2>/dev/null; then
        printf "  ${G}✔ multi-queue${N}\n"
    fi
else
    printf "  ${Y}ethtool -l не вернул данных${N}\n"
fi
echo

# ----- KERNEL / BPF -----
printf "${BO}${C}▌ KERNEL / BPF SUPPORT${N}\n"
KVER=$(uname -r)
printf "  kernel: %s\n" "$KVER"
KMAJOR=$(echo "$KVER" | cut -d. -f1)
KMINOR=$(echo "$KVER" | cut -d. -f2)
if [ "$KMAJOR" -gt 5 ] || { [ "$KMAJOR" -eq 5 ] && [ "$KMINOR" -ge 3 ]; }; then
    printf "  ${G}✔ kernel ≥ 5.3 — AF_XDP zero-copy поддерживается${N}\n"
elif [ "$KMAJOR" -ge 4 ]; then
    printf "  ${Y}⚠ kernel 4.x — XDP есть, zero-copy может отсутствовать${N}\n"
else
    printf "  ${R}✘ kernel слишком старый${N}\n"
fi
[ -f /sys/kernel/btf/vmlinux ] && printf "  ${G}✔ BTF (vmlinux) присутствует${N}\n"
echo

# ----- CPU / NUMA -----
printf "${BO}${C}▌ CPU / NUMA${N}\n"
NCPU=$(nproc)
NNODES=$(lscpu | awk '/NUMA node\(s\):/ {print $3}')
printf "  CPU cores: %s\n" "$NCPU"
printf "  NUMA nodes: %s" "$NNODES"
if [ "${NNODES:-1}" -eq 1 ] 2>/dev/null; then
    printf " ${Y}(Anza советует ≥2 для разделения PoH/XDP)${N}\n"
else
    printf " ${G}✔${N}\n"
fi
echo

# ----- AGAVE -----
printf "${BO}${C}▌ AGAVE VERSION${N}\n"
if command -v agave-validator &>/dev/null; then
    VER=$(agave-validator --version 2>/dev/null | awk '{print $2}')
    printf "  version: ${BO}%s${N}\n" "$VER"
    VM=$(echo "$VER" | cut -d. -f1)
    Vm=$(echo "$VER" | cut -d. -f2)
    Vp=$(echo "$VER" | cut -d. -f3 | grep -oE '^[0-9]+')
    if [ "${VM:-0}" -gt 3 ] 2>/dev/null \
       || { [ "${VM:-0}" -eq 3 ] && [ "${Vm:-0}" -gt 0 ]; } \
       || { [ "${VM:-0}" -eq 3 ] && [ "${Vm:-0}" -eq 0 ] && [ "${Vp:-0}" -ge 9 ]; }; then
        printf "  ${G}✔ XDP supported (need ≥ 3.0.9)${N}\n"
    else
        printf "  ${R}✘ Update agave to ≥ 3.0.9${N}\n"
    fi
else
    printf "  ${Y}agave-validator не найден в PATH${N}\n"
fi

echo
echo "##########################################################################"
echo "########## END OF OUTPUT — copy everything from the first ########## #####"
echo "##########################################################################"
EOF
