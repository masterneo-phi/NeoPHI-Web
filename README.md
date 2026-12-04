# NeoPHI Web 版 (配布用)

オンライン RPG「PHI (Phantasmal Island)」クライアント NeoPHI の
Web ビルド一式です。ソースは本体リポジトリ (NeoPHI) 側にあり、
ここには export 済みの実行ファイルだけを置きます。

## 公開のしかた (GitHub Pages)

1. このリポジトリを GitHub に push する
2. リポジトリの Settings → Pages で、Source を
   「Deploy from a branch」、Branch を `main` / `(root)` にする
3. 数分で `https://<ユーザ名>.github.io/<リポジトリ名>/` で公開される

`.nojekyll` は Pages がファイルをそのまま配るために置いてあります。

他の静的ホスティング (自分のサーバの nginx 等) に一式を置いても
同じように動きます。

## 遊ぶために必要なもの (サーバ側)

ページを開くだけでは接続先がありません。ゲームサーバ側に
次の 2 つが要ります。

- **phi_dm** (PHIDM_NEO) — 従来どおりネイティブで常駐
- **WebSocket→TCP ブリッジ** (websockify 等) — ブラウザは生 TCP が
  使えないため。ブリッジが WebSocket を受けて phi_dm へ素通しする

```
例: websockify --cert=<証明書> 443 127.0.0.1:20017
```

- ページが https の場合、接続も wss (暗号化 WebSocket) でないと
  ブラウザに止められます。ブリッジには TLS が要ります
  (上の例のように websockify に証明書を持たせるか、nginx の
  proxy_pass で wss を終端してください)。
- プレイヤーは接続ダイアログに**ブリッジのホストとポート**を
  入れます。ポートに 443 を指定すると自動で wss になります。

## このビルドについて

- 初回ロードは合計 約100MB あります (2 回目以降はブラウザに
  キャッシュされます)。
- BGM のサウンドフォントは軽量版として GeneralUser GS
  (32MB、S. Christian Collins) を同梱しています。デスクトップ版と
  同じ FluidR3 GM (148MB) のビルドは 1 ファイル 100MB の
  GitHub の制限を超えるため、GitHub には置けません。自分の
  サーバで配る場合はそちらも使えます。
- 素材 (マップチップ・キャラ・スキン・BGM の MIDI) はビルドに
  同梱済みです。利用者側でフォルダを用意する必要はありません。
- 起動時の更新チェックは Web では動きません (実害はありません)。
