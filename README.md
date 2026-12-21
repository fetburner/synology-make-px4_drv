# synology-make-px4_drv

> Synology NAS用のpx4_drvをコンパイルする

## 実行手順
### 1. rootユーザーに昇格する
```
sudo -i
```

### 2. Gitリポジトリを取得する
```
git clone https://github.com/collelog/synology-make-px4_drv.git
```

### 3. Dockerイメージをビルドする
```
docker build -t collelog/syno-make-px4_drv --build-arg REPO_SHA=$(git rev-parse HEAD) -f [DSMバージョン]-[CPUパッケージアーキテクチャ].Dockerfile .
```
`REPO_SHA` は省略できますが、指定すると成果物のビルド情報にこのリポジトリのコミットが記録されます。
※Synology NASのCPUパッケージアーキテクチャは[Synology KB](https://kb.synology.com/ja-jp/DSM/tutorial/What_kind_of_CPU_does_my_NAS_have)で確認してください。
イメージビルド時に指定されたCPU用のクロスコンパイルツールチェインを含む親Dockerイメージ:[collelog/dsmpkg-env](https://hub.docker.com/r/collelog/dsmpkg-env)がDockerHubからダウンロードされます。

### 4. Dockerコンテナを実行する
`BUILD_MODE` で作るものを選びます。

| `BUILD_MODE` | 作るもの | 必要なもの |
| --- | --- | --- |
| `module` | `px4_drv.ko`、`build-info.json` | Docker イメージのみ |
| `firmware` | `it930x-firmware.bin`、`firmware-info.json` | PLEX 公式ドライバ（下記） |
| `all` | 上の両方 | PLEX 公式ドライバ（下記） |

`BUILD_MODE` を省略した場合は、`PLEX_DRIVER` を指定していれば `all`、指定していなければ `module` として動きます（実際に選ばれたモードはログに表示されます）。
`BUILD_MODE=all` を明示して `PLEX_DRIVER` がなければ失敗します。

モジュールだけをビルドする場合:
```
docker run --rm --name syno-make-px4_drv -e BUILD_MODE=module -v [出力先(ホスト側フルパス)]:/build_env/toolkit/results_file/px4_drv collelog/syno-make-px4_drv
echo $?
```
ファームウェアも抽出する場合は、入手したドライバをコンテナに渡します（`PLEX_DRIVER` を指定すれば `BUILD_MODE` は省略できます）。
```
docker run --rm --name syno-make-px4_drv -v [出力先(ホスト側フルパス)]:/build_env/toolkit/results_file/px4_drv \
  -v [ドライバのZIP(ホスト側フルパス)]:/input/driver.zip:ro -e PLEX_DRIVER=/input/driver.zip collelog/syno-make-px4_drv
echo $?
```
どの段階で失敗しても終了コードは 0 以外になり、`completed builds.` は表示されません。
`-d` を付けてバックグラウンドで実行した場合は `docker wait syno-make-px4_drv` で終了コードを確認してください。

### 5. 出力先にファイルが格納される
成果物は一時ディレクトリで生成し、そのモードの成果物がすべて揃って検査に通った場合だけ出力先に置きます。
失敗した場合、出力先に前回の成果物が残っていても上書きされません。
`all` では、ファームウェアとモジュールの両方が成功した場合だけ出力先に置きます。


## ファームウェアの用意
PLEX のドライバと抽出したファームウェアは、再配布の許諾を確認できていないため、このリポジトリでは取得も配布もしません。
利用者が [PLEX 公式サイト](https://plex-net.co.jp/driver-download/) から利用条件に従ってドライバを入手し、手元で抽出してください。
Synology のクロスコンパイル環境や Docker は不要です。

### 対応するドライバ
抽出には px4_drv の fwtool を使います。
対応するのは [fwtool/fwinfo.tsv](https://github.com/tsukumijima/px4_drv/blob/3b3c5bedf0eefd87885e1c511ede20057f86130a/fwtool/fwinfo.tsv) に載っているドライバ（PX-W3U4・PX-Q3U4・PX-W3PE4・PX-Q3PE4 などの Windows 用 BDA ドライバ）です。
載っていない版を渡すと `Unknown driver file.` と表示されて失敗します。

### 必要なツール
Linux（WSL を含む）で `bash`、`git`、`gcc`、`make`、`unzip`、`sha256sum` を使います。

### 抽出する
```
git clone https://github.com/fetburner/synology-make-px4_drv.git
cd synology-make-px4_drv
BUILD_MODE=firmware PLEX_DRIVER=[入手したZIPまたは.sys] OUTPUT_DIR=./firmware ./syno_make_px4_drv.sh
```
コンテナの外で実行する場合は `OUTPUT_DIR` の指定が必須です（省略するとコンテナ内の既定の出力先を作らずに失敗します）。相対パスも指定できます。
ZIP に `.sys` が複数入っている場合は、`PLEX_ZIP_MEMBER=[ZIP内のパス]` で 1 つを指定します。
特定の製品のドライバであることを確かめたい場合は、`PLEX_DRIVER_DESCRIPTION=PX-W3U4` のように指定します。

出力先にすでに内容の異なる `it930x-firmware.bin` がある場合は上書きせずに失敗します。
置き換えてよい場合だけ `FIRMWARE_OVERWRITE=1` を指定します。

### 出力を確かめる
- `fwtool` が照合したドライバ名（`Driver description:`）と `OK.` がログに表示されます。fwtool はドライバをサイズと CRC32 で照合し、抽出したファームウェアの CRC32 も検査します。
- `firmware-info.json` に、入力ファイルの SHA-256、照合したドライバ名、`it930x-firmware.bin` の SHA-256 が記録されます。
- `matches_upstream_etc` が `true` なら、px4_drv に同梱されている抽出済みファームウェアと同じ内容です。

### NAS に置く
px4_drv はファームウェアを `it930x-firmware.bin` という名前で読み込みます。
SSH で NAS に接続し、root 権限で `/lib/firmware/` に置きます（px4_drv の手順と同じ場所です）。
```
sudo mkdir -p /lib/firmware && sudo cp it930x-firmware.bin /lib/firmware/
```
DSM の更新後もこのファイルが残るかは確認できていません。


## 再現可能なビルド

### 固定している入力
| 入力 | 既定値 | 上書き方法 |
| --- | --- | --- |
| px4_drv のソース | [tsukumijima/px4_drv](https://github.com/tsukumijima/px4_drv) のコミット `3b3c5bedf0eefd87885e1c511ede20057f86130a`（v0.7.2）。git でこのコミットを取得するため、内容はコミット SHA で検査されます | `PX4DRV_REF`（40 桁のコミット SHA のみ） |
| 親イメージ（7.2-geminilake） | `collelog/dsmpkg-env:7.2-geminilake` と `collelog/dsmpkg-env:base-ubuntu` を digest で固定 | `--build-arg TOOLKIT_IMAGE=...`、`--build-arg BASE_IMAGE=...` |
| ファームウェア抽出元 | 利用者が用意したファイル（既定値なし） | `PLEX_DRIVER`。`PLEX_DRIVER_SHA256` を指定すると SHA-256 も照合します |

### 比較用に別のドライバでビルドする
```
docker build -t syno-make-px4_drv:compare --build-arg PX4DRV_REF=[コミットSHA] -f 7.2-geminilake.Dockerfile .
```
またはビルド済みイメージに対して `docker run -e PX4DRV_REF=[コミットSHA] ...` と指定します。

### build-info.json と firmware-info.json
`build-info.json`（モジュール）には次の情報を記録します。
- DSM バージョン、プラットフォーム、親イメージ（Toolkit）の識別子
- カーネルリリース、カーネルビルドツリーのパス、クロスコンパイラの版
- このリポジトリと px4_drv のコミット SHA、px4_drv のツリー SHA
- `px4_drv.ko` の vermagic と SHA-256

`firmware-info.json`（ファームウェア）には、px4_drv のコミット、入力ファイルの名前と SHA-256、fwtool が照合したドライバ名、`it930x-firmware.bin` の SHA-256 を記録します。

同じ値で再ビルドすると、各 SHA-256 で成果物を比較できます。

### テスト
```
bash tests/test_syno_make_px4_drv.sh
bash tests/test_check_no_firmware.sh
```
ツールチェインやネットワークを使わずに、モードごとに各段階の失敗が非ゼロ終了になり、前回の成果物を成功と誤認しないことを確認します。
PLEX の実データや抽出済みファームウェアはテストに含めていません。

### 配布物の検査
`tools/check-no-firmware.sh [ディレクトリ...]` は、PLEX のドライバ（`.zip`・`.sys`、Windows 実行形式）や抽出済みファームウェア（`.bin`、上流 `etc/it930x-firmware.bin` と同じ内容のファイル）が含まれていれば失敗します。
CI は公開 artifact を作る前にこの検査を行います。


## ライセンス
このソースコードは [MIT License](https://github.com/collelog/speedtest-exporter/blob/master/LICENSE) のもとでリリースされています。
