# 玄関番サーバー

Reolink のビデオドアホン **D340W** 用の自宅サーバーです。自宅の Mac で動かすと、ドアホンが押されたときに
AI の執事が来客に応対し（用件を聞く・置き配をお願いする・セールスをお断りする など）、
iPhone / Apple Watch の「玄関番」アプリに来客の様子と用件を知らせます。

- 映像・音声・顔のデータは、すべてこの Mac の中だけに保存・処理されます（[プライバシー](#プライバシー)）。
- 執事の会話（文字だけ）には Anthropic の Claude API を使います。API キーがなくても、決まった言い回しで応対できます。
- このリポジトリはソフトウェアだけを公開しています。サーバーは各自が自分の Mac に用意し、自分の iPhone とペアリングして使います。開発者や他の家のサーバーにつながることはありません。

> **先に読んでください: 通知の制限**
> App Store 版「玄関番」へのプッシュ通知（ロック画面の通知・ライブアクティビティ）は、アプリ開発者の Apple Developer アカウントの APNs キーでしか送れません。このキーは配布していないため、**このサーバーから App Store 版アプリへプッシュ通知は送れません**。
> そのため、呼び出しが iPhone / Apple Watch に届くのは、**アプリが起動していてサーバーとつながっている間**（画面に表示しているとき、およびバックグラウンドに移った直後の短い間）だけです。アプリが休止しているあいだに鳴った来客は、執事が応対して記録し、次にアプリを開いたときに履歴で確認できます。
> 来客を確実に知りたいときは、ドアホン本体のチャイムや Reolink アプリの通知も併用してください。

---

## 必要なもの

| もの | 条件 |
|---|---|
| Mac | Apple シリコン（M1 以降）、**macOS 26 以降**。常時電源につないで、スリープしない設定にできるもの（Mac mini がおすすめ） |
| 開発ツール | Xcode または Command Line Tools（Swift 6.2 以降）。動作確認は Xcode 27 / Swift 6.4 / macOS 27 で行っています |
| Homebrew | `ffmpeg` と `uv` を入れるため |
| ドアホン | Reolink **D340W**（有線電源モデル）。ファームウェア **v3.0.0.7106 以降**。Mac と同じ家庭内ネットワークにあること |
| Anthropic API キー | 執事の AI 応対に使います（従量課金）。なくても定型文で応対します |
| iPhone | 「玄関番」アプリ（iOS 27 以降）。Apple Watch アプリは watchOS 27 以降 |
| 日本語の音声 | macOS の「Kyoko（拡張）」音声を推奨（なければ標準の Kyoko を使います） |

---

## 1. ドアホンの準備

1. Reolink アプリでドアホンを **ローカル機器** として追加し、ファームウェアを **v3.0.0.7106 以降** に更新します（古いファームウェアでは通話中にチャイムが鳴らなくなるため、サーバーが起動を拒否します）。更新後は自動更新を切っておくと安心です。
2. Reolink アプリで、玄関番サーバー専用の **管理者権限のユーザー** を作ります（例: ユーザー名 `genkan`）。パスワードは長めのランダムな文字列にしてください。
3. ルーターの設定で、ドアホンの IP アドレスを固定します（DHCP 予約）。この IP アドレスを後で使います。
4. 配信設定: フレームレート固定、I フレーム間隔 1 倍、CBR、音声の録音オン を推奨します。
5. サーバーはドアホンの HTTPS(443)・Baichuan(9000)・HTTP(80)/RTMP(1935) を使います。HTTP と RTMP が無効になっている場合、サーバーが初回接続時に自動で有効にします。RTSP / ONVIF はオフのままで構いません。
6. （任意）Reolink アプリの、このドアホンのプッシュ通知はお好みで。上の「通知の制限」があるため、残しておくのが安全です。

---

## 2. Mac の準備

```sh
# Homebrew が未導入なら https://brew.sh の手順で入れてから
xcode-select --install          # Xcode を入れていない場合のみ
brew install ffmpeg uv
```

- **システム設定 > ユーザとグループ > 自動ログイン** で、この Mac が再起動後に自動でログインするようにしておきます（サーバー本体はログイン中のユーザーとして動きます。FileVault が有効だと自動ログインは使えないため、停電後などは手動でログインしてください）。
- **システム設定 > ディスプレイ（またはエネルギー）** で「ディスプレイがオフのときに自動でスリープさせない」を有効にします。
- **システム設定 > アクセシビリティ > 読み上げコンテンツ > システムの声 > 声を管理** から「日本語 > Kyoko（拡張）」をダウンロードしておくと、執事の声が聞き取りやすくなります。
- 日本語の音声認識モデルは、初回起動時に macOS が Apple から自動でダウンロードします。

### Anthropic API キー

[Anthropic Console](https://console.anthropic.com/) で API キーを作成し、次のファイルに保存します（インストール時に聞かれたときに貼り付けても構いません）。

```sh
mkdir -p ~/.config/anthropic && chmod 700 ~/.config/anthropic
pbpaste > ~/.config/anthropic/api_key   # キーをコピーした状態で
chmod 600 ~/.config/anthropic/api_key
```

---

## 3. インストール

```sh
git clone https://github.com/tmpacc100/genkan-server.git genkan-server
cd genkan-server
tools/fetch-go2rtc.sh                     # 映像中継ソフト go2rtc を取得（ハッシュ検証つき）
tools/check-env.sh                        # 必要なものがそろっているか確認
DOOR_HOST=<ドアホンの IP アドレス> tools/install.sh
```

`install.sh` が行うこと:

1. `swift build -c release` でサーバー（`genkand`）と管理コマンド（`genkanctl`）をビルド
2. `config/genkan.live.example.json` から設定ファイル `config/genkan.live.json` を作成（ドアホンの IP を書き込み）
3. 一式を `~/genkan` にコピーし、ドアホン接続用の Python 環境を `uv` で作成
4. ドアホン用ユーザーのパスワードを尋ね、`~/genkan/var-live/secrets/door` に保存（権限 600）
5. **ペアリング用パスワード** を自動生成して表示（`~/genkan/var-live/secrets/pairing`）
6. API キーがまだなければ尋ねる（空欄なら AI なしで動作）
7. launchd に登録してサーバーを起動

最後に表示される指示に従い、ドアホンと通信する 2 つの常駐プロセスを **管理者権限で一度だけ** 登録します。

```sh
sudo ~/genkan/install-daemons.sh
```

ドアホンのユーザー名を `genkan` 以外にした場合は、`config/genkan.live.json` の `doorUser` を書き換えてから `tools/install.sh` を実行し直してください。

### 設定ファイル（`config/genkan.live.json`）の主な項目

| 項目 | 意味 |
|---|---|
| `doorHost` | ドアホンの IP アドレス |
| `doorUser` | ドアホンに作ったユーザー名（パスワードは設定ファイルではなく `var-live/secrets/door` に保存） |
| `doorStream` | `channel0_ext.bcs`（896×672、推奨）または `channel0_main.bcs`（高解像度） |
| `apiPort` | アプリが接続するポート（既定 7443） |
| `bonjourName` | アプリの「サーバーに接続」画面に出る名前（既定「玄関番」）。空にすると自動検出されません |
| `brain` | `claude`（AI 応対）/ `off`（定型文のみ） |
| `announce` | `true` にすると、緊急時の知らせを Mac のスピーカーからも読み上げます |

設定を変えたら `tools/install.sh --no-build` で反映します。

---

## 4. アプリとペアリング

1. iPhone を Mac と同じ Wi-Fi につなぎ、「玄関番」アプリを開きます。
2. 「サーバーに接続」画面で、自宅のネットワーク上のサーバー（既定の名前は「玄関番」）が表示されたら選びます。
   - 表示されないときは、Mac の IP アドレスを直接入力します（例: `192.168.1.20` または `192.168.1.20:7443`）。Mac の IP アドレスは「システム設定 > ネットワーク」で確認できます。
   - 初回はアプリが「ローカルネットワーク」へのアクセス許可を求めます。許可してください。
3. インストール時に表示された **ペアリング用パスワード** を入力して「つなぐ」を押します。
   パスワードを忘れたら: `tools/install.sh --show-pairing`
4. ペアリングが済むと、その iPhone 専用の鍵がサーバーに登録されます（パスワード自体は以後不要）。家族の iPhone も同じパスワードでペアリングできます。Apple Watch は iPhone 経由で設定されます。

- パスワードを 10 分以内に 5 回間違えると、しばらくペアリングを受け付けなくなります。
- パスワードを変えたいときは `~/genkan/var-live/secrets/pairing` を削除して `tools/install.sh --no-build` を実行すると、新しいパスワードが作られます（ペアリング済みの端末はそのまま使えます）。
- ペアリングした端末を全部解除するには、`~/genkan/var-live/secrets/devices.json` を削除して `launchctl kickstart -k gui/$(id -u)/id.genkan.genkand` を実行します。

### 動作確認

ドアホンを押してみます。アプリを開いた状態で、来客の画面と執事の会話が表示されれば成功です。

```sh
tail -f ~/genkan/var-live/logs/id.genkan.genkand.log     # サーバー本体
tail -f ~/genkan/var-live/logs/id.genkan.sidecar.log     # ドアホンとの接続
```

ドアホンとの接続ログに `bcp-sidecar ready … talk 16000 Hz` と出ていれば、ログイン・イベント受信・通話の準備ができています。`talk off` の場合はドアホンへ音声を送れないため、執事は声で応対できません（呼び出しの記録と映像は使えます）。

---

## 常駐の仕組み（launchd）

| ラベル | 種類 | 役割 |
|---|---|---|
| `id.genkan.genkand` | LaunchAgent（あなたのユーザー） | サーバー本体。アプリ用 API、執事、音声認識・読み上げ、顔認識、記録 |
| `id.genkan.watchdog` | LaunchAgent | 1 分ごとにサーバーの応答を確認し、3 分続けて応答がなければ再起動 |
| `id.genkan.sidecar` | LaunchDaemon（root） | ドアホンとの接続（呼び出しの受信、通話音声の送信）。Python 製 |
| `id.genkan.go2rtc` | LaunchDaemon（root） | ドアホンの映像・音声をサーバーへ中継（Mac 内のみで待ち受け） |

ドアホンと通信する 2 つが root で動くのは、macOS の「ローカルネットワーク」保護により、ログイン画面の許可ボタンを押さない限りバックグラウンドのユーザープロセスが LAN 上の機器に接続できないためです。

- 再起動: `launchctl kickstart -k gui/$(id -u)/id.genkan.genkand`、`sudo launchctl kickstart -k system/id.genkan.sidecar`
- 更新: `git pull && tools/install.sh`（来客対応中はそれが終わるまで最大 5 分待ってから再起動します。`FORCE=1` で待たずに再起動）。常駐設定が変わったときは `sudo ~/genkan/install-daemons.sh` を再実行するよう表示されます。
- 停止・削除: `tools/install.sh --uninstall` のあと `sudo ~/genkan/install-daemons.sh --remove`。記録・顔データは `~/genkan/var-live` に残るので、消す場合はフォルダごと削除してください。

---

## ドアホンなしで試す（デモ）

アプリ単体にも「デモで試す」がありますが、サーバーも含めて試したい場合は、この Mac 上に架空のドアホンを立てられます。人物写真はすべて AI で生成した架空の人物です。

```sh
(cd server && swift build)
tools/run-demo.sh                            # 起動。ペアリング用パスワードが表示されます
tools/run-demo.sh ring courier_yamato_day2   # 架空の来客がドアホンを押す（シナリオは sim/scenarios）
tools/run-demo.sh stop
```

デモの執事は台本どおりに答える模擬 AI で、API キーは使いません（`BRAIN=claude tools/run-demo.sh` で実際の Claude を使用）。アプリの接続画面には「玄関番デモ」として表示されます。インストール済みのサーバーが動いているときは、ポートが重なるため先に停止してください。

---

## プライバシー

### この Mac の中だけで処理・保存するもの

- ドアホンの映像・音声、録画クリップ（`~/genkan/var-live/media`）
- 顔の特徴量（顔認識はこの Mac 上の Core ML モデルで行います）と人物の登録情報
- 音声認識（macOS 内蔵の日本語音声認識）と執事の声の合成（macOS の読み上げ音声）
- 来客履歴・会話の文字起こし・設定（`~/genkan/var-live/db`）
- ドアホンのパスワード、ペアリング情報（`~/genkan/var-live/secrets`、権限 600）

記録の保存期間はアプリの設定から変更できます。

### サーバーが外部と通信する先（すべて）

| 送信先 | いつ | 送る内容 |
|---|---|---|
| ドアホン（家庭内 LAN） | 常時 | ログイン、イベント受信、映像の取得、通話音声 |
| `api.anthropic.com`（Anthropic Claude API） | 来客対応中の各発言、来客終了時の要約、留守中のまとめ、アプリからの履歴検索・執事への質問・ルール編集・返答候補の作成 | **文字だけ**: 来客の発言の文字起こし、執事の返答、来客の種別・名乗った会社名、家のルールとあなたが書いたメモ、過去の来客の要約行（検索時）。家族の名前は送信前に伏せ字に置き換えます。**画像・音声・顔データ・ファイルの場所は送りません**（送信直前に検査し、該当すれば送信を止めます） |
| Apple（APNs） | 使いません（`var-live/secrets/apns.json` がある場合のみ通知を送信。App Store 版アプリには使えません。上の「通知の制限」参照） | — |
| Apple（音声認識モデル・読み上げ音声の配信） | 初回のみ、macOS 自体が取得 | サーバーの送るデータはありません |
| あなたが設定したトレース・プロファイルの送り先（`otlpEndpoint` / `pyroscopeAddress`。既定は空＝送らない） | 設定したときだけ、常時 | **処理の名前と所要時間だけ**: 来客対応の各段階（押下→あいさつ、返答の生成、顔の照合、要約など）の時間と来客 ID、サイドカーの CPU プロファイル（関数名）。発言の内容・名前・会社名・顔・音声・画像・ドアホンの認証情報は含めません |

Anthropic API に送ったデータの扱いは [Anthropic のプライバシーポリシー](https://www.anthropic.com/legal/privacy) と API の利用規約に従います。API キーを設定しなければ（`brain` を `off` にしても）、Anthropic へは何も送りません。

インストール時だけ、次のダウンロードが発生します: GitHub（Swift パッケージ、go2rtc）、PyPI（Python パッケージ）、Homebrew（ffmpeg、uv）。

アプリとサーバーの通信は家庭内 LAN 上の HTTP で、ペアリングで発行した端末ごとの鍵で認証します。

---

## 外出先から使うには

このサーバーは家庭内 LAN で使うことを前提にしています。**ルーターのポート開放でポート 7443 をインターネットに公開しないでください**（通信は暗号化されていない HTTP です）。外出先から使いたい場合は、WireGuard などの VPN をご自身で用意し、VPN 経由で Mac の LAN アドレスに接続してください。その設定はこのリポジトリの範囲外です。

---

## トラブルシューティング

| 症状 | 確認すること |
|---|---|
| アプリにサーバーが表示されない | iPhone と Mac が同じネットワークか。アプリのローカルネットワーク許可（iPhone の設定 > プライバシーとセキュリティ > ローカルネットワーク）。アドレスを直接入力してみる |
| 「サーバーに接続できません」 | `curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:7443/v1/status` が `401` なら起動しています。Mac のファイアウォールが有効なら、システム設定 > ネットワーク > ファイアウォール > オプションで `~/genkan/bin/genkand` の受信を許可 |
| ファイアウォールの許可が再インストールのたびに外れる | 自分でビルドしたバイナリは署名が毎回変わるためです。Apple の開発用証明書があれば `SIGN_ID="Apple Development: …" tools/install.sh` で署名を固定できます |
| 「サーバー側でペアリング用パスワードが設定されていません」 | `~/genkan/var-live/secrets/pairing` があるか。`tools/install.sh --no-build` で作成されます |
| ドアホンを押しても反応しない | `id.genkan.sidecar.log` を確認。認証エラーなら `var-live/secrets/door` のパスワードとユーザー名（`doorUser`）。ファームウェアが古い旨のエラーなら Reolink アプリで更新。`sudo ~/genkan/install-daemons.sh` を実行したか |
| 映像が出ない | `id.genkan.go2rtc.log` を確認。ドアホンの HTTP(80)/RTMP(1935) が有効か、`ffmpeg` が `/opt/homebrew/bin/ffmpeg` にあるか |
| 執事が定型文しか話さない | API キー（`~/.config/anthropic/api_key`）があるか、残高があるか。`id.genkan.genkand.log` に Claude のエラーが出ていないか |
| 執事の声が機械的 | Kyoko（拡張）音声を入れる。自分でビルドした未署名のバイナリからは一部の高品質音声が見えないことがあり、その場合は標準の Kyoko になります（上の `SIGN_ID` で改善することがあります） |
| Mac の再起動後に動かない | 自動ログインが有効か（サーバー本体はログイン後に起動します） |
| `install.sh` が `root-owned files in …/.venv` で止まる | `sudo ~/genkan/install-daemons.sh` を一度実行してから再実行 |

ログはすべて `~/genkan/var-live/logs/` にあります。ドアホンのパスワードはログに出ないよう伏せ字にしています。

---

## 開発者向け

```
server/                 Swift パッケージ（genkand, genkanctl, d340sim = 架空のドアホン）
Packages/GenkanShared/  アプリと共有する通信の型
sidecar/                ドアホン接続（Python、reolink-aio 0.22.0 + 通話機能のパッチを同梱）
config/                 設定（live の例、デモ用、顔認識のしきい値）
models/                 顔認識モデル SFace（Core ML、Apache-2.0）
sim/                    デモ用のシナリオと架空の人物写真
eval/brain/             執事の応答の評価ケース（genkanctl brain-eval）
tools/                  インストール・デモ・環境確認のスクリプト
```

```sh
(cd server && swift build -c release)       # ビルド
(cd server && swift test)                   # サーバーのテスト（sidecar の結合テストに uv を使用）
(cd Packages/GenkanShared && swift test)
(cd sidecar && uv sync --frozen && uv run pytest -q)
tools/check-imports.sh                      # AI に渡すコードが映像・音声系のモジュールを読み込んでいないかの検査
```

`genkanctl` はサーバーの API を操作する小さな管理コマンドです（`GENKAN_URL` と `GENKAN_TOKEN` を環境変数で指定）。`genkanctl latency ~/genkan/var-live` で応答の遅延を、`genkanctl wifi ~/genkan/var-live` でドアホンの Wi-Fi 状態を確認できます。

## ライセンス

MIT License（`LICENSE`）。同梱・ダウンロードする第三者のソフトウェアとモデルについては `THIRD_PARTY_NOTICES.md` を参照してください。
このプロジェクトは Reolink 社とは関係がなく、同社の承認を受けたものではありません。
