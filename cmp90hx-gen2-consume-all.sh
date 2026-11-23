#!/usr/bin/env bash
# Run the proven single-card ritual once per CMP 90HX (10de:220d),
# in lspci order, with consume + hammer per card. Sequential only:
# the ritual reloads the kernel module; never parallelise.
# NOTE: for manual post-boot runs, stop nvidia-persistenced first
# (it holds the module and blocks the ritual's unload/reload).
set -uo pipefail

CONSUME=/usr/local/sbin/cmp90hx-gen2-consume.sh
HAMMER=/usr/local/sbin/cmp90hx-gen2-hammer.sh

mapfile -t BDFS < <(lspci -Dnn | awk '/10de:220d/ {print $1}')
[[ ${#BDFS[@]} -ge 1 ]] || { echo "FATAL: no CMP 90HX (10de:220d) found"; exit 2; }

echo "=== gen2-consume-all $(date -Is) cards=${#BDFS[@]}: ${BDFS[*]} ==="

rc=0
for bdf in "${BDFS[@]}"; do
    tag="${bdf//:/_}"
    echo "--- consume bdf=$bdf ---"
    if ! CMP90_BDF="$bdf" CMP90_CONSUME_LOG="/var/log/cmp90hx-gen2-consume-${tag}.log" "$CONSUME"; then
        echo "ABORT: consume failed for $bdf; not continuing (see its log)"
        rc=1
        break
    fi
    echo "--- hammer bdf=$bdf ---"
    CMP90_BDF="$bdf" CMP90_HAMMER_LOG="/var/log/cmp90hx-gen2-hammer-${tag}.log" "$HAMMER" || \
        echo "WARN: hammer did not confirm Gen2 for $bdf (check link + log)"
done

echo "=== gen2-consume-all done $(date -Is) rc=$rc ==="

# Optional tail step: BAR1 peer-to-peer (README §9). Session-scoped and
# self-falling-back; disable with /etc/cmp90hx/no-p2p or CMP90_P2P=0.
if [[ "$rc" == 0 && -x /usr/local/sbin/cmp90hx-p2p-enable.sh ]]; then
    /usr/local/sbin/cmp90hx-p2p-enable.sh || echo "WARN: p2p-enable failed (non-fatal)"
fi

exit "$rc"
