# Git リリースフロー・マルチ環境

## リリースフロー

```bash
# 1. 機能開発
git fetch origin --prune            # 進行中の release/* を見落とさないため必須
git checkout production && git pull && git checkout -b feat/user-profile
git merge origin/release/1.0.0      # 進行中の release があり、それに載せる場合
# ... 開発・push → develop で動作確認 ...

# 2. リリース準備（出したい機能だけ選ぶ）
git checkout production && git checkout -b release/1.0.0
git merge feat/user-profile
git merge feat/posts
git push origin release/1.0.0  # → staging で QA（push = staging へ自動デプロイ）

# 2.5. QA で見つかった不具合の修正（release に直接コミットしない）
git checkout -b fix/login-error release/1.0.0
# ... 修正・push → develop で動作確認 ...
gh pr create --base release/1.0.0

# 3. リリース
gh pr create --base production
# QA OK → merge → production に自動デプロイ
git tag v1.0.0

# 4. バックマージ（release の修正を取り込む）
git checkout production && git pull
# 次の feat/* は最新の production から切る

# 5. 緊急修正
git checkout -b hotfix/1.0.1 production
# ... 修正 → staging で確認 → production に merge ...
```

> 切り替えと分岐を 1 回のコマンドで実行するときは **`&&` で繋ぐ**。改行や `;` で並べると、
> `git checkout production` が失敗しても次の `git checkout -b` が走り、現在のブランチから
> 切られる。`pre-git-guard.sh` は `&&` で繋がった切り替えだけを分岐元として認める。

## 作業ブランチの切り方

**`production` から切り、進行中の `release/*` があればそれをマージしてから作業する。**

```bash
git fetch origin --prune            # まず必ず実行する
git branch -r --list 'origin/release/*'   # 進行中のリリースを確認
git checkout production && git pull && git checkout -b feat/user-profile
git merge origin/release/1.0.0      # そのリリースに載せる場合のみ
```

一覧には、アプリ単独のリリース `release/<アプリ>/<バージョン>` も出る。こちらは作業ブランチへ
**取り込まない**（→「アプリ単独のリリース」）。

### なぜ production から切るのか

**作業内容を必ずしも進行中のリリースに混ぜるとは限らないため。**
分岐元を `release/*` にするとそのリリース行きに固定され、「次のリリースに回す」
「単独で hotfix にする」といった選択ができなくなる。分岐元を `production` に
保っておけば、リリースへの取り込みは後から選べる。

### なぜ release をマージするのか

**`production` は前回リリース時点で止まっており、進行中の `release/*` より
数週間〜数ヶ月遅れていることが普通だから。**
`production` から切ったまま作業すると、
既にマージ済みの変更が存在しない古い土台の上で作業することになり、
リリースへ PR を出した段階で大量のコンフリクトになる。

進行中の release に**混ぜたくない**作業（次のリリース以降に回すもの）は、
マージせず `production` 起点のまま進める。この場合、対象リリースが決まった
時点でそのブランチをマージする。

### 機械的な強制

上記の手順は Hook で強制される（`.claude/hooks/pre-git-guard.sh`）。ブランチ作成コマンドは次の場合に実行前ブロックされる。

- 直近 15 分以内に fetch していない（= remote の情報が古い状態で切ろうとしている）
- ブランチ名が命名規則（`feat/` `fix/` `refactor/` `chore/` `test/` `docs/` `release/` `hotfix/`）に合わない
- 分岐元が `production` でない（例外: `fix/*` は `release/*` からも可）

**`claude/*` の扱い。** Claude Code の Web / GitHub Action 等のハーネスは、セッション用の
ブランチを自分で作る。名前も分岐元もこちら側では決められないため、`claude/*` は命名と
ケバブケースの検査から外してある。ただし外れるのは**既に `claude/*` にいるセッションの中だけ**で、
分岐元も `production` かそのセッションブランチに限る。`production` にいるときの
`git checkout -b claude/Whatever feat/existing` は通らない（`claude/` を付けるだけで
命名・分岐元の検査を外せる、では意味がないため）。**`claude/*` を自分で切らないこと。**

次の操作は禁止ではないが、実行前にユーザーへの確認を求める（`.claude/rules/workflow.md`「自律性の境界」で
「その場で止めて聞く」に置いているもの）。

- `gh pr merge` のうち、リリースの PR と、人の判断が要る・確かめられない PR のマージ
  （→「PR を出してからマージまで」）。CI が実行中・Copilot の指摘が残るなど、Claude が直せる理由の
  あるマージは確認ではなくブロックする
- ブランチの削除（`git branch -d/-D`、`git push --delete`、`git push origin :<branch>`、`git push --prune`）
- 作業ブランチへの force push（`production` / `release/*` へのものは禁止）
- タグの force push（リモートのタグを別のコミットへ動かす操作）
- `feat/*` 同士の取り込み（`merge` / `rebase` / `pull` / `cherry-pick`。自分のブランチを
  リモートから取り込むだけの `git pull origin <自分>` は対象外）

`--no-verify` は commit だけでなく push / merge / rebase でも禁止（husky の迂回になるため）。

セッション開始時には `.claude/hooks/session-start-git-context.sh` が自動で fetch し、進行中の `release/*` を文脈に載せる。

> ⚠️ **作業開始前に必ず `git fetch origin --prune` を実行すること。**
> `git branch -a` はローカルが持っている参照しか表示しない。fetch していないと
> 進行中の `release/*` が見えず、「production しか無い」と誤認して
> 何ヶ月も古い土台の上で作業を始めてしまう。
> **`production` が最新とは限らない。**

## マルチ環境（develop / staging / production）

環境は `develop` / `staging` / `production` の3つ。**環境とブランチは 1対1 ではない。**
ブランチの種類に応じてデプロイ先が決まる。

### Firebase プロジェクトは 1 つに相乗りさせる

develop / staging / production は **1 つの Firebase プロジェクトに同居させる**。`.firebaserc` の
`projects` では、3 つの環境エイリアスが同じプロジェクト ID を指す（`yarn setup` が対話で書き込む）。

```jsonc
"projects": { "default": "myapp", "develop": "myapp", "staging": "myapp", "production": "myapp" }
```

環境ごとにプロジェクトを分ける構成は持たない（#408）。Auth のユーザープール・モバイルの
`GoogleService-Info.plist` / `google-services.json`・サービスアカウントの IAM 付与・Blaze の課金先が
3 セットになるコストに見合わず、派生プロジェクトでは選ばれなかったため。

プロジェクト単位でしか存在しないものは、環境ごとに次のように扱う。

| もの | 環境ごとの扱い | 詳細 |
| --- | --- | --- |
| Hosting | **環境ごとにサイトを分ける**（手動設定。分けるまで develop / staging は hosting を配れない）| 「Hosting のターゲットは環境名に合わせる」 |
| Functions | **環境別の関数は環境ごとに配る**（`develop-api` / `staging-api` / `api`）。全環境共通の関数は production でだけ配る | 「Functions は環境別と全環境共通に分けて配る」 |
| Firestore（データ・ルール・インデックス） | **環境ごとに名前付きデータベースを持つ**（`develop` / `staging` / 本番は `(default)`）。ルールとインデックスは各環境のデプロイがその環境のデータベースへ配る | 「Firestore は環境ごとにデータベースを分ける」 |
| Storage のルール | **環境で分けられない**（全環境で 1 つ）。production のデプロイでだけ配る | 「デプロイ対象は環境ごとに決まる」 |
| Storage のファイル・Auth のユーザー | 全環境で共通。develop / staging から本番のファイルとユーザーに**触れる** | — |

> ⚠️ **Storage と Auth は環境で分かれない。** develop / staging から本番のファイルとユーザーに触れる。
> 環境ごとに分けたいファイルはパスを分ける（`storage.rules` で環境のプレフィックスを切る等）。

### 環境

| 環境         | デプロイ元                     | 用途                   |
| ------------ | ------------------------------ | ---------------------- |
| `develop`    | 手元（`yarn deploy:develop`）  | 開発中の動作確認       |
| `staging`    | `release/*` / `hotfix/*` の push | リリース前 QA          |
| `production` | `production` へのマージ         | 本番                   |

### ブランチ運用

| ブランチ      | デプロイ先   | 切る元         | 用途                     |
| ------------- | ------------ | -------------- | ------------------------ |
| `feat/*`      | develop（手動）| `production`   | 機能開発                 |
| `release/*`   | staging      | `production`   | リリース候補の QA        |
| `release/<アプリ>/<バージョン>` | なし（既定） | `production` | アプリ単独のリリース（→ 下記） |
| `hotfix/*`    | staging      | `production`   | 緊急修正                 |
| `production`  | production   | -              | 本番（デフォルトブランチ）|

**上表のブランチ（`feat/*` / `release/*` / `hotfix/*`）は `production` から切る**（`develop` / `staging` はブランチではなく環境名）。
切った直後に、進行中の `release/*` があればマージして作業を始める（→「作業ブランチの切り方」）。
例外は QA で見つかった不具合の修正で、対象の `release/*` から `fix/*` を切る（→「リリースフロー」2.5）。

> ⚠️ **`release/*` / `hotfix/*` への push は staging への自動デプロイを発火する**（`.github/workflows/deploy.yml`。
> アプリ単独のリリース `release/<アプリ>/<バージョン>` は既定では配らない → 下記）。
> そのため `release/*` への直接コミット・push は禁止。release に直接コミットすると、develop での動作確認を経ずに staging へ直行してしまう。
> QA で見つかった修正も `fix/*` / `feat/*` を切って develop で確認し、`release/*` へ PR でマージする。
> `release/*` へ push してよいのは、ブランチ作成時（`production` から切って `feat/*` をマージした結果）と PR マージのみ。

### アプリ単独のリリース（`release/<アプリ>/<バージョン>`）

リリース番号はリポジトリ全体で 1 つなので、通常はどのアプリも `release/<バージョン>` に載せて本番へ出す。
他のアプリと依存の無いアプリ（静的なサイトなど）を全体のリリースと切り離して出したいときは、
**`release/<アプリ>/<バージョン>`**（例: `release/site/0.1.0`）を切る。`<アプリ>` は `apps/<アプリ>` の
ディレクトリ名（ケバブケース）、`<バージョン>` は `release/<バージョン>` と同じ表記。

- **`apps/<アプリ>/` の外のファイルを含めない。** 共有パッケージ・依存（`yarn.lock`）・ルール・
  Functions・`firebase.json`（hosting ターゲットの追加など）に触る変更は全体のリリースに載せる。
  アプリの追加そのものも全体のリリースで行う。`branch-guard.yml` が `production` への PR で検査する
- **同梱の `deploy.yml` は、このブランチへの push では何も配らない。** production を土台に全ターゲットを
  staging へ配ると、同時に QA 中の全体のリリースを古い版で上書きし、そちらの次のデプロイでも戻らない
  （差分の基準がブランチごとのため）。staging でアプリだけを確かめたいなら、派生側のデプロイ設定で
  そのアプリのターゲットだけを配るようにする。`production` へのマージ後のデプロイは通常どおり
