# llm2 コールドブート本証明 独立検証レポート（2026-11-24）

- 検証者: 独立エージェント（読み取り専用依頼に基づく。再起動・サービス start/stop・ファイル編集なし。実行した追加処理は指定項目 5 の `bash ~/proof.sh` のみ＝GPU 演算のみで状態変化なし）
- 検証時刻: 2026-11-24 12:20–12:24 JST
- 対象ブート: `system boot 2026-11-24 11:48`（`who -b` / `uptime -s` = 11:48:50）。儀式 v3 の初コールドブート。
- 検証手段: `journalctl -b -u cmp90hx-gen2-consume.service`、sysfs、nvidia-smi、systemctl、md5sum、`journalctl -b -k`、`bash ~/proof.sh`。全生ログは llm2 の `/tmp/v_cold.out` に保存（検証用一時スクリプト `/tmp/v_cold.sh`）。

## 結論

**指定 5 項目すべて一致（PASS）。** システム側の相違はなし。ただし 1 点だけ依頼文の値とjournal の時刻定義にズレ（下記 1-注）、および項目 5 の #2 実測が目安より 0.4 TFLOPS 低かった（想定内のばらつき、数値をそのまま記載）。これらは「直す対象」ではなく記録のみ。

## 項目 1: journal 時系列 — PASS

- `Nov 24 11:48:58 ... systemd[1]: Starting cmp90hx-gen2-consume.service ...` ← unit の起動要求は 11:48:58。**依頼文の「unit start 11:49:30」は最初の DECIDE の時刻**（`Nov 24 11:49:30 ... DECIDE bdf=0000:17:00.0 path=full vbios=94.02.74.00.07 via=nvidia-smi (VBIOS 94.02.74.00.07 -> full walk)`）。ExecStartPre（modprobe→sleep 10→`nvidia-smi -L` 11:49:26→uvm unload）を経た正常なずれで、相違は時刻の呼び方のみ。
- `Nov 24 11:58:38 ... DECIDE bdf=0000:65:00.0 path=short vbios=94.02.74.00.01 via=nvidia-smi (VBIOS .01 -> short walk (cycle-set '0 1 33': 2 recipe writes + PLM gate entry 33))` — 期待どおり。
- 65:00.0 ゲート: `Nov 24 11:59:29 ... [gate] 0x00823800=0xffffffff after walk; ...`（consume プロセス pid 3959＝65 宛）— 期待どおり。
- 65:00.0 検証: `Nov 24 11:59:48 ... VERIFY bdf=0000:65:00.0 link='5.0 GT/s PCIe' width='16'`、`Nov 24 12:00:21 ... VERIFY bdf=0000:65:00.0 FP32=15.48 TFLOPS`、`VERIFY ... PASS`、`OK bdf=0000:65:00.0 short path verified` — **FP32 15.48 TFLOPS は依頼文と一致**。
- **FALLBACK 行なし**（`grep FALLBACK` → 0 件を明示確認）。SHORT-GATE-FAIL もなし。
- `Nov 24 12:00:21 ... === gen2-consume-all done 2026-11-24T12:00:21+09:00 rc=0 ===` — 一致。
- p2p: 12:00:21 開始 → `BAR1_SM_PEER_ALL_PASS: 2 directed pairs`（12:00:53）→ `=== cmp90hx-p2p-enable done 2026-11-24T12:01:09+09:00 ===`、`Nov 24 12:01:09 systemd[1]: Finished cmp90hx-gen2-consume.service` — 依頼文（12:01:09）と一致。仪式総所要 11:48:58→12:01:09 = **12分11秒**（11/23 夜のコールド全周2枚は約19〜24分＝2 回のブート実測。短縮効果を確認）。

## 項目 2: 両カード [late] の RETRAIN_FAIL status=1101 — 確認・回復済みとして記録

- 17:00.0: `[  574.512070] NVRM: GPU 0000:17:00.0: CMP90 Gen2: 50HX RETRAIN_FAIL status=1101 (170HX hammer still applies RL)` → 同秒 `[  574.672061] ... RETRAIN_PASS status=1102 attempt=1`（journal 11:58:26）
- 65:00.0: `[  649.136133] NVRM: GPU 0000:65:00.0: ... RETRAIN_FAIL status=1101 ...` → `[  649.296130] ... RETRAIN_PASS status=1102 attempt=1`（journal 11:59:40、`[late] target-retrain for 0000:65:00.0:` 行で 65 宛を明示）
- 最終リンク状態が正常（項目 3）なので、指示どおり **「hammer の retrain で回復済み」** として記録。FAIL→PASS(attempt=1) は毎起動で観測される正常パターン。
- 参考（ cosmetic な残骸、異常でない）: 65 の late 表示ブロックの先頭行 `[late] [  645.576131] NVRM: GPU 0000:17:00.0: ... RETRAIN_PASS` は 17:00.0 を名乗るが、これは idx=34 ロード時に両 GPU の late が発火し `tail -3` が最後に書かれた行を拾う日志層の表示 artifact。BDF 限定 grep の `target-retrain for 0000:65:00.0` が正対象を示す。

