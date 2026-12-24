# フック（強制ルール）と CI が守る規約

ルールのファイルに書いただけのルールは読み飛ばされうるため、**繰り返し破られるルールは
Hook 化して機械的に強制する**。実体は `.claude/settings.json` + `.claude/hooks/`。

`.claude/rules/tooling.md` にはフックの一覧だけを置き、各フックが何を見るか・どう直すかはここに書く。

| タイミング | フック | 内容 |
|---|---|---|
| SessionStart | `session-start-git-context.sh` | `git fetch origin --prune` を実行し、現在ブランチ・`origin/production` との差分・進行中の `release/*`（アプリ単独のリリース `release/<アプリ>/*` は別に一覧）を文脈に入れる（古い情報のまま作業を始めるのを防ぐ） |
| SessionStart | `session-start-questions.sh` | 未回答の確認事項（`.claude/docs/questions.md`）と、`agent-question` ラベルの open な Issue（サブエージェントに任せた作業の確認事項。→ `.claude/rules/agents.md`「判断が要る点の積み方」）を冒頭の文脈に入れる。Issue は新しい順に 10 件まで（それを超えたら、ほかにもあることだけ出す）。Issue は `gh api` の REST で読む（GraphQL が使えない環境でも動くように）。探す先は `stop-pr-reminder.sh` と同じく remote の URL から決めた `owner/repo`（URL の末尾の `/` とホストのポートは落として読む）で、`gh` が無い / 未認証 / API が失敗したとき、URL から `owner/repo` を作れないとき、ホストが github.com でも `HOOK_PR_GITHUB_HOST` でもないときは、Issue の部分だけ黙って飛ばす（`questions.md` の部分は出す）。ネットワークが詰まったときは 10 秒で切って同じく飛ばす（`timeout` コマンドがあればそれで、無い環境（macOS の既定など）では `sleep` と `kill` の見張りで）。念のため `settings.json` のこのフックにも `"timeout": 15` を付けてある。`GH_HOST` / `GH_REPO` は外して呼ぶ |
| PreToolUse (Bash) | `pre-git-guard.sh` | ブランチ命名（改名・複製を含む）・分岐元・fetch 鮮度・コミットメッセージ形式・husky の迂回（`--no-verify`（commit / push / merge / rebase）、`-c core.hooksPath`、`git config` での設定・`--unset` / `--remove-section`、`HUSKY=0` と、設定を注入する `GIT_CONFIG_COUNT` / `GIT_CONFIG_KEY_n` / `GIT_CONFIG_VALUE_n` / `GIT_CONFIG_PARAMETERS` の前置きと別セグメントでの `export`。読み先を変えるだけの `GIT_CONFIG_GLOBAL` / `GIT_CONFIG_SYSTEM` / `GIT_CONFIG_NOSYSTEM` は対象外）・alias 定義経由の呼び出し・`production` への直接 push と force push と、Claude が直せる理由のある `gh pr merge`（`--match-head-commit` が無い・最新コミットと違う、CI が実行中・緑でない・必須のチェック（`config.sh` の `HOOK_MERGE_REQUIRED_CHECKS`。既定は `CI`）が成功していない、Copilot のレビューが無い・古いコミット宛て・行への指摘がある・総評が Changes recommended・返信も resolve もしていない自動レビューの指摘がある（outdated でも数える）、`--match-head-commit` が 40 桁の SHA でない、テンプレート本体で `--subject` / `--body` の上書きと squash 以外のマージ方法、`--auto`、`--admin`・`--delete-branch`・知らないフラグ・束ねた短縮フラグ、他のコマンドと繋げた形・複数の PR・前置きの `VAR=値` / `env` / `sudo`・引数に引用しない展開・ブレース展開・グロブのある形（値は英数字と `. _ @ / : = + -` か引用した文字だけを読む）・`GH_REPO` / `GH_HOST` / `GIT_DIR` に触れる形・`gh api` でマージの API を叩く形・xargs や置換越しの形（二重引用の値の中の `$(…)` も含む）・`gh api graphql`（完全な URL を含む）に `--input` / `query=@file` / シェル変数で本文を渡す形・書き込み先のエンドポイントが変数や置換の `gh api`・展開できない sh -c / eval の中の形。gh の alias、gh 以外の HTTP クライアント（curl など）からマージの API を叩く形、中身を静的に読めない eval、文字列をシェルへパイプで流す形（`echo '…' | sh`）、GitHub MCP など Bash 以外のツールでのマージは検出しない。マージ済みかを見る `gh api …/pulls/<番号>/merge` の GET は通す。jq が無い環境ではフック全体が何もしないが、マージらしい語（GraphQL を含む）のあるコマンドだけは承認を求める。引用しない heredoc の本文の置換が行をまたぐなど、読み切れない形も承認を求める）を**実行前にブロック**。`sh -c` / `eval` / バッククォートで包んだ形も中身を展開して検査し、`command` / `exec` / `time` / `nohup` / `sudo` と `{ }` / `if` / `then` / `do` などの予約語の後ろにある git も同じ検査に載せる。git 自身やサブコマンド・refspec が置換・グロブで書かれていて判定できない形は拒否する。**サブコマンドの前に、このフックが知らないグローバルオプションが残る形も拒否する**（素通しすると以降の判定が全て外れる＝ fail-open になるため。必要なオプションは `GIT_OPT_WITH_VALUE` / `GIT_OPT_BOOL` に足す。`--version` / `--help` のようなサブコマンドを取らない情報表示は通す）。短縮フラグは束ねた形（`checkout -qb <名前>`）でもブランチ作成として検出する。コミットの可否は同じコマンド内の `checkout -b` / `switch -c` / `checkout <既存ブランチ>` を反映した「コミット時のブランチ」で判定する。分岐元も同じ見方で、ブランチを作るコマンドより前に `&&` で繋いだ `checkout production` / `switch production`（`-q` などのフラグを挟んでもよい）があれば production から切ったものとして扱う（`;` や改行で区切った形は、切り替えが失敗しても分岐が走るので前提にしない）。**ユーザー承認を求める**もの: `release/*` / `hotfix/*` への push と `--prune`、`xargs` / パイプ / 中身を静的に読めない `eval`・`source` 経由の間接実行、`gh pr merge` のうち、リリースの PR（派生では `release/*` 以外へのマージ、テンプレート本体では `production` 以外へのマージ・破壊的変更（タイトル・コミット・PR 本文）・`packages/*/package.json` の変更）と、人の判断が要る・確かめられない PR のマージ（`CLAUDE_PROJECT_DIR` の remote と同じリポジトリの、`gh` が認証しているアカウントが出した、open で Draft でない PR であること・人のレビューの Changes requested が無い・返信して残した自動レビューの指摘と、人（本人を含む）や作成者の分からないアカウントが始めた未解決のスレッドが無い・Copilot の総評が Needs a closer look でない・コミットと変更ファイルが 100 件未満・スレッドが 100 件以下。PR の状態は `gh pr view` / `gh api` に聞き、`gh` が無い・失敗したとき・GraphQL が使えない環境・フックの環境に `GH_REPO` / `GH_HOST` があるときも承認を求める）、ブランチの削除（ローカル / リモート）、作業ブランチとタグへの force push、`feat/*` 同士の取り込み（`merge` / `rebase` / `pull` / `cherry-pick`。自分のブランチを取り込むだけの形は対象外）、アプリ単独のリリース `release/<アプリ>/<バージョン>` の作業ブランチへの取り込み。検査対象は**このリポジトリで git を実行するコマンドだけ**（`gh pr merge` を除く。コマンド中の `cd` / `pushd` / `popd` / `git -C` を解釈し、別リポジトリへの操作と、`gh pr create --body` のような引数に書いたコマンド例は素通しする） |
| PostToolUse (Bash) | `post-git-branch-reminder.sh` | ブランチ作成直後、進行中の `release/*` があればマージ要否の確認を促す（アプリ単独のリリース `release/<アプリ>/*` は対象外） |
| PostToolUse (Edit/Write) | `post-edit-reminder.sh` | `firestore.rules` / `packages/shared` 変更時に検証コマンドをリマインド |
| Stop | `stop-dod-check.sh` | 未コミットのコード変更があれば DoD（type-check / lint / test）を自動実行し、失敗なら終了をブロック |
| Stop | `stop-roadmap-reminder.sh` | 作業があるのに `roadmap.md` 未更新ならリマインド |
| Stop | `stop-questions-reminder.sh` | この作業で確認事項を積んだのに提示していなければ、終了前に一覧を出させる |
| Stop | `stop-pr-reminder.sh` | 作業ブランチが push 済みで、`origin/production` へ未マージのコミットがあるのに open な PR が無ければ終了をブロック（`.claude/rules/merge-flow.md`「PR を出して、マージまで進める」）。PR の有無は `gh` に聞くため、`gh` が無い / 未認証 / API が失敗したときは何もしない。探す先は remote の URL から決めた `owner/repo`（`gh` の既定リポジトリに任せると、比べた remote と別のリポジトリの PR を数えてしまう）。URL から `owner/repo` を作れないときと、ホストが github.com でも `HOOK_PR_GITHUB_HOST` でもないときも何もしない。`production` と `release/*` は対象外（`release/*` への push はデプロイであって、`production` への PR は後から出す）。open な PR が無くても、**マージ済みの PR の先端（`headRefOid`）がブランチの先端と同じ**なら、PR の base を問わず通す（典型は QA 修正の `fix/*` → `release/*` をマージした後、`release/*` → `production` がまだの状態。base の祖先かどうかでは見ないのは squash merge でも判定できるようにするため。マージ後に追加の push があればブロックする。#426） |

