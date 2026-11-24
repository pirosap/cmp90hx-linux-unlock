#!/usr/bin/env bash
# Run the proven single-card ritual once per CMP 90HX (10de:220d),
# in lspci order, with consume + hammer per card. Sequential only:
# the ritual reloads the kernel module; never parallelise.
# NOTE: for manual post-boot runs, stop nvidia-persistenced first
# (it holds the module and blocks the ritual's unload/reload).
#
# v2 2026-11-24 (ritual-branch): VBIOS-dependent consume depth.
#   - .01 -> short path; .07 / .05 / other / undecidable -> full 34-cycle
#     walk (default, safe side). VBIOS detect order: nvidia-smi (the unit's
#     ExecStartPre loads the driver, so it answers at decision time; sysfs
#     rom is absent while the nvidia driver is bound, verified 2026-11-24)
#     -> sysfs rom -> measured BDF map of this host (17:00.0=.07,
#     65:00.0=.01, via nvidia-smi 2026-11-24) -> undecidable.
# v3 2026-11-24 am (cold-boot fix): the cold boot showed the 2-cycle short
#   walk never reaches table entry 33 (0x00823800 ECC_PLM), and the driver's
#   late-config/retrain for a GPU is gated on that register reading
#   0xffffffff ("CMP90 Gen2: skip, ECC_PLM=..." lines prove it). Speed regs
#   (PL_RATE/LINK_CONFIG) are set by the cycle walk, not by late-config.
#   Short walk is now the explicit cycle-set "0 1 33": the two recipe mask
#   writes plus the gate entry. Short runs pass CMP90_REQUIRE_GATE=1; if the
#   set left 0x00823800 closed consume exits rc=4 (no late, no hammer) and
#   the wrapper falls back to the full walk immediately.
#   Short-path cards are verified after the ritual (PCIe link speed/width
#   + FP32 matmul); on failure the full walk is re-run automatically.
#   A wrong pick or a slot swap therefore only costs time.
#   Env: CMP90_DRY_RUN=1 decide only, run nothing (also prints the expected
#        late-config target BDF per card).
#        CMP90_BDF_FILTER="0000:65:00.0 ..." process a subset only.
#        CMP90_SKIP_P2P=1 skip the trailing p2p-enable (manual runs).
#   Boot-deadlock note: p2p-enable (v2) now starts nvidia-persistenced with
#   "systemctl --no-block"; persistenced's override keeps After=us, so the
#   daemon is started by the boot transaction after this unit finishes and
#   the synchronous-start deadlock of 2026-11-24 10:52 cannot recur.
set -uo pipefail

CONSUME=/usr/local/sbin/cmp90hx-gen2-consume.sh
HAMMER=/usr/local/sbin/cmp90hx-gen2-hammer.sh
SHORT_SET="0 1 33"   # entries 0,1 (recipe 2 mask writes) + 33 (0x00823800 PLM gate entry)
MATMUL_MIN_TFLOPS=10
BENCH_PY=/home/pirosap/bench/bin/python
BENCH_SCRIPT=/home/pirosap/bench/matmul.py
DRY_RUN="${CMP90_DRY_RUN:-0}"
BDF_FILTER="${CMP90_BDF_FILTER:-}"
SKIP_P2P="${CMP90_SKIP_P2P:-0}"

