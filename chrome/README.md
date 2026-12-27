# Chromeへの入力

拡張（`extension/`）がボタンを出し、押されたときだけ、Chromeが起動する小さなプログラム（`apple/ChromeHost`）を通してGluonの常駐に頼む。項目を選ぶのも、本人を確かめるのもGluonの常駐。

普段のChromeでは、まだ一度も試していない。

## 使うには

1. 署名したアプリを「アプリケーション」フォルダに置き、画面の案内のとおりに保管庫とダミーの項目を作る。
2. Chromeで`chrome://extensions`を開き、「デベロッパー モード」をオンにして、「パッケージ化されていない拡張機能を読み込む」で`chrome/extension`を選ぶ。IDが`pncglncehonaijjdkgdmelnngjejmcgk`になることを見る。
3. Gluonの設定（⌘,）の「ブラウザ」で「登録する」を押し、Chromeを開き直す。

ログイン欄を選ぶとボタンが出る。0.5秒ほどで文字が濃くなり、それから押せる。

## Chromeへの登録

Chromeは、次のファイルがあるときだけ、このプログラムを起動する。

- 場所: `~/Library/Application Support/Google/Chrome/NativeMessagingHosts/com.quantum_box.gluon_dev.json`
- 中身（`path`は、置き場所が決まったアプリの中の絶対パス）:

```json
{
  "allowed_origins" : [
    "chrome-extension://pncglncehonaijjdkgdmelnngjejmcgk/"
  ],
  "description" : "Gluon Dev",
  "name" : "com.quantum_box.gluon_dev",
  "path" : "/Applications/Gluon.app/Contents/Helpers/gluon-chrome-host",
  "type" : "stdio"
}
```

書くのは**アプリの画面**だけで、持ち主が「登録する」を押したときに限る。Gluonの常駐と`gluon-chrome-host`は書かない。押す前に、場所と中身を設定の画面で見られる。「登録を消す」は、このファイルだけを消す。アプリの場所を変えたら、もう一度押す。

## 分かっていて残していること

- 欄が見えているかの確認は、手がかりにすぎない。画像、模様、重ねた薄い覆い、フィルター、マスク、切り抜きは見分けるが、背景と同じ色の欄など、ほかの隠し方はある。効果を重ねたページでは、見えている欄にも入力しないことがある。
- ページは、ボタンが出たことには気づける。文は読めず、大きさも同じなので、「合う項目がある」「ロック中」「Gluonを開いて」の区別はつかない。
- 別のサブドメインへ送るログイン画面には、ボタンを出さない。

## テスト

`node --test chrome/test/*.test.mjs`

MacのSwiftと、Playwrightの試験用Chromiumを使う。普段のChromeと、その設定には触らない。