- 作業ブランチへは**取り込まない**（そのアプリの外の変更を含めない約束が崩れるため）。
  `session-start-git-context.sh` / `post-git-branch-reminder.sh` は全体のリリースとは別に一覧し、
  マージを勧めるのは全体のリリースだけ。`pre-git-guard.sh` は取り込み（merge / rebase / pull /
  cherry-pick）に確認を求める
- 名前の形以外の扱い（直接コミット禁止・PR 必須・`production` への PR を許可）は `release/*` と同じ。
  `deploy.yml` の `release/**`、ruleset の `refs/heads/release/**`、`branch-guard.yml` の `release/*` にもそのまま一致する

### 開発〜リリースの流れ

```
production（常にクリーン）
 │
 ├── feat/auth ──→ push → yarn deploy:develop で動作確認
 ├── feat/posts ──→ push → yarn deploy:develop で動作確認
 │
 ├── release/1.0.0 ←── feat/auth + feat/posts を merge
 │       │
 │       └──→ push → staging に自動デプロイ → QA テスト
 │       └──→ QA OK → production に PR → merge → 本番デプロイ + tag
 │
 └── hotfix/1.0.1 ──→ staging で確認 → production に merge
```

### 環境の切り替え（ローカル開発）

```bash
yarn env:develop      # .env.develop → .env.local にコピー + firebase use develop
yarn env:staging      # .env.staging → .env.local にコピー + firebase use staging
yarn env:production   # .env.production → .env.local にコピー + firebase use production
```

### 手動デプロイ

```bash
yarn deploy:develop
yarn deploy:staging
yarn deploy:production
```