mapfile -t BDFS < <(lspci -Dnn | awk '/10de:220d/ {print $1}')
[[ ${#BDFS[@]} -ge 1 ]] || { echo "FATAL: no CMP 90HX (10de:220d) found"; exit 2; }

echo "=== gen2-consume-all(v3) $(date -Is) cards=${#BDFS[@]}: ${BDFS[*]} dry=$DRY_RUN filter='${BDF_FILTER:-none}' ==="
if systemctl is-active --quiet nvidia-persistenced 2>/dev/null; then
    echo "WARN: nvidia-persistenced is active; consume's unload retries will race it (manual runs: stop it first)"
fi

# nvidia-smi prints 8-digit domains ("00000000:65:00.0"), lspci -D prints
# 4-digit ones ("0000:65:00.0"); compare the bus part after the domain.
decide() {
    local bdf="$1" busid ver="" src="" verdict why
    if command -v nvidia-smi >/dev/null 2>&1; then
        while IFS=',' read -r busid ver; do
            busid="${busid//[[:space:]]/}"; ver="${ver//[[:space:]]/}"
            [[ "${busid#*:}" == "${bdf#*:}" ]] && { src="nvidia-smi"; break; }
            ver=""
        done < <(timeout 60 nvidia-smi --query-gpu=pci.bus_id,vbios_version --format=csv,noheader 2>/dev/null)
    fi
    if [[ -z "$ver" && -r "/sys/bus/pci/devices/${bdf}/rom" ]]; then
        ver="$(timeout 20 cat "/sys/bus/pci/devices/${bdf}/rom" 2>/dev/null \
              | strings -a 2>/dev/null \
              | grep -om1 '94\.[0-9a-fA-F]\{2\}\.[0-9a-fA-F]\{2\}\.[0-9a-fA-F]\{2\}\.[0-9a-fA-F]\{2\}')"
        [[ -n "$ver" ]] && src="sysfs-rom"
    fi
    if [[ -z "$ver" ]]; then
        case "${bdf,,}" in
            0000:17:00.0) ver="94.02.74.00.07"; src="bdf-map-20261124" ;;
            0000:65:00.0) ver="94.02.74.00.01"; src="bdf-map-20261124" ;;
        esac
    fi
    if [[ -z "$ver" ]]; then
        verdict="full";  why="VBIOS undecidable -> full walk (safe side)"
    elif [[ "$ver" =~ ^94\.02\.74\.00\.01$ ]]; then
        verdict="short"; why="VBIOS .01 -> short walk (cycle-set '${SHORT_SET}': 2 recipe writes + PLM gate entry 33)"
    elif [[ "$ver" =~ ^94\.02\.74\.00\.07$ ]]; then
        # .07 short path adopted 2026-11-24: one-shot trial PASSED (VERIFY FP32 15.75 TFLOPS, no fallback)
        verdict="short"; why="VBIOS .07 -> short walk (cycle-set '${SHORT_SET}': 2 recipe writes + PLM gate entry 33)"
    else
        verdict="full";  why="VBIOS ${ver} -> full walk"
    fi
    echo "${verdict}|${src:-none}|${ver:-unknown}|${why}"
}

# run_one <bdf> <cycle-set | '' for full walk>.
# rc: 0 ok, 2 consume failed (abort), 4 short cycle-set left the late-config
# gate 0x00823800 closed (caller should fall back to the full walk).
run_one() {
    local bdf="$1" cycset="$2" tag="${1//:/_}"
    local envargs=() crc
    [[ -n "$cycset" ]] && envargs+=("CMP90_CYCLE_SET=$cycset" "CMP90_REQUIRE_GATE=1")
    echo "--- consume bdf=$bdf set=${cycset:-full-table}"
    env "${envargs[@]}" CMP90_BDF="$bdf" \
        CMP90_CONSUME_LOG="/var/log/cmp90hx-gen2-consume-${tag}.log" "$CONSUME"
    crc=$?
    if [[ "$crc" == 4 ]]; then
        echo "SHORT-GATE-FAIL bdf=$bdf: cycle-set left 0x00823800 closed (consume rc=4)"
        return 4
    fi
    if [[ "$crc" != 0 ]]; then
        echo "ABORT: consume failed for $bdf (rc=$crc); not continuing (see its log)"
        return 2
    fi
    echo "--- hammer bdf=$bdf"
    CMP90_BDF="$bdf" CMP90_HAMMER_LOG="/var/log/cmp90hx-gen2-hammer-${tag}.log" "$HAMMER" || \
        echo "WARN: hammer did not confirm Gen2 for $bdf (check link + log)"
    return 0
}

verify_card() {
    local bdf="$1" speed width idx="" busid i out fp32
    speed="$(cat "/sys/bus/pci/devices/${bdf}/current_link_speed" 2>/dev/null)"
    width="$(cat "/sys/bus/pci/devices/${bdf}/current_link_width" 2>/dev/null)"
    echo "VERIFY bdf=$bdf link='$speed' width='$width' (want 5.0 GT/s x16)"
    case "$speed" in
        *"5.0 GT/s"*|*"8.0 GT/s"*|*"16 GT/s"*) : ;;
        *) echo "VERIFY bdf=$bdf FAIL: link speed"; return 1 ;;
    esac
    [[ "$width" == "16" ]] || { echo "VERIFY bdf=$bdf FAIL: link width"; return 1; }
    if [[ ! -x "$BENCH_PY" || ! -f "$BENCH_SCRIPT" ]]; then
        echo "VERIFY bdf=$bdf FAIL: bench missing ($BENCH_PY / $BENCH_SCRIPT)"
        return 1
    fi
    while IFS=',' read -r i busid; do
        i="${i//[[:space:]]/}"; busid="${busid//[[:space:]]/}"
        [[ "${busid#*:}" == "${bdf#*:}" ]] && idx="$i"
    done < <(timeout 60 nvidia-smi --query-gpu=index,pci.bus_id --format=csv,noheader 2>/dev/null)
    if [[ -z "$idx" ]]; then
        echo "VERIFY bdf=$bdf FAIL: GPU not visible via nvidia-smi"
        return 1
    fi
    modprobe nvidia_uvm 2>/dev/null || true
    echo "VERIFY bdf=$bdf running FP32 matmul (CUDA index $idx, need >= ${MATMUL_MIN_TFLOPS} TFLOPS)"
    out="$(CUDA_VISIBLE_DEVICES="$idx" timeout 600 "$BENCH_PY" "$BENCH_SCRIPT" 2>&1)"
    printf '%s\n' "$out" | sed 's/^/    matmul| /'
    fp32="$(printf '%s\n' "$out" | awk '/^FP32/ {print $(NF-1)}' | head -1)"
    echo "VERIFY bdf=$bdf FP32=${fp32:-N/A} TFLOPS"
    [[ -n "$fp32" ]] || { echo "VERIFY bdf=$bdf FAIL: no FP32 result"; return 1; }
    if awk -v a="$fp32" -v b="$MATMUL_MIN_TFLOPS" 'BEGIN { exit !(a+0 >= b+0) }'; then
        echo "VERIFY bdf=$bdf PASS"
    else
        echo "VERIFY bdf=$bdf FAIL: FP32 ${fp32} < ${MATMUL_MIN_TFLOPS} TFLOPS"
        return 1
    fi
    return 0
}