Stop フックは 4 つとも同じ `stop_hook_active` を受け取る。どれかがブロックした後の継続でも
残りの判定が走るように、**フックごとに「自分がブロックしたか」をセッション単位の印で持ち、
継続中のブロックは 1 セッションで 1 回まで**にしてある。DoD も同じ方式（#363）— 一律に
抜けると、先に roadmap などがブロックした継続では DoD が一度も再検証されず、type-check /
lint / test が落ちたまま終われてしまう。代わりに、他のフックがブロックした継続のたびに
DoD がもう一度走る（コードの未コミット変更があるときだけ）。`session_id` を受け取れない
環境では、どのフックも従来どおり継続中は何もしない。

## PR のマージの関門が守る範囲

`pre-git-guard.sh` のマージの関門は、**Claude が条件を満たさない PR をうっかりマージしない**ための
ものである。コマンドの文字列からシェルの解釈を真似るので、故意に読みにくく書いた形（ANSI-C の
引用で区切りをずらす、gh の alias、curl で API を叩くなど）をすべて見抜くことはできない。
読み切れない形は、マージとして通さずに deny / ask へ倒す（fail-closed）方針で足していく。
誰がマージできるかの最後の守りは、GitHub 側のブランチ保護・ruleset と、トークンの権限である。
`.claude/settings.json` は `gh pr merge` を許可している（条件の揃ったマージを確認なしで進めるため）。
その代わりに受け入れているリスクがある: フックが時間切れや異常終了（exit 2 以外の失敗）で判定を
返せなかったときは、Claude Code はそのマージを確認なしで実行する（フックの失敗は止める扱いにならない）。
上の fail-closed は、フックが最後まで動いたときの話である。フックの構文は `scripts/test-hooks.sh` が
`sh -n` で確かめている。GitHub Actions 上（`GITHUB_ACTIONS=true`）では、フックが検出したマージを止める（jq が無い・検出が失敗したときは承認待ちになり、答える人がいないので進まない）。

