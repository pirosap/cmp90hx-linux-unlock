#!/bin/bash
BDF=$(lspci -D -d 10de:220d | awk '{print $1}' | head -1)
Q() { nvidia-smi --query-gpu="$1" --format=csv,noheader; }
SPD=$(cat /sys/bus/pci/devices/$BDF/current_link_speed)
WID=$(cat /sys/bus/pci/devices/$BDF/current_link_width)

echo "=== CMP 90HX Linux unlock proof ($(hostname), $(date +%F)) ==="
echo "GPU    : $(Q name)"
echo "VBIOS  : $(Q vbios_version)"
echo "Driver : $(Q driver_version) (open kernel module, patched)"
echo "PCIe   : $SPD x$WID  (= Gen2 x16)"
echo "Power  : $(Q power.limit) cap / persistence $(Q persistence_mode)"
echo "--- matmul (stock locked FP32 = 0.72 TFLOPS) ---"
~/bench/bin/python ~/bench/matmul.py | grep -i tflops
echo "======================================================="
