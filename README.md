# CMP 90HX with VBIOS 94.02.74.00.07 — compute unlock + PCIe Gen2 x16 + BAR1 peer-to-peer + idle-power control on Linux

A working record of unlocking a CMP 90HX whose VBIOS is **94.02.74.00.07** — the
revision that the mainstream tooling (pearlfortune/cmpunlocker) refuses, and for
which the only public route (NatsumeAi) had demonstrated Gen2 only at x4.

Result on this card:

- **Compute unlock**: FP32 15.65 / TF32 35.30 / BF16 54.51 / FP16 67.35 TFLOPS
  (8192³ matmul @250W; locked FP32 is 0.72 TFLOPS)
- **PCIe Gen2 x16**: link at 5.0 GT/s, width x16; host-to-device 6.30 GB/s
  (vs ~3.1 GB/s at Gen1)

With a second card in the host (§8), the same driver also does **BAR1
peer-to-peer** (§9). On this host's mixed pair — this .07 card plus a
.01 card, under different CPU root ports — the SM content-verification
test passes in both directions at **5.29 GB/s** GPU↔GPU, and the
enable step is chained into the boot ritual. The P2P patch itself is
iatethelogs/cmp90hx_pwner's, applied verbatim; what §9 records is
that it holds on the mixed, cross-root-port pair.

§11 covers the remaining wart: idle power. A loaded driver leaves
each card in P0 with its memory at full clock (~74–89 W per card);
a third-party P-state daemon brings the proven card to P8 at
≈19 W idle, with the unlock and the Gen2 link verified unchanged
across the wake cycle.

## Environment

| | |
|---|---|
| Card | CMP 90HX (GA102, 10GB GDDR6X), VBIOS 94.02.74.00.07, DevID 10de:220d, Subsys 10de:1555 |
| Host | ASUS PRIME X299-DELUXE, Core i9-7960X |
| RAM | 192GB DDR4-2400 |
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
multi-GPU work copies through host memory; nothing in §§1–8 changes
that. §9 adds a separate, session-scoped step that does.

The per-card walk depth is VBIOS-branched since wrapper v2/v3 — see §10.

### 9. Peer-to-peer over BAR1 (session-scoped)

The CMP's PCIe peer path is wired to a mailbox transport the card
cannot use, and the BAR1 P2P HAL dispatch is stubbed out — that is why
§8's `topo -p2p a` reads NS. The hardware BAR1 path (BAR1 aperture +
GMMU peer PTEs, the same shape as GH100's PCIe route) is present.
**iatethelogs/cmp90hx_pwner** patches it back in: patch `0200`
rewires the BAR1 P2P dispatch to the GH100 implementation and flips
the P2P defaults to BAR1. The patch, the registry set, the enable
procedure and the verification test below are all theirs, applied
verbatim; this section records where it landed on this host.

Upstream ships one monolithic script and no license file, so nothing
of theirs is vendored here. Fetch the script and cut the two pieces
out of its heredocs:

```
curl -LO https://raw.githubusercontent.com/iatethelogs/cmp90hx_pwner/main/cmp90hxpwner.sh
awk "/<<'EOF_CMP90_BAR1_PATCH'/{f=1; next} /^EOF_CMP90_BAR1_PATCH\$/{f=0} f" \
    cmp90hxpwner.sh > 0200-cmp90hx-bar1-p2p.patch     # 134 lines
awk "/<<'EOF_CMP90_BAR1_CUDA'/{f=1; next} /^EOF_CMP90_BAR1_CUDA\$/{f=0} f" \
    cmp90hxpwner.sh > bar1_peer_smoke.cu              # 136 lines
```

**Build.** Apply `0200` on top of the §2 + §4 tree (stockflow 0015 +
0016 + the §4 0017 fixup): the four files it touches do not overlap
the earlier patches, and `patch -p1 --dry-run` is clean. Build and
install exactly as in §5. Verify the marker before installing:

```
strings kernel-open/nvidia.ko | grep -c CMP90_BAR1_P2P_6104303   # 1 = good
```

**Trap**: `srcversion` does **not** change (in this build it does not
cover the RM sources — identical before and after `0200`). The marker
string is the only reliable discriminator between the two builds.