## スタック依存の値は `config.sh` に置く

フック本体（`.claude/hooks/*.sh`）は**スタック非依存**に保つ。`yarn` / `firestore.rules` /
`packages/shared` のような、このプロジェクトの構成に依存する値は `.claude/hooks/config.sh` に集める。

| 設定項目 | 用途 |
|---|---|
| `HOOK_RUNNER` | DoD を実行するパッケージマネージャ |
| `HOOK_DOD_TASKS` | DoD として実行するタスク |
| `HOOK_CODE_EXTENSIONS` | DoD の対象になるコードファイルの拡張子 |
| `HOOK_WATCH_PATHS` | 変更時にリマインドするパスと文言 |
| `HOOK_QUESTIONS_FILE` | 確認事項キューの場所 |
| `HOOK_ROADMAP_FILE` | ロードマップ（機能ステータス表）の場所 |
| `HOOK_PR_REMOTE` | PR の有無を見るとき・マージの関門がこのリポジトリの PR かを確かめるとき・`agent-question` ラベルの Issue を読むときのリモート名 |
| `HOOK_PR_BASE_BRANCH` | PR のマージ先（既定ブランチ）。マージの関門は、派生プロジェクトでこのブランチへのマージをリリースとして扱う |
| `HOOK_PR_GITHUB_HOST` | GitHub Enterprise のホスト名（未設定なら github.com のみ対象） |
| `HOOK_MERGE_REQUIRED_CHECKS` | マージの関門が成功を必ず確かめるチェック（ワークフロー名かチェック名、空白区切り。既定は `CI`。空なら見ない）。CI のワークフロー名を変えた・CI を使わない派生プロジェクトは、`config.sh` にこの行を足して直す（`config.sh` はテンプレート更新で届かないため） |

