# UTube Music

音楽やポッドキャストをiPhoneに保存して、電波のないところでも聴けるアプリです。Apple Watchに送れば、iPhoneを置いたまま出かけても聴けます。
App Storeにはないので、SideStoreを使って、無料のApple Accountで入れます。

[English](#english)

> [!NOTE]
> 個人が作った非公式のアプリです。YouTube・YouTube Music・Spotifyとは関係ありません。保存する権利や許可のあるコンテンツだけに使ってください。

<p>
  <img src="docs/images/home.png" alt="ホーム画面" width="190">
  <img src="docs/images/search.png" alt="検索画面" width="190">
  <img src="docs/images/playlist.png" alt="プレイリスト画面。Apple Watchにダウンロードのボタンがある" width="190">
  <img src="docs/images/player.png" alt="再生画面" width="190">
  <img src="docs/images/talk.png" alt="ラジオ画面。ラジオ局とライブ配信の入口が並ぶ" width="190">
</p>

## どれを使うか

| やりたいこと | ダウンロードするファイル | 入れるのに使うもの |
| --- | --- | --- |
| **iPhoneだけで聴く** | [UTubeMusic-0.7.0-unsigned.ipa](https://github.com/9andmoai/UTubeMusic/releases/download/v0.7.0/UTubeMusic-0.7.0-unsigned.ipa) | [普通のSideStore](https://docs.sidestore.io/docs/installation/install) |
| **Apple Watchでも聴く** | [UTubeMusic-0.7.0-Watch-unsigned.ipa](https://github.com/9andmoai/UTubeMusic/releases/download/v0.7.0/UTubeMusic-0.7.0-Watch-unsigned.ipa) | [SideStore（Watch対応版）](https://github.com/9andmoai/Fairway#入れ方) |

変更点とハッシュ値は[0.7.0のRelease](https://github.com/9andmoai/UTubeMusic/releases/tag/v0.7.0)にあります。

## 入れ方

### はじめて入れる

1. **SideStoreを入れる。** 上の表の「入れるのに使うもの」を、リンク先の手順で入れます。
2. **アプリをダウンロードする。** iPhoneで、上の表のファイル（IPA）を1つダウンロードします。
3. **iPhoneに入れる。** SideStoreの「My Apps」→「＋」で、ダウンロードしたIPAを選びます。
4. **7日以内にRefreshする。** 無料アカウントの署名は7日で切れます。「My Apps」でRefreshすると延長できます。

### すでに使っている

新しいIPAをダウンロードし、「My Apps」→「＋」で今のアプリに上書きします。アプリを削除しなければ、曲とプレイリストは残ります。

### Apple Watchで聴く

1. iPhoneで、曲やエピソードの「…」かプレイリストを開き、「Apple Watchにダウンロード」を選びます。
2. 転送が終わったら、Watchだけで再生できます。プレイリストは順番再生とシャッフルを選べます。

送ったプレイリストをiPhoneで編集すると、曲順と足した曲がWatchにも反映されます。

## できること

- 曲・アルバム・プレイリスト・アーティストを探して、そのまま再生する
- ラジオ局、ライブ配信、対談や落語などの動画、ポッドキャストを、「ラジオ」タブで聴く。聴いていた音楽には、ボタン1つで戻れる
- 曲を保存して、オフラインで聴く。プレイリストの一括ダウンロードもできる
- お気に入りとプレイリストを作り、アーティスト・番組・チャンネル・ラジオ局をフォローする
- 再生に合わせて動く歌詞を見る（歌詞がある曲だけ）
- 冒頭の無音を飛ばす、曲ごとの音量の差を抑える

## 困ったとき

| 症状 | 対処 |
| --- | --- |
| 曲を取得できない | YouTube側の仕様や制限で失敗することがあります。ログインが必要なものには対応していません。ライブ配信は聴けますが、保存はできません |
| 聴きたいラジオ局が見つからない | TBSラジオやニッポン放送などの大手は、ほかのアプリに生放送を出していないので聴けません。番組名で「ポッドキャスト」を探すと、見つかることがあります |
| アプリが期限切れで開かない | 削除せずに、SideStoreの「My Apps」でRefreshします |
| Watchに入らない | [Fairwayの「困ったとき」](https://github.com/9andmoai/Fairway#困ったとき)と同じ方法で直します |
| リストから外した曲がWatchに残る | そういう作りです。Watchの「ダウンロード」で確認できます |
| 曲をバックアップしたい | 「ファイル」アプリ →「このiPhone内」→「UTube Music」の `UTubeMusic` フォルダをコピーします |

## 動作環境

iOS 17以降のiPhoneと、watchOS 10以降のApple Watchです。画面は日本語です。
0.7.0はiPhoneシミュレーターでの自動テストに通っています。iPhoneとApple Watchの実機では、まだ確かめていません。ラジオ局・ライブ配信・長い曲の再生も、実際のiPhoneではまだ試していません。

## 開発者向け

- 自分でビルドする：リポジトリをForkし、「Actions」の「Build personal iPhone app」（[ios.yml](.github/workflows/ios.yml)）を手動で実行します。15分ほどで終わり、IPAは「Artifacts」に1日だけ残ります。公開リポジトリでだけ動きます
- 画面はSwiftUI（[Sources](Sources)、[Watch](Watch)）、曲の検索と取得はPython（[Python](Python)）です
- ラジオ局の一覧は [stations.json](Sources/stations.json) と、公開の放送局データベース [Radio Browser](https://www.radio-browser.info/) です
- 直したことと、これからの目標：[docs/ROADMAP.md](docs/ROADMAP.md)
- 過去の変更・検証の記録：[docs/old](docs/old/README.md)
- [ライセンス（MIT）](LICENSE) · [使っているソフトのライセンス](THIRD_PARTY_BASE.txt)

---

## English

UTube Music saves music and podcasts on your iPhone for offline listening, and sends them to Apple Watch so you can leave the phone at home. It is not on the App Store: you install it with SideStore and a free Apple Account. The UI is in Japanese. The 「ラジオ」 tab plays radio stations, live broadcasts, talks and podcasts, apart from your music.

This is an unofficial personal project, not affiliated with YouTube, YouTube Music or Spotify. Only save content you have the right or permission to download.

### Which file to use

| You want | Download | Installer |
| --- | --- | --- |
| **iPhone only** | [UTubeMusic-0.7.0-unsigned.ipa](https://github.com/9andmoai/UTubeMusic/releases/download/v0.7.0/UTubeMusic-0.7.0-unsigned.ipa) | [Regular SideStore](https://docs.sidestore.io/docs/installation/install) |
| **iPhone + Apple Watch** | [UTubeMusic-0.7.0-Watch-unsigned.ipa](https://github.com/9andmoai/UTubeMusic/releases/download/v0.7.0/UTubeMusic-0.7.0-Watch-unsigned.ipa) | [Watch-enabled SideStore](https://github.com/9andmoai/Fairway#first-install) |

### Install

1. Install the SideStore listed in the table.
2. On your iPhone, download one IPA from the table.
3. In SideStore, open My Apps → + and choose the IPA.
4. Refresh it in My Apps within 7 days. To update later, install the newer IPA over the current app. Do not delete the app, or your library is lost.

You can also build the IPA yourself: fork this repository and run **Build personal iPhone app** in Actions. The artifact expires after 1 day.

To listen on Apple Watch, open the "…" menu of a track or episode, or a playlist, and choose 「Apple Watchにダウンロード」. Once the transfer finishes, the Watch plays it without the iPhone.

Requires iOS 17 or later, and watchOS 10 or later for the Watch app. Version 0.7.0 passes the automated tests on the iPhone simulator; it has not been checked on a real iPhone or Apple Watch yet. Licensed under [MIT](LICENSE).