CI/CD: `.github/workflows/deploy.yml` が `release/*` / `hotfix/*`（→ staging）と `production` の push で自動デプロイ。
develop は自動デプロイ対象外（複数人の feat/* push が互いに上書きし合うため）。各自 `yarn deploy:develop` で手動デプロイする。

### デプロイ時の npm 解決は `.npmrc` で固定している

`firebase deploy` は、リポジトリの `package.json` をそのまま使わない。**手元の
`yarn install` が通ることと、デプロイ先で `npm` が解決できることは別**で、依存の
更新が入っただけで後者だけが壊れる。実際、セキュリティ更新が 2 件入っただけで
Cloud Functions と SSR 関数が別々の理由で解決に失敗し、デプロイが止まったことがある
（CI は緑のまま。Hosting は配れるので気付きにくい）。

そのため 2 か所に `.npmrc`（`legacy-peer-deps=true`）を置いている。**どちらも
置き場所に意味がある。**

| ファイル | どう届くか |
|---|---|
| `apps/functions/.npmrc` | `firebase.json` の `functions.source` がこのディレクトリで、中身がそのまま Cloud Functions のソースとして上がる。Cloud Build がそこで `npm install` する |
| `apps/web/.npmrc` | framework-backed hosting のアダプタが `.firebase/<サイト>/functions/` へコピーする。コピー元は **`hosting.source`（`apps/web`）で、リポジトリのルートではない**（firebase-tools の `lib/frameworks/index.js` の `getProjectPath`）。コピー先はローカル / CI 側の `npm i` と Cloud Build 側の `npm ci` の両方が読む |

`scripts/test-deploy-install.sh` が、この 2 つの形（`deploy.sh` が削ったあとの
`apps/functions/package.json` と、アダプタが生成する SSR 関数の `package.json`）を
再現して `npm` の解決を確かめる。`ci.yml` の Deploy Install Test が実行する。
`npm install` は peer の衝突を黙って通すが Cloud Build が使う `npm ci` は拒否するので、
両方を回している。

> ⚠️ **`apps/` は `.templatesyncignore` の対象外なので、この 2 ファイルは Template Sync で
> 届かない。** テンプレートより前に scaffold した派生プロジェクトは、自分で置く必要がある。

### `deploy.sh` を書き換えるときに保つ約束［派生専用］

> ⚠️ **`scripts/deploy.sh` は Template Sync の対象**（テンプレート同梱の `.templatesyncignore` に
> 載っていない）。書き換えた版を残したいなら、**自分の `.templatesyncignore` に
> `scripts/deploy.sh` を足すこと**（→「取り込み対象外にする」）。足さないと、同期 PR が
> テンプレートの版を持ってくる。

書き換えるときは、**同期される側がこのスクリプトの入口に依存している**ことに注意する。

- **`SKIP_CHECKS=1` でデプロイ前チェック（type-check / lint / test / build）を省略できること**

依存しているのは 2 つ。`.github/workflows/deploy.yml` は同じチェックをワークフローの step で
済ませてから `SKIP_CHECKS=1` を渡す（残さないと CI で二重に走る）。`scripts/test-env-distribution.sh`
の [6] は `node_modules` の無い一時ツリーで `deploy.sh` を回すので、省略できないと
`yarn type-check` で止まり、**env の配り方とは無関係な理由でテストが赤くなる**（#341）。
どちらも同期で配られるので、除外して自分の版を持つ場合も約束のほうは保つ。

**逆に、書き換えないなら除外しないほうがよい。** デプロイ対象の絞り込み（→「デプロイ対象は
環境ごとに決まる」）や env の退避のような、テンプレート側の修正が届かなくなる。

#### 関数の削除に確認が入る

`firebase deploy` の `--force` は「**ソースに無い関数を確認なしで削除する**」を含む。
hosting やルールでは確認を飛ばすだけだが、functions では取り消せない削除になるため、
`deploy.sh` は対象に functions が含まれるとき**対話端末からの実行では `--force` を付けない**。
非対話（CI）はプロンプトに答えられずデプロイが止まるので、付けたままにする。

`FUNCTIONS_FORCE` で上書きできる。

| 値 | 挙動 |
|---|---|
| `auto`（既定） | 非対話なら付ける / 対話端末では付けず、削除を人に聞く |
| `always` | 常に付ける（手元から確認を飛ばしたいとき） |
| `never` | 常に付けない |

#### `--only` に空の値を渡すと止まる

`--only ""` は**エラーで終了する**。値の有無だけで分岐すると「指定が無かった」ことになり、
既定のターゲット全部（functions / firestore / storage / hosting）が配られる。
対象を絞ったつもりの指定が最大の配布に反転するため、ここは素通りさせない（#357）。

### Hosting のターゲットは環境名に合わせる

全環境が 1 つの Firebase プロジェクトに同居するため、**Hosting は環境ごとにサイトを分ける。**
テンプレート既定の `firebase.json` は `hosting` が 1 つ（ターゲット指定なし）で、このままでは
production しか hosting を配れない（develop / staging は既定の対象から外れる。→「デプロイ対象は環境ごとに決まる」）。

サイトを分けるには、Firebase コンソールで環境ぶんのサイトを作り、`firebase target:apply hosting <環境名> <サイト ID>`
で `.firebaserc` の `targets` に並べ、`firebase.json` の `hosting` を配列にする。**ターゲット名は環境名
（`develop` / `staging` / `production`）に揃えること。** `deploy.sh` は環境名と一致する
ターゲットだけに配る。

```jsonc
// firebase.json
"hosting": [
  { "target": "staging", "source": "apps/web", "frameworksBackend": { "region": "asia-northeast1" } },
  { "target": "production", "source": "apps/web", "frameworksBackend": { "region": "asia-northeast1" } }
]
```

揃えないと**絞り込みができず、全ターゲットに配られる**。`yarn deploy:staging` が
staging の `.env` でビルドしたものを production のサイトにも出す、という壊れ方をする
（警告は出るが、止まりはしない）。環境名で分けられない構成（`web` / `admin` のような
役割での分割）では `DEPLOY_HOSTING_TARGETS` で配る先を明示する。

```bash
DEPLOY_HOSTING_TARGETS='web admin' yarn deploy:staging
```

環境名と一致するターゲットがあるとき、**名前に環境名を含む別のターゲット**（別アプリのサイトを
相乗りさせた `lp-production` など）には配らない。配らなかったことは警告に出るので、あわせて配るなら
同じく `DEPLOY_HOSTING_TARGETS` で明示する（`package.json` の `deploy:*` に書いておくと漏れない）。

```bash
DEPLOY_HOSTING_TARGETS='production lp-production' yarn deploy:production
```

判定は `scripts/lib/hosting-targets.mjs` にあり、`scripts/test-deploy-targets.sh` が回帰テストする。

### デプロイ対象は環境ごとに決まる

`--only` を付けずに `deploy.sh` を実行したときのデプロイ対象（既定のターゲット）は、
層構成（`firestore` / `storage` / `functions` を持つか）と**環境**から決まる。

| ターゲット | develop / staging | production |
| --- | --- | --- |
| `functions` | `functions:<環境名>`（環境別の関数のグループ） | `functions:<名前>`（環境別 + 全環境共通の関数を 1 つずつ） |
| `firestore` | `firestore:<環境名>`（その環境の名前付きデータベース） | `firestore`（`(default)`） |
| `storage` | **外す**（全環境で 1 つのため） | 配る |
| `hosting` | この環境名の Hosting ターゲットがあれば配る。無ければ**外す** | 配る |

```
$ bash scripts/deploy.sh develop      # サイトは分けてある
[warn] storage は環境で分けられない（全環境で 1 つ）ため、develop の既定のデプロイ対象から外しました。
[warn]   production へのデプロイで配られます。この環境から配るなら明示してください:
[warn]   bash scripts/deploy.sh develop --only storage
```

外した `storage` は **`--only` で明示すれば配れる**（止めはしない。ただし全環境に
同じものが配られることを警告する）。CI（`.github/workflows/deploy.yml`）も同じ判定を通すため、
`release/*` への push で Storage のルールが自動デプロイされることはない。
`--only firestore` は `functions` と同じく**環境のデータベースへ展開する**（staging から本番の
`(default)` へ配らないため）。`firestore:<ID>` の個別指定は素通しし、自分のデータベースの外なら
警告する（`firestore:rules` / `firestore:indexes` は firebase CLI が `(default)` へ配る。`firebase.json` の
`firestore` を配列にしている場合は全データベースへ配る）。

**`hosting` だけは扱いが違う。** 判定の基準は「**`firebase.json` の `hosting` にその環境名の
ターゲット（`target` / `site`）があるか**」で、`hosting-targets.mjs` が環境名で絞り込める形と
同じ。無い場合（サイトが 1 つしかない、`web` / `admin` のような役割で分けている、一部の環境
だけ宣言している）は配る先が他の環境と同じサイトになるため、**既定から外し、`--only` での
回避も案内しない**（`--only hosting` を明示すれば配れてしまうので、そのときは警告を出す）。
配る先を `DEPLOY_HOSTING_TARGETS` で明示しているときは、選んだのが人なので外さない。

develop / staging で既定の対象が全て外れた場合、`deploy.sh` は配るものが無いことを告げて終了する。

判定は `scripts/lib/deploy-targets.mjs` にあり、`scripts/test-deploy-targets.sh` が回帰テストする。

### Firestore は環境ごとにデータベースを分ける

Firestore は環境ごとに**名前付きデータベース**を持つ（Q-007）。データもルールもインデックスも環境で分かれ、
`.env.<環境名>` にデータベース ID を設定すれば develop / staging から本番のデータには触れない
（未設定のままだと `(default)` = 本番を使う。下記）。ルールは `release/*` の push で staging のデータベースへ先に
配られ、production へのマージで本番へ出る。

| 環境 | データベース ID | アプリが読む値（`.env.<環境名>`） |
| --- | --- | --- |
| develop | `develop` | `NEXT_PUBLIC_FIRESTORE_DATABASE_ID=develop` / `FIRESTORE_DATABASE_ID=develop` |
| staging | `staging` | `NEXT_PUBLIC_FIRESTORE_DATABASE_ID=staging` / `FIRESTORE_DATABASE_ID=staging` |
| production | `(default)` | どちらも空 |

- **ID は環境名で固定。** `deploy.sh` はこの対応（`deploy-targets.mjs` の `firestoreDatabaseFor`）で配る先を
  決める。アプリの値が食い違う・2 つのキーの片方だけを設定している・2 つの値が違うと
  `yarn env:<環境名>`（`use-env.sh`）がエラーで止まる。develop / staging で両方とも未設定なら止めずに
  警告する（`(default)` = 本番のデータを使う。この仕組みを取り込む前の派生のため）
- **読む場所。** Web のクライアント（`firebase-firestore.ts`）と SSR の firebase-admin（`firebase-admin.ts`）は
  `NEXT_PUBLIC_FIRESTORE_DATABASE_ID`、Functions（`src/lib/firestore.ts` の `getDb()`）と Mobile
  （`app.config.ts` の `extra.firestoreDatabaseId`）は `FIRESTORE_DATABASE_ID`。**引数なしの `getFirestore()` は
  常に `(default)` を返す**ので、Functions では `getDb()` を使う。Mobile の EAS ビルドは `use-env.sh` を通らないので、
  EAS の環境変数にも `FIRESTORE_DATABASE_ID` を入れる
- **エミュレーターでは `(default)` を使う。** `firebase.json` の `firestore` は `(default)` を指す 1 つのまま
  持ち、エミュレーターのルールはそれに対して読み込まれる。配列にしてデータベースを並べると、エミュレーターは
  「複数のデータベースは未対応」としてルールを読まず、手元で全ての読み書きが通る（firebase-tools 15 の
  `emulator/controller.js`）。そのため develop / staging へは、`deploy.sh` が `database` だけを差し替えた
  一時的な設定ファイル（`.firebase-firestore.<ID>.json`）を作って `--config` で配る
- **データベースは先に作る。** firebase CLI は無いデータベースを location 未指定なら `nam5`（米国）に
  黙って作り、リージョンは後から変えられない。`deploy.sh` は無いデータベースへは配らずに飛ばし、作り方を出す。
  `(default)` と同じリージョンで作る:

  ```bash
  gcloud firestore databases create --database=develop --location=asia-northeast1 --project=<プロジェクト ID>
  ```

  ```bash
  gcloud firestore databases create --database=staging --location=asia-northeast1 --project=<プロジェクト ID>
  ```

- **Storage と Auth は分かれない。** ファイルとユーザーは全環境で共通のまま（「Firebase プロジェクトは 1 つに相乗りさせる」）
- **`firebase.json` の `firestore` を配列にした派生**（エミュレーターのルールを諦めて、データベースを並べた構成）でも
  配れる。develop / staging は `firestore:<ID>`、production は `firestore:(default)` に絞って配る（`--only firestore`
  のままだと firebase CLI が全データベースへ配り、staging のルールを本番の版で上書きするため）
- **未確認:** 名前付きデータベースでの課金・無料枠の扱いと、実プロジェクトでの `firestore:databases:get` の
  エラー文言（`deploy.sh` は `NOT_FOUND` / `HTTP Error: 404` / `(404)` を含むかで「無い」と判断し、それ以外の失敗は止める）

### Functions は環境別と全環境共通に分けて配る

関数は 1 つのプロジェクトに全環境ぶんが並ぶ。**関数ごとに、どちらに属するかを宣言する。**

| 分類 | 例 | develop / staging | production |
| --- | --- | --- | --- |
| **環境別**（`perEnvironment`） | HTTP API（クライアントが環境ごとの URL を叩くもの） | `<環境名>-<名前>`（`staging-api`）で配る | `<名前>`（`api`）で配る |
| **全環境共通**（`shared`） | Firestore / Storage / Auth のトリガー、スケジュール実行 | 配らない | `<名前>` で配る |

> ⚠️ **イベントで起動する関数（Firestore / Storage / Auth のトリガー）は `shared` に置く。** Storage と
> Auth は全環境で 1 つなので、環境別にすると `develop-onUserCreate` / `staging-onUserCreate` / `onUserCreate` の
> 3 つが**同じ本番の書き込みで全部発火する**（副作用が 3 回走り、develop / staging のコードが本番データを
> 処理する）。Firestore のトリガーは `database` を指定しなければ `(default)`（本番）だけを見るので、
> `shared` に置けば本番の書き込みでだけ動く（develop / staging のデータでは発火しない）。
> 環境別にしてよいのは HTTP のように呼び出し側が環境を選ぶ関数だけ。

宣言は 2 か所にあり、一致していることを `apps/functions/tests/function-environments.test.ts` が検査する。

- `apps/functions/src/index.ts` — 環境別の関数は production の名前で export し、`develop` / `staging` の
  グループには環境ごとに作った別のインスタンス（`createApi(<環境名>)`）を入れる。全環境共通の関数は
  production の名前でだけ export する
- `apps/functions/function-environments.json` — 名前の一覧。`deploy.sh` / `deploy.yml` はこれだけを読んで
  `firebase deploy --only functions:<…>` を組み立てる（ビルドせずに決められるようにするため）

```jsonc
// apps/functions/function-environments.json
{ "perEnvironment": ["api"], "shared": ["dailyCleanup"] }
```

```ts
// apps/functions/src/index.ts
export { api }                                  // production
export { dailyCleanup } from './scheduled'      // 全環境共通
export const develop = { api: createApi('develop') } // develop-api
export const staging = { api: createApi('staging') } // staging-api
```

関数を足したら両方に書く。index.ts にだけ足した関数はどの環境のデプロイにも載らず、
宣言にだけある名前は `firebase deploy` が「一致する関数が無い」で落ちる。どちらもテストで止まる。

**本番の関数は production へのデプロイまで変わらない。** `release/*` の push で配られるのは
`functions:staging` だけで、`--only` で指定しなかった関数は前の版のまま残る。staging で関数を
確かめてから、production へのマージで本番に出せる。

- **env は環境ごとに入る。** `deploy.sh` は配る前に `use-env.sh <環境名>` で `apps/functions/.env` を
  その環境の値で作り直すので、`staging-api` は `.env.staging` の値（`ALLOWED_ORIGINS` など）で動く
- **クライアントは環境ごとの URL を env で選ぶ。** `.env.staging` の `NEXT_PUBLIC_API_BASE_URL` /
  `EXPO_PUBLIC_API_BASE_URL` は `…/staging-api` を指す（`.env.example` 参照）
- **production の名前は変えない。** 既存の関数を環境別にするときも、production では今の名前のまま
  配られるので、配信済みのクライアントが持つ URL は壊れない
- **Secret Manager のシークレットは名前で環境を分ける。** 同じ名前の `defineSecret` は全環境の関数に
  同じ値がマウントされるため、環境別の関数は環境ごとに別名のシークレットを宣言する（課金は
  `STRIPE_SECRET_KEY_STAGING` など）。`index.ts` のグループは
  `createApi(<環境名>)` で環境ごとに別のインスタンスを作り、production の `api` を使い回さない
- **`--force` の削除は `--only` の範囲に閉じる。** `functions:staging` で配れば、消えるのは staging の
  グループから外した関数だけ（firebase-tools の `deploy/functions/delete.js` がフィルタで絞る）。
  裏返すと、**production から外した関数は自動では消えない**。`index.ts` と宣言から消したうえで
  `firebase functions:delete <名前>` で消す
- **`--only functions` の明示指定も展開する。** staging から `firebase deploy --only functions` を
  そのまま流すと、本番の関数まで staging の env で上書きされるため。`functions:<名前>` の
  個別指定は素通しする（自分のグループの外なら警告する）
- 宣言ファイルが無い派生（この仕組みを取り込む前の `apps/functions`）では、develop / staging は
  関数を配らず、production は従来どおり `functions` を全部配る

### 既存の派生プロジェクトの移行

`scripts/` と `.github/workflows/` は Template Sync で届くが、`.firebaserc`・`firebase.json`・`apps/` は
届かない（`.templatesyncignore`）。同期を取り込んだ派生は、構成に応じて次を手で行う。

**旧構成（環境ごとにプロジェクトを分ける）からの移行。** `.firebaserc` で develop / staging と
production が別のプロジェクトを指していると、`deploy.sh` と `deploy.yml` は**エラーで止まる**
（環境名だけで配るものを決めるため、そのまま流すと staging 専用のプロジェクトに何も配られない
状態が緑のまま続く）。1 つのプロジェクトへ寄せる（データと Auth の移行を伴う）か、
移行するまで `.templatesyncignore` に `scripts/deploy.sh` / `scripts/lib/deploy-targets.mjs` /
`.github/workflows/deploy.yml` を足して旧版を持ち続ける。

**Firestore を環境ごとのデータベースへ分ける。** 同期を取り込むと、develop / staging のデプロイは
`firestore:<環境名>` を配ろうとする。データベースが無いうちは警告して飛ばすだけで、アプリは従来どおり
`(default)` を使う（`.env.<環境名>` に ID を書くまで）。分けるときは:

1. `develop` / `staging` のデータベースを作る（「Firestore は環境ごとにデータベースを分ける」）
2. `apps/` のコードを Firestore の ID を読む形にする（テンプレートの `firebase-firestore.ts` /
   `firebase-admin.ts` / `apps/functions/src/lib/firestore.ts` / Mobile の `firebase.ts`）。Functions で
   `getFirestore()` を直接呼んでいる箇所は `getDb()` に置き換える
3. `.env.develop` / `.env.staging`（と CI の `ENV_FILE_STAGING`、EAS の環境変数）に ID を書く
4. 必要なら本番のデータを staging へ写す（`gcloud firestore export` / `import`。データベース ID を指定する）

**関数の宣言を持ち込む。** 宣言ファイルが無いうちは、develop / staging は関数を配らず、production は
従来どおり `functions` を全部配る。宣言を足すときは**次の 3 つを同じ PR で**行う。宣言（JSON）だけを
足すと production の配り方が `functions` から `functions:<名前>` に変わり、**宣言から漏れた既存の
関数が production で配られなくなる**。

1. `apps/functions/function-environments.json` に**既存の関数を全て**分類して書く
2. `apps/functions/src/index.ts` に `develop` / `staging` のグループを足す（テンプレートの `index.ts` 参照）
3. `apps/functions/tests/function-environments.test.ts` をテンプレートから持ち込み、宣言漏れが無いことを確かめる

### CI 用 GitHub Secrets の登録

`deploy.yml` はデプロイ時に環境別の env をシークレットから `.env.<環境名>` に書き出す（`secrets[format('ENV_FILE_{0}', name)]`）。
シークレット未登録のまま push すると env が空のままビルドされ失敗するため、事前に登録する。

| Secret 名 | 中身 | 参照されるブランチ |
| --- | --- | --- |
| `ENV_FILE_STAGING` | `.env.staging` の全文 | `release/*` / `hotfix/*`（staging 環境）|
| `ENV_FILE_PRODUCTION` | `.env.production` の全文 | `production`（本番）|
| `FIREBASE_SERVICE_ACCOUNT` | サービスアカウント鍵 JSON の全文 | 全環境共通 |

develop 用のシークレットは不要（CI からデプロイしないため）。

```bash
# 環境別 env の全文をそのまま登録（ローカルにファイルがある前提）
gh secret set ENV_FILE_STAGING < .env.staging
gh secret set ENV_FILE_PRODUCTION < .env.production
```

#### 先にサービスアカウントへ IAM ロールを付与する

⚠️ **鍵を作る前にやること。** Firebase Console が自動生成する `firebase-adminsdk-*`
サービスアカウントは、既定では Admin SDK の実行に必要な権限しか持たない。この鍵をそのまま
`FIREBASE_SERVICE_ACCOUNT` に入れて `deploy.yml` を回すと **403 でデプロイが止まる。**

厄介なのは**一度に全部はわからず、段階的に落ちる**こと。足りないロールを 1 つ直すと次が出る。

```
# 1回目 — firestore.rules のコンパイル検証で停止
Error: Request to https://firebaserules.googleapis.com/v1/projects/<project>:test
had HTTP Error: 403, The caller does not have permission

# 2回目 — Rules・Hosting・Functions 本体は通り、スケジュール実行の関数だけ失敗
lacks IAM permission "cloudscheduler.jobs.update"
```

どちらもワークフローが数分走ってから落ちるため、ロールを 1 つずつ足して再実行する往復になる。
**CI からデプロイする Firebase プロジェクトごとに同じ作業を繰り返す**ので、
初回デプロイの前に以下をまとめて付与しておく。

```bash
SA=firebase-adminsdk-xxxxx@<project-id>.iam.gserviceaccount.com

for role in \
  roles/firebase.admin \
  roles/cloudfunctions.admin \
  roles/run.admin \
  roles/artifactregistry.admin \
  roles/serviceusage.serviceUsageConsumer
do
  gcloud projects add-iam-policy-binding <project-id> \
    --member="serviceAccount:$SA" --role="$role" --condition=None
done
```

| ロール | 何のため |
|---|---|
| `roles/firebase.admin` | Rules API の `:test`（ルールのコンパイル検証）、Hosting・Firestore ルール / インデックスのデプロイ |
| `roles/cloudfunctions.admin` | Functions のデプロイ |
| `roles/run.admin` | 第2世代 Functions の実体が Cloud Run |
| `roles/artifactregistry.admin` | Functions のコンテナイメージ push |
| `roles/serviceusage.serviceUsageConsumer` | `ensuring required API ... is enabled` のチェック |

CI からデプロイするのは staging と production の 2 つ（develop は CI からデプロイしないため不要）で、
**`FIREBASE_SERVICE_ACCOUNT` は 1 つの鍵を両環境で共用する**。どちらも同じプロジェクトなので、
このループは 1 回だけ実行する。環境ごとに鍵を分ける構成にした場合（この節の後半の GitHub Environment）は、
それぞれの SA に同じプロジェクトで付与する。

#### 残り 2 つのロールは対象を絞って付ける

上のループに混ぜていない 2 つがある。**プロジェクト全体に付けると過剰になる**ため。

**`roles/iam.serviceAccountUser`**（関数のランタイム SA を引き受ける）は、**プロジェクト全体に
付けると CI の SA がプロジェクト内の任意の SA を `actAs` できてしまう** — より強い SA を実行主体に
選べる状態になる。ランタイム SA 1 つに絞って付ける。

```bash
# デプロイ済みなら実物を引く
RUNTIME_SA=$(gcloud functions describe api --gen2 --region=asia-northeast1 \
  --project=<project-id> --format='value(serviceConfig.serviceAccountEmail)')

gcloud iam service-accounts add-iam-policy-binding "$RUNTIME_SA" \
  --project=<project-id> \
  --member="serviceAccount:$SA" --role=roles/iam.serviceAccountUser
```

初回デプロイ前は引くべき関数がまだ無い。その場合は既定のランタイム SA
（`<project-number>-compute@developer.gserviceaccount.com` か
`<project-id>@appspot.gserviceaccount.com` のどちらか。プロジェクトによって変わるので
**どちらかは確認してから**）に付け、外したら **403 のメッセージが `actAs` に失敗した SA を
名指しする**ので、それに合わせて付け直す。

**`roles/cloudscheduler.admin`** は `onSchedule` の関数を持つ構成でのみ必要
（`cloudscheduler.jobs.update`）。テンプレート同梱の `apps/functions/src/index.ts` は
スケジュール関数の export がコメントアウトされた状態なので、**既定構成では要らない**。
`/new-function` で `onSchedule` を足したときに、そのプロジェクトへ追加する。

```bash
gcloud projects add-iam-policy-binding <project-id> \
  --member="serviceAccount:$SA" --role=roles/cloudscheduler.admin --condition=None
```

足りないと、Rules・Hosting・Functions 本体まで通ってからその関数だけが落ちる。

#### 付与するときの補足

- **付与する側に `roles/resourcemanager.projectIamAdmin`（または Owner）が要る。** IAM の変更は
  権限昇格にあたるため `scripts/setup.sh` では自動実行せず、手順として残している。
- `roles/firebase.admin` は広いロールだが、Rules API の `:test` を含む最小の組み合わせを特定する
  コストが高いため、**CI 専用の SA であること**を前提に admin ロールで妥協している。
- 付与済みか確認する（プロジェクト単位の付与のみ。ランタイム SA に絞ったぶんは
  `gcloud iam service-accounts get-iam-policy "$RUNTIME_SA"` で見る）:

```bash
gcloud projects get-iam-policy <project-id> \
  --flatten="bindings[].members" \
  --filter="bindings.members:$SA" --format="value(bindings.role)"
```

#### 鍵を作って登録する

```bash
# サービスアカウント鍵を登録
# （Firebase Console > プロジェクトの設定 > サービスアカウント > 新しい秘密鍵の生成）
gh secret set FIREBASE_SERVICE_ACCOUNT < service-account.json
```

- `FIREBASE_SERVICE_ACCOUNT` が未設定なら `deploy` ジョブはスキップされ、チェック（型・lint・テスト・ビルド）のみ実行される。判定に使うのは鍵そのものではなく `secrets.FIREBASE_SERVICE_ACCOUNT != ''` の真偽値で、鍵の値を参照する `env:` は「Authenticate to Firebase」ステップだけ（`yarn install` の postinstall や `yarn build` に鍵を渡さないため）。
- この鍵は staging / production で共通のため、本番の権限が `release/*` の push でも使われる。環境ごとに鍵を分けたい場合は GitHub Environment（production / staging）を作り、`deploy` ジョブに `environment:` を付けて Environment secret に置き換える。
- `firebase login:ci` の `FIREBASE_TOKEN` は firebase-tools v13 以降非推奨のため使わない。
- env ファイルを更新したら、対応する `ENV_FILE_*` シークレットも登録し直す。

### GCP API の初回有効化

新規 Firebase プロジェクトでは以下の GCP API がデフォルトで無効。初回デプロイ前に有効化が必要:

```bash
gcloud services enable cloudfunctions.googleapis.com \
  cloudbuild.googleapis.com \
  artifactregistry.googleapis.com \
  run.googleapis.com \
  eventarc.googleapis.com \
  --project=your-project-id
```

| API | 用途 |
|---|---|
| Cloud Functions API | Cloud Functions のデプロイ |
| Cloud Build API | Functions / Hosting のビルド |
| Artifact Registry API | ビルド成果物の保存 |
| Cloud Run API | Functions (v2) の実行基盤 |
| Eventarc API | Functions (v2) のイベントトリガー |

自動有効化される場合もあるが反映に時間がかかるため、事前に有効化しておくのが確実。
[Google Cloud Console](https://console.cloud.google.com/apis/library) からも有効化可能。

<!-- layer:mobile:start -->

## ストア配信の自動化

モバイルは Firebase のデプロイ対象ではない（`deploy.yml` は `apps/mobile/` を見ない）。
代わりに `.github/workflows/mobile-release.yml` が、**`apps/mobile/app.config.ts` の `version` を
上げた変更が `production` に入ったとき**に EAS でビルドし、ストアへ提出する。

設定ファイルは `app.config.js` でもよい（Expo はどちらも受け付け、移植したプロジェクトは `.js` が多い）。
ワークフローは両方を起動条件に持ち、実在する方を読む。**両方ある・どちらも無いときはジョブを失敗させる**
（黙ってスキップすると、ストアに出したつもりで出ていない状態に気付けないため。#410）。
`mobile-release.yml` は Template Sync の対象なので、派生側で `.js` 向けに書き換えないこと（同期で戻る）。
`version` の読み取り（コメントの除去を含む）は `scripts/test-mobile-release-version.sh` が固定している。

```
eas build --profile production --platform <ios|android|all> --auto-submit --no-wait
```

| 自動でやること | 人がやること |
| --- | --- |
| production ビルドの作成（buildNumber / versionCode は EAS が増やす） | `version` を上げる |
| App Store Connect へのアップロード（TestFlight に出る） | 審査への提出 |
| Google Play の `internal` トラックへのアップロード（`eas.json` の `submit.production.android.track`） | 本番トラックへの昇格 |

- **「version を上げた = モバイルを出す」に揃えている。** iOS は審査済みの version への
  追加アップロードを拒否するため、version を上げずに自動で作ると失敗する。Web だけの
  リリースでは version を触らなければ何も起きない
- **version は評価せず、文字列として値を取り出して比べる。** push の直前のコミットと今回とで、
  `app.config.ts`（`.js`）の最初の `version: '…'` の値が違えば提出する（引用符や空白だけの違いでは
  提出しない）。1 行で書いた `module.exports = { expo: { version: '…' } }` でも拾う。コメント
  （行末の `//` と、行をまたぐものを含む `/* … */`。文字列と正規表現リテラルの中の `/*` や `//` は除く）は先に落とす。
  `'` と `"` の文字列は 1 行で閉じている前提で読む（`` ` `` は行をまたいでよい）。`version` は文字列リテラルで
  書いたままにすること（`version: pkg.version` のような式にすると検知できず、警告を出してスキップする）。
- **設定ファイルに `version` のリテラルが無ければ `app.json` の `expo.version` を見る。** `app.config.js` が
  `app.json` を継承して `extra` だけ足す構成（移植したプロジェクトに多い）では version が `app.json` に
  あるため、`app.json` も起動条件に入れてある。直前のコミットも同じ規則で読むので、version を
  `app.config.*` から `app.json` へ移しただけなら値が同じで提出しない。
  `expo.version` より前に `version:` というキーを持つ別のオブジェクト（プラグインの設定等）を
  置くと、そちらを拾うので避ける
- **buildNumber / versionCode は手で管理しない。** `eas.json` の `appVersionSource: remote` と
  `production.autoIncrement` で EAS 側が増やす
- **ビルドの完了は待たない**（`--no-wait`）。ワークフローは投入した時点で成功になる。
  ビルドと提出の結果は expo.dev のビルド一覧で確認する
- **ワークフローに `concurrency` を置いていない。** 同じ group では待機中の run が後続に
  置き換えられ、version を上げた push の run が取り消されると、その version が一度も
  投入されないため。各 run はその push の範囲しか比べないので、並行しても二重投入にはならない

### セットアップ

1. **資格情報を EAS に預ける。** 署名証明書・App Store Connect API キー・Google の
   サービスアカウント鍵は全て EAS 側に置く（`eas credentials`）。`eas.json` の
   `submit.production` は実値にする（`ascAppId` 等）。`android.serviceAccountKeyPath` は
   手元のファイルを指す設定で、CI にはそのファイルが無いので、鍵を EAS に預けて行を消す
2. **手元で一度、同じコマンドを通す。** 対話で聞かれる項目（資格情報の生成・ストア側のアプリの
   選択）を先に済ませておく。CI は `--non-interactive` で動くので、聞かれる項目が残っていると失敗する

   ```bash
   cd apps/mobile && npx eas-cli@latest build --profile production --platform all --auto-submit
   ```

3. **アプリが読む値を EAS の `production` 環境に登録する。** `apps/mobile/.env.local` は EAS に
   届かないので、登録しないと起動直後に落ちるアプリがそのままストアへ出る。一覧は
   `.claude/docs/architecture.md`「EAS ビルドに値を届ける」
4. **`EXPO_TOKEN` を登録する。** expo.dev の Access tokens で発行し（個人のトークンではなく
   Robot user のものを推奨）、リポジトリの Secrets に入れる。GitHub 側に置く秘密はこれだけ

   ```bash
   gh secret set EXPO_TOKEN
   ```

   未登録の間は、warning を出してスキップする（失敗にはしない）

5. **片方のプラットフォームだけ自動で出すなら** Variables に `RELEASE_PLATFORM`（`ios` / `android` /
   `all`。既定は `all`）を登録する。Play Console にアプリがまだ無いと EAS Submit が失敗するので、
   iOS だけ先に出す場合に使う。ワークフローのファイルは Template Sync の対象なので、書き換えずに
   Variables で切り替える

   ```bash
   gh variable set RELEASE_PLATFORM --body ios
   ```

### version の上げ方（release ブランチ運用）

version を上げる変更は、他の変更と同じ経路で `production` に入れる。

1. `chore/bump-mobile-<バージョン>` を切り（切り方は他の作業ブランチと同じ →「作業ブランチの切り方」）、
   `apps/mobile/app.config.ts`（`.js` の派生ではそちら。`app.json` から継承している場合は `app.json` の
   `expo.version`）の `version` を上げる
2. `release/*` へ PR でマージする（`release/*` への直接コミットは禁止）。この時点では
   何も提出されない — ワークフローが見るのは `production` への push だけ
3. `release/*` → `production` の PR をマージすると、Web のデプロイ（`deploy.yml`）と並んで
   モバイルの提出が走る

緊急修正（`hotfix/*`）でモバイルも出すなら、同じく `version` を上げてから `production` へ入れる。

### 手動で出す

Actions の「Mobile Release」を **`production` ブランチで**手動実行する（プラットフォームを選べる）。
version の比較はせず、その時点の `production` をビルドして提出する。失敗した回のやり直しや、
後から片方のプラットフォームだけ出すときに使う。`production` 以外のブランチで実行した場合は
warning を出してスキップする。

`eas-cli` はワークフローの `EAS_CLI_VERSION` でメジャーを固定している。上げるときは
テンプレート側で上げ、Template Sync で受け取る。

<!-- layer:mobile:end -->

## マージルールの強制（プラン別）

マージルール（production へは release/* と hotfix/* のみ等）の機械的な強制は、GitHub の契約プランによってできることが変わる。

### 全プラン共通（同梱済み）

`.github/workflows/branch-guard.yml` が production 向け PR の head ブランチを検証し、`release/*`・`hotfix/*` 以外なら CI を赤にする。
アプリ単独のリリース（`release/<アプリ>/<バージョン>`）からの PR は、変更が `apps/<アプリ>/` の中に収まっているかも検査する。

> **注意**: Free プランのプライベートリポジトリでは Required status checks が使えないため、これは「赤い ✗ による可視化」であり物理的なマージブロックではない。ただし本テンプレートではマージ操作の主体がかなりの割合で AI（Claude）であり、AI は「CI が赤の PR はマージしない」を守るため実効性は高い。

### 対応プラン（Pro / Team / Enterprise、またはパブリックリポジトリ）

Rulesets で強制できる。同梱の定義を取り込む:

```bash
gh api repos/{owner}/{repo}/rulesets \
  --method POST \
  --input .github/rulesets/production.json
```

内容: production の削除・force push 禁止、PR 必須（**承認は 0 件**）、Required status checks（`guard` / `ci / ci`）。
`hotfix/*` の緊急セルフマージを許す場合は、取り込み後に UI で bypass 設定を調整する。

⚠️ **承認を既定で 0 件にしている理由。** 派生プロジェクトでは、`production` へのマージ（リリース）は
人が判断する（`.claude/rules/merge-flow.md`「PR を出して、マージまで進める」）ので、**マージボタンを押す人間が既に
ゲートになっている**。ここを 1 件以上にすると、もう 1 人の人間を要求することになり、レビュー担当が
実質 1 人の構成では**自分の PR を自分で承認できない**（GitHub の仕様）ため、出した PR が軒並み
マージできなくなる。

承認 0 件でも、**PR 必須（直接 push 禁止）と Required status checks は効く** — この ruleset の
主目的である「赤い PR をマージできなくする」は保たれる。複数人でレビューを回すプロジェクトは、
取り込み後に UI で 1 以上へ上げる（`hotfix/*` の bypass 設定と同じ扱い）。そのとき
**`require_last_push_approval` を同時に有効にしないこと** — 「最後の push を pusher 以外が
承認していること」を要求するルールで、承認者が 1 人しかいない構成では同じデッドロックが再発する。
自動マージとの噛み合わせは `.claude/docs/dependencies.md`「決めていること」を参照。

**既に `1` で取り込んでいるリポジトリは、この JSON を直しても変わらない**（ruleset は
リポジトリ外の状態。`yarn setup` も同名の ruleset があれば skip する）。UI か、この節の後半の
`gh api repos/{owner}/{repo}/rulesets/{id} --method PUT` で下げる。

`release/*` / `hotfix/*` も同じ仕組みで塞ぐ:

```bash
gh api repos/{owner}/{repo}/rulesets \
  --method POST \
  --input .github/rulesets/release.json
```

内容: `release/**` と `hotfix/**` の更新を PR 必須にする（承認は 0 件。`fix/*` → `release/*` の
PR フローはそのまま動く）。**ブランチの作成は禁止していない**ので、`production` から切って
`feat/*` をマージした結果の初回 push は従来どおり通り、以降の直接 push だけが塞がれる。

⚠️ **`hotfix/*` も対象に含めている。** `hotfix/*` への push も staging への自動デプロイを
発火するため（`deploy.yml`）、理由は `release/*` と同じ。ただし緊急対応中に「作成 push のあと
もう 1 コミット直して push」ができなくなるので、hotfix を急ぐ運用なら取り込み後に
`bypass_actors`（リポジトリ管理者ロール）を UI で足しておく。`pre-git-guard.sh` は
`release/*` / `hotfix/*` どちらへの push でもユーザーに確認を求めるので、ローカル側の扱いは揃っている。

これを入れないと、「`release/*` への直接コミット・push は禁止」は `pre-git-guard.sh` の
承認確認だけで支えられていることになり、GitHub UI や他のクライアントからは素通りする。
`release/*` への push は staging デプロイを発火するため、未レビューの変更がそのまま
staging に載る経路になる。

`yarn setup`（`scripts/setup.sh`）もこの定義を取り込む。**保護の定義はこのファイルが正**で、
legacy の branch protection API とは二重管理にしない（required check 名が片方だけ古いと、
production への PR が存在しないチェックを待ち続けてマージできなくなる）。

⚠️ **required status check の名前は CI の呼び方で変わる。**

| CI の形 | 報告されるチェック名 |
|---|---|
| 参照形（`uses: geckou/project-starter/.github/workflows/ci.yml@v1`） | `ci / ci` |
| `ci.yml` が `pull_request` で直接動く（テンプレート本体・未移行の派生） | `ci` |

`setup.sh` は `ci.yml` の中身を見てこの名前を決めてから POST する。上の JSON に書いてあるのは
参照形の値なので、**手で `gh api` を叩くときは自分の構成に合わせて書き換えること。**

⚠️ **ruleset はリポジトリ外の状態**で、JSON を直しても既に取り込み済みのリポジトリには届かない。
CI を参照形へ移行したら（`scripts/adopt-references.mjs`）、GitHub 側の required check 名も
`ci / ci` へ更新する必要がある。

```bash
# 取り込み済みの ruleset を確認して、中身（required check の名前、承認数など）を直す
gh api repos/{owner}/{repo}/rulesets
gh api repos/{owner}/{repo}/rulesets/{id} --method PUT --input -
```

### Free プランのプライベートリポジトリの場合

マージ操作の強制はできない。branch-guard の可視化と運用規律（`.claude/rules/git.md` のマージルール）に依存することを、チームで共有しておく。

## CI の配布（reusable workflow）

`.github/workflows/ci.yml` は **reusable workflow**（`on: workflow_call`）として書いてある。
派生プロジェクトは中身をコピーせず、参照 1 行だけを持つ。

```yaml
# 派生プロジェクトの .github/workflows/ci.yml
name: CI

on:
  pull_request:
    branches: [production, 'release/**', 'hotfix/**']

jobs:
  ci:
    uses: geckou/project-starter/.github/workflows/ci.yml@v1
```

**呼ぶ側に `concurrency` を書かないこと。** reusable workflow の `concurrency` は
呼び出し元のコンテキストで評価されるため、呼ばれる側（テンプレートの `ci.yml`）が宣言している
`ci-${{ github.ref }}` と group 名が一致する。run が自分自身の group を奪い、**ジョブを 1 つも
起こさないまま数秒で failure** になる（jobs 0 件・ログもアノテーションも無い）。連続 push の
打ち切りは呼ばれる側が持っているので、書かなくても挙動は変わらない。

**既に参照方式へ移行済みの派生には、この修正が Template Sync では届かない。**
派生の `ci.yml` は派生側の `.templatesyncignore` に載っていて上書きされないため、
`node scripts/adopt-references.mjs --repo <派生のパス>` を流し直す必要がある
（冪等なので、他の設定が推奨形なら差分は `ci.yml` だけになる。`--force` は要らない）。

`hotfix/**` を落とさないこと。`.github/rulesets/release.json` は `hotfix/*` にも PR を
必須にしているので、トリガーから外すと**緊急対応のときだけ** type-check / lint / test が
走らない PR ができる（required check が無いので、そのままマージできてしまう）。

**チェック内容の修正が、各派生での取り込み作業ゼロで行き渡る。** ルールテストの追加や
`firebase-tools` の版が無いときのフォールバック（→ #381）のような修正は、テンプレート側の 1 コミットで全派生に効く。
Template Sync のファイルコピーと違い、コンフリクトも発生しない。

### 切り替え手順（派生プロジェクト側）

既存の派生プロジェクトの切り替えは **`scripts/adopt-references.mjs`** が行う。

```bash
node scripts/adopt-references.mjs --repo <派生プロジェクトのパス> --dry-run
node scripts/adopt-references.mjs --repo <派生プロジェクトのパス>
```

スクリプトがやること:

1. `.github/workflows/ci.yml` を上の推奨形で**生成する**
2. `.templatesyncignore` に `.github/workflows/ci.yml` を追加する
   （テンプレート側の実体で上書きされないようにするため）
3. `renovate.json5` を生成する（`apps/mobile` があれば `//renovate/mobile` も `extends`）
4. テンプレートとの設定差分を埋める（`.prettierignore` の生成ファイル除外）
5. 第0層の設定（ESLint / Prettier / commitlint）を参照形にする（下記）
6. 残る手動作業（下記）を印字する

**既存の `ci.yml` を書き換えるのではなく生成する**のは、古いトリガーを引き継がないため。
`production` への push をトリガーに残すと、`deploy.yml` が同内容のチェックを実行するので
**check が二重に走る**。層構成は実ファイル（`apps/mobile/` の有無）で判定するので、
`layers.json` を持たない古い派生でも動く。冪等なので、途中まで手作業で移行済みでも流してよい。

#### 第0層の設定（`packages/*-config`）の参照化

ESLint / Prettier / commitlint も npm パッケージの参照に切り替える
（→ `packages/README.md`「第0層の設定は npm パッケージで配る」）。

- 各ワークスペースの `eslint.config.mjs` を生成する。プリセットは `package.json` の依存で
  決める（`next` → `/next`、`expo` → `/expo`、それ以外の TypeScript パッケージ → `.`）
- `.prettierrc.cjs` を生成し、**古い `.prettierrc` を削除する**。Prettier は `.prettierrc` を
  `.prettierrc.cjs` より先に読むため、両方あると参照が効かず古いコピーが黙って使われ続ける。
  `tailwindStylesheet` は既存の値を引き継ぐ
- `commitlint.config.cjs` を参照形にする
- `package.json` の依存を入れ替える（`@geckou/*-config` を足し、実体だった
  `eslint-config-next` / `typescript-eslint` / `prettier-plugin-tailwindcss` 等を外す）。
  `yarn.lock` が古くなるので、`yarn install` が残作業として印字される

**独自ルールを足している設定ファイルは書き換えない。** テンプレートの既知の形
（現行の参照形か、移行前に配っていた形）と一致しないものは差分を印字して人に渡す。
**そのとき、その設定が必要とする依存も消さない**（独自の `eslint.config.mjs` を残したまま
`typescript-eslint` を外すと lint が落ちる）。上書きしてよいと分かっているときだけ
`--force` を付ける。

スクリプトが**やらない**こと（人にしかできない・触るべきでない）:

- Renovate App のインストールと Silent mode の解除、Dependency graph / Dependabot alerts の
  有効化（→ `.claude/docs/dependencies.md`「派生プロジェクトでの前提」）
- Template Sync の設定
- ルート `package.json` の `resolutions`。派生ごとに値が違うため触らない
  （→ `.claude/docs/dependencies.md`「配れないもの」）。依存フィールドだけを書き換える
- `yarn install`（`yarn.lock` の更新）。依存を入れ替えたときだけ残作業として印字される

新規プロジェクトはこの手順を `/init-project` に含めてある。

### 依存更新（Renovate）の PR は branch-guard の例外

`renovate/*` から `production` への PR は `branch-guard.yml` が許可する。依存更新は
プロダクトの機能変更ではなく、リリース単位に束ねる意味が薄いため。

ただし **`production` へのマージは本番デプロイを発火する**ので、マージのタイミングは人が選ぶ
（自動マージは既定で無効。`.claude/docs/dependencies.md` 参照）。

### バージョンの進み方

`@v1` は `.github/workflows/release-tag.yml` が `production` の先頭へ進める浮動タグ。
**`.github/workflows/` が変わったときだけ**動く（このタグで配られるのはワークフローだけのため。
下の「配られるのはワークフローだけ」を参照）。

**互換性を壊す変更ではタグが進まない。** 見るのは `<今のメジャータグ>..HEAD`、つまり
**まだ昇格していないコミット全部**で、`push` で入った分だけではない。判定は
Conventional Commits の書式に限る（件名の `type!:` か、本文の**行頭**の
`BREAKING CHANGE:` / `BREAKING-CHANGE:` フッター）。本文中に語が現れるだけでは止まらない
（この仕組みを説明したコミットが自分で自分を止めてしまうため）。
「タグを進めない = 派生に配らない」という判断をこの仕組みで表現できる。

⚠️ **起動は `.github/workflows/**` の変更に絞られているのに、ゲートは範囲内の全コミットを
見る。** そのため `scripts/` だけを変えた `feat!:` が入っていると、その後にワークフローを
直しても昇格が止まり続け、修正が `v1` に届かない。破壊的変更を入れたら次のメジャータグを
切ること。

進めるのは **今あるメジャータグのうち最大のもの**。破壊的変更を入れたら `v2` を手で切る
（`git tag v2 && git push origin v2`）。以後の昇格は `v2` に移り、`v1` は破壊的変更の手前で
止まったまま残るので、参照を更新していない派生プロジェクトは壊れない。

### 配られるのはワークフローだけ（スクリプトは呼び出し元のもの）

reusable workflow の `actions/checkout` は**呼び出し元のリポジトリ**をチェックアウトする。
つまり `bash scripts/test-hooks.sh` のようなステップが実行するのは、**派生プロジェクト側の
`scripts/`**（Template Sync で配られたもの）であって、`@v1` が指すテンプレートのものではない。

- `release-tag.yml` が `v1` を進める対象を `.github/workflows/**` に限っているのはこのため
- 新しいスクリプトに依存するワークフローの変更は、**スクリプトの同期が先**になる。
  `ci.yml` はスクリプトが無くても落ちないよう `hashFiles` で存在を見てから実行する

### 層構成の違いは実行時に判定する

呼び出し元の層構成は、`ci.yml` が実ファイルを見て判定する。`layers.json` を持たない
派生プロジェクトでも正しく動き、1 つのワークフローがどの構成からでも呼べる。

| 判定 | 見るもの |
| --- | --- |
| Expo の型生成 | `apps/mobile/` の有無（ワークスペース名も `package.json` から読む） |
| ルールテスト | `tests/*rules*.test.ts` の有無（`firestore.rules` があってもテストが無ければ走らせない） |
| Hook Test / Layer Check | 対応するスクリプトの有無（`hashFiles`） |

**古い派生プロジェクトからも呼べる。** `scripts/format.sh` やルールテストのスクリプトが
まだ Template Sync で届いていない構成では、`yarn format:check` / `yarn test:rules` に
フォールバックする（スクリプトは呼び出し元のものが実行されるため、届いていないことがある）。

### 対象外

`deploy.yml` は派生ごとにシークレットとデプロイ対象が違うため、reusable にせずファイル同期のまま残す。
`branch-guard.yml` / `template-sync.yml` も同様（リポジトリ固有の設定に依存する）。

## PR タイトルの検証

`.github/workflows/pr-title-lint.yml` が PR タイトルを commitlint の設定
（`commitlint.config.cjs`）で検証する。**squash merge のコミットメッセージは PR タイトルから
作られる**が、commitlint（`.husky/commit-msg`）も `pre-git-guard.sh` もローカルのコミットしか
見ないため、ここだけ検証が抜けていた。

可読性だけの問題ではない。`release-tag.yml` の破壊的変更ゲートは squash コミットの件名
（`type!:`）と本文のフッターを読んで `v1` を進めるかどうかを決めるので、**タイトルが規約から
外れると互換性の判断が効かなくなる**。

**必須チェックにはしない。** 「規約違反は警告のみでコミットをブロックしない」という方針
（`.claude/rules/git.md`）に揃え、`.github/rulesets/production.json` の required status checks にも入れていない。
ただし AI がマージするときは、赤いチェックが 1 つでも残っていればマージしない（`pre-git-guard.sh` が
緑でないチェックのある PR のマージをブロックする）。

これも reusable workflow として参照できる。

```yaml
jobs:
  pr-title:
    uses: geckou/project-starter/.github/workflows/pr-title-lint.yml@v1
```

## Copilot の自動レビュー

PR を開いたときのレビューを手で依頼しなくて済むよう（直して push したあとの再レビューは依頼する）、**Copilot code review を ruleset で常時 ON にする**。
定義は `.github/rulesets/copilot-review.json`。取り込みは production の保護と同じ手順:

```bash
gh api repos/{owner}/{repo}/rulesets \
  --method POST \
  --input .github/rulesets/copilot-review.json
```

`production.json` と分けているのは、対象が違うため。マージ保護は `production` 向けの PR だけを
守ればよいが、レビューは `feat/* → release/*` を含む**全ての PR**に欲しい
（`ref_name.include` が `~ALL` なのはそのため。ここで指す「全ブランチ」は PR の**マージ先**）。
`production.json` は Pro 以上のプランでないと効かないが、こちらは Copilot 側の要件だけで動くので、
片方だけ取り込む構成にもできる。

パラメータの既定値と、変えたくなる場面:

| パラメータ | 既定 | 意味 |
| --- | --- | --- |
| `review_on_push` | `false` | PR を開いたときだけレビューする。`true` にすると push のたびに走る（差分が細かいうちに気付けるが、コメントとコストは増える）。`false` のまま指摘を直したら、再レビューは手で依頼する（→「PR を出してからマージまで」） |
| `review_draft_pull_requests` | `false` | Draft のうちはレビューしない。`true` にすると人にレビューを頼む前に机上のミスを拾える |

レビューの観点と言語は `.github/copilot-instructions.md` が決める。Copilot code review が
使えるプラン・組織設定でない場合は取り込みが失敗する（その場合は `.github/workflows/claude.yml`
の auto-review だけで運用する。両方入れて二重にレビューさせてもよい）。auto-review だけの構成では
Copilot のレビューが無いので、AI はマージまで進めず PR を出して止める（`.claude/rules/merge-flow.md`「止める条件」）。
フックもマージを止めるので、リリースを含めて人が GitHub の画面でマージする。

## PR を出してからマージまで

`.claude/rules/merge-flow.md`「PR を出して、マージまで進める」の 4・5 の手順で使うコマンド。何がリリースで、どこで
止めるかは `.claude/rules/merge-flow.md` が正。

### Copilot のレビューを待つ

Copilot のレビューは PR を開いてから数分で届く。最新のレビューが最新のコミットに対するものかを見る。

```bash
gh pr view <番号> --json headRefOid --jq .headRefOid
gh api "repos/{owner}/{repo}/pulls/<番号>/reviews?per_page=100" \
  --jq '[.[] | select(.user.login == "copilot-pull-request-reviewer[bot]")] | last | {id, commit_id, body}'
```

`commit_id` が最新のコミットと違えば、まだ来ていない（1 分おきに見る）。15 分待っても来なければ
下の再依頼を 1 度だけ行い、それでも来なければ止めてユーザーに伝える。

### 指摘を読んで直す

行への指摘に加えて、会話欄のコメントとレビューの本文（`gh pr view <番号> --comments`）も読む。
Claude の自動レビュー（`claude.yml`）の指摘や、人の「マージを待って」はここに出ることがあり、
フックはここまでは見ない。人の判断が要ることが書かれていれば止める。

```bash
gh api "repos/{owner}/{repo}/pulls/<番号>/reviews/<レビューの id>/comments?per_page=100" \
  --jq '.[] | {id, path, line, body}'
```

- 正しい指摘は直す。差分の外にある同じ形の箇所も探して直す（同じ指摘を次の回でもらわないため）
- 同意できない指摘は、その指摘に理由を返信する（理由は差分から読めるよう、コメントか命名にも入れる）。
  **そのスレッドは resolve しない**。退けるかどうかは人の判断なので、スレッドが残ることでマージが止まる
  - `gh api -X POST "repos/{owner}/{repo}/pulls/<番号>/comments/<指摘の id>/replies" -f body='<理由>'`
- 直したら DoD を通し、セルフレビュー（`/review`）を指摘がなくなるまで回してから push する
- **直した**自動レビュー（Copilot など bot）の指摘のスレッドは、返信せずに resolve する（返信は「同意できない」の
  印で、返信のある未解決のスレッドはフックが人の判断に回す）。**人（本人を含む）が始めたスレッドは
  resolve しない**。直しても残し、直したことをユーザーに伝える（resolve するかは人が決める）。Copilot は再レビューで同じ指摘を繰り返さないので、
  最新のレビューが 0 件でも、前の回の指摘が残っていないかはスレッドでしか分からない
  （`pre-git-guard.sh` は resolve していない自動レビューのスレッドが残っていれば、outdated でも止める。
  指摘した行が変わっただけで直ったとは限らないため）
- Copilot の旧形式の総評にある「信頼度が低くて伏せた指摘（Comments suppressed due to low confidence）」は
  指摘に数えない。読んで、直すべきものがあれば直す

```bash
# スレッドの id（PRRT_…）と状態
gh api graphql -f query='query($o: String!, $r: String!, $n: Int!) { repository(owner: $o, name: $r) {
  pullRequest(number: $n) { reviewThreads(first: 100) { nodes { id isResolved isOutdated
  comments(first: 1) { nodes { author { login } body } } } } } } }' \
  -F o='{owner}' -F r='{repo}' -F n=<番号>
gh api graphql -f query='mutation($id: ID!) { resolveReviewThread(input: {threadId: $id}) { thread { isResolved } } }' \
  -f id=<スレッドの id>
```

### もう一度レビューを依頼する

`review_on_push` が `false`（既定）なので、push しただけでは再レビューされない。

```bash
gh pr edit <番号> --add-reviewer @copilot
# 古い gh で @copilot を受け付けないときは REST で
gh api -X POST "repos/{owner}/{repo}/pulls/<番号>/requested_reviewers" \
  -f 'reviewers[]=copilot-pull-request-reviewer[bot]'
```

最新のコミットに対するレビューで、**行への指摘が 0 件**、総評が「Approval recommended」（旧形式なら
「generated no comments / no new comments」）になるまで繰り返す（10 回回しても尽きなければ止める）。総評が「Changes recommended」なら直して再依頼する。
「Needs a closer look」は回しても消えない（静的なレビューで確かめられない点がある）ので止める。
同意できずに返信した指摘（resolve していないスレッド）が残っていれば、それも人の判断なので止める。
人が退けるときは、ユーザーが「退けてマージしてよい」と言ってから `gh pr merge` を実行し、スレッドは
resolve せずにフックの確認で承認してもらう。先に resolve した場合は、
同じコミットのまま Copilot に再レビューを依頼すると、指摘 0 件のレビューで関門を通る。

### マージする

```bash
gh pr checks <番号>                                  # 全部緑か（実行中なら待つ）
gh pr view <番号> --json headRefOid --jq .headRefOid # レビューと CI を確かめたコミット
gh pr merge <番号> --squash --match-head-commit <その SHA>
```

`--match-head-commit` は、確かめたあとに push されたコミットを一緒にマージしないため（違えば
GitHub が断る）。マージは他のコマンドと繋げず単独で実行し、`--delete-branch` は付けない。

`pre-git-guard.sh` がマージの手前で同じ条件（リリースでないこと・このリポジトリの自分の PR・
`--match-head-commit` が最新コミット・CI が緑・Copilot の最新レビューが最新のコミット宛てで
指摘 0 件・総評・未解決のスレッド）を確かめる。自分で直せる理由なら
ブロックして理由を返し、人の判断が要るもの・確かめられないものはユーザーの承認を求める。どちらも
迂回せず理由を直す。リリースの PR は人がマージする（頼まれたときだけ Claude が実行し、フックの確認で
承認してもらう）。人の判断が要る理由と Claude が直せる理由が両方あるときは、直せる理由が先に返る。例外は、返信して残した
自動レビューの指摘と、PR の情報が取れない・open でないなど確かめられないもので、その時点で承認を求める
（後ろの検査は見ない）。承認の画面には、それまでに
見つかった人の判断が要る理由がすべて並ぶ。

`.claude/settings.json` は `"permissions": {"allow": ["Bash(gh pr merge:*)"]}` で `gh pr merge` を許可しているので、
フックが通したマージは確認なしで実行される。許可していても、フックが止める（deny / ask）ものはそのまま止まる。
毎回確認したい場合は、`settings.local.json` の `"permissions": {"ask": ["Bash(gh pr merge:*)"]}` で上書きする
（ask は allow より優先される）。

## Template Sync の有効化（派生プロジェクト）

親テンプレートの更新を週次で PR として取り込む（`.github/workflows/template-sync.yml`）。
ワークフローは同梱されているが、**認証情報を登録するまで動かない**。未登録のまま動かすと
CI が 1 つも走らない PR を作り続けることになるため、最初のステップで明示的に落としてある。

GitHub App と PAT のどちらでも動く。**App を推奨**する。

| | 同期 PR の作成者 | 紐づく先 | 期限 |
| --- | --- | --- | --- |
| GitHub App | bot | Organization / 個人アカウント | 秘密鍵に期限なし |
| PAT | トークンの持ち主 | 個人アカウント | あり（切れると毎週失敗に戻る） |

App のインストールトークンは 1 時間で失効するため Secrets には置けず、実行時に生成する。
登録するのは秘密鍵と Client ID であって、トークンそのものではない。

PAT だと、詰まる／詰まらない以前に次の2つが常時ついて回る。

- **承認を必須にしていて、承認できる人が他にいないと詰まる。** 自分の PR は自分で承認できないため、
  `required_approving_review_count` を 1 以上へ上げていて、かつ承認者がトークンの持ち主しか
  いない構成では、毎週マージできない PR ができる（既定は 0 なので、上げていなければ
  詰まりはしない。→「マージルールの強制」）
- **帰属が嘘になる。** cron が取り込んだものが、人の判断として履歴に残る

### 先に `template-sync` ラベルを作る

ワークフローは同期 PR に `template-sync` ラベルを付ける（`pr_labels`）。
`AndreasAugustin/actions-template-sync` は**ラベルが無ければ作りに行くが、失敗しても警告だけ出して
先へ進み**、そのあとの `gh pr create --label` でラベルが見つからず PR の作成に失敗する
（v2.5.3 のソースで確認）。

ラベル作成に必要な権限は**未確認**だが、下で設定する権限（Contents / Pull requests）だけの
トークンでは作れない可能性がある。そうだとすると、App 側に `Issues: Read and write` を足す形でも
避けられるはず。

scaffold 直後のリポジトリにこのラベルは無いので、先に作っておくのが確実。
**`yarn setup` が、同期される設定の前提になっているラベルをまとめて作る**（不足分だけ。既にある
ラベルには触らない）。ラベルはリポジトリの状態であってファイルではないので、Template Sync でも
`/init-project` でも届かない。

| ラベル | 要求しているもの |
|---|---|
| `template-sync` | `.github/workflows/template-sync.yml` の `pr_labels` |
| `dependencies` / `security` | `renovate/default.json` |
| `task` / `from-downstream` | `.github/ISSUE_TEMPLATE/` |
| `agent-question` | 任せた作業の確認事項（`.claude/rules/agents.md`「判断が要る点の積み方」。GitHub の既定の `question` は人や Issue フォームも使うので、エージェント専用のラベルにしている） |

手で作るなら次のとおり。

```bash
gh label create template-sync
```

### GitHub App を使う場合（推奨）

1. **App を作る** — Organization settings > Developer settings > GitHub Apps > New GitHub App
   （個人アカウント所有にするなら Settings > Developer settings > GitHub Apps）
   - Repository permissions: **Contents: Read and write** / **Pull requests: Read and write** /
     **Workflows: Read and write**
   - **Webhook の Active のチェックを外す**（このワークフローは webhook を使わない）
   - 親テンプレートは public なので、読み取り用の追加権限は要らない

   `Workflows` が要るのは、同期の対象に `.github/workflows/` が入るため。無いと取り込み自体は
   進んで、最後の push だけが
   `refusing to allow a GitHub App to create or update workflow ... without 'workflows' permission`
   で弾かれる。**権限を後から足した場合は、インストール側で変更を承認するまで反映されない**
   （Organization settings > GitHub Apps に「Review request」が出る）。
2. **Client ID を控え、Private key を生成する**（`.pem` がダウンロードされる）
3. **インストールする** — 作った App をインストールし、対象を派生リポジトリに絞る
4. **登録する** — Client ID は Variables、秘密鍵は Secrets（置き場所が違う）

   ```bash
   # 秘密鍵。改行ごと渡す必要があるので、貼り付けずにファイルから読ませる
   gh secret set TEMPLATE_SYNC_APP_PRIVATE_KEY < path/to/key.pem
   ```

   Client ID は Settings > Secrets and variables > Actions > **Variables** タブで
   `TEMPLATE_SYNC_APP_CLIENT_ID` として登録する（Secrets タブではない）。
5. **確認する** — Actions > Template Sync > Run workflow
   - PR ができたら、**作成者が bot になっていること**を見る
   - 同期 PR の head は `chore/template_sync_<ハッシュ>` で、`branch-guard.yml` がこれを
     `production` への PR の例外として明示的に許可している（だから guard が緑になる）

   ⚠️ **ジョブが緑でも PR が 0 件のことがある。** 3 通りある（v2.5.3 のソースで確認）。

   1. テンプレート側に新しいコミットが無い（取り込み済み）
   2. 取り込んだ結果に差分が無い
   3. **同名の同期ブランチが remote に残っている** — 前回の実行が PR の作成だけ失敗すると、
      ブランチは push 済みで PR だけ無い状態になる。この状態では以降の実行が
      「ブランチがあるので何もしない」で緑のまま終わり、テンプレート側の HEAD が動くまで
      PR が作られない。残った `chore/template_sync_*` ブランチを消してから再実行する

   1 と 2 は正常だが、3 は詰まっているので区別する。初回は PR ができるところまで見届ける。

⚠️ **Variables / Secrets を Organization に置くと、全リポジトリに継承される。** 落ち方が
2 通りあるので、置く順番に注意する。

- `TEMPLATE_SYNC_APP_CLIENT_ID` だけを先に Org へ置く → まだ秘密鍵の無いリポジトリが
  「App の設定が片方だけです」で落ちる（設定漏れを PAT で黙って隠さないための挙動）
- 両方を Org へ置く → App を未インストールのリポジトリで、トークン生成のステップが落ちる

**App を対象リポジトリへインストールしてから、両方をまとめて置く。**
リポジトリ単位で登録するぶんには、他のリポジトリに影響しない。

**つまずきやすいところ**: 秘密鍵の改行が落ちていると、トークン生成のステップだけが落ちる。
エラーメッセージからは鍵の問題だと読み取りにくいので、`gh secret set ... < file` の形で入れる。

### PAT を使う場合

App を作れないとき（Organization の owner 権限が無い、個人リポジトリで scaffold した等）の代替。

Settings > Developer settings > Personal access tokens > **Fine-grained tokens** で作る。
Repository access に対象リポジトリ、権限は **Contents: Read and write**、
**Pull requests: Read and write**、**Workflows: Read and write**（Metadata は自動で付く）。
`Workflows` は App と同じ理由で要る（同期の対象に `.github/workflows/` が入る）。

```bash
gh secret set TEMPLATE_SYNC_TOKEN
```

⚠️ **未確認**だが、Organization 所有のリポジトリでは組織側が fine-grained PAT を許可している
必要があり、ポリシーによっては組織オーナーの承認待ちになる。そうだとすると
「owner 権限が無いから App を作れない」という状況では、この代替も通らない。

期限が切れると毎週の実行が失敗に戻る。更新を促す仕組みは無いので、期限を長めに取るか
カレンダーに入れておく。App へ移るときは、秘密鍵を Secrets、Client ID を Variables に
**両方まとめて**足す（片方だけだと「App の設定が片方だけです」で落ちる）。ワークフローは
App があればそちらを優先するので、`TEMPLATE_SYNC_TOKEN` は残っていても使われない。

### なぜ `GITHUB_TOKEN` では駄目か

`GITHUB_TOKEN` が起こしたイベントは新しいワークフローを起動しない、という GitHub の仕様がある。
そのままだと同期 PR で ci / branch-guard / docs-check が一切走らず、required status check
（`guard` / `ci / ci`）が Expected のまま埋まらないため、マージできない PR になる。
PR にワークフローを起こすために、外部のトークンが要る。

なお、取り込み元（親テンプレート）の**読み取り**は `github.token` で行う。親は public で足りるうえ、
App のインストールトークンは `owner` / `repositories` を指定しない限り自リポジトリにしか
スコープされないため、別リポジトリを読む経路には使えない。

### 取り込み対象外にする

**派生プロジェクトで書き換えたファイルは、自分の `.templatesyncignore` に足す。**
テンプレート同梱の `.templatesyncignore` には「プロジェクトごとに違うもの」（`apps/` `packages/`・
Firebase 設定・`layers.json`・`.claude/hooks/config.sh` ほか）が入っているが、
**そこに無いファイルは全て同期される。** 書き換えたまま足さないでいると、同期 PR が
テンプレートの版を持ってくる（`scripts/deploy.sh` がこれに当たる）。

```
# .templatesyncignore の**末尾**（`# template-only:end` より後ろ）に足す
scripts/deploy.sh
```

`# template-only:start` / `:end` の内側は**テンプレート本体だけが持つファイル**の一覧で、
`scripts/check-docs.sh` と `scripts/test-docs-downstream.sh` がその意味で読む。派生が
自分の版を持つファイルは外側（末尾）に置く。`.github/workflows/ci.yml` を参照方式にした派生では
`scripts/adopt-references.mjs` が同じ場所へ自動で足すので、こちらは手作業が要らない
（→「切り替え手順（派生プロジェクト側）」）。

**効き始めるのは `production` に入ってから。** ワークフローの `actions/checkout` は ref 未指定＝
デフォルトブランチを見るため、作業ブランチに足しただけでは次の同期に効かない（リリースに載せる）。
すでに開いている同期 PR にも遡って効かないので、そちらは PR 上で戻す。

一度入れば残る。`AndreasAugustin/actions-template-sync` は同期のたびに**除外ファイル自体を
派生側の版へ戻してから**除外を適用する（`template-sync.yml` がピン留めしている v2.5.3 のソース
`src/sync_template.sh` の `restore_templatesyncignore_file` で確認）。

> ⚠️ **同じ理由で、テンプレート側が `.templatesyncignore` に足した行は派生に届かない。**
> 除外の追加（`template-only` に入る本体専用スクリプト等）は同期で配られないため、
> 古い派生には本体だけが持つファイルが流れ込み、`ci.yml` がそれを検出して実行してしまう。
> テンプレートの `.templatesyncignore` と自分のものを、ときどき突き合わせること。
>
> **既存の派生が自分で足すもの**（テンプレート側では除外済み。届かないので手で足す）:
>
> ```
> tests/              # ルールのテスト。ルール本体は同期対象外なのに、それを検証する
>                     # テストだけが配られると ci.yml のルールテストが有効になり、
>                     # テンプレート前提の assertion で必ず落ちる
> .template-version   # どこまで取り込んだかの記録（本体は持たないので実害は無い）
> ```
>
> **逆に、`template-only` の範囲にあるファイルが派生に残っていたら削除する。** 同期では
> 更新も削除もされないので、テンプレート側で直しても（例: `publish.yml` へのリポジトリガード
> 追加）古い版のまま動き続ける。削除する一覧は `/init-project` の §3.6。

**書き換えていないなら足さない。** テンプレート側の修正が届かなくなるうえ、
`check-docs.sh` がそのパスへの言及を参照切れとして検査しなくなる
（同期では埋めようがないパス、という扱いになるため → `.claude/docs/hooks.md`）。

### どこまで取り込んだかの記録（`.template-version`）

同期 PR がマージされると、テンプレート側のハッシュは**同期 PR の本文にしか残らない**
（action の既定の本文が `Merge <repo> <hash>`。`pr_commit_msg` はこのリポジトリで上書きして
あり、ハッシュを含まない）。そのままだと「この派生はテンプレートのどの時点か」を、
マージ済み PR を遡らないと言えない。

そこで `template-sync.yml` が同期 PR のブランチへ `.template-version` を書き、
同じ PR に載せる。**値の行は 1 行だけ**（残りは、読む人がファイル単体で意味を取れるよう
置いた説明コメント）。

```
# （記録の意味を書いた説明コメント）
synced_commit: <テンプレート側のコミットハッシュ>
```

**意味は「ここまで同期した」であって「テンプレートと同一」ではない。**
`.templatesyncignore` の除外・派生で外した層・コンフリクト解決で落とした差分は
この記録に現れない。親リポジトリへの報告（`bug_report.yml` の「取り込み済みのテンプレート」欄）
はこの値を貼る。

手で編集しない。書き換えても次の同期 PR が上書きする。

**既存の派生には、次の同期 PR から載る。** ワークフローは派生リポジトリの既定ブランチに
あるものが実行されるので、この変更を運んでくる同期 PR 自体は**古いワークフローが作る**
（＝記録は付かない）。マージした次の同期から付き始める。テンプレート側に更新が無くて
同期 PR が出ないあいだは作られないままなので、早く欲しければ Actions > Template Sync >
Run workflow を手で叩く。

> `.templatesyncignore` への追加は**新しく scaffold した派生にしか届かない。** 既存の派生は
> 自分の `.templatesyncignore` が同期のたびに復元されるため（→「取り込み対象外にする」）、
> テンプレート側で足したこの行は入らない。もっとも、テンプレート本体は `.template-version`
> を持たないので、入らなくても上書きは起きない。この行が効くのは、本体が将来同名の
> ファイルを持ったときだけ。

## ブランチ名とコミットメッセージの補足

`.claude/rules/git.md` には規則そのものを置き、その理由と例外の扱いをここに書く。

`claude/*` の扱い（ハーネスが作るブランチで自分では切らない。検査の免除範囲）は
「作業ブランチの切り方 > 機械的な強制」を参照。

### `chore/` の使いどころ

依存更新・パッケージのバージョン上げ・設定変更など、**機能でもバグ修正でもない作業**に使う
（コミットの type `chore` に対応する。デプロイ先は無い）。

### コミットメッセージ規約を守る動機

commitlint（`.husky/commit-msg`）は検証するが、**規約違反は警告のみでコミットはブロックしない**。
派生プロジェクトでは `release/*` に何が載っているかを `git log` で追う場面が多いため、
type が揃っていること自体が可読性の担保になる。守る動機はそこにある。

ただし **Claude のコミットは `.claude/hooks/pre-git-guard.sh`（PreToolUse）が実行前に検証し、
規約外のメッセージはブロックする**。人を止めるほどの重みはないが、AI が規約を読み飛ばすのは
機械的に防げるため。

**PR タイトルも同じ規約に従う。** squash merge のコミットメッセージは PR タイトルから
作られるが、commitlint もフックもローカルのコミットしか見ない。
`.github/workflows/pr-title-lint.yml` が PR タイトルを同じ設定で検証する（必須チェックには
しない。赤で気付ければ十分）。可読性だけの話ではなく、`release-tag.yml` の破壊的変更ゲートが
squash コミットの件名を読むため、タイトルが崩れると互換性の判断が効かなくなる。