rc=0
for bdf in "${BDFS[@]}"; do
    if [[ -n "$BDF_FILTER" ]]; then
        case " ${BDF_FILTER} " in
            *" ${bdf} "*) : ;;
            *) echo "skip bdf=$bdf (CMP90_BDF_FILTER)"; continue ;;
        esac
    fi
    IFS='|' read -r verdict src ver why <<<"$(decide "$bdf")"
    echo "DECIDE bdf=$bdf path=$verdict vbios=$ver via=$src ($why)"
    if [[ "$DRY_RUN" == "1" ]]; then
        if [[ "$verdict" == "short" ]]; then
            echo "DRY bdf=$bdf late-target=$bdf: fires only if cycle-set '${SHORT_SET}' leaves 0x00823800=0xffffffff; retrain+hammer target $bdf; gate closed -> rc=4 -> full-walk fallback"
        else
            echo "DRY bdf=$bdf late-target=$bdf: full walk opens gate at entry 33; retrain+hammer target $bdf"
        fi
        continue
    fi

    if [[ "$verdict" == "short" ]]; then
        run_one "$bdf" "$SHORT_SET"
        r=$?
        if [[ "$r" == 4 ]]; then
            echo "FALLBACK bdf=$bdf: short cycle-set did not open the gate -> full walk"
            if ! run_one "$bdf" ""; then
                rc=1
                break
            fi
            if verify_card "$bdf"; then
                echo "FALLBACK bdf=$bdf: full walk verified OK"
            else
                echo "WARN: bdf=$bdf post-fallback verify still failing (check link + matmul manually)"
            fi
        elif [[ "$r" != 0 ]]; then
            rc=1
            break
        elif verify_card "$bdf"; then
            echo "OK bdf=$bdf short path verified"
        else
            echo "FALLBACK bdf=$bdf: short verify FAILED -> re-running full walk"
            if ! run_one "$bdf" ""; then
                rc=1
                break
            fi
            if verify_card "$bdf"; then
                echo "FALLBACK bdf=$bdf: full walk verified OK"
            else
                echo "WARN: bdf=$bdf post-fallback verify still failing (check link + matmul manually)"
            fi
        fi
    else
        if ! run_one "$bdf" ""; then
            rc=1
            break
        fi
    fi
done

echo "=== gen2-consume-all done $(date -Is) rc=$rc ==="

if [[ "$DRY_RUN" != "1" && "$SKIP_P2P" != "1" && "$rc" == 0 && -x /usr/local/sbin/cmp90hx-p2p-enable.sh ]]; then
    /usr/local/sbin/cmp90hx-p2p-enable.sh || echo "WARN: p2p-enable failed (non-fatal)"
fi

exit "$rc"
