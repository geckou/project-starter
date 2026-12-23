# 層構成と層マニフェスト

このテンプレートは**全部入りではなく、core + opt-in 層**として構成する。
何を同梱するかの定義は `layers.json`（層マニフェスト）が持ち、
`scripts/remove-layer.mjs`（減算）と `scripts/check-layers.mjs`（検証）がそれを実行する。

## 層

```
第0層（制約層）   .claude/, 規約設定 — 全層に直交
core              LP が作れる最小構成（Next.js + Hosting + CI/deploy + 環境切替）
 └ firebase       Auth + Firestore + Storage + rules + emulator + Admin SDK
      └ functions apps/functions（API・トリガー・スケジュール実行の器）
           ├ mobile   Expo（iOS / Android）
           └ billing  Stripe / RevenueCat の配線
```

- **第0層は層に直交する**。`.claude/hooks/` とプロセス系スキル、commitlint・ESLint の共通ルール・
  Prettier は規約に従属し、スタックには従属しない。どの層構成でも同じものを使う
- **依存は一直線**。firebase を外すと functions / mobile / billing も外れる
- **opt-in は「めったに使わない」の意味ではない**。API・トリガー・スケジュールのどれかが要る案件は
  functions 層を持つ。外せるのは LP と「認証 + Firestore をクライアント SDK 直で使うだけ」の構成

各層に何が属するか（ファイル・依存・設定・環境変数）は `layers.json` が正。
このドキュメントは読み方と使い方だけを書く。

## 層を外す（減算）

```bash
node scripts/remove-layer.mjs mobile          # Expo だけ外す
node scripts/remove-layer.mjs billing         # 課金だけ外す
node scripts/remove-layer.mjs firebase        # core 構成にする（配下も連鎖して外れる）
node scripts/remove-layer.mjs --dry-run mobile          # 変更内容だけ表示する
node scripts/remove-layer.mjs --target /tmp/x mobile    # 別のディレクトリに対して実行する
```

外すと以下がまとめて消える。

| 対象 | 例 |
| --- | --- |
| ファイル・ディレクトリ | `apps/mobile/`、`firestore.rules` |
| マーカーで囲まれた範囲 | `proxy.ts` のセッション Cookie 判定、`deploy.yml` の Expo ステップ（`ci.yml` / `smoke-test.yml` は `apps/mobile` の有無を実行時に判定するのでマーカーを持たない） |
| 依存・スクリプト | `apps/web` の `firebase`、ルートの `dev:mobile` |
| 設定のキー | `firebase.json` の `functions`、`workspaces.nohoist` |
| 環境変数 | `.env.example` の該当セクション |
| マニフェスト自身 | `layers.json` から外した層の定義と、残った層の実在しなくなった項目 |

加算はこの逆をたどる（→「層を足す」）。

実行後は `yarn.lock` が実態と合わなくなるため、`yarn install`（`--frozen-lockfile` なし）で作り直し、
`yarn format` で整形する（範囲を削った跡の空行と、書き換えた JSON の体裁を Prettier に揃えるため）。

**残った層の定義も刈り込まれる。** 層の交点があるため（billing の RevenueCat 関連は
`apps/mobile/` 側にある）、外した層の定義を消すだけでは残った層が実在しないファイルを指したままになる。
減算は検証と同じ判定で、実在しなくなった項目を残りの層からも落とす。

**加算（`/add-*`）より減算を先に作った**のは、全部入りが動いている状態を
「既知の正解」として層の境界を検証できるため。加算の検証には比較対象が必要で、
それを供給するのが減算で作った構成になる（→「層を足す」）。

## 層を足す（加算）

```bash
node scripts/add-layer.mjs billing                      # 課金を足す（前提の層も一緒に入る）
node scripts/add-layer.mjs mobile --from ../project-starter   # テンプレートのチェックアウトを使う
node scripts/add-layer.mjs functions --dry-run          # 変更内容だけ表示する
```

層の実体はテンプレートから取り寄せる。`--from` を省略した場合は `layers.json` の
`source`（リポジトリと ref）を shallow clone する。

- **前提の層（`requires`）は遡って一緒に入る。** billing を足すと firebase / functions も入る
- **要求していない層は入らない。** テンプレートから持ち込んだファイルに混ざる他層の内容
  （`api.ts` の課金ルート等）は、減算と同じ処理で落とす
- **ローカルの変更は 3-way マージで保たれる。** base は「手本からその層を外したもの」＝
  ローカルのファイルの出自にあたるため、手を入れていない箇所だけが更新される。
  衝突したファイルは実行結果に列挙されるので、マージマーカーを解消する
