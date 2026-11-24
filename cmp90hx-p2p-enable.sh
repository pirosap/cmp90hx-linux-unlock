#!/usr/bin/env bash
# Enable BAR1 PCIe P2P on the CMP 90HX cards (10de:220d), as a tail step
# AFTER cmp90hx-gen2-consume-all.sh has succeeded: the privilege masks and
# the Gen2 link live in the devices and survive the module reload below
# (proven manually on llm2, 2026-11-23: topo r/w OK, SM peer test PASS,
# 5.29 GB/s both directions on a mixed .01/.07 pair under separate root
# ports). Requires the 0200-patched module installed in MODDIR.
#
# Session-scoped by design: any normal module load (or a boot without
# this step) returns to the standard state (topo NS).
#
# Opt out: touch /etc/cmp90hx/no-p2p, or run with CMP90_P2P=0.
# On ANY failure this script restores the standard module load and
# exits 0: P2P is an enhancement, never a boot blocker.
set -uo pipefail

MODDIR="/lib/modules/$(uname -r)/updates/cmpunlocker-90hx-stockflow"
SMTEST=/usr/local/lib/cmp90hx/bar1_peer_smoke
PL=210   # W per-card cap, re-applied after the reload (resets on unload)

log() { echo "cmp90hx-p2p: $*"; }

[[ "${CMP90_P2P:-1}" == 1 ]] || { log "disabled by CMP90_P2P=0; skipping"; exit 0; }
[[ ! -e /etc/cmp90hx/no-p2p ]] || { log "disabled by /etc/cmp90hx/no-p2p; skipping"; exit 0; }
[[ -f "$MODDIR/nvidia.ko" ]] || { log "patched module not found in $MODDIR; skipping"; exit 0; }

mapfile -t BDFS < <(lspci -Dnn | awk '/10de:220d/ {print $1}')
[[ ${#BDFS[@]} -ge 2 ]] || { log "need >=2 CMP 90HX for P2P, found ${#BDFS[@]}; skipping"; exit 0; }

fallback() {
    log "FALLBACK: $1 -- restoring standard module load"
    modprobe -r nvidia_uvm nvidia_drm nvidia_modeset nvidia_peermem nvidia 2>/dev/null
    modprobe nvidia 2>/dev/null
    modprobe nvidia_uvm 2>/dev/null
    # v2 2026-11-24: --no-block. A synchronous start from inside the
    # cmp90hx-gen2-consume.service transaction deadlocks: nvidia-persistenced
    # is ordered After= that unit, so its start job waits for the very
    # ExecStart this script runs under (observed 2026-11-24 boot: stuck
    # ~6 min until a manual stop of the consume unit broke the cycle).
    systemctl --no-block start nvidia-persistenced.service 2>/dev/null
    exit 0
}

echo "=== cmp90hx-p2p-enable $(date -Is) cards=${#BDFS[@]}: ${BDFS[*]} ==="

# 1. Quiesce: persistenced holds the module. No GPU clients exist at this
#    point by local policy (Strata / LLM services are manual-start).
systemctl stop nvidia-persistenced.service 2>/dev/null
if fuser /dev/nvidia* >/dev/null 2>&1; then
    fallback "GPU device files still in use"
fi

# 2. Unload the stack.
modprobe -r nvidia_uvm nvidia_drm nvidia_modeset nvidia_peermem nvidia 2>/dev/null || \
modprobe -r nvidia_uvm nvidia_drm nvidia_modeset nvidia_peermem nvidia 2>/dev/null
if lsmod | grep -q '^nvidia '; then
    fallback "nvidia module still loaded after unload"
fi

# 3. IOMMU: set each GPU's group to identity (devices are unbound now).
for bdf in "${BDFS[@]}"; do
    grp=$(basename "$(readlink -f "/sys/bus/pci/devices/$bdf/iommu_group")")
    echo identity > "/sys/kernel/iommu_groups/$grp/type" || \
        fallback "cannot set IOMMU group $grp to identity"
    log "IOMMU group $grp ($bdf) -> identity"
done

# 4. ACS: clear the redirect bits (0x000c) on every ACS-capable device
#    (in practice only the GPUs' root ports carry them set).
for p in /sys/bus/pci/devices/*; do
    d=${p##*/}
    lspci -s "$d" -vv 2>/dev/null | grep -q ACSCtl || continue
    old=$(setpci -s "$d" ECAP_ACS+0x6.w 2>/dev/null) || continue
    [[ -n "$old" ]] || continue
    new=$(printf '%04x' $((0x$old & ~0xc)))
    if [[ "$new" != "$old" ]]; then
        log "ACS $d ACSCtl $old -> $new"
        setpci -s "$d" ECAP_ACS+0x6.w="$new"
    fi
done

# 5. Load the patched module with the P2P parameters, then UVM.
modprobe ecc 2>/dev/null; modprobe ecdh_generic 2>/dev/null
insmod "$MODDIR/nvidia.ko" \
    NVreg_EnableResizableBar=1 NVreg_DmaRemapPeerMmio=0 \
    NVreg_RegistryDwords="ForceP2P=0x111;CLForceP2P=0x111;RMForceP2PType=1;RMPcieP2PType=1;RMForceStaticBar1=1;PeerMappingOverride=1;RMDisableFeatureDisablement=1" \
    || fallback "insmod nvidia.ko with P2P parameters failed"
insmod "$MODDIR/nvidia-uvm.ko" 2>/dev/null || modprobe nvidia_uvm || \
    fallback "nvidia-uvm load failed"
sleep 3

# 6. Verify: topo must report OK on every directed pair, for r and w;
#    when the SM smoke binary is installed, its content test is the gate.
pairs=$(( ${#BDFS[@]} * (${#BDFS[@]} - 1) ))
ok=1
for mode in r w; do
    cnt=$(nvidia-smi topo -p2p "$mode" 2>/dev/null | awk '/^ *GPU[0-9]/' | grep -o 'OK' | wc -l)
    [[ "$cnt" -eq "$pairs" ]] || ok=0
done
if [[ -x "$SMTEST" ]]; then
    "$SMTEST" || ok=0
else
    log "WARN: $SMTEST not installed; topo-only verification"
fi
[[ "$ok" == 1 ]] || fallback "verification failed (topo / SM test)"

# 7. Restore the runtime state: persistence daemon + per-card power caps.
#    --no-block: same deadlock avoidance as fallback() above.
systemctl --no-block start nvidia-persistenced.service 2>/dev/null
for i in "${!BDFS[@]}"; do
    nvidia-smi -i "$i" -pl "$PL" >/dev/null 2>&1
done

log "P2P enabled and verified on ${#BDFS[@]} cards (BAR1 mode)"
echo "=== cmp90hx-p2p-enable done $(date -Is) ==="
exit 0