`config.sh` は `.templatesyncignore` に登録してあり、テンプレート更新で上書きされない。
逆にテンプレート側で設定項目が増えても自動では流れてこないため、**フック本体は
その項目が無くても既定値で動く**ように書く。フックを追加するときも同じ方針に従う。

## 層マニフェストを変更したら

`layers.json` を変えたら `node scripts/check-layers.mjs`（実態との一致）を実行する。
node_modules に依存しないので `yarn install` なしで走る。CI でも実行される。

減算・加算スクリプト自体の回帰テスト（`bash scripts/test-layers.sh`）は
**テンプレート本体専用**で、派生プロジェクトには配られない。

## フックを変更したら

`pre-git-guard.sh` / `post-edit-reminder.sh` / `stop-dod-check.sh` には回帰テストがある。
フックを変更したら `yarn test:hooks`（実体は `scripts/test-hooks.sh`）を実行する。
node_modules に依存しないので `yarn install` なしでも `bash scripts/test-hooks.sh` で走る。
CI でも実行される。

同じテストの冒頭で `node scripts/check-shell-compat.mjs` が、`.claude/hooks/*.sh` と
`scripts/*.sh` に bash 3.2（macOS の `/bin/sh`）で構文解析できない書き方（コマンド置換の中の、
`(` で開いていない `case` パターン）が無いかを見る。CI は Linux で走るので、ここで見ないと
macOS の手元でだけ壊れる。

**フックを追加・変更したらテストも足す。** 設定で挙動が変わるフックは、
設定が効くことと `config.sh` が無くても既定値で動くことの両方を検証する。

## ドキュメントの参照切れは CI が検出する

コードを移動・削除したときにドキュメントの追従を忘れると、読んだ人と AI が
存在しないパスを前提に作業してしまう。型チェックにもテストにも引っかからないため、
`yarn check:docs`（実体は `scripts/check-docs.sh`）が機械的に検出する。

- 検査対象: 追跡されている Markdown（`.claude/skills/` は除く。スキルは
  「これから作るファイル」を書くものなので、実在しないパスを含むのが正しい）
- 検査内容: リポジトリ相対パスの言及と、Markdown の相対リンク先
- gitignore 対象など意図的に存在しないパスは `ALLOW_MISSING` に追加する
- **テンプレート本体だけが持つファイル**（`scripts/adopt-references.mjs` 等）への言及は
  参照切れにしない。一覧は `.templatesyncignore` の `template-only:start` / `:end` の範囲が正で、
  `check-docs.sh` はそこを読むだけ。**テンプレート本体で** `scripts/` や
  `.github/workflows/` のファイルを除外に足すときは、この範囲の中に書く
  （派生プロジェクトが自分の版を持つファイルを足す先は範囲の外。
  → `.claude/docs/git-workflow.md`「取り込み対象外にする」）
- **採用していない層への言及**も参照切れにしない。`apps/mobile/` のように入れ物ごと
  無ければ「その層を持たない構成」とみなす。入れ物があって中のファイルだけ無い場合は
  従来どおり参照切れになる
- **同期されるドキュメントが、同期されないパスを指している場合**も参照切れにしない。
  `apps/` `packages/` は `.templatesyncignore` で丸ごと除外されているので、テンプレートの
  参照実装（`apps/web/src/lib/billing.ts` 等）は派生に届かない。`workflow.md` が指す
  `.claude/docs/planning.md` / `spec.md` / `roadmap.md` も同じで、Notion 等で管理する派生には
  無い。**同期では埋めようがないもの**なので数えない（#338）。逆に、除外に載っている
  ドキュメント（`CLAUDE.md` や `questions.md`。派生が自分で書く側）からの言及は従来どおり検査する。
  **代償**: 派生では `.claude/docs/*.md` からの `apps/**` `packages/**` への言及が実質検査されなく
  なる（同期されたものと派生が書き足したものを、パスからは区別できないため）。派生の実装を指す
  参照切れを拾いたいなら、除外に載るドキュメント側（`CLAUDE.md` や派生が `.templatesyncignore` に
  足したファイル）に書く

