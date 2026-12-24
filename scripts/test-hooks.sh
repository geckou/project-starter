#!/bin/bash
set -u

# .claude/hooks/ の回帰テスト。
#
# サンドボックスに「セッションのリポジトリ」と「別リポジトリ」を作り、
# フックへ入力 JSON を直接流して終了コードを検証する。
# ブロックは exit 2、許可（ask を含む）は exit 0。
#
# 対象:
#   pre-git-guard.sh      PreToolUse(Bash)   git 操作の検証
#   post-edit-reminder.sh PostToolUse(Edit)  監視パスのリマインド
#   stop-dod-check.sh     Stop               DoD の自動実行
#   session-start-questions.sh  SessionStart   未回答の確認事項（questions.md と agent-question ラベルの Issue）の抽出
#   stop-questions-reminder.sh  Stop           確認事項の提示忘れの検出
#   stop-pr-reminder.sh         Stop           push 済みなのに PR が無い状態の検出
#
# node_modules に依存しないので yarn install なしで実行できる。
# 実体を package.json ではなくこのスクリプトに置いている理由は
# scripts/test-rules.sh と同じ（ルート package.json は Template Sync の対象外）。

cd "$(dirname "$0")/.."
REPO=$(pwd -P)
# CI（GitHub Actions）で走らせても、フックの判定は手元のセッションとして試す。
# Actions 上でマージを止める分岐は、それを試すテストだけが GITHUB_ACTIONS=true を渡す
unset GITHUB_ACTIONS
HOOK=$REPO/.claude/hooks/pre-git-guard.sh