## 項目 3: 現在の実測状態 — PASS

- sysfs: `0000:17:00.0 speed=5.0 GT/s PCIe width=16` / `0000:65:00.0 speed=5.0 GT/s PCIe width=16`（`current_link_speed` / `current_link_width` 実測。`max_link_speed=2.5 GT/s` はカード LnkCap の既知の表示）
- nvidia-smi: GPU0 17:00.0 = **94.02.74.00.07** / GPU1 65:00.0 = **94.02.74.00.01**、**power.limit 210.00 W ×2**、**Persistence Mode: Enabled ×2**
- `nvidia-smi topo -p2p r` / `w`: とも GPU0↔GPU1 = **OK**
- `nvidia-persistenced`: **active / enabled**（ブートトランザクション側が After=cmp90hx-gen2-consume の後段で自動起動＝デッドロック修正の実挙動）
- `systemctl is-system-running` = **running**、`systemctl list-jobs` = **No jobs running**、`systemctl --failed` = 空
- `cmp90hx-gen2-consume.service` = **active（RemainAfterExit による active (exited）、failed でない）** ✓

## 項目 4: 設置スクリプト md5 == レポート §3.4 — PASS

| ファイル | 実測 md5 | §3.4 記録 |
| --- | --- | --- |
| cmp90hx-gen2-consume.sh | b1a87fe60fdd237964c00ed411913a97 | 一致 |
| cmp90hx-gen2-consume-all.sh | 83bfa646905d43206f09bad3e79089fe | 一致 |
| cmp90hx-p2p-enable.sh | a10675bcf0e712b629bfa9cf35254833 | 一致 |

（§3.4 = `/home/pirosap/ritual-branch-fix-report-20261124.md` の 2026-11-24 11:16 インストール記録）

## 項目 5: `bash ~/proof.sh` 全節出力 — PASS（実測値記載）

全節（VBIOS/PCIe/Power、matmul、topo -p2p r/w、SM peer test）が出力された。

- #1 17:00.0: FP32 **14.21 TFLOPS**（TF32 33.80 / BF16 49.62 / FP16 64.12）— 目安 約14.2 と一致
- #2 65:00.0: FP32 **13.60 TFLOPS**（TF32 32.80 / BF16 47.18 / FP16 61.76）— 目安「約14.0」に対し −0.4。本日内の変動幅（13.39〜15.53）の下限側で、unlock 状態（閾値 10 TFLOPS）を大きく上回るため一致扱い。参考: 儀式 VERIFY の同時刻値は 15.48（別プロセス実行・クロック状態差）
- P2P: topo -p2p r/w とも OK、`BAR1_SM_PEER_PASS` 2 方向、`BAR1_SM_PEER_ALL_PASS: 2 directed pairs`

### 付記（外部変更の発見・未修正のまま記録）

proof.sh の mtime = **2026-11-24 11:39:50**、md5 = `2ef1453288f909438c549cdf05378fc8`。line 32 が `/home/pirosap/bench/bin/python /home/pirosap/bench/matmul.py` に更新されていた（私が 11:31 に実行した際は旧 `/root/bench/bin/python` 参照で "No such file"（`/root/bench` は root 側にも存在せず）。11:31〜12:20 の間にコンソール側の誰かが修正したもので、本検証では一切触れていない）。

## その他の観測（異常ではない）

- カーネル側 `skip, ECC_PLM=0xffffff8f`（65:00.0）の最終出現は 11:59:11＝cycle 33 ロード時。その後の idx=34 ロード（11:59:26 頃）ではゲート開放済みで late-config＋retrain が 65 宛に発火（11:59:40 の PASS 行）— ゲート機構の説明どおりの遷移。
- 12:01:05〜12:01:17 の 50HX FAIL→PASS ×4 は p2p-enable のモジュール再ロードに随伴する正常 retrain。リンクは 5.0 GT/s x16 維持。
- 本 boot の GEN2CHAIN カーネル行数 372（儀式・p2p 全ロード分の正常量）。

## 次回以降

- 短経路（set "0 1 33"）は**コールドブートでフォールバック無しに成功**（本 boot で実証完了）。デッドロック修正もコールドで実証（12:01:09 Finished、persistenced 自動起動、running）。
- 全周パス（.07・未知・判定不能）と VERIFY→フォールバック安全網は前回どおり維持されていることを journal と md5 で確認済み。