**この壊れ方はテンプレート本体では観測できない。** 本体には全ファイルが揃っているので
`check-docs.sh` は緑になり、同期した派生でだけ赤くなる（#322）。`scripts/test-docs-downstream.sh`
が「テンプレート本体だけが持つファイルを消し、層を外した状態」を作って `check-docs.sh` を回し、
本体側で検出する。`docs-check.yml` の Docs Check (downstream) が実行する。

逆向きの穴もある。上の「同期されないパスは数えない」を本体にも効かせると、本体で
`apps/…` の綴りを間違えても黙って通ってしまう。そこで `CHECK_DOCS_STRICT=1` を立てると
この見逃しだけが切れる（他の見逃しはそのまま。有効なのは値が `1` のときだけで、
`CHECK_DOCS_STRICT=0` は「切っている」扱い）。**派生では立てない** — 立てると
取り込んだだけで赤くなる。

**この strict は `yarn check:docs` には入っていない。** 回すのは `test-docs-downstream.sh`
（テンプレート本体だけが持つ）で、CI では `docs-check.yml` の Docs Check (downstream) が
本体でだけ実行する。つまり本体で `apps/…` の綴りを間違えると、**手元の `yarn check:docs` は
緑のまま CI で赤くなる**。手元で先に見るなら `bash scripts/test-docs-downstream.sh` を回す。

`.github/workflows/docs-check.yml` が全 PR で実行する。`ci.yml` と分けているのは、
`ci.yml` がコードの差分が無い PR で重いステップを飛ばす作りになっており、
ドキュメントだけの差分ではこの検査まで飛んでしまうため（`ci.yml` の「Detect code changes」）。

## デプロイ先の絞り込みは回帰テストで固定する

`scripts/deploy.sh` は `firebase.json` の `hosting` ターゲットのうち、**環境名と一致する
1 つだけ**に配る（→ `.claude/docs/git-workflow.md`「Hosting のターゲットは環境名に合わせる」）。
以前は全ターゲットに配っていて、`yarn deploy:staging` が staging のビルドを production の
サイトにも出していた。

判断は `scripts/lib/hosting-targets.mjs` に切り出してあり、`bash scripts/test-deploy-targets.sh`
（`yarn test:deploy-targets`）が検証する。同じテストが `scripts/lib/deploy-targets.mjs`
（環境ごとにデプロイ対象を導く部分。`functions` を環境の関数へ展開し、環境で分けられない
ルールを production 以外の既定から外す）も見る。ターゲットの選び方は `deploy.sh` 本体から
切り出してあり、**判断だけを単体で検証できる。** 同じテストの後半は、`firebase` を
引数ごと記録するスタブに差し替えて `deploy.sh` 本体を一時ツリーで回し、`--only` の扱い・
`--force` の付け方・中断時の停止を見る（これらは切り出した `.mjs` には出てこない）。
ターゲットの選び方やデプロイのガードを変えるときはこのテストも足す。CI では `ci.yml` の Deploy Target Test が実行する。

## env の配布内容は回帰テストで固定する

`scripts/use-env.sh` は `.env.<環境名>` を単一の正として各所へ配る。間違えると
どちらかに倒れ、**どちらも型チェックにもテストにも引っかからない。**

- **足りない**: SSR / Functions で `undefined` になる（本番に出て初めて分かる）
- **多すぎる**: 秘密が関数の環境変数として載り、閲覧者ロールから読める

とくに framework-backed hosting は env の届き方が 3 通りあり、経路ごとに読まれる
ファイルが違う（→ `.claude/docs/architecture.md`）。
`bash scripts/test-env-distribution.sh`（`yarn test:env-distribution`）が検証するのは:

- どのキーがどのファイルへ行くか（許可リストのキーが載り、無いキーの行は書かれない）
- 生成ファイルにフィクスチャの秘密が載らないこと
- 環境を切り替えると前の値が消え、新しい値が入ること
- **全文コピーが `apps/web/.env.development.local` / `.env.production.local` に行き、`apps/web/.env.local` を作らないこと**
  （Firebase エミュレーターが SSR 関数の環境変数として読み、`FIREBASE_*` で失敗するため。#415）
- **デプロイ中（事前チェックのビルドを含む）に `apps/web/.env.*` が退避され、終了後に戻ること**
  （`firebase` をスタブに差し替えて `deploy.sh` を実際に流し、`firebase deploy` が
  呼ばれた時点のファイルの状態を記録して検証する）