# 構文が bash 3.2（macOS の /bin/sh）で通ることを先に見る。ここが壊れると
# フックが丸ごと動かず、Bash ツールの呼び出しが全て失敗する
for hook in "$REPO"/.claude/hooks/*.sh; do
  if ! sh -n "$hook" 2>/dev/null; then
    echo "構文エラー: $hook" >&2
    sh -n "$hook"
    exit 1
  fi
done

# 既定の対象は .claude/hooks/ と scripts/（どちらも macOS の bash 3.2 で実行される）
if command -v node >/dev/null 2>&1; then
  node "$REPO/scripts/check-shell-compat.mjs" || exit 1
else
  echo 'node が無いため bash 3.2 互換の検査をスキップします'
fi

if ! command -v jq >/dev/null 2>&1; then
  echo 'jq が無いためフックのテストをスキップします（フック自体も jq 無しでは、マージらしいコマンドに承認を求める以外は何もしません）'
  exit 0
fi

SANDBOX=$(mktemp -d)
SANDBOX=$(cd "$SANDBOX" && pwd -P)
trap 'rm -rf "$SANDBOX"' EXIT

SESSION=$SANDBOX/session-repo
OTHER=$SANDBOX/other-repo
# 空白を含むパスの扱いを検証するためのリポジトリ
SPACED="$SANDBOX/other repo"

# 既定ブランチ名の指定に init -b / init.defaultBranch を使わないのは、
# 古い git（< 2.28）でも動かすため
init_repo() {
  git init -q "$1"
  git -C "$1" symbolic-ref HEAD "refs/heads/$2"
  git -C "$1" -c user.email=test@example.com -c user.name=test \
    commit -q --allow-empty -m 'chore: init'
  # フックの fetch 鮮度チェック（直近15分以内）を通すため
  touch "$1/.git/FETCH_HEAD"
}

init_repo "$SESSION" production
git -C "$SESSION" branch feat/existing
git -C "$SESSION" branch feat/other
git -C "$SESSION" branch release/1.0.0
git -C "$SESSION" branch claude/session-abc123

init_repo "$OTHER" main
init_repo "$SPACED" main

# gh pr merge の関門は gh に PR の状態を聞く。偽の gh を使わない run でも本物の gh
# （ネットワーク）を叩かないよう、必ず失敗する gh を PATH の先頭に置く
mkdir -p "$SANDBOX/fail-gh-bin"
printf '#!/bin/sh\nexit 1\n' > "$SANDBOX/fail-gh-bin/gh"
chmod +x "$SANDBOX/fail-gh-bin/gh"

pass=0
fail=0
LAST_OUT=''

# run <期待する終了コード> <説明> <コマンド> [セッション側の現在ブランチ]
run() {
  want=$1
  desc=$2
  command=$3
  branch=${4:-production}

  git -C "$SESSION" checkout -q "$branch"

  LAST_OUT=$(cd "$SESSION" && jq -n --arg c "$command" '{tool_input:{command:$c}}' |
    GH_REPO= GH_HOST= PATH="$SANDBOX/fail-gh-bin:$PATH" sh "$HOOK" 2>&1)
  status=$?

  if [ "$status" = "$want" ]; then
    pass=$((pass + 1))
    printf 'ok   [%s] %s\n' "$status" "$desc"
  else
    fail=$((fail + 1))
    printf 'FAIL [want %s got %s] %s\n     cmd: %s\n     out: %s\n' \
      "$want" "$status" "$desc" "$command" "$LAST_OUT"
  fi
}

# expect <部分文字列> <説明>: 直前の run の出力に現れるべき文字列。
# 許可と ask はどちらも exit 0 なので、区別するにはメッセージを見るしかない
expect() {
  case "$LAST_OUT" in
    *"$1"*)
      pass=$((pass + 1))
      printf 'ok   [+] %s\n' "$2"
      ;;
    *)
      fail=$((fail + 1))
      printf 'FAIL %s\n     out: %s\n' "$2" "$LAST_OUT"
      ;;
  esac
}

# refute <部分文字列> <説明>: 直前の run の出力に現れてはいけない文字列
refute() {
  case "$LAST_OUT" in
    *"$1"*)
      fail=$((fail + 1))
      printf 'FAIL %s\n     out: %s\n' "$2" "$LAST_OUT"
      ;;
    *)
      pass=$((pass + 1))
      printf 'ok   [-] %s\n' "$2"
      ;;
  esac
}

echo '=== 別リポジトリへの操作は素通りする ==='
run 0 'cd で別リポジトリへ移動してから commit' "cd $OTHER && git commit -m 'なにか'"
run 0 'cd 先の既定ブランチへ commit（セッションは production）' \
  "cd $OTHER && git add -A && git commit -m 'wip'"
run 0 'cd 先でブランチ作成（命名規則も分岐元も見ない）' \
  "cd $OTHER && git checkout -b feature_x main"
run 0 'cd 先で production へ push' "cd $OTHER && git push origin production"
run 0 'git -C で別リポジトリを指定' "git -C $OTHER commit -m 'wip'"
run 0 'cd したまま戻らずに git' "cd $OTHER; git checkout -b x"
run 0 'cd のパスに空白がある（ダブルクォート）' \
  "cd \"$SPACED\" && git commit -m 'なにか'"
run 0 'cd のパスに空白がある（シングルクォート）' \
  "cd '$SPACED' && git commit -m 'なにか'"
run 0 'git -C のパスに空白がある' "git -C \"$SPACED\" commit -m 'なにか'"
run 0 'サブシェル内で別リポジトリへ cd' "(cd $OTHER && git commit -m 'なにか')"

echo
echo '=== サブシェルの cd は親スコープへ漏らさない ==='
run 2 'サブシェルを抜けた後の production 直コミット' \
  "(cd $OTHER && git status) && git commit -m 'feat: x'"
run 2 'サブシェルを抜けた後のブランチ命名規則違反' \
  "(cd $OTHER && git status) && git checkout -b wip"
run 0 'サブシェル内の cd は閉じ括弧まで有効' \
  "(cd $OTHER && git checkout -b feature_x)"

echo
echo '=== セッションのリポジトリへの操作は検査する ==='
run 2 'production への直接コミット' "git commit -m 'feat: なにか'"
run 2 'コミットメッセージ規約違反' "git commit -m 'なにか'" feat/existing
run 0 '規約に沿ったコミット' "git commit -m 'feat: なにかを追加'" feat/existing
run 2 'production への直接 push' 'git push origin production'
run 2 'release/* への force push' 'git push --force origin release/1.0.0' feat/existing
run 0 'release/* への push は ask（deny ではない）' \
  'git push origin release/1.0.0' feat/existing
# 許可と ask はどちらも exit 0。メッセージを見ないと、黙って allow になる退行が通る（#317）
expect '"permissionDecision": "ask"' 'release/* への push は確認を求める'
expect 'デプロイを発火します' 'デプロイが発火することを伝える'
run 2 '--no-verify による検証スキップ' "git commit --no-verify -m 'feat: x'" feat/existing
run 2 '束ねた短縮フラグ（-am）でも規約を検証する' \
  "git commit -am 'wip'" feat/existing
run 2 '束ねた短縮フラグ（-qm）でも規約を検証する' \
  "git commit -qm 'wip'" feat/existing
run 2 '束ねた短縮フラグに紛れた -n（-an）を止める' \
  "git commit -an -m 'feat: x'" feat/existing
run 2 '束ねた短縮フラグに紛れた -n（-nm）を止める' \
  "git commit -nm 'feat: x'" feat/existing
run 2 '-m に値が直付けされた形（-m"wip"）でも規約を検証する' \
  'git commit -m"wip"' feat/existing
run 0 '束ねた短縮フラグでも規約に沿っていれば通す' \
  "git commit -am 'feat: なにかを追加'" feat/existing
run 0 'コミットメッセージ中の -n を禁止フラグと誤認しない' \
  "git commit -m 'fix: -n の扱いを直す'" feat/existing
run 0 'git push -n（dry-run）は commit の -n 禁止に巻き込まない' \
  'git push -n origin feat/existing' feat/existing
run 2 'cd で戻ってきた後の production コミット' \
  "cd $OTHER && cd $SESSION && git commit -m 'feat: x'"
run 2 'git -C でセッションのリポジトリを指定' \
  "cd $OTHER && git -C $SESSION commit -m 'なにか'"
run 2 'git -C . での production 直コミット' "git -C . commit -m 'feat: x'"
run 2 'git -C のパスがクォート付き（セッションのリポジトリ）' \
  "git -C \"$SESSION\" commit -m 'なにか'"
run 2 '解決できないパスへの cd は安全側（検査対象に残す）' \
  'cd "$OTHER_REPO" && git commit -m "なにか"'

echo
echo '=== production への push は書き方を問わず止める ==='
run 2 'git push（引数なし）' 'git push'
run 2 'git push origin HEAD' 'git push origin HEAD'
run 2 'git push -u origin HEAD' 'git push -u origin HEAD'
run 2 'git push origin（リモートのみ）' 'git push origin'
run 2 'リダイレクトを区切りと誤認しない' 'git push 2>&1'
run 2 'refs/heads/production を明示' 'git push origin HEAD:refs/heads/production'
run 2 '他ブランチから production へ明示' \
  'git push origin feat/existing:refs/heads/production' feat/existing
run 0 'production 上でも別ブランチの push は通す' \
  'git push origin feat/existing'
run 2 'git push --all（refspec を書かずに全ブランチを更新する）' \
  'git push --all origin' feat/existing
run 2 'git push --mirror' 'git push --mirror origin' feat/existing
run 2 'クォート付きの push 先' 'git push origin "production"' feat/existing
run 2 'クォート付きの refspec' "git push origin 'HEAD:production'"
# git は heads/production も refs/heads/production に解決する（DWIM）
run 2 'refspec の短縮形 heads/production' 'git push origin heads/production'
run 2 'HEAD:heads/production' 'git push origin HEAD:heads/production'
# 先頭の + は force push そのもの。heads/ を剥がす前に外さないと一致しない
run 2 '+heads/production' 'git push origin +heads/production'
run 2 '+refs/heads/production' 'git push origin +refs/heads/production'
# + は force push そのものなので、release/* 宛ては ask ではなく deny になる
run 2 '+release/* への push は force push として止める' \
  'git push origin +heads/release/1.0.0' feat/existing
run 0 '作業ブランチからの push' 'git push -u origin feat/existing' feat/existing

echo
echo '=== hotfix/* への push も確認を求める（staging へデプロイされる） ==='
run 0 'hotfix/* への push は ask（deny ではない）' \
  'git push origin hotfix/1.0.1' feat/existing
expect '"permissionDecision": "ask"' 'hotfix/* への push は確認を求める'

echo
echo '=== 検査の迂回を止める ==='
run 2 '絶対パスの git（production 直コミット）' "/usr/bin/git commit -m 'feat: x'"
run 2 '絶対パスの git（規約外メッセージ）' \
  "/usr/bin/git commit -m 'なにか'" feat/existing
run 2 '-c core.hooksPath で husky を無効化' \
  "git -c core.hooksPath=/dev/null commit -m 'feat: x'" feat/existing
run 2 '-c core.hookspath（設定キーは大文字小文字を区別しない）' \
  "git -c core.hookspath=/dev/null commit -m 'feat: x'" feat/existing
run 0 'コミットメッセージ中の -c core.hooksPath を迂回と誤認しない' \
  "git commit -m 'docs: -c core.hooksPath について書く'" feat/existing
run 2 'HUSKY=0 の前置きで husky を無効化' \
  "HUSKY=0 git commit -m 'feat: x'" feat/existing
run 2 'env HUSKY=0 の形' \
  "env HUSKY=0 git commit -m 'feat: x'" feat/existing
run 2 'GIT_CONFIG_* で core.hooksPath を注入' \
  "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null git commit -m 'feat: x'" \
  feat/existing
run 2 'GIT_CONFIG_PARAMETERS で core.hooksPath を注入' \
  "GIT_CONFIG_PARAMETERS=\"'core.hooksPath=/dev/null'\" git commit -m 'feat: x'" \
  feat/existing
run 2 '別セグメントでの export HUSKY=0' \
  "export HUSKY=0; git commit -m 'feat: x'" feat/existing
run 2 'git config core.hooksPath で husky を永続的に外す' \
  "git config core.hooksPath /dev/null; git commit -m 'feat: x'" feat/existing
run 2 'git config --local core.hooksPath' \
  "git config --local core.hooksPath /dev/null; git commit -m 'feat: x'" feat/existing
# 値を伴わない読み出しは設定を変えないので止めない
run 0 'git config core.hooksPath の読み出し' \
  "git config core.hooksPath" feat/existing
run 0 'git config --get core.hooksPath' \
  "git config --get core.hooksPath" feat/existing
run 0 'コミットメッセージ中の git config core.hooksPath を迂回と誤認しない' \
  "git commit -m 'docs: git config core.hooksPath の迂回を禁止する'" feat/existing
# 1 回限りの前置きは後続の git に効かない（CI で普通に使う形）
run 0 'HUSKY=0 yarn install は後続の git に影響しない' \
  'HUSKY=0 yarn install && git status' feat/existing
run 0 'コミットメッセージ中の HUSKY=0 を迂回と誤認しない' \
  "git commit -m 'docs: HUSKY=0 について書く'" feat/existing
# HUSKY= （空）は husky を無効化しない。継承した HUSKY=0 を打ち消す用途がある
run 0 'HUSKY=（空）は無効化ではないので止めない' \
  "HUSKY= git commit -m 'feat: x'" feat/existing
run 2 '--no-verif（長いオプションの前方一致）' \
  "git commit --no-verif -m 'feat: x'" feat/existing
# フラグをクォートで囲むと、短縮フラグの展開もメッセージの取り出しも一致せず、
# 規約の検証も迂回の検出も丸ごと飛んでいた
run 2 'クォート付きの -m でも規約を検証する' 'git commit "-m" "wip"' feat/existing
run 0 'クォート付きの -m でも規約どおりなら通す' \
  'git commit "-m" "feat: x"' feat/existing
run 2 "クォート付きの -m（シングルクォート）" \
  "git commit '-m' 'wip'" feat/existing
run 2 'クォート付きの束ねたフラグ（"-am"）も展開する' \
  'git commit "-am" "wip"' feat/existing
run 2 'クォート付きの --no-verify も迂回として止める' \
  'git commit "--no-verify" -m "feat: x"' feat/existing
run 0 'メッセージ中の "-m" をフラグと誤認しない' \
  "git commit -m 'docs: \"-m\" の使い方を書く'" feat/existing
run 2 '--mes（--message の前方一致）でも規約を検証する' \
  "git commit --mes 'wip'" feat/existing
run 2 '2 つ目の -m に規約どおりのメッセージを置いても通さない' \
  "git commit -m 'wip' -m 'feat: x'" feat/existing
run 0 '1 つ目の -m が規約どおりなら通す（2 つ目は本文）' \
  "git commit -m 'feat: x' -m 'wip'" feat/existing

# 複数行のメッセージはクォートの中に改行を持つ。絞り込みループがセグメントを
# 行単位で読み直すと 2 行目以降が丸ごと検査から落ちるため、終端の印で区切る
run 0 '複数行のメッセージ（ダブルクォート）' \
  'git commit -m "feat: なにかを追加

Co-Authored-By: someone <noreply@example.com>"' feat/existing
run 0 '複数行のメッセージ（シングルクォート）' \
  "git commit -m 'fix: なにかを直す

本文'" feat/existing
run 2 '複数行でも 1 行目が規約違反なら止める' \
  'git commit -m "wip

Co-Authored-By: someone <noreply@example.com>"' feat/existing
# sh -c / eval / バッククォートの中身は実際に実行される
run 2 'sh -c で包んだ production への push' \
  'sh -c "git push origin production"'
run 2 "bash -c（シングルクォート）" \
  "bash -c 'git push origin production'"
run 2 'eval で包んだ production への push' \
  'eval "git push origin production"'
run 2 'バッククォートの中の push' 'echo `git push origin production`'
run 2 'フラグを束ねた sh -cx' "sh -cx 'git push origin production'"
run 2 'パス付きのシェル（/bin/sh -c）' \
  '/bin/sh -c "git push origin production"'
# ANSI-C クォート（ドル記号 + 引用符）の \x20 を戻さないと 1 トークンのままになる
run 2 'ANSI-C クォートで空白をエスケープした形' \
  "sh -c \$'git\\x20push origin production'"
# 引用の中のエスケープされた引用符を閉じと誤読すると、その後ろの <<EOF を
# heredoc の開始と扱い、本文として除去した行が検査から落ちる
run 2 'エスケープされた引用符を含む行の <<EOF を heredoc と誤認しない' \
  'echo "see \" <<EOF"
git push origin production
EOF'
# 実際の git worktree add 以外の worktree トークンから走査しない
run 0 'git log --grep の引数の worktree add を作成と誤認しない' \
  'git log --grep worktree add ../foo-bar' feat/existing
run 2 'bash -lc' "bash -lc 'git push origin production'"
run 0 'コミットメッセージ中の sh -c / eval への言及は展開しない' \
  "git commit -m 'docs: eval \"git push origin production\" は禁止'" feat/existing

# 終端の無い heredoc はシェルでも構文エラー。heredoc と誤認すると、その行より
# 後ろのコマンドが丸ごと検査から落ちる
run 2 'クォート内の <<EOF を heredoc と誤認しない' \
  "echo 'see <<EOF docs'
git push origin production"
run 2 'コメント内の <<EOF を heredoc と誤認しない' \
  "# note <<EOF
git push origin production"

run 2 'here-string を heredoc と誤認しない' \
  "grep <<<'pattern' file
git commit -m 'wip'" feat/existing

echo
echo '=== ブランチ作成は checkout -b 以外の書き方も見る ==='
run 2 'git branch <名前> の命名規則違反' 'git branch not_kebab'
run 2 'git worktree add -b の命名規則違反' \
  'git worktree add -b bad_name ../wt'
run 0 'git branch <名前> でも規約に沿っていれば通す' 'git branch feat/new-thing'
run 0 'git branch -r --list はブランチ作成ではない' \
  "git branch -r --list 'origin/release/*'"
run 0 'git branch -D はブランチ作成ではない' 'git branch -D not_kebab'
run 0 'git branch（一覧）はブランチ作成ではない' 'git branch'
run 0 'git branch <名前> <分岐元> の分岐元を読む' \
  'git branch feat/new-thing production' feat/existing
# git branch は作成の意味を変えないフラグ（--track / -f / -q 等）を挟める。
# 挟まった形だけ命名・分岐元の検査が素通りしていた
run 2 'git branch --track の分岐元が release/*' \
  'git branch --track feat/foo origin/release/1.0.0'
run 2 'git branch -q の命名規則違反' 'git branch -q Foo'
run 2 'git branch --no-track の分岐元が release/*' \
  'git branch --no-track feat/foo release/1.0.0'
run 0 'git branch --track でも規約どおりなら通す' \
  'git branch --track feat/new-thing production' feat/existing
# -b の無い worktree add は basename(パス) の名前でブランチを作る
run 2 'worktree add <パス>（-b 無し）の命名規則違反' 'git worktree add ../foo-bar'
run 2 'チェーンの後ろにある worktree add も見る' \
  'git status && git worktree add ../foo-bar'
# git 2.19 以降 git branch -l は --create-reflog ではなく --list
run 0 'git branch -l はブランチ作成ではない' "git branch -l 'release/*'"
run 0 'worktree add <パス> <既存ブランチ> は作成ではない' \
  'git worktree add ../wt feat/existing'
run 2 'switch --create（長い形）の命名規則違反' 'git switch --create wip'
run 2 'checkout --orphan の命名規則違反' 'git checkout --orphan wip'
run 2 'worktree add <パス> -b（-b の前に非フラグ）の命名規則違反' \
  'git worktree add ../wt -b wip'
run 0 'switch --create でも規約に沿っていれば通す' 'git switch --create feat/new-thing'
# worktree add は <path> [<commit-ish>] の順。パスを分岐元と誤認しない
run 0 'worktree add -b <名前> <パス>（git のドキュメントの語順）' \
  'git worktree add -b feat/new-thing ../wt'
run 0 'worktree add <パス> -b <名前>' 'git worktree add ../wt -b feat/new-thing'
run 2 'worktree add の分岐元は パスの次のトークンで見る' \
  'git worktree add -b feat/new-thing ../wt release/1.0.0' feat/existing

# --orphan は親を持たないブランチを作るので、分岐元の検査が意味を持たない。
# 現在ブランチへのフォールバックに救われて production 上では通っていた
echo
echo '=== --orphan は書き方として禁じる ==='
run 2 'switch --orphan（命名規則を満たしていても止める）' \
  'git switch --orphan feat/new-thing'
run 2 'checkout --orphan（命名規則を満たしていても止める）' \
  'git checkout --orphan feat/new-thing'
run 0 'コミットメッセージ中の --orphan を誤検出しない' \
  "git commit -m 'docs: --orphan を禁じた理由を書く'" feat/existing

echo
echo '=== コミットメッセージのファイル指定 ==='
run 2 '空白を含むパスは 1 引数として扱う（読めないので止まる）' \
  'git commit -F "my file.txt"' feat/existing

echo
echo '=== 書き方の違いで取りこぼさない・誤検知しない ==='
run 2 'checkout -B も命名規則を見る' 'git checkout -B wip'
run 2 'checkout -q -b（フラグが間に入る）' 'git checkout -q -b wip'
run 0 'クォート付きのブランチ名' 'git checkout -b "feat/user-profile"'
run 0 '--message=<メッセージ>' 'git commit --message=feat:\ x' feat/existing
run 0 'fetch の production は force push の対象ではない' \
  'git fetch origin production && git push --force-with-lease origin feat/existing' \
  feat/existing

echo
echo '=== 分岐元をフラグと誤認しない ==='
run 0 'checkout -b <name> -q（分岐元は現在ブランチ = production）' \
  'git checkout -b docs/example -q'
run 2 'checkout -b <name> -q・現在ブランチが production でない' \
  'git checkout -b docs/example -q' feat/existing
refute '分岐元: -q' 'フラグを分岐元として報告しない'
run 0 'checkout -b <name> production' \
  'git checkout -b docs/example production' feat/existing
run 2 'checkout -b <name> -q release/1.0.0（分岐元は release）' \
  'git checkout -b docs/example -q release/1.0.0' feat/existing
run 0 'fix/* は release/* から切れる' \
  'git checkout -b fix/typo -q release/1.0.0' feat/existing

echo
echo '=== 全体レビューで見つかった穴（回帰） ==='
# #234: --unset / --remove-section も husky を外す
run 2 'git config --unset core.hooksPath' 'git config --unset core.hooksPath' feat/existing
run 2 'git config --unset-all core.hooksPath' \
  'git config --unset-all core.hooksPath' feat/existing
run 2 'git config --remove-section core' 'git config --remove-section core' feat/existing
run 2 'サブコマンド形（git config unset）' \
  'git config unset core.hooksPath' feat/existing
run 2 'サブコマンド形（git config set）' \
  'git config set core.hooksPath /dev/null' feat/existing
run 0 '読み出し（git config core.hooksPath）は通す' \
  'git config core.hooksPath' feat/existing
run 0 '読み出し（git config get）は通す' 'git config get core.hooksPath' feat/existing

# #235: alias 経由の呼び出し
run 2 '-c alias で commit を呼ぶ' \
  "git -c alias.ci='commit --no-verify' ci -m 'feat: x'" feat/existing
run 2 '-c alias で push を呼ぶ' \
  "git -c alias.p='push origin production' p" feat/existing
run 2 'alias を永続化する' "git config alias.ci 'commit -n'" feat/existing

# #236: コマンド解析の穴
run 2 "クォート付きのサブコマンド（git 'commit'）" \
  "git 'commit' -n -m wip" feat/existing
run 2 'クォートが途中に入るサブコマンド（co"mmit"）' \
  'git co"mmit" -n -m wip' feat/existing
run 2 'バックスラッシュ付きのサブコマンド' 'git c\ommit -n -m wip' feat/existing
run 2 'サブコマンドが置換（判定不能）' 'git $(echo commit) -n -m wip' feat/existing
run 0 'git --version はサブコマンド無しでも通す' 'git --version' feat/existing
run 0 'xargs へ渡す形は ask（deny ではない）' \
  "printf 'commit' | xargs git" feat/existing
expect '"permissionDecision": "ask"' 'xargs 経由の実行は確認を求める'
run 0 'パイプでシェルへ流す形は ask（deny ではない）' \
  "echo 'git commit -n -m wip' | sh" feat/existing
expect '"permissionDecision": "ask"' 'パイプ経由のシェル実行は確認を求める'
run 2 'パス付きシェルの heredoc も本文を検査する' \
  "/bin/sh <<'EOF'
git commit -n -m wip
EOF" feat/existing
run 2 '無クォートの heredoc 本文の置換は検査する' \
  "cat <<EOF > /dev/null
\$(git push origin production)
EOF" feat/existing
run 0 'クォート付き heredoc の本文はデータとして扱う' \
  "cat <<'EOF' > /tmp/example.md
git push origin production
EOF" feat/existing

# #237: refspec のグロブ・変数・--prune
run 2 'refspec のグロブ' "git push origin 'refs/heads/*:refs/heads/*'" feat/existing
run 2 'refspec のグロブ（プレフィックス）' \
  "git push origin 'refs/heads/prod*'" feat/existing
run 2 'refspec に変数' 'git push origin HEAD:$b' feat/existing
run 0 '--prune は ask（deny ではない）' \
  "git push --prune origin feat/existing" feat/existing
expect '"permissionDecision": "ask"' '--prune は確認を求める'

# #238: PR / Issue 本文に書いた git コマンドで止めない
run 0 'gh pr create の本文に push の例を書く' \
  "gh pr create --title 'feat: x' --body 'Never run git push origin production directly'" \
  feat/existing
run 0 'gh issue create の本文にブランチ作成の例を書く' \
  "gh issue create --title 'guard' --body 'repro: git checkout -b wip'" feat/existing

# #247: 標準入力で渡すメッセージ（heredoc）も件名を検証する
run 0 'git commit -F - の heredoc（規約どおり）' \
  "git commit -F - <<'EOF'
feat: x
EOF" feat/existing
run 2 'git commit -F - の heredoc（規約違反）' \
  "git commit -F - <<'EOF'
wip
EOF" feat/existing

# #284: 本文に書いたコマンド例（バッククォート付き）を実行として読まない。
# フックの修正を説明するコミットは必ずこの形になる
run 0 'commit -F - の本文のバッククォート内のコマンド例は通す' \
  "git commit -F - <<'EOF'
fix: x

- \`git commit -n\` が素通りしていた
EOF" feat/existing
run 0 'commit -m の本文のバッククォート内のコマンド例は通す' \
  "git commit -m \"\$(cat <<'EOF'
fix: x

- \`git commit -n\` が素通りしていた
EOF
)\"" feat/existing
# 受け手の判定は引用の外の区切りで切る。引用の中の ; まで区切りにすると
# owner から git commit が消え、本文がまたコマンドとして読まれる
run 0 'メッセージの中に ; があっても受け手を見失わない' \
  "git commit -m 'fix: a; b' -F - <<'EOF'
fix: a; b

- \`git commit -n\` が素通りしていた
EOF" feat/existing
# 行のどこかに sh 系の語があるだけで実行本文扱いにすると、コメントでも外れる
run 0 'heredoc の後ろのコメントの bash では実行本文扱いしない' \
  "git commit -F - <<'EOF' # bash
fix: x

- \`git commit -n\` が素通りしていた
EOF" feat/existing
# パイプでシェルへ流す形は本文が実行される（間接実行として確認を求める）
run 0 'heredoc をパイプでシェルへ流す形は確認を求める' \
  "cat <<'EOF' | sh
git push origin production
EOF" feat/existing
expect 'permissionDecision' 'パイプ経由のシェル実行は ask'
run 0 '本文の行頭のバッククォートを置換で書いた git と読まない' \
  "git commit -F - <<'EOF'
fix: x

\`git commit -n\` は素通りしていた
EOF" feat/existing
run 0 'commit -F - の本文の \$( ) のコマンド例は通す' \
  "git commit -F - <<'EOF'
fix: x

- \$(git push production) を止めた
EOF" feat/existing
run 0 'commit -F - の本文は <<\EOF（バックスラッシュ引用）でも通す' \
  "git commit -F - <<\\EOF
fix: x

- \`git commit -n\` が素通りしていた
EOF" feat/existing
# メッセージ本文として扱うのは、その行が実際にメッセージを受け取るときだけ。
# 行のどこかに git commit があるだけで本文をデータ扱いすると、同じ行に書いた
# シェルの heredoc（実行される本文）が検査から丸ごと落ちる
run 2 'git commit と同じ行のシェル heredoc は実行本文として検査する' \
  "echo 'git commit'; sh <<'EOF'
git push origin production
EOF" feat/existing
# heredoc の受け手は `<<` の直前の区切りから後ろで決める。行のどこかに
# git commit -m があるだけでメッセージ扱いにすると、同じ行の eval へ渡る本文が
# 検査から落ちる（eval は中身を静的に読めないので確認を求める形になる）
run 0 'commit と同じ行の eval の heredoc 本文はメッセージ扱いしない' \
  "git commit -m 'fix: ok'; eval \"\$(cat <<'EOF'
git push origin production
EOF
)\"" feat/existing
expect 'permissionDecision' '中身を読めない eval は確認を求める'
run 2 'メッセージを受け取らない commit と同じ行の heredoc 本文も検査する' \
  "git commit --amend --no-edit; sh <<'EOF'
git push origin production
EOF" feat/existing
# 本文がデータになるのはマーカーを引用した heredoc だけ。無クォートなら
# シェルが展開・実行するので、今までどおり検査する
run 2 '無クォートの commit heredoc 本文の置換は検査する' \
  "git commit -F - <<EOF
fix: x

\$(git commit -n)
EOF" feat/existing

# 引用符付きの環境変数を前置きしてもコマンド語を取り違えない
run 2 '引用符に空白を含む環境変数を前置きしても git を検査する' \
  "FOO='a b' git commit -n -m wip" feat/existing
run 0 '同じ前置きで規約どおりのメッセージなら通す' \
  "FOO='a b' git commit -m 'feat: x'" feat/existing

# 先行する別の heredoc の本文を件名として検証しない
run 2 '先行する heredoc があっても commit 本文を検証する' \
  "cat <<'X' > /dev/null
feat: これは別の本文
X
git commit -F - <<'EOF'
wip
EOF" feat/existing

# #239: 破壊的変更の件名
run 0 'feat!: を許可する' "git commit -m 'feat!: breaking'" feat/existing
run 0 'feat(scope)!: を許可する' \
  "git commit -m 'feat(web)!: breaking scoped'" feat/existing

# #240: 分岐元の書き方とブランチの改名
run 0 'production 上で checkout -b <name> HEAD' 'git checkout -b feat/x HEAD'
run 0 'production 上で checkout -b <name> @' 'git checkout -b feat/x @'
run 0 'refs/remotes/origin/production を分岐元に書く' \
  'git checkout -b feat/x refs/remotes/origin/production' feat/existing
run 2 'branch -c の新しい名前も命名規則の対象' \
  'git branch -c feat/existing BAD' feat/existing
run 2 'branch -m の新しい名前も命名規則の対象' \
  'git branch -m BAD_NAME' feat/existing
run 0 'branch -m で規約どおりの名前へ改名する' \
  'git branch -m feat/renamed-branch' feat/existing

echo
echo '=== chore/ は許可する（バージョン上げ・依存更新の置き場） ==='
run 0 'chore/* を production から切る' 'git checkout -b chore/bump-prettier-config'
run 2 'chore/ もケバブケースを外れると弾く' 'git checkout -b chore/Bump_Config'

echo
echo '=== #243: 文章だけの規約を機械的に止める ==='
run 2 'PR のマージは止める' 'gh pr merge 12 --squash' feat/existing
expect 'PR のマージを止めました' 'PR のマージであることを伝える'
run 0 'gh pr create の本文に書いた gh pr merge は素通し' \
  "gh pr create --body 'マージは gh pr merge 12 --squash で行う'" feat/existing
refute 'permissionDecision' '本文中のコマンド例では確認を求めない'

run 0 'ローカルブランチの削除は ask' 'git branch -D feat/other' feat/existing
expect 'ブランチの削除' '削除であることを伝える'
# 回帰: 単独のフラグしか見ておらず、束ねた -df / -dr / -Dr が素通りしていた（#300）
run 0 'ローカルブランチの削除（-df）は ask' 'git branch -df feat/other' feat/existing
expect 'ブランチの削除' '束ねた短縮フラグでも検出する'
run 0 'リモート追跡ブランチの削除（-dr）は ask' \
  'git branch -dr origin/feat/other' feat/existing
expect 'ブランチの削除' '-dr でも検出する'
run 0 'リモート追跡ブランチの削除（-Dr）は ask' \
  'git branch -Dr origin/feat/other' feat/existing
expect 'ブランチの削除' '-Dr でも検出する'
run 0 'リモートブランチの削除（--delete）は ask' \
  'git push origin --delete feat/other' feat/existing
expect 'リモートのブランチ削除' 'リモート削除であることを伝える'
run 0 'リモートブランチの削除（:branch）は ask' \
  'git push origin :feat/other' feat/existing
expect 'リモートのブランチ削除' 'コロン形式でも検出する'
run 0 'ブランチの一覧は削除ではない' "git branch -r --list 'origin/release/*'" feat/existing
refute 'permissionDecision' '一覧では確認を求めない'
run 0 'd / D を含まない短縮フラグは削除ではない' 'git branch -vv' feat/existing
refute 'permissionDecision' '-vv では確認を求めない'
run 0 '追跡先の設定は削除ではない' \
  'git branch --set-upstream-to=origin/production' feat/existing
refute 'permissionDecision' '--set-upstream-to では確認を求めない'

run 0 '作業ブランチへの force push は ask' \
  'git push --force origin feat/existing' feat/existing
expect '履歴の書き換え' 'force push であることを伝える'
run 2 'production への force push は deny のまま' \
  'git push --force origin production' feat/existing
run 0 '通常の push は素通し' 'git push -u origin feat/existing' feat/existing
refute 'permissionDecision' '通常の push では確認を求めない'

run 0 'feat/* 同士のマージは ask' 'git merge feat/other' feat/existing
expect 'feat/* 同士の取り込み' 'マージルール違反であることを伝える'
run 0 'feat/* から release/* のマージは素通し' \
  'git merge origin/release/1.0.0' feat/existing
refute 'permissionDecision' 'release/* の取り込みでは確認を求めない'
run 0 'production 上での feat/* マージは対象外' 'git merge feat/other'
refute 'permissionDecision' 'feat/* に居ないときは対象外'

run 2 'merge --no-verify は deny' 'git merge --no-verify feat/other' feat/existing
run 2 'rebase --no-verify は deny' 'git rebase --no-verify production' feat/existing

# 回帰(#270): merge の字面だけを見ていたため、同じ結果になる rebase / pull /
# cherry-pick と refs/heads/ 付きの指定が素通りしていた
run 0 'feat/* の rebase も ask' 'git rebase feat/other' feat/existing
expect 'feat/* 同士の取り込み' 'rebase もマージルール違反として扱う'
run 0 'feat/* の pull も ask' 'git pull origin feat/other' feat/existing
expect 'feat/* 同士の取り込み' 'pull もマージルール違反として扱う'
run 0 'feat/* の cherry-pick も ask' 'git cherry-pick feat/other' feat/existing
expect 'feat/* 同士の取り込み' 'cherry-pick もマージルール違反として扱う'
run 0 'refs/heads/ 付きの merge も ask' \
  'git merge refs/heads/feat/other' feat/existing
expect 'feat/* 同士の取り込み' 'refs/heads/ 接頭辞を剥がして比較する'
run 0 'release/* の rebase は素通し' \
  'git rebase origin/release/1.0.0' feat/existing
refute 'permissionDecision' 'release/* の取り込みでは確認を求めない（rebase）'
run 0 '引数の無い pull は素通し' 'git pull' feat/existing
refute 'permissionDecision' '自分のブランチの pull は対象外'
run 0 '自分のブランチの pull は素通し' \
  'git pull origin feat/existing' feat/existing
refute 'permissionDecision' 'リモートから自分のブランチを取り込むだけなら確認しない'
run 0 '自分のブランチの rebase も素通し' \
  'git rebase origin/feat/existing' feat/existing
refute 'permissionDecision' 'rebase でも自分のブランチは対象外'
# 回帰(#285 レビュー): -- は引数の区切りであって走査の終わりではない
run 0 '-- の後ろの取り込み元も見る' 'git merge -- feat/other' feat/existing
expect 'feat/* 同士の取り込み' '-- の後ろでもマージルール違反として扱う'

echo
echo '=== #269: 予約語・ラッパー語の後ろの git も検査する ==='
# セグメント先頭のトークンだけを見ていたため、実行を包む語や複合コマンドの
# 予約語を挟むだけで --no-verify 禁止・メッセージ規約・直接コミット禁止が外れた
run 2 'command 経由でも検査する' 'command git commit -n -m wip' feat/existing
run 2 '波括弧の中でも検査する' '{ git commit -n -m wip; }' feat/existing
run 2 'if / then の後ろでも検査する' \
  'if true; then git commit -n -m wip; fi' feat/existing
run 2 'while / do の後ろでも検査する' \
  'while false; do git commit -n -m wip; done' feat/existing
run 2 'exec 経由でも検査する' 'exec git commit -n -m wip' feat/existing
run 2 'time 経由でも検査する' 'time git commit -n -m wip' feat/existing
run 2 '否定（!）の後ろでも検査する' '! git commit -n -m wip' feat/existing
run 2 'nohup 経由でも検査する' 'nohup git commit -n -m wip' feat/existing
run 2 '変数で書いた git は判定不能として deny' \
  'g=git; $g commit -n -m wip' feat/existing
expect '検査できない' '判定不能であることを伝える'
run 2 'コマンド置換で書いた git も deny' \
  '"$(which git)" commit -n -m wip' feat/existing
run 2 'バッククォートで書いた git も deny' \
  '`which git` commit -n -m wip' feat/existing
expect '検査できない' 'バッククォートのコマンド位置も判定不能として扱う'
run 0 'コマンド例の引用は素通し' \
  'echo "command git commit -n -m wip"' feat/existing
run 0 '包む語があっても規約どおりなら通す' \
  'command git commit -m "feat: x"' feat/existing
# 置換というだけで止めない（git と無関係なコマンドを巻き込まない）
run 0 '置換で書いた git 以外のコマンドは素通し' \
  '$NODE scripts/x.mjs && git status' feat/existing
run 0 '引数の位置の置換は対象外' 'echo $(date) && git status' feat/existing
run 0 'バッククォートでも git 以外なら素通し' \
  '`which node` script.js && git status' feat/existing

# 回帰(#285 レビュー): ラッパーが取るオプションを読み飛ばさないと、
# ラッパー名の直後のフラグがコマンド名として確定して検査が外れる
run 2 'sudo のオプション付きでも検査する' \
  'sudo -u root git commit -n -m wip' feat/existing
run 2 'command のオプション付きでも検査する' \
  'command -p git commit -n -m wip' feat/existing
run 2 'time のオプション付きでも検査する' \
  'time -p git commit -n -m wip' feat/existing
run 2 'time の値付きオプションでも検査する' \
  'time -o /tmp/t git commit -n -m wip' feat/existing
run 2 'exec の値付きオプションでも検査する' \
  'exec -a foo git commit -n -m wip' feat/existing
run 0 'ラッパー経由でも git でなければ素通し' \
  'sudo -u root apt update && git status' feat/existing

# 回帰(#285 レビュー): ダブルクォートの中でも $( … ) とバッククォートは
# シェルが評価する。区切らないと中身が外側のコマンドの一部として素通りする
run 2 'ダブルクォート内のコマンド置換も検査する' \
  'echo "$(git commit -n -m wip)"' feat/existing
run 2 'ダブルクォート内のバッククォートも検査する' \
  'echo "`git commit -n -m wip`"' feat/existing
# シングルクォートの中はシェルが評価しないので、今までどおり素通し
run 0 'シングルクォート内の置換は素通し' \
  "echo '\$(git commit -n -m wip)'" feat/existing
run 0 'git を含まない置換は切り出さない' 'echo "$(date)"' feat/existing

echo
echo '=== #268: 同じコマンド内のブランチ切り替えを判定に使う ==='
# フック実行時の HEAD だけで判定していたため、.claude/rules/git.md が勧める手順を
# 1 コマンドで書くと production 上で「直接コミット」と誤判定していた
run 0 'checkout -b した先でのコミットは通す' \
  'git checkout -b feat/new-thing && git commit --allow-empty -m "feat: x"'
run 0 'switch -c でも同じ' \
  'git switch -c feat/new-thing && git commit --allow-empty -m "feat: x"'
run 0 '既存ブランチへ checkout してからのコミットも通す' \
  'git checkout feat/existing && git commit --allow-empty -m "feat: x"'
run 2 'ブランチを切らないコミットは deny のまま' \
  'git commit --allow-empty -m "feat: x"'
expect 'production への直接コミット' 'production 上の直接コミットは止める'
run 2 'checkout がパスならブランチ切り替えとみなさない' \
  'git checkout src/app.ts && git commit --allow-empty -m "feat: x"'
run 2 '切り替え先が release/* ならコミットは deny' \
  'git checkout release/1.0.0 && git commit --allow-empty -m "feat: x"'
expect 'release/* への直接コミット' 'release/* への直接コミットも止める'
run 2 'ブランチを切っても規約違反のメッセージは deny' \
  'git checkout -b feat/new-thing && git commit --allow-empty -m "wip"'
# && 以外の区切りでは、checkout が失敗しても commit が走る。
# 切り替えの成功を前提にできないので実行時の HEAD で判定する
run 2 'セミコロン区切りでは切り替えを前提にしない' \
  'git checkout -b feat/new-thing ; git commit --allow-empty -m "feat: x"'
expect 'production への直接コミット' '; の後ろは production 上のコミットとして扱う'
run 2 '|| 区切りでも前提にしない' \
  'git checkout -b feat/new-thing || git commit --allow-empty -m "feat: x"'
# 回帰(#285 レビュー): 最初の commit で打ち切ると、後半の切り替え先が
# production でも通ってしまう。commit ごとに行き先を評価する
run 2 '2 つ目の commit が production へ戻るなら deny' \
  'git checkout -b feat/new-thing && git commit --allow-empty -m "feat: x" && git checkout production && git commit --allow-empty -m "feat: y"'
expect 'production への直接コミット' '後半のコミット先も見る'
run 0 '同じブランチへの複数コミットは通す' \
  'git checkout -b feat/new-thing && git commit --allow-empty -m "feat: x" && git commit --allow-empty -m "feat: y"'

# 回帰(#268): refspec 0 個を一律「現在ブランチへの push」と解釈していたため、
# production 上でのタグ push がブランチへの直接 push としてブロックされていた
run 0 'production 上でもタグだけの push は通す' 'git push origin --tags'
refute 'production への直接 push' 'タグの push はブランチ更新と見なさない'
run 2 '--tags でも refspec に production があれば deny' \
  'git push origin --tags production'
run 2 'refspec の無い push は deny のまま' 'git push origin'
# タグの force push はリモートのタグを別のコミットへ動かす（履歴の書き換え）
run 0 'タグの force push は ask' 'git push --force --tags origin' feat/existing
expect 'タグの force push' 'タグの付け替えであることを伝える'
run 0 'force の無いタグ push は素通し' 'git push --tags origin' feat/existing
refute 'permissionDecision' '通常のタグ push では確認を求めない'

echo
echo '=== #245: claude/* の免除はハーネスのセッション内だけ ==='
run 2 'production から claude/* は切れない' \
  'git checkout -b claude/whatever' 
run 2 'claude/ を付けても命名・分岐元の検査は外せない' \
  'git checkout -b claude/Whatever_Name feat/existing' feat/existing
run 0 'claude/* セッション内なら名前の形式を問わない' \
  'git checkout -b claude/Whatever_Name' claude/session-abc123
run 0 'claude/* セッション内でセッションブランチを切り直せる' \
  'git checkout -B claude/session-abc123 production' claude/session-abc123
run 2 'claude/* セッション内でも feat/* からは切れない' \
  'git checkout -b claude/other feat/existing' claude/session-abc123

echo
echo '=== レビュー指摘の回帰（#265） ==='
# 複数 refspec のとき、最初に当たった判定で確定すると
# `git push --force origin feat/x production` が production の deny に届かない
run 2 '複数 refspec は最も重い判定を採る（作業ブランチが先）' \
  'git push --force origin feat/existing production' feat/existing
run 2 '複数 refspec は最も重い判定を採る（production が先）' \
  'git push --force origin production feat/existing' feat/existing

# git の標準形 +<src>:<dst> では + が送信元側に付く。: で割ってから見ていると
# force と判定できず、release/* への強制 push が通常 push の ask になる
run 2 '+HEAD:release/* は force push として deny' \
  'git push origin +HEAD:release/1.0.0' feat/existing
run 0 '+HEAD:feat/* は force push の ask' \
  'git push origin +HEAD:feat/existing' feat/existing
expect '履歴の書き換え' '送信元側の + でも force として扱う'

# gh の検査は展開後のコマンドを見る。raw のまま正規表現で見ると
# heredoc 本文に誤反応し、sh -c 越しは見逃す
run 2 'sh -c 越しの gh pr merge も止める' "sh -c 'gh pr merge 12'" feat/existing
expect 'PR のマージを止めました' '展開してから判定する'
run 2 'gh -R owner/repo pr merge も止める' \
  'gh -R geckou/project-starter pr merge 12' feat/existing
expect 'PR のマージを止めました' 'グローバルフラグを挟んでも検出する'
run 0 'heredoc 本文の gh pr merge は素通し' \
  "cat <<'EOF' > memo.md
gh pr merge 12 --squash
EOF" feat/existing
refute 'permissionDecision' 'データとして書いた行では確認を求めない'
run 0 'gh pr create の本文（複数行）も素通し' \
  "gh pr create --body '手順:
gh pr merge 12 --squash
以上'" feat/existing
refute 'permissionDecision' '複数行の --body でも誤検知しない'

# 複製（-c / -C）は指定したブランチの先端に新しいブランチを作る＝分岐そのもの。
# 改名（-m / -M）と同じ「分岐元なし」扱いにすると、分岐元の検査を迂回できる
run 2 'branch -C で claude/* の分岐元検査を迂回できない' \
  'git branch -C feat/existing claude/new' claude/session-abc123
run 2 'branch -C の分岐元も production 縛り' \
  'git branch -C feat/existing feat/copied' feat/existing
run 0 'branch -C を production から切るのは通す' \
  'git branch -C production feat/copied'
run 0 'branch -M（改名）は分岐元を持たないので従来どおり' \
  'git branch -M feat/existing feat/renamed' feat/existing

echo
echo '=== 引用の中の置換・heredoc の本文で後続のコマンドを見失わない（#393） ==='
run 2 'ダブルクォートの中のバッククォートのあとの push' \
  'echo "x `date`" && git push origin production' feat/existing
run 2 'gh pr create の本文（heredoc）にバッククォートがあっても後続の push を見る' \
  "gh pr create --title \"feat: x\" --body \"\$(cat <<'EOF'
## Summary
use \`foo\` here
EOF
)\" && git push origin production" feat/existing
run 2 'commit -F- の heredoc の本文に引用符があっても次の行の push を見る' \
  "git commit -F- <<'EOF'
feat: it's \"x\"
EOF
git push origin production" feat/existing
run 2 'メッセージの中の置換に引用符があっても後続の push を見る' \
  'git commit -m "feat: $(echo "it'"'"'s")" && git push origin production' feat/existing
run 2 'メッセージの中の置換に ) を含む引用があっても -n を見る' \
  'git commit -m "feat: $(echo ")")" -n' feat/existing
run 2 '引用なしの置換の後ろの production への push' \
  'git push $(git remote) production' feat/existing
run 2 '2 個目の commit の件名も検証する' \
  'git commit -m "feat: x" && git commit -m "wip"' feat/existing
run 0 "'…'\\''…' の形の規約どおりの件名" \
  "git commit -m 'feat: it'\\''s'" feat/existing

run 2 'gh pr create の本文（heredoc）に引用符や括弧があっても後続の push を見る' \
  "gh pr create --title \"feat: x\" --body \"\$(cat <<'EOF'
it's (a \"quoted) text
EOF
)\" && git push origin production" feat/existing
run 0 'gh pr create の本文に書いた git push の例は検査しない' \
  "gh pr create --title \"feat: x\" --body \"\$(cat <<'EOF'
git push origin production
EOF
)\"" feat/existing
run 2 '引用なしのバッククォートの後ろの production への push' \
  'git push `git remote` production' feat/existing

run 0 '2 個の commit がどちらも規約どおりなら通す' \
  'git commit -m "feat: x" && git commit -m "fix: y"' feat/existing
run 2 '1 個目が規約違反なら 2 個目が規約どおりでも止める' \
  'git commit -m "wip"; git commit -m "feat: x"' feat/existing
run 0 'メッセージを取らない commit のあとの commit は、その -m を見る' \
  'git commit --amend --no-edit && git commit -m "feat: x"' feat/existing
run 0 '2 つ目の -m（本文）の中の ; は区切りではない' \
  "git commit -m 'feat: x' -m 'body; text'" feat/existing
run 0 'メッセージの中の置換に引用符がある規約どおりの件名' \
  'git commit -m "feat: $(echo "it'"'"'s")"' feat/existing

run 2 '置換で書いた push 先は判定できないので止める（引用なし）' \
  'git push origin $(echo production)' feat/existing
run 2 '置換で書いた push 先は判定できないので止める（引用付き）' \
  'git push origin "$(echo production)"' feat/existing
run 2 '置換で書いた push 先は判定できないので止める（バッククォート）' \
  'git push origin `echo production`' feat/existing
run 2 '置換で書いた refspec の宛先も止める' \
  'git push origin feat/existing:$(echo production)' feat/existing
run 2 '"$( … )" の中のバッククォートに書いた git を見る' \
  'echo "$(echo `git push origin production`)"' feat/existing
run 2 '"$( … )" の中の "`…`" に書いた git を見る' \
  'echo "$(echo "`git push origin production`")"' feat/existing
run 2 '引用の中の文字列の <<EOF を heredoc の開始と読まない' \
  'echo "$(date) <<EOF"
git push origin production
EOF' feat/existing

run 0 '中で git を呼ぶ置換の push 先は、引用の有無によらず通す' \
  'git push -u origin $(git branch --show-current)' feat/existing

echo
echo '=== リダイレクトは引数として読まない（#397） ==='
run 0 '2>&1 を分岐元と読まない' 'git checkout -b feat/x 2>&1 | tail -3'
run 0 '>/dev/null 2>&1 を分岐元と読まない' 'git checkout -b feat/x >/dev/null 2>&1'
run 0 '離れて書いた対象（2> log）を分岐元と読まない' 'git checkout -b feat/x 2> log'
run 0 '名前に続けて書いたリダイレクト（feat/x>/dev/null）' 'git checkout -b feat/x>/dev/null'
run 0 'git branch <名前> 2>&1' 'git branch feat/x 2>&1'
run 2 'リダイレクトの手前の分岐元は従来どおり見る' \
  'git checkout -b feat/x release/1.0.0 2>&1'
expect '現在の分岐元: release/1.0.0' '分岐元として release を挙げる'
run 2 '名前に続けて書いたリダイレクトでも命名規則を見る' 'git checkout -b Bad>/dev/null'
run 2 '宛先に続けて書いたリダイレクトでも production への push を止める' \
  'git push origin production>/dev/null' feat/existing
expect 'production への直接 push' 'production への push として止める'
run 2 '離れて書いたリダイレクトの後ろでも production への push を止める' \
  'git push origin > log production' feat/existing
run 0 '名前付きの fd（{fd}>）も分岐元と読まない' 'git checkout -b feat/x {fd}>/dev/null'
run 2 '続けて書いたリダイレクトで --no-verify を隠せない' \
  'git push origin --no-verify>x' feat/existing
expect '--no-verify' '検証スキップとして止める'
run 2 '語に続けて書いた &> の手前の production への push を止める' \
  'git push origin production&>/dev/null' feat/existing
run 2 '語に続けて書いた &> で --no-verify を隠せない' \
  'git push origin --no-verify&>x' feat/existing
run 2 'プロセス置換はリダイレクトとして外さない' \
  'git checkout -b feat/x <(echo a) release/1.0.0'
run 0 '引用の中の > はリダイレクトではない' \
  'git commit -m "feat: a > b を追加"' feat/existing

echo
echo '=== アプリ単独のリリース release/<アプリ>/<バージョン> ==='
run 0 'release/<バージョン> は従来どおり切れる' 'git checkout -b release/1.1.0'
run 0 'release/<アプリ>/<バージョン> を切れる' 'git checkout -b release/site/0.1.0'
run 0 '<アプリ> はケバブケースなら可' 'git checkout -b release/landing-page/1.0.0-rc1'
run 2 '<アプリ> がケバブケースでない' 'git checkout -b release/Site/0.1.0'
expect 'release/site/0.1.0' '書式の例を示す'
run 2 '階層は <アプリ>/<バージョン> の 2 段まで' 'git checkout -b release/site/web/0.1.0'
run 2 '<バージョン> が空' 'git checkout -b release/site/'
run 2 'hotfix/ はアプリ単独を許さない' 'git checkout -b hotfix/site/0.1.0'
run 0 'release/<アプリ>/* への push も ask' \
  'git push origin release/site/0.1.0' feat/existing
expect '"permissionDecision": "ask"' 'アプリ単独のリリースへの push も確認を求める'
expect '既定では配らない' 'アプリ単独のリリースは既定で配らないことを伝える'
run 2 'release/<アプリ>/* への force push は deny' \
  'git push --force origin release/site/0.1.0' feat/existing
run 0 'アプリ単独のリリースの取り込みは確認を求める' \
  'git merge origin/release/site/0.1.0' feat/existing
expect '"permissionDecision": "ask"' 'アプリ単独のリリースを作業ブランチへ取り込むときは確認を求める'
run 0 'rebase でも確認を求める' 'git rebase origin/release/site/0.1.0' feat/existing
expect 'アプリ単独のリリース' '取り込まない理由を伝える'
run 0 '全体のリリースの取り込みは確認を求めない' \
  'git merge origin/release/1.0.0' feat/existing
refute 'permissionDecision' '全体のリリースは従来どおり素通し'

echo
echo '=== 引用の中の置換で、git の呼び方によらず中身を見る（#400） ==='
run 2 '"$( … )" の中の改行のあとの git' \
  'echo "$(echo hi
git push origin production)"' feat/existing
run 2 '"$( … )" の中の sh -c に書いた git' \
  'echo "$(sh -c "git push origin production")"' feat/existing
run 2 '"$( … )" の中のパス付きの git' \
  'echo "$(/usr/bin/git push origin production)"' feat/existing
run 2 '"$( … )" の中の \git' \
  'echo "$(\git push origin production)"' feat/existing
run 0 '"$( … )" の中の heredoc の本文に書いた git は数えない' \
  "echo \"\$(cat <<'EOF'
git push origin production
EOF
)\"" feat/existing
run 0 '"$( … )" の中の git 以外のコマンドは従来どおり' \
  'echo "$(date) $(echo "x (y)")" && git status' feat/existing
run 0 '"$( … )" の中の sh -c に書いた git 以外のコマンド' \
  'echo "$(sh -c "echo hi")"' feat/existing

run 2 '"$( … )" の中の heredoc の後ろの git は見る' \
  "echo \"\$(cat <<'EOF'
x
EOF
echo; git push origin production)\"" feat/existing
run 2 '記号を含むマーカー（A-B）の heredoc の後ろの git は見る' \
  "echo \"\$(cat <<'A-B'
x
A-B
  git push origin production)\"" feat/existing
run 2 '引用の中の << は heredoc の開始ではない' \
  "echo \"\$(echo '<<x'
  git push origin production)\"" feat/existing
run 2 '算術式の << は heredoc の開始ではない' \
  'echo "$(echo $((1<<2))
  git push origin production)"' feat/existing

echo
echo '=== sh -c の展開で引用の状態を行をまたいで持ち越す（#402） ==='
run 2 '前の行から続く "$( … )" の後ろの sh -c を展開する' \
  'echo "$(echo a
)" && sh -c '"'"'git push origin production'"'"'' feat/existing
run 2 'gh pr create の本文の heredoc の後ろの sh -c を展開する' \
  "gh pr create --title \"feat: x\" --body \"\$(cat <<'EOF'
it's (a) \"q\"
EOF
)\" && sh -c 'git push origin production'" feat/existing
run 2 '複数行の -m の後ろの sh -c を展開する' \
  'git commit -m "feat: x

body" && sh -c '"'"'git push origin production'"'"'' feat/existing
run 0 'コミットメッセージの本文の引用符で状態をずらさない' \
  "git commit -m \"\$(cat <<'EOF'
feat: x

it's a \"test\"
EOF
)\" && sh -c 'git status'" feat/existing

run 2 'コメントの中の引用符で、次の行の sh -c の展開をずらさない' \
  "# don't push
sh -c 'git push origin production'" feat/existing
run 2 '行末のコメントの中の引用符で、次の行の eval の展開をずらさない' \
  "cd sub  # it's the app
eval 'git push origin production'" feat/existing
run 2 'エスケープした空白の後ろの # はコメントではない' \
  "echo a\\ #; sh -c 'git push origin production'" feat/existing
run 2 '${ } の中の # はコメントではない' \
  "echo \${x:- #}; sh -c 'git push origin production'" feat/existing
run 2 'コミットメッセージの本文の引用符のあとの sh -c も展開する' \
  "git commit -m \"\$(cat <<'EOF'
feat: x

it's a test
EOF
)\" && sh -c 'git push origin production'" feat/existing
run 2 'commit -F - の本文の引用符のあとの sh -c も展開する' \
  "git commit -F - <<'EOF'
feat: x
it's
EOF
sh -c 'git push origin production'" feat/existing

run 2 'バッククォートの中の sh -c も展開する' \
  "echo \`sh -c 'git push origin production'\`" feat/existing
run 2 'バッククォートの中の引用符で、次の行の sh -c の展開をずらさない' \
  "echo \`echo \"a\`
sh -c 'git push origin production'" feat/existing

echo
echo '=== 引用の読みのずれで後続の sh -c を見失わない（#404） ==='
run 2 '引用符なしの heredoc のメッセージ本文の引用符のあとの sh -c' \
  "git commit -m \"\$(cat <<EOF
feat: x
it's
EOF
)\" && sh -c 'git push origin production'" feat/existing
run 2 '引用符なしの heredoc の -F - 本文の引用符のあとの sh -c' \
  "git commit -F - <<EOF
feat: x
it's
EOF
sh -c 'git push origin production'" feat/existing
run 0 '引用符なしの heredoc の規約どおりのメッセージ' \
  "git commit -m \"\$(cat <<EOF
feat: x

it's \"ok\" (really)
EOF
)\"" feat/existing
run 2 '引用符なしの heredoc のメッセージでも件名を検証する' \
  "git commit -m \"\$(cat <<EOF
wip
EOF
)\"" feat/existing
run 2 "\$'…' の中の \\' のあとの sh -c" \
  "echo \$'it\\'s' && sh -c \"git push origin production\"" feat/existing
run 0 "\$'…' の中の \\' を含む規約どおりの件名" \
  "git commit -m \$'feat: it\\'s'" feat/existing
run 2 ';# のコメントの中の引用符のあとの sh -c' \
  "echo a;# it's
sh -c \"git push origin production\"" feat/existing
run 2 '(( )) を閉じたあとのコメントの中の引用符のあとの sh -c' \
  "(( x = 1 )) # don't
sh -c \"git push origin production\"" feat/existing
run 2 'エスケープしたバックスラッシュのあとの空白に続くコメント' \
  "echo a\\\\ # it's
sh -c \"git push origin production\"" feat/existing
run 2 '行継続の直後の行頭のコメント' \
  "echo a \\
# it's
sh -c \"git push origin production\"" feat/existing
run 0 '置換の閉じに続く # はコメントではない' \
  'echo $(echo a)#x && git status' feat/existing
run 2 '複数行の sh -c の中の git も見る（シングルクォート）' \
  "sh -c 'echo a
git push origin production'" feat/existing
run 2 '複数行の sh -c の中の git も見る（ダブルクォート）' \
  "bash -c \"git status
git push origin production\"" feat/existing
run 0 '複数行の sh -c の中の git 以外のコマンドは通す' \
  "sh -c 'echo a
echo b'" feat/existing

run 2 '引用符なしの heredoc の本文で次の行へ続く置換の中の git を見る' \
  'git commit -m "$(cat <<EOF
feat: x
$(
git push origin production
)
EOF
)"' feat/existing
run 2 '引用符なしの heredoc の本文の行継続のあとの git を見る' \
  'git commit -F - <<EOF
feat: x
$(git push \
origin production)
EOF' feat/existing
run 2 "エスケープした \\\$' は ANSI-C クォートではない" \
  "echo \\\$'a\\' && git push origin production #'" feat/existing
run 2 "\$\$' の ' は ANSI-C クォートではない" \
  "echo \$\$'a\\' && git push origin production #'" feat/existing
run 2 '複数行の bash -c "…" の中の \" のあとの push を見る' \
  'bash -c "echo a
echo \"b\"" && git push origin production' feat/existing
run 2 '複数行の bash -c "…" の中の対にならない引用符のあとの push を見る' \
  "bash -c \"echo a
echo it's\" && git push origin production" feat/existing
run 0 'bash -c の中の heredoc のコミットメッセージ本文はコマンドとして読まない' \
  "bash -c 'git commit -F - <<EOF
feat: x

git push origin production is forbidden
EOF'" feat/existing

run 2 '1 行の sh -c "…" はコメントの中の引用符があっても展開する' \
  "sh -c \"git push origin production # it's\"" feat/existing
run 2 '1 行の eval "…" はコメントの中の引用符があっても展開する' \
  "eval \"git push origin production # don't\"" feat/existing
run 2 'ANSI-C クォートの中のバッククォートは置換ではない' \
  "echo \$'\`' && sh -c \"git push origin production\"" feat/existing
run 2 "\$'…\\'…' と同じ行の heredoc の本文を見失わない" \
  "echo \$'it\\'s' && cat <<EOF
it's
EOF
git push origin production" feat/existing
run 2 '文字列の中に書いた git commit -m $(cat <<EOF は heredoc の開始ではない' \
  'echo "git commit -m \$(cat <<EOF"
git push origin production
EOF' feat/existing
run 2 'コメントの中に書いた git commit -m "$(cat <<EOF は heredoc の開始ではない' \
  'echo hi # git commit -m "$(cat <<EOF
git push origin production
EOF' feat/existing
run 0 '<<- の heredoc のメッセージは先頭のタブを除いた件名で検証する' \
  "git commit -m \"\$(cat <<-EOF
	feat: x
	it's
	EOF
)\"" feat/existing

echo
echo '=== sh -c "…" の中の置換に書いた引用符で展開の範囲をずらさない（#406） ==='
run 2 'bash -c "…" の中の $( … ) の引用符のあとの sh -c' \
  "bash -c \"x=\$(echo \"it's\")
echo b\" ; sh -c 'git push origin production'" feat/existing
run 2 'bash -c "…" の中の $( … ) の引用符と同じ中身の git' \
  "bash -c \"x=\$(echo \"it's\")
git push origin production\"" feat/existing
run 2 '1 行の sh -c "…" の中の $( … ) の引用符と同じ中身の git' \
  "sh -c \"echo \$(echo \"a\") && git push origin production\"" feat/existing
run 0 'sh -c "…" の中の $( … ) に引用符がある git 以外のコマンド' \
  "sh -c \"echo \$(echo \"it's\")\"" feat/existing

run 2 'bash -c "…" の中のバッククォートの \" は戻してから読む' \
  "bash -c \"echo \`echo \\\"'\\\"\`\";git push origin production" feat/existing
run 2 'sh -c "…" の中のバッククォートの \"it'"'"'s\" のあとの sh -c' \
  "sh -c \"x=\`echo \\\"it's\\\"\`\" ; sh -c 'git push origin production'" feat/existing
run 2 'eval "$( … "git …")" は置換の出力を実行するので止める' \
  'eval "$(echo "git push origin production")"' feat/existing
run 2 'sh -c "$( … "git …")" は置換の出力を実行するので止める' \
  'sh -c "$(printf '"'"'%s'"'"' "git push origin production")"' feat/existing
run 0 'sh -c "cd $(git rev-parse --show-toplevel) && …" は置換が先頭ではないので通す' \
  'sh -c "cd $(git rev-parse --show-toplevel) && yarn test"' feat/existing
run 0 'eval "$(ssh-agent -s)" は git を含まないので通す' \
  'eval "$(ssh-agent -s)"' feat/existing

run 2 'sh -c "…" の中の $'"'"'…\'"'"'…'"'"' を閉じない引用と取り違えない' \
  "bash -c \"echo \\\$'\\\\'' '#'; git push origin production\"" feat/existing
run 0 'sh -c "…" の中の $'"'"'…\'"'"'…'"'"' と規約どおりのコミット' \
  "bash -c \"echo \\\$'a\\\\'b'; git commit -m 'feat: add x'\"" feat/existing
run 2 'sh -c "…" の中の置換のコメントの引用符で範囲を誤らない' \
  "bash -c \"x=\$(echo a # it's
)\"; git push origin production # ')\"" feat/existing
run 0 '先頭の置換が git を含まなければ、中身の後ろの git は置換の出力の実行ではない' \
  'sh -c "$(yarn bin)/eslint . && git diff --exit-code"' feat/existing
run 0 '先頭の置換の直後が / ならパスの組み立て' \
  'bash -c "$(git rev-parse --show-toplevel)/scripts/test-hooks.sh"' feat/existing
run 0 'eval "$(ssh-agent -s) && git fetch" は通す' \
  'eval "$(ssh-agent -s) && git fetch"' feat/existing

run 2 '複数行の bash -c "…" の中で、引用の中の引用符を対の数えに入れない' \
  "bash -c \"echo \\\"it's\\\"
git push origin production
x=\$(echo a # it's
)\"
echo ok" feat/existing
run 2 '複数行の eval "…" の中の危険なコマンドは確認ではなく止める' \
  'eval "echo a
git push origin production"' feat/existing

echo
echo '=== 既存の挙動（回帰） ==='
run 2 'ブランチ命名規則違反' 'git checkout -b wip'
run 2 '許可リストに無いプレフィックス' 'git checkout -b feature/user-profile'
run 2 'ブランチ名がケバブケースでない' 'git checkout -b feat/UserProfile'
run 0 'production へ切り替えてから分岐' \
  'git checkout production && git checkout -b feat/user-profile' feat/existing
run 0 'heredoc の本文は検査しない' \
  "cat <<'EOF' > memo.md
git commit -m 'これは例です'
EOF" feat/existing
run 2 'commit -m の heredoc は検査する' \
  "git commit -m \"\$(cat <<'EOF'
なにか
EOF
)\"" feat/existing
# 一律拒否になっていないこと。セグメントを行単位で読み直すと本文がどこにも
# 残らず、規約どおりのメッセージでも必ず弾かれていた
run 0 'commit -m の heredoc は規約どおりなら通す' \
  "git commit -m \"\$(cat <<'EOF'
feat: なにかを追加
EOF
)\"" feat/existing
run 0 'heredoc の 2 行目以降を別のコマンドと誤認しない' \
  "git commit -m \"\$(cat <<'EOF'
feat: なにかを追加

git -C /tmp status
EOF
)\"" feat/existing
# 本文の `git -C <別リポジトリ>` を実行ディレクトリの指定と取ると、
# コミットそのものが検査対象から外れる
run 2 'heredoc の本文の git -C で検査対象から外れない' \
  "git commit -m \"\$(cat <<'EOF'
wip

git -C /tmp status
EOF
)\"" feat/existing

# 迂回・push 先・ブランチ名の検出はコマンドのトークンだけを見る。メッセージの
# 値まで見ると、禁止事項を説明するコミットメッセージが書けなくなる
run 0 'メッセージ中の --no-verify を迂回と誤認しない' \
  "git commit -m 'docs: --no-verify を禁じた理由を書く'" feat/existing
run 0 '複数行のメッセージの本文でも誤認しない（--no-verify）' \
  'git commit -m "docs: フックの説明を書く

--no-verify は禁止と書いた"' feat/existing
run 0 '複数行のメッセージの本文でも誤認しない（push 先）' \
  'git commit -m "docs: 手順を書く

git push origin production は禁止"' feat/existing
run 0 '複数行のメッセージの本文でも誤認しない（ブランチ名）' \
  'git commit -m "docs: 手順を書く

git checkout -b wip は弾かれる"' feat/existing
run 0 '複数行のメッセージの本文でも誤認しない（HUSKY=0）' \
  'git commit -m "docs: 迂回の話を書く

HUSKY=0 は禁止"' feat/existing
# switch / checkout の -m は --merge。メッセージのフラグと同一視して次のトークンを
# 落とすと、-c <ブランチ名> が検出から消える
run 2 'switch -m -c（-m は --merge）でもブランチ名を見る' \
  'git switch -m -c wip'
run 2 'checkout --merge -b でもブランチ名を見る' \
  'git checkout --merge -b wip'

# メッセージの値を落とす処理が壊れると、後続のコマンドが丸ごと検査から消える。
# 落とし方を間違えやすい形を押さえる
run 2 'メッセージ中の \" で後続のコマンドを隠せない' \
  'git commit -m "fix: エラー \"undefined\"" && git push origin production' feat/existing
run 0 'メッセージ中の \" 単体は通す' \
  'git commit -m "fix: エラー \"undefined\""' feat/existing
run 2 '値の無い -m は次のセグメントの git を食べない' \
  "git commit -m 'feat: x' -m ; git push origin production" feat/existing
run 2 'refspec の commit をサブコマンドと誤認しない' \
  "git push origin commit -m ; git commit -m 'wip'"
# `--` より後ろはパススペック。フラグとして 1 文字ずつに展開すると
# -File.txt が -F（--file）や -n（検証スキップ）の指定に化ける
run 0 '-- より後ろのパススペックをフラグと読まない' \
  "git commit -m 'feat: x' -- '-File.txt'" feat/existing
run 0 '2 つ目の -m の値をフラグと読まない' \
  "git commit -m 'feat: x' -m '-n'" feat/existing

# クォート付きのフラグは、サブコマンドより前のグローバルオプションでも見落とす。
# 剥がさないと `git <サブコマンド>` の形に一致せず、検査そのものが飛ぶ
run 2 'クォート付きの -c core.hooksPath も迂回として止める' \
  'git "-c" core.hooksPath=/dev/null commit -m "feat: x"' feat/existing
run 2 'クォート付きのグローバルオプションでも commit の検査を飛ばさない' \
  'git "--no-pager" commit -m "wip"'

# シェルは \-m と -m を同じフラグとして渡す。クォートだけを剥がしていると
# バックスラッシュで書いた形が素通りする
run 2 'バックスラッシュ付きの -m でも規約を検証する' 'git commit \-m "wip"' feat/existing
run 0 'バックスラッシュ付きの -m でも規約どおりなら通す' \
  'git commit \-m "feat: x"' feat/existing
run 2 'バックスラッシュ付きの --no-verify も迂回として止める' \
  'git commit --no\-verify -m "feat: x"' feat/existing
run 2 'バックスラッシュ付きの -c core.hooksPath も止める' \
  'git \-c core.hooksPath=/dev/null commit -m "feat: x"' feat/existing

# heredoc は件名（最初の非空行）だけを見る。どの行でもよいことにすると、
# 件名が規約違反でも本文に type らしい行を置くだけで通ってしまう
run 2 'heredoc の件名が規約違反なら、本文に type があっても止める' \
  "git commit -m \"\$(cat <<'EOF'
wip

feat: あとから規約どおりの行を置く
EOF
)\"" feat/existing
run 0 'heredoc は件名さえ規約どおりなら本文は自由' \
  "git commit -m \"\$(cat <<'EOF'
feat: なにかを追加

本文に wip と書く
EOF
)\"" feat/existing

# 行末のバックスラッシュは行の継続。文字として残すと、次の行のメッセージが
# 値ではなく別のトークンとして読まれる
run 0 'バックスラッシュ継続の次の行にメッセージ' \
  'git commit -m \
  "feat: x"' feat/existing
run 2 'バックスラッシュ継続でも規約違反は止める' \
  'git commit -m \
  "wip"' feat/existing
run 0 'git を含まないコマンド' 'echo hello'
run 0 'コミットメッセージ中の ; では分割しない' \
  "git commit -m 'feat: a; b を追加'" feat/existing

# ---- post-edit-reminder.sh / stop-dod-check.sh ----
#
# この2つは config.sh からスタック依存の値を読む。設定が効くことと、
# config.sh が無くても既定値で動くこと（`.claude/docs/hooks.md`「スタック依存の値は
# config.sh に置く」）の両方を検証する。

EDIT_HOOK=$REPO/.claude/hooks/post-edit-reminder.sh
DOD_HOOK=$REPO/.claude/hooks/stop-dod-check.sh

# config.sh を読めない状態を再現するため、フック本体だけを別ディレクトリへ複製する
NOCONFIG=$SANDBOX/hooks-noconfig
mkdir -p "$NOCONFIG"
cp "$EDIT_HOOK" "$DOD_HOOK" "$NOCONFIG/"

# タスクの成否を制御できる偽のランナー。lint だけ失敗する。
# run サブコマンド経由で呼ばれることも検証する（npm はこれが無いと動かない）
mkdir -p "$SANDBOX/bin"
cat > "$SANDBOX/bin/fakerunner" <<'RUNNER'
#!/bin/sh
[ "$1" = run ] || { echo "run サブコマンドが渡されていない: $*"; exit 1; }
[ "$2" = lint ] && { echo "lint error"; exit 1; }
exit 0
RUNNER
chmod +x "$SANDBOX/bin/fakerunner"
# set -u のため、PATH が未定義でも落ちない形で追記する
PATH=$SANDBOX/bin:${PATH:-}

# run_edit <期待する終了コード> <説明> <file_path> [フック本体のパス]
run_edit() {
  want=$1
  desc=$2
  file=$3
  hook=${4:-$EDIT_HOOK}

  LAST_OUT=$(jq -n --arg f "$file" '{tool_input:{file_path:$f}}' | sh "$hook" 2>&1)
  status=$?

  if [ "$status" = "$want" ]; then
    pass=$((pass + 1))
    printf 'ok   [%s] %s\n' "$status" "$desc"
  else
    fail=$((fail + 1))
    printf 'FAIL [want %s got %s] %s\n     file: %s\n     out: %s\n' \
      "$want" "$status" "$desc" "$file" "$LAST_OUT"
  fi
}

# run_dod <期待する終了コード> <説明> <入力 JSON> [フック本体のパス]
# セッションのリポジトリで実行する（git status の結果を見るため）
run_dod() {
  want=$1
  desc=$2
  input=$3
  hook=${4:-$DOD_HOOK}

  LAST_OUT=$(cd "$SESSION" && printf '%s' "$input" | sh "$hook" 2>&1)
  status=$?

  if [ "$status" = "$want" ]; then
    pass=$((pass + 1))
    printf 'ok   [%s] %s\n' "$status" "$desc"
  else
    fail=$((fail + 1))
    printf 'FAIL [want %s got %s] %s\n     out: %s\n' \
      "$want" "$status" "$desc" "$LAST_OUT"
  fi
}

echo
echo '=== post-edit-reminder: 監視パスの判定 ==='
run_edit 2 '監視ファイル（リポジトリ相対パス）' 'firestore.rules'
run_edit 2 '監視ファイル（絶対パス）' "$REPO/firestore.rules"
run_edit 2 '監視ディレクトリの配下' 'packages/shared/src/index.ts'
run_edit 2 '監視ディレクトリの配下（絶対パス）' "$REPO/packages/shared/src/index.ts"
run_edit 0 '監視対象外のファイル' 'apps/web/src/app/page.tsx'
run_edit 0 'file_path が無い入力' ''
run_edit 0 '監視ファイル名を含むだけの別ファイル' 'docs/firestore.rules.md'

echo
echo '=== post-edit-reminder: 設定で監視パスを差し替えられる ==='
HOOK_WATCH_PATHS=$(printf 'db/schema.sql\tスキーマを変更した')
export HOOK_WATCH_PATHS
run_edit 2 '差し替えた監視パスにマッチする' 'db/schema.sql'
run_edit 0 '既定の監視パスは効かなくなる' 'firestore.rules'
unset HOOK_WATCH_PATHS

echo
echo '=== post-edit-reminder: config.sh が無くても既定値で動く ==='
run_edit 2 '既定の監視ファイル' 'firestore.rules' "$NOCONFIG/post-edit-reminder.sh"
run_edit 0 '既定でも対象外は素通り' 'apps/web/src/app/page.tsx' \
  "$NOCONFIG/post-edit-reminder.sh"

echo
echo '=== stop-dod-check: 実行条件 ==='
HOOK_RUNNER=fakerunner
export HOOK_RUNNER
run_dod 0 'フック起因の継続中は再度ブロックしない' '{"stop_hook_active":true}'
run_dod 0 'コードの未コミット変更が無ければ走らせない' '{}'

# コードファイルの未コミット変更を作る
echo 'export const x = 1' > "$SESSION/probe.ts"

run_dod 2 'コード変更があり DoD が失敗したらブロックする' '{}'
HOOK_DOD_TASKS='type-check'
export HOOK_DOD_TASKS
run_dod 0 '成功するタスクだけなら通す' '{}'
unset HOOK_DOD_TASKS
HOOK_CODE_EXTENSIONS='rules'
export HOOK_CODE_EXTENSIONS
run_dod 0 '対象拡張子から外れていれば走らせない' '{}'
unset HOOK_CODE_EXTENSIONS
run_dod 0 'session_id が無ければ、継続中はコード変更があっても走らせない' \
  '{"stop_hook_active":true}'

# 回帰(#363): Stop フックは 4 つとも同じ stop_hook_active を受け取る。DoD だけが
# 一律に早期 exit していたため、先に roadmap などがブロックした継続では DoD が
# 一度も走らず、失敗したまま終了できていた
DOD_MARKER="${TMPDIR:-/tmp}/claude-stop-dod-s-dod"
rm -f "$DOD_MARKER"
run_dod 2 '他のフックが先にブロックした継続でも DoD は走る' \
  '{"stop_hook_active":true,"session_id":"s-dod"}'
expect 'DoD 未達' 'DoD の失敗として伝える'
run_dod 0 '同じセッションで 2 回目はブロックしない（無限ループ防止）' \
  '{"stop_hook_active":true,"session_id":"s-dod"}'
run_dod 2 '継続ではない次の Stop では改めて検査する' '{"session_id":"s-dod"}'
run_dod 0 '自分がブロックした直後の継続は通す' \
  '{"stop_hook_active":true,"session_id":"s-dod"}'
HOOK_DOD_TASKS='type-check'
export HOOK_DOD_TASKS
run_dod 0 'DoD が通れば終了できる' '{"session_id":"s-dod"}'
unset HOOK_DOD_TASKS
run_dod 2 '通ったあとは印が消え、次の継続でまた検査する' \
  '{"stop_hook_active":true,"session_id":"s-dod"}'
rm -f "$DOD_MARKER"
HOOK_DOD_TASKS='type-check'
export HOOK_DOD_TASKS
run_dod 0 '継続中でも DoD が通っていればブロックしない' \
  '{"stop_hook_active":true,"session_id":"s-dod"}'
unset HOOK_DOD_TASKS
rm -f "$DOD_MARKER"

# 回帰(#241): git status --porcelain は未追跡ディレクトリを 1 行にまとめるため、
# 新しいディレクトリを丸ごと追加した作業で DoD が走らなかった
rm -f "$SESSION/probe.ts"
mkdir -p "$SESSION/newdir"
echo 'export const y = 1' > "$SESSION/newdir/a.ts"
HOOK_DOD_TASKS='lint'
export HOOK_DOD_TASKS
run_dod 2 '新規ディレクトリ配下のコードでも DoD が走る' '{}'
unset HOOK_DOD_TASKS
rm -rf "$SESSION/newdir"

# 回帰(#271): git status --porcelain は空白を含むパスを `?? "my file.ts"` と
# クォートするため、末尾が `"` になって拡張子の判定に当たらなかった
echo 'export const z = 1' > "$SESSION/my file.ts"
HOOK_DOD_TASKS='lint'
export HOOK_DOD_TASKS
run_dod 2 '空白入りのファイル名でも DoD が走る' '{}'
unset HOOK_DOD_TASKS
rm -f "$SESSION/my file.ts"

echo 'export const x = 1' > "$SESSION/probe.ts"

echo
echo '=== stop-dod-check: config.sh が無くても既定値で動く ==='
# 既定のランナーは yarn、タスクは type-check / lint / test、対象は ts などの拡張子。
# 呼ばれ方を記録する偽の yarn を PATH の先頭に置き、既定値の経路が実際に走ることを見る
# （#317。以前は stop_hook_active=true を渡していて、config.sh も既定値も読む前に
# exit していたため、「既定値で動く」は検証されていなかった）
unset HOOK_RUNNER
YARN_LOG=$SANDBOX/yarn-calls.log
export YARN_LOG
mkdir -p "$SANDBOX/yarn-bin"
cat > "$SANDBOX/yarn-bin/yarn" <<'YARN'
#!/bin/sh
echo "$*" >> "$YARN_LOG"
[ "$2" = lint ] && { echo "lint error"; exit 1; }
exit 0
YARN
chmod +x "$SANDBOX/yarn-bin/yarn"
SAVED_PATH=$PATH
PATH=$SANDBOX/yarn-bin:$PATH

: > "$YARN_LOG"
run_dod 2 '既定のランナー（yarn）で DoD が走り、失敗すればブロックする' '{}' \
  "$NOCONFIG/stop-dod-check.sh"
expect 'yarn run lint' '既定のランナー名で失敗を伝える'
LAST_OUT=$(cat "$YARN_LOG")
expect 'run type-check' '既定のタスク（type-check）を実行する'
expect 'run lint' '既定のタスク（lint）を実行する'
expect 'run test' '既定のタスク（test）を実行する'

# 既定の拡張子に当たらない変更では走らせない
rm -f "$SESSION/probe.ts"
echo 'memo' > "$SESSION/notes.md"
: > "$YARN_LOG"
run_dod 0 '既定の拡張子に当たらない変更では走らせない' '{}' \
  "$NOCONFIG/stop-dod-check.sh"
LAST_OUT=$(cat "$YARN_LOG")
refute 'run' '対象外の変更ではランナーを呼ばない'
rm -f "$SESSION/notes.md"

PATH=$SAVED_PATH
unset YARN_LOG

# ---- session-start-questions.sh / stop-questions-reminder.sh ----
#
# 確認事項キュー（.claude/rules/workflow.md「自律性の境界」）を読む2つのフック。
# SessionStart 側は文脈への出力が成果物なので、終了コードではなく出力を検証する。

Q_START_HOOK=$REPO/.claude/hooks/session-start-questions.sh
Q_STOP_HOOK=$REPO/.claude/hooks/stop-questions-reminder.sh
cp "$Q_START_HOOK" "$Q_STOP_HOOK" "$NOCONFIG/"

QUESTIONS=$SESSION/.claude/docs/questions.md
mkdir -p "$SESSION/.claude/docs"

# write_questions <未回答セクションの中身>
write_questions() {
  {
    printf '# 確認事項キュー\n\n## 未回答\n\n'
    printf '%s\n' "$1"
    printf '\n## 回答済み\n\n### Q-000 回答済みの問い\n\n- 回答: 済\n'
  } > "$QUESTIONS"
}

# run_qstart <期待する出力の部分文字列|EMPTY> <説明> [フック本体のパス]
run_qstart() {
  want=$1
  desc=$2
  hook=${3:-$Q_START_HOOK}

  LAST_OUT=$(cd "$SESSION" && sh "$hook" 2>&1)

  ok=0
  if [ "$want" = EMPTY ]; then
    [ -z "$LAST_OUT" ] && ok=1
  else
    case "$LAST_OUT" in *"$want"*) ok=1 ;; esac
  fi

  if [ "$ok" = 1 ]; then
    pass=$((pass + 1))
    printf 'ok   [-] %s\n' "$desc"
  else
    fail=$((fail + 1))
    printf 'FAIL %s\n     want: %s\n     out: %s\n' "$desc" "$want" "$LAST_OUT"
  fi
}

# run_qstop <期待する終了コード> <説明> <入力 JSON> [フック本体のパス]
run_qstop() {
  want=$1
  desc=$2
  input=$3
  hook=${4:-$Q_STOP_HOOK}

  LAST_OUT=$(cd "$SESSION" && printf '%s' "$input" | sh "$hook" 2>&1)
  status=$?

  if [ "$status" = "$want" ]; then
    pass=$((pass + 1))
    printf 'ok   [%s] %s\n' "$status" "$desc"
  else
    fail=$((fail + 1))
    printf 'FAIL [want %s got %s] %s\n     out: %s\n' "$want" "$status" "$desc" "$LAST_OUT"
  fi
}

echo
echo '=== session-start-questions: 未回答の抽出 ==='
run_qstart EMPTY '確認事項ファイルが無ければ何も出さない'
write_questions '（なし）'
run_qstart EMPTY '未回答が無ければ何も出さない'
write_questions '### Q-001 予約のキャンセル期限

- ブロック: 予約キャンセル API

### Q-002 通知の文言'
run_qstart '未回答の確認事項（2 件）' '未回答の件数を出す'
run_qstart 'Q-001 予約のキャンセル期限' '未回答の見出しを出す'
refute 'Q-000' '「回答済み」の見出しは拾わない'

# 回帰(#232): questions.md は記入例を HTML コメントで持っている。コメントを
# 読み飛ばさないと、キューが空の初期状態でも毎回「未回答 1 件」を出していた
echo
echo '=== session-start-questions: HTML コメントの中は拾わない ==='
{
  printf '# 確認事項キュー\n\n## 未回答\n\n'
  printf '<!--\n以下のテンプレートで追記する。\n\n### Q-001 一行で書いた問い\n\n- 発生: いつ / どの作業中か\n-->\n\n'
  printf '（なし）\n\n## 回答済み\n\n<!--\n### Q-000 問い\n-->\n\n（なし）\n'
} > "$QUESTIONS"
run_qstart EMPTY '記入例だけの初期状態では何も出さない'

{
  printf '# 確認事項キュー\n\n## 未回答\n\n'
  printf '<!--\n### Q-001 一行で書いた問い\n-->\n\n'
  printf '### Q-010 実際に積んだ問い\n\n- ブロック: 予約キャンセル API\n'
} > "$QUESTIONS"
run_qstart '未回答の確認事項（1 件）' 'コメントの外の見出しだけを数える'
run_qstart 'Q-010 実際に積んだ問い' '実際に積んだ見出しは出す'
refute 'Q-001' '記入例の見出しは出さない'

# 1 行で閉じるコメントでコメント判定が開きっぱなしにならないこと
{
  printf '# 確認事項キュー\n\n## 未回答\n\n'
  printf '<!-- 1 行で閉じる注記 -->\n\n'
  printf '### Q-011 注記の後の問い\n'
} > "$QUESTIONS"
run_qstart 'Q-011 注記の後の問い' '1 行で閉じるコメントの後の見出しは拾う'

echo
echo '=== session-start-questions: 設定で場所を差し替えられる ==='
write_questions '### Q-001 予約のキャンセル期限

- ブロック: 予約キャンセル API

### Q-002 通知の文言'
printf '# q\n\n## 未回答\n\n### Q-900 差し替え先の問い\n' > "$SESSION/other-questions.md"
HOOK_QUESTIONS_FILE=other-questions.md
export HOOK_QUESTIONS_FILE
run_qstart 'Q-900 差し替え先の問い' '差し替えたファイルを読む'
refute 'Q-001' '既定のファイルは読まなくなる'
unset HOOK_QUESTIONS_FILE

echo
echo '=== session-start-questions: config.sh が無くても既定値で動く ==='
run_qstart 'Q-001 予約のキャンセル期限' '既定のパスを読む' \
  "$NOCONFIG/session-start-questions.sh"


# 任せた作業の確認事項は `agent-question` ラベルの Issue に積む（.claude/rules/agents.md）。
# Issue は gh に聞くので、偽の gh を PATH の先頭へ置いて応答を制御する。
# 探す先は remote の URL で決まるため、専用のリポジトリを作って URL を GitHub の形にする
Q_ISSUE_REPO=$SANDBOX/qissue-repo
Q_ISSUE_BIN=$SANDBOX/qissue-bin
Q_ISSUE_LOG=$SANDBOX/qissue.log
init_repo "$Q_ISSUE_REPO" production
git -C "$Q_ISSUE_REPO" remote add origin https://github.com/geckou/derived-app.git
mkdir -p "$Q_ISSUE_BIN" "$Q_ISSUE_REPO/.claude/docs"

cat > "$Q_ISSUE_BIN/gh" <<'FAKEGH'
#!/bin/sh
# gh api [--hostname <ホスト>] repos/<owner>/<repo>/issues?... --jq <filter> の代役。
# 呼ばれた引数を FAKE_Q_LOG に残し、--jq はフックの代わりにここで適用する
printf '%s\n' "$*" >> "$FAKE_Q_LOG"
# フックは GH_HOST / GH_REPO を外して呼ぶ。残っていれば gh が別のホスト・リポジトリを見に行くので失敗で返す
if [ -n "${GH_HOST+x}" ] || [ -n "${GH_REPO+x}" ]; then
  echo "fake gh: GH_HOST / GH_REPO が残っています（GH_HOST=${GH_HOST-} GH_REPO=${GH_REPO-}）" >&2
  exit 1
fi
[ -n "$FAKE_Q_FAIL" ] && { echo 'HTTP 401: Bad credentials (https://api.github.com/)' >&2; exit 1; }
# 本物の gh api は HTTP エラーのとき、エラーの JSON を標準出力にも出して失敗する
[ -n "$FAKE_Q_FAIL_STDOUT" ] && { echo '{"message":"Not Found","status":"404"}'; echo 'gh: Not Found (HTTP 404)' >&2; exit 1; }
# ネットワークが詰まった代役。exec で置き換え、timeout の signal が sleep に直接届くようにする
[ -n "$FAKE_Q_SLEEP" ] && exec sleep "$FAKE_Q_SLEEP"
[ "$1" = api ] || exit 1
shift
[ "$1" = --hostname ] && shift 2
# 探す先・ラベル・状態を取り違えたら、空ではなく失敗で返して気付けるようにする
case $1 in
  ("repos/${FAKE_Q_REPO:-geckou/derived-app}/issues?"*) ;;
  (*) echo "fake gh: 探す先が違います: $1" >&2; exit 1 ;;
esac
case $1 in (*labels=agent-question*) ;; (*) exit 1 ;; esac
case $1 in (*state=open*) ;; (*) exit 1 ;; esac
shift
filter=.
while [ $# -gt 0 ]; do
  [ "$1" = --jq ] && filter=$2
  shift
done
printf '%s\n' "${FAKE_Q_ISSUES:-[]}" | jq -r "$filter"
FAKEGH
chmod +x "$Q_ISSUE_BIN/gh"

# issue_json <番号> <タイトル> [pr]（pr を付けると PR として返す）
issue_json() {
  if [ "${3:-}" = pr ]; then
    jq -n --argjson n "$1" --arg t "$2" '{number: $n, title: $t, pull_request: {url: "x"}}'
  else
    jq -n --argjson n "$1" --arg t "$2" '{number: $n, title: $t}'
  fi
}

# run_qissue <説明> [フック本体のパス] [PATH]
# 標準出力を LAST_OUT、標準エラーを Q_ERR に入れる。フックは常に exit 0 で終わること。
# 既定では GH_HOST / GH_REPO を外して走らせる。Q_GH_HOST / Q_GH_REPO を設定すると、その値で渡す
run_qissue() {
  desc=$1
  hook=${2:-$Q_START_HOOK}
  qpath=${3:-$Q_ISSUE_BIN:$PATH}
  set --
  [ -n "${Q_GH_HOST:-}" ] && set -- "$@" "GH_HOST=$Q_GH_HOST"
  [ -n "${Q_GH_REPO:-}" ] && set -- "$@" "GH_REPO=$Q_GH_REPO"
  : > "$Q_ISSUE_LOG"
  # env の引数は代入の文脈ではないので、空白を含む JSON は引用して渡す
  LAST_OUT=$(cd "$Q_ISSUE_REPO" && env -u GH_REPO -u GH_HOST "$@" PATH="$qpath" \
    FAKE_Q_LOG="$Q_ISSUE_LOG" FAKE_Q_ISSUES="$FAKE_Q_ISSUES" FAKE_Q_FAIL="$FAKE_Q_FAIL" \
    FAKE_Q_REPO="$FAKE_Q_REPO" FAKE_Q_SLEEP="$FAKE_Q_SLEEP" FAKE_Q_FAIL_STDOUT="$FAKE_Q_FAIL_STDOUT" \
    sh "$hook" 2>"$SANDBOX/qissue.err")
  status=$?
  Q_ERR=$(cat "$SANDBOX/qissue.err")
  if [ "$status" = 0 ] && [ -z "$Q_ERR" ]; then
    pass=$((pass + 1))
    printf 'ok   [0] %s\n' "$desc"
  else
    fail=$((fail + 1))
    printf 'FAIL [want 0 got %s] %s\n     err: %s\n' "$status" "$desc" "$Q_ERR"
  fi
}

FAKE_Q_ISSUES=''
FAKE_Q_FAIL=''
FAKE_Q_REPO=''
Q_GH_HOST=''
Q_GH_REPO=''
FAKE_Q_SLEEP=''
FAKE_Q_FAIL_STDOUT=''
Q_ISSUE_QUESTIONS=$Q_ISSUE_REPO/.claude/docs/questions.md
printf '# q\n\n## 未回答\n\n### Q-001 予約のキャンセル期限\n' > "$Q_ISSUE_QUESTIONS"

echo
echo '=== session-start-questions: agent-question ラベルの Issue ==='
FAKE_Q_ISSUES=$(jq -n --argjson a "$(issue_json 12 '通知の文言をどうするか')" \
  --argjson b "$(issue_json 13 'PR は出さない' pr)" '[$a, $b]')
run_qissue 'Issue があっても exit 0 で、標準エラーに何も出さない'
expect '任せた作業の確認事項' 'Issue の見出しを出す'
expect '1 件' 'Issue の件数を出す'
expect '- #12 通知の文言をどうするか' 'Issue の番号とタイトルを出す'
refute '#13' 'agent-question ラベルの PR は出さない'
expect 'Q-001 予約のキャンセル期限' 'questions.md の未回答もあわせて出す'
LAST_OUT=$(cat "$Q_ISSUE_LOG")
expect 'repos/geckou/derived-app/issues?' 'remote の URL のリポジトリを探す'
refute '--hostname' 'github.com なら --hostname を渡さない'

rm -f "$Q_ISSUE_QUESTIONS"
run_qissue 'questions.md が無くても Issue だけは出す'
expect '- #12 通知の文言をどうするか' 'Issue だけでも出す'
refute '未回答の確認事項（' 'questions.md の見出しは出さない'

FAKE_Q_ISSUES='[]'
run_qissue 'Issue も questions.md も無ければ何も出さない'
if [ -z "$LAST_OUT" ]; then
  pass=$((pass + 1)); echo 'ok   [-] 出力は空'
else
  fail=$((fail + 1)); printf 'FAIL 出力は空\n     out: %s\n' "$LAST_OUT"
fi
printf '# q\n\n## 未回答\n\n### Q-001 予約のキャンセル期限\n' > "$Q_ISSUE_QUESTIONS"

# 文脈を食わないよう、出す件数には上限がある
FAKE_Q_ISSUES=$(i=1; while [ "$i" -le 12 ]; do issue_json "$((100 + i))" "問い $i"; i=$((i + 1)); done | jq -s .)
run_qissue 'Issue が多くても exit 0'
expect '- #110 問い 10' '上限までは出す'
refute '#111' '上限を超えた分は出さない'
expect 'ほかにもある' '上限を超えたことを伝える'

echo
echo '=== session-start-questions: Issue を読めないときは黙って飛ばす ==='
FAKE_Q_ISSUES=$(jq -n --argjson a "$(issue_json 12 '通知の文言をどうするか')" '[$a]')
FAKE_Q_FAIL=1
run_qissue 'gh が失敗（未認証など）しても exit 0 で、エラーを出さない'
refute 'HTTP 401' 'gh のエラーを文脈に混ぜない'
expect 'Q-001 予約のキャンセル期限' 'gh が失敗しても questions.md の未回答は出す'
refute '任せた作業の確認事項' 'Issue の見出しは出さない'
FAKE_Q_FAIL=''
FAKE_Q_FAIL_STDOUT=1
run_qissue 'gh がエラーの JSON を標準出力に出して失敗しても exit 0'
refute 'Not Found' 'エラーの JSON を Issue として出さない'
refute '任せた作業の確認事項' 'エラーのときは Issue の見出しを出さない'
expect 'Q-001 予約のキャンセル期限' 'エラーのときも questions.md の未回答は出す'
FAKE_Q_FAIL_STDOUT=''

Q_NOGH_BIN=$SANDBOX/qissue-nogh-bin
mkdir -p "$Q_NOGH_BIN"
old_ifs=$IFS
IFS=:
for dir in $PATH; do
  [ -d "$dir" ] || continue
  case $dir in ("$SANDBOX"/*) continue ;; esac
  for tool in "$dir"/*; do
    name=${tool##*/}
    [ "$name" = gh ] && continue
    [ -e "$Q_NOGH_BIN/$name" ] || ln -s "$tool" "$Q_NOGH_BIN/$name" 2>/dev/null
  done
