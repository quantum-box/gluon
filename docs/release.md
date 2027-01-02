# 配布版を作る

普段使いの版（配布版、Gluon）を、Mac、iPhone、Androidに作る手順。Macでは、ほかの人にも渡せるファイル（`Gluon-版.dmg`）と、更新の一覧（`appcast.xml`）ができる。決めた理由は[adr/0010](adr/0010-distribution.md)にある。Macの版は、Developer IDの署名と公証まで、iPhoneの版は、作って署名するところまで確かめた（2027年1月2日）。**自動更新は、まだ一度も試していない。**

自分で使うだけなら、1、2、5の順に進め、最後に開発版から移す。4の公開は要らない。

## 1. 一度だけの準備

[Appleの開発者サイト](https://developer.apple.com/account/resources)で、次を用意する。証明書を作れるのは、アカウントの持ち主（Account Holder）だけ。

1. 「Developer ID Application」の証明書。Xcodeの設定の「Accounts」→「Manage Certificates…」でも作れる。秘密の鍵は、このMacのキーチェーンに入る。**なくさず、人に渡さない。**
2. App IDを4つ。

   | App ID | 付ける機能 |
   | --- | --- |
   | `com.quantum-box.gluon` | AutoFill Credential Provider、Associated Domains（パスキーで開く機能を入れるとき。[adr/0016](adr/0016-passkey.md)） |
   | `com.quantum-box.gluon.agent` | なし |
   | `com.quantum-box.gluon.autofill` | AutoFill Credential Provider |
   | `com.quantum-box.gluon.safari` | なし |

3. App IDごとに「Developer ID」のプロファイルを1つ。**名前は、App IDと同じにする。** ダウンロードして、ダブルクリックで入れる。
4. 公証用の設定。`gluon`は、このMacの中だけの名前。聞かれたら、[Apple Accountのページ](https://account.apple.com)で作った「アプリ用パスワード」を入れる。

   ```bash
   xcrun notarytool store-credentials gluon --team-id チームID --apple-id Appleのアカウント
   ```

5. 更新用の署名の鍵。Appleの証明書とは別の、Gluonだけの鍵。

   ```bash
   apple/sparkle.sh -
   apple/build/sparkle/ready/bin/generate_keys --account gluon
   ```

   秘密の鍵は、このMacのキーチェーンに入る。表示された公開鍵（`SUPublicEDKey`の値）を`apple/edition.sh`の`gluon_update_key`に書き、コミットする。公開鍵は、人に見せてよい。

   **秘密の鍵をなくすと、配ったGluonは二度と自動では更新できない。** 全員に、新しいディスクイメージを自分で入れ直してもらうことになる。漏れると、偽の更新を作る材料になる。控えを`generate_keys --account gluon -x ファイル名`で書き出し、このMacの外の安全な場所に1つ置いて、書き出したファイルは消す。

6. iPhoneのApp Group。[Identifiers](https://developer.apple.com/account/resources/identifiers/list/applicationGroup)で`group.com.quantum-box.gluon.phone`を作る。Xcodeは自動では作らない。割り当ては5で行う。
7. 普段使いのサーバー。Tachyonにサインイン済みのMacで、先に`--dry-run`を付けて中身を見てから、2つとも作る。**作ると、インターネットから届くようになる。** その後は、`main`に入ると新しくなる。

   ```bash
   tachyon compute apps apply -f tachyon.yml --app gluon-relay --tenant-id テナントID
   tachyon compute apps apply -f tachyon.yml --app gluon-sync --tenant-id テナントID
   curl https://gluon-relay.txcloud.app/healthz https://gluon-sync.txcloud.app/healthz
   ```

   両方が`ok`を返せば動いている。別の名前になったら、アプリを作る前に`apple/edition.sh`を直す。
8. Androidの署名の鍵。パスワードは、パスワードマネージャーに入れる。**なくすと、新しい版を上書きで入れられない**（入れ直すと、スマホの保管庫は消える。同期していれば、つなぎ直すと戻る）。ファイルは、リポジトリの外に置く。

   ```bash
   keytool -genkeypair -keystore ~/gluon-android.jks -alias gluon -keyalg RSA -keysize 4096 -validity 10000 -dname CN=Gluon
   ```

製品名を変えるなら、App IDを作る前に決める。配った後にApp IDを変えると、使っている人は、保管庫をバックアップで移すことになる。

## 2. 作る

`apple/project.yml`の`MARKETING_VERSION`を上げ、コミットしてから実行する。

```bash
DEVELOPMENT_TEAM=チームID NOTARY_PROFILE=gluon apple/release.sh
```

作って検査し、Appleの公証に2回出し、更新の一覧に署名する。macOSが開けると答えたものだけを`apple/build/Gluon-版/`に置く。途中で1つでも失敗すると、ファイルは残らない。Appleのほかには、どこにも送らない。

## 3. 渡す前に確かめる

開発版が入っていないMacで、次を確かめる。

1. ブラウザでダウンロードしたディスクイメージが、警告なしで開く。
2. 「アプリケーション」に入れて開くと、常駐が動き、保管庫を作れる。
3. Safariの入力と、Touch IDが使える。
4. 1つ前の版が入っているMacで、Gluonを終了して入れ替える。開くと、前の保管庫がそのまま使える。

## 4. 公開する

**ここから先は、ほかの人に届く。** GitHubの`quantum-box/gluon`で、`v`＋版（例: `v0.2`）のタグのリリースを作り、フォルダの中の2つのファイルを、名前を変えずに添付する。「Set as the latest release」を選ぶ。「pre-release」にすると、更新の一覧として見つからない。

配ったGluonは、`releases/latest/download/appcast.xml`を1日に1回読む。リリースに`appcast.xml`を付け忘れると、その間は誰にも更新が届かない。ほかの用のリリースを、最新にしない。

2つ目の版を出したら、1つ目が入ったMacで、次を確かめる。

1. 「アップデートを確認…」で新しい版が出る。承認すると、ロックされて入れ替わり、許可を聞かれずに開く。
2. マスターパスワードで開くと、項目が全部残っている。
3. 項目を編集している途中では、入れ替えずに「先に、作業を終えてください」と出る。

## 5. スマホに入れる

開発版の隣に、別のアプリとして入る。サーバーの場所は決まっているので、`RELAY`と`SYNC`は付けない。

**iPhone。** つないでロックを外し、次を実行する。初めてのときは、Appleに新しいApp IDが2つ登録される。

```bash
EDITION=release IPHONE="iPhoneの名前" DEVELOPMENT_TEAM=チームID apple/phone.sh -allowProvisioningUpdates -allowProvisioningDeviceRegistration build
```

App Groupの割り当てがないと言われて止まったら、Identifiersで`com.quantum-box.gluon.phone`と`com.quantum-box.gluon.phone.fill`の両方に、1の6のグループを付けて、もう一度実行する。この入れ方のアプリは約1年で開かなくなる。その前に同じコマンドで入れ直せば、保管庫は残る。

**Android。** `PHONE`は、`adb devices`に出る名前。途中で、1の8の鍵のパスワードを聞かれる。

```bash
PHONE=名前 KEYSTORE=~/gluon-android.jks android/release.sh
```

スマホを起こす通知は、`gluon-relay`に鍵を入れるまで届かない（入れ方は[tryout-phone.md](tryout-phone.md)のAと同じで、対象は`com.quantum-box.gluon.phone`と`com.quantumbox.gluon`）。なくても、アプリを開けば同期と許可は使える。

## 開発版の保管庫を移す

開発版と配布版は別のアプリなので、保管庫は自動では移らない。バックアップで移す。どちらも`Gluon.app`という名前なので、同時には入れられない。

1. 開発版で、バックアップを作る。新しいバックアップを「バックアップを確かめる」で読み、件数が合うことを見る。
2. 開発版の設定の「ブラウザ」で、ログイン欄の下の候補をオフにし、Chromeの「登録を消す」を押す。macOSとChromeに、開発版の情報を残さないため。
3. メニューバーの錠前から「ロックして終了」を選び、`Gluon.app`をゴミ箱に入れて、Macを再起動する。常駐も、これで終わる。
4. 配布版を入れて開く。最初のページで「バックアップから復元…」を選び、1のファイルを選ぶ。開くのは開発版のマスターパスワードで、その後に新しいパスワードを決める。鍵が全部新しい保管庫ができる。
5. 項目の件数と、いくつかの中身を見比べる。

移るのは項目（パスキーとSSH鍵も）。次はやり直す。

- 復旧コード。開発版のものは、新しい保管庫では使えない。
- `vlt`とGitの署名のルール。Gitの入口は`~/.gluon`に変わるので、手順のコマンドも、もう一度行う。
- Safari、Chrome、Touch IDの準備。Chromeでは、`chrome://extensions`で拡張を再読み込みする。
- スマホ。5のとおり入れたアプリを、新しいMacのGluonの「端末を追加…」でつなぐ。項目は、同期で届く。スマホの自動入力の設定で、Gluon Devをオフ、Gluonをオンにする。見比べた後に、Gluon Devを消す。
- Secret Key。前のPDFは、新しい保管庫では使えない。作り直し、前のPDFは捨てる。
- ほかの人との共有。

開発版の保管庫は、`~/Library/Application Support/com.quantum-box.gluon-dev.agent`に残る。新しい方で困らないと分かるまで、消さない。
