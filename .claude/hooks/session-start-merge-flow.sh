#!/usr/bin/env sh
# SessionStart フック: 「PR を出して、マージまで進める」の規約（.claude/docs/merge-flow.md）を
# セッション冒頭の文脈に入れる。
#
# CLAUDE.md は Template Sync の対象外なので、テンプレートで決めた開発の進め方が派生プロジェクトの
# セッションに届かない。規約の本文は同期される merge-flow.md に置き、このフックが毎回読み込む。
#
# 標準出力はそのままセッションの文脈に追加される。ファイルが無ければ何もしない。

file=${CLAUDE_PROJECT_DIR:-.}/.claude/docs/merge-flow.md

[ -f "$file" ] || exit 0

echo "## 開発の進め方: PR を出して、マージまで進める（SessionStart フックが .claude/docs/merge-flow.md から読み込み）"
echo
# 先頭の見出し（# …）とその後ろの空行は、上の見出しと重なるので落とす
sed '1{/^# /d;}' "$file" | sed '1{/^$/d;}'