done
IFS=$old_ifs
run_qissue 'gh が無くても exit 0 で、エラーを出さない' "$Q_START_HOOK" "$Q_NOGH_BIN"
expect 'Q-001 予約のキャンセル期限' 'gh が無くても questions.md の未回答は出す'
refute '任せた作業の確認事項' 'gh が無ければ Issue の見出しは出さない'

git -C "$Q_ISSUE_REPO" remote set-url origin https://gitlab.com/geckou/derived-app.git
run_qissue 'GitHub 以外のホストの remote でも exit 0'
LAST_OUT=$(cat "$Q_ISSUE_LOG")
refute 'api' 'GitHub 以外のホストでは gh を呼ばない'

git -C "$Q_ISSUE_REPO" remote set-url origin https://ghe.example.com/geckou/derived-app.git
HOOK_PR_GITHUB_HOST=ghe.example.com
export HOOK_PR_GITHUB_HOST
run_qissue '設定した GitHub Enterprise ホストでも exit 0'
expect '- #12 通知の文言をどうするか' '設定した GitHub Enterprise ホストなら Issue を出す'
LAST_OUT=$(cat "$Q_ISSUE_LOG")
expect '--hostname ghe.example.com' 'GitHub Enterprise のホストを gh に渡す'
unset HOOK_PR_GITHUB_HOST