- **足さない層のディレクトリにあるローカルのファイルは消さない。** 今回足さない層は
  ローカルではなく**手本の一時コピー側で先に落とす**ため、ローカルには足す層の内容しか入らない
- **ワークスペースのスコープはローカルに合わせる。** `/init-project` で `@<プロジェクト名>/*` に
  リネーム済みなら、取り込む内容も同じスコープに書き換える（npm から取る `@geckou/billing` 等の
  外部パッケージは対象外）
- 実行後は `yarn install` と `yarn format`

スクリプトが担当するのは**機械的な配線だけ**。アカウント作成・キーの発行・
プロダクト固有の実装（権利変化フック等）は `/add-firebase` `/add-functions`
`/add-mobile` `/add-billing` の各スキルが案内する。

**減算 → 加算は元に戻る。** 回帰テストが 4 層それぞれについて往復を検証し、さらに
「core から足し直した構成」と「全部入りから減算した同じ構成」が一致することも確認している
（JSON は整形差を無視して構造で比較）。

## マーカー

1つのファイルに複数の層の内容が混ざる場合（`proxy.ts`・`.env.example`・CI 等）は、
コメントで範囲を囲む。

```ts
// layer:firebase:start
import { AuthProvider } from '@/components/auth/AuthProvider'
// layer:firebase:end
```

- コメント記号は言語に合わせる（`//` `#` `<!-- -->`）
- `layer:billing,mobile:start` のように複数列挙すると、**いずれかの層が外れたときに消える**
  （層の交点。RevenueCat 関連がこれにあたる）
- 範囲の入れ子は可（`functions` の中に `billing` 等）。同じ層どうしの入れ子も、外側の `end` までが消える
- 削除で前後に空行が重なる場合は、継ぎ目の1行だけが自動で詰められる

範囲を消すのではなく**別の内容に置き換えたい**場合はマーカーではなく `layers.json` の
`replace`（`find` / `with` の完全一致置換）を使う。`layout.tsx` の
`<AuthProvider>{children}</AuthProvider>` → `{children}` がその例。

## マニフェストの書き方

`layers.json` の1層は次の要素を持つ。

| キー | 内容 |
| --- | --- |
| `requires` | 前提になる層（`core` は `null`） |
| `removable` | `false` なら外せない（core のみ） |
| `files` | 層と一緒に消えるファイル・ディレクトリ |
| `blocks` | その層のマーカーを含むファイル（検証用の一覧） |
| `deps` | `<package.json のパス>: [依存名]` |
| `scripts` | `<package.json のパス>: [スクリプト名]` |
| `json` | `<ファイル>: [[キー, キー…]]`（キー列で指す。`exports./billing` のようにドットを含むキーがあるため配列） |
| `replace` | `{ file, find, with }` の完全一致置換 |
| `env` | その層の環境変数（`.env.example` の該当マーカー内にあること） |
| `notes` | 判断の理由。なぜその層に属するかを書く |

**層マニフェストはリポジトリの中身の関数**である。共有実装を npm パッケージへ切り出すほど
層の境界は痩せて安定する（`@geckou/billing` を切り出した結果、billing 層に残るのは
配線と権利変化フックだけになった）。ファイルを足す・動かすときは `layers.json` も合わせて更新すること。

### 何を登録し、何を登録しないか

`files` は「**その層と一緒に消えるもの**」の一覧であって、リポジトリのファイル一覧ではない。
**層構成（firebase / functions / mobile / billing の有無）で要否が変わるものだけ**を書く。

登録しないものの代表が `.github/` 配下（ワークフロー・ルールセット・Issue / PR テンプレート・
`copilot-instructions.md`）。CI・デプロイ・ブランチ保護・テンプレート同期は、
どの層を選んだ派生プロジェクトでも同じように要る。例外は 2 つ。

- `deploy.yml` の中の**層マーカーで囲んだ範囲**（firebase / functions / mobile のデプロイ手順）。
  ファイルごと消すのではなく中身が削られるため、各層の `blocks` に登録してある
- `mobile-release.yml`（EAS でのビルドとストア提出）。丸ごと mobile 層のものなので、
  mobile 層の `files` に登録してある（層を外すとファイルごと消える）

同じ理由で、`.claude/hooks/` や `.claude/rules/` のような第0層（制約層）も `files` には登録しない
（→ CLAUDE.md「プロジェクト概要」の 2 層構成）。迷ったら
**「その層を外したときに、このファイルは消えるべきか」**で判断する。消えないなら書かない。

## 検証

