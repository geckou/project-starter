#!/usr/bin/env bash
set -u

# .github/workflows/mobile-release.yml の version_line()（app.config.ts / .js から
# version を文字列で読む関数）の回帰テスト。
#
# ワークフローから関数の定義をそのまま切り出して評価するので、ここに写しを持たない。
# 読み違えると、version を上げてもストア提出がスキップされる（ジョブは成功のまま）。
#
# 検証するもの:
#   1. 同じ行の /* … */ 2 つの間にある version を残す（#427）
#   2. 行末の // コメント、'https://…' の // は残す
#   3. 1 行で書いた .js（#410）、runtimeVersion 等の別のキーを拾わない
#   4. コメントの中の version は拾わない
#   5. 中の行が * で始まらない複数行コメントの中身も読み飛ばす（#430）
#   6. /* と // は先に現れた方をコメントの始まりとみなす
#   7. 文字列（' " `）と正規表現リテラルの中の /* や // はコメントとみなさない

cd "$(dirname "$0")/.."
WORKFLOW=.github/workflows/mobile-release.yml

if [ ! -f "$WORKFLOW" ]; then
  echo "SKIP: $WORKFLOW が無い（mobile 層を外した構成）"
  exit 0
fi

# `version_line() {` から、同じ字下げの `}` までを切り出して字下げを外す
# （閉じ括弧は字下げを文字列で比べる。動的な正規表現の {n} は古い mawk が解釈しない）
definition=$(awk '
  /^[[:space:]]*version_line\(\) \{$/ { match($0, /^[[:space:]]*/); indent = RLENGTH; on = 1 }
  on { print substr($0, indent + 1) }
  on && substr($0, indent + 1) == "}" && substr($0, 1, indent) ~ /^[[:space:]]*$/ { exit }
' "$WORKFLOW")

# 閉じ括弧で止まらなければ run スクリプトの残りまで eval してしまい、何も検証せずに
# 緑で終わる。最後の行が `}` であることを確かめてから評価する
if [ -z "$definition" ] || [ "$(printf '%s\n' "$definition" | tail -n 1)" != '}' ]; then
  echo "[NG] $WORKFLOW から version_line() を切り出せない"
  exit 1
fi

eval "$definition"

passed=0
failed=0

check() {
  local input=$1 expected=$2 actual
  actual=$(printf '%s\n' "$input" | version_line)
  if [ "$actual" = "$expected" ]; then
    passed=$((passed + 1))
    echo "  [ok] ${input//$'\n'/⏎} => '${actual}'"
  else
    failed=$((failed + 1))
    echo "  [NG] ${input//$'\n'/⏎} => '${actual}'（期待: '${expected}'）"
  fi
}

echo "version_line():"
check "/* release */ version: '1.4.0', /* store */" '1.4.0'
check "/** a **/ version: '2.0.0' /* b * c */" '2.0.0'
check "  /* version: '9.9.9' */ version: '1.1.0'" '1.1.0'
check "  version: '1.4.0', // x" '1.4.0'
check "  version: '1.5.0', url: 'https://example.com'" '1.5.0'
check "module.exports = { expo: { version: '1.0.0' } }" '1.0.0'
check "  runtimeVersion: '3', version: '1.2.0'" '1.2.0'
check '  "version": "3.0.0",' '3.0.0'
check "  // version: '9.9.9'" ''
check "  runtimeVersion: '3'" ''

# 複数行コメント（#430）
check $'/* multi\n version: \'9.9.9\'\n */\nversion: \'1.0.5\'' '1.0.5'
check $'/*\n  note\n */ version: \'2.1.0\'' '2.1.0'
check $'/**\n * version: \'9.9.9\'\n */\nexport default { version: \'2.2.0\' }' '2.2.0'
check $'/* unclosed\n version: \'9.9.9\'' ''

# /* と // の前後
check "/* a // b */ version: '1.8.0'" '1.8.0'
check $'  // c /* d\n  version: \'1.7.0\'' '1.7.0'
check "/* a */// version: '9.9.9'" ''

# 文字列の中の /* や //（* で始まる行の中身を拾わないことは、上の /** のケースが担う）
check $'  assetBundlePatterns: [\'**/*\'],\n  version: \'1.2.3\'' '1.2.3'
check $'  files: "assets/*",\n  version: \'1.2.4\'' '1.2.4'
check "  name: 'see //foo', version: '1.3.0'" '1.3.0'
check $'  name: \'it\\\'s /*\',\n  version: \'1.9.1\'' '1.9.1'
check $'  description: `a\n/* b`,\n  version: \'1.9.2\'' '1.9.2'

# 正規表現リテラルの中の /* や `（割り算の / は正規表現とみなさない）
check $'const base = process.env.URL.replace(/\\/*$/, \'\')\nexport default { version: \'1.0.0\' }' '1.0.0'
check $'const re = /[/*]/\nexport default { version: \'1.0.1\' }' '1.0.1'
check $'const re = /`/\n// version: \'9.9.9\'\nexport default { version: \'1.0.2\' }' '1.0.2'
check "const half = width / 2 /* c */, version = { version: '1.0.3' }" '1.0.3'
check $'const half = height! / 2 // version: \'9.9.9\'\nexport default { version: \'1.0.4\' }' '1.0.4'
check $'const h = i++ / 2 // version: \'9.9.9\'\nexport default { version: \'1.0.5\' }' '1.0.5'
check $'const ratio = width\n  / height // version: \'9.9.9\'\nexport default { version: \'1.0.6\' }' '1.0.6'
check "const h = n! / 2, sep = '/', url = 'https://x.dev', version = { version: '1.0.7' }" '1.0.7'
check $'function isUrl(s) { return /\\/*$/.test(s) }\nexport default { version: \'1.0.8\' }' '1.0.8'
check $'const ok = !/\\/*$/.test(s)\nexport default { version: \'1.0.9\' }' '1.0.9'
check $'function valid(s) { return !/[/*]/.test(s) }\nexport default { version: \'1.1.0\' }' '1.1.0'
check $'function f(s) { if (a) x(); else return /[/*]/.test(s) }\nexport default { version: \'1.1.1\' }' '1.1.1'
check $'function f(s) { return\n  /[/*]/.test(s) }\nexport default { version: \'1.1.2\' }' '1.1.2'
check $'const t = a.b! / 2 // version: \'9.9.9\'\nexport default { version: \'1.1.3\' }' '1.1.3'

echo ""
echo "passed: ${passed}, failed: ${failed}"
[ "$failed" -eq 0 ]
