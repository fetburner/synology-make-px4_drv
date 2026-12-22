# synology-make-px4_drv

> Synology NAS用のpx4_drvをコンパイルする

## 実行手順
### 1. rootユーザーに昇格する
```
sudo -i
```

### 2. Gitリポジトリを取得する
```
git clone https://github.com/fetburner/synology-make-px4_drv.git
cd synology-make-px4_drv
```
このリポジトリは [collelog/synology-make-px4_drv](https://github.com/collelog/synology-make-px4_drv) を元にしています。

### 3. Dockerイメージをビルドする

#### geminilake（DS920+ など）で DSM 7.2・7.3・7.4 の場合
共通の `Dockerfile` に DSM バージョンとプラットフォームを指定します。
ビルド環境は Synology 公式 Toolkit（`base_env` と `ds.<プラットフォーム>` の env・dev）から作るため、親環境とカーネルビルドツリーの DSM バージョンは必ず一致します。
```
docker build -t syno-make-px4_drv:7.4-geminilake --build-arg DSM_VER=7.4 --build-arg PLATFORM=geminilake --build-arg REPO_SHA=$(git rev-parse HEAD) -f Dockerfile .
docker build -t syno-make-px4_drv:7.3-geminilake --build-arg DSM_VER=7.3 --build-arg PLATFORM=geminilake --build-arg REPO_SHA=$(git rev-parse HEAD) -f Dockerfile .
docker build -t syno-make-px4_drv:7.2-geminilake --build-arg DSM_VER=7.2 --build-arg PLATFORM=geminilake --build-arg REPO_SHA=$(git rev-parse HEAD) -f Dockerfile .
```
取得した Toolkit のファイルは [`toolkit/SHA256SUMS`](toolkit/SHA256SUMS) と照合し、載っていないファイルや内容の異なるファイルではビルドを止めます。
geminilake と geminilakenk は別のプラットフォームです。DS920+ は geminilake です。

ダウンロードは失敗時に再試行し（`TOOLKIT_RETRIES`、`TOOLKIT_RETRY_DELAY`）、転送が止まった場合（1 KiB/s 未満が `TOOLKIT_STALL_TIMEOUT` 秒（既定 60）続いたとき）も打ち切って再試行し、途中まで取得したファイルは続きから再開します。
存在しない DSM バージョンとプラットフォームの組み合わせ（HTTP 404）は再試行せずにすぐ失敗します。
`toolkit/cache/` に `<ファイル名>.txz` を置いておくと、ダウンロードの代わりに使います。
キャッシュのファイルも `toolkit/SHA256SUMS` と照合し、一致しなければ再取得せずに失敗します（`toolkit/cache/` の中身は git に入りません）。
CI では、ダウンロードだけを行う `bash toolkit/fetch-toolkit.sh --download-only [DSMバージョン] [プラットフォーム] toolkit/SHA256SUMS toolkit/cache` の結果をキャッシュしています。

##### ほかの組み合わせを追加する
`--build-arg TOOLKIT_ALLOW_UNPINNED=1` を付けてビルドするとファイルの SHA-256 が表示されるので、その値を `toolkit/SHA256SUMS` に追加してください。
ただし、これだけで動くのは、Toolkit が geminilake と同じ x86_64 のレイアウト（`/usr/local/x86_64-pc-linux-gnu/...`）の x86_64 プラットフォームに限ります。
`syno_make_px4_drv.sh` は `CROSS_COMPILE`、`ARCH`、`KSRC` の既定値をこのレイアウトにしています。
ほかのプラットフォームでは、Dockerfile に専用の指定がないため、`docker run -e CROSS_COMPILE=... -e ARCH=... -e KSRC=...` で上書きしてください（`KSRC` は `/build_env` の中でのパスです）。

#### そのほかの機種・DSM バージョンの場合
```
docker build -t collelog/syno-make-px4_drv --build-arg REPO_SHA=$(git rev-parse HEAD) -f [DSMバージョン]-[CPUパッケージアーキテクチャ].Dockerfile .
```
`REPO_SHA` は省略できますが、指定すると成果物のビルド情報にこのリポジトリのコミットが記録されます。
`[DSMバージョン]-[CPUパッケージアーキテクチャ].Dockerfile` は [collelog/dsmpkg-env](https://hub.docker.com/r/collelog/dsmpkg-env) のイメージを使う従来の手順です。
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

モジュールだけをビルドする場合（イメージ名は手順 3 で付けたもの）:
```
docker run --rm --name syno-make-px4_drv -e BUILD_MODE=module -v [出力先(ホスト側フルパス)]:/build_env/toolkit/results_file/px4_drv syno-make-px4_drv:7.4-geminilake
echo $?
```
ファームウェアも抽出する場合は、入手したドライバをコンテナに渡します（`PLEX_DRIVER` を指定すれば `BUILD_MODE` は省略できます）。
```
docker run --rm --name syno-make-px4_drv -v [出力先(ホスト側フルパス)]:/build_env/toolkit/results_file/px4_drv \
  -v [ドライバのZIP(ホスト側フルパス)]:/input/driver.zip:ro -e PLEX_DRIVER=/input/driver.zip syno-make-px4_drv:7.4-geminilake
echo $?
```
どの段階で失敗しても終了コードは 0 以外になり、`completed builds.` は表示されません。
`-d` を付けてバックグラウンドで実行した場合は `docker wait syno-make-px4_drv` で終了コードを確認してください。

### 5. 出力先にファイルが格納される
成果物は一時ディレクトリで生成し、そのモードの成果物がすべて揃って検査に通った場合だけ出力先に置きます。
失敗した場合、出力先に前回の成果物が残っていても上書きされません。
`all` では、ファームウェアとモジュールの両方が成功した場合だけ出力先に置きます。


## ビルド済みのモジュール（GitHub Releases）
[Releases](https://github.com/fetburner/synology-make-px4_drv/releases) に、DSM とプラットフォームごとの `px4_drv-dsm<DSM>-<プラットフォーム>.ko` を置きます。
ビルド環境を用意しなくても使えます。

- 各 `.ko` には `build-info-*.json`（カーネル、vermagic、Toolkit、コンパイラ、px4_drv とこのリポジトリのコミット）と CI の検査結果 `module-check-*.json` が付きます。
- `SHA256SUMS` でチェックサムを確認できます（`sha256sum -c SHA256SUMS --ignore-missing`）。
- `px4_drv-synology-<タグ>-source.tar.gz` が、各 `.ko` に対応するソース一式（GPL version 2）です。再ビルドの手順は中の `BUILD.md` にあります。
- ファームウェアは含めません。下記「ファームウェアの用意」に従って手元で抽出してください。
- 導入と元に戻す手順はリリースノートと [docs/hardware-check.md](docs/hardware-check.md) にあります。

リリースは `v` で始まるタグを push すると `.github/workflows/release.yml` が作ります。
全対象のビルドとモジュール検査、配布物の検査（ソース一式の欠落や禁止ファイルの混入）、ソース一式だけからの再ビルドと vermagic の照合がすべて通った場合だけ、全ファイルをそろえて公開します。
PR と手動実行では同じ検査だけを行い、公開はしません。このときジョブ間で受け渡す artifact には `.ko` を入れません（`build-info` などの JSON とソース一式だけです）。
同じタグの Release が公開済みか下書きで残っている場合は、上書きせずに失敗します。作り直すときは、その Release を消してからタグの実行をやり直してください。

## 確認状況（geminilake）
| DSM | CI でのビルド | 実機での確認 |
| --- | --- | --- |
| 7.2 | `px4_drv.ko` を生成 | 未確認 |
| 7.3 | `px4_drv.ko` を生成 | 未確認 |
| 7.4 | `px4_drv.ko` を生成 | 未確認 |

CI は GitHub Actions で各 DSM 向けにビルドし、ビルドに使ったカーネルの情報と照合します（下記「CI でのモジュール検査」）。
CI の結果は、実機でモジュールを読み込めることや受信品質を保証しません。
実機での確認は [#4](https://github.com/fetburner/synology-make-px4_drv/issues/4) で行います。手順は [docs/hardware-check.md](docs/hardware-check.md) にあります。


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
| ビルド環境（共通 `Dockerfile`） | Synology 公式 Toolkit のファイルを `toolkit/SHA256SUMS` で照合。実行用イメージ `collelog/dsmpkg-env:base-ubuntu` とダウンロード用 `alpine` は digest で固定 | `toolkit/SHA256SUMS`、`--build-arg BASE_IMAGE=...` |
| 親イメージ（`7.2-geminilake.Dockerfile`） | `collelog/dsmpkg-env:7.2-geminilake` と `collelog/dsmpkg-env:base-ubuntu` を digest で固定 | `--build-arg TOOLKIT_IMAGE=...`、`--build-arg BASE_IMAGE=...` |
| ファームウェア抽出元 | 利用者が用意したファイル（既定値なし） | `PLEX_DRIVER`。`PLEX_DRIVER_SHA256` を指定すると SHA-256 も照合します |

### 比較用に別のドライバでビルドする
```
docker build -t syno-make-px4_drv:compare --build-arg PX4DRV_REF=[コミットSHA] -f 7.2-geminilake.Dockerfile .
```
またはビルド済みイメージに対して `docker run -e PX4DRV_REF=[コミットSHA] ...` と指定します。

### build-info.json と firmware-info.json
`build-info.json`（モジュール）には次の情報を記録します。
- DSM バージョン、プラットフォーム、親イメージ（Toolkit）の識別子、取得した Toolkit ファイルの SHA-256
  - 共通 `Dockerfile` では `toolkit_image` は `synology-toolkit-txz [DSM] [プラットフォーム]` という説明用の文字列で、Docker イメージではありません。実際の取得元は `toolkit_files` で確認してください
  - `toolkit_files` の各ファイルには `"verified"` があり、`toolkit/SHA256SUMS` と照合できたら `true`、載っていなくて `TOOLKIT_ALLOW_UNPINNED=1` で受け入れたものは `false` です
  - `toolkit_verified` はすべて照合できたときだけ `true`、1 つでも照合できていなければ `false` です。従来の `<DSM>-<アーキテクチャ>.Dockerfile` ではファイルの記録がないため `null`（`toolkit_files` は空）です
- カーネルリリース、カーネルビルドツリーのパス、クロスコンパイラの版
- このリポジトリと px4_drv のコミット SHA、px4_drv のツリー SHA
- `px4_drv.ko` の vermagic と SHA-256

`firmware-info.json`（ファームウェア）には、px4_drv のコミット、入力ファイルの名前と SHA-256、fwtool が照合したドライバ名、`it930x-firmware.bin` の SHA-256 を記録します。

同じ値で再ビルドすると、各 SHA-256 で成果物を比較できます。

### テスト
```
bash tests/test_syno_make_px4_drv.sh
bash tests/test_check_no_firmware.sh
bash tests/test_fetch_toolkit.sh
python3 -I tests/test_check_module.py
python3 -I tests/test_ts_check.py
bash tests/test_nas_measure.sh
```
ツールチェインやネットワークを使わずに、モードごとに各段階の失敗が非ゼロ終了になり、前回の成果物を成功と誤認しないことを確認します。
`test_fetch_toolkit.sh` は Toolkit の取得・照合・キャッシュ・再試行を、`file://` とローカルの HTTP サーバーで確かめます。
`test_ts_check.py` と `test_nas_measure.sh` は、実機確認（[docs/hardware-check.md](docs/hardware-check.md)）で使う TS の集計と測定スクリプトを、合成した TS と模擬の `dmesg`・録画コマンドで確かめます。
PLEX の実データや抽出済みファームウェアはテストに含めていません。

### CI でのモジュール検査
GitHub Actions は PR と手動実行（Actions の「Run workflow」。比較用の px4_drv コミット SHA も指定できます）で、geminilake の DSM 7.2・7.3・7.4 を個別にビルドします。
ビルドに使ったカーネルビルドツリーから `kernel.release`・`.config`・`Module.symvers` を取り出し、`tools/check-module.py` で次を照合します。

- `px4_drv.ko` があり、最小サイズ以上であること
- ELF の種類・クラス・エンディアン・アーキテクチャが `.config` のアーキテクチャと一致すること
- モジュール名が `px4_drv` で、`.modinfo` に `license` があること
- `.modinfo` の vermagic が、`kernel.release` と `.config` から組み立てた値と一致すること
- `build-info.json` の DSM バージョン・カーネルビルドツリー・vermagic・SHA-256 が一致すること
- シンボルテーブルがあり、未解決の GLOBAL シンボルが 1 つ以上あること
- `Module.symvers` がある場合、未解決の GLOBAL シンボルがすべてカーネルの公開シンボルに含まれること（weak シンボルは含まれなくても失敗にしません）。CI では `--require-symvers` を指定し、`Module.symvers` が無ければ失敗にします
- `CONFIG_MODVERSIONS=y` の場合、`__versions` セクションがあること（有無だけを確認し、シンボルの CRC は照合しません）

vermagic を組み立てられるのは x86_64 だけです。32 ビット x86・arm・arm64 はアーキテクチャ固有の要素を再現していないため、正しいモジュールでも失敗することがあります。
x86_64 でも `CONFIG_GCC_PLUGIN_RANDSTRUCT` が有効なカーネルでは、vermagic に付くハッシュが `.config` から分からないため、正しいモジュールでも失敗します。

照合に使うカーネルの情報は、ビルドに使ったカーネルビルドツリーから取り出したものです。
そのため、DSM のバージョン間でカーネルリリースと設定が同じ場合、DSM の取り違えを検出できるのは `build-info.json` の DSM バージョンとカーネルビルドツリーのパスの文字列だけです。

ビルドの失敗、成果物の欠落、対象の取り違えはいずれも CI の失敗になります。
DSM ごとに `build-info.json` と検査結果 `module-check.json` を artifact に保存します（ファームウェアや PLEX のドライバは含めません）。
各ジョブの Summary には CI の検査結果を表示し、実機での確認とは区別して「未確認」と表示します。

```
python3 -I tools/check-module.py --ko px4_drv.ko --target [kernel.release と .config（あれば Module.symvers も）を置いたディレクトリ] --dsm 7.4 --build-info build-info.json
python3 -I tests/test_check_module.py
bash tests/test_release.sh
python3 -I tests/test_release_tools.py
```

### 配布物の検査
`tools/check-no-firmware.sh [ディレクトリ...]` は、PLEX のドライバ（`.zip`・`.sys`、Windows 実行形式）や抽出済みファームウェア（`.bin`、上流 `etc/it930x-firmware.bin` と同じ内容のファイル）が含まれていれば失敗します。
指定したディレクトリが存在しないなど、検査できなかった場合も失敗します。
CI は公開 artifact を作る前にこの検査を行い、通らなければ公開しません。


## ライセンス
このソースコードは [MIT License](https://github.com/collelog/speedtest-exporter/blob/master/LICENSE) のもとでリリースされています。