git -C "$Q_ISSUE_REPO" remote set-url origin git@github.com:geckou/derived-app.git
run_qissue 'config.sh が無くても Issue を読む' "$NOCONFIG/session-start-questions.sh"
expect '- #12 通知の文言をどうするか' 'config.sh が無くても既定値（origin）で Issue を出す'

# git は末尾の / やポート付きの ssh の URL でも動くので、フックも同じリポジトリとして読む
git -C "$Q_ISSUE_REPO" remote set-url origin https://github.com/geckou/derived-app/
run_qissue 'remote の URL の末尾に / があっても exit 0'
expect '- #12 通知の文言をどうするか' '末尾の / を落として Issue を出す'
LAST_OUT=$(cat "$Q_ISSUE_LOG")
expect 'repos/geckou/derived-app/issues?' '末尾の / を落としたリポジトリを探す'

git -C "$Q_ISSUE_REPO" remote set-url origin ssh://git@github.com:22/geckou/derived-app.git
run_qissue 'ポート付きの ssh の remote でも exit 0'
expect '- #12 通知の文言をどうするか' 'ポートを落として github.com として Issue を出す'
LAST_OUT=$(cat "$Q_ISSUE_LOG")
expect 'repos/geckou/derived-app/issues?' 'ポート付きの ssh の URL からリポジトリを読む'
refute '--hostname' 'ポート付きでも github.com なら --hostname を渡さない'

# ネットワークが詰まっても、timeout があればセッションの開始を長く待たせない
# （無い環境はフック自身の見張りで切る。下の試験）
git -C "$Q_ISSUE_REPO" remote set-url origin https://github.com/geckou/derived-app.git
if command -v timeout >/dev/null 2>&1; then
  FAKE_Q_SLEEP=60
  q_started=$(date +%s)
  run_qissue 'gh が応答しなくても exit 0 で、エラーを出さない'
  q_elapsed=$(($(date +%s) - q_started))
  FAKE_Q_SLEEP=''
  expect 'Q-001 予約のキャンセル期限' 'gh が詰まっても questions.md の未回答は出す'
  refute '任せた作業の確認事項' 'gh が詰まったら Issue の見出しは出さない'
  if [ "$q_elapsed" -lt 30 ]; then
    pass=$((pass + 1)); printf 'ok   [-] timeout で切り上げる（%s 秒）\n' "$q_elapsed"
  else
    fail=$((fail + 1)); printf 'FAIL timeout で切り上げる（%s 秒かかった）\n' "$q_elapsed"
  fi
else
  echo 'skip timeout コマンドが無いので、gh が詰まったときの試験は飛ばす'
fi

# timeout コマンドが無い環境（macOS の既定）でも、フック自身の見張りで 10 秒で切り上げる
Q_NOTIMEOUT_BIN=$SANDBOX/qissue-notimeout-bin
mkdir -p "$Q_NOTIMEOUT_BIN"
ln -s "$Q_ISSUE_BIN/gh" "$Q_NOTIMEOUT_BIN/gh"
old_ifs=$IFS
IFS=:
for dir in $PATH; do
  [ -d "$dir" ] || continue
  case $dir in ("$SANDBOX"/*) continue ;; esac
  for tool in "$dir"/*; do
    name=${tool##*/}
    case $name in (timeout | gtimeout | gh) continue ;; esac
    [ -e "$Q_NOTIMEOUT_BIN/$name" ] || ln -s "$tool" "$Q_NOTIMEOUT_BIN/$name" 2>/dev/null
  done
done
IFS=$old_ifs
# rm が「次の rm を PATH から探す」代役（Claude Code が PATH の先頭に置く rm の確認など）だと、上のファームに
# それだけが入り、フックの rm が一時ファイルを消せない。システムの rm を別のディレクトリで後ろに足す
# （command -v はハッシュ済みの代役を返すことがあるので、場所を直接見る）
Q_RM_BIN=$SANDBOX/qissue-rm-bin
mkdir -p "$Q_RM_BIN"
for q_rm in /bin/rm /usr/bin/rm; do
  [ -x "$q_rm" ] && { ln -s "$q_rm" "$Q_RM_BIN/rm"; break; }
done
Q_NOTIMEOUT_PATH=$Q_NOTIMEOUT_BIN:$Q_RM_BIN
FAKE_Q_SLEEP=60
q_started=$(date +%s)
run_qissue 'timeout が無くて gh が応答しなくても exit 0 で、エラーを出さない' "$Q_START_HOOK" "$Q_NOTIMEOUT_PATH"
q_elapsed=$(($(date +%s) - q_started))
FAKE_Q_SLEEP=''
expect 'Q-001 予約のキャンセル期限' 'timeout が無くても questions.md の未回答は出す'
refute '任せた作業の確認事項' 'timeout が無くて gh が詰まったら Issue の見出しは出さない'
if [ "$q_elapsed" -lt 15 ]; then
  pass=$((pass + 1)); printf 'ok   [-] timeout が無くても見張りで切り上げる（%s 秒）\n' "$q_elapsed"
else
  fail=$((fail + 1)); printf 'FAIL timeout が無くても見張りで切り上げる（%s 秒かかった）\n' "$q_elapsed"
fi
# 見張りの sleep がフックの標準出力を握っていると、gh がすぐ応答しても 10 秒待たされる。かかった時間も見る
q_started=$(date +%s)
run_qissue 'timeout が無くても、gh が応答すれば Issue を出す' "$Q_START_HOOK" "$Q_NOTIMEOUT_PATH"
q_elapsed=$(($(date +%s) - q_started))
expect '- #12 通知の文言をどうするか' 'timeout が無くても Issue を出す'
if [ "$q_elapsed" -lt 3 ]; then
  pass=$((pass + 1)); printf 'ok   [-] gh が応答すれば見張りを待たずに終わる（%s 秒）\n' "$q_elapsed"
else
  fail=$((fail + 1)); printf 'FAIL gh が応答すれば見張りを待たずに終わる（%s 秒かかった）\n' "$q_elapsed"
fi

# GH_HOST / GH_REPO が環境にあっても、gh には渡さない（偽の gh は残っていれば失敗する）
Q_GH_HOST=bad.example
Q_GH_REPO=other/repo
run_qissue 'GH_HOST / GH_REPO が設定されていても exit 0'
expect '- #12 通知の文言をどうするか' 'GH_HOST / GH_REPO を外して gh を呼び、Issue を出す'
run_qissue 'timeout が無く、GH_HOST / GH_REPO が設定されていても exit 0' "$Q_START_HOOK" "$Q_NOTIMEOUT_PATH"
expect '- #12 通知の文言をどうするか' 'timeout が無くても GH_HOST / GH_REPO を外して Issue を出す'
Q_GH_HOST=''
Q_GH_REPO=''

# 途中で止められても、Issue のタイトルを書いた一時ファイルを残さない。
# フックをプロセスグループごと止めるために setsid で走らせる（無い環境では飛ばす）
if command -v setsid >/dev/null 2>&1; then
  Q_TMPDIR=$SANDBOX/qissue-tmp
  for q_kill_path in "$Q_ISSUE_BIN:$PATH" "$Q_NOTIMEOUT_PATH"; do
    case $q_kill_path in ("$Q_NOTIMEOUT_PATH") q_kill_desc='timeout が無い環境' ;; (*) q_kill_desc='timeout がある環境' ;; esac
    rm -rf "$Q_TMPDIR"
    mkdir -p "$Q_TMPDIR"
    # exec で繋ぎ、$! がフック（= プロセスグループの先頭）の pid になるようにする
    (cd "$Q_ISSUE_REPO" && exec env -u GH_REPO -u GH_HOST PATH="$q_kill_path" TMPDIR="$Q_TMPDIR" \
      FAKE_Q_LOG="$Q_ISSUE_LOG" FAKE_Q_SLEEP=60 setsid sh "$Q_START_HOOK" >/dev/null 2>&1) &
    q_pid=$!
    q_wait=0
    while [ -z "$(ls -A "$Q_TMPDIR")" ] && [ "$q_wait" -lt 50 ]; do
      sleep 0.1
      q_wait=$((q_wait + 1))
    done
    q_made=$(ls -A "$Q_TMPDIR")
    kill -TERM -- "-$q_pid" 2>/dev/null
    wait "$q_pid" 2>/dev/null
    q_wait=0
    while [ -n "$(ls -A "$Q_TMPDIR")" ] && [ "$q_wait" -lt 30 ]; do
      sleep 0.1
      q_wait=$((q_wait + 1))
    done
    q_left=$(ls -A "$Q_TMPDIR")
    if [ -n "$q_made" ] && [ -z "$q_left" ]; then
      pass=$((pass + 1)); printf 'ok   [-] 途中で止められても一時ファイルを残さない（%s）\n' "$q_kill_desc"
    else
      fail=$((fail + 1))
      printf 'FAIL 途中で止められても一時ファイルを残さない（%s）\n     作られた: %s / 残った: %s\n' \
        "$q_kill_desc" "${q_made:-なし}" "${q_left:-なし}"
    fi
  done
  rm -rf "$Q_TMPDIR"
else
  echo 'skip setsid コマンドが無いので、途中で止めたときの一時ファイルの試験は飛ばす'
fi

echo
echo '=== stop-questions-reminder: 提示忘れの検出 ==='
run_qstop 2 '未追跡の確認事項ファイルがあればブロックする' '{}'
run_qstop 0 'フック起因の継続中は再度ブロックしない（session_id 無し）' \
  '{"stop_hook_active":true}'
run_qstop 2 'DoD が先にブロックした継続でも判定は走る' \
  '{"stop_hook_active":true,"session_id":"s-questions"}'
run_qstop 0 '同じセッションで 2 回目はブロックしない（無限ループ防止）' \
  '{"stop_hook_active":true,"session_id":"s-questions"}'
rm -f "${TMPDIR:-/tmp}/claude-stop-questions-s-questions"

git -C "$SESSION" add .claude/docs/questions.md
git -C "$SESSION" -c user.email=test@example.com -c user.name=test \
  commit -q -m 'docs: 確認事項'
run_qstop 0 'コミット済みで変更が無ければ何も言わない' '{}'

write_questions '### Q-001 予約のキャンセル期限

- ブロック: 予約キャンセル API

### Q-002 通知の文言

### Q-003 追加の問い'
run_qstop 2 'この作業で確認事項が増えていればブロックする' '{}'
git -C "$SESSION" checkout -q -- .claude/docs/questions.md

# 判定は「未回答が増えたか」であって「ファイルが dirty か」ではない。
# /questions が回答済みへ移した直後にブロックしてしまうのを防ぐ
echo
echo '=== stop-questions-reminder: 回答側の更新ではブロックしない ==='
write_questions '### Q-001 予約のキャンセル期限

- ブロック: 予約キャンセル API'
run_qstop 0 '未回答が減った（回答済みへ移した）ときはブロックしない' '{}'
write_questions '（なし）'
run_qstop 0 '未回答が空になったときはブロックしない' '{}'
write_questions '### Q-001 予約のキャンセル期限

- ブロック: 予約キャンセル API（追記）

### Q-002 通知の文言'
run_qstop 0 '見出しが同じなら本文を直してもブロックしない' '{}'

# 回帰(#232): 抽出は session-start-questions.sh と同じもの。コメントを読み飛ばさないと、
# 記入例を書き足しただけで「確認事項が増えた」と誤判定してブロックする
echo
echo '=== stop-questions-reminder: HTML コメントの中は数えない ==='
{
  printf '# 確認事項キュー\n\n## 未回答\n\n'
  printf '<!--\n### Q-999 記入例の問い\n-->\n\n'
  printf '### Q-001 予約のキャンセル期限\n\n- ブロック: 予約キャンセル API\n\n'
  printf '### Q-002 通知の文言\n\n## 回答済み\n\n### Q-000 回答済みの問い\n\n- 回答: 済\n'
} > "$QUESTIONS"
run_qstop 0 '記入例を書き足しただけではブロックしない' '{}'

git -C "$SESSION" checkout -q -- .claude/docs/questions.md

# 回帰(#244): 絶対パスを渡されると git show "HEAD:/abs/..." が必ず失敗し、
# 比較対象が空になって、未回答が 1 件でもあれば毎回ブロックしていた
echo
echo '=== stop-questions-reminder: 絶対パスの設定でも比較できる ==='
HOOK_QUESTIONS_FILE="$SESSION/.claude/docs/questions.md"
export HOOK_QUESTIONS_FILE
run_qstop 0 'HEAD と同じ内容なら絶対パスでもブロックしない' '{}'
unset HOOK_QUESTIONS_FILE

rm -f "$SESSION/other-questions.md"

# ---- post-git-branch-reminder.sh ----
#
# pre-git-guard.sh と正規表現を共有しているので、片方だけ直すと挙動がずれる。
# 検出する形を変えたら両方にケースを足す（フック本体のコメントにも書いてある）。
# このフックは「進行中の release/* があるときだけ」リマインドするため、
# サンドボックスのリポジトリに origin/release/* の参照を作ってから呼ぶ。

BRANCH_HOOK=$REPO/.claude/hooks/post-git-branch-reminder.sh

git -C "$SESSION" update-ref refs/remotes/origin/release/1.0.0 \
  "$(git -C "$SESSION" rev-parse production)"

# run_branch <期待する終了コード> <説明> <コマンド>
run_branch() {
  want=$1
  desc=$2
  command=$3

  LAST_OUT=$(cd "$SESSION" && jq -n --arg c "$command" '{tool_input:{command:$c}}' |
    sh "$BRANCH_HOOK" 2>&1)
  status=$?

  if [ "$status" = "$want" ]; then
    pass=$((pass + 1))
    printf 'ok   [%s] %s\n' "$status" "$desc"
  else
    fail=$((fail + 1))
    printf 'FAIL [want %s got %s] %s\n     cmd: %s\n     out: %s\n' \
      "$want" "$status" "$desc" "$command" "$LAST_OUT"
  fi
}

echo
echo '=== post-git-branch-reminder: ブランチ作成の検出 ==='
run_branch 2 'checkout -b' 'git checkout -b feat/new-thing'
run_branch 2 'switch --create（長い形）' 'git switch --create feat/new-thing'
run_branch 2 'checkout --orphan' 'git checkout --orphan feat/new-thing'
run_branch 2 'worktree add <パス> -b（パスが先）' \
  'git worktree add ../wt -b feat/new-thing'
run_branch 2 'worktree add -b <名前> <パス>' \
  'git worktree add -b feat/new-thing ../wt'
# pre-git-guard 側と検出する形を揃える（束・値の連結）
run_branch 2 'checkout -qb（束ねた短縮フラグ）' 'git checkout -qb feat/new-thing'
run_branch 2 'checkout -bfoo（値の連結）' 'git checkout -bfeat/new-thing'
run_branch 2 'switch -cfoo（値の連結）' 'git switch -cfeat/new-thing'
run_branch 2 'git branch <名前>' 'git branch feat/new-thing'
run_branch 2 'worktree add <パス>（-b 無し）は basename がブランチ名になる' \
  'git worktree add ../foo-bar'
run_branch 0 'worktree add <パス> <既存ブランチ> は作成ではない' \
  'git worktree add ../wt feat/existing'
run_branch 0 'ブランチ作成ではない（切り替えだけ）' 'git checkout production'
run_branch 0 'git branch -D はブランチ作成ではない' 'git branch -D feat/existing'
run_branch 0 '同じコマンドで merge 済みなら何も言わない' \
  'git checkout -b feat/new-thing && git merge origin/release/1.0.0'

git -C "$SESSION" update-ref refs/remotes/origin/release/site/0.1.0 \
  "$(git -C "$SESSION" rev-parse production)"
run_branch 2 'アプリ単独のリリースと並んでいても全体のリリースは勧める' \
  'git checkout -b feat/new-thing'
expect 'release/1.0.0' '全体のリリースを挙げる'
refute 'release/site/0.1.0' 'アプリ単独のリリースは取り込みを勧めない'

git -C "$SESSION" update-ref -d refs/remotes/origin/release/1.0.0
run_branch 0 'アプリ単独のリリースしか無ければ何も言わない' \
  'git checkout -b feat/new-thing'
git -C "$SESSION" update-ref -d refs/remotes/origin/release/site/0.1.0
run_branch 0 '進行中の release/* が無ければ何も言わない' \
  'git checkout -b feat/new-thing'

# ---- session-start-git-context.sh ----
#
# 全体のリリースとアプリ単独のリリースを分けて出す。origin が無いので fetch は失敗するが、
# 一覧は手元の refs/remotes から作るので検査できる

START_HOOK=$REPO/.claude/hooks/session-start-git-context.sh

echo
echo '=== session-start-git-context: リリースブランチの一覧 ==='
git -C "$SESSION" update-ref refs/remotes/origin/release/1.0.0 \
  "$(git -C "$SESSION" rev-parse production)"
git -C "$SESSION" update-ref refs/remotes/origin/release/site/0.1.0 \
  "$(git -C "$SESSION" rev-parse production)"
LAST_OUT=$(cd "$SESSION" && sh "$START_HOOK" 2>&1)
expect '- 進行中のリリースブランチ:
  - release/1.0.0
- 進行中のアプリ単独のリリース' '全体のリリースだけを「進行中のリリースブランチ」に挙げる'
expect '（作業ブランチには取り込まない）:
  - release/site/0.1.0' 'アプリ単独のリリースは別の見出しで挙げる'

git -C "$SESSION" update-ref -d refs/remotes/origin/release/1.0.0
LAST_OUT=$(cd "$SESSION" && sh "$START_HOOK" 2>&1)
expect '進行中のリリースブランチ: なし' 'アプリ単独のリリースだけなら全体は「なし」'
git -C "$SESSION" update-ref -d refs/remotes/origin/release/site/0.1.0
LAST_OUT=$(cd "$SESSION" && sh "$START_HOOK" 2>&1)
refute 'アプリ単独' 'アプリ単独のリリースが無ければ見出しを出さない'

# ---- stop-roadmap-reminder.sh ----

ROADMAP_HOOK=$REPO/.claude/hooks/stop-roadmap-reminder.sh
cp "$ROADMAP_HOOK" "$NOCONFIG/"

# run_roadmap <期待する終了コード> <説明> <入力 JSON> [フック本体のパス]
run_roadmap() {
  want=$1
  desc=$2
  input=$3
  hook=${4:-$ROADMAP_HOOK}

  LAST_OUT=$(cd "$SESSION" && printf '%s' "$input" | sh "$hook" 2>&1)
  status=$?

  if [ "$status" = "$want" ]; then
    pass=$((pass + 1))
    printf 'ok   [%s] %s\n' "$status" "$desc"
  else
    fail=$((fail + 1))
    printf 'FAIL [want %s got %s] %s\n     out: %s\n' "$want" "$status" "$desc" "$LAST_OUT"
  fi
}

echo
echo '=== stop-roadmap-reminder: 更新の有無を見る ==='
run_roadmap 0 '未コミットの変更が無ければ何も言わない' '{}'

mkdir -p "$SESSION/.claude/docs"
echo 'work' > "$SESSION/work.txt"
run_roadmap 2 '作業があるのに roadmap.md が未更新ならリマインドする' '{}'
run_roadmap 0 'フック起因の継続中は再度ブロックしない（session_id 無し）' \
  '{"stop_hook_active":true}'

# 回帰(#244): 3 つの Stop フックは同じ stop_hook_active を受け取る。一律に
# 早期 exit すると、DoD が先にブロックした後は roadmap の判定が走らない
run_roadmap 2 'DoD が先にブロックした継続でも判定は走る' \
  '{"stop_hook_active":true,"session_id":"s-roadmap"}'
run_roadmap 0 '同じセッションで 2 回目はブロックしない（無限ループ防止）' \
  '{"stop_hook_active":true,"session_id":"s-roadmap"}'
rm -f "${TMPDIR:-/tmp}/claude-stop-roadmap-s-roadmap"

# git diff は未追跡ファイルに 0 を返すため、新規作成した roadmap.md を
# 「更新されていない」と判定していた（/kickoff 直後がこの状態）
echo '# ロードマップ' > "$SESSION/.claude/docs/roadmap.md"
run_roadmap 0 '新規作成（未追跡）の roadmap.md でもリマインドしない' '{}'

git -C "$SESSION" add .claude/docs/roadmap.md
run_roadmap 0 'ステージ済みでもリマインドしない' '{}'

git -C "$SESSION" -c user.email=test@example.com -c user.name=test \
  commit -q -m 'docs: ロードマップ'
run_roadmap 2 'コミット済みで手が入っていなければリマインドする' '{}'

echo '## 機能ステータス表' >> "$SESSION/.claude/docs/roadmap.md"
run_roadmap 0 '追跡済みファイルの変更もリマインドしない' '{}'
git -C "$SESSION" checkout -q -- .claude/docs/roadmap.md

