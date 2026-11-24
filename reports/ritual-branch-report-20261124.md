# VBIOS 分岐起動儀式レポート — llm2 / 2026-11-24 深夜

作成: 2026-11-24 04:05 JST（sc117-iq3 harness より）

## 1. 変更点（diff 要約）

### /usr/local/sbin/cmp90hx-gen2-consume-all.sh（v1 → v2）
- 分岐規則: VBIOS 末尾 `.01` → 短経路（consume 2サイクルのみ）/ `.07`・`.05`・その他・判定不能 → 全周34サイクル（従来動作を維持、安全側）。
- 判定順: `nvidia-smi --query-gpu=pci.bus_id,vbios_version`（unit の ExecStartPre がドライバをロードするため判定時点ではバインド済み。rom はドライババインド時に存在しないため Phase 0 実測で不可を確認）→ `sysfs rom`（ドライバ未バインド時だけ有効）→ 本実機の BDF 地図（2026-11-24 実測: 17:00.0=.07 / 65:00.0=.01）→ 判定不能=全周。
- 短経路カードは儀式後に自動検証: sysfs `current_link_speed`（5.0/8.0 GT/s）+ `current_link_width`(16) → root で `~/bench/matmul.py` FP32 ≥ 10 TFLOPS。不合格なら**自動的に全周を再実行**して再検証（スロット入れ替え等では「遅くなるだけ」）。
- 追加環境変数: `CMP90_DRY_RUN=1`（判定のみ表示）、`CMP90_BDF_FILTER="bdf..."`（部分実行）、`CMP90_SKIP_P2P=1`（手動実行時 p2p スキップ）。
- p2p-enable 呼び出し条件（rc=0 のときのみ）は従来どおり。**unit override の変更は不要**（ExecStart のパスは不変）。

### /usr/local/sbin/cmp90hx-gen2-consume.sh（+2行のみ）
- `MAXCYCLES="${CMP90_MAX_CYCLES:-$TABLE_SIZE}"`（既定=34で従来動作不変）と 1..TABLE_SIZE の range check を追加。ループ `seq 0 $((TABLE_SIZE-1))` → `seq 0 $((MAXCYCLES-1))`。ログヘッダに `maxcycles=` を追記。
- 短経路 = テーブル先頭2項目の_walk（各サイクル=マスク書込1回+モジュールロード1回）+ late-config(idx=34)。「2書き込み・最大2リロード」の実物対応。

### バックアップ（root 保存、復元は Phase 3 末尾の1行）
- `/usr/local/sbin/cmp90hx-gen2-consume-all.sh.bak-20261124`
- `/usr/local/sbin/cmp90hx-gen2-consume.sh.bak-20261124`

### 触っていないもの
hammer.sh / p2p-enable.sh / systemd unit（override 含む）/ カーネル / ドライバ設定。llm（量産機）も無操作。

## 2. Phase 0 実測（変更前の事実）

- 前回起動（2026-11-23 22:11 boot）の実ログ: **両カードとも全周34サイクル+late**。
  - #1 17:00.0: 22:11:00 → 22:19:54（約8分54秒）、PARTIAL 混じり polls=1000 多め、終盤 50HX RETRAIN_FAIL → RETRAIN_PASS attempt=1、5.0 GT/s x16。
  - #2 65:00.0: 22:20:00 → 22:29:12（約9分12秒）、全サイクル polls=0 クリーン、同様に RETRAIN_PASS attempt=1。
- BDF↔VBIOS 実測（nvidia-smi）: **17:00.0 = 94.02.74.00.07 / 65:00.0 = 94.02.74.00.01**（subsystem は両方 10de:1555 で区別不能）。
- `/sys/bus/pci/devices/<bdf>/rom` は nvidia ドライババインド中は属性ごと不在（読取不可）。よって判定第一候補は nvidia-smi、rom はフォールバック。
- consume.sh に早期終了ノブは元々無し（class 判定は記録専用）→ `CMP90_MAX_CYCLES` を追加して実装。
- 変更前ベースライン（65:00.0）: FP32 13.39 / TF32 32.19 / BF16 46.11 / FP16 60.61 TFLOPS。

