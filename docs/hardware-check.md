# 実機での確認手順（DS920+ と PX-W3U4）

[#4](https://github.com/fetburner/synology-make-px4_drv/issues/4) の手順です。
CI で生成した `px4_drv.ko` が実機の DSM で読み込めるか、選局と録画ができるかを確かめ、従来のビルドと比べて選局直後のドロップに差があるかを切り分けます。
現時点でドロップの原因は分かっていません。

## 守ること
- 録画予約のない時間帯に行います。録画ソフトを止めてからモジュールを入れ替えます。
- モジュールの読み込みを強制しません（`insmod -f` や `modprobe --force` は使いません）。読み込めなければ、その結果を記録して元に戻します。
- 検証のためだけに DSM を更新したりダウングレードしたりしません。いまの DSM で確かめられる範囲を記録します。
- 始める前に、元のモジュールに戻す手順（下記「元に戻す」）を確認しておきます。

## 用意するもの
- 実機の DSM に合う `px4_drv.ko` と `build-info.json`（PR の CI か、README の手順でビルドしたもの）
- 比較用に、いま使っている `px4_drv.ko`
- このリポジトリの `tools/nas-collect-info.sh`、`tools/nas-measure.sh`（NAS で使う）と `tools/ts-check.py`（PC で使う）
- 選局と録画に使うコマンド（`recpt1` や `recisdb` など。録画ソフトが使っているものと同じが望ましい）

## 1. いまの状態を記録する
SSH で NAS に入り、root 権限で実行します。
```
sudo bash tools/nas-collect-info.sh before.txt /volume1/[置き場所]/px4_drv.ko
```
`before.txt` に DSM のバージョンとビルド番号、`uname -a`、読み込み中の px4_drv、NAS 上の `px4_drv.ko` の SHA-256 と vermagic、ファームウェアの SHA-256、チューナーのデバイス、USB 機器、カーネルログが入ります。
次の項目は手で書き添えてください。

- いま px4_drv をどう読み込んでいるか（起動時のタスクやスクリプトの場所と中身）
- 録画ソフトとその版、使っているチューナーのデバイス（`/dev/px4video0` など）
- アンテナと分配の構成、試すチャンネル（地デジ 1 つ、BS 1 つ）

## 2. 新しいモジュールを読み込む
```
# 録画ソフトを止める（DSM のパッケージセンターや docker stop など、お使いの方法で）
sudo rmmod px4_drv
sudo insmod /volume1/[置き場所]/new/px4_drv.ko
echo $?
sudo dmesg | tail -n 50
ls -l /dev/px4video*
```
`insmod` が失敗した場合（`Invalid module format` など）は、終了コードとカーネルログを記録して「元に戻す」に進みます。

## 3. 選局と録画を確かめる
地デジと BS をそれぞれ選局し、短く録画できることを確かめます。
録画ソフトから選局できることも確認します。

## 4. 選局直後と定常時のドロップを測る
同じチャンネルの選局と録画を繰り返します（例: 60 秒を 10 回）。
```
bash tools/nas-measure.sh new-[DSM]-T[ch] 10 60 'recpt1 --device /dev/px4video2 [ch] {seconds} {output}'
bash tools/nas-measure.sh new-[DSM]-BS[ch] 10 60 'recpt1 --device /dev/px4video0 [ch] {seconds} {output}'
```
`measure-*` フォルダに録画ファイル、各回のコマンド出力、その間のカーネルログ（USB エラーの確認用）、開始・終了時刻が保存されます。
PC にコピーして集計します。
```
python3 -I tools/ts-check.py --head-seconds 10 --json new.json measure-new-*/*.ts
```
選局直後（先頭 10 秒）と定常時に分けて、continuity counter の不連続、transport error、同期の喪失を数えます。

## 5. 従来のモジュールで同じ測定をする
「元に戻す」で従来のモジュールに戻し、同じチャンネル・同じ回数・同じ秒数・同じ受信条件で 4. を繰り返します。
ドライバのコミットとファームウェアが同じであることを `nas-collect-info.sh` の出力で確かめます（違う場合は結果に書き添えます）。

## 元に戻す
```
sudo rmmod px4_drv
sudo insmod /volume1/[置き場所]/px4_drv.ko   # 元のモジュール
# 録画ソフトを起動する
sudo bash tools/nas-collect-info.sh after.txt
```
`after.txt` で、読み込まれているモジュールの SHA-256 が `before.txt` と同じであることを確かめます。

## 結果の記録
DSM ごとに次を記録し、#4 に貼ってください。

| 項目 | 従来のモジュール | 新しいモジュール |
| --- | --- | --- |
| DSM（ビルド番号） / `uname -r` | | |
| `px4_drv.ko` の SHA-256 / vermagic | | |
| px4_drv のコミット / ファームウェアの SHA-256 | | |
| 読み込み（`insmod` の結果） | | |
| デバイスの認識 | | |
| 地デジの選局・録画 | | |
| BS の選局・録画 | | |
| 試行回数 × 秒数 | | |
| 選局直後の CC エラー / TEI（合計） | | |
| 定常時の CC エラー / TEI（合計） | | |
| 測定中の USB エラー（カーネルログ） | | |
| 確認できなかったこと | | |
