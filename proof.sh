#!/bin/bash
BDF=$(lspci -D -d 10de:220d | awk '{print $1}' | head -1)
Q() { nvidia-smi --query-gpu="$1" --format=csv,noheader; }
SPD=$(cat /sys/bus/pci/devices/$BDF/current_link_speed)
WID=$(cat /sys/bus/pci/devices/$BDF/current_link_width)
VEN=$(cat /sys/bus/pci/devices/$BDF/vendor); VEN=${VEN#0x}
DEV=$(cat /sys/bus/pci/devices/$BDF/device); DEV=${DEV#0x}
SVEN=$(cat /sys/bus/pci/devices/$BDF/subsystem_vendor); SVEN=${SVEN#0x}
SDEV=$(cat /sys/bus/pci/devices/$BDF/subsystem_device); SDEV=${SDEV#0x}
MC=$(Q clocks.max.memory); MC=${MC//[^0-9]/}
BW=$(awk "BEGIN{printf \"%.1f\", $MC*2*320/8/1000}")

echo "=== CMP 90HX Linux unlock proof ($(hostname), $(date +%F)) ==="
echo "GPU    : $(Q name)"
echo "VBIOS  : $(Q vbios_version)"
echo "PCI ID : ${VEN^^}:${DEV^^} / Subsystem ${SVEN^^}:${SDEV^^}"
echo "VRAM   : $(Q memory.total)"
echo "Mem BW : $BW GB/s (theoretical: $MC MHz x2 x 320-bit)"
echo "Driver : $(Q driver_version) (open kernel module, patched)"
echo "PCIe   : $SPD x$WID  (= Gen2 x16)"
echo "Power  : $(Q power.limit) cap / persistence $(Q persistence_mode)"
echo "--- matmul (stock locked FP32 = 0.72 TFLOPS) ---"
~/bench/bin/python ~/bench/matmul.py | grep -i tflops
echo "======================================================="