## 3. Phase 2 実地検証（カード#2 のみ、04:02–04:04）

手順: nvidia-persistenced stop → `sudo env CMP90_BDF_FILTER=0000:65:00.0 CMP90_SKIP_P2P=1 cmp90hx-gen2-consume-all.sh` → 検証 → persistenced start。

- 判定: `DECIDE bdf=0000:65:00.0 path=short vbios=94.02.74.00.01 via=nvidia-smi`（17:00.0 は SKIP、#1 は非接触）。
- consume(maxcycles=2): cycle 0・1 とも `class=OK`（addr 0x00088fe8 / 0x00088fec、polls=0）→ late idx=34 → RETRAIN_FAIL → RETRAIN_PASS attempt=1。**consume 46秒**（全周だと約9分）。
- hammer: `pre-hammer LnkSta gen=2` → `GEN2 TRAINED iter=1`。
- VERIFY: link `5.0 GT/s` width `16` OK → matmul（CUDA index 1, 210W 張-up 状態）:
  - **FP32 (TF32 off) 15.04 TFLOPS**（ベースライン 13.39、閾値 10 → PASS）
  - TF32 34.42 / BF16 51.88 / FP16 65.85 TFLOPS
- 儀式後状態: 両カード LnkSta 5GT/s x16。nvidia-smi: #1 VBIOS .07 fan 40% 86W 1710MHz / #2 VBIOS .01 fan 36% 101W 1710MHz。persistenced 復旧 active（pid 62086）。`nvidia-smi -L` 両枚確認。wrapper rc=0（所要 94秒、検証含む）。
- **注意（検定の限界）**: 本検証は既にアンロック済みのカードの再実行であり、コールド起動での「.01 = 2回で十分」の十分性は証明していない。明朝の起動が本試験（ユーザー計画どおり）。

## 4. 戻し方（1行）

```
sudo cp -a /usr/local/sbin/cmp90hx-gen2-consume-all.sh.bak-20261124 /usr/local/sbin/cmp90hx-gen2-consume-all.sh && sudo cp -a /usr/local/sbin/cmp90hx-gen2-consume.sh.bak-20261124 /usr/local/sbin/cmp90hx-gen2-consume.sh
```

（復元後は `bash -n` 両ファイル → `sudo env CMP90_DRY_RUN=1 /usr/local/sbin/cmp90hx-gen2-consume-all.sh` で従来どおり全周判定になることを確認）

## 5. 明朝の確認項目

1. `sudo journalctl -b -u cmp90hx-gen2-consume.service` に `DECIDE bdf=0000:17:00.0 path=full` と `DECIDE bdf=0000:65:00.0 path=short` が出ているか（via は nvidia-smi 预期）。
2. 時間: #1 全周 約9分 + #2 短経路 約1分（+検証 matmul 約30–60秒）。`TimeoutStartSec=1800` に余裕あり。
3. `/var/log/cmp90hx-gen2-consume-0000_65_00_0.log` に `maxcycles=2` で cycle 0・1 class=OK + late、`[VERIFY] ... PASS`。
4. `lspci -vv -s 65:00.0 | grep LnkSta` と `17:00.0` が 5GT/s x16。`nvidia-smi` で VBIOS 対応（.07/.01）とファン%正常。`~/bench` の matmul 相当で FP32 が 13.9 級（≥10）。
5. 短経路検証がコールドで落ちた場合は wrapper が自動で全周再実行している（journal に `VERIFY ... FAIL` → `--- full re-run`）。その場合は再実行後 PASS なら動作セーフティネット有効、朝の再調整は不要。
6. P2P: `journalctl -b | grep cmp90hx-p2p` で p2p-enable が rc=0 経路で走ったか。

DRY_RUN 出力（設置確認済み・root 実行 04:01）:
```
DECIDE bdf=0000:17:00.0 path=full  vbios=94.02.74.00.07 via=nvidia-smi
DECIDE bdf=0000:65:00.0 path=short vbios=94.02.74.00.01 via=nvidia-smi
```