echo
echo '=== stop-roadmap-reminder: 設定で場所を差し替えられる ==='
echo '# 別の場所' > "$SESSION/other-roadmap.md"
HOOK_ROADMAP_FILE=other-roadmap.md
export HOOK_ROADMAP_FILE
run_roadmap 0 '差し替え先が更新されていればリマインドしない' '{}'
unset HOOK_ROADMAP_FILE
rm -f "$SESSION/other-roadmap.md"

echo
echo '=== stop-roadmap-reminder: config.sh が無くても既定値で動く ==='
run_roadmap 2 '既定のパスで判定する' '{}' "$NOCONFIG/stop-roadmap-reminder.sh"

rm -f "$SESSION/work.txt"

# ---- pre-git-guard.sh: gh pr merge の関門 ----
#
# リリース以外の PR は、CI が緑で Copilot の最新レビューに指摘が無ければ通す。
# 条件は gh に聞くので、偽の gh を PATH の先頭へ置いて応答を制御する。
# リポジトリは remote の URL で決まるため、専用のリポジトリを作って URL を差し替える

MERGE_BIN=$SANDBOX/fake-merge-bin
MERGE_LOG=$SANDBOX/fake-merge.log
MERGE_REPO=$SANDBOX/merge-repo
mkdir -p "$MERGE_BIN"
init_repo "$MERGE_REPO" production
git -C "$MERGE_REPO" checkout -q -b feat/thing
git -C "$MERGE_REPO" remote add origin https://github.com/geckou/derived-app.git

cat > "$MERGE_BIN/gh" <<'FAKEGH'
#!/bin/sh
# gh pr view --json … と gh api …（reviews / user）の代役。
# 呼ばれた引数を FAKE_MERGE_LOG に残し、--jq はフックの代わりにここで適用する
printf '%s\n' "$*" >> "$FAKE_MERGE_LOG"
if [ "$1" = pr ] && [ "$2" = view ]; then
  [ -n "$FAKE_VIEW_GRAPHQL_403" ] && { echo 'HTTP 403: GitHub GraphQL is not available from Claude Code sessions' >&2; exit 1; }
  [ -n "$FAKE_VIEW_FAIL" ] && exit 1
  printf '%s\n' "$FAKE_VIEW"
  exit 0
fi
[ "$1" = api ] || exit 1
[ -n "$FAKE_API_FAIL" ] && exit 1
shift
[ "$1" = --hostname ] && shift 2
path=$1
# FAKE_API_FAIL_ON に一致する API だけ失敗させる（後ろの分岐の失敗を検証するため）
[ -n "$FAKE_API_FAIL_ON" ] && case $path in ($FAKE_API_FAIL_ON) exit 1 ;; esac
shift
filter=.
while [ $# -gt 0 ]; do
  [ "$1" = --jq ] && filter=$2
  shift
done
case $path in
  (user) data="{\"login\":\"${FAKE_ME:-geckou-dev}\"}" ;;
  (graphql) data=$FAKE_THREADS ;;
  (*/reviews/*/comments*) data=$FAKE_REVIEW_COMMENTS ;;
  (*/reviews/*) data=$FAKE_REVIEW ;;
  (*/reviews*) data=$FAKE_REVIEWS ;;
  (*) exit 1 ;;
esac
printf '%s\n' "$data" | jq -r "$filter"
FAKEGH
chmod +x "$MERGE_BIN/gh"

HEAD_SHA=1111111111111111111111111111111111111111
OLD_SHA=2222222222222222222222222222222222222222
GREEN_CHECKS='[{"__typename":"CheckRun","workflowName":"CI","name":"ci","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-12-23T01:00:00Z"},{"__typename":"CheckRun","workflowName":"Claude","name":"auto-review","status":"COMPLETED","conclusion":"SKIPPED","startedAt":"2026-12-23T01:00:00Z"}]'

# view_json <base> <title> [ファイル] [チェックの JSON] [URL のリポジトリ]
view_json() {
  jq -n --arg base "$1" --arg title "$2" --arg file "${3:-apps/web/src/app/page.tsx}" \
    --argjson checks "${4:-$GREEN_CHECKS}" \
    --arg repo "${5:-geckou/derived-app}" --arg sha "$HEAD_SHA" '{
      number: 42, url: ("https://github.com/" + $repo + "/pull/42"), state: "OPEN", isDraft: false,
      baseRefName: $base, headRefName: "feat/thing", headRefOid: $sha, title: $title,
      author: {login: "geckou-dev"}, reviewDecision: "",
      commits: [{messageHeadline: $title, messageBody: ""}],
      files: [{path: $file}], changedFiles: 1, statusCheckRollup: $checks
    }'
}

# threads_json <totalCount> <nodes の JSON>
threads_json() {
  FAKE_THREADS=$(jq -n --argjson total "$1" --argjson nodes "$2" \
    '{data: {repository: {pullRequest: {reviewThreads: {totalCount: $total, nodes: $nodes}}}}}')
}
# thread <resolved> <outdated> <最初のコメントの作成者> <種類（User / Bot）> <コメント数>
thread() {
  jq -n --argjson r "$1" --argjson o "$2" --arg login "$3" --arg type "$4" --argjson n "$5" \
    '{isResolved: $r, isOutdated: $o, comments: {totalCount: $n, nodes: [{author: {__typename: $type, login: $login}}]}}'
}
COPILOT_THREAD=$(thread false false Copilot Bot 1)
# thread_id <resolved> <outdated> <作成者> <種類> <コメント数> <最初のコメントの id>
thread_id() {
  thread "$1" "$2" "$3" "$4" "$5" | jq --arg id "$6" '.comments.nodes[0].id = $id'
}

GOOD_REVIEW='{"body":"<!-- ccr-overview-v2 -->\n\n### 🟢 Approval recommended\n\n**No open issues**"}'
M="--match-head-commit $HEAD_SHA"

# 既定: 派生の release/* 向けで、全条件を満たす PR
merge_reset() {
  FAKE_VIEW=$(view_json release/1.0.0 'feat: 何か')
  FAKE_REVIEWS="[{\"id\":7,\"user\":{\"login\":\"copilot-pull-request-reviewer[bot]\"},\"commit_id\":\"$HEAD_SHA\"}]"
  FAKE_REVIEW=$GOOD_REVIEW
  FAKE_REVIEW_COMMENTS='[]'
  FAKE_VIEW_FAIL=''
  FAKE_API_FAIL=''
  FAKE_ME=''
  FAKE_API_FAIL_ON=''
  FAKE_VIEW_GRAPHQL_403=''
  threads_json 0 '[]'
  git -C "$MERGE_REPO" remote set-url origin https://github.com/geckou/derived-app.git
  : > "$MERGE_LOG"
}

# run_merge <期待する終了コード> <説明> <コマンド>
run_merge() {
  LAST_OUT=$(cd "$MERGE_REPO" && unset GH_REPO GH_HOST CLAUDE_PROJECT_DIR GITHUB_ACTIONS &&
    jq -n --arg c "$3" '{tool_input:{command:$c}}' |
    PATH="$MERGE_BIN:$PATH" FAKE_MERGE_LOG=$MERGE_LOG FAKE_VIEW=$FAKE_VIEW \
      FAKE_REVIEWS=$FAKE_REVIEWS FAKE_REVIEW=$FAKE_REVIEW \
      FAKE_REVIEW_COMMENTS=$FAKE_REVIEW_COMMENTS FAKE_VIEW_FAIL=$FAKE_VIEW_FAIL \
      FAKE_API_FAIL=$FAKE_API_FAIL FAKE_ME=$FAKE_ME FAKE_THREADS=$FAKE_THREADS \
      FAKE_API_FAIL_ON=$FAKE_API_FAIL_ON FAKE_VIEW_GRAPHQL_403=$FAKE_VIEW_GRAPHQL_403 sh "$HOOK" 2>&1)
  status=$?
  if [ "$status" = "$1" ]; then
    pass=$((pass + 1))
    printf 'ok   [%s] %s\n' "$status" "$2"
  else
    fail=$((fail + 1))
    printf 'FAIL [want %s got %s] %s\n     out: %s\n' "$1" "$status" "$2" "$LAST_OUT"
  fi
}

# expect_log <部分文字列> <説明>: 偽の gh に渡った引数
expect_log() {
  case $(cat "$MERGE_LOG") in
    (*"$1"*) pass=$((pass + 1)); printf 'ok   [+] %s\n' "$2" ;;
    (*) fail=$((fail + 1)); printf 'FAIL %s\n     log: %s\n' "$2" "$(cat "$MERGE_LOG")" ;;
  esac
}

echo
echo '=== gh pr merge: 条件を満たせば通す ==='
merge_reset
run_merge 0 'release/* 向けで CI が緑・Copilot の指摘なしなら通す' "gh pr merge 42 --squash $M"
refute 'permissionDecision' '確認を求めない'
expect_log 'pr view 42 --json' 'PR の指定を gh pr view へ渡す'
expect_log 'reviews/7 --jq .body' '最後の検査（総評）まで進んで通す'
merge_reset
run_merge 0 '--repo の値も gh pr view へ渡す' "gh pr merge --squash -R geckou/derived-app 42 $M"
refute 'permissionDecision' '確認を求めない'
expect_log 'pr view 42 --repo geckou/derived-app --json' '--repo を渡す'
merge_reset
run_merge 0 '--repo= の形と --match-head-commit= の形も読む' "gh pr merge 42 --repo=geckou/derived-app --match-head-commit=$HEAD_SHA"
refute 'permissionDecision' '確認を求めない'
expect_log 'pr view 42 --repo geckou/derived-app --json' '--repo= を渡す'
merge_reset
run_merge 0 'PR の指定なし（現在のブランチ）でも通す' "gh pr merge --squash $M"
refute 'permissionDecision' '確認を求めない'
expect_log 'pr view --json' '指定なしで gh pr view を呼ぶ'
merge_reset
git -C "$MERGE_REPO" remote set-url origin git@github.com:geckou/project-starter.git
FAKE_VIEW=$(view_json production 'fix: 何か' 'CLAUDE.md' '' geckou/project-starter)
run_merge 0 'テンプレート本体の production 向けの通常の PR は通す' "gh pr merge 42 --squash $M"
refute 'permissionDecision' '確認を求めない'
expect_log 'reviews/7 --jq .body' '最後の検査まで進む'
merge_reset
FAKE_REVIEW='{"body":"## Pull request overview\n\nなにか\n\n### Reviewed changes\n\nCopilot reviewed 3 out of 3 changed files in this pull request and generated no new comments."}'
run_merge 0 '総評の無い旧形式でも、指摘 0 件なら通す' "gh pr merge 42 $M"
refute 'permissionDecision' '確認を求めない'
expect_log 'reviews/7 --jq .body' '最後の検査まで進む'
merge_reset
FAKE_VIEW=$(view_json release/1.0.0 'feat: 何か' '' '[{"__typename":"StatusContext","context":"CI","state":"SUCCESS"},{"__typename":"CheckRun","status":"COMPLETED","conclusion":"NEUTRAL"}]')
run_merge 0 'StatusContext の SUCCESS と CheckRun の NEUTRAL は緑として通す（必須のチェックは StatusContext でもよい）' "gh pr merge 42 $M"
refute 'permissionDecision' '確認を求めない'
merge_reset
threads_json 2 "[$(thread true false Copilot Bot 2),$(thread true false someone User 2)]"
run_merge 0 'resolve 済みのスレッドは通す' "gh pr merge 42 $M"
refute 'permissionDecision' '確認を求めない'
merge_reset
run_merge 0 'パス付きの gh も同じ関門を通す' "/usr/bin/gh pr merge 42 $M"
refute 'permissionDecision' '確認を求めない'
expect_log 'reviews/7 --jq .body' '最後の検査まで進む'
merge_reset
run_merge 0 '行継続を挟んでも読める' "gh pr merge 42 \\
  --squash $M"
refute 'permissionDecision' '確認を求めない'
merge_reset
run_merge 0 '2>&1 はコマンドの区切りとして数えない' "gh pr merge 42 $M 2>&1"
refute 'permissionDecision' '確認を求めない'
merge_reset
run_merge 0 '行末のコメントは読み飛ばす' "gh pr merge 42 --squash $M # 確認済み"
refute 'PR のマージを止めました' '止めない'
merge_reset
run_merge 0 '{ … ; } で囲んでも通す' "{ gh pr merge 42 --squash $M; }"
refute 'PR のマージを止めました' '閉じの } をコマンドと数えない'
merge_reset
run_merge 0 '--disable-auto（予約の取り消し）はマージとして扱わない' 'gh pr merge 42 --disable-auto'
refute 'PR のマージを止めました' '関門を掛けない'
merge_reset
run_merge 0 'sh -c 越しでも同じ関門を通す' "sh -c 'gh pr merge 42 --squash $M'"
refute 'permissionDecision' '展開してから判定する'
merge_reset
run_merge 0 'sh -c 越しで PR の指定が無いとき、展開の印を指定と取り違えない' "sh -c 'gh pr merge --squash $M'"
refute 'permissionDecision' '確認を求めない'
expect_log 'pr view --json' '指定なしで gh pr view を呼ぶ'
merge_reset
run_merge 0 '--subject の値を PR の指定と取り違えない' "gh pr merge --subject 'fix: x' 42 $M"
expect_log 'pr view 42 --json' '値を取るフラグを飛ばす'

echo
echo '=== gh pr merge: リリースは人が決める ==='
merge_reset
FAKE_VIEW=$(view_json production 'chore: release/1.0.0 を production に反映する')
run_merge 0 '派生の production 向けは ask' "gh pr merge 42 --squash $M"
expect '本番に出すリリース' 'リリースであることを伝える'
merge_reset
FAKE_VIEW=$(view_json main 'feat: 何か')
run_merge 0 '派生で release/* 以外へのマージは ask' "gh pr merge 42 $M"
expect 'release/* ではありません' 'マージ先を伝える'
merge_reset
git -C "$MERGE_REPO" remote set-url origin https://github.com/geckou/project-starter
FAKE_VIEW=$(view_json production 'feat!: 何か' 'CLAUDE.md' '' geckou/project-starter)
run_merge 0 'テンプレート本体の破壊的変更は ask' "gh pr merge 42 $M"
expect '破壊的変更' '破壊的変更であることを伝える'
merge_reset
git -C "$MERGE_REPO" remote set-url origin https://github.com/geckou/project-starter
FAKE_VIEW=$(view_json production 'Feat!: 何か' 'CLAUDE.md' '' geckou/project-starter)
run_merge 0 '大文字で始まる type!: も ask（release-tag.yml と揃える）' "gh pr merge 42 $M"
expect '破壊的変更' '大文字も見る'
merge_reset
git -C "$MERGE_REPO" remote set-url origin https://github.com/geckou/project-starter
FAKE_VIEW=$(view_json production 'fix: 何か' 'CLAUDE.md' '' geckou/project-starter |
  jq '.commits = [{messageHeadline: "fix: 何か", messageBody: "説明\n\nBREAKING CHANGE: 何かが変わる"}]')
run_merge 0 'コミット本文の BREAKING CHANGE: も ask' "gh pr merge 42 $M"
expect '破壊的変更の書式' 'フッターを見る'
merge_reset
git -C "$MERGE_REPO" remote set-url origin https://github.com/geckou/project-starter
FAKE_VIEW=$(view_json production 'chore: eslint-config を 0.6.0 にする' 'packages/eslint-config/package.json' '' geckou/project-starter)
run_merge 0 'テンプレート本体の公開パッケージの package.json は ask' "gh pr merge 42 $M"
expect 'npm へ公開' '公開に繋がることを伝える'
merge_reset
git -C "$MERGE_REPO" remote set-url origin https://github.com/geckou/project-starter
FAKE_VIEW=$(view_json production 'fix: 何か' 'CLAUDE.md' '' geckou/project-starter |
  jq '.body = "説明\n\nBREAKING CHANGE: 何かが変わる"')
run_merge 0 'テンプレート本体で PR 本文の BREAKING CHANGE: も ask' "gh pr merge 42 $M"
expect '本文に BREAKING CHANGE' 'PR 本文を見る'
merge_reset
git -C "$MERGE_REPO" remote set-url origin https://github.com/geckou/project-starter
FAKE_VIEW=$(view_json production 'fix: 何か' 'CLAUDE.md' '' geckou/project-starter)
run_merge 2 'テンプレート本体で squash の件名を上書きするマージは止める（Claude が直せるので deny）' "gh pr merge 42 --subject 'feat!: x' $M"
expect '文面を上書き' '上書きを伝える'
merge_reset
git -C "$MERGE_REPO" remote set-url origin https://github.com/geckou/project-starter
FAKE_VIEW=$(view_json main 'fix: 何か' 'CLAUDE.md' '' geckou/project-starter)
run_merge 0 'テンプレート本体で production 以外へのマージは ask' "gh pr merge 42 $M"
expect 'production ではありません' 'マージ先を伝える'

echo
echo '=== gh pr merge: このリポジトリの、自分の PR だけ ==='
merge_reset
FAKE_VIEW=$(view_json main 'feat: 何か' '' '' someorg/lib)
run_merge 0 '別のリポジトリの PR は ask' "gh pr merge 42 -R someorg/lib $M"
expect 'このリポジトリ' '別のリポジトリであることを伝える'
merge_reset
FAKE_ME=someone-else
run_merge 0 '他のアカウントが出した PR は ask' "gh pr merge 42 $M"
expect '作成者' '作成者を伝える'
merge_reset
FAKE_VIEW=$(view_json release/1.0.0 'feat: 何か' | jq '.reviewDecision = "CHANGES_REQUESTED"')
run_merge 0 '人のレビューで変更を求められていれば ask' "gh pr merge 42 $M"
expect 'Changes requested' '変更の要求を伝える'
merge_reset
FAKE_VIEW=$(view_json release/1.0.0 'feat: 何か' |
  jq '.reviewDecision = null | .latestReviews = [{state: "CHANGES_REQUESTED", author: {login: "someone"}}]')
run_merge 0 'reviewDecision が空でも、各人の最新レビューの Changes requested で ask' "gh pr merge 42 $M"
expect 'Changes requested' 'latestReviews も見る'

echo
echo '=== gh pr merge: CI ==='
merge_reset
FAKE_VIEW=$(view_json release/1.0.0 'feat: 何か' '' '[{"__typename":"CheckRun","status":"COMPLETED","conclusion":"FAILURE"}]')
run_merge 2 '失敗したチェックがあれば止める（Claude が直せるので deny）' "gh pr merge 42 $M"
expect '緑でないチェック' '失敗を伝える'
merge_reset
FAKE_VIEW=$(view_json release/1.0.0 'feat: 何か' '' '[{"__typename":"CheckRun","status":"IN_PROGRESS","conclusion":""}]')
run_merge 2 '実行中のチェックがあれば止める（Claude が直せるので deny）' "gh pr merge 42 $M"
expect '緑でないチェック' '実行中も緑と見なさない'
merge_reset
FAKE_VIEW=$(view_json release/1.0.0 'feat: 何か' '' '[{"__typename":"StatusContext","state":"PENDING"}]')
run_merge 2 'ステータス（StatusContext）の PENDING も止める（Claude が直せるので deny）' "gh pr merge 42 $M"
expect '緑でないチェック' 'StatusContext も見る'
merge_reset
FAKE_VIEW=$(view_json release/1.0.0 'feat: 何か' '' '[]')
run_merge 2 'チェックが 1 つも無ければ止める（Claude が直せるので deny）' "gh pr merge 42 $M"
expect 'まだ 1 つも結果を出していません' '未実行を伝える'

echo
echo '=== gh pr merge: Copilot のレビュー ==='
merge_reset
FAKE_REVIEWS='[{"id":3,"user":{"login":"someone"},"commit_id":"'"$HEAD_SHA"'"}]'
run_merge 2 'Copilot のレビューが無ければ止める（Claude が直せるので deny）' "gh pr merge 42 $M"
expect 'Copilot のレビューがありません' '無いことを伝える'
merge_reset
FAKE_REVIEWS='[{"id":7,"user":{"login":"copilot-pull-request-reviewer[bot]"},"commit_id":"'"$HEAD_SHA"'"},{"id":8,"user":{"login":"copilot-pull-request-reviewer[bot]"},"commit_id":"'"$OLD_SHA"'"}]'
run_merge 2 '最新の Copilot レビューが古いコミット宛てなら止める（Claude が直せるので deny）' "gh pr merge 42 $M"
expect '古いコミットに対するもの' '再依頼を促す'
merge_reset
FAKE_REVIEW_COMMENTS='[{"id":4988318093,"node_id":"PRRC_1"},{"id":4988318094,"node_id":"PRRC_2"}]'
run_merge 2 '指摘が残っていれば止める（Claude が直せるので deny）' "gh pr merge 42 $M"
expect '2 件中' '件数を伝える'
merge_reset
threads_json 1 "[$COPILOT_THREAD]"
run_merge 2 '前の回の Copilot の指摘が resolve されずに残っていれば止める（Claude が直せるので deny）' "gh pr merge 42 $M"
expect 'resolve していない' '未解決のスレッドを伝える'
merge_reset
threads_json 1 "[$(thread false false Copilot Bot 2)]"
run_merge 0 '返信して残した Copilot の指摘は ask' "gh pr merge 42 $M"
expect '同意できなかった' '退けるかは人に回す'
merge_reset
threads_json 1 "[$(thread_id false false Copilot Bot 2 PRRC_1)]"
FAKE_REVIEW_COMMENTS='[{"id":4988318093,"node_id":"PRRC_1"}]'
run_merge 0 '最新レビューの指摘に返信して残しただけなら、deny ではなく ask' "gh pr merge 42 $M"
expect '同意できなかった' '退けるかを人に回す'
merge_reset
threads_json 1 "[$(thread false true Copilot Bot 2)]"
run_merge 0 '返信して残した指摘は outdated になっても ask' "gh pr merge 42 $M"
expect '同意できなかった' 'outdated で消さない'
merge_reset
threads_json 1 "[$(thread false false someone User 1)]"
run_merge 0 '人が始めた未解決のスレッドは ask' "gh pr merge 42 $M"
expect '人が始めた（または作成者の分からない）未解決' '人の問いかけを伝える'
merge_reset
threads_json 1 '[{"isResolved":false,"isOutdated":false,"comments":{"totalCount":1,"nodes":[{"author":null}]}}]'
run_merge 0 '作成者の分からない（削除済みアカウントの）スレッドも人の判断に回す（ask）' "gh pr merge 42 $M"
expect '作成者の分からない' '自動レビューとして resolve へ誘導しない'
merge_reset
FAKE_VIEW=$(view_json release/1.0.0 'feat: 何か' '' '[{"__typename":"CheckRun","workflowName":"PR Title Lint","name":"lint","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-12-23T01:00:00Z"}]')
run_merge 2 '別のチェックだけが緑で CI 本体が無いなら止める（deny）' "gh pr merge 42 $M"
expect '必須のチェック「CI」' '必須のチェックの名前を伝える'
merge_reset
FAKE_VIEW=$(view_json release/1.0.0 'feat: 何か' '' '[{"__typename":"CheckRun","workflowName":"CI","name":"ci / ci","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-12-23T01:00:00Z"}]')
run_merge 0 '参照形の派生（workflowName CI・name ci / ci）は既定のままで通す' "gh pr merge 42 $M"
refute '必須のチェック' '参照形の CI を見つける'
merge_reset
FAKE_VIEW=$(view_json release/1.0.0 'feat: 何か' '' '[{"__typename":"CheckRun","workflowName":"CI","name":"ci","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-12-23T01:00:00Z"},{"__typename":"CheckRun","workflowName":"CI","name":"ci","status":"IN_PROGRESS","conclusion":"","startedAt":"2026-12-23T02:00:00Z"}]')
run_merge 2 'CI の古い成功のあとに新しい実行が走っているなら止める（deny）' "gh pr merge 42 $M"
merge_reset
FAKE_VIEW=$(view_json release/1.0.0 'feat: 何か' '' '[{"__typename":"CheckRun","workflowName":"Caller","name":"ci / ci","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-12-23T01:00:00Z"}]')
export HOOK_MERGE_REQUIRED_CHECKS=ci
run_merge 0 '呼び出し側の「名前 / ジョブ」の形でも必須のチェックとして数える' "gh pr merge 42 $M"
refute '必須のチェック' '名前 / ジョブの形を見つける'
merge_reset
FAKE_VIEW=$(view_json release/1.0.0 'feat: 何か' '' '[{"__typename":"CheckRun","workflowName":"PR Title Lint","name":"lint","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-12-23T01:00:00Z"}]')
export HOOK_MERGE_REQUIRED_CHECKS=
run_merge 0 '必須のチェックを空にすれば、別のチェックだけでも通す' "gh pr merge 42 $M"
refute '必須のチェック' '空なら必須のチェックを見ない'
unset HOOK_MERGE_REQUIRED_CHECKS
merge_reset
threads_json 1 "[$(thread false false geckou-dev User 1)]"
run_merge 0 'PR の作成者と同じアカウントのスレッドも ask（本人のコメント）' "gh pr merge 42 $M"
expect '人が始めた（または作成者の分からない）未解決' '本人のコメントでも止める'
merge_reset
threads_json 1 "[$(thread false true Copilot Bot 1)]"
run_merge 2 '返信のない Copilot の指摘は outdated でも止める（Claude が直せるので deny）' "gh pr merge 42 $M"
expect 'resolve していない' 'outdated で消さない'
merge_reset
threads_json 1 "[$(thread false false claude Bot 1)]"
run_merge 2 'Copilot 以外の bot の指摘も止める（Claude が直せるので deny）' "gh pr merge 42 $M"
expect 'resolve していない' '他の自動レビューも見る'
merge_reset
FAKE_VIEW=$(view_json release/1.0.0 'feat: 何か' '' '' Geckou/Derived-App)
run_merge 0 'owner/repo の大文字小文字の違いは同じリポジトリとして通す' "gh pr merge 42 $M"
refute 'PR のマージを止めました' '大文字小文字を区別しない'
merge_reset
run_merge 2 '短い SHA は止める（Claude が直せるので deny）' 'gh pr merge 42 --match-head-commit 1111111'
expect '40 桁' '完全な SHA を求める'
merge_reset
run_merge 0 'コメント行の中の gh pr merge は数えない' "# CI が緑になったら gh pr merge する
gh pr checks 42"
refute 'PR のマージを止めました' 'コメントを読み飛ばす'
merge_reset
run_merge 0 '前の行のコメントがあっても単独のマージとして通す' "# PR #42 をマージ
gh pr merge 42 --squash $M"
refute 'PR のマージを止めました' 'コメント行をコマンドと数えない'
merge_reset
git -C "$MERGE_REPO" remote set-url origin https://github.com/geckou/project-starter
FAKE_VIEW=$(view_json production 'fix: 何か' 'CLAUDE.md' '' geckou/project-starter)
run_merge 2 'テンプレート本体で squash 以外のマージは止める（Claude が直せるので deny）' "gh pr merge 42 --merge $M"
expect '--squash' 'squash を求める'
merge_reset
threads_json 150 '[]'
run_merge 0 'スレッドが 100 件を超えて全部見られなければ ask' "gh pr merge 42 $M"
expect '100 件を超えて' '確かめられないものとして止める'
merge_reset
FAKE_REVIEW='{"body":"### 🟡 Changes recommended\n\nなにか"}'
run_merge 2 '総評が Changes recommended なら止める（Claude が直せるので deny）' "gh pr merge 42 $M"
expect 'Changes recommended' '総評を伝える'
merge_reset
FAKE_REVIEW='{"body":"### 🔵 Needs a closer look\n\n**No open issues**"}'
run_merge 0 '総評が Needs a closer look なら ask' "gh pr merge 42 $M"
expect 'Needs a closer look' '人の判断が要ることを伝える'
merge_reset
FAKE_REVIEW='{"body":"<!-- ccr-overview-v2 -->\n\n### 🟢 Approval recommended\n\nこの PR は Changes recommended と Needs a closer look の判定を直す。\n\n**No open issues**"}'
run_merge 0 '要約に判定の語があっても、見出しで判定する' "gh pr merge 42 $M"
refute 'PR のマージを止めました' '要約の語で止めない'
merge_reset
FAKE_REVIEW='{"body":"## Pull request overview\n\ngenerated no comments の判定を直す PR"}'
run_merge 0 '旧形式でも、要約の中の語では通さない' "gh pr merge 42 $M"
expect '総評を読み取れませんでした' '決まった行だけで判定する'
merge_reset
FAKE_VIEW=$(view_json release/1.0.0 'feat: 何か' | jq '.statusCheckRollup = null')
run_merge 2 'チェックが null（1 つも無い）なら止める（Claude が直せるので deny）' "gh pr merge 42 $M"
expect 'まだ 1 つも結果を出していません' 'null も未実行として扱う'
merge_reset
run_merge 2 '語の途中の行継続でも読む（Claude が直せるので deny）' "gh pr mer\\
ge 42 --squash"
expect '--match-head-commit' '語をつなげて読む'
merge_reset
FAKE_REVIEW='{"body":"Copilot wasn'"'"'t able to review any files in this pull request."}'
run_merge 0 '読み取れない総評は ask（許可リスト方式）' "gh pr merge 42 $M"
expect '総評を読み取れませんでした' '分からない総評で通さない'

