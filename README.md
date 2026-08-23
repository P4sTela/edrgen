# edrgen

macOS 用の HDR Test Pattern Generator。DisplayCAL から Resolve XML プロトコルでパッチ指示を受け、EDR（Extended Dynamic Range）パッチを画面に表示する。

Windows 用 [dogegen](https://github.com/ledoge/dogegen) の macOS 版に相当するが、当面は **DisplayCAL 互換のみ**にスコープを絞っている。

## 動作要件

- macOS 14 (Sonoma) 以降
- Swift 5.9 以降（Xcode 15+ 同梱の swiftc で可）
- HDR / EDR 対応ディスプレイ（MacBook Pro XDR, Pro Display XDR, Studio Display, 外部 HDR モニタなど）

## ビルドと実行

```sh
swift build -c release
.build/release/edrgen
```

または開発時は：

```sh
swift run edrgen
```

起動するとウィンドウが 1 枚開き、stdin でコマンド入力待ちになる。

## DisplayCAL との接続手順

1. DisplayCAL を起動し、Display ドロップダウンで **「Resolve」** を選択
2. **"Override minimum display update delay"** を無効化
3. （推奨）Measurement area の **"Black background"** を有効化
4. キャリブレーションまたはプロファイリングを開始
5. DisplayCAL に `Waiting for connection on IP:PORT` と表示される
6. edrgen の stdin に以下を入力：
   ```
   resolve_hdr 192.168.1.23
   ```
   （ローカルなら IP 省略可：`resolve_hdr`）

これで DisplayCAL ↔ edrgen が接続され、edrgen のウィンドウにパッチが描画される。

> **HDR モードに macOS を切り替えること** — システム設定 → ディスプレイ → カラープロファイル等で HDR ビデオを許可。内蔵 XDR ディスプレイなら EDR は常時オン。

## CLI コマンド

| コマンド | 動作 |
|---|---|
| `resolve_hdr [host[:port]]` | HDR モードで DisplayCAL に TCP 接続（デフォルト `127.0.0.1:20002`） |
| `resolve_sdr [host[:port]]` | SDR モードで接続 |
| `maxcll <nits> [<minNits>]` | HDR 静的メタデータ（MaxCLL）を設定。`-1` でクリア |
| `disconnect` | 接続を切断、画面をクリア |
| `fullscreen` | フルスクリーン切り替え |
| `quit` / `exit` | 終了 |

### MaxCLL について

外部 HDR ディスプレイは静的メタデータ（MaxCLL = Maximum Content Light Level）を見て**トーンマッピングを切り替える**ことが多い。較正用途では：

- ディスプレイのピーク輝度を調べておく（例：1000 nits）
- 接続前に `maxcll 1000` を入力してから `resolve_hdr` で接続
- ディスプレイが「1000 nits までの素信号」と認識し、原則トーンマッピングなしで表示する

`maxcll` を設定しない場合、macOS は自動でメタデータを生成するためディスプレイ依存の挙動になる。較正の再現性が要るなら明示的に設定すること。

> 内蔵 XDR ディスプレイ（MacBook Pro 等）では HDMI/DP の静的メタデータ経路が無いため、`maxcll` の指定はほぼ無視される（コンポジタが直接マッピング）。

## アーキテクチャ

```
┌─────────────────┐    TCP :20002    ┌──────────────┐
│  DisplayCAL     │ ──────────────>  │   edrgen     │
│  (server)       │   length-prefixed│  (client)    │
│                 │   XML pattern    │              │
└─────────────────┘                  └──────┬───────┘
                                            │
                                  ┌─────────┴─────────┐
                                  │  Resolve XML パース│
                                  │  PQ / sRGB EOTF   │
                                  │  CAMetalLayer     │
                                  │  (RGBA16Float +   │
                                  │   ELP3 + EDR)     │
                                  └───────────────────┘
```

### 主要ファイル

- [Sources/edrgen/main.swift](Sources/edrgen/main.swift) — エントリポイント、AppDelegate、stdin CLI
- [Sources/edrgen/Renderer.swift](Sources/edrgen/Renderer.swift) — `CAMetalLayer` セットアップ、Metal 描画、PQ/sRGB EOTF
- [Sources/edrgen/ResolveClient.swift](Sources/edrgen/ResolveClient.swift) — `Network.framework` TCP クライアント、Resolve XML パース
- [docs/design.md](docs/design.md) — プロトコル仕様の調査メモ

### Resolve プロトコル要点

- TCP ポート 20002、edrgen がクライアント、DisplayCAL がサーバー
- ワイヤフォーマット: `[uint32 BE: len][UTF-8 XML payload (len bytes)]`
- DisplayCAL は 1 測定につき 2 メッセージを連続送信（LS 8bit / CM 10bit）。両方を受信し、後発の CM を採用すれば bit 深度情報が確実
- 詳細は [docs/design.md](docs/design.md) 参照

### HDR の値変換

- HDR モード: 受信コード値 → 0..1 正規化 → **PQ ST.2084 EOTF** → cd/m² → ÷100 で EDR リニア値（SDR ホワイト = EDR 1.0）
- SDR モード: 受信コード値 → 0..1 正規化 → **sRGB EOTF** → リニア [0..1]
- レンダリングターゲット: `CAMetalLayer` (`pixelFormat = .rgba16Float`, `colorspace = extendedLinearDisplayP3`)

## 既知の未実装

- `mode` コマンド（手動ビット深度切り替え）
- 中央 N% 窓上書き（`resolve_hdr <ip> 10` の第 2 引数）
- PLUGE / BT.2111-2 カラーバー / グラデーション系の組み込みパターン
- HCFR PGenerator UDP プロトコル
- Calman / ColourSpace / Lightspace 拡張 XML 互換

## 参考

- [ledoge/dogegen](https://github.com/ledoge/dogegen) — Windows 版のリファレンス実装
- [eoyilmaz/displaycal-py3](https://github.com/eoyilmaz/displaycal-py3) — DisplayCAL Python 3 公式フォーク（プロトコルの一次資料は `DisplayCAL/patterngenerators.py`）
- ITU-R BT.2100 — PQ / HLG HDR 仕様
- SMPTE ST 2084 — PQ EOTF 定義

## ライセンス

MIT License。詳細は [LICENSE](LICENSE) を参照。
