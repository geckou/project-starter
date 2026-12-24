#!/usr/bin/env sh
# SessionStart フック: 未回答の確認事項をセッション冒頭の文脈に入れる。
#
# 確認待ちでセッションを止めないために、確認事項は questions.md に積んで実装を進める
# （.claude/rules/workflow.md「自律性の境界」）。積んだまま誰も見ない状態になるのを防ぐのがこのフック。
# ユーザーの細切れの空き時間に「まとめて答える」入口でもある。
#
# サブエージェントに任せた作業で出た確認事項は、questions.md ではなく `agent-question` ラベルの
# GitHub Issue に積む（worktree のブランチの questions.md は、マージまでメインから見えないため。
# → .claude/rules/agents.md「判断が要る点の積み方」）。その open な Issue もあわせて出す。
#
# 標準出力はそのままセッションの文脈に追加される。
# 確認事項ファイルの場所は config.sh で差し替えられる（無ければ既定値で動く）。
# Issue は gh に聞くので、gh が無い / 未認証 / API が失敗したときは Issue の部分だけ黙って飛ばす
# （stop-pr-reminder.sh と同じ扱い。→ .claude/docs/hooks.md「スタック依存の値は config.sh に置く」）。

hook_dir=$(dirname "$0")
[ -f "$hook_dir/config.sh" ] && . "$hook_dir/config.sh"

file=${HOOK_QUESTIONS_FILE:-.claude/docs/questions.md}
remote=${HOOK_PR_REMOTE:-origin}
label=agent-question
# 文脈に入れる Issue の上限（多すぎると文脈を食う）。全件は /questions が gh で読む
issue_limit=10

