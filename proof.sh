#!/bin/bash
# Proof for every CMP 90HX (10de:220d) present — single- or multi-card.
echo "=== CMP 90HX Linux unlock proof ($(hostname), $(date +%F)) ==="
for BDF in $(lspci -D -d 10de:220d | awk '{print $1}'); do
  IDX=$(nvidia-smi --query-gpu=index,pci.bus_id --format=csv,noheader \
        | awk -F', ' -v b="0000$BDF" '$2==b {print $1}')
  Q() { nvidia-smi -i "$IDX" --query-gpu="$1" --format=csv,noheader; }
  SPD=$(cat /sys/bus/pci/devices/$BDF/current_link_speed)
  WID=$(cat /sys/bus/pci/devices/$BDF/current_link_width)
  VEN=$(cat /sys/bus/pci/devices/$BDF/vendor); VEN=${VEN#0x}
  DEV=$(cat /sys/bus/pci/devices/$BDF/device); DEV=${DEV#0x}
  SVEN=$(cat /sys/bus/pci/devices/$BDF/subsystem_vendor); SVEN=${SVEN#0x}
  SDEV=$(cat /sys/bus/pci/devices/$BDF/subsystem_device); SDEV=${SDEV#0x}
  MC=$(Q clocks.max.memory); MC=${MC//[^0-9]/}
  BW=$(awk "BEGIN{printf \"%.1f\", $MC*2*320/8/1000}")
  case $SPD in
    "2.5 GT/s PCIe") GEN=1 ;;
    "5.0 GT/s PCIe") GEN=2 ;;
    "8.0 GT/s PCIe") GEN=3 ;;
    *) GEN="?" ;;
  esac
  echo "--- GPU $IDX  ($BDF) ---"
  echo "GPU    : $(Q name)"
  echo "VBIOS  : $(Q vbios_version)"
  echo "PCI ID : ${VEN^^}:${DEV^^} / Subsystem ${SVEN^^}:${SDEV^^}"
  echo "VRAM   : $(Q memory.total)"
  echo "Mem BW : $BW GB/s (theoretical: $MC MHz x2 x 320-bit)"
  echo "Driver : $(Q driver_version) (open kernel module, patched)"
  echo "PCIe   : $SPD x$WID  (= Gen$GEN x$WID)"
  echo "Power  : $(Q power.limit) cap / persistence $(Q persistence_mode)"
  echo "--- matmul (stock locked FP32 = 0.72 TFLOPS) ---"
  CUDA_VISIBLE_DEVICES=$IDX /home/pirosap/bench/bin/python /home/pirosap/bench/matmul.py | grep -i tflops
done
# --- peer-to-peer (BAR1), only meaningful with 2+ cards ---
N=$(lspci -D -d 10de:220d | wc -l)
if [ "$N" -ge 2 ]; then
  echo "--- peer-to-peer (BAR1) ---"
  for M in r w; do
    echo "topo -p2p $M:"
    nvidia-smi topo -p2p $M | awk '/^ *GPU[0-9]/'
  done
  SM=/usr/local/lib/cmp90hx/bar1_peer_smoke
  if [ -x "$SM" ]; then
    echo "SM peer test (direct read/write of peer memory, content-verified):"
    "$SM" | sed 's/^/  /'
  else
    echo "SM peer test: not installed ($SM)"
  fi
  SP=/usr/local/lib/cmp90hx/bar1_span_test
  if [ -x "$SP" ]; then
    echo "SM peer span test (strided write/read across the peer VRAM span, content-verified):"
    "$SP" | sed 's/^/  /'
  else
    echo "SM peer span test: not installed ($SP)"
  fi
fi
echo "======================================================="
