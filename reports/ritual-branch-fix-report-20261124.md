# 儀式分岐コールドブート不具合 修正レポート（2026-11-24 昼）

対象: llm2 / cmp90hx-gen2-consume 儀式一式
作業者: DeepSeek Harness エージェント（Harada 指示 m00140・追補 m00174 に従う）

## 0. サマリ

- 今朝のコールドブートで **カード#2 (65:00.0 / VBIOS .01) の短縮経路（テーブル先頭2サイクル）が失敗**した。原因は分岐ロジックでも BDF 対応のずれでもなく、**2サイクルでは late-config のゲート（0x00823800 ECC_PLM）が開かない**こと。自動フォールバック（全34サイクル再走）が機能し、結果として両カード 5.0 GT/s x16・有効状態。
- 機構をカーネルログと 0016 パッチで特定。**短縮経路をサイクルセット "0 1 33"（レシピの2書き込み＋ゲート条目33）に変更**。consume 側には事後ゲート判定（閉なら rc=4 で late/hammer を省き即フォールバック）。
- 併発した **systemd デッドロック**（本サービスが今朝 ~26分間 activating から抜けた）の機序も確定し、p2p-enable の同期 `systemctl start nvidia-persistenced` を `--no-block` 化して除去。unit ファイルは無変更。
- 本日の温かい検証（#2 の短縮経路再走 + p2P再有効化）は合格。**コールドブートでの短縮経路完走の最終証明は明朝の再起動**（下記チェックリスト）。

## 1. Phase A: 今朝のブートの最終状態

### 1.1 ラップ journals の時系列（unit start 10:31:53）

| 時刻 | 事象 |
|---|---|
| 10:32:25 | DECIDE #1 (17:00.0, .07) path=full |
| 10:32:25 | kernel: `NVRM: GPU 0000:65:00.0: CMP90 Gen2: skip, ECC_PLM=0xffffff8f`（#2 の PLM ゲート閉、機構の手がかり） |
| 10:41:14 | #1 全34サイクル完了、RETRAIN_PASS attempt=1、5.0 GT/s x16 |
| 10:41:34 | DECIDE #2 (65:00.0, .01) path=short（v2: 2サイクル）→ cycle 0/1 class=OK だが link は 2.5 GT/s のまま |
| 10:42:07 | [late] 表示行は GPU0 (17:00.0) のみ（65 の late は ECC_PLM スキップで発火せず） |
| 10:42:27 | hammer(65) 80回 FAIL → VERIFY link FAIL → **自動フォールバック全周開始** |
| 10:51:36 | フォールバック late: GPU1 late-config + 65 RETRAIN_PASS attempt=1 |
| 10:52:17 | VERIFY PASS（5.0 GT/s x16, FP32 15.52 TFLOPS）→ wrapper rc=0 |
| 10:52:49 | p2p-enable 完了（IOMMU identity / ACS クリア / topo+SM OK）→ **ここで systemctl start nvidia-persistenced が停止（デッドロック）** |
| 10:58:09 | 手動 `systemctl stop cmp90hx-gen2-consume.service`（Harada）→ persistenced のキュー済みジョブが即起動、ExecStartPost で -pl 210 再適用、graphical 10:58:17 |

- 仪式本体（~20.5分）は 10:52:49 までに正常完了済み。**userspace ブート 26分26秒 のうち ~6分はデッドロック待ち**（サービス自体は TimeoutStartSec=1800 の範囲内で停止せず）。
- 10:58 の手動復旧（サービス stop → persistenced 起動 → 210W 確認）で通常状態に到達済み。Phase A の追加修復は不要だった。

### 1.2 本日昼の最終状態（Phase D 実施前）

- LnkSta: 17:00.0 = 5.0 GT/s width16 / 65:00.0 = 5.0 GT/s width16（sysfs 実測）
- nvidia-smi: GPU0 17:00.0 VBIOS 94.02.74.00.07 / GPU1 65:00.0 VBIOS 94.02.74.00.01、power.limit 210W×2
- persistenced active（enabled）
- proof.sh / topo -p2p r/w / SM のフル出力は §5（Phase D）に統合して記録

## 2. Phase B: 機構の確定

### 2.1 短縮2サイクルが失敗した理由（late-config ゲート）

- 0016 パッチ `...-stockflow-rejoin16-pcie-jtag-plm.patch` の booter 末尾ブロック:
  `if (plm == 0xffffffff && feat == 0xffffffff) { VSEC=1x → 0; Booter=stock; gpuSendHotResetSilent; }`
  実機ログではこのゲートが `NVRM: GPU <bdf>: CMP90 Gen2: skip, ECC_PLM=<値>` として見える。