# 「## 未回答」セクションの中の見出し（### で始まる行）だけを拾う。
# HTML コメントの中は読み飛ばす（questions.md は記入例をコメントで持っており、
# 拾ってしまうと空のキューでも毎回「未回答 1 件」を出す）
pending=''
if [ -f "$file" ]; then
  pending=$(awk '
    in_comment { if (/-->/) in_comment = 0; next }
    /<!--/ { if (!/-->/) in_comment = 1; next }
    /^## 未回答/ { in_section = 1; next }
    /^## / { in_section = 0; next }
    in_section && /^### / { sub(/^### /, ""); print }
  ' "$file")
fi

# open な `agent-question` ラベルの Issue を「#番号 タイトル」で 1 行ずつ出す。どこかで失敗したら何も出さない。
# 探す先は remote の URL から決める（stop-pr-reminder.sh と同じ。gh に任せると
# gh repo set-default の設定先を見に行き、別のリポジトリの Issue を出してしまう）。
# GraphQL が使えない環境（Claude Code のリモートセッションなど）でも動くように REST の API を使う
question_issues() {
  command -v gh >/dev/null 2>&1 || return 0
  git rev-parse --git-dir >/dev/null 2>&1 || return 0
  remote_url=$(git remote get-url "$remote" 2>/dev/null) || return 0
  # 末尾の / は付けたままでも git は動くので、読む前に落とす（https://github.com/<owner>/<repo>/ など）
  while :; do
    case $remote_url in (*/) remote_url=${remote_url%/} ;; (*) break ;; esac
  done

  remote_host=$(printf '%s' "$remote_url" |
    sed -n -e 's#^git@\([^:]*\):.*#\1#p' -e 's#^ssh://\([^/]*\)/.*#\1#p' \
      -e 's#^[a-z][a-z0-9+.-]*://\([^/]*\)/.*#\1#p' | head -1)
  remote_host=${remote_host#*@}
  # ポートは gh のホスト名に含めない（ssh://git@github.com:22/<owner>/<repo>.git など）
  remote_host=${remote_host%%:*}
  remote_path=$(printf '%s' "$remote_url" |
    sed -e 's#^git@[^:]*:#/#' -e 's#^ssh://[^/]*/#/#' \
      -e 's#^[a-z][a-z0-9+.-]*://[^/]*/#/#' -e 's#\.git$##' -e 's#^/##')

  # owner/repo の形にならないもの（ローカルのパス等）は読めないので何もしない
  case $remote_path in
    (*/*/*) return 0 ;;
    (*/*) ;;
    (*) return 0 ;;
  esac

  # GitHub 以外のホストは gh では読めない。GitHub Enterprise は HOOK_PR_GITHUB_HOST に指定したものだけ
  ghe_host=${HOOK_PR_GITHUB_HOST:-}
  case $remote_host in
    (github.com) set -- ;;
    ('') return 0 ;;
    (*)
      [ -n "$ghe_host" ] && [ "$remote_host" = "$ghe_host" ] || return 0
      set -- --hostname "$remote_host"
      ;;
  esac

  # REST の issues は PR も返すので、pull_request を持つものは外す。
  # ネットワークが詰まってもセッションの開始を待たせないよう、timeout があれば短く切る
  set -- gh api "$@" "repos/$remote_path/issues?labels=$label&state=open&per_page=50" \
    --jq '.[] | select(.pull_request == null) | "#\(.number) \(.title)"'
  # gh api は HTTP エラー（404・403・レート制限）のとき、エラーの JSON を標準出力に出して失敗する。
  # 成功したときだけ出力を使う（失敗の出力を Issue の一覧として文脈に入れない）
  # GH_HOST / GH_REPO が環境にあると、gh がそちらのホスト・リポジトリを見に行くので外す。
  # timeout が無い環境（macOS の既定）では、sleep と kill で 10 秒の見張りを付ける
  # （見張りの出力は捨てる。残った sleep がフックの標準出力を握ると、そのぶん終わりが遅れる）
  _tmp=$(mktemp 2>/dev/null) || return 0
  # 途中で止められても、Issue のタイトルを書いた一時ファイルを残さない。
  # この関数は $(...) の中（サブシェル）で動くので、trap はサブシェルだけに効き、フックの終了コードと出力は変わらない。
  # dash はシグナルの trap のあとも処理を続けるので、シグナルでは exit して EXIT の trap で消す
  trap 'rm -f "$_tmp" 2>/dev/null' EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  # gh は裏で走らせて wait で待つ。wait はシグナルを受けるとすぐ戻るので、止められたらその場で trap が消す
  # （前で走らせると、trap は gh が終わるまで待たされる。timeout は自分のプロセスグループに移るので、
  # フックのプロセスグループごと止めても timeout と gh は止まらない）
  _watch=''
  if command -v timeout >/dev/null 2>&1; then
    (unset GH_HOST GH_REPO; exec timeout 10 "$@") >"$_tmp" 2>/dev/null &
    _pid=$!
  else
    (unset GH_HOST GH_REPO; exec "$@") >"$_tmp" 2>/dev/null &
    _pid=$!
    (sleep 10; kill "$_pid" 2>/dev/null) >/dev/null 2>&1 &
    _watch=$!
  fi
  # 止めたジョブについてシェルが出す「Terminated」も捨てる
  wait "$_pid" 2>/dev/null
  _status=$?
  if [ -n "$_watch" ]; then
    kill "$_watch" 2>/dev/null
    wait "$_watch" 2>/dev/null
  fi
  [ "$_status" = 0 ] && cat "$_tmp"
  rm -f "$_tmp" 2>/dev/null
  return 0
}

issues=$(question_issues)

[ -z "$pending" ] && [ -z "$issues" ] && exit 0

if [ -n "$pending" ]; then
  count=$(printf '%s\n' "$pending" | wc -l | tr -d ' ')

  echo "## 未回答の確認事項（${count} 件）"
  echo
  printf '%s\n' "$pending" | sed 's/^/- /'
  echo
  echo "選択肢・推奨案・影響範囲は \`$file\` にある。ユーザーが答えられる状況なら \`/questions\` でまとめて提示する。回答が出た項目は「回答済み」へ移し、保留していた作業を再開する。"
fi

if [ -n "$issues" ]; then
  [ -n "$pending" ] && echo
  issue_count=$(printf '%s\n' "$issues" | wc -l | tr -d ' ')

  if [ "$issue_count" -gt "$issue_limit" ]; then
    echo "## 任せた作業の確認事項（\`$label\` ラベルの open な Issue。新しい順に ${issue_limit} 件）"
  else
    echo "## 任せた作業の確認事項（\`$label\` ラベルの open な Issue、${issue_count} 件）"
  fi
  echo
  printf '%s\n' "$issues" | head -n "$issue_limit" | sed 's/^/- /'
  if [ "$issue_count" -gt "$issue_limit" ]; then
    echo "- ほかにもある（全件は \`/questions\` で見る）"
  fi
  echo
  echo "選択肢・推奨案・止まっている作業は各 Issue の本文にある。ユーザーが答えられる状況なら \`/questions\` でまとめて提示する。回答が出たら Issue に回答をコメントして閉じ、止まっている担当を再開させる。"
fi