```bash
node scripts/check-layers.mjs   # マニフェストと実態の一致（CI で実行）
```

減算・加算スクリプト自体の回帰テスト（`scripts/test-layers.sh`）は**テンプレート本体専用**で、
派生プロジェクトには配られない。アサーションが本体のリポジトリの形を直に見るため、
派生では必ず落ちるのと、検証しているのが同期されてくるスクリプト自身の振る舞いだから
（→ `.templatesyncignore` の `template-only` の範囲）。派生でマニフェストと実態が
合っているかは `check-layers.mjs` が見る。

`check-layers.mjs` は `.github/workflows/docs-check.yml` が**全ての PR**で実行する。
層マーカーは `apps/README.md` / `packages/README.md` にも入っており、`ci.yml` は `.md` だけの
差分で重いステップを飛ばし、`layer-matrix.yml` は `**/*.md` を `paths-ignore` にしているため、
そこに置くとマーカーだけを消した PR が緑のまま通ってしまう。

さらに `.github/workflows/layer-matrix.yml` が、減算で作った 6 構成
（`core` / `+firebase` / `+functions` / `+functions+billing` / `+functions+mobile` / 全部入り）と、
core から加算で組み直した構成を、それぞれインストールして型チェック・Lint・テスト・ビルドまで通す。
実装に触る PR と手動実行（workflow_dispatch）で回る。

`check-layers.mjs` は `files` の実在、マーカーの対応と `blocks` との一致、`deps` / `scripts` /
`json` / `replace` / `env` の実在を検査する。どちらも node_modules に依存しないので
`yarn install` なしで走る。

`layers.json` が無いプロジェクトでは検査をスキップする（層の構成をやめた派生プロジェクト向け）。

## 派生プロジェクトでの扱い

- `layers.json` は `.templatesyncignore` に登録してある。層構成は派生プロジェクトごとに違うため、
  テンプレート更新で上書きしない
- 逆に `scripts/remove-layer.mjs` / `scripts/check-layers.mjs` は同期対象。マニフェストの形式を
  変えるときは、古いマニフェストでも動くか（キーが無くても既定値で動くか）に注意する
- 層の構成を持たないプロジェクトは `layers.json` を削除してよい。検証はスキップされる

### `layers.json` を持たない派生へ持ち込む

`layers.json` は同期されないので、層構成を入れる前に作った派生には無い。無いままだと
`check-layers.mjs` はスキップされ、`add-layer.mjs`（`/add-billing` などの層の追加）はマニフェストを
読めずに落ちる。テンプレートのものを取り寄せ、派生の実態に合わせて刈り込む。

1. テンプレートの `layers.json` を取り寄せる

   ```bash
   gh api repos/geckou/project-starter/contents/layers.json --jq '.content' | base64 -d > layers.json
   ```

2. **派生が持たない層を消す。** `layers` からその層の定義を消し、同期で入っている
   その層のマーカー範囲（`layer:<層>:start` から `end` まで）も中身ごと消す。
   `layer:billing,mobile:start` のように**複数の層を並べた範囲も、どれか 1 つを持たなければ消す**
   （減算と同じ扱い。→「マーカー」）。残すと `check-layers.mjs` が「未定義の層のマーカーです」で
   落ちる。どこにあるかは `git grep -nE 'layer:[a-z, ]*<層>'` で探す（`scripts/use-env.sh`、
   `.claude/docs/architecture.md`、`.env.example` など）。消した範囲を説明している文章が
   周りにあれば、あわせて直す。ただし層の仕組み自体のファイル（`scripts/lib/layers.mjs` の
   `SELF_DOCUMENTING` に載っているもの。`layers.json`・`scripts/*-layer*.mjs`・本書など）に書かれた
   マーカーは説明用の例なので消さない
3. **残す層の項目を実態に合わせる。** 派生に無い `files` / `deps` / `scripts` / `json` / `replace`
   を消す。`check-layers.mjs` が存在しないものを 1 件ずつ挙げるので、それを潰していく。
   `apps/*` / `packages/*` の `package.json` に `private` も `publishConfig` も無いものがあれば、
   それも指摘される（内部のものなら `"private": true` を足す）
4. **`blocks` を作り直す。** テンプレートの `blocks` は本体のファイル配置なので、派生の
   ツリーにあるマーカーを走査して並べ直す。複数の層を並べたマーカーのファイルは、並んだ
   全部の層の `blocks` に入れる。`check-layers.mjs` が見るのは git が追跡しているファイルだけなので、
   走査も `git grep -lE 'layer:[a-z, ]+:start'` で行う（`grep -r` だとビルドの生成物なども拾う）。
   `SELF_DOCUMENTING` に載っているファイルは検査の対象外なので、`blocks` には入れない
   （入れると「マーカーがありません」で落ちる）
