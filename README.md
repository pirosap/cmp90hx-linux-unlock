# CMP 90HX with VBIOS 94.02.74.00.07 — compute unlock + PCIe Gen2 x16 on Linux

A working record of unlocking a CMP 90HX whose VBIOS is **94.02.74.00.07** — the
revision that the mainstream tooling (pearlfortune/cmpunlocker) refuses, and for
which the only public route (NatsumeAi) had demonstrated Gen2 only at x4.

Result on this card:

- **Compute unlock**: FP32 15.65 / TF32 35.30 / BF16 54.51 / FP16 67.35 TFLOPS
  (8192³ matmul @250W; locked FP32 is 0.72 TFLOPS)
- **PCIe Gen2 x16**: link at 5.0 GT/s, width x16; host-to-device 6.30 GB/s
  (vs ~3.1 GB/s at Gen1)

## Environment

| | |
|---|---|
| Card | CMP 90HX (GA102, 10GB GDDR6X), VBIOS 94.02.74.00.07, DevID 10de:220d, Subsys 10de:1555 |
| Host | ASUS PRIME X299-DELUXE, Core i9-7960X |
| OS | Ubuntu Server 24.04.5 LTS |
| Kernel | **6.8.0-149-generic, held** (`apt-mark hold`) — modules are built per-kernel |
| Compiler | gcc 13.3 (the READMEs mention gcc-14; Ubuntu's 6.8 kernel is gcc-13-built and 13 works) |
| Driver | NVIDIA open kernel modules 610.43.03 |
| Secure Boot | Fully disabled, keys cleared |

## Procedure

### 1. Driver install — install the stock modules *before* stockflow

Install userspace first (`--no-kernel-modules` gives you the GSP firmware), but
note that `stockflow-install.sh` resolves the *currently installed* `nvidia.ko`
and checks its version/vermagic. With no stock module present it fails with
`cannot resolve current nvidia.ko`. Do one normal module-including install of
610.43.03 first, then run the stockflow installer.

### 2. Stockflow (compute unlock, patches 0001–0015)

Using the stockflow bundle from pearlfortune/cmpunlocker **v0.1.28**,
`CMP90_STOCKFLOW_VARIANT=rejoin15`.

- **Trap**: `build-candidate.sh` dies *silently* (no output, no artifact) if
  `make` is not installed. Install `build-essential` first; diagnose with `bash -x`.
- Install lands the modules in
  `/lib/modules/$(uname -r)/updates/cmpunlocker-90hx-stockflow/`.
  Rollback: `stockflow-restore.sh` + reboot.
- `cmpunlocker-rs` **verify refuses .07**:
  `expected one of 94.02.74.00.05, 94.02.74.00.01, got 94.02.74.00.07`.
  That is the tool's support table, not a verdict on the card. (Patching the
  binary's display strings does not help — the comparison table is separate.)
  **Proof is by measurement** (see the matmul numbers above).
- This unit's power limits: **min 100W / max = default 250W** (the mining-era
  "210W floor" lore does not apply). Idle 73W / 37°C with fan stop.

### 3. Back up the VBIOS first

The sysfs `rom` attribute **does not exist** on this card. Use NVFlash 5.867
(Linux, the **x64** build): unbind the card from nouveau, then
`nvflash -i 0 --save`. Keep the dump private; do not redistribute it.

### 4. Gen2 patches (0016 + 0017) — and the version drift

0016 is jdowning100's *rejoin16*; 0017 is NatsumeAi's .07-specific Gen2 patch,
applied on top of 0016.

**The 0016 distributed today is not the 0016 that 0017 was written against.**
The repo's history is squashed to a single commit, and the current 0016 has
since been revised:

- the `CMP90_BATCH_TEST` debug block inside the write-spec block was removed,
- the late-Gen2-config gate already uses `0x0008e1b0`,
- the late-config block was simplified — the VSEC unlock writes and the
  PL_RATE write were dropped.

Consequences:

- 0017's `nv.c` hunk #3 fails on a rejoin15-only tree but applies once 0016 is
  in — always dry-run in order.
- 0017's hunks #5/#6 for `kernel_gsp_booter_tu102.c` fail even after 0016,
  because their context is the *old* 0016 text.

**Fix applied here** (see `0017-booter-fixup.patch`): port 0017's semantics onto
the current tree by hand —

1. Delete the entire rejoin16 write-spec block (the file-driven
   one-write-per-module-load mechanism). On .07 it is replaced by the
   gen2-idx mechanism.
2. Replace the late-Gen2-config block wholesale with 0017's version: VSEC
   unlock restored, PL_RATE as a bit-18 set (not the full `0x00240036` write),
   before/after readback logging (`CMP90_GEN2CHAIN`), and no writes to
   LnkCap / LnkCtl2 / OPT_GEN23.

