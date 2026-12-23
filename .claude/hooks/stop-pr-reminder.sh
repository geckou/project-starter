#!/usr/bin/env sh
# Stop フック: push 済みの作業に PR が無いまま終わるのを止める。
#
# .claude/rules/merge-flow.md の PR を出す段は文章だけで支えられていて、
# push しただけで終えると、作業が「レビューできない場所」に置かれたまま残る。
# 手元の未コミットと違って外からは見えないので、気付くのは次のセッションになる。
#
# PR の有無は gh を叩かないと分からない。他の Stop フックと違いネットワークに
# 依存するため、gh が無い / 未認証 / API が失敗したときは何もせず終了する
# （「無ければ既定値で動く」方針。→ .claude/docs/hooks.md「スタック依存の値は config.sh に置く」）。

command -v jq >/dev/null 2>&1 || exit 0

hook_dir=$(dirname "$0")
[ -f "$hook_dir/config.sh" ] && . "$hook_dir/config.sh"

remote=${HOOK_PR_REMOTE:-origin}
base=${HOOK_PR_BASE_BRANCH:-production}

input=$(cat)

# フック起因の継続中でも、このフック自身がまだブロックしていなければ判定する
# （stop-questions-reminder.sh と同じ扱い。→ #244）
active=$(printf '%s' "$input" | jq -r '.stop_hook_active // false')
session=$(printf '%s' "$input" | jq -r '.session_id // empty')
marker=''
[ -n "$session" ] && marker="${TMPDIR:-/tmp}/claude-stop-pr-$session"

if [ "$active" = "true" ]; then
  [ -z "$marker" ] && exit 0
  [ -f "$marker" ] && exit 0
fi

pass() {
  [ -n "$marker" ] && rm -f "$marker"
  exit 0
}

block() {
  [ -n "$marker" ] && : > "$marker"
  exit 2
}

git rev-parse --git-dir >/dev/null 2>&1 || pass

branch=$(git rev-parse --abbrev-ref HEAD 2>/dev/null) || pass
[ -n "$branch" ] || pass

# 分離 HEAD には push 先が無い。既定ブランチと release/* は PR の流れが別
# （release/* への push は staging へのデプロイで、production への PR は後から出す）
case $branch in
  (HEAD | "$base" | release/*) pass ;;
esac

# push されていなければ、まだ「レビューできない場所」に置かれてはいない
git rev-parse --verify --quiet "refs/remotes/$remote/$branch" >/dev/null 2>&1 || pass

# 既定ブランチへ未マージのコミットが push 済みか
ahead=$(git rev-list --count "$remote/$base..$remote/$branch" 2>/dev/null) || pass
[ -n "$ahead" ] && [ "$ahead" -gt 0 ] 2>/dev/null || pass

command -v gh >/dev/null 2>&1 || pass

# PR を探すリポジトリは、上で比べた remote の URL から決める。gh に任せると
# gh repo set-default の設定先（別のリポジトリでもありうる）を見に行き、
# 「比べた先と PR を探した先が違う」状態で通過 / ブロックしてしまう
remote_url=$(git remote get-url "$remote" 2>/dev/null) || pass

# ホストと owner/repo を分けて取る。ホストを捨てると GitHub 以外
# （gitlab.com 等）の remote でも同名の GitHub リポジトリを見に行ってしまう
remote_host=$(printf '%s' "$remote_url" |
  sed -n -e 's#^git@\([^:]*\):.*#\1#p' -e 's#^ssh://\([^/]*\)/.*#\1#p' \
    -e 's#^[a-z][a-z0-9+.-]*://\([^/]*\)/.*#\1#p' | head -1)
remote_host=${remote_host#*@}
remote_path=$(printf '%s' "$remote_url" |
  sed -e 's#^git@[^:]*:#/#' -e 's#^ssh://[^/]*/#/#' \
    -e 's#^[a-z][a-z0-9+.-]*://[^/]*/#/#' -e 's#\.git$##' -e 's#^/##')

# owner/repo の形にならないもの（ローカルのパス等）は判定できないので何もしない
case $remote_path in
  (*/*/*) pass ;;
  (*/*) ;;
  (*) pass ;;
esac

# GitHub 以外のホストは gh では検索できない。GitHub Enterprise は
# HOOK_PR_GITHUB_HOST に指定してもらい、HOST/OWNER/REPO の形で渡す
ghe_host=${HOOK_PR_GITHUB_HOST:-}
case $remote_host in
  (github.com) repo=$remote_path ;;
  ('') pass ;;
  (*)
    [ -n "$ghe_host" ] && [ "$remote_host" = "$ghe_host" ] || pass
    repo=$remote_host/$remote_path
    ;;
esac

open_prs=$(gh pr list --repo "$repo" --head "$branch" --state open \
  --json number --jq 'length' 2>/dev/null) || pass
[ -n "$open_prs" ] || pass
[ "$open_prs" -gt 0 ] 2>/dev/null && pass

# open な PR が無くても、マージ済みの PR の先端がいまのブランチの先端と同じなら、
# 出した PR はもうマージ済みで、その後に push したものも無い。QA 修正の
# fix/* → release/* はこの形で、release/* → 既定ブランチがまだなので上の ahead は
# 0 にならない（#426）。PR の base は問わない（production へ squash merge した後に
# ブランチを消していない場合も同じ扱い）。base の祖先かどうかでは見ない: squash merge だと先端は
# base の祖先にならず、マージ後に base が進んでいても判定がぶれないように
tip=$(git rev-parse "$remote/$branch" 2>/dev/null) || pass
merged_heads=$(gh pr list --repo "$repo" --head "$branch" --state merged \
  --json headRefOid --jq '.[].headRefOid' 2>/dev/null) || pass
printf '%s\n' "$merged_heads" | grep -qxF "$tip" && pass

echo "'$branch' は $remote へ push 済み（$remote/$base へ未マージのコミット ${ahead} 件）ですが、open な PR も、先端がいまのブランチと同じマージ済みの PR もありません。.claude/rules/merge-flow.md に従い、PR を作成してから終了してください（DoD とセルフレビューを通したうえで、何を確認してほしいかを本文に書く）。まだ PR にできない状態なら、その理由をユーザーに伝えてください。" >&2
block
