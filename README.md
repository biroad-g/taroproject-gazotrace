# 画像トレース

角度の違う写真や絵（名刺・書類・お軸など）を重ねて、同じものかどうかを確かめる Flutter アプリです。

- **自動照合（メイン機能）**: 写真を読み込むと、明暗パターンの直接照合（ECC / ガウス・ニュートン法・ピラミッド探索）で、傾き・拡大縮小・遠近のずれを自動で合わせます。指で四隅を動かす必要はありません
- **まっすぐ比較**: 2枚の写真を両方とも同じ長方形に補正し、角度が違っていても平面で比較します
- **四隅 手動ON（遠近補正）**: どうしても自動で合わないときだけ、四隅をドラッグして手で微調整します
- **紙の四隅の自動検出**: 白い紙の四隅を自動検出し、自動照合の初期値として使います（失敗時は画面全体の四隅にフォールバック）
- **一致率表示**: 照明ムラとコントラスト差を消した帯域通過画像（DoG）どうしの正規化相互相関で 0〜100% を表示。紙の内側だけを比べて机や影の影響を除く。85%以上=同じもの / 60%以上=だいたい同じ / 35%以上=似ている部分あり
- **操作**: ピンチで拡大縮小、ドラッグで移動、回転、左右反転、不透明度スライダー、方眼グリッド、長押しで下の画像だけ表示
- **指紋認証ロック**: 起動時と復帰時に指紋／顔認証で保護（設定で ON/OFF 可）
- **対応**: Android（署名付き APK）／ iOS（要 Mac + Xcode）／ Web

## バージョン

1.5.0 (versionCode 8) — 同じ名刺を「拡大して撮った写真」でも同じものと判定できるようにする

- **拡大率に帯域を合わせる**: 一致率は DoG（帯域通過）画像どうしの相関で測るが、
  その帯域幅を固定すると、3 倍に拡大して撮った写真では線の太さが 3 倍食い違ってしまう。
  ホモグラフィのヤコビ行列式（`_scaleOf`）から拡大率を求め、重ね画像側の帯域を同じだけ太くする。
  これで拡大写真の一致率が 47.8% → 91.5% に上がる
- **特徴点での照合を追加**（`lib/utils/feature_match.dart`）: 紙の四隅は拡大すると画面の外に消えるが、
  文字の角や線の交差は必ず写っている。位置不変な角点を拾い、拡大率に依らない正規化パッチで比べて
  RANSAC で射影変換を当てはめる（名刺2枚組では 46 点が一致）
- **拡大率×向き×位置の総当たり探索**（`_searchByScaleAndAngle`）: 拡大写真・角が画面外の写真では
  四隅が当てにならないので、拡大率と回転角、位置ずれを粗く総当たりして候補を出し、解像度を上げながら詰める
- **併走して高スコア採用**: 上の探索結果と、従来の四隅ベースの結果を同じ評価関数で比べて高い方を採用する
- 名刺の内側だけを比較するマスクを強化し、名刺の外側（地紋・影）の影響を排除
- 拡大写真は基準画像のごく一部（約11%）にしか対応しないため、`MatchScore.reliable` の下限を 0.15 → 0.06 に
- 検証: 名刺2枚組 95.6%（従来 88.6%）、同じ名刺の拡大写真 91.5%（従来 47.8% で「別のもの」）

1.4.0 (versionCode 7) — 実写真での照合精度を改善（四隅検出の高精度化＋一致率そのものを最大化する詰め）

- 四隅検出: 凸包で得た四隅を「辺の直線当てはめ」で求め直す `_refineQuadByEdges` を追加。
  角の丸まりによる 3% 前後のズレを 0.3% 程度に抑え、照合の初期値を正しくする
- 照合の詰め: 二乗誤差の最小化（ガウス・ニュートン／ECC）から、
  **一致率（正規化相互相関）そのものを最大化**する方式（`_refineByNccDog`）に変更。
  二乗誤差方式では明るさのレベル合わせに引っぱられて一致率が落ちることがあった
- 高い方の解を必ず採用するので、詰めの段階で数値が悪化しない
- 実写真2枚（影のかかった名刺）での検証: 17% → 88.6%

## ディレクトリ構成

| パス | 内容 |
| --- | --- |
| `lib/` | アプリ本体（Dart） |
| `lib/utils/perspective.dart` | 射影変換（ホモグラフィ）の数値計算 |
| `lib/utils/card_detect.dart` | 名刺の四隅の自動検出（局所コントラスト＋凸包＋辺の直線当てはめ） |
| `lib/utils/feature_match.dart` | 文字・絵の特徴点による照合（角点検出＋正規化パッチ＋RANSAC） |
| `lib/utils/auto_align.dart` | 自動照合（DoG 帯域通過画像で一致率を最大化する画像レジストレーション）と一致率の計算・拡大率に応じた帯域調整 |
| `lib/screens/compare_screen.dart` | 比較画面 |
| `lib/services/` | 指紋認証・設定 |
| `assets/samples/` | 名刺・観音様のサンプル画像 |
| `store/` | ストア用サムネイル2枚、アイコン提案3案 |
| `web_release/` | Web 公開用のビルド出力（Vercel がそのまま配信） |
| `vercel.json` | Vercel の配信設定（キャッシュヘッダー） |

## Web サイトの公開（Vercel）

`web_release/` にビルド済みの Web 出力を同梱しているので、Vercel 側でビルドは不要です。

1. [Vercel](https://vercel.com/) にログイン → **Add New…** → **Project**
2. **Import Git Repository** から `biroad-g/taroproject-gazotrace` を選択
3. 設定は自動で読み込まれます（`vercel.json` により outputDirectory は `web_release`、Framework は None）
4. **Deploy** を押すだけ

公開後の URL は `https://<プロジェクト名>.vercel.app` になります。

### Web ビルドを更新する場合

```bash
flutter build web --release --pwa-strategy=none \
  --dart-define=flutter.inspector.structuredErrors=false
rm -rf web_release && cp -r build/web web_release
# サービスワーカーを自己解除版に置き換え（下記「注意」参照）
git add web_release && git commit -m "Update web build" && git push
```

Vercel に push すると自動で再デプロイされます。

### 注意（サービスワーカー）

`--pwa-strategy=none` でビルドすると `flutter_service_worker.js` が**空ファイル**として出力されます。
そのまま配信すると、以前のバージョンをキャッシュしたブラウザに古い画面が残り続けます。
`web_release/flutter_service_worker.js` はキャッシュを消して自己解除するスクリプトに差し替えてあり、
`vercel.json` でこのファイルと `index.html` に `no-cache` ヘッダーを付けています。

## Android のビルド

```bash
flutter build apk --release
# 出力: build/app/outputs/flutter-apk/app-release.apk
```

署名は `android/key.properties` と `android/release-key.jks` を使用します。
**どちらも `.gitignore` で除外済み**です（リポジトリには含まれません）。

## iOS のビルド

macOS + Xcode が必要です。

```bash
flutter build ios
```

`ios/Runner/Info.plist` に写真・カメラ・Face ID の利用目的、縦向き固定、表示名「画像トレース」を設定済みです。