### 5. Build — use the source root, not kernel-open/

**Trap**: running `make` inside `kernel-open/` rebuilds only the OS layer and
silently links **stale RM objects** from `src/nvidia/_out/Linux_x86_64/`.
Your `src/nvidia` changes simply never reach the binary. The correct entry
point (as in `build-candidate.sh`) is:

```
make -C <source-root> modules -j$(nproc) KERNEL_UNAME=$(uname -r)
```

Verify the binary actually contains your change before installing:

```
strings kernel-open/nvidia.ko | grep -c CMP90_GEN2CHAIN   # 0 = stale build, 3 = good
```

Then copy the five `.ko` files into the updates directory and `depmod -a`.

### 6. The ritual (every cold boot)

The PCIe privilege masks re-lock on a real power cycle, so this runs after
every cold boot. A warm reboot is not a substitute: the scripts assume the
true power-on state, and the PSU/board rails need ~60s off to fully discharge
so the card's power-on reset actually triggers.

```
# cold boot (power off >= 60 s) first, then:
gcc -O2 -o scripts/bar0rw scripts/bar0rw.c        # in NatsumeAi's repo
sudo scripts/cmp90hx-gen2-consume.sh              # 34 cycles, ~11 s each
sudo scripts/cmp90hx-gen2-hammer.sh               # only if the link is not Gen2 yet
cat /sys/bus/pci/devices/0000:17:00.0/current_link_speed   # -> 5.0 GT/s PCIe
sudo nvidia-smi -pl 210                           # power cap resets on power cycle
```

Notes from actually running it:

- **Stop anything holding the GPU first.** If `nvidia_uvm` is loaded, the
  consume script cannot unload the module (`Module nvidia is in use`) and
  aborts. `modprobe -r nvidia_uvm` first. A `watch -n 1 nvidia-smi` monitor
  blocks the unload just as effectively — the one-shot `nvidia-smi` is
  harmless, the respawning watch is not. Diagnose with the refcount in
  `lsmod` and `fuser -v /dev/nvidia*`.
  (For a permanent setup, fold "remove nvidia_uvm first" into the systemd
  unit that runs the ritual, rather than blacklisting uvm.)
- Progress lives in `/var/lib/cmpunlocker-rs/gen2-idx`. Re-running after an
  abort is safe: entries already written are skipped by readback.
- On this card the final load's late-config changed only VSEC
  (`0x00001001 -> 0x00000001`); MISC1 / CYA0 / PL_RATE / LINK_CONFIG_0 were
  already at their target values after the mask table was consumed.
  Retrain passed on attempt 1 after one fail. `hammer.sh` was not needed.
- If the GPU falls off the bus: power off ≥60s. Do not loop FLR/SBR, and do
  not write LnkCap.

"Success" standard used here: the card runs the supervisor workload stably
under real load for several days — the numbers above are the starting line,
not the finish.

### 7. Unattended operation (systemd)

The ritual now runs from a systemd unit at every boot, with
`nvidia-persistenced` ordered after it to hold the power cap. Getting there
took three traps, all invisible from an interactive shell:

- **The preflight needs an *initialised* card, not just a loaded module.**
  The consume script's preflight reads the FEAT privilege mask
  (BAR0 `0x823804`) and aborts with `FEAT not open; compute unlock first`
  if it reads the locked value `0xffffff8f`. A bare `modprobe nvidia`
  does **not** open it — the mask opens only when a client first
  initialises the device. A boot-time unit that merely loads the module
  fails in seconds. The `ExecStartPre` chain that works:

  ```
  ExecStartPre=/usr/sbin/modprobe nvidia
  ExecStartPre=/bin/sleep 10
  ExecStartPre=/usr/bin/nvidia-smi -L
  ExecStartPre=-/usr/sbin/modprobe -r nvidia_uvm
  ```

  After the `nvidia-smi -L`, the preflight reads `0xffffffff` and the
  consume runs. (The interactive runs never showed this: by the time you
  run the script by hand, something has always opened the device.)

- **fbcon holds `nvidia_drm`.** On this host a second NVIDIA card (GTX 970)
  provided the console, and the framebuffer console kept `nvidia_drm` /
  `nvidia_modeset` loaded, so the ritual's module unload failed instantly
  (`Module nvidia_drm is in use`). The 90HX needs neither module:
  blacklist both and rebuild the initramfs; the display card's console
  falls back to efifb.

