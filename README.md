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
```
docker run --rm --name syno-make-px4_drv -v [出力先(ホスト側フルパス)]:/build_env/toolkit/results_file/px4_drv collelog/syno-make-px4_drv
echo $?
```
どの段階で失敗しても終了コードは 0 以外になり、`completed builds.` は表示されません。
`-d` を付けてバックグラウンドで実行した場合は `docker wait syno-make-px4_drv` で終了コードを確認してください。

### 5. 出力先に以下のファイルが格納される
```
it930x-firmware.bin
px4_drv.ko
build-info.json
```
成果物は一時ディレクトリで生成し、3 つが揃って検査に通った場合だけ出力先に置きます。
失敗した場合、出力先に前回の成果物が残っていても上書きされません。


## 再現可能なビルド

### 固定している入力
| 入力 | 既定値 | 上書き方法 |
| --- | --- | --- |
| px4_drv のソース | [tsukumijima/px4_drv](https://github.com/tsukumijima/px4_drv) のコミット `3b3c5bedf0eefd87885e1c511ede20057f86130a`（v0.7.2）。git でこのコミットを取得するため、内容はコミット SHA で検査されます | `PX4DRV_REF`（40 桁のコミット SHA のみ） |
| 親イメージ（7.2-geminilake） | `collelog/dsmpkg-env:7.2-geminilake` と `collelog/dsmpkg-env:base-ubuntu` を digest で固定 | `--build-arg TOOLKIT_IMAGE=...`、`--build-arg BASE_IMAGE=...` |
| ファームウェア抽出元 | PLEX 公式の `pxw3u4_BDA_ver1x64.zip` | `PLEX_ZIP_URL`、`PLEX_ZIP_SHA256` |

ファームウェア抽出元は、fwtool がサイズと CRC32 で既知の PX-W3U4 用ドライバと照合し、抽出結果の CRC32 も検査します。
`PLEX_ZIP_SHA256` を指定すると ZIP 自体の SHA-256 も照合します。

> [!WARNING]
> 既定の `PLEX_ZIP_URL` は 2026-12-20 時点で 404 を返します。ダウンロードに失敗した時点でビルドは非ゼロで終了します。
> ファームウェア抽出をモジュールのビルドから分離する対応は [#5](https://github.com/fetburner/synology-make-px4_drv/issues/5) で行います。

### 比較用に別のドライバでビルドする
```
docker build -t syno-make-px4_drv:compare --build-arg PX4DRV_REF=[コミットSHA] -f 7.2-geminilake.Dockerfile .
```
またはビルド済みイメージに対して `docker run -e PX4DRV_REF=[コミットSHA] ...` と指定します。

### build-info.json
次の情報を JSON で記録します。
- DSM バージョン、プラットフォーム、親イメージ（Toolkit）の識別子
- カーネルリリース、カーネルビルドツリーのパス、クロスコンパイラの版
- このリポジトリと px4_drv のコミット SHA、px4_drv のツリー SHA
- ファームウェア抽出元の URL と SHA-256、fwtool が照合したドライバ名
- `px4_drv.ko` の vermagic と SHA-256、`it930x-firmware.bin` の SHA-256

同じ値で再ビルドすると、`build-info.json` の各 SHA-256 で成果物を比較できます。

### テスト
```
bash tests/test_syno_make_px4_drv.sh
```
ツールチェインやネットワークを使わずに、各段階の失敗が非ゼロ終了になり、前回の成果物を成功と誤認しないことを確認します。


## ライセンス
このソースコードは [MIT License](https://github.com/collelog/speedtest-exporter/blob/master/LICENSE) のもとでリリースされています。