- `skip, ECC_PLM=0xffffff8f` の値はテーブル条目33（addr 0x00823800）の初回 `before=0xffffff8f` と一致 → **late-config/retrain の発火条件は当該 GPU の 0x00823800 = 0xffffffff**。
- 速度レジ自体はサイクル行進側で設定される: 観測した全 late-config 行で `PL_RATE 0x00240000->0x00240000` / `LINK_CONFIG_0 0x80085800->0x80085800` は no-op（行進完了時点で既に Gen2 値）。late の実書き込みは `VSEC 0x00001001->0x00000001` のみ＋retrain 発火。
- したがって「速度決定の書き込みはサイクル序列側か late か」の答え: **サイクル序列側。late は VSEC クリア＋retrain の発火係で、0x00823800 ゲートに紐づく**。レシピの「.01 は2書き込みで足りる」は PLM ゲート条目を含まないためコールドでは不十分だった（昨夜の温かい検証はカードが既に全開放済みだったため gate=開で通過し、この欠陥を覆い隠した）。
- 今朝 #2 の cycle 0/1 の fire 行（GPU1 タグ）は正しく 65:00.0 に向いており、BDF 指定・分岐判定自体にずれはなかった。

### 2.2 wrapper の [late] 表示が 17:00.0 を示した件

- consume.sh の late 抜粋は `dmesg | grep 'late-config|50HX RETRAIN' | tail -3`（GPU 無指定）で、**発火しなかった GPU のログは構造的に取れない**（skip され行が残らないため「別の GPU に見える」だけ）。表示の改善は v3 で target 行を明示抽出する形で行った（機構欠陥ではなく表示上の問題）。

### 2.3 `modprobe: FATAL: Module nvidia is in use.`

- consume のunload は 2秒リトライ付き（unload_nvidia）。今朝の各発生は**最初の1回だけ失敗しリトライで成功**（直後に該当 GPU の REJOIN/fire 行があり、モジュールは再Load されている）。保持者は persistenced / uvm / modeset 側のレース（10:41:34 ちょうどに別経路の再Load=REJOIN15 があり、直後の unload と衝突）。儀式の挙動・結果への実害は確認範囲でなし。v3 wrapper は persistenced 稼働時に WARN を1行出す。

### 2.4 systemd デッドロック（追補 m00174）

- `nvidia-persistenced.service.d/override.conf` に `[Unit] After=cmp90hx-gen2-consume.service`。本サービスは oneshot RemainAfterExit=yes。
- ブートトランザクションで persistenced の start ジョブは「本サービスの activation 完了待ち」。しかし本サービス ExecStart 内（p2p-enable 末尾 L103 と fallback L35）の**同期** `systemctl start nvidia-persistenced` はそのジョブの完了を待つ → 循環。
- 実測: p2p-enable の検証（SM PASS 10:52:49）以降サービスが進まず、10:58:09 の手動 stop で循環が切れ、キュー済み persistenced ジョブが即実行された（pid 7669、ExecStartPost で -pl 210）。10:53:44 / 10:55:25 の追加 Load 行は display manager 側の起動試行と推定（graphical.target の Reached は stop 直後 10:58:17）。
- `systemctl list-jobs` は今朝の滞留時は「本サービス activation の start job」が残り、解消後は empty（本日昼確認）。

## 3. Phase C: 変更内容（スクリプトのみ、unit/kernel/driver 無変更）

### 3.1 /usr/local/sbin/cmp90hx-gen2-consume.sh（v3）

- `CMP90_CYCLE_SET="0 1 33"` 等の明示リストで歩行順序を置換（未指定時は従来どおり 0..33 の全周）。条目は 0..33 の範囲検証、外は rc=2 で即時拒否（ハードに触らない）。
- 歩行後に `gate="$(bar0_rd 0x00823800)"` をログ。`CMP90_REQUIRE_GATE=1` かつ gate != 0xffffffff なら **late/hammer へ行かず rc=4**（呼び出し側は全周フォールバック）。
- late 抜粋に加え `target-retrain for <BDF>` 行を出力（対象 GPU の RETRAIN 行だけを抽出）。
- 全経路の既存挙動（34サイクル・PARTIAL 計上・die_hang 方針）は不変。

### 3.2 /usr/local/sbin/cmp90hx-gen2-consume-all.sh（v3）

