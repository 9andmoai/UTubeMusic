# UTube Music

Build an offline library of music and podcasts on iPhone. Send a playlist to Apple Watch for a run without your phone.

[日本語](#日本語) · [Build 0.4.9](https://github.com/iwamoto0414yuuki-droid/UTubeMusic/actions/workflows/ios.yml) · [License](LICENSE)

## Listen on iPhone or Apple Watch

| On iPhone | On Apple Watch |
| --- | --- |
| Find artists and podcast shows, then follow them in Library. | Listen to transferred tracks and episodes offline. |
| Save favorites, organize playlists and download missing tracks in bulk. | Play a playlist in order or shuffle it. |
| Edit a transferred playlist and check sync progress. | Receive the new order and missing tracks when the devices sync. |

## Get started

1. Fork this repository. In **Actions**, run the [iOS workflow](.github/workflows/ios.yml) on main. Download the **UTubeMusic-0.4.9-SideStore** artifact.
2. For iPhone alone, install **UTubeMusic-0.4.9-unsigned.ipa**. For both devices, install **UTubeMusic-0.4.9-Watch-unsigned.ipa** using the [Watch-enabled SideStore build](https://github.com/iwamoto0414yuuki-droid/Fairway#installing-on-apple-watch).
3. Open a track or episode menu or a playlist on iPhone. Choose the Apple Watch download option and wait for the transfer to finish before going offline.

Removing a track from a playlist leaves its audio on the watch. Check Downloads on the watch to see what is available offline.

This independent project is unaffiliated with YouTube, YouTube Music or Spotify. Only save content you have permission to download.

---

## 日本語

音楽やポッドキャストをiPhoneに保存して、オフラインで楽しめるアプリです。プレイリストをApple Watchに転送すれば、iPhoneを置いて出かけられます。

### 0.4.9 の導入手順

1. リポジトリをフォークし、Actionsで main の[iOSビルド](.github/workflows/ios.yml)を実行します。成果物 **UTubeMusic-0.4.9-SideStore** を取得します。
2. iPhoneだけなら **UTubeMusic-0.4.9-unsigned.ipa**、Watchも使う場合は[Watch対応SideStore](https://github.com/iwamoto0414yuuki-droid/Fairway#日本語)で **UTubeMusic-0.4.9-Watch-unsigned.ipa** を導入します。
3. 曲やエピソードの「…」またはプレイリストから「Apple Watchにダウンロード」を選びます。転送状況を確認し、完了後にWatchで順番再生やシャッフル再生を楽しめます。

iPhoneで転送済みのリストを編集すると、曲順と未保存の追加曲が同期されます。リストから外した曲の音声はWatchに残ります。

[過去の変更履歴・バックアップ・検証記録](HISTORY.ja.md) · [旧版の導入メモ](INSTALL_IPHONE.md)

YouTube・YouTube Music・Spotifyの公式アプリではありません。保存が許可されたコンテンツに限って利用してください。
