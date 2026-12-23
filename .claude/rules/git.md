# Git の運用（ブランチ・コミット・マージ）

> 共通ルール（テンプレートの本文。Template Sync で派生プロジェクトにも届く）。派生で変えたいときは、ここではなく CLAUDE.md の「共通ルールの上書き」に書く（→ `.claude/rules/README.md`）。CLAUDE.md の「共通ルールの上書き」に書かれたことがあれば、そちらに従う。

## Git ブランチ運用

> このセクションのルールは `pre-git-guard.sh` が実行前に検証し、違反コマンドはブロックされる。

デフォルトブランチは `production`（`main` ではない）。全てのブランチは `production` から切る
（**例外は QA 修正の `fix/*`** — 対象の `release/*` から切ってよい）。

```bash
git fetch origin --prune                  # 進行中の release/* を見落とさないため
git branch -r --list 'origin/release/*'   # 進行中のリリースを確認
git checkout production && git pull && git checkout -b feat/<名前>
git merge origin/release/<バージョン>     # そのリリースに載せる場合のみ
```

⚠️ `git branch -a` はローカルの参照しか出さない。**fetch せずに「production しか無い」と判断しない。**

ブランチ名は `<種類>/<名前>` でケバブケース（チケット番号があれば先頭に付ける）。種類は
`feat` / `fix` / `refactor` / `test`（→ develop）、`release/<バージョン>` / `hotfix/<バージョン>`
（→ staging）、`chore` / `docs`（デプロイ先なし）。アプリ単独のリリースは `release/<アプリ>/<バージョン>`
（`apps/<アプリ>/` の外を含めない。作業ブランチへは取り込まない）。`claude/*` はハーネスが作るもので**自分では切らない**。

**コミットメッセージ**は `<type>: <description>` 形式（type: `feat`, `fix`, `refactor`, `style`,
`docs`, `test`, `chore`）。**PR タイトルも同じ規約**（squash merge の件名になり、
`release-tag.yml` の破壊的変更ゲートがそれを読む）。

### マージルール［派生専用］

テンプレート本体はリリースフローを持たないため、自身の修正は `fix/*` 等から直接 `production` へ
PR・マージしてよい。以下は派生プロジェクトに適用する。

- **`production` へマージできるのは `release/*` と `hotfix/*` のみ**。直接 push は禁止（PR 必須）
- **`release/*` への直接コミット・push は禁止**（staging への自動デプロイを発火するため）。
  QA で見つかった修正も `fix/*` を切って `release/*` へ PR でマージする。例外はブランチ作成時の
  push と PR マージによる更新のみ
- `release/*` → `production` は PR 必須（同梱 ruleset の承認要求は既定 0 件。複数人で回すなら上げる）。`hotfix/*` → `production` も PR 必須（緊急時は人がセルフマージしてよい）
- `feat/*` → `release/*` へのマージは自由。**`feat/*` 同士のマージは禁止**

分岐元の理由・命名の例外・リリースフロー・マルチ環境構成は `.claude/docs/git-workflow.md`。
