---
name: questions
description: 溜まった確認事項（questions.md と agent-question ラベルの Issue）をまとめて提示し、回答を実装・仕様書へ反映する
---

# questions

`.claude/docs/questions.md` に積んだ確認事項と、サブエージェントに任せた作業で `agent-question` ラベルの
GitHub Issue に積んだ確認事項（→ `.claude/rules/agents.md`「判断が要る点の積み方」）を、
**ユーザーが短時間で答えられる形**に整えて提示し、出た回答を実装・仕様書・キューへ反映する。

作業中に確認が必要になっても止まらずキューへ積むのが原則（`.claude/rules/workflow.md`「自律性の境界」）。
このスキルはその回収側にあたる。

## 手順

### 1. 未回答を読む

次の 2 つを読む。どちらも 1 件もなければ「確認事項はありません」と伝えて終わる。

- `.claude/docs/questions.md` の「未回答」セクション
- `agent-question` ラベルの open な Issue。探す先は `gh` の既定に任せず remote の URL から決め、GraphQL が使えない
  環境でも動くように REST で読む。REST の issues は PR も返すので、`pull_request` を持つものは外す
  （→ `.claude/rules/agents.md`「判断が要る点の積み方」）。remote は `.claude/hooks/config.sh` の `HOOK_PR_REMOTE`
  （未設定なら `origin`）。`gh api` には github.com のときも含めて必ず `--hostname <remote のホスト>` を付け
  （`GH_HOST` が別のホストを指していても remote のホストを読む）、`--paginate` で 100 件を超える分も読む。
  `gh` が使えなければ GitHub MCP で読み、どちらも無ければ Issue は読めなかったと伝えて `questions.md` だけで進める
  ```sh
  top=$(git rev-parse --show-toplevel)
  remote=$(f="$top/.claude/hooks/config.sh"; [ -f "$f" ] && . "$f"; printf '%s' "${HOOK_PR_REMOTE:-origin}")
  url=$(git remote get-url "$remote" | sed -e 's#/*$##' -e 's#\.git$##')
  repo=$(printf '%s\n' "$url" | awk -F'[/:]' '{print $(NF-1) "/" $NF}')
  host=$(printf '%s\n' "$url" | sed -e 's#^[a-z][a-z0-9+.-]*://##' -e 's#^[^@/]*@##' -e 's#[:/].*##')
  gh api --hostname "$host" --paginate "repos/$repo/issues?labels=agent-question&state=open&per_page=100" \
    --jq '.[] | select(.pull_request == null) | "#\(.number) \(.title)"'
  ```

### 2. 答えやすい順に並べ替えて提示する

2 つの出どころは分けずに 1 つの列に並べる。順序は「**止まっている作業が多いもの** → 影響範囲が大きいもの → 細部」。
1件あたり次の4点だけを、この順で短く出す。**長い調査ログをここに貼らない**（詳細はファイルか Issue にある）。
Issue の項目には番号（`#12` など）を添えて、どこに積まれた問いかが分かるようにする。

1. 問い（1行）
2. 選択肢と**推奨案**（推奨には理由を1行）
3. これが決まらないと進まない作業
4. 保留の手前までに済ませたこと（あれば）

選択肢が2〜4個に収まるものは `AskUserQuestion` で選択式にする。
自由記述が要るもの（命名・文言・数値）はテキストで聞く。

### 3. 回答を反映する

回答ごとに、以下を**その場で**行う。持ち帰らない。

**Issue の項目**（任せた作業の判断）:

- **回答が出た** → Issue に回答をコメントして閉じる（`repo` と `host` は手順 1 と同じく remote の URL から決め、
  `--hostname` も同じく付ける）。コメントには秘密を書かない（public なリポジトリなら誰でも読める）
  ```sh
  gh api --hostname "$host" "repos/$repo/issues/<番号>/comments" -f body="<回答>"
  gh api --hostname "$host" -X PATCH "repos/$repo/issues/<番号>" -f state=closed
  ```
