# フック・スキル・コマンド・参照先

> 共通ルール（テンプレートの本文。Template Sync で派生プロジェクトにも届く）。派生で変えたいときは、ここではなく CLAUDE.md の「共通ルールの上書き」に書く（→ `.claude/rules/README.md`）。CLAUDE.md の「共通ルールの上書き」に書かれたことがあれば、そちらに従う。

## フック（強制ルール）

繰り返し破られるルールは Hook 化して機械的に強制する（実体は `.claude/settings.json` + `.claude/hooks/`）。**各フックが何を見るか・設定・テストの足し方は `.claude/docs/hooks.md`。**

| タイミング | フック | 何をするか |
|---|---|---|
| SessionStart | `session-start-git-context.sh` | fetch して現在ブランチ・進行中の `release/*` を文脈に入れる |
| SessionStart | `session-start-questions.sh` | 未回答の確認事項（`questions.md` と `agent-question` ラベルの Issue）を文脈に入れる |
| PreToolUse (Bash) | `pre-git-guard.sh` | ブランチ命名・分岐元・fetch 鮮度・コミットメッセージ・husky の迂回・`production` への直接 push を**ブロック**。Claude が直せる理由（CI が実行中・Copilot の指摘が残る・コマンドの書き方）のある PR のマージも**ブロック**。`release/*` への push、リリースの PR と人の判断が要る・確かめられない PR のマージ、ブランチ削除、force push、`feat/*` 同士とアプリ単独のリリースの取り込みは**承認を求める** |
| PostToolUse (Bash) | `post-git-branch-reminder.sh` | ブランチ作成直後、進行中の `release/*` があればマージ要否を促す |
| PostToolUse (Edit/Write) | `post-edit-reminder.sh` | `firestore.rules` / `packages/shared` 変更時に検証コマンドをリマインド |
| Stop | `stop-dod-check.sh` | 未コミットのコード変更があれば DoD を自動実行し、失敗なら終了をブロック |
| Stop | `stop-roadmap-reminder.sh` | 作業があるのに `roadmap.md` 未更新ならリマインド |
| Stop | `stop-questions-reminder.sh` | 積んだ確認事項を提示していなければ、終了前に一覧を出させる |
| Stop | `stop-pr-reminder.sh` | push 済みのブランチに open な PR が無ければ終了をブロック（`gh` が使えないとき・マージ済みの PR の先端と同じときは何もしない） |

**フックを追加・変更したらテストも足す**（`yarn test:hooks`）。外す・弱めるのはユーザーに理由を説明して
確認を取ってから。ブロックされたら、迂回ではなく指摘された内容を直す。「また同じことを言っている」と
感じたらルールのファイルに文章を足すのではなく、判定が機械的に書けるなら **Hook に**、手順が長いなら
**スキルに**する（`/new-skill`）。

## スキル（スラッシュコマンド）

一覧と説明はセッション開始時にハーネスが提示する。実体は `.claude/skills/`。
`/kickoff` `/next` `/questions` `/wrap-up` `/new-skill` は**第0層**（進め方のスキル。スタック非依存）、
`/new-*` の scaffold 系と `/add-*` `/init-project` `/deploy` は**スタック層**。追加するときはどちらに属するかを意識して書く。

## よく使うコマンド

```bash
yarn setup / yarn install          # 初回セットアップ / 依存インストール
yarn dev:web / yarn dev:mobile     # 開発サーバー
yarn build                         # 全ビルド
yarn type-check / yarn lint        # 型チェック / ESLint
yarn test                          # テスト実行
yarn test:rules                    # Firestore / Storage ルール（エミュレーター）
yarn test:hooks                    # フックの回帰テスト
yarn check:docs                    # ドキュメントの参照切れ検出
yarn check:module-formats          # packages/* の出力が exports の ESM / CJS 条件と合うか（要 yarn build）
yarn firebase:emulators            # Firebase エミュレーター
yarn env:<環境名> / deploy:<環境名>  # 環境切り替え / デプロイ（develop / staging / production）
```

本体保守のスクリプト（層の減算・加算、パッケージ公開、各種検証）は `.claude/docs/hooks.md`。

## テンプレート起因の問題を親リポジトリに報告［派生専用］

派生プロジェクトで、つまづいた原因が**派生固有のコードではなくテンプレート側**にあると判断したら、
親リポジトリ（`geckou/project-starter`）に Issue を立てて還元する。**親リポジトリは公開を前提とする** —
派生プロジェクト名・URL・事業情報・実在の設定値は書かず、テンプレートの構造の問題として抽象化し直す
（判断基準は「第三者が読んで、どの案件の話か特定できないこと」）。詳細は `.claude/docs/upstream-report.md`。

## 詳細リファレンス

| ドキュメント | 内容 |
|---|---|
| `.claude/docs/planning.md` | 企画書（背景・ターゲット・ペルソナ・用語集・機能一覧） |
| `.claude/docs/spec.md` | 仕様書（画面一覧・データモデル・API・セキュリティ） |
| `.claude/docs/roadmap.md` | ロードマップ（機能ステータス表・セッション引き継ぎ） |
| `.claude/docs/workflow.md` | フェーズ順・機能の実装順序・機能実装フローの手順 |
| `.claude/docs/questions.md` | 確認事項キュー（ユーザー確認待ちの判断と、その積み方） |
| `.claude/rules/` | 共通ルール（進め方・境界・PR とマージ・規約・ブランチ運用・フックとスキル。セッションの開始時に自動で読み込まれる。一覧は `.claude/rules/README.md`） |
| `.claude/docs/architecture.md` | 実装パターンと設計判断（API 方針、認証、データ取得、環境変数、状態管理、監視、i18n ほか。採用している層のぶんだけ載る） |
| `.claude/docs/billing.md` | 決済の実装手順（Stripe / IAP、権利判定、チェックリスト） |
| `.claude/docs/git-workflow.md` | リリースフロー、マルチ環境構成、マージルールの強制、GCP API 有効化 |
| `.claude/docs/layers.md` | 層構成と層マニフェスト（層の外し方・マーカー・検証） |
| `.claude/docs/hooks.md` | フックの中身・設定・テスト、CI が守る規約、本体保守のスクリプト |
| `.claude/docs/dependencies.md` | 依存更新の方針（Renovate preset・automerge・配れないもの） |
| `.claude/docs/upstream-report.md` | ［派生専用］テンプレート起因の問題を親リポジトリへ報告する手順 |
| `.claude/docs/nuxt-nextjs.md` | Nuxt.js → Next.js の対応表（Server Component、ルーティング等） |
| `packages/README.md` | 第0層の設定を npm で配る仕組み、公開手順、Tailwind の配線 |