echo
echo '=== gh pr merge: 確かめた PR とマージする PR がずれる形は止める ==='
merge_reset
run_merge 2 '--match-head-commit が無ければ止める（Claude が直せるので deny）' 'gh pr merge 42 --squash'
expect '--match-head-commit' '付け方を伝える'
merge_reset
run_merge 2 '--match-head-commit が最新コミットと違えば止める（Claude が直せるので deny）' "gh pr merge 42 --match-head-commit $OLD_SHA"
expect '最新コミット' '違うことを伝える'
merge_reset
run_merge 2 '同じコマンドで push してからのマージは止める（Claude が直せるので deny）' "git push origin feat/thing && gh pr merge 42 $M"
expect '単独で実行' '他のコマンドと繋げさせない'
merge_reset
run_merge 2 'cd を挟んだマージは止める（Claude が直せるので deny）' "cd $OTHER && gh pr merge 42 $M"
expect '単独で実行' '移動も他のコマンドとして扱う'
merge_reset
run_merge 2 'GH_REPO= の前置きは止める（Claude が直せるので deny）' "GH_REPO=evil/other gh pr merge 42 $M"
expect 'VAR=値' '前置きを伝える'
merge_reset
run_merge 2 'env 越しの GH_HOST も止める（Claude が直せるので deny）' "env GH_HOST=ghe.example.com gh pr merge 42 $M"
expect 'VAR=値' 'env を伝える'
merge_reset
run_merge 2 'export GH_REPO のあとのマージも止める（Claude が直せるので deny）' "export GH_REPO=evil/other; gh pr merge 42 $M"
expect 'PR のマージを止めました' '向き先を変えたあとのマージを止める'
merge_reset
run_merge 2 'コマンドの中で GH_REPO に触れていれば止める（Claude が直せるので deny）' "gh pr merge 42 $M --subject 'GH_REPO'"
expect 'GH_REPO / GH_HOST / GIT_DIR' '向き先の変更を伝える'
merge_reset
run_merge 2 '複数の PR を一度にマージするのは止める（Claude が直せるので deny）' "gh pr merge 42 $M && gh pr merge 43 $M"
expect '複数の PR' '1 件ずつにさせる'
merge_reset
run_merge 2 'gh api でマージの API を叩く形は止める（Claude が直せるので deny）' 'gh api -X PUT repos/geckou/derived-app/pulls/42/merge'
expect 'gh api' 'API 直叩きを伝える'
merge_reset
run_merge 2 'auto_merge の API も止める（Claude が直せるので deny）' 'gh api -X PUT repos/geckou/derived-app/pulls/42/ccr/auto_merge -f merge_method=squash'
expect 'gh api' '自動マージの予約も伝える'
merge_reset
run_merge 2 '--auto（自動マージの予約）は止める（Claude が直せるので deny）' "gh pr merge 42 --squash --auto $M"
expect '自動マージの予約' '予約を通さない理由を伝える'
merge_reset
run_merge 0 '返信の本文に auto_merge や pulls/1/merge と書いても止めない' "gh api -X POST repos/geckou/derived-app/pulls/42/comments/123/replies -f body='auto_merge と pulls/1/merge の判定は意図どおり'"
refute 'PR のマージを止めました' '本文はエンドポイントではない'
merge_reset
FAKE_REVIEWS=$(jq -n --arg sha "$HEAD_SHA" '[range(100) | {id: ., user: {login: "geckou-dev"}, commit_id: $sha}]')
run_merge 0 'レビューが 100 件以上あれば ask' "gh pr merge 42 $M"
expect 'レビューが 100 件以上' '確かめられないとする'
merge_reset
FAKE_VIEW=$(view_json production 'chore: release' '' '[{"__typename":"CheckRun","workflowName":"CI","name":"ci","status":"IN_PROGRESS","conclusion":""}]')
FAKE_ME=someone-else
run_merge 2 'リリース・他人の PR でも、CI が実行中なら先にそれで止める（deny）' "gh pr merge 42 $M"
expect '緑でないチェック' '直せる理由を先に返す'
merge_reset
threads_json 1 "[$(thread false false someone User 1)]"
FAKE_REVIEW='{"body":"### 🟡 Changes recommended\n\nなにか"}'
run_merge 2 '人のスレッドがあっても、総評が Changes recommended なら先にそれで止める（deny）' "gh pr merge 42 $M"
expect 'Changes recommended' '総評を先に返す'
merge_reset
FAKE_VIEW=$(view_json production 'chore: release')
threads_json 1 "[$(thread false false Copilot Bot 2)]"
run_merge 0 'リリースで、返信して残した指摘もあるときは、両方の理由を出す' "gh pr merge 42 $M"
expect '同意できなかった' '後ろの理由を出す'
expect '本番に出すリリース' '持ち越した理由も出す'
merge_reset
FAKE_VIEW=$(view_json production 'chore: release')
FAKE_ME=someone-else
run_merge 0 'リリースで他人の PR なら、両方の理由を出す' "gh pr merge 42 $M"
expect '本番に出すリリース' 'リリースを伝える'
expect '作成者' '作成者も伝える'
merge_reset
FAKE_VIEW=$(view_json release/1.0.0 'feat: 何か' '' '[{"__typename":"CheckRun","workflowName":"CI","name":"ci","status":"COMPLETED","conclusion":"FAILURE"}]' | jq '.isDraft = true')
run_merge 2 'Draft でも CI が赤ければ先にそれで止める（deny）' "gh pr merge 42 $M"
expect '緑でないチェック' '直せる理由を先に返す'
merge_reset
threads_json 2 "[$(thread false false Copilot Bot 2),$(thread false false geckou-dev User 1)]"
run_merge 0 '返信して残した指摘と人のスレッドが両方あれば、両方の理由を出す' "gh pr merge 42 $M"
expect '同意できなかった' '返信して残した指摘を伝える'
expect '人が始めた（または作成者の分からない）未解決' '人のスレッドも伝える'
merge_reset
threads_json 1 "[$(thread_id false false Copilot Bot 2 PRRC_1)]"
FAKE_REVIEW_COMMENTS='[{"id":4988318093,"node_id":"PRRC_1"},{"id":4988318094,"node_id":"PRRC_2"}]'
run_merge 2 '返信して残した指摘のほかに、push せずに resolve した指摘があれば止める（deny）' "gh pr merge 42 $M"
expect '返信して残したもの以外' '直していない指摘を先に返す'
merge_reset
threads_json 1 "[$(thread_id false false Copilot Bot 2 PRRC_99)]"
FAKE_REVIEW_COMMENTS='[{"id":4988318093,"node_id":"PRRC_1"}]'
run_merge 2 '過去のレビューの返信して残した指摘では、最新の指摘を相殺しない（deny）' "gh pr merge 42 $M"
expect '1 件中 1 件' 'id で照合する'
merge_reset
FAKE_VIEW=$(view_json release/1.0.0 'feat: 何か' '' '[{"__typename":"CheckRun","workflowName":"Claude","name":"auto-review","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-12-23T01:00:00Z"},{"__typename":"CheckRun","workflowName":"Claude","name":"auto-review","status":"COMPLETED","conclusion":"SKIPPED","startedAt":"2026-12-23T02:00:00Z"}]')
run_merge 2 '前の失敗が後からの SKIPPED に隠れない（deny）' "gh pr merge 42 $M"
expect '緑でないチェック' 'SKIPPED より失敗を見る'
merge_reset
run_merge 2 '値一体型の --raw-field= でも GraphQL のマージを止める（deny）' "gh api graphql --raw-field='query=mutation { mergePullRequest(input: {pullRequestId: \"x\"}) { clientMutationId } }'"
expect 'gh api' '値一体型も見る'
merge_reset
run_merge 2 '値一体型の -fquery= でも GraphQL のマージを止める（deny）' "gh api graphql -fquery='mutation { enablePullRequestAutoMerge(input: {pullRequestId: \"x\"}) { clientMutationId } }'"
expect 'gh api' '-fquery= も見る'
merge_reset
FAKE_REVIEWS="[{\"id\":3,\"user\":{\"login\":\"someone\",\"type\":\"User\"},\"state\":\"CHANGES_REQUESTED\",\"commit_id\":\"$HEAD_SHA\"},{\"id\":4,\"user\":{\"login\":\"someone\",\"type\":\"User\"},\"state\":\"COMMENTED\",\"commit_id\":\"$HEAD_SHA\"},{\"id\":7,\"user\":{\"login\":\"copilot-pull-request-reviewer[bot]\",\"type\":\"Bot\"},\"state\":\"COMMENTED\",\"commit_id\":\"$HEAD_SHA\"}]"
run_merge 0 'Changes requested の後にコメントだけのレビューがあっても ask' "gh pr merge 42 $M"
expect 'Changes requested' '取り消されていない変更要求を見る'
merge_reset
FAKE_REVIEWS="[{\"id\":3,\"user\":{\"login\":\"someone\",\"type\":\"User\"},\"state\":\"CHANGES_REQUESTED\",\"commit_id\":\"$HEAD_SHA\"},{\"id\":4,\"user\":{\"login\":\"someone\",\"type\":\"User\"},\"state\":\"APPROVED\",\"commit_id\":\"$HEAD_SHA\"},{\"id\":7,\"user\":{\"login\":\"copilot-pull-request-reviewer[bot]\",\"type\":\"Bot\"},\"state\":\"COMMENTED\",\"commit_id\":\"$HEAD_SHA\"}]"
run_merge 0 'Changes requested の後に承認されていれば通す' "gh pr merge 42 $M"
refute 'PR のマージを止めました' '最新の判断で見る'
merge_reset
git -C "$MERGE_REPO" remote set-url origin https://ghe.example.com/geckou/project-starter
FAKE_VIEW=$(view_json production 'fix: 何か' 'CLAUDE.md' '' geckou/project-starter | jq '.url = "https://ghe.example.com/geckou/project-starter/pull/42"')
run_merge 0 'GitHub Enterprise 上の同名リポジトリは派生として扱う（production 向けは ask）' "gh pr merge 42 $M"
expect '本番に出すリリース' 'テンプレート本体と取り違えない'
merge_reset
FAKE_VIEW=$(view_json production 'chore: release')
FAKE_REVIEW_COMMENTS='[{"id":1,"node_id":"PRRC_1"}]'
run_merge 2 'リリースで Copilot の指摘があるときは、deny に人の判断の理由と push しない案内を添える' "gh pr merge 42 $M"
expect '本番に出すリリース' '持ち越した理由を添える'
expect '直しを push せずに' 'push しない案内を添える'
merge_reset
run_merge 0 'gh pr merge --help は止めない' 'gh pr merge --help'
refute 'PR のマージを止めました' 'ヘルプはマージではない'
merge_reset
run_merge 0 'マージ済みかを見る GET は止めない' 'gh api repos/geckou/derived-app/pulls/42/merge'
refute 'PR のマージを止めました' '読み取りは通す'
merge_reset
run_merge 2 '-f でフィールドを渡すマージの API は止める（Claude が直せるので deny）' 'gh api repos/geckou/derived-app/pulls/42/merge -f merge_method=squash'
expect 'gh api' 'POST になる形を止める'
merge_reset
run_merge 2 '--match-head-commit の値が置換なら止める（Claude が直せるので deny）' 'gh pr merge 42 --match-head-commit "$(gh pr view 42 --json headRefOid -q .headRefOid)"'
expect '値をそのまま' '置換であることを伝える'
merge_reset
run_merge 2 'gh api graphql の mergePullRequest も止める（Claude が直せるので deny）' "gh api graphql -f query='mutation { mergePullRequest(input: {pullRequestId: \"x\"}) { clientMutationId } }'"
expect 'gh api' 'GraphQL のマージも伝える'
merge_reset
run_merge 2 'gh api graphql の --input は中身が読めないので止める（deny）' 'gh api graphql --input mutation.json'
expect '読めない書き方' 'ファイルから渡す GraphQL を通さない'
merge_reset
run_merge 2 'gh api graphql の -F query=@file も止める（deny）' 'gh api graphql -F query=@mutation.graphql'
expect '読めない書き方' '@file の query を通さない'
merge_reset
run_merge 2 '値一体型の --field=query=@file も止める（deny）' 'gh api graphql --field=query=@mutation.graphql'
merge_reset
run_merge 0 'マージ以外の GraphQL（-f query=…）は通す' "gh api graphql -f query='query { viewer { login } }'"
merge_reset
run_merge 2 'sudo 越しのマージは止める（deny）' "sudo gh pr merge 42 $M"
expect 'sudo' 'sudo を外すよう伝える'
merge_reset
run_merge 2 'sudo -u 越しのマージも止める（deny）' "sudo -u someone gh pr merge 42 $M"
merge_reset
run_merge 2 '二重引用の値の中の置換にあるマージも止める（deny）' "gh pr merge 42 $M --author-email \"\$(gh pr merge 43 --admin)\""
expect '複数の PR' '値の中の置換のマージも数える'
merge_reset
run_merge 2 '値の中のバッククォートも止める（deny）' "gh pr merge 42 $M --author-email \"\`gh pr merge 43 --admin\`\""
merge_reset
run_merge 2 '--disable-auto があっても値の置換は止める（deny）' 'gh pr merge 42 --disable-auto --author-email "$(gh pr merge 43 --admin)"'
merge_reset
run_merge 2 '-h があっても置換は止める（deny）' 'gh pr merge -h "$(gh pr merge 43 --admin)"'
merge_reset
run_merge 0 '--disable-auto だけなら通す' 'gh pr merge 42 --disable-auto'
merge_reset
run_merge 2 '--match-head-commit を 2 回書く形は止める（deny）' "gh pr merge 42 --squash --match-head-commit \"\$(gh pr merge 43 --admin)\" --match-head-commit $HEAD_SHA"
merge_reset
run_merge 2 '--match-head-commit を = で 2 回書く形も止める（deny）' "gh pr merge 42 --squash --match-head-commit=$HEAD_SHA --match-head-commit=$HEAD_SHA"
merge_reset
run_merge 2 'GraphQL の query が変数なら止める（deny）' 'gh api graphql -f query="$Q"'
merge_reset
run_merge 2 'GraphQL の query が置換なら止める（deny）' 'gh api graphql -F query="$(cat m.graphql)"'
merge_reset
run_merge 2 '/graphql への --input も止める（deny）' 'gh api /graphql --input m.json'
merge_reset
run_merge 2 'graphql/ への --input も止める（deny）' 'gh api graphql/ --input m.json'
merge_reset
run_merge 0 '変数を使うマージ以外の GraphQL は通す' "gh api graphql -F owner=geckou -f query='query(\$owner: String!) { repositoryOwner(login: \$owner) { login } }'"
merge_reset
run_merge 2 '代入の値の置換の中のマージも止める（deny）' 'out="$(gh pr merge 43 --admin)"'
merge_reset
run_merge 2 'echo の引数の置換の中のマージも止める（deny）' 'echo "$(gh pr merge 43 --admin)"'
merge_reset
run_merge 2 '二重引用の中のバッククォートのマージも止める（deny）' 'echo "`gh pr merge 43 --admin`"'
merge_reset
run_merge 2 'gh のグローバルフラグの値の置換も止める（deny）' "gh -R \"\$(gh pr merge 43 --admin)\" pr merge 42 $M"
merge_reset
run_merge 0 'gh を含まない置換は止めない' 'echo "$(git merge-base HEAD origin/production)"'
merge_reset
run_merge 0 '置換の中の gh pr view で mergeable を読むのは通す' 'sha="$(gh pr view 42 --json headRefOid,mergeable -q .headRefOid)"'
merge_reset
run_merge 0 '置換の中で merged を読むのは通す' '[ "$(gh api repos/geckou/x/pulls/42 --jq .merged)" = true ]'
merge_reset
run_merge 0 'gh pr list --state merged の置換は通す' 'echo "$(gh pr list --state merged)"'
merge_reset
run_merge 2 '二重引用の置換の中の GraphQL の --input も止める（deny）' 'out="$(gh api graphql --input m.json)"'
merge_reset
run_merge 2 '二重引用の置換の中で語を引用で割ったマージも止める（deny）' "echo \"\$(g''h pr merge 43 --admin)\""
merge_reset
run_merge 2 '完全な URL の GraphQL への --input も止める（deny）' 'gh api https://api.github.com/graphql --input m.json'
merge_reset
run_merge 2 'GHE の URL の GraphQL も止める（deny）' 'gh api https://ghe.example.com/api/graphql -F query=@m.graphql'
merge_reset
run_merge 2 'query の中のシェル変数も止める（deny）' 'gh api graphql -f query="mutation { $OP }"'
expect '-F 名前=値' '変数の渡し方を伝える'
merge_reset
run_merge 0 '単引用の query の GraphQL の変数は通す' "gh api graphql -F id=x -f query='mutation(\$id: ID!) { resolveReviewThread(input: {threadId: \$id}) { clientMutationId } }'"
merge_reset
run_merge 2 '書き込みのエンドポイントが変数なら止める（deny）' 'gh api -X PUT "$EP"'
merge_reset
run_merge 2 '書き込みのエンドポイントの最後が置換なら止める（deny）' 'gh api -X PUT "repos/geckou/x/pulls/42/$(echo merge)"'
merge_reset
run_merge 0 '変数を含むが最後が言葉のエンドポイントへの返信は通す' 'gh api "repos/geckou/x/pulls/$N/comments/1/replies" -f body=ok'
merge_reset
run_merge 0 '変数のエンドポイントの GET は通す' 'gh api "$EP"'
merge_reset
run_merge 2 '二重引用の置換で書いた gh のマージも止める（deny）' "\"\$(which gh)\" pr merge 42 $M"
merge_reset
run_merge 2 '二重引用のバッククォートで書いた gh のマージも止める（deny）' "\"\`which gh\`\" pr merge 42 $M"
merge_reset
run_merge 2 '変数の後ろに /merge を書いた書き込みも止める（deny）' 'gh api -X PUT "$P/merge" -f merge_method=squash'
merge_reset
run_merge 2 '引用を閉じてから /merge を書いた形も止める（deny）' 'gh api -X PUT "$P"/merge'
merge_reset
run_merge 0 '変数を含む読み取り（-X GET と -F）は通す' 'gh api -X GET "repos/geckou/x/pulls/$N" -F per_page=100'
merge_reset
run_merge 2 'query の { の後ろの置換も止める（deny）' 'gh api graphql -f query="mutation { merge$(echo PullRequest)(input:{pullRequestId:\"X\"}) { clientMutationId } }"'
merge_reset
run_merge 2 '引用の外の変数を挟んだ query も止める（deny）' "gh api graphql -f query='mutation { merge'\$M'(input:{pullRequestId:\"X\"}) { clientMutationId } }'"
merge_reset
run_merge 2 '変数で書いた gh からのマージの API も止める（deny）' '$GH api -X PUT repos/geckou/x/pulls/1/merge'
merge_reset
run_merge 2 '変数で書いた gh からの GraphQL のマージも止める（deny）' "\$GH api graphql -f query='mutation { mergePullRequest(input:{pullRequestId:\"X\"}) { clientMutationId } }'"
merge_reset
run_merge 2 'クエリ文字列付きの graphql への --input も止める（deny）' "gh api 'graphql?x=1' --input m.json"
merge_reset
run_merge 0 'コミットの本文の heredoc の置換は通す' "git commit -m \"\$(cat <<'MSGEOF'
fix: gh pr merge の検査を直す
MSGEOF
)\""
merge_reset
run_merge 2 '置換の後ろに単引用の mergePullRequest がある GraphQL も止める（deny）' "gh api graphql -F prId=\"\$(gh pr view 42 --json id -q .id)\" -f query='mutation(\$prId: ID!) { mergePullRequest(input: {pullRequestId: \$prId}) { clientMutationId } }'"
merge_reset
run_merge 2 '引用しない置換の後ろの mergePullRequest も止める（deny）' "gh api graphql -F prId=\$(gh pr view 42 --json id -q .id) -f query='mutation(\$prId: ID!) { mergePullRequest(input: {pullRequestId: \$prId}) { clientMutationId } }'"
merge_reset
run_merge 2 '置換の後ろに -X PUT と /merge がある形も止める（deny）' 'gh api -f sha="$(git rev-parse HEAD)" -X PUT repos/geckou/x/pulls/42/merge'
merge_reset
run_merge 2 'バッククォートの後ろに -X PUT がある形も止める（deny）' 'gh api -f sha=`git rev-parse HEAD` -X PUT repos/geckou/x/pulls/42/merge'
merge_reset
run_merge 2 'エンドポイントの置換の後ろに -X PUT がある形も止める（deny）' 'gh api "repos/geckou/x/pulls/$(gh pr view --json number -q .number)/merge" -X PUT -f merge_method=squash'
merge_reset
run_merge 2 '置換の値の後ろの --input も止める（deny）' 'gh api graphql -f x="$(date)" --input m.json'
merge_reset
run_merge 2 '前が変数の graphql への --input も止める（deny）' 'gh api "$API/graphql" --input m.json'
merge_reset
run_merge 0 '置換を本文に使う返信は通す' 'gh api repos/geckou/x/pulls/42/comments/1/replies -f body="$(cat note.md)"'
merge_reset
run_merge 0 'PR の本文の heredoc にマージのコマンドを書いても通す' "gh pr create --title 'feat: x' --body \"\$(cat <<'MSGEOF'
gh pr merge 42 --admin
MSGEOF
)\""
merge_reset
run_merge 0 'コミットの本文のバッククォートの gh pr merge は通す' "git commit -m \"\$(cat <<'MSGEOF'
fix(hooks): don't let \`gh pr merge\` through
MSGEOF
)\""
merge_reset
run_merge 0 'コミットの本文の閉じだけの括弧とバッククォートも通す' "git commit -m \"\$(cat <<'MSGEOF'
docs: merge rules

