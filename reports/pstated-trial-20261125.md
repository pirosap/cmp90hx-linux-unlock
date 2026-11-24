# pstated idle-power trial (2026-11-25)

## Problem

llm2's 90HX cards idle in P0 with GDDR6X at full clock: measured
2026-11-24 at 75 W (GPU0) and 89 W (GPU1), ≈164 W for the pair.
`-lgc` is ineffective; `-lmc 405` is accepted but the memory clock
does not move (9501 MHz). The only known lever was unloading the
driver, which costs a ritual re-run; the host's policy was
shutdown-when-unused.

## Tool

sasha0552/nvidia-pstated v1.0.9 (release binary), installed to
/usr/local/bin/nvidia-pstated. Forces performance states via
NVAPI: low state 8 when idle (utilisation 0% sustained for
30 × 100 ms), high state 16 under load; temperature threshold
80 °C. Requirements libnvidia-api.so.1 and libnvidia-ml.so.1 —
both present on this host (610.43.03). No fan script (the host's
fans are BIOS/card controlled).

Prior reports (CMP Wiki, Windows mod-driver environment):
~80 W → ~7 W (@emogop), 12.7 W (@serplay228). Unproven on this
Linux unlock stack until this trial.

## Configuration

Single card: the .07 card (0000:17:00.0) alone. The .01 card was
out of the host for cooler servicing; no display GPU fitted.

## Baseline (no daemon)

```
index, pstate, power.draw [W], temperature.gpu, clocks.current.sm [MHz], clocks.current.memory [MHz]
0, P0, 74.43 W, 37, 210 MHz, 9501 MHz
```

## Foreground run (`nvidia-pstated -i 0`)

Daemon log:

```
GPU 0 entered performance state 8
GPU 0 entered performance state 16
GPU 0 entered performance state 8
```

Idle reading while in state 8:

```
0, P8, 7.67 W, 33, 420 MHz, 405 MHz
```

Wake check — matmul at the 210 W cap, daemon running:

```
FP32 (TF32 off): 14.30 TFLOPS
TF32: 34.08 TFLOPS
BF16: 50.19 TFLOPS
FP16: 64.15 TFLOPS
```

Link after the cycle: 5.0 GT/s, x16 (sysfs). The state 16 entry is
the wake for this run; the second state 8 entry is the return.

## systemd service

Installed as /etc/systemd/system/nvidia-pstated.service (copy in
this repository): root, no `-i` (all GPUs), `After` the ritual and
nvidia-persistenced, Restart=on-failure. Enabled and started
2026-11-25 00:09 JST.

Readings under the service:

```
0, P8, 18.92 W, 32, 210 MHz, 405 MHz
0, P8, 18.91 W, 31, 420 MHz, 405 MHz
```

Full nvidia-smi at the same state: fan 0%, 31 °C, P8, 18 W / 210 W,
0 MiB used, GPU-Util 0%, no running processes.

## The 7.67 W vs 18.9 W discrepancy

The foreground run's single idle sample (7.67 W) did not reproduce
under the service, which holds a stable ≈18.9 W across three
readings. Nothing holds the card (no processes, fan stopped, 0%
util), and clocks/P-state read identically in both cases. The gap
is unexplained; planning uses ≈19 W per card. A wall-meter reading
would arbitrate but was not taken.

## Verdict and remaining work

PASS against the criteria set beforehand (≤20 W per card at idle,
no performance or link degradation): ~55 W saved on this card.

Remaining: (1) dual-card behaviour after the .01 card's reseat
(2026-11-26) — the unit has no `-i`, so the second card is covered
automatically; (2) wake behaviour under a loaded inference server
(Strata). Rollback: `systemctl disable --now nvidia-pstated`, or
stop the daemon — it restores the high state on exit and writes
nothing persistent.