- **関連の PR がもうマージ済み** → 判断に関わらない部分の PR は先にマージしてよい（→ `.claude/rules/agents.md`
  「判断が要る点の積み方」）ので、担当を再開させる前に確かめる。squash マージなので `git branch --merged` では分からない。
  head ブランチが同じで、閉じていてマージ済みの PR を REST で探す
  ```sh
  gh api --hostname "$host" --paginate "repos/$repo/pulls?state=closed&head=${repo%%/*}:<作業ブランチ>&per_page=100" \
    --jq '.[] | select(.merged_at != null) | "#\(.number) \(.base.ref)"'
  ```
  出てきたら、そのブランチは使い回さない（squash マージ済みのブランチに足すと、マージ済みの変更がもう一度差分に出る）。
  担当は `git fetch origin --prune` をしてから、別のコマンドで新しい作業ブランチを切り、仕様書の更新と続きの実装を
  そこに入れる（→ `.claude/rules/agents.md`「同じ作業ツリーを複数のエージェントで触らない」）。切る元は
  `.claude/rules/git.md`「Git ブランチ運用」に合わせ、PR の base ではなく**通常は `origin/production`**。PR が
  `release/*` へ入っていて、続きがその変更を前提にするなら、切ったあとで `origin/release/<版>` を取り込む
  （`pre-git-guard.sh` は `feat/*` などを `release/*` から切るのを止める）。**QA 修正の `fix/*` だけは**対象の
  `origin/release/<版>` から切ってよい
- **止まっている担当** → その担当にメッセージを送り、回答と Issue のリンクを渡して再開させる（関連の PR が
  マージ済みなら、新しいブランチを切ることも伝える）。再開できなければ、新しい担当に、Issue の「関連」にある
  作業ブランチ名と PR、回答、それまでの経緯を渡して起動する
  （→ `.claude/rules/agents.md`「1 つの PR の流れ」）
- **回答で仕様が変わる** → `spec.md`（と用語集の `planning.md`）の更新は、**担当の作業ブランチ**（関連の PR が
  マージ済みなら、上で切った新しいブランチ）**に入れる**。
  担当は、実装を再開する前に仕様書の変更を自分のブランチでコミットする（仕様書ファースト。別の `docs/*` の PR に
  すると、マージされるまで担当のブランチから見えず、仕様書と実装がずれたまま PR が進む）。
  先に別の PR で仕様書を直してマージ済みなら、担当はそれを自分のブランチに取り込んでから再開する
- Issue の項目は `questions.md` には写さない（Issue が記録になる）

**`questions.md` の項目**（メインのセッションが任せずに進めた作業の判断）:

- **回答が出た** → キューの項目を「回答済み」へ移し、`回答` と `反映` を記入する（手順 4）
- **保留していた作業** → 前提が解けたので着手する（大きい場合は Issue に切ってから着手順を提案する）。
  対話しているセッションでは、作業はサブエージェントに任せる（→ `.claude/rules/agents.md`）。
  `questions.md`・`spec.md`・`planning.md` の更新は、その作業のブランチで実装より先にコミットする
- **回答が複数の項目を解く** → まとめて反映する。前提が連鎖している場合は、解けた順に着手する

どちらの項目でも、仕様に関わる回答は**実装より先に** `.claude/docs/spec.md` に反映する（仕様書ファースト）。
新しいドメイン用語が出たら `.claude/docs/planning.md` の用語集に追記する。

### 4. キューを更新する

`questions.md` の項目について:

- 回答済みの項目を「回答済み」セクションの**先頭**へ移し、`回答` と `反映` を記入する
- 「未回答」が空になったら `（なし）` に戻す
- 回答の結果として**新しい確認事項**が出たら、その場で「未回答」に積む（聞き返しでセッションを往復させない）。
  任せた作業で出たものなら、`agent-question` ラベルの Issue に積む

### 5. 報告する

- 反映した内容（実装を直した項目・仕様書へ反映した項目）
- 再開した保留作業（再開させた担当・閉じた Issue）
- まだ未回答で残っている項目（ユーザーが答えを保留した場合）

## 注意

- **答えを急かさない。** ユーザーが「後で」と言った項目は未回答のまま残し（Issue は閉じない）、その作業も保留のままにする
- 1回の提示で**5件を超えるなら、ブロックしているものだけに絞る**。全部並べると読まれない
- 未回答が残っていても、他に進められる作業があればそちらへ戻る。回答を待って止まらない