- 短縮経路 = `SHORT_SET="0 1 33"`（レシピの2書き込み＋ゲート条目33）。consume に `CMP90_CYCLE_SET` + `CMP90_REQUIRE_GATE=1` を渡す。
- consume rc=4 → `SHORT-GATE-FAIL` 記録後、即全周フォールバック（late/hammer/verify の無駄をスキップ）。短縮完了後も従来の VERIFY（link + FP32>=10）→ 失敗時全周フォールバックは維持。
- `CMP90_DRY_RUN=1` は path 判定に加え **late-target BDF と発火条件**を出力。persistenced 稼働時に WARN。
- #1 の全周経路・hammer 呼び出し・p2p 呼び出し条件は不変。

### 3.3 /usr/local/sbin/cmp90hx-p2p-enable.sh（v2）

- L35（fallback 内）と L103（末尾）の `systemctl start nvidia-persistenced.service` → `systemctl --no-block start ...`。
- ブート時は persistenced の override（After=本サービス）により**トランザクション側が本サービス完了後に起動**するため起動漏れなし。手動実行時は待たずにエンキューされ即実行される。

### 3.4 バックアップと復元

- 現行設置物（2026-11-24 11:16 JST インストール）:
  - consume.sh md5 b1a87fe60fdd237964c00ed411913a97（v3）
  - consume-all.sh md5 83bfa646905d43206f09bad3e79089fe（v3）
  - p2p-enable.sh md5 a10675bcf0e712b629bfa9cf35254833（v2）
- バックアップ:
  - `*.bak-20261124` = 11/23 深夜の ORIGINAL（分岐前）: consume-all 1427B / consume 4731B
  - `*.bak-20261124-am` = 今朝まで稼働の v2: 3ファイル
- 全面復元（分岐前の状態に戻す）1行:
  `sudo cp -a /usr/local/sbin/cmp90hx-gen2-consume-all.sh.bak-20261124 /usr/local/sbin/cmp90hx-gen2-consume-all.sh && sudo cp -a /usr/local/sbin/cmp90hx-gen2-consume.sh.bak-20261124 /usr/local/sbin/cmp90hx-gen2-consume.sh && sudo cp -a /usr/local/sbin/cmp90hx-p2p-enable.sh.bak-20261124-am /usr/local/sbin/cmp90hx-p2p-enable.sh`
- 今朝の v2（短縮2サイクル版）に戻す: 同様に `*.bak-20261124-am` を3ファイルコピー。

## 4. インストール時検証（11:16 JST）

- 3ファイル bash -n OK、md5 転送前后一致。
- `CMP90_CYCLE_SET="0 1 99"` / `"0 1 x"` → rc=2 拒否（ログ確認、ハード無触）。
- DRY_RUN（実検出）: `DECIDE bdf=0000:17:00.0 path=full vbios=94.02.74.00.07 via=nvidia-smi` / `DECIDE bdf=0000:65:00.0 path=short vbios=94.02.74.00.01 via=nvidia-smi` ＋ 各 DRY late-target 行、rc=0。
- unit / override は無変更（systemctl cat で確認）。

## 5. Phase D: 温かい検証（#2 短縮経路 set "0 1 33"）と通常状態復旧

実行 11:17:22–11:31:26 JST（persistenced を事前に stop、fuser の保持者ゼロを確認後に wrapper v3 を root で実行）。

**注記（実行上の脱離）**: D 実行スクリプト（llm2 上の一時スクリプト /tmp/d_run.sh、設置物ではない）に `CMP90_BDF_FILTER=0000:65:00.0` と `CMP90_SKIP_P2P=1` を渡すのを省略したため、wrapper は**両カードを処理**した（#1 に約10分の全周歩行が余分に走った。全周は朝の仪式と同型の標準手順で、#1 の状態は無変化（Gen2 維持）、害なし。以下 #1/#2 とも実測のまま記録）。

### #1 17:00.0（full path、v3 で再走）

- 34サイクル class=OK（cycle 17 / 23 / 26 のみ `readback=0xffffff8f polls=1000 class=PARTIAL`＝既知の partial-bit 着地。计数のみで中断せず）
- `[gate] 0x00823800=0xffffffff` → late-config idx=34 発火＋`RETRAIN_PASS attempt=1`、hammer `GEN2 TRAINED iter=1`、link 5.0 GT/s x16

### #2 65:00.0（short path `set=0 1 33`、require_gate=1）

