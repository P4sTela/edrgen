# edrgen — macOS HDR TPG 設計

## 何を作るか

DisplayCAL から Resolve XML プロトコルでパッチ指示を受け、EDR（HDR）パッチを macOS ディスプレイに表示する Test Pattern Generator。
Windows 用 [dogegen](https://github.com/ledoge/dogegen) と同じ役割の macOS 版だが、**当面は DisplayCAL 互換のみに絞る**（Calman / ColourSpace / HCFR / dogegen 拡張 XML は対応外）。

## 技術スタック

### 言語: Swift

理由: Metal/EDR API へのアクセスがネイティブで、AppKit/Network.framework との親和性が高い。

### 主要 API

- `CAMetalLayer`
  - `wantsExtendedDynamicRangeContent = true`
  - `colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)`
  - `pixelFormat = .rgba16Float`
- `NSWindow` / `NSScreen.maximumExtendedDynamicRangeColorComponentValue` で headroom 取得
- `Network.framework`（`NWConnection`）で TCP クライアント

## Resolve プロトコル（DisplayCAL py3 + dogegen 実装から確定）

### 役割

- **edrgen 側**: TCP クライアント（`connect()`）
- **DisplayCAL 側**: TCP サーバー（`socket.bind()` + `listen()`）
- ポート: `20002`（`RESOLVE_DEFAULT_PORT`、変更可）

ソース: [`displaycal-py3/DisplayCAL/patterngenerators.py`](https://github.com/eoyilmaz/displaycal-py3/blob/master/DisplayCAL/patterngenerators.py) の
`GenTCPSockPatternGeneratorServer` / `ResolveLSPatternGeneratorServer` / `ResolveCMPatternGeneratorServer`。

### ワイヤフォーマット

```
+--------+----------------------------+
| len(4) |  XML payload (len bytes)   |
+--------+----------------------------+
```

- 先頭 4 バイト: `struct.pack(">I", len(xml))` = **unsigned 32bit big-endian** の XML バイト長
- 続いて XML 本体（UTF-8、NUL 終端なし）
- `len <= 0` または切断でセッション終了

### 重要: 1 更新につき 2 メッセージが連続送信される

`GenTCPSockPatternGeneratorServer.send()` は LS 形式と CM 形式を**連続して送信**する。
TPG はどちらの形式でも解釈できる必要があるが、同じ色情報が 8bit / 10bit で 2 回届くことになるため、
通常は **CM 形式（後発・10bit・`bits` 属性付き）を採用**するのがよい。

### XML 種別

#### LS 形式（`ResolveLSPatternGeneratorServer`、デフォルト 8bit）

```xml
<?xml version="1.0" encoding="UTF-8" ?><calibration><shapes>
  <rectangle>
    <color red="R" green="G" blue="B" />
    <geometry x="X" y="Y" cx="W" cy="H" />
  </rectangle>
</shapes></calibration>
```

- `<color>` に `bits` 属性は **付かない**（受信側は 8 を仮定）
- `<background>` は無く、`<rectangle>` 内のパッチのみ

#### CM 形式（`ResolveCMPatternGeneratorServer`、デフォルト 10bit）

```xml
<?xml version="1.0" encoding="utf-8"?><calibration>
  <color red="R" green="G" blue="B" bits="N"/>
  <background red="R" green="G" blue="B" bits="N"/>
  <geometry x="X" y="Y" cx="W" cy="H"/>
</calibration>
```

- `<color>` / `<background>` 双方に `bits` 属性あり（通常 10）
- フラット構造（`<shapes>` も `<rectangle>` も無い）

### 属性詳細

- 色: `red`, `green`, `blue` — 0〜(2^bits - 1) の整数
  - HDR モードでは PQ BT.2100 エンコード後のコード値
  - SDR モードでは BT.709 sRGB ガンマのコード値
- `bits`: 8 または 10（LS 形式では省略 → 8 として扱う）
- geometry: `x`, `y`, `cx`, `cy` — 左上原点、0〜1 正規化（小数 4 桁）
  - 全画面は `x=0, y=0, cx=1, cy=1`

### use_video_levels モード

DisplayCAL 側に「Use video levels」オプションあり。有効時は値が 16-235 (8bit) のリミテッド範囲に
スケールされる（`_get_rgb()` 参照）。TPG 側は受信値をそのまま画素として扱えばよく、特別処理は不要。

## HDR 値の扱い（macOS 固有）

dogegen は Windows の D3D11 swap chain に PQ コード値を直接書く運用だが、macOS の EDR は **リニア値**（EDR 値 1.0 = SDR ホワイト ≒ 80〜100 nits、それ以上が HDR 領域）。
よって HDR モード時は受信値を以下のパイプラインで変換する：

```
受信 (PQ コード値, 0〜1023 等)
  → 0..1 正規化
  → PQ EOTF 適用 → リニア cd/m²
  → SDR ホワイト基準 (例: 100 cd/m²) で割る
  → EDR リニア値 (RGBA16Float)
```

SDR モードは BT.709 sRGB ガンマで届くのでリニア化のみ。

### headroom

`NSScreen.maximumExtendedDynamicRangeColorComponentValue` は動的に変動するため、**フレーム描画ごとに参照**する。クリッピングが必要ならピーク輝度を headroom に合わせて圧縮するか、そのまま出してクリップさせる（dogegen は後者）。

## 実装すべき機能（最小スコープ）

- [ ] CLI コマンド入力ループ（stdin）
- [ ] `mode 8|8_hdr|10|10_hdr` でビット深度・HDR モード切り替え
- [ ] `resolve_hdr [ip[:port]] [window%]` / `resolve_sdr ...` で TCP クライアント起動
- [ ] Resolve プロトコル受信ループ + XML パース
- [ ] `maxcll <nits>` でピーク輝度メタデータ設定
  - macOS は `CAEDRMetadata.hdr10(...)` または独自実装
- [ ] フルスクリーン切り替え（`Cmd+Ctrl+F` か `NSWindow.toggleFullScreen`）
- [ ] パッチ描画（背景 + 矩形）
- [ ] `window <%>` 上書き（DisplayCAL 指定座標を中央 N% 窓に置き換え）

## 後回しでよい機能

- HCFR の PGenerator UDP ブロードキャスト対応
- PLUGE / BT.2111-2 カラーバー組み込みパターン
- グラデーション付きパッチ（`draw` 拡張版）
- `flicker` コマンド

## 実装ステップ案

1. Swift Package（実行可能ターゲット）の雛形作成
2. `CAMetalLayer` で EDR 対応ウィンドウ + 単色描画
3. CLI ループと `mode` / 単発描画コマンド
4. Resolve TCP クライアント（受信 → ログ表示まで）
5. XML パーサ（`Calibration` と `LightspaceCalibration` 両対応）
6. PQ → EDR リニア変換シェーダ
7. `window` 窓サイズ上書き、フルスクリーン、`maxcll`

## 参考

- dogegen `main.cpp` `StartResolve()` (l.678-) — TCP クライアント本体
- dogegen `main.cpp` `parseColorXML / parseGeometryXML / parseLightspaceCalibrationXML / parseCalibrationXML` (l.348-430) — XML 解析
- Light Illusion: Resolve XML プロトコルの仕様策定元
- Apple [Displaying HDR Content in Metal](https://developer.apple.com/documentation/metal/hdr_content/) 系ドキュメント