1) CI green
2) run \`gh pr merge <n> --squash\`
MSGEOF
)\""
merge_reset
run_merge 2 'コマンド名の途中の置換のマージも止める（deny）' "g\$(echo h) pr merge 12 $M"
merge_reset
run_merge 2 '置換で書いた書き込みのエンドポイントも止める（deny）' 'gh api -X PUT "$(echo repos/o/r/pulls/12/merge)"'
merge_reset
run_merge 2 '既定値の展開で書いた書き込みのエンドポイントも止める（deny）' 'gh api -X PUT "${EP:-repos/o/r/pulls/12/merge}"'
merge_reset
run_merge 0 '置換を重ねすぎた入力は読み切れないので承認を求める（ask）' "echo $(printf '$(%.0s' $(seq 600)) gh pr merge 1"
expect '読み取れませんでした' '読めなかったことを伝える'
merge_reset
run_merge 2 '引用しない heredoc の本文で閉じを見失っても、繋げたマージは止める（deny）' "gh pr comment 12 --body \"\$(cat <<EOF
CI passed on \$(git rev-parse --short HEAD). Let's merge.
EOF
)\" && gh pr merge 12 $M"
merge_reset
run_merge 2 '置換の中のコメントの it'"'"'s で閉じを見失わない（deny）' "echo \"\$(foo # it's
)\"; gh pr merge 12 $M"
merge_reset
run_merge 0 '途中が \${…} の返信は通す' 'gh api repos/{owner}/{repo}/pulls/${PR}/comments/${CID}/replies -f body="Fixed"'
merge_reset
run_merge 0 '途中が置換の再レビュー依頼は通す' 'gh api repos/o/r/pulls/$(gh pr view --json number -q .number)/requested_reviewers -f "reviewers[]=copilot-pull-request-reviewer[bot]"'
merge_reset
run_merge 2 '# のフラグメント付きのマージの API も止める（deny）' 'gh api -X PUT repos/geckou/x/pulls/12/merge#x'
merge_reset
run_merge 2 'マージキューへの enqueuePullRequest も止める（deny）' "gh api graphql -f query='mutation { enqueuePullRequest(input:{pullRequestId:\"X\"}) { clientMutationId } }'"
merge_reset
run_merge 2 'サブコマンドの位置の置換のマージも止める（deny）' "gh pr \$(echo merge) 12 $M"
merge_reset
run_merge 2 'サブコマンドの位置の変数も止める（deny）' "gh \"\$P\" merge 12 $M"
merge_reset
run_merge 2 'api の位置の置換も止める（deny）' 'gh "$(echo api)" -X PUT repos/o/r/pulls/12/merge'
merge_reset
run_merge 2 'マージの API の後ろの変数（-X PUT になりうる）も止める（deny）' 'gh api repos/o/r/pulls/12/merge $X'
merge_reset
run_merge 2 '置換のエンドポイントの後ろのマージの API も止める（deny）' 'gh api $(echo -X PUT) repos/o/r/pulls/12/merge'
merge_reset
run_merge 0 'マージ済みかを見る GET は通す' 'gh api repos/o/r/pulls/12/merge'
merge_reset
run_merge 2 '引用しない heredoc の # で始まる行の置換も読む（deny）' "gh pr create --title t --body \"\$(cat <<EOF
## Summary \$(gh pr merge 12 $M)
EOF
)\""
merge_reset
run_merge 2 ';# のコメントの ) で早く閉じない（deny）' "x=\"\$(echo a;# )
gh pr merge 12
)\""
merge_reset
run_merge 2 '引用しない heredoc の本文の # it'"'"'s で後ろのマージを見失わない（deny）' "cat <<EOF > /tmp/x
built \$(date) # it's fine
EOF
gh pr merge 1 --squash"
merge_reset
run_merge 0 'リダイレクト付きのマージ済みかの GET は通す' 'gh api "repos/o/r/pulls/$N/merge" 2>"$TMP/err" && echo merged'
merge_reset
run_merge 2 '引用しない heredoc の置換の中の \) で閉じを取り違えない（deny）' "cat <<EOF
\$(printf '%s\n' \); gh pr merge 42 --admin)
EOF"
merge_reset
run_merge 2 '値が変数の --author-email も止める（語分割で --admin になりうる・deny）' "gh pr merge 42 $M --author-email \$EMAIL"
expect '読めない書き方' '変数の値を通さない'
merge_reset
run_merge 2 '= の形の値の変数も止める（deny）' "gh pr merge 42 $M --author-email=\$EMAIL"
merge_reset
run_merge 2 'PR の指定が変数でも止める（deny）' "gh pr merge \"\$N\" $M"
merge_reset
run_merge 2 '--disable-auto があっても変数は止める（deny）' 'gh pr merge 42 --disable-auto $X'
merge_reset
run_merge 2 'ブレース展開で --admin を足す形も止める（deny）' "gh pr merge 42 $M -A {x,--admin}"
merge_reset
run_merge 2 'グロブの値も止める（deny）' "gh pr merge 42 $M -A *"
merge_reset
run_merge 0 'リダイレクトの行き先の変数は止めない' "gh pr merge 42 $M 2>\"\$TMP/err\""
merge_reset
run_merge 2 '-A に --match-head-commit を取らせて変数を PR の指定にする形も止める（deny）' "gh pr merge --squash -A --match-head-commit \$X --match-head-commit $HEAD_SHA"
merge_reset
run_merge 0 '引用しない heredoc の複数行の置換は読めないので承認を求める（ask）' "cat <<EOF
\$(echo a
gh pr merge 42 --admin)
EOF"
expect '読み取れませんでした' '読めない heredoc を伝える'
merge_reset
run_merge 0 '引用しない heredoc の行継続も承認を求める（ask）' "cat <<EOF
x \$\\
(gh pr merge 42 --admin)
EOF"
expect '読み取れませんでした' '行継続を伝える'
merge_reset
run_merge 0 '置換の中の二重引用の中の置換も承認を求める（ask）' "cat <<EOF
\$(echo \"\$(echo \")\")\"; gh pr merge 42 --admin)
EOF"
expect '読み取れませんでした' '入れ子を伝える'
merge_reset
run_merge 0 'gh を含まない heredoc の読めない置換は止めない' "cat <<EOF
\$(echo a
b)
EOF"
refute 'permissionDecision' '承認を求めない'
merge_reset
run_merge 2 '読めない heredoc があっても、ほかのマージは普段どおり止める（deny）' "cat <<EOF
x \\
y
EOF
gh pr merge 42 --admin"
merge_reset
run_merge 2 '読めない heredoc のあとの展開で書いたマージも止める（deny）' "cat <<EOF
x \\
y
EOF
G=g; \${G}h pr merge 42 --admin"
merge_reset
run_merge 2 '引用した #42 の後ろの --admin も読む（deny）' "gh pr merge --squash --match-head-commit $HEAD_SHA '#42' --admin"
expect '--admin' '--admin を見落とさない'
merge_reset
run_merge 0 "ANSI-C の \$'…' は読めないので承認を求める（ask）" "echo \$'\\'' ; g\"h\" pr merge 42 --admin ; echo \\'"
expect '読み取れませんでした' 'ANSI-C の引用を伝える'
merge_reset
run_merge 0 '置換の中の case は承認を求める（ask）' 'echo "$(case x in x) g""h pr merge 42 --admin;; esac)"'
expect '読み取れませんでした' 'case を伝える'
merge_reset
LAST_OUT=$(cd "$MERGE_REPO" && unset GH_REPO GH_HOST CLAUDE_PROJECT_DIR &&
  jq -n --arg c "gh pr merge 42 $M" '{tool_input:{command:$c}}' |
  GITHUB_ACTIONS=true PATH="$MERGE_BIN:$PATH" FAKE_MERGE_LOG=$MERGE_LOG FAKE_VIEW=$FAKE_VIEW \
    FAKE_REVIEWS=$FAKE_REVIEWS FAKE_REVIEW=$FAKE_REVIEW FAKE_REVIEW_COMMENTS=$FAKE_REVIEW_COMMENTS \
    FAKE_THREADS=$FAKE_THREADS sh "$HOOK" 2>&1)
status=$?
if [ "$status" = 2 ]; then pass=$((pass + 1)); echo 'ok   [2] GitHub Actions 上ではマージしない（条件が揃っていても deny）'
else fail=$((fail + 1)); printf 'FAIL [want 2 got %s] GitHub Actions 上のマージ\n     out: %s\n' "$status" "$LAST_OUT"; fi
expect 'GitHub Actions 上のセッション' 'Actions 上で止める理由を伝える'
merge_reset
run_merge 2 'コマンド名が置換のマージは止める（Claude が直せるので deny）' "\$(echo gh) pr merge 42 $M"
expect '読めない書き方' '置換のコマンド名を通さない'
merge_reset
run_merge 2 'バッククォートの中のマージは止める（Claude が直せるので deny）' "echo \`gh pr merge 42 --squash\`"
expect 'PR のマージを止めました' '置換の中の gh も数える'
merge_reset
run_merge 2 'timeout 越しで -R を挟むマージも止める（Claude が直せるので deny）' "timeout 60 gh -R geckou/derived-app pr merge 42 $M"
expect '読めない書き方' 'コマンドの位置にない gh を数える'
merge_reset
run_merge 2 'xargs 越しで --repo を挟むマージも止める（Claude が直せるので deny）' "echo 42 | xargs gh --repo geckou/derived-app pr merge"
expect 'PR のマージを止めました' '-R の値で数え方がずれない'
merge_reset
run_merge 2 'sh -c の中身のコメントの後ろのマージも止める（Claude が直せるので deny）' "sh -c 'true # x'; gh pr merge 42 --admin"
expect 'PR のマージを止めました' 'コメントで後ろを見落とさない'
merge_reset
run_merge 2 'eval の中身のコメントの後ろのマージも止める（Claude が直せるので deny）' "eval 'echo a # b'; gh pr merge 42 --admin"
expect 'PR のマージを止めました' 'eval でも見落とさない'
merge_reset
run_merge 2 'heredoc を含んで展開できない sh -c の中のマージも止める（Claude が直せるので deny）' "sh -c \"cat <<EOF
x
EOF
gh pr merge 42 --admin\""
expect '読めない書き方' '展開できない中身も見る'
merge_reset
run_merge 0 'コミットメッセージの本文に書いた gh pr merge では止めない' "git -C $OTHER commit -F - <<'EOF'
docs: 手順を書く

- 手順に gh pr merge の関門を足す
EOF"
refute 'PR のマージを止めました' '本文はデータとして読み飛ばす'
merge_reset
FAKE_VIEW=$(view_json release/1.0.0 'feat: 何か' '' '[{"__typename":"CheckRun","workflowName":"PR Title","name":"lint","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-12-23T01:00:00Z"},{"__typename":"CheckRun","workflowName":"PR Title","name":"lint","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-12-23T02:00:00Z"},{"__typename":"CheckRun","workflowName":"CI","name":"ci","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-12-23T01:00:00Z"}]')
run_merge 0 '同じチェックの走り直しは最新だけを見る' "gh pr merge 42 $M"
refute 'PR のマージを止めました' '古い失敗で止めない'
merge_reset
FAKE_VIEW=$(view_json release/1.0.0 'feat: 何か' '' '[{"__typename":"CheckRun","workflowName":"PR Title","name":"lint","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-12-23T01:00:00Z"},{"__typename":"CheckRun","workflowName":"PR Title","name":"lint","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-12-23T02:00:00Z"}]')
run_merge 2 '同じチェックの最新が失敗なら止める（Claude が直せるので deny）' "gh pr merge 42 $M"
expect '緑でないチェック' '最新の失敗で止める'
merge_reset
FAKE_VIEW=$(view_json release/1.0.0 'feat: 何か' '' '[{"__typename":"CheckRun","workflowName":"PR Title","name":"lint","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-12-23T01:00:00Z"},{"__typename":"CheckRun","workflowName":"PR Title","name":"lint","status":"QUEUED","conclusion":"","startedAt":"0001-01-01T00:00:00Z"}]')
run_merge 2 '走り直しが実行待ちなら、前の成功があっても止める（Claude が直せるので deny）' "gh pr merge 42 $M"
expect '緑でないチェック' '実行待ちを優先する'
merge_reset
FAKE_VIEW=$(view_json release/1.0.0 'feat: 何か' '' '[{"__typename":"CheckRun","workflowName":"CI","name":"ci","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-12-23T01:00:00Z"},{"__typename":"CheckRun","workflowName":"Branch Guard","name":"guard","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-12-23T01:00:00Z"}]')
run_merge 2 '別のチェックのうち 1 つが失敗なら止める（Claude が直せるので deny）' "gh pr merge 42 $M"
expect '緑でないチェック' '1 つでも失敗なら止める'
merge_reset
run_merge 2 'xargs 越しのマージは止める（Claude が直せるので deny）' "echo 42 | xargs gh pr merge $M"
expect 'PR のマージを止めました' '読み切れない形で通さない'
merge_reset
run_merge 2 'if の条件に置いたマージは止める（Claude が直せるので deny）' "if gh pr merge 42 $M; then echo ok; fi"
expect 'PR のマージを止めました' '後ろのコマンドで止める'
merge_reset
run_merge 2 '--admin=true も止める（Claude が直せるので deny）' "gh pr merge 42 --admin=true $M"
expect '読めない書き方' '= 形のフラグを通さない'
merge_reset
run_merge 2 '束ねた短縮フラグ（-sd）も止める（Claude が直せるので deny）' "gh pr merge 42 -sd $M"
expect '読めない書き方' '束ねた形を通さない'
merge_reset
run_merge 2 '--delete-branch=true も止める（Claude が直せるので deny）' "gh pr merge 42 --delete-branch=true $M"
expect '読めない書き方' '= 形のフラグを通さない'
merge_reset
run_merge 2 '値をくっつけた -R も止める（Claude が直せるので deny）' "gh pr merge 42 -Rsomeorg/lib $M"
expect '読めない書き方' 'くっつけた値を通さない'
merge_reset
run_merge 2 'グローバル位置の値をくっつけた -R も止める（Claude が直せるので deny）' "gh -Rsomeorg/lib pr merge 42 $M"
expect '読めない書き方' 'くっつけた値を通さない'

echo
echo '=== gh pr merge: 確かめられないときは ask ==='
merge_reset
FAKE_VIEW_GRAPHQL_403=1
run_merge 0 'GraphQL が使えない環境（リモートセッション）は ask' "gh pr merge 42 $M"
expect 'GraphQL が使えず' 'この環境では確かめられないことを伝える'
merge_reset
FAKE_VIEW_FAIL=1
run_merge 0 'GraphQL の 403 でない失敗は、環境のせいにしない' "gh pr merge 42 $M"
refute 'GraphQL が使えず' '別の理由として伝える'
expect 'PR の情報を取れませんでした' '取れなかったことを伝える（ask）'
merge_reset
FAKE_VIEW=$(view_json release/1.0.0 'feat: 何か' | jq '.state = "MERGED"')
run_merge 0 'open でない PR は ask' "gh pr merge 42 $M"
expect 'open ではありません' '状態を伝える'
merge_reset
FAKE_VIEW_FAIL=1
run_merge 0 'gh pr view が失敗したら ask' "gh pr merge 42 $M"
expect 'PR の情報を取れませんでした' '取れなかったことを伝える'
merge_reset
FAKE_API_FAIL=1
run_merge 0 'gh api が失敗したら ask' "gh pr merge 42 $M"
expect '認証アカウントを読めませんでした' '読めなかったことを伝える'
merge_reset
FAKE_API_FAIL_ON='*/reviews?*'
run_merge 0 'レビューの一覧が読めなければ ask' "gh pr merge 42 $M"
expect 'Copilot のレビューを読めませんでした' '読めなかったことを伝える'
merge_reset
FAKE_API_FAIL_ON='*/comments*'
run_merge 0 'レビューの指摘が読めなければ ask' "gh pr merge 42 $M"
expect '指摘を読めませんでした' '読めなかったことを伝える'
merge_reset
FAKE_API_FAIL_ON='graphql'
run_merge 0 'スレッドが読めなければ ask' "gh pr merge 42 $M"
expect 'スレッドを読めませんでした' '読めなかったことを伝える'
merge_reset
FAKE_THREADS='{"data":null}'
run_merge 0 'スレッドの応答が読めない形なら ask' "gh pr merge 42 $M"
expect 'スレッドを読めませんでした' '読めない応答で通さない'
merge_reset
FAKE_API_FAIL_ON='*/reviews/7'
run_merge 0 '総評が読めなければ ask' "gh pr merge 42 $M"
expect '総評を読めませんでした' '読めなかったことを伝える'
merge_reset
LAST_OUT=$(cd "$MERGE_REPO" && jq -n --arg c "gh pr merge 42 $M" '{tool_input:{command:$c}}' |
  GH_HOST= PATH="$MERGE_BIN:$PATH" GH_REPO=someorg/lib FAKE_MERGE_LOG=$MERGE_LOG FAKE_VIEW=$FAKE_VIEW sh "$HOOK" 2>&1)
gh_repo_status=$?
expect 'GH_REPO / GH_HOST が設定された環境' 'フックの環境の GH_REPO で止める'
if [ "$gh_repo_status" = 0 ]; then
  pass=$((pass + 1)); echo 'ok   [0] GH_REPO の環境は ask（exit 0）'
else
  fail=$((fail + 1)); echo "FAIL GH_REPO の環境は ask（exit 0）: got $gh_repo_status"
fi
merge_reset
FAKE_VIEW=$(view_json release/1.0.0 'feat: 何か' | jq '.commits = null')
run_merge 0 'コミットの一覧が読めなければ ask' "gh pr merge 42 $M"
expect 'コミットの一覧' '読めなかったことを伝える'
merge_reset
FAKE_VIEW=$(view_json release/1.0.0 'feat: 何か' | jq '.changedFiles = 120')
run_merge 0 '変更ファイルが取り切れていなければ ask' "gh pr merge 42 $M"
expect '変更ファイルの一覧が全部取れていません' '取り切れていないことを伝える'
merge_reset
run_merge 2 '--admin は止める（Claude が直せるので deny）' "gh pr merge 42 --admin $M"
expect 'ブランチ保護' '迂回であることを伝える'
merge_reset
run_merge 2 '--delete-branch は止める（Claude が直せるので deny）' "gh pr merge 42 -d $M"
expect 'ブランチの削除' '削除を伴うことを伝える'
merge_reset
FAKE_VIEW=$(view_json release/1.0.0 'feat: 何か' | jq '.isDraft = true')
run_merge 0 'Draft は ask' "gh pr merge 42 $M"
expect 'Draft' 'Draft であることを伝える'
merge_reset
LAST_OUT=$(cd "$OTHER" && jq -n --arg c "gh pr merge 42 $M" '{tool_input:{command:$c}}' |
  GH_REPO= GH_HOST= PATH="$MERGE_BIN:$PATH" CLAUDE_PROJECT_DIR=$MERGE_REPO FAKE_MERGE_LOG=$MERGE_LOG FAKE_VIEW=$FAKE_VIEW \
    FAKE_REVIEWS=$FAKE_REVIEWS FAKE_REVIEW=$FAKE_REVIEW FAKE_REVIEW_COMMENTS=$FAKE_REVIEW_COMMENTS \
    FAKE_THREADS=$FAKE_THREADS sh "$HOOK" 2>&1)
project_dir_status=$?
refute 'PR のマージを止めました' 'このリポジトリかどうかは CLAUDE_PROJECT_DIR の remote で決める'
if [ "$project_dir_status" = 0 ]; then
  pass=$((pass + 1)); echo 'ok   [0] CLAUDE_PROJECT_DIR の remote で通す（exit 0）'
else
  fail=$((fail + 1)); echo "FAIL CLAUDE_PROJECT_DIR の remote で通す（exit 0）: got $project_dir_status"
fi
merge_reset
git -C "$MERGE_REPO" remote remove origin
run_merge 0 'remote が無ければ ask' "gh pr merge 42 $M"
expect 'owner/repo を読めませんでした' 'remote を読めないことを伝える'
git -C "$MERGE_REPO" remote add origin https://github.com/geckou/derived-app.git


echo
echo '=== gh pr merge: jq が無い環境 ==='
# jq が無いとフック全体が何もしないが、マージだけは止める（確かめずに通さない）
NOJQ_BIN=$SANDBOX/nojq-bin
mkdir -p "$NOJQ_BIN"
for tool in cat grep; do
  ln -sf "$(command -v "$tool")" "$NOJQ_BIN/$tool"
done
nojq_run() {
  LAST_OUT=$(printf '%s' "$2" | PATH="$NOJQ_BIN" "$(command -v sh)" "$HOOK" 2>&1)
  status=$?
  if [ "$status" = "$1" ]; then
    pass=$((pass + 1)); printf 'ok   [%s] %s\n' "$status" "$3"
  else
    fail=$((fail + 1)); printf 'FAIL [want %s got %s] %s\n     out: %s\n' "$1" "$status" "$3" "$LAST_OUT"
  fi
}
nojq_run 0 '{"tool_input":{"command":"gh pr merge 42 --squash"}}' 'jq が無くてもマージは止める（ask）'
expect 'jq が無いため' '理由を伝える'
expect '"permissionDecision":"ask"' '承認を求める'
nojq_run 0 '{"tool_input":{"command":"gh api graphql -f query=\\"mutation { enablePullRequestAutoMerge(input: {}) { clientMutationId } }\\""}}' 'jq が無くても、自動マージの予約は止める（ask）'
expect '"permissionDecision":"ask"' '自動マージの予約にも承認を求める'
nojq_run 0 '{"tool_input":{"command":"gh api graphql --input m.json"}}' 'jq が無いと、中身の読めない GraphQL も止める（ask）'
expect '"permissionDecision":"ask"' 'GraphQL に承認を求める'
nojq_run 0 '{"tool_input":{"command":"gh pr \\"merge\\" 42"}}' 'jq が無くても、引用した merge は止める（ask）'
expect '"permissionDecision":"ask"' '引用した merge にも承認を求める'
nojq_run 0 '{"tool_input":{"command":"ls apps/api/src/graphql"}}' 'jq が無くても、gh api 以外の graphql の語では止めない'
refute 'permissionDecision' '承認を求めない'
nojq_run 0 '{"tool_input":{"command":"git status"}}' 'jq が無いとマージ以外は何もしない'
refute 'permissionDecision' '承認を求めない'
nojq_run 0 '{"tool_input":{"command":"git checkout -b feat/merge-gate"}}' 'jq が無くても、ブランチ名の merge では止めない'
refute 'permissionDecision' '承認を求めない'
nojq_run 0 '{"tool_input":{"command":"gh pr \\\nmerge 1"}}' 'jq が無くても、行継続を挟んだマージは止める（ask）'
expect '"permissionDecision":"ask"' '行継続でも承認を求める'

echo
echo '=== gh pr merge: gh が無い環境 ==='
NOGH_BIN=$SANDBOX/nogh-bin
mkdir -p "$NOGH_BIN"
old_ifs=$IFS
IFS=:
for dir in $PATH; do
  [ -d "$dir" ] || continue
  case $dir in ("$MERGE_BIN" | "$SANDBOX"/*) continue ;; esac
  for tool in "$dir"/*; do
    name=${tool##*/}
    [ "$name" = gh ] && continue
    [ -e "$NOGH_BIN/$name" ] || ln -s "$tool" "$NOGH_BIN/$name" 2>/dev/null
  done
done
IFS=$old_ifs
LAST_OUT=$(cd "$MERGE_REPO" && jq -n --arg c "gh pr merge 42 --squash --match-head-commit $HEAD_SHA" '{tool_input:{command:$c}}' |
  env -u GH_REPO -u GH_HOST PATH="$NOGH_BIN" sh "$HOOK" 2>&1)
nogh_status=$?
expect 'gh が無いため' 'gh が無ければ ask にする'
if [ "$nogh_status" = 0 ]; then
  pass=$((pass + 1)); echo 'ok   [0] gh が無いときは ask（exit 0）'
else
  fail=$((fail + 1)); echo "FAIL gh が無いときは ask（exit 0）: got $nogh_status"
fi

# ---- stop-pr-reminder.sh ----
#
# push 済みなのに PR が無いまま終わるのを止める（#287）。PR の有無は gh に聞くので、
# 偽の gh を PATH の先頭へ置いて応答を制御する。

PR_HOOK=$REPO/.claude/hooks/stop-pr-reminder.sh
cp "$PR_HOOK" "$NOCONFIG/"

PR_REMOTE=$SANDBOX/pr-remote.git
PR_WORK=$SANDBOX/pr-work
FAKE_BIN=$SANDBOX/fake-bin
mkdir -p "$FAKE_BIN"

cat > "$FAKE_BIN/gh" <<'FAKEGH'
#!/bin/sh
# gh pr list --head <branch> --state <open|merged> ... の代役。
# open は件数（--jq length）、merged は各 PR の headRefOid を 1 行ずつ返す
[ -n "$FAKE_GH_FAIL" ] && exit 1
# 探す先（--repo / --head）を取り違えたら、件数ではなく失敗で返して気付けるようにする
case " $* " in
  (*' --repo '*' --head '*) ;;
  (*) echo "fake gh: --repo / --head がありません: $*" >&2; exit 1 ;;
esac
[ -n "$FAKE_GH_EXPECT_HEAD" ] && case " $* " in
  (*" --head $FAKE_GH_EXPECT_HEAD "*) ;;
  (*) echo "fake gh: --head が $FAKE_GH_EXPECT_HEAD ではありません: $*" >&2; exit 1 ;;
esac
case " $* " in
  (*' --state merged '*)
    [ -n "$FAKE_GH_MERGED_FAIL" ] && exit 1
    [ -n "$FAKE_GH_MERGED_HEADS" ] && printf '%s\n' "$FAKE_GH_MERGED_HEADS"
    exit 0
    ;;
esac
printf '%s\n' "${FAKE_GH_PR_COUNT:-0}"
FAKEGH
chmod +x "$FAKE_BIN/gh"

git init -q --bare "$PR_REMOTE"
git init -q "$PR_WORK"
git -C "$PR_WORK" checkout -q -b production
echo base > "$PR_WORK/base.txt"
git -C "$PR_WORK" add base.txt
git -C "$PR_WORK" -c user.email=test@example.com -c user.name=test \
  commit -q -m 'chore: base'
git -C "$PR_WORK" remote add origin "$PR_REMOTE"
git -C "$PR_WORK" push -q -u origin production

# push は先に全部済ませてから、origin の URL を GitHub の形へ差し替える。
# フックは remote の URL から PR を探すリポジトリを決めるため、ローカルのパスの
# ままだと owner/repo を作れず、何も判定しないまま通ってしまう
git -C "$PR_WORK" checkout -q -b feat/thing
echo work > "$PR_WORK/work.txt"
git -C "$PR_WORK" add work.txt
git -C "$PR_WORK" -c user.email=test@example.com -c user.name=test \
  commit -q -m 'feat: work'
git -C "$PR_WORK" push -q -u origin feat/thing
git -C "$PR_WORK" checkout -q -b release/1.0
git -C "$PR_WORK" push -q -u origin release/1.0
git -C "$PR_WORK" checkout -q -b feat/unpushed feat/thing
git -C "$PR_WORK" checkout -q feat/thing

# run_pr <期待する終了コード> <説明> <入力 JSON> [フック本体のパス]
run_pr() {
  want=$1
  desc=$2
  input=$3
  hook=${4:-$PR_HOOK}

  LAST_OUT=$(cd "$PR_WORK" && printf '%s' "$input" |
    PATH="$FAKE_BIN:$PATH" sh "$hook" 2>&1)
  status=$?

  if [ "$status" = "$want" ]; then
    pass=$((pass + 1))
    printf 'ok   [%s] %s\n' "$status" "$desc"
  else
    fail=$((fail + 1))
    printf 'FAIL [want %s got %s] %s\n     out: %s\n' "$want" "$status" "$desc" "$LAST_OUT"
  fi
}

echo
echo '=== stop-pr-reminder: PR の無い push の検出 ==='
git -C "$PR_WORK" checkout -q production
run_pr 0 '既定ブランチでは何も言わない' '{}'

git -C "$PR_WORK" checkout -q feat/unpushed
run_pr 0 'push 前（手元のコミットだけ）ならブロックしない' '{}'

# GitHub 以外（ローカルのパス等）の remote は owner/repo を決められない
git -C "$PR_WORK" checkout -q feat/thing
run_pr 0 'remote の URL から owner/repo を決められなければ何もしない' '{}'

# GitHub 以外のホストは gh では検索できない（同名の GitHub リポジトリを
# 見に行かないこと）
git -C "$PR_WORK" remote set-url origin https://gitlab.com/example/repo.git
run_pr 0 'GitHub 以外のホストの remote では何もしない' '{}'

# GitHub Enterprise は設定したホストだけ HOST/OWNER/REPO で渡す
git -C "$PR_WORK" remote set-url origin https://ghe.example.com/example/repo.git
run_pr 0 '未設定の GitHub Enterprise ホストでは何もしない' '{}'
HOOK_PR_GITHUB_HOST=ghe.example.com
export HOOK_PR_GITHUB_HOST
run_pr 2 '設定した GitHub Enterprise ホストなら判定する' '{}'
unset HOOK_PR_GITHUB_HOST

git -C "$PR_WORK" remote set-url origin https://github.com/example/repo.git
run_pr 2 'push 済みで open な PR が無ければブロックする' '{}'

FAKE_GH_PR_COUNT=1
export FAKE_GH_PR_COUNT
run_pr 0 'open な PR があればブロックしない' '{}'
unset FAKE_GH_PR_COUNT

FAKE_GH_FAIL=1
export FAKE_GH_FAIL
run_pr 0 'gh が失敗したら何もしない（ネットワーク依存の安全側）' '{}'
unset FAKE_GH_FAIL

echo
echo '=== stop-pr-reminder: マージ済みの PR（#426）==='
# QA 修正の fix/* → release/* はマージ済みでも、既定ブランチから見ると未マージの
# コミットが残る。存在しない PR を作らせない
PR_TIP=$(git -C "$PR_WORK" rev-parse origin/feat/thing)
FAKE_GH_MERGED_HEADS=$PR_TIP
FAKE_GH_EXPECT_HEAD=feat/thing
export FAKE_GH_MERGED_HEADS FAKE_GH_EXPECT_HEAD
run_pr 0 'マージ済みの PR の先端と同じならブロックしない' '{}'

FAKE_GH_MERGED_HEADS="0000000000000000000000000000000000000000
$PR_TIP"
run_pr 0 '同じブランチの PR が複数あっても、どれかの先端と同じならブロックしない' '{}'

# マージ後にさらに push した分は、まだどの PR にも載っていない
FAKE_GH_MERGED_HEADS=0000000000000000000000000000000000000000
run_pr 2 'マージ後に追加の push があればブロックする' '{}'
expect '先端がいまのブランチと同じマージ済みの PR もありません' 'マージ済みの PR があっても止まる理由を伝える'
unset FAKE_GH_MERGED_HEADS FAKE_GH_EXPECT_HEAD

FAKE_GH_MERGED_FAIL=1
export FAKE_GH_MERGED_FAIL
run_pr 0 'マージ済みの PR を探す gh が失敗したら何もしない' '{}'
unset FAKE_GH_MERGED_FAIL

echo
echo '=== stop-pr-reminder: 1 セッションで 1 回だけブロックする ==='
run_pr 0 'フック起因の継続中は再度ブロックしない（session_id 無し）' \
  '{"stop_hook_active":true}'
run_pr 2 '他のフックが先にブロックした継続でも判定は走る' \
  '{"stop_hook_active":true,"session_id":"s-pr"}'
run_pr 0 '同じセッションで 2 回目はブロックしない（無限ループ防止）' \
  '{"stop_hook_active":true,"session_id":"s-pr"}'
rm -f "${TMPDIR:-/tmp}/claude-stop-pr-s-pr"

echo
echo '=== stop-pr-reminder: 対象外のブランチ ==='
git -C "$PR_WORK" checkout -q release/1.0
run_pr 0 'release/* は PR の流れが別なので見ない' '{}'
git -C "$PR_WORK" checkout -q feat/thing

echo
echo '=== stop-pr-reminder: config.sh が無くても既定値で動く ==='
run_pr 2 '既定の remote / ブランチで判定する' '{}' "$NOCONFIG/stop-pr-reminder.sh"

echo
echo '=== stop-pr-reminder: 設定で既定ブランチを差し替えられる ==='
HOOK_PR_BASE_BRANCH=feat/thing
export HOOK_PR_BASE_BRANCH
run_pr 0 '差し替えた既定ブランチと同じなら見ない' '{}'
unset HOOK_PR_BASE_BRANCH
echo
echo '=== グローバルオプションと短縮フラグの束（#354）==='

# 許可リストに無いグローバルオプションが 1 つ残るだけで、後続の判定が
# `git <サブコマンド>` の形に一致せず全て素通りしていた（fail-open）。
# 判定できない形は通さない
run 2 '知らないグローバルオプションは判定不能として止める' \
  'git --future-option commit -m "wip"' feat/existing
expect 'グローバルオプション' '何が原因かを伝える'

run 2 '知らないグローバルオプションの push も止める' \
  'git --future-option push --force origin production'

# 一覧へ足したぶんは、剥がしたうえで通常どおり検査する
run 2 '-p を挟んでもコミットメッセージ規約を検証する' \
  'git -p commit -m "wip"' feat/existing
run 0 '-p を挟んでも規約どおりなら通す' \
  'git -p commit -m "feat: x"' feat/existing
run 2 '-p を挟んでも production への push を止める' \
  'git -p push --force origin production'
run 2 '--config-env での husky 迂回も止める' \
  'git --config-env=core.hooksPath=HP commit -m "feat: x"' feat/existing

# 値を取るオプションを一覧に足したら、-c を探す走査でも同じ扱いにする。
# 片方だけだと走査が値のところで止まり、その後ろの -c を見落とす
run 2 '値を空白で渡すグローバルオプションの後ろの -c も見る' \
  'git --attr-source HEAD -c core.hooksPath=HP commit -m "feat: x"' feat/existing
run 2 '同じく git config での永続設定も見る' \
  'git --attr-source HEAD config core.hooksPath /dev/null' feat/existing
run 0 '無関係な -c は止めない' \
  'git -c user.name=x commit -m "feat: x"' feat/existing

# 短縮フラグは束ねて書ける。単独トークンの -b / -c しか見ていないと、
# ブランチ命名・分岐元の検査が外れる
run 2 'checkout -qb でも命名規則を検査する' 'git checkout -qb badname'
expect 'ブランチ命名規則違反' '命名規則として伝える'
run 2 'switch -qc でも命名規則を検査する' 'git switch -qc badname'
run 2 'checkout -qB でも命名規則を検査する' 'git checkout -qB badname'
run 2 'worktree add -qb でも命名規則を検査する' \
  'git worktree add -qb badname ../p'
run 2 'checkout -qb の分岐元も検査する' \
  'git checkout -qb feat/x release/1.0.0'
expect '分岐元' '分岐元の違反として伝える'
run 0 '束ねた形でも、規約どおりなら通す' 'git checkout -qb feat/x'

# 値を連結した短縮フラグ（`-bfoo`）も実 git で有効なブランチ作成。
# 束を 1 文字ずつに割るだけだと `-b -f -o -o` になり、ブランチ名が消える
run 2 'checkout -bfoo（値の連結）でも命名規則を検査する' 'git checkout -bfoo'
expect 'foo' '連結した値をブランチ名として取り出す'
run 2 'switch -cbadname でも命名規則を検査する' 'git switch -cbadname'
expect 'badname' 'switch でも名前を取り出す'
run 2 'worktree add -bbadname でも命名規則を検査する' \
  'git worktree add -bbadname ../p'

# 束のままだと checkout が「既存ブランチへの切り替え」に見え、
# 同じコマンド内の commit が production への直接コミットとして弾かれていた
run 0 '束ねた checkout のあとの commit を、作成したブランチ宛てと見る' \
  'git checkout -qb feat/x && git commit --allow-empty -m "feat: x"'
run 0 '値を連結した checkout でも同じ' \
  'git checkout -bfeat/x && git commit --allow-empty -m "feat: x"'

# サブコマンドを取らない情報表示は、判定不能の網に掛けない。
# 許可リストが実質の互換性契約になるので、8 種類すべてを見る
for informational in --version -v --help -h --exec-path --html-path --man-path --info-path; do
  run 0 "git ${informational} は通す" "git ${informational}"
done
run 0 'git --list-cmds=<group> も通す' 'git --list-cmds=main'

echo
echo '=== commit -m の値のあとに続くコマンド・フラグを検査から落とさない（#390）==='

# 複数行の -m と commit -m の heredoc は、値を閉じる引用符が最終行に来る。
# 行ごとに引用の状態を初期化していたため、閉じクォートが剥がされ、後続のコマンド
# 全体がメッセージの値として検査から消えていた（Claude Code の標準のコミット形）
HEREDOC_COMMIT="git commit -m \"\$(cat <<'EOF'
feat: x
EOF
)\""

run 2 'heredoc のコミットに ; で続けた production への push を止める' \
  "$HEREDOC_COMMIT; git push origin production" feat/existing
run 2 'heredoc のコミットに && で続けた production への push を止める' \
  "$HEREDOC_COMMIT && git push origin production" feat/existing
run 2 'heredoc のコミットのあとの命名違反のブランチ作成を止める' \
  "$HEREDOC_COMMIT && git checkout -b bad_name" feat/existing
run 2 'heredoc を閉じたあとの -n を止める' \
  "$HEREDOC_COMMIT -n" feat/existing
run 2 'heredoc を閉じたあとの --no-verify を止める' \
  "$HEREDOC_COMMIT --no-verify" feat/existing
run 2 'heredoc を閉じた行のコメントの次の行も検査する' \
  "$HEREDOC_COMMIT # 説明
git push origin production" feat/existing
run 2 '複数行の -m に続けた force push を止める' \
  'git commit -m "feat: x

body" && git push --no-verify --force origin production' feat/existing
run 2 '複数行の -m を閉じたあとの束ねた -an を止める' \
  'git commit -m "feat: x

body" -an' feat/existing
run 2 '本文に閉じない引用符があっても、後続の push を止める' \
  "git commit -m \"\$(cat <<'EOF'
feat: x

- say \"hi here
EOF
)\"; git push origin production" feat/existing

# 置換を引用の中から切り出すと、commit のセグメントに開いたままの引用符が残り、
# 置換の中身（と後続）が値として飲み込まれていた
run 2 '-m の値の中の $( ) に書いた production への push を止める' \
  'git commit -m "feat: x $(git push origin production)"' feat/existing
run 2 '-m の値の中のバッククォートに書いた production への push を止める' \
  'git commit -m "feat: x `git push origin production`"' feat/existing

# 直したことで、通るべき形を止めていない
run 0 'heredoc のコミットはそのまま通す' \
  "$HEREDOC_COMMIT" feat/existing
run 0 'heredoc のコミットに続けた作業ブランチへの push を通す' \
  "$HEREDOC_COMMIT && git push origin feat/existing" feat/existing
run 0 '複数行の -m に続けた作業ブランチへの push を通す' \
  'git commit -m "feat: x

body" && git push origin feat/existing' feat/existing
run 0 '本文の行頭に -n と書いただけのコミットを通す' \
  'git commit -m "feat: x

-n は使わない
--no-verify も使わない"' feat/existing
run 0 '本文にアポストロフィがあっても通す' \
  "git commit -m \"feat: x

- it's fine\"" feat/existing
run 0 '値の中の git でない置換は通す' \
  'git commit -m "feat: $(date +%F) の更新"' feat/existing
run 0 '値の中の git の置換は、規約どおりなら通す' \
  'git commit -m "feat: x $(git rev-parse --short HEAD)"' feat/existing
run 2 '値の中に git の置換があっても件名の規約は検証する' \
  'git commit -m "wip $(git rev-parse HEAD)"' feat/existing

# 引用の中の置換を切り出しても、外側のセグメントは切らない。置換より後ろが
# git を含まない別のセグメントになると、フラグもブランチ名も検査から落ちる
run 2 '置換を含む値を閉じたあとの --no-verify を止める' \
  'git commit -m "feat: x $(git rev-parse --short HEAD)" --no-verify' feat/existing
run 2 '置換を含む値を閉じたあとの -n を止める' \
  'git commit -m "feat: x $(git rev-parse --short HEAD)" -n' feat/existing
run 2 '置換を含む値を閉じたあとの束ねた -an を止める' \
  'git commit -m "feat: x $(git rev-parse --short HEAD)" -an' feat/existing
run 2 'バッククォートの置換を含む値のあとの -n を止める' \
  'git commit -m "feat: x `git rev-parse --short HEAD`" -n' feat/existing
run 2 '置換で書いた push 先のあとの --no-verify を止める' \
  'git push origin "$(git branch --show-current)" --no-verify' feat/existing
run 2 '置換で書いたリモートのあとの production を止める' \
  'git push "$(git remote)" production' feat/existing
run 2 '置換に続けて書いたブランチ名も命名規則で検証する' \
  'git checkout -b "$(git rev-parse --short HEAD)_bad"' feat/existing
run 2 '置換だけのブランチ名は検証できないので止める' \
  'git switch -c "$(git rev-parse --short HEAD)"' feat/existing
run 0 '件名の途中に git の置換があっても、規約どおりなら通す' \
  'git commit -m "feat: $(git rev-parse --short HEAD) を更新"' feat/existing
run 0 '置換で書いた作業ブランチへの push を通す' \
  'git commit -m "feat: x" && git push -u origin "$(git branch --show-current)"' feat/existing

# 引用の状態を行をまたいで持ち越すので、読みがシェルとずれると次の行まで
# 「値の続き」になる。入れ子の引用符と ANSI-C クォートを閉じとして数えない
run 2 '置換の中の引用符で読みがずれても、次の行の commit -n を止める' \
  "git commit -m \"feat: \$(echo \"it's\")\"
git commit -n -m \"feat: y\"" feat/existing
run 2 'ANSI-C クォートの値のあとの行の束ねた -an を止める' \
  "git commit -m \$'feat: it\\'s'
git commit -an -m 'feat: y'" feat/existing
run 2 'commit 以外の ANSI-C クォートの値のあとの行も同じ' \
  "git push origin feat/existing -o \$'it\\'s'
git commit -an -m \"feat: y\"" feat/existing
run 2 'パラメータ展開の中の引用符で読みがずれても、次の行の commit -n を止める' \
  "git commit -m \"feat: \${MSG:-\"it's default\"}\"
git commit -n -m \"feat: y\"" feat/existing

# 前段の引用の読みがずれると、&& や | の後ろが commit と同じ行に残る。
# 後ろのコマンドの -n を commit の -n として数えない
run 0 '入れ子の引用符を含む commit に続けた git log -n を通す' \
  "git commit -m \"feat: \$(echo \"it's\")\" && git log -n 3" feat/existing
run 0 '入れ子の引用符を含む commit をパイプした head -n を通す' \
  "git commit -m \"feat: \$(echo \"it's\")\" | head -n 3" feat/existing
run 0 'ANSI-C クォートの commit に続けた push -n（dry-run）を通す' \
  "git commit -m \$'feat: it\\'s' ; git push -n origin feat/existing" feat/existing
run 0 'ANSI-C クォートの commit の行末コメントの -n を通す' \
  "git commit -m \$'feat: it\\'s' # comment -n" feat/existing
run 2 '同じ形でも commit 自身の -n は止める' \
  "git commit -m \"feat: \$(echo \"it's\")\" -n && git log -n 3" feat/existing
run 2 '同じ形のあとに続けた 2 個目の commit -n も止める' \
  "git commit -m \"feat: \$(echo \"it's\")\" && git commit -n -m \"feat: y\"" feat/existing
run 0 '値の中に書いた区切り文字と -n は数えない' \
  'git commit -m "feat: a; b && c | d -n"' feat/existing
run 0 '区切りを空白なしで書いた後続の -n も数えない（;）' \
  "git commit -m \"feat: \$(echo \"it's\")\";git log -n 3" feat/existing
run 0 '区切りを空白なしで書いた後続の -n も数えない（&&）' \
  "git commit -m \"feat: \$(echo \"it's\")\"&&git log -n 3" feat/existing
run 0 '区切りを空白なしで書いた後続の -n も数えない（|）' \
  "git commit -m \"feat: \$(echo \"it's\")\"|head -n 3" feat/existing
run 2 '括弧で包んだ後続の commit -n を止める' \
  "git commit -m \"feat: \$(echo \"it's\")\" && (git commit -n -m \"feat: y\")" feat/existing
run 2 '置換で包んだ後続の commit -n を止める' \
  "git commit -m \"feat: \$(echo \"it's\")\" && \$(git commit -n -m \"feat: y\")" feat/existing
run 2 'リダイレクトの & は区切りとして数えない' \
  'git commit -m "feat: x" -n &>/dev/null' feat/existing
run 2 '2>&1 のあとのパイプより前の -n を止める' \
  'git commit -n -m "feat: x" 2>&1 | cat' feat/existing

echo
echo '=== 行末の # コメントはコマンドの引数として読まない（#298）==='

# コメント中の語が refspec・フラグ・分岐元として読まれ、誤った理由で止まっていた。
# .claude/rules/git.md「Git ブランチ運用」のスニペット自体が行末コメントを使っている
run 0 'コメント中の production を push 先と読まない' \
  'git push origin feat/existing # not to production' feat/existing
run 0 'コメント中の -n を commit -n と読まない' \
  "git commit -m 'feat: x' # commit without -n" feat/existing
run 0 'コメントの # を分岐元と読まない' \
  'git checkout production && git pull && git checkout -b feat/new # 作業ブランチ'
run 0 'コメントだけの行を挟んでも通す' \
  "# まずコミットする
git commit -m 'feat: x'" feat/existing

# クォートの中と語の途中の # はコメントではない
run 0 'クォート内の # はメッセージとして扱う' \
  "git commit -m 'fix: #12 を直す'" feat/existing
run 2 'クォート内の # より後ろも件名として検証する' \
  'git commit -m "wip #12 feat: x"' feat/existing
run 2 '語の途中の # はコメントにしない' \
  'git checkout -b wip#12'

# コメントを落とすことで、実行されるコマンドまで落としてはいけない
run 2 'コメントより前の production への push は止める' \
  'git push origin production # 例外'
run 2 'コメントは改行で終わる（次の行の push は止める）' \
  'echo start # ここから
git push origin production'
run 2 'コメントの前の --no-verify は止める' \
  "git commit --no-verify -m 'feat: x' # 急ぎ" feat/existing
run 2 'sh -c の中のコメントは引用の中で終わる' \
  "sh -c 'echo a # b'; git push origin production"
run 2 'eval の中のコメントも引用の中で終わる' \
  'eval "echo a # b" && git push origin production'
run 2 'バッククォートの中のコメントは閉じで終わる' \
  'echo `echo a # b` && git push origin production'