5. **`env` を合わせる。** 派生で足した環境変数のキーを該当する層の `env` に足す。
   `.env.example` では、core 以外の層のキーをその層のマーカーで囲み、core のキーは
   どのマーカーにも入れない（逆にすると `check-layers.mjs` が「マーカーの外にあります」/
   「core.env のキーが層のマーカー内にあります」で落ちる）
6. **外せない層に `removable: false` を付ける。** テンプレートでは外せる層でも、派生の
   残る側のコードがその層のファイルを import していると、外した時点で型チェックやビルドが壊れる
   （例: core 側の画面が firebase 層の `packages/shared/src/stores` を広く使っている）。
   作業用のコピーで `node scripts/remove-layer.mjs <層>` を流し、`yarn type-check` が通るかで確かめる
   （`removable: false` を付けたあとは `remove-layer.mjs` が拒否するので、確かめるのは付ける前）
7. 確かめる

   ```bash
   node scripts/check-layers.mjs                       # マニフェストと実態が一致する
   node scripts/add-layer.mjs <外した層> --dry-run     # 外した層を足し直せる
   ```

持ち込んだあとは、同期のたびに `sync-layers.mjs` が外した層を外し直す（↓）。

### Template Sync は外した層を復活させない

テンプレート本体は全部入りなので、同期対象のファイル（`renovate.json5`・
`.github/workflows/deploy.yml`・`scripts/deploy.sh`・`scripts/use-env.sh`・
`lint-staged.config.cjs` 等）には外した層のマーカーやステップが入っている。
`layers.json` は ignore されて派生側の状態が残るため、素通しすると
「未定義の層のマーカーです」で `check-layers.mjs` が落ち、マージすれば外した層が戻る。

`template-sync.yml` は PR を作った直後に `scripts/sync-layers.mjs` を走らせ、
**テンプレートの `layers.json` にはあるが派生の `layers.json` に無い層**を、
取り込んだ差分に対して外し直してから PR ブランチへ push する。

```bash
# 手元で同じことをする（同期 PR のブランチで）
gh api repos/geckou/project-starter/contents/layers.json --jq '.content' \
  | base64 -d > /tmp/template-layers.json
node scripts/sync-layers.mjs --template /tmp/template-layers.json --dry-run
```

`layers.json` を消した派生では何もしない。層を 1 つも外していない派生では、外し直しは行わず、
下の「テンプレートで増えた項目の取り込み」だけを行う（`layers.json` は同期対象外なので、ここで
入れないと、同期されたファイルに増えたマーカーが未登録として `check-layers.mjs` に検出される）。

**残る層の定義は派生の `layers.json` を土台にする**（テンプレートの定義で差し替えない）。
派生が足した `env` / `files` / `blocks`、`removable: false`、外した `json` のキーは
同期をまたいで残る。派生でしか定義していない層もそのまま残す。

テンプレートの定義から足すのは、**派生に無い項目のうち、取り込んだあとのツリーに
`check-layers.mjs` が受け付ける形で実在するもの**だけ。

| 項目 | テンプレート側にしか無いものを足す条件 |
| --- | --- |
| `title` / `requires` / `removable` / `summary` / `notes` 等 | 派生の定義にそのキーが無いときだけ（あれば派生の値のまま） |
| `files` | パスが実在する |
| `blocks` | そのファイルにその層のマーカーがある |
| `env` | `.env.example` にあり、全ての代入行がその層のマーカー内にある |
| `deps` / `scripts` / `json` | 対象の JSON にその依存・スクリプト・キーがある |
| `replace` | 対象ファイルに `find` がある |

- 「テンプレートが新しく足した項目」と「派生が意図して外した項目」は、基準になる過去の
  マニフェストが無いので区別できない。そのため**実在で判定する**。実体ごと外した項目
  （`firebase.json` から消したキー等）は戻らない。逆に、**実体を残したまま定義からだけ
  外した項目は次の同期で戻る** — 層から外したいなら、別の層へ載せ替えるか実体も外す
- 派生の別の層が既に持っている項目は足さない（層をまたいで移した項目を 2 層に載せない）
- `.env*`・`apps/`・`packages/`・`package.json` は同期されないので、そこを指す新しい項目は
  同期では入らない。派生が実体を足せば、次の同期から定義に載る
- 派生側の項目で実在しなくなったもの（テンプレートで消えて同期で削除されたファイル等）は、
  減算と同じ判定で定義から落ちる