- consume: `set=0,1,33` → cycle 0/1/33 すべて `class=OK`（fire 行は GPU1=65:00.0 正対象）
- `[gate] 0x00823800=0xffffffff after walk`
- `[late] target-retrain for 0000:65:00.0: ... 50HX RETRAIN_PASS status=1102 attempt=1` ← **今朝欠けていた「65:00.0 宛の late/retrain」が本日初確認**（今朝のような GPU0 誤表示なし）
- hammer: `pre-hammer gen=2 → TRAINED iter=1`、`VERIFY bdf=0000:65:00.0 link='5.0 GT/s PCIe' width='16'`、FP32 (TF32 off) **15.53 TFLOPS**（TF32 34.92 / BF16 54.01 / FP16 67.02）→ `VERIFY PASS` → `OK bdf=0000:65:00.0 short path verified`、wrapper rc=0
- 朝と同じ `modprobe: FATAL: Module nvidia is in use.`（#1 late 直後の unload レース）が 1 回再現 → 2秒リトライでunload成功、以後の fire 行正常＝§2.3 の解析どおり（仪式は継続、実害なし）
- **限界**: 温かい実行のためカードは既に全開放済み（ゲートは最初から 0xffffffff）。「set "0 1 33" がコールドでゲートを開く」は機構上の妥当性＋明朝の実証待ち

### p2p / persistenced（--no-block 修正の実検証）

- wrapper 末尾の p2p-enable: 11:29:53→11:30:33（約40秒）rc=0、`BAR1_SM_PEER_ALL_PASS: 2 directed pairs`
- D3 の単独再走: 41秒 rc=0、SM PASS ×2（p2p 実行が ~6分滞留しなくなった＝`--no-block` 化の実効果）
- D4: `systemctl --no-block start` 後も persistenced は **active（enabled）**、`list-jobs` は No jobs running

### 最終状態（11:31 JST 実測・通常状態復旧）

- LnkSta: 17:00.0 / 65:00.0 とも **5.0 GT/s PCIe width=16**（Gen2）
- nvidia-smi: GPU0 .07 / GPU1 .01、**power.limit 210.00 W ×2**（p2p の ExecStart 側・persistenced の ExecStartPost 側両方で再適用）、fan 39/33 %
- `bash ~/proof.sh` 相当の項目: VBIOS / PCIe Gen2 x16 / 210W / persistence Enabled、**topo -p2p r/w = OK（2 directed pairs）、SM peer content test PASS ×2**（proof.sh 自身の matmul は `/root/bench/bin/python` 参照で未実施＝bench venv は `/home/pirosap/bench` にあるため。matmul 実測は VERIFY の 15.53 TFLOPS を採用）
- `systemctl reset-failed` 後: cmp90hx-gen2-consume = **inactive（failed 解除）**、`is-system-running` = **running**、failed units なし
- llm2 は起動継続中（poweroff しない）。llm は無操作


## 6. 明朝（次回コールドブート）の確認項目

1. `journalctl -b -u cmp90hx-gen2-consume.service` :
   - `DECIDE bdf=0000:65:00.0 path=short`（10:4x の例と同型）
   - cycle 0/1/33 の fire + `after=0xffffffff class=OK`
   - `[gate] 0x00823800=0xffffffff` → `[late] target-retrain for 0000:65:00.0` に RETRAIN_PASS
   - `VERIFY bdf=0000:65:00.0 PASS`（短縮で合格し FALLBACK 行が無いこと＝本試験の合格条件）
   - `=== gen2-consume-all done ... rc=0`（17:00.0 全周 約9分＋65 短縮 約1分＋p2p で、仪式 ~12分で完了する計算）
2. `systemctl list-jobs` → No jobs running / サービスは `active (exited)`、~1分以内に activating から抜ける
3. `systemctl is-system-running` → running（degraded でないこと）
4. `cat /sys/bus/pci/devices/0000:65:00.0/current_link_speed` → `5.0 GT/s`（width 16）
5. `nvidia-smi --query-gpu=pci.bus_id,vbios_version,power.limit --format=csv` → .07/.01・210W×2、`nvidia-smi topo -p2p r` と `w` → OK、persistenced active
6. 万一 65 で `FALLBACK ... full walk verified OK` が出た場合: 結果は正常（安全網）だが短縮不十分の証拠なので logs を保全して報告

## 7. 既知の制限

- 短縮経路 "0 1 33" のコールド完走は機構上（ゲート条目を含む）妥当だが、**実証は明朝の初コールドブート**（本日の温かい検証はゲート開済みカードでの手順・ログ・復旧系の検証まで）。
- 分岐判定は nvidia-smi 優先（driver ロード時）。判定不能時は全周（安全側）。BDF マップ（17:00.0=.07 / 65:00.0=.01）は 2026-11-24 実測値。
- llm（量産機）には一切触れていない。カーネル・ドライバ・P2P パラメータ・unit ファイルの変更なし。
