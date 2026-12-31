# Chromeウェブストアで配る

まだ登録も提出もしていない。**提出の前に、持ち主が決める。**

## 1. IDを決める

IDはストアが付ける。アプリは決まったIDの拡張しか受け付けないので、公開の前にアプリに書く。

1. [開発者の登録](https://developer.chrome.com/docs/webstore/register)をする。登録料が一度だけかかる。使うメールアドレスは、後から変えられない。
2. `node chrome/store.mjs`で`chrome/build/Gluon-Chrome-版.zip`を作る。中身は`extension/`と同じで、聞く相手だけが配布版のGluonになり、`key`がない。
3. ダッシュボードでzipを上げる。**公開はしない。** 「Package」のタブに、IDと公開鍵が出る（[Chromeの説明](https://developer.chrome.com/docs/extensions/reference/manifest/key)）。
4. IDを、配布版の値として`apple/edition.sh`の`gluon_extension`と`apple/Core/Edition.swift`の`chromeExtension`に書く。今は1つの値を2つの版で使っているので、版ごとに分ける。
5. 設定の「ブラウザ」の手順を、配布版では、ストアのページを開くボタンに替える。アプリの中の拡張は、配布版から外す。

## 2. 出す順番

アプリを先に配る。拡張だけでは何もできない。その後も、番号（`talk`）を上げるときは、アプリの更新を先に出す。先に拡張が新しくなると、アプリを更新するまで入力できない。

## 3. 書くこと

[載せる情報](https://developer.chrome.com/docs/webstore/cws-dashboard-listing)と[プライバシー](https://developer.chrome.com/docs/webstore/cws-dashboard-privacy)の欄に使う案。

| 欄 | 案 |
| --- | --- |
| 単一の用途 | Fills in passwords, one-time codes, cards and addresses, and saves passwords, with the Gluon app on the same Mac, when the user presses a button of the extension and approves it in the app. |
| `nativeMessaging`の理由 | The passwords are only in the Gluon app. This is how the extension asks the app for the one item that the user approved. |
| `storage`の理由 | It keeps the list of sites on which the user turned the buttons off. No passwords and no other browsing data are stored. |
| `contextMenus`の理由 | The menu of the toolbar button has one entry, which turns the buttons on the current site off and on. |
| 全部のhttpsのページで動く理由 | Login, card and address fields can be on any site. The script looks for such a field, shows a button beside it, and fills it in after the user has approved. It offers to save a password that the user typed to log in. It does not read other content of the page and sends nothing over the network. |
| リモートのコード | 使わない。 |
| 扱うデータ | 「認証情報」「財務情報」「個人を特定できる情報」。パスワード、確認コード、カード、住所が、アプリからページの欄へ、保存を押したときは欄からアプリへ、このMacの中だけで通る。開発者にも、ほかの誰にも送らない。 |

必ず要る画像は、128×128のアイコン（`extension/icons/128.png`）と、1280×800か640×400の画面の写真を1枚以上。

まだないもの:

- プライバシーポリシーのページ。公開された場所に要る。
- 画面の写真。実機のChromeで、ダミーの項目を使って撮る。
- 審査する人への説明。拡張だけでは何も起きないので、配布版のアプリの入手先と、試し方を書く。
- 名前。`_locales`の名前には「試作版」と付いている。外すのは、暗号の専門家の確認が済んでから。