# 直前の生の文字が空白でも、語の先頭とは限らない。次の # をコメントとして落とすと、
# シェルが実行する続きのコマンドが検査から丸ごと消える
run 2 'エスケープされた空白のあとの # はコメントにしない' \
  "echo a\\ #; git commit -n -m 'wip'" feat/existing
run 2 'エスケープされた空白のあとの # より後ろの force push を止める' \
  'echo a\ # ; git push --force origin production' feat/existing
run 2 '${ } の中の # はコメントにしない（:=）' \
  ': ${x:= #}; git push --no-verify origin production' feat/existing
run 2 '${ } の中の # はコメントにしない（:-）' \
  'echo ${a:- #b}; git push origin production' feat/existing
run 2 '${ } の中の # はコメントにしない（置換）' \
  'echo ${a/ #/x}; git push origin production' feat/existing
run 2 '行継続の直後の # はコメントにしない' \
  'echo a\
#b; git commit --no-verify -m wip' feat/existing
run 2 '置換の中のエスケープされた空白のあとの # はコメントにしない' \
  'echo $(echo a\ #b; git push origin production)' feat/existing
run 2 '${ } の外の } を閉じとして数えない' \
  'echo a}b ${y:= #} && git push origin production' feat/existing
run 2 '行頭側に } があっても ${ } の中の # はコメントにしない' \
  "echo } \${x:= #}; git commit -n -m 'feat: x'" feat/existing
run 2 '(( )) の中の # はコメントにしない' \
  "(( 1 #2 )); git commit -n -m 'feat: x'" feat/existing
run 0 '${ } を閉じたあとの # はコメントとして読む' \
  'echo ${a:-b} # not to production
git push origin feat/existing' feat/existing

echo
echo '=== commit -m "$(cat <<EOF …)" の本文中の git で止めない（#299）==='

# 本文の行に空白区切りの git があると、$( … ) が「git を実行する置換」として
# 切り出され、-m の値が空になって規約違反と判定されていた
run 0 '本文にコマンド例を書いたコミットを通す' \
  "git commit -m \"\$(cat <<'EOF'
feat: x

- 実行例: git commit -n を止めた
EOF
)\"" feat/existing
run 0 '本文に括弧と git が混ざっていても通す' \
  "git commit -m \"\$(cat <<'EOF'
fix: 判定を直す

- 置換の形 ( git push origin production ) を説明する
EOF
)\"" feat/existing
run 2 '本文にコマンド例があっても件名の規約は検証する' \
  "git commit -m \"\$(cat <<'EOF'
wip

- 実行例: git commit -n を止めた
EOF
)\"" feat/existing
run 2 '本文にコマンド例があっても production への直接コミットは止める' \
  "git commit -m \"\$(cat <<'EOF'
feat: x

- 実行例: git commit -n を止めた
EOF
)\""

# 本物のコマンド置換は引き続き検査する
run 2 '置換の中の commit -n も検査する' \
  'git commit -m "feat: $(git commit -n -m wip)"' feat/existing
run 0 '読み出すだけの置換は通す' \
  'git commit -m "feat: x $(git rev-parse --short HEAD)"' feat/existing
echo
echo '=== commit 用のフラグ検査（-F / -t）は commit のセグメントだけを見る（#301）==='

# 他のサブコマンドの同名フラグ（git grep -F / git checkout -t）に反応していた
run 0 '後続の git grep -F をメッセージファイルの指定と読まない' \
  "git commit -m 'feat: x' && git grep -F TODO" feat/existing
run 0 '先行する git checkout -t を commit の --template と読まない' \
  "git checkout -t -b feat/new origin/production && git commit --allow-empty -m 'feat: x'"
run 0 'メッセージの値の中の -F / -t はフラグではない' \
  "git commit -m 'docs: -F nothere.txt と -t の扱いを書く'" feat/existing
run 0 'heredoc の本文に書いた -t / -F でも止めない' \
  "git commit -F - <<'EOF'
feat: x

- git commit -t と git commit -F nothere.txt の扱いを説明する
EOF" feat/existing

# -F の相対パスは、その commit が動くディレクトリを基準に見る
mkdir -p "$SESSION/sub"
echo 'feat: サブディレクトリのメッセージ' > "$SESSION/sub/msg.txt"
echo 'wip' > "$SESSION/sub/bad.txt"
echo 'feat: ルートのメッセージ' > "$SESSION/rootmsg.txt"
run 0 'cd 先にあるメッセージファイルを読む' \
  'cd sub && git commit -F msg.txt' feat/existing
run 0 'git -C 先にあるメッセージファイルを読む' \
  'git -C sub commit -F msg.txt' feat/existing
run 0 '--file= の形でも cd 先を基準にする' \
  'cd sub && git commit --file=msg.txt' feat/existing
run 2 'cd 先のファイルが規約違反なら止める' \
  'cd sub && git commit -F bad.txt' feat/existing
expect 'コミットメッセージ規約違反' '規約違反として伝える'
run 2 'cd 先に無いファイルは読めないものとして止める' \
  'cd sub && git commit -F rootmsg.txt' feat/existing
expect '読めない' '読めないことを伝える'
run 0 'cd しなければルートのファイルを読む' \
  'git commit -F rootmsg.txt' feat/existing
run 0 '絶対パスは cd に関係なく読む' \
  "cd sub && git commit -F $SESSION/rootmsg.txt" feat/existing

# commit に付いた -t / -F は引き続き検査する
run 2 'git commit -t は止める' 'git commit -t template.txt' feat/existing
expect '--template' 'テンプレートであることを伝える'
run 2 'git commit --template= も止める' \
  'git commit --template=template.txt' feat/existing
run 2 '読めないファイルの -F は止める' \
  'git commit -F nothere.txt' feat/existing
expect '読めない' '読めないことを伝える'
run 2 '束ねた -aF でも読めないファイルは止める' \
  'git commit -aF nothere.txt' feat/existing
run 2 '2 つ目の commit の -F も検査する' \
  "git commit -m 'feat: x' && git commit -F nothere.txt" feat/existing
run 2 '他のコマンドのあとの commit -t も止める' \
  'git grep -F TODO; git commit -t template.txt' feat/existing
rm -rf "$SESSION/sub" "$SESSION/rootmsg.txt"

echo
echo '=== pushd / popd の追跡と、設定を注入できない GIT_CONFIG_*（#315）==='

# pushd は cd と同じく実行ディレクトリを変える。追跡しないと、別リポジトリへの
# commit にこのリポジトリの規約を当ててしまう
run 0 'pushd で別リポジトリへ移動してから commit' \
  "pushd $OTHER && git commit -m 'wip'; popd"
run 0 'pushd のリダイレクト付きでも追跡する' \
  "pushd $OTHER > /dev/null && git commit -m 'wip' && popd > /dev/null"
run 0 'pushd のパスに空白がある' \
  "pushd \"$SPACED\" && git commit -m 'なにか'"
run 0 'サブシェル内の pushd' "(pushd $OTHER && git commit -m 'wip')"
run 0 '引数なしの pushd は先頭と入れ替える（別リポジトリへ戻る）' \
  "cd $OTHER && pushd $SESSION && pushd && git commit -m 'wip'"

# popd で戻ってきたあと・追跡できない形は、引き続き検査する
run 2 'popd で戻ったあとの production 直コミット' \
  "pushd $OTHER && git status && popd && git commit -m 'feat: x'"
run 2 'popd のリダイレクト付きでも戻ったと判定する' \
  "pushd $OTHER >/dev/null; git status; popd >/dev/null 2>&1; git commit -m 'feat: x'"
run 2 'pushd でセッションのリポジトリへ入ってからの commit' \
  "cd $OTHER && pushd $SESSION && git commit -m 'feat: x'"
run 2 'サブシェルの pushd は親スコープへ漏らさない' \
  "(pushd $OTHER && git status) && git commit -m 'feat: x'"
run 2 'サブシェルを抜けたら pushd のスタックも戻る' \
  "pushd $OTHER && (popd) && popd && git commit -m 'feat: x'"
run 2 'スタックが空の popd では移動しない' \
  "popd; git commit -m 'feat: x'"
run 2 '引数なしの pushd で戻ってきたあとも検査する' \
  "pushd $OTHER && pushd && git commit -m 'feat: x'"
run 2 '解決できないパスへの pushd は安全側（検査対象に残す）' \
  'pushd "$OTHER_REPO" && git commit -m "なにか"'
run 2 'pushd -n（移動しない）は安全側' \
  "pushd -n $OTHER && git commit -m 'feat: x'"
run 2 'pushd +N（回転）は安全側' \
  "pushd $OTHER && pushd +1 && git commit -m 'feat: x'"
run 2 'popd +N のあとは安全側' \
  "pushd $OTHER && popd +0; git commit -m 'feat: x'"

# グローバル・システム設定の読み先を変えるだけの変数は、リポジトリローカルの
# core.hooksPath を上書きできない。設定を注入できる変数だけを止める
run 0 'GIT_CONFIG_NOSYSTEM は husky の迂回ではない' \
  "GIT_CONFIG_NOSYSTEM=1 git commit -m 'feat: x'" feat/existing
run 0 'GIT_CONFIG_GLOBAL も対象外' \
  "GIT_CONFIG_GLOBAL=/dev/null git commit -m 'feat: x'" feat/existing
run 0 'GIT_CONFIG_SYSTEM も対象外' \
  "GIT_CONFIG_SYSTEM=/dev/null git commit -m 'feat: x'" feat/existing
run 0 'export GIT_CONFIG_NOSYSTEM も対象外' \
  "export GIT_CONFIG_NOSYSTEM=1; git commit -m 'feat: x'" feat/existing
run 2 '対象外の変数を前置きしても規約は検証する' \
  "GIT_CONFIG_NOSYSTEM=1 git commit -m 'wip'" feat/existing
run 2 'GIT_CONFIG_COUNT での注入は引き続き止める' \
  "GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null git commit -m 'feat: x'" \
  feat/existing
expect 'husky の無効化は禁止' '迂回として伝える'
run 2 'GIT_CONFIG_PARAMETERS での注入も引き続き止める' \
  "GIT_CONFIG_PARAMETERS=\"'core.hooksPath=/dev/null'\" git commit -m 'feat: x'" \
  feat/existing
run 2 'export GIT_CONFIG_COUNT も引き続き止める' \
  "export GIT_CONFIG_COUNT=1; git commit -m 'feat: x'" feat/existing

echo
echo '=== production へ切り替えてから分岐する形の分岐元（#387）==='

# && の直後で改行しても、シェル上は && で繋がっている
run 0 '&& の直後で改行した形も production 起点と見る' \
  'git checkout production &&
git checkout -b feat/new1' feat/existing
run 0 '&& と改行で 3 行に分けた形' \
  'git checkout production &&
  git pull &&
  git checkout -b feat/new1' feat/existing

# `checkout <branch> --`（後ろが空）と switch は切り替え。復元として読み飛ばすと、
# その前の production への切り替えが分岐元として残る
run 2 'checkout <branch> -- は切り替えとして数える' \
  'git checkout production && git checkout feat/other -- && git checkout -b feat/new1' feat/existing
run 2 'switch <branch> -- も切り替えとして数える' \
  'git checkout production && git switch feat/other -- && git switch -c feat/new1' feat/existing
run 2 'checkout production <file> は切り替えとして数えない' \
  'git checkout production README.md && git checkout -b feat/b' feat/existing
run 2 'checkout - の行き先は分岐元にしない' \
  'git checkout production && git checkout - && git checkout -b feat/b' feat/existing
run 0 'checkout -b <名前> <起点> は復元と読まない' \
  'git checkout production && git checkout -b feat/b production' feat/existing

# パスの復元はブランチを切り替えない
run 2 'checkout production -- <file> は切り替えとして数えない' \
  'git checkout -q production -- README.md && git checkout -b feat/b' feat/existing
run 2 'checkout -p production は切り替えとして数えない' \
  'git checkout -p production && git checkout -b feat/b' feat/existing

# checkout と production の間にフラグを挟むと、分岐元が production と判定されず、
# 実行時点の HEAD（別の作業ブランチ）から切ったものとして拒否されていた
run 0 'checkout -q production のあとの分岐を production 起点と見る' \
  'git checkout -q production && git checkout -b fix/b' feat/existing
run 0 'switch --quiet production のあとの switch -c' \
  'git switch --quiet production && git switch -c feat/b' feat/existing
run 0 'フラグ・pull・束ねた -qb を挟んでも同じ' \
  'git checkout -f production && git pull && git checkout -qb feat/b' feat/existing
run 0 'git branch <名前> で切る形でも同じ' \
  'git checkout -q production && git branch feat/b' feat/existing
run 0 'フラグ無しの形は従来どおり通す' \
  'git checkout production && git pull && git checkout -b feat/b' feat/existing

# production へ切り替えたと言えない形は、現在ブランチを分岐元として止める
run 2 '別のブランチへ切り替えてからの分岐は止める' \
  'git checkout -q feat/other && git checkout -b feat/b' feat/existing
expect '分岐元' '分岐元の違反として伝える'
run 2 '分岐元を明示していれば、そちらを見る' \
  'git checkout -q production && git checkout -b feat/b release/1.0.0' feat/existing
run 2 '; で区切った形は切り替えの成功を前提にしない' \
  'git checkout -q production ; git checkout -b feat/b' feat/existing
run 2 '|| で繋いだ形も前提にしない' \
  'git checkout production || git checkout -b feat/b' feat/existing
run 2 '分岐より後ろの checkout production は分岐元ではない' \
  'git checkout -b feat/b && git checkout production' feat/existing
run 2 'production のあとに別のブランチへ移っていれば止める' \
  'git checkout production && git checkout -q feat/other && git checkout -b feat/b' feat/existing


# ---- scripts/check-shell-compat.mjs ----
#
# bash 3.2（macOS の /bin/sh）で構文解析できない書き方の検出そのものを検証する。
# 検出できないと、フックが手元だけで丸ごと動かなくなる壊れ方が CI をすり抜ける。

if command -v node >/dev/null 2>&1; then
  # 経路ごとに別ディレクトリへ置く。1 つのディレクトリにまとめると、
  # 片方の検出が壊れてももう片方で終了コードが 1 になり、テストが通ってしまう。
  # ディレクトリ名に空白を入れるのは、URL.pathname のままだと開けないため
  COMPAT_BARE="$SANDBOX/compat bare"
  COMPAT_QUOTED="$SANDBOX/compat quoted"
  COMPAT_OK="$SANDBOX/compat ok"
  mkdir -p "$COMPAT_BARE" "$COMPAT_QUOTED" "$COMPAT_OK"

  # 素の case（パターンが ( で開かれていない）を置換の中に置く
  printf 'x=$(case $y in a) echo 1 ;; esac)\n' > "$COMPAT_BARE/bare.sh"
  # 二重引用符の中の置換も見る（$( ) は引用の中でも評価される）
  printf 'x="$(case $y in b) echo 1 ;; esac)"\n' > "$COMPAT_QUOTED/in-quotes.sh"
  # ヘッダーを改行で折る形（case "$y" / in）も POSIX で有効な case
  COMPAT_MULTILINE="$SANDBOX/compat multiline"
  mkdir -p "$COMPAT_MULTILINE"
  printf 'x=$(case "$y"\nin\n  a) echo 1 ;;\nesac)\n' > "$COMPAT_MULTILINE/multiline.sh"
  printf 'x=$(case $y in (a) echo 1 ;; esac)\n' > "$COMPAT_OK/ok.sh"
  printf 'w=$(case "$y"\nin\n  (a) echo 1 ;;\nesac)\n' >> "$COMPAT_OK/ok.sh"
  # 単一引用符の中は展開されないので、置換としては読まない
  printf "awk 'case) { }'\n" >> "$COMPAT_OK/ok.sh"
  # 引数として渡すだけの case / esac は予約語ではない（sh -n が通る形）
  printf "value=\$(printf '%%s' case)\nz=\$(printf '%%s' esac)\n" >> "$COMPAT_OK/ok.sh"

  # run_compat <期待する終了コード> <説明> <検査対象のディレクトリ>...
  run_compat() {
    want=$1
    desc=$2
    shift 2

    LAST_OUT=$(node "$REPO/scripts/check-shell-compat.mjs" "$@" 2>&1)
    status=$?

    if [ "$status" = "$want" ]; then
      pass=$((pass + 1))
      printf 'ok   [%s] %s\n' "$status" "$desc"
    else
      fail=$((fail + 1))
      printf 'FAIL [want %s got %s] %s\n     out: %s\n' "$want" "$status" "$desc" "$LAST_OUT"
    fi
  }

  echo
  echo '=== check-shell-compat: bash 3.2 で落ちる書き方の検出 ==='
  run_compat 1 '置換の中の素の case を検出する' "$COMPAT_BARE"
  run_compat 1 '二重引用符の中の置換でも検出する' "$COMPAT_QUOTED"
  run_compat 1 'ヘッダーを改行で折った case も見る' "$COMPAT_MULTILINE"
  run_compat 0 'パターンを ( で開いていれば通す（空白を含むパスでも動く）' "$COMPAT_OK"
  # 検査が厳しすぎると、正しいスクリプトで CI が落ちる
  run_compat 0 '引数の case / esac では誤検出しない' "$COMPAT_OK"
  run_compat 0 'フック本体は通る' "$REPO/.claude/hooks"

  echo
  echo '=== check-shell-compat: 検査対象・サブシェル・heredoc（#362）==='

  # サブシェルで開く置換。case と esac の数は合う（サブシェルの括弧が帳尻を合わせる）が、
  # bash 3.2 ではパターンの ) で置換が切れて構文エラーになる
  COMPAT_SUBSHELL="$SANDBOX/compat subshell"
  COMPAT_SUBSHELL_TIGHT="$SANDBOX/compat subshell tight"
  mkdir -p "$COMPAT_SUBSHELL" "$COMPAT_SUBSHELL_TIGHT"
  printf 'v=$( (case "$x" in\n  a) echo one ;;\nesac) )\n' > "$COMPAT_SUBSHELL/subshell.sh"
  # 空白を入れない $(( も、閉じが )) でなければ算術展開ではなく置換
  printf 'v=$((case "$x" in\n  a) echo one ;;\nesac) )\n' > "$COMPAT_SUBSHELL_TIGHT/tight.sh"
  run_compat 1 'サブシェルで開く置換の中の素の case を検出する' "$COMPAT_SUBSHELL"
  expect 'subshell.sh:2' 'パターンの行を指す'
  run_compat 1 '$(( で始まる置換（算術展開ではない）でも検出する' "$COMPAT_SUBSHELL_TIGHT"

  # 通る形: パターンを ( で開いたサブシェル、算術展開、引用した heredoc の本文
  COMPAT_OK2="$SANDBOX/compat ok2"
  mkdir -p "$COMPAT_OK2"
  {
    printf 'v=$( (case "$x" in\n  (a) echo one ;;\nesac) )\n'
    printf 'n=$(( (1 + 2) * 3 ))\nm=$((n << 2))\n'
    # 区切り語を引用した heredoc の本文はシェルが解釈しない
    printf "cat <<'EOT'\nv=\$(case \"\$x\" in a) echo one ;; esac)\nEOT\n"
    printf 'cat <<"EOT"\nv=$(case "$x" in b) echo one ;; esac)\nEOT\n'
    printf 'cat <<\\EOT\nv=$(case "$x" in c) echo one ;; esac)\nEOT\n'
    printf "cat <<-'EOT'\n\tv=\$(case \"\$x\" in d) echo one ;; esac)\n\tEOT\n"
    # 本文の引用符が後続の読み方を狂わせないこと（閉じていない引用符を置く）
    printf "cat <<'EOT'\nit's \"unbalanced\nEOT\nok=\$(case \$y in (e) echo 1 ;; esac)\n"
  } > "$COMPAT_OK2/ok.sh"
  run_compat 0 '引用した heredoc の本文・算術展開・( で開いたサブシェルは通す' "$COMPAT_OK2"

  # 読み飛ばすのは本文だけ。heredoc の行の残りと、本文の後ろは引き続き検査する
  COMPAT_AFTER="$SANDBOX/compat after heredoc"
  COMPAT_SAMELINE="$SANDBOX/compat heredoc line"
  COMPAT_UNQUOTED="$SANDBOX/compat unquoted heredoc"
  mkdir -p "$COMPAT_AFTER" "$COMPAT_SAMELINE" "$COMPAT_UNQUOTED"
  printf "cat <<'EOT'\nbody\nEOT\nx=\$(case \$y in a) echo 1 ;; esac)\n" > "$COMPAT_AFTER/after.sh"
  run_compat 1 'heredoc の後ろの素の case は検出する' "$COMPAT_AFTER"
  expect 'after.sh:4' 'heredoc の後ろの行を指す'
  printf "cat <<'EOT' > \"\$(case \$y in a) echo 1 ;; esac)\"\nbody\nEOT\n" > "$COMPAT_SAMELINE/line.sh"
  run_compat 1 'heredoc と同じ行の素の case は検出する' "$COMPAT_SAMELINE"
  # 区切り語を引用しない heredoc の本文は展開される（= 中の $( ) が実行される）
  printf 'cat <<EOT\n$(case $y in a) echo 1 ;; esac)\nEOT\n' > "$COMPAT_UNQUOTED/unquoted.sh"
  run_compat 1 '引用しない heredoc の本文の置換は検出する' "$COMPAT_UNQUOTED"

  # 複数のディレクトリを渡せる。1 つでも落ちれば失敗
  run_compat 1 '複数ディレクトリのどれかに問題があれば落ちる' "$COMPAT_OK" "$COMPAT_BARE"
  expect 'bare.sh' '問題のあるファイルを指す'
  run_compat 0 '複数ディレクトリが全て通れば通る' "$COMPAT_OK" "$COMPAT_OK2"

  # 引数で渡したディレクトリが無いのは指定の誤り。スタックトレースではなく理由を出す
  run_compat 1 '存在しないディレクトリを渡したら理由を出して落ちる' "$SANDBOX/compat missing"
  expect '検査対象のディレクトリがありません' '理由を伝える'
  refute 'ENOENT' '未捕捉の例外にしない'

  # 既定の対象は「スクリプトの位置から見た .claude/hooks/ と scripts/」。
  # 層を外した最小構成では .claude/hooks/ が無いことがあるので、無ければ飛ばす
  COMPAT_PROJECT="$SANDBOX/compat project"
  mkdir -p "$COMPAT_PROJECT/scripts"
  cp "$REPO/scripts/check-shell-compat.mjs" "$COMPAT_PROJECT/scripts/"
  printf 'x=$(case $y in (a) echo 1 ;; esac)\n' > "$COMPAT_PROJECT/scripts/ok.sh"

  # run_compat_default <期待する終了コード> <説明>: 引数なし（既定の対象）で実行する
  run_compat_default() {
    want=$1
    desc=$2

    LAST_OUT=$(node "$COMPAT_PROJECT/scripts/check-shell-compat.mjs" 2>&1)
    status=$?

    if [ "$status" = "$want" ]; then
      pass=$((pass + 1))
      printf 'ok   [%s] %s\n' "$status" "$desc"
    else
      fail=$((fail + 1))
      printf 'FAIL [want %s got %s] %s\n     out: %s\n' "$want" "$status" "$desc" "$LAST_OUT"
    fi
  }

  run_compat_default 0 '.claude/hooks/ が無い構成でも落ちない'
  expect 'スキップ' '飛ばしたことを伝える'
  refute 'ENOENT' '未捕捉の例外にしない'
  printf 'x=$(case $y in a) echo 1 ;; esac)\n' > "$COMPAT_PROJECT/scripts/bare.sh"
  run_compat_default 1 '既定で scripts/ も検査する'
  expect 'bare.sh' 'scripts/ のファイルを指す'
  rm -f "$COMPAT_PROJECT/scripts/bare.sh"
  mkdir -p "$COMPAT_PROJECT/.claude/hooks"
  printf 'x=$(case $y in a) echo 1 ;; esac)\n' > "$COMPAT_PROJECT/.claude/hooks/hook.sh"
  run_compat_default 1 '既定で .claude/hooks/ も検査する'
  expect 'hook.sh' 'フックのファイルを指す'
  run_compat 0 'このリポジトリの scripts/ は通る' "$REPO/scripts"
else
  echo 'node が無いため check-shell-compat の検証をスキップします'
fi

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
