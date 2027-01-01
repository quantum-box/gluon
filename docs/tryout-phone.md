# スマホのアプリを、実機で試す手順

[実機で試す手順](tryout.md)の1から5までが済んでから行う。使う秘密はダミーだけ。AndroidとiPhoneは別々に試せるので、持っている方だけでよい。

違うことが起きたら、番号と画面の文を残して、次へ進む。

## A. 鍵を作る（通知のため。持ち主がブラウザで行う）

Aを飛ばしても、BとCは試せる。そのときは通知が来ないので、自分でスマホのアプリを開く。

### Android

1. [Firebase](https://console.firebase.google.com/)で、プロジェクトを新しく作る。このためだけのものにする。Google アナリティクスは要らない。
2. Androidアプリを足す。パッケージ名は`com.quantumbox.gluon.dev`。`google-services.json`をダウンロードする。ほかの手順は飛ばしてよい。
3. プロジェクトの設定の「サービス アカウント」で、「新しい秘密鍵を生成」を押す。JSONのファイルが落ちてくる。**これは秘密。** チャットに貼らない。

### iPhone

先にBの3を1回行うと、Appleにこのアプリが登録され、2で選べるようになる。

1. [Apple Developerの「Keys」](https://developer.apple.com/account/resources/authkeys/list)で「+」を押す。Account HolderかAdminだけができる。
2. 「Apple Push Notifications service」を選び、「Configure」で、環境は「Sandbox」、種類は「Topic Specific」、対象は`com.quantum-box.gluon-dev.phone`にする。
3. 鍵（`AuthKey_….p8`）をダウンロードする。**これは秘密で、1回しか落とせない。** 鍵のID（10文字）も控える。

## B. 置いて、入れる（ターミナルで行う）

リポジトリのフォルダで実行する。ファイルの名前とIDは、自分のものに替える。

1. 鍵が使えるか確かめ、「この鍵は使えます」と出たら、中継サーバーに置く。`tachyon`は、`tachyon.yml`に鍵の名前を書き足すので、最後に戻す。

   ```bash
   # Android
   node relay/check-keys.mjs android サービスアカウント.json
   tachyon compute env set gluon-relay-dev --target production --secret FCM_ACCOUNT --value - < サービスアカウント.json
   cp google-services.json android/

   # iPhone
   node relay/check-keys.mjs iphone AuthKey_鍵のID.p8 鍵のID チームID
   tachyon compute env set gluon-relay-dev --target production --secret APNS_KEY --value - < AuthKey_鍵のID.p8
   tachyon compute env set gluon-relay-dev --target production --secret APNS_KEY_ID --value 鍵のID
   tachyon compute env set gluon-relay-dev --target production --secret APNS_TEAM --value チームID

   # 両方: 配り直すと効く
   git checkout tachyon.yml
   tachyon compute builds trigger gluon-relay-dev
   ```

   済んだら、ダウンロードした鍵のファイルを消す。

2. Macのアプリを、中継サーバーの場所を付けて入れ替える。**次からも、付けないとスマホの機能が消える。**

   ```bash
   RELAY=https://gluon-relay-dev.txcloud.app DEVELOPMENT_TEAM=チームID apple/install.sh
   ```

3. スマホをケーブルでつなぎ、アプリを入れる。

   ```bash
   # Android（開発者向けオプションの「USBデバッグ」をオンにしておく）
   (cd android && ./gradlew installDebug)

   # iPhone（ロックを解除しておく。最初は「デベロッパモード」をオンにするよう求められる）
   IPHONE="iPhoneの名前" DEVELOPMENT_TEAM=チームID apple/phone.sh -allowProvisioningUpdates -allowProvisioningDeviceRegistration build
   ```

## C. 試す（Macとスマホで行う）

先に、Gluonにダミーの項目「Test」を作り、`vlt`を使えるようにしておく。確認は、ターミナルで次を実行すると出る。

```bash
vlt read "op://Gluon/Test/password"
```

1. **つなぐ。** Macの設定（⌘,）の「スマホ」→「スマホを追加…」。スマホのアプリでQRコードを読み、通知を許可し、最後にMacで本人を確かめる。設定にスマホの名前が出る。
2. **許可。** `vlt read`を実行する。Macとスマホの両方に、同じ文が出る。スマホで「許可」を押し、指か顔で答えると、ターミナルにダミーの値が出て、Macの確認は消える。
3. **断る。** もう一度実行し、スマホで「断る」。値は出ない。
4. **本人でない。** もう一度実行し、「許可」の後に、登録していない指か、ほかの人の顔で答える。値は出ない。
5. **ロック中。** Gluonをロックし、マスターパスワードで開き、もう一度ロックする。`vlt read`を実行し、スマホで許可すると、値が1回だけ出る。Gluonはロックされたまま。
6. **離れて使う。** スマホのWi-Fiを切り、携帯の回線で2を行う。
7. **通知（Aをした場合）。** スマホのアプリを閉じ、画面をロックして`vlt read`を実行する。「Macから確認が来ています」とだけ出て、項目の名前は出ない。開いて許可できる。
8. **指か顔を足す（最後に行う）。** スマホの設定で、指紋を1つ足すか、顔を登録し直す。その後は許可できず、つなぎ直すよう案内が出る。終わったら、スマホとMacの両方でつながりを消す。

## D. iPhoneで項目を使う（Bの3だけ済んでいればよい）

使うのはダミーの項目だけ。Macの「Test」に、サイト`https://github.com`とワンタイムコードの設定キー`JBSWY3DPEHPK3PXP`を足しておく。

1. **取り込む。** Macで「バックアップを作る…」。できたファイルをAirDropでiPhoneに送り、Gluonで開く。Macのマスターパスワードを入れると、項目が並ぶ。
2. **見る。** 項目を開き、表示、コピー、ワンタイムコードを試す。Macに出るコードと同じ。
3. **離れる。** ホーム画面に戻り、もう一度開く。顔か指を求められ、開く。アプリの一覧に中身は映らない。
4. **本人でない。** ほかの人の顔か、登録していない指で開く。開かない。
5. **自動入力。** 設定の「一般」→「自動入力とパスワード」でGluon Devをオンにする。Safariで`https://github.com/login`を開き、キーボードの上の鍵からGluonを選ぶ。顔か指の後に「Test」だけが出て、選ぶと入る。
6. **違うサイト。** `https://gitlab.com/users/sign_in`で同じことをする。何も出ない。
7. **再起動。** iPhoneを再起動し、アプリを開く。顔か指で開く。
8. **顔か指を登録し直す（最後に行う）。** その後は顔や指で開かず、パスワードを求められる。

## E. Androidで項目を使う（Bの3だけ済んでいればよい）

Macの「Test」は、Dの最初と同じに用意する。

1. **取り込む。** Macで「バックアップを作る…」。できたファイルをUSBケーブルなどでスマホに写し、アプリの「バックアップを選ぶ」で選ぶ。Macのマスターパスワードを入れると、項目が並ぶ。
2. Dの2から4と7を、同じに行う。
3. **自動入力。** アプリのメニューの「自動入力をオンにする」でGluon Devを選ぶ。Chromeの設定の自動入力でも、別のサービスを使うようにして、Chromeを開き直す。`https://github.com/login`の欄を押すと「Gluonから入力」が出る。押して、指か顔の後に「Test」を選ぶと入る。
4. **違うサイト。** `https://gitlab.com/users/sign_in`で同じことをする。使える項目がないと出る。続けて、GitHubのアプリなど、ブラウザ以外のアプリのログイン欄でも試す。項目を選ぶと、サイトがそのアプリを認めていれば入り、認めていなければ理由が出る。
5. **パスキー（Android 14から）。** 先に、MacのSafariで`https://webauthn.io`を開き、Gluonにパスキーを作ってから、1をやり直す。スマホのChromeで同じページを開き、「Authenticate」を押す。「Gluonで選ぶ」を選ぶと、指か顔の後にログインできる。
6. **指か顔を足す（最後に行う）。** その後は指や顔で開かず、パスワードを求められる。

## F. Macと同期する（試作。試すときはダミーだけ）

DとEの取り込みの代わりになる。Macでの変更が、アプリを開いている間に自動で届く。

1. **用意する。** Macとスマホの両方を、2つのサーバーの場所を付けて入れ直す。**次からも、付けないと同期の画面が消える。** ダミーでない項目が入っているMacでは行わない。

   ```bash
   export RELAY=https://gluon-relay-dev.txcloud.app SYNC=https://gluon-sync-dev.txcloud.app
   DEVELOPMENT_TEAM=チームID apple/install.sh
   (cd android && ./gradlew installDebug)
   IPHONE="iPhoneの名前" DEVELOPMENT_TEAM=チームID apple/phone.sh
   ```

2. **つなぐ。** Macの設定の「端末」で「同期を始める」を押し、本人を確認すると、QRコードが出る（もう始めているときは「端末を追加…」）。スマホのアプリの「MacのQRコードを読み取る」で読み、Macと同じマスターパスワードを入れる（違うと、入れ直すように言われる）。コードは5分で切れるので、切れたらMacで出し直す。
3. **数字を比べる。** 両方に同じ6桁が出る。スマホで「同じです」を押し、Macでも確かめて本人を確認する。少し待つと、Macの項目がスマホに並ぶ。続けてMacが、このMacからの確認にもスマホで答えるかを聞く。「答えられるようにする」を押して本人を確認すると、Cの「つなぐ」は要らない（指か顔を登録したスマホで、Macにほかのスマホがまだないときだけ聞く）。Androidでは、QRコードを読んだ後に、指か顔をもう一度求められることがある。
4. **変更が届く。** Macで項目を1つ足す。スマホのアプリを開いたままにすると、1分ほどで出る。
5. **スマホで変える。** 一覧の「＋」（Androidは「追加」）で項目を足し、項目の「編集」で変え、いちばん下の「ごみ箱に入れる」でごみ箱に入れて、ごみ箱から元に戻す。Macに届くことを確かめる。編集の途中でほかのアプリに移り、戻ってロックを外すと、入力した内容が残っている（10分まで）。
6. **整理する。** 項目を開き、お気に入り（iPhoneは右上の星）、「タグ」、「アーカイブに移す」を使う。Macにも同じに出ることと、アーカイブした項目が自動入力の候補に出ないことを確かめる。パスワードを変えた項目では、「前のパスワード」が見られる。
7. **Secret Keyで始める。** Macの設定の「端末」で、Secret Keyの「作る…」を押し、マスターパスワードを入れてPDFを保存する。「使えます」に変わるまで、少し待つ。スマホのアプリから保管庫を外し、最初の画面の「Secret Keyで始める」を選ぶ。PDFのQRコードを読み、マスターパスワードを入れる。Macに触らずに項目が並び、Macに「新しい端末が加わりました」と出る。先に違うパスワードを入れると、断られる（1時間に10回まで）。
8. **ほかの人と共有する（もう1人、別のMacかiPhoneが要る）。** iPhoneでは、メニューの「Macと同期する」→「相手を追加」。片方が「コードを出す」、もう片方が「相手のコードを読む」（Macなら設定の「端末」の「コードを入力…」）。Androidはコードを出せないので、「Macと同期する」の「相手のコードを読み取る」で、相手のコードを読む。両方で同じ6桁を確かめ、名前を付けて「同じです」を押すと、顔か指を求められる。相手も確かめたら、項目を開いて「共有…」で渡す。相手がGluonを開いていると届く。「取り消す」を押すと、相手の手元の写しは残るが、その後の変更は届かない。
9. **新しいアカウントを作る。** 試してよいサイトで、スマホのブラウザから登録する。「保存しますか」と聞かれたらGluonで保存し、指か顔で答える。アプリを開かなくても、少し待つとMacに並ぶ。iPhoneはiOS 26.2からで、パスワードの欄では強いパスワードも勧められる。もう一度同じサイトで違うパスワードを使うと、どの項目を置き換えるかを聞かれる。
10. **パスキーを作る。** スマホで`https://webauthn.io`を開き、名前を入れて「Register」を押し、Gluonを選ぶ。「Authenticate」でログインでき、Macにも同じ項目が並ぶ（AndroidはAndroid 14から）。
11. **カードと住所。** ダミーのカードと住所を作っておく。Androidでは、Chromeの支払いや届け先の欄を押して「Gluonから入力」を選ぶ。行き先のサイトが出て、選ぶと欄がまとめて埋まる。iPhoneでは、欄を長押しして「自動入力」→「パスワード」からGluonを選び、番号や住所を1つずつ入れる。
12. **外す。** Macの設定の「端末」で、スマホを外す。スマホの項目は残るが、その後の変更は届かない。