- **許可リストのキーが Cloud Functions の予約語に当たらないこと**
  （`FIREBASE_*` / `X_GOOGLE_*` / `EXT_*` や `PORT` 等。当たると `firebase deploy` が
  `Failed to validate key` で止まる）

秘密の検査はフィクスチャに置いた 2 キーを見ているだけなので、**別名の秘密を許可リストへ
足しても素通りする**。許可リスト（`WEB_SSR_ENV_KEYS` / `FUNCTIONS_ENV_KEYS`）に何かを
足すときは、テストの緑だけでなく「それは秘密か」を人が見る。

層を持たない構成では、その層のセクションごと飛ばす（`FUNCTIONS_ENV_KEYS` の宣言が
残っているかで判定）。**このスクリプトに層マーカーの文字列を書かないこと** —
`remove-layer.mjs` が本物のマーカーとみなし、対応する `end` が無いためファイル末尾まで
削り落とす。CI では `ci.yml` の Env Distribution Test が実行する。

## 公開物の ESM / CJS は CI が検査する

`packages/*` の `exports` が `import` / `require` で別のファイルを指していても、**出力が
実際にその形式になっているとは限らない。** 食い違うと、ESM のアプリ（Next.js / Expo）から
使ったときにパッケージが `require` した firebase SDK とアプリが `import` した firebase SDK が
別インスタンスになり、Firestore への通信が一切できなくなる（#377。詳細は
`.claude/docs/architecture.md`「`packages/shared` は ESM と CJS の両方を出す」）。

`node scripts/check-module-formats.mjs`（`yarn check:module-formats`）が、`packages/*` の
`exports` について次を見る。ビルド成果物を読むので**先に `yarn build` が要る**。

- 条件が指すファイルが実在するか
- `import` 条件の JS が本当に ESM か（`"type": "module"` の配下にあるか込み）
- その裏（`require` 条件と、`import` と並ぶ `default`）が本当に CJS か
- **二本立てのパッケージに、`import` 条件を持たないサブパスが無いか**（1 つ取りこぼすと
  そのサブパスだけ #377 の状態に戻る）

最後の 1 つは「そのパッケージが既に `import` 条件を 1 つでも持っている」ときだけ見る。
CJS だけを出しているパッケージ（まだ手当てしていない派生の `packages/shared` 等）を
同期が届いた瞬間に赤くしないため。条件を持たないサブパス（文字列だけ）は、パッケージ全体の
`"type"` が形式を決めているので存在検査だけにする（`@geckou/eslint-config` のように
丸ごと ESM のパッケージを落とさないため）。`packages/` を持たない構成ではスキップする。

**検査していないもの**: 依存している npm パッケージが ESM を出しているか。チェッカーが
読むのは `packages/*` の `exports` だけで、`node_modules` は見ない。依存を足すときは
人が見る（→ `.claude/docs/architecture.md`）。

`bash scripts/test-module-formats.sh`（`yarn test:module-formats`）が、偽の `packages/` を
組み立ててチェッカーの落ちる形・通る形を固定する。**チェッカーを変えたらここにケースを足す。**
CI では `ci.yml` の Module Format Check（Build の後）と Module Format Check Test、
`layer-matrix.yml` の Module Format Check（層を外した各構成）が実行する。

## 本体保守で使うスクリプト

テンプレート本体の検証・公開まわり。ここに挙げるものは派生プロジェクトへ配られないので、
`/init-project` は**この節ごと**派生から削除する。

```bash
bash scripts/test-layers.sh          # 層スクリプトの回帰テスト（減算・加算・往復）

node scripts/adopt-references.mjs --repo <派生のパス>  # 既存の派生を参照方式へ移行する
bash scripts/test-adopt-references.sh                 # 上記スクリプトの回帰テスト

bash scripts/test-docs-downstream.sh                  # 派生に同期された状態で check-docs.sh が通るか

yarn release <パッケージのディレクトリ名>...           # タグを打って公開する（通常は自動公開で足りる。複数可）
bash scripts/install-release-command.sh               # geckou-release をどこからでも使えるようにする
bash scripts/test-release-command.sh                  # 上記コマンドの回帰テスト

node scripts/check-workspace-ranges.mjs               # 参照レンジがローカルの version を満たすか検証
bash scripts/test-workspace-ranges.sh                 # 上記の回帰テスト
bash scripts/test-module-formats.sh                   # 公開物の形式検査（check-module-formats.mjs）の回帰テスト
bash scripts/test-api-diff.sh        # リリース時の API 差分検査の回帰テスト
```