- **The power cap evaporates without persistence mode.** `nvidia-smi -pl`
  reports success, but with persistence mode disabled the driver resets
  device state when the last client exits, and the limit quietly returns
  to the 250W default. Run `nvidia-persistenced` (installed from the
  sample init bundle shipped with the driver) with
  `After=cmp90hx-gen2-consume.service` and apply the cap from its
  `ExecStartPost`. It holds the device open, so stop it before any manual
  ritual run — the same class of blocker as `nvidia_uvm`.

Two behavioural corrections to §6, measured on this machine:

- **A warm reboot re-locks too.** The masks and the Gen2 link state reset
  on *any* reboot, not only on power cycles. `hammer.sh` alone cannot
  restore Gen2 from that state (80 retrains, link stuck at Gen1), but a
  full consume run from the warm-rebooted state works — the ≥60s
  power-off is only the fallback reset if a run aborts abnormally, not a
  prerequisite for a clean re-run.
- **Headless works.** The PRIME X299-DELUXE (BIOS 4401) POSTs and boots
  with no VGA device at all — Q-Code `AA` — with *Wait for 'F1' If Error*
  disabled and CSM disabled. The 90HX is PCI class 0302, not VGA, so the
  1-long-3-short "No VGA detected" beep still sounds, but boot continues.
  No display crutch card is needed, which is what makes a dual-90HX build
  in this board's slots practical.

### 8. Multi-card: running the ritual per card

With two 90HX cards installed, the §7 unit treats only the *first*
`10de:220d` in `lspci` order — the consume script's default target. The
second card keeps whatever link it trained at POST: on this host the
untreated card came up Gen1 x16 on one boot and Gen1 x8 (downgraded) on
another, and stayed there until it was given its own full consume +
hammer run (`CMP90_BDF=0000:65:00.0`, with `nvidia-persistenced`
stopped first).

The fix is a thin wrapper, `cmp90hx-gen2-consume-all.sh` (in this
repo): it enumerates every `10de:220d` in `lspci` order and runs the
proven single-card ritual once per card — consume, then hammer — with
per-card logs (`/var/log/cmp90hx-gen2-consume-<BDF>.log`,
`/var/log/cmp90hx-gen2-hammer-<BDF>.log`). Sequential only: the ritual
reloads the kernel module, so the cards cannot be treated in parallel.
A consume failure aborts the loop; a hammer failure is a warning.

Wire it into the same unit with a drop-in
(`/etc/systemd/system/cmp90hx-gen2-consume.service.d/override.conf`),
keeping the §7 `ExecStartPre` chain:

```
[Service]
ExecStart=
ExecStart=/usr/local/sbin/cmp90hx-gen2-consume-all.sh
TimeoutStartSec=1800
```

`TimeoutStartSec` matters: two cards take ~19 minutes, well over the
900 s the unit previously allowed. With one card installed the wrapper
reduces to exactly the §6/§7 flow, so single- and multi-card hosts run
the same unit. `proof.sh` likewise reports per card.

Result on this host (2026-11-23), a mixed-VBIOS pair — .07
(94.02.74.00.07) in PCIEX16_3 and .01 (94.02.74.00.01) in PCIEX16_1,
both subsystem 10de:1555: cold boot, the unit finished rc=0, and both
cards read 5.0 GT/s x16 in sysfs afterwards — including the .01 card
recovering from its earlier Gen1 x8 state through the wrapper's own
retrain, no reseat needed. The .01 card's compute unlock measured
FP32 13.93 / TF32 33.45 / BF16 48.37 / FP16 63.00 TFLOPS (matmul
@210W), level with the .07 card at the same cap.

One dual-card caveat: peer-to-peer stays off. `nvidia-smi topo -p2p a`
reports NS in both directions on the stock unlocked driver, so
multi-GPU work copies through host memory; nothing in this procedure
changes that.

## Acknowledgments

This write-up exists only because of other people's work. The unlock itself
is entirely theirs; what is recorded here is one application of it to a
VBIOS .07 card, plus the traps found on the way. Thank you to:

- **pearlfortune** — [cmpunlocker](https://github.com/pearlfortune/cmpunlocker):
  the stockflow patch set (0001–0015) behind the compute unlock.
- **jdowning100** — [cmpunlocker](https://github.com/jdowning100/cmpunlocker):
  rejoin16 (0016), the PCIe Gen2 patch.
- **NatsumeAi** — [CMP-90HX-Compute-PCIE2.0-unlock](https://github.com/NatsumeAi/CMP-90HX-Compute-PCIE2.0-unlock):
  the only public route for VBIOS .07, and 0017.
- **Wh1stle05** — [cmp90hx](https://github.com/Wh1stle05/cmp90hx):
  the persistent-unlock recipe and lineage documentation this builds on.

Any errors in this document are the author's, not theirs.