A normal boot is unaffected by the patched module: the §7/§8 ritual
finishes rc=0, the matmul numbers are unchanged, and `topo -p2p a`
still reads NS. The patch alone enables nothing; P2P is switched on
per session, after the ritual, by reloading the module with a
registry parameter set (upstream's recipe): stop GPU clients and
`nvidia-persistenced`, unload the stack, set each GPU's IOMMU group
to `identity`, clear the ACS redirect bits (`ECAP_ACS+0x6`, mask
`0x000c`) on ACS-capable devices, `insmod` the patched `nvidia.ko`
with the parameters, then `nvidia-uvm.ko`. On this host the ACS step
changed exactly the two root ports (`0000:16:00.0`, `0000:64:00.0`,
`001d -> 0011`). `cmp90hx-p2p-enable.sh` (in this repo) is that
sequence as a script; its header lists the exact parameters.

**Verification.** `nvidia-smi topo -p2p r` / `w` reporting OK is
necessary, not sufficient — upstream says so themselves, and the
patched capability path is exactly the code that prints it. The gate
used here is their SM test (the `.cu` extracted above, built with
`nvcc -std=c++14 -O2`): a kernel on each GPU reads a known pattern
out of the *other* GPU's allocation through the UVA pointer, writes
its own pattern back, and the owner verifies every word, in both
directions. Result on this host: `BAR1_SM_PEER_ALL_PASS`.

Measured on this host (2026-11-23):

- The pair is **mixed VBIOS** (.07 + .01) under **different CPU root
  ports** (PCIEX16_3 via `0000:16:00.0`, PCIEX16_1 via
  `0000:64:00.0`). Upstream's published pair sits in one segment
  (`0000:02:00.0` / `0000:03:00.0`); the cross-root-port path —
  the open question for this board — works.
- Bandwidth, torch peer copy of 256 MiB × 20: **5.29 GB/s in both
  directions** (~67% of the Gen2 x16 line rate, 2.5× the 2.09 GB/s
  host-staged path measured on the stock unlocked driver).
  Upstream reports ~6.70 GB/s with an SM copy on their same-segment
  pair; the gap is consistent with the root-port hop and the
  copy-engine measurement.
- **BAR1 did not resize.** `resource1` stayed 256 MiB on both cards
  despite the resizable-BAR parameters, and upstream's own verify
  gate (BAR1 ≥ 10 GiB) would reject this state — yet the SM test
  passed full content verification in both directions, so on this
  platform RM evidently establishes the peer mapping on demand.
  Recorded as an observation about this host, not as a reason to
  skip the check elsewhere.

**Correction (2026-11-30).** The BAR1 observation in this section is wrong. Both cards advertise a Physical Resizable BAR, and BAR1's current size is 16 GiB: `resource1` spans 16 GiB on both cards (e.g. 0x0000010000000000–0x00000103ffffffff on 0000:17:00.0), as `sudo lspci -vv` confirms. The 256 MiB state was real but transient: the firmware assigns BAR1 at its 256 MiB default at boot, and the NVIDIA driver resizes it to 16 GiB at module load (kernel log at t≈241 s: "BAR 1 [mem size 0x10000000 …] releasing", then "[mem 0x10000000000–0x103ffffffff] assigned", on both cards) — the §9 reading is consistent with that pre-resize state. The upstream verify gate (BAR1 ≥ 10 GiB) is therefore satisfied on this host, and the SM test's pass needs no on-demand-mapping explanation. The P2P measurements above are unaffected.

**Span verification (2026-12-01).** The SM test above moves 16 KiB:
it proves the peer path is open, not that the whole window works.
`bar1_span_test.cu` (this repo; `proof.sh` runs it when installed at
`/usr/local/lib/cmp90hx/bar1_span_test`) verifies the span: each GPU
allocates 9 GiB in the peer's VRAM, writes 64 KiB pattern blocks at a
64 MiB stride across the span, then reads them back through the peer
mapping and checks every word. Writing and verifying are separate
phases, so a hole in the window — or two offsets aliasing to the
same physical location — fails the test. Result on this host:
`BAR1_SPAN_PEER_ALL_PASS` (145 blocks per direction, no mismatches).
The capture below shows the chain on both cards: the Resizable BAR
capability (`BAR 1: current size: 16GB, supported: 64MB … 16GB`),
the driver's 16 GiB assignment in the kernel log, and `proof.sh`
passing with the span test included.

![BAR1 span proof — lspci, dmesg, and proof.sh with the span test](reports/bar1-span-proof-2026-12-01.png)

**Automation.** Because the LLM services on this host are
manual-start, nothing races the enable step, so it appends to the
unlock flow instead of inserting before a service:
`cmp90hx-gen2-consume-all.sh` calls `cmp90hx-p2p-enable.sh` at its
end, only when the ritual returned rc=0. The script gates on the
topo OK counts *and* the SM test, re-applies the 210 W caps (they
reset on module unload), and on any failure restores the standard
module load and exits 0 — P2P is an enhancement, never a boot
blocker. Opt out with `/etc/cmp90hx/no-p2p` or `CMP90_P2P=0`.
Installed on this host 2026-11-23: the standalone run passed the
same evening (41 s end to end, SM test PASS), and on the next
reboot the chained form ran unattended — ritual rc=0, the tail
step fired inside the same unit, and the SM test passed in the
boot journal.

### 10. VBIOS-branched ritual: the PLM gate, and the persistenced deadlock

The §8 result ran the full 34-cycle walk on both cards (~19 minutes).
Since the mixed pair's VBIOSes differ, wrapper v2 added a per-card
branch, decided from the VBIOS string `nvidia-smi` reports at decision
time: **.01 → a shortened walk; .07, .05, anything else, or
undecidable → the full walk** (the safe side; .07 joined the short
side later the same day — see the end of this section). The first branched cold
boot (2026-11-24) failed the short path, and the failure is worth
recording because the obvious reading of the logs was wrong.

**The gate.** The natural guess — "the late-config landed on the
wrong card" — was an artifact: consume's late excerpt greps
`dmesg | tail -3` with no BDF filter, so it shows whichever GPU wrote
last. The actual mechanism is in 0016's booter tail block: the
late-config / retrain fires for a GPU only when that GPU's
`0x00823800` (ECC_PLM) reads `0xffffffff`. The closed state is visible
in the log as `CMP90 Gen2: skip, ECC_PLM=0xffffff8f` — entry 33's
before-value. The ".01 needs only two mask writes" recipe writes
entries 0/1 and never touches entry 33, so on a cold card the gate
stays shut, the late-config is skipped, and the link stays Gen1.
**Warm runs mask this completely**: an already-open card passes a
two-cycle walk trivially, which is how the defect survived an evening
of warm verification. Two more findings from the same logs: the
link-speed registers (PL_RATE / LINK_CONFIG_0) are written by the
cycle walk itself — late-config's only effective write is the VSEC
clear, plus firing the retrain.

**The fix (v3).** The short walk is now the explicit cycle set
`0 1 33` — the recipe's two writes plus the gate entry. Consume
gained `CMP90_CYCLE_SET` (an explicit index list, range-checked,
rc=2 on garbage) and `CMP90_REQUIRE_GATE=1`: after the walk it reads
`0x00823800` back, and if it is not `0xffffffff` it exits rc=4
without attempting late-config or hammer; the wrapper then falls
back to the full walk immediately instead of discovering the failure
at verify time. After a successful short run the wrapper still
verifies (link 5.0 GT/s x16 and FP32 matmul ≥ 10 TFLOPS) and falls
back on failure, so a wrong branch pick costs only time. The .07
full path is unchanged.

**The deadlock.** The same boot exposed a systemd deadlock.
p2p-enable's tail ran a *synchronous* `systemctl start
nvidia-persistenced` from inside the ritual unit, while
persistenced's own start job was queued behind the ritual unit's
activation (its drop-in sets `After=cmp90hx-gen2-consume.service`).
`systemctl list-jobs` showed the pair — persistenced start
*waiting*, ritual start *running* — and the boot transaction stalled
about six minutes, with `multi-user.target` held behind it, until
the unit was stopped by hand. The GPU-side work was already complete
and unaffected. Fix: both call sites in p2p-enable now use
`systemctl --no-block start`; the boot transaction starts
persistenced after the ritual unit finishes, as its `After=`
intends, and its `ExecStartPost` applies the 210 W caps.

**Verification.** Warm re-run the same day: the short set opened the
gate (`[gate] 0x00823800=0xffffffff`), `[late] target-retrain for
0000:65:00.0` fired, RETRAIN_PASS, VERIFY link 5.0 GT/s x16 + FP32
15.53 TFLOPS; p2p-enable finished in ~40 s with persistenced active
and no jobs queued. Cold boot later that day: DECIDE → gate →
VERIFY PASS for the .01 card with **no fallback**, both cards at
5.0 GT/s x16, `systemctl list-jobs` empty,
`is-system-running` = running, total ritual 12 min 11 s. An
independent read-only re-check confirmed 5/5 items, including the
installed scripts' md5s against the fix report. One behavioural
note: cold, both cards' late lines read `RETRAIN_FAIL status=1101`
followed immediately by `RETRAIN_PASS status=1102 attempt=1` — that
sequence is the normal every-boot pattern; judge by the measured
link state, not the first line. Full reports in `reports/`:
`ritual-branch-report-20261124.md` (the v2 branch),
`ritual-branch-fix-report-20261124.md` (mechanism, fix, warm
verification), `cold-boot-verify-20261124.md` (the cold-boot proof
and its independent re-check).

**The .07 short path — one-shot trial and adoption (2026-11-24).**
The v3 short set is not .01-specific: it is the recipe's two writes
plus the gate entry, and the open question was only whether the .07
card's gate opens on it cold. That was tried exactly once, under a
one-shot flag: with `/etc/cmp90hx/try-short-07` present, `decide()`
returned short for .07, and the flag was consumed at decision time
(dry runs did not consume it), so the trial could not silently
repeat. The v3 safety nets applied unchanged — gate closed → rc=4 →
immediate full walk; VERIFY failure → full-walk fallback.

The trial ran on the cold boot of 2026-11-24 23:56, in a
single-card configuration (the .01 card was out of the host for
cooler servicing; no display GPU fitted). Result: VERIFY passed at
FP32 15.75 TFLOPS (TF32 35.37 / BF16 54.70 / FP16 67.89),
`OK bdf=0000:17:00.0 short path verified`, no gate failure, no
fallback, ritual rc=0. The flag gate was removed the same night:
`decide()` now returns short for .07 unconditionally, mirroring
.01, and a dry run confirms the branch fires with no flag present.
Full record: `reports/short07-trial-20261124.md`.

One status caveat, stated plainly: the .07 short path is proven on
a cold boot of the .07 card alone. The first dual-card cold boot
with *both* cards on short paths is still to come — it rides the
.01 card's reseat after its cooler service. If that configuration
shows problems, this adoption is rolled back: the host keeps the
trial build as `cmp90hx-gen2-consume-all.sh.trial-bak`, and the
pre-adoption state is this repository's previous commit. The
per-card VERIFY and full-walk fallback stay in place either way,
so a failed short walk costs boot time, not the boot.

### 11. Idle power: forcing a low P-state

A CMP card at idle is not idle. With the driver loaded and nothing
running, each card sits in P0 with the GDDR6X at full clock —
74–89 W per card on this host (≈164 W for the pair), indefinitely.
The usual levers do not reach it: `-lgc` has no effect, and
`-lmc 405` is accepted but not honoured (the memory clock stays at
9501 MHz). Unloading the driver works but is paid for with a full
ritual re-run at the next boot, so the host's standing policy was
to shut down when unused.

**sasha0552/nvidia-pstated** attacks the state itself: it watches
utilisation and temperature (100 ms interval) and forces a low
performance state (default P8) while the card is idle, restoring
the high state (default 16) under load, via NVAPI
(`libnvidia-api.so.1` + `libnvidia-ml.so.1`, both shipped with
610.43.03). It writes nothing persistent; stopping it returns the
card to its stock behaviour.

Trial on this host (2026-11-25, the .07 card alone — the .01 card
was out for cooler servicing), v1.0.9 release binary:

- Baseline: P0, 74.43 W, memory 9501 MHz, 37 °C.
- Daemon running: P8, memory 405 MHz. One foreground sample read
  7.67 W; under the systemd service (below) the card instead holds
  a stable ≈18.9 W across repeated readings, with no process
  holding the card and the fan stopped. The 7.67 W sample did not
  reproduce; the gap is unexplained, and the service figure is the
  one to plan around.
- Wake verified in the daemon's own log (state 8 → 16 → 8 across a
  benchmark run), and the unlock is intact on the far side:
  matmul at the 210 W cap reads FP32 14.30 / TF32 34.08 /
  BF16 50.19 / FP16 64.15 TFLOPS, link still 5.0 GT/s x16.

Installed as a service (`nvidia-pstated.service`, in this repo):
runs as root, no `-i` (all GPUs — the second card joins
automatically when it is reseated), ordered `After` the ritual
and `nvidia-persistenced`, because the ritual reloads the module
repeatedly and the daemon must not be holding the card during it.

Status: proven on one card. The dual-card run and behaviour under
a loaded inference server are still to be checked after the .01
card's reseat (2026-11-26). If the pair behaves like the single
card, host idle falls from ≈164 W to the ≈38 W class. Rollback is
`systemctl disable --now nvidia-pstated`; the daemon also restores
the high state on exit. Full record:
`reports/pstated-trial-20261125.md`.

## Local LLM benchmarks on the unlocked pair

The unlocked pair's day job is local LLM inference. Measured on the
dual-card host (2x CMP 90HX 10 GB, each at PCIe Gen2 x16):

![Local LLM benchmarks on 2x CMP 90HX](llm2-benchmark-summary-public.png)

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
- **iatethelogs** — [cmp90hx_pwner](https://github.com/iatethelogs/cmp90hx_pwner):
  the BAR1 peer-to-peer patch (0200), the enable procedure and the SM
  verification test behind §9, applied verbatim.
- **sasha0552** — [nvidia-pstated](https://github.com/sasha0552/nvidia-pstated):
  the P-state daemon behind §11's idle-power result.

Any errors in this document are the author's, not theirs.
