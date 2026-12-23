#!/usr/bin/env sh
# PreToolUse (Bash) フック: .claude/rules/git.md「Git ブランチ運用」の規約を
# 実行前に検証する。
#
# 機械的に白黒つく違反は deny（exit 2 でブロック。Claude が自力で直して再実行できる）、
# 例外がありうる操作は ask（ユーザーに承認を求める）で扱う。

input=$(cat)

# jq が無いとコマンドを読めないので、フック全体が何もしない。ただし PR のマージだけは
# 確かめずに通すと取り返しがつかないので、マージらしい語があればユーザーの承認を求める
# （確かめられないものは ask。理由の文は固定なので jq を使わずに出す）
if ! command -v jq >/dev/null 2>&1; then
  if printf '%s' "$input" | grep -Eq 'pr([[:space:]]|\\|\\n|\\t|\\"|'"'"')+merge|pulls/[^/"]*/merge|auto_merge|mergePullRequest|enablePullRequestAutoMerge|enqueuePullRequest|gh[[:space:]].*api.*graphql'; then
    printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask","permissionDecisionReason":"PR のマージを止めました: jq が無いため、条件（リリースでないこと・CI・Copilot のレビュー）を確かめられません。マージしてよいかはユーザーが決めます（.claude/rules/merge-flow.md）。"}}'
    exit 0
  fi
  exit 0
fi

cmd=$(printf '%s' "$input" | jq -r '.tool_input.command // empty')

[ -z "$cmd" ] && exit 0

# 元のコマンド文字列。heredoc の本文は下の処理で落とすため、
# `git commit -F -` の件名を取り出すときだけこちらを見る
raw_cmd=$cmd

DOC='詳細は .claude/rules/git.md「Git ブランチ運用」/ .claude/docs/git-workflow.md を参照。'

deny() {
  printf '%s\n%s\n' "$1" "$DOC" >&2
  exit 2
}

ask() {
  jq -n --arg r "$1
$DOC" '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"ask",permissionDecisionReason:$r}}'
  exit 0
}

# heredoc の本文は、他のプログラムへ渡されるデータ（ファイルの中身、スクリプト、
# ドキュメント）であって実行される git コマンドではないため、検査対象から外す。
# ここを見てしまうと、コマンド例を含むドキュメントやスクリプトを書けなくなる。
# 例外は 2 つ:
#   - commit -m "$(cat <<'EOF' ...)" -> 本文はコミットメッセージそのものなので検査する
#   - sh / bash <<'EOF' ...          -> 本文は実際に実行されるので検査する
# マージの検出が読み切れなかったとき、承認を求めるかは手を加える前のコマンドで決める
# （下の前処理は heredoc の本文の多くを落とす）
raw_cmd=$cmd
cmd=$(printf '%s' "$cmd" | awk '
  BEGIN { SQ = sprintf("%c", 39); DQ = sprintf("%c", 34); MSG = sprintf("%c", 2); BS = sprintf("%c", 92); UNR = sprintf("%c", 5) }

  # line の位置 i のシングルクォートが ANSI-C クォート（$'"'"'…'"'"'）を開くか。
  # 直前の $ がエスケープされておらず、$$ の 2 文字目でもないこと（後段の ansi_open と同じ規則）
  function ansi_at(line, i,   k, nb, bs) {
    bs = sprintf("%c", 92)
    if (i < 2 || substr(line, i - 1, 1) != "$") return 0
    nb = 0; k = i - 2
    while (k >= 1 && substr(line, k, 1) == bs) { nb++; k-- }
    if (nb % 2 == 1) return 0
    if (nb == 0 && i > 2 && substr(line, i - 2, 1) == "$") return 0
    return 1
  }

  # line の位置 p の直前までを読んだときの引用の状態。""（引用の外）、SQ、DQ、
  # "A"（ANSI-C クォート）、"#"（コメントの中）のいずれか。
  # 文字列やコメントとして書いた `git commit -m $(cat <<EOF` を heredoc の開始と
  # 取らないために使う（#404）
  function quote_state_at(line, p,   i, ch, state, bs) {
    bs = sprintf("%c", 92)
    state = ""
    for (i = 1; i < p; i++) {
      ch = substr(line, i, 1)
      if (ch == bs && state != SQ) { i++; continue }
      if (state != "") { if (ch == state || (state == "A" && ch == SQ)) state = ""; continue }
      if (ch == SQ) { state = ansi_at(line, i) ? "A" : SQ; continue }
      if (ch == DQ) { state = DQ; continue }
      if (ch == "#" && (i == 1 || substr(line, i - 1, 1) ~ /[ \t;&|(]/)) return "#"
    }
    return state
  }

  # 行の中から heredoc の開始を探し、マーカー名を返す（無ければ空）。
  # クォートの中・コメントの中の << は開始ではない。ここを見分けないと、
  # `echo "see <<EOF"` の 1 行で以降のコマンドが丸ごと検査から落ちる
  function heredoc_marker(line,   i, ch, state, rest, m, re, re_bs, bs) {
    bs = sprintf("%c", 92)
    re = "^<<-?[[:space:]]*[" DQ SQ "]?[A-Za-z_][A-Za-z_0-9]*[" DQ SQ "]?"
    # <<\EOF もシェルは「引用したマーカー」として扱う（本文を展開しない）
    re_bs = "^<<-?[[:space:]]*" bs bs "[A-Za-z_][A-Za-z_0-9]*"
    state = ""
    for (i = 1; i <= length(line); i++) {
      ch = substr(line, i, 1)
      # シングルクォートの中を除き、バックスラッシュは次の 1 文字を打ち消す。
      # 見落とすと `echo "see \" <<EOF"` の \" を閉じクォートと誤読し、
      # 引用の中の <<EOF を heredoc の開始として扱ってしまう
      if (ch == bs && state != SQ) { i++; continue }
      if (state != "") { if (ch == state || (state == "A" && ch == SQ)) state = ""; continue }
      if (ch == SQ || ch == DQ) { state = (ch == SQ && ansi_at(line, i)) ? "A" : ch; continue }
      if (ch == "#" && (i == 1 || substr(line, i - 1, 1) ~ /[ \t]/)) return ""
      if (ch != "<" || substr(line, i + 1, 1) != "<") continue
      # <<<"x"（here-string）は heredoc ではない
      if (substr(line, i + 2, 1) == "<") { i += 2; continue }
      rest = substr(line, i)
      if (match(rest, re_bs)) {
        m = substr(rest, RSTART, RLENGTH)
        tab_ok = (substr(m, 1, 3) == "<<-")
        sub(/^<<-?[[:space:]]*/, "", m)
        last_marker_quoted = 1
        return substr(m, 2)
      }
      if (match(rest, re)) {
        m = substr(rest, RSTART, RLENGTH)
        tab_ok = (substr(m, 1, 3) == "<<-")
        sub(/^<<-?[[:space:]]*/, "", m)
        # マーカーを引用しない heredoc は本文が展開される（= 中の $( ) が実行される）
        last_marker_quoted = (substr(m, 1, 1) == DQ || substr(m, 1, 1) == SQ)
        gsub(DQ, "", m); gsub(SQ, "", m)
        return m
      }
      i++
    }
    return ""
  }

  # 行の中の置換（$( … ) / ` … `）だけを、1 つずつ別の行に出す。閉じが無ければ行末まで
  # 行の中で読み切れない形（閉じない置換・行継続・置換の中の二重引用の中の置換・置換の中の
  # コメント）は、置換が次の行へ続くかもしれない。読めない印（UNR）の行を出し、後段で承認を求める
  function print_substs(line,   i, k, ch, depth, q) {
    if (line ~ /\\$/) print UNR
    for (i = 1; i <= length(line); i++) {
      ch = substr(line, i, 1)
      # \ の後ろの 1 文字は、置換の始まりでも終わりでもない（\$( / \) / \`）
      if (ch == BS) { i++; continue }
      if (ch == "`") {
        for (k = i + 1; k <= length(line); k++) {
          if (substr(line, k, 1) == BS) { k++; continue }
          if (substr(line, k, 1) == "`") break
        }
        if (k > length(line)) { k = length(line); print UNR }
        print substr(line, i, k - i + 1)
        i = k; continue
      }
      if (ch != "$" || substr(line, i + 1, 1) != "(") continue
      depth = 0; q = ""
      for (k = i + 1; k <= length(line); k++) {
        ch = substr(line, k, 1)
        if (ch == BS && q != SQ) { k++; continue }
        if (q == DQ && ((ch == "$" && substr(line, k + 1, 1) == "(") || ch == "`")) print UNR
        if (q != "") { if (ch == q) q = ""; continue }
        if (ch == SQ || ch == DQ) q = ch
        else if (ch == "#" && substr(line, k - 1, 1) ~ /[ \t;&|(]/) print UNR
        else if (ch == "(") depth++
        else if (ch == ")") { depth--; if (depth == 0) break }
      }
      if (k > length(line)) { k = length(line); print UNR }
      if (substr(line, i, k - i + 1) ~ /(^|[ \t;(])case[ \t]/) print UNR
      print substr(line, i, k - i + 1)
      i = k
    }
  }

  # heredoc を受け取るコマンド部分（`<<` の直前の区切りから後ろ）を返す。
  # `git commit -m x; eval "$(cat <<EOF …)"` の本文をコミットメッセージと
  # 取り違えないための絞り込み
  # 区切りは「引用の外」のものだけを見る。引用の中の ; まで区切りとして扱うと、
  # `git commit -m '"'"'fix: a; b'"'"' -F - <<EOF` の owner から git commit が消え、
  # 本文がまたコマンドとして検査されてしまう
  function heredoc_owner(line,   i, ch, state, bs, cut, n) {
    bs = sprintf("%c", 92)
    state = ""
    cut = 0
    n = length(line)
    for (i = 1; i <= n; i++) {
      ch = substr(line, i, 1)
      if (ch == bs && state != SQ) { i++; continue }
      if (state != "") { if (ch == state || (state == "A" && ch == SQ)) state = ""; continue }
      if (ch == SQ || ch == DQ) { state = (ch == SQ && ansi_at(line, i)) ? "A" : ch; continue }
      if (ch == ";" || ch == "&" || ch == "|") { cut = i; continue }
      if (ch == "<" && substr(line, i + 1, 1) == "<")
        return substr(line, cut + 1, i - cut - 1)
    }
    return substr(line, cut + 1)
  }

  # heredoc の `<<` より後ろ（パイプでシェルへ流す形を見るため）
  function heredoc_tail(line,   p) {
    p = index(line, "<<")
    return (p == 0) ? "" : substr(line, p)
  }

  # 終了マーカー行が実在するときだけ heredoc として扱う。終端の無い heredoc は
  # シェルでも構文エラーなので、実在しなければそれは heredoc ではない
  function has_terminator(from, mark, tabok,   j, l) {
    for (j = from; j <= total; j++) {
      l = lines[j]
      if (tabok) sub(/^\t+/, "", l)
      if (l == mark) return 1
    }
    return 0
  }

  # from から終端 mark の手前までの本文に、シェルが実行する形（$( / バッククォート /
  # 行末の \ による行継続）があるか。あれば本文はデータとして扱えない
  function body_executes(from, mark, tabok,   j, l, bs) {
    bs = sprintf("%c", 92)
    for (j = from; j <= total; j++) {
      l = lines[j]
      if (tabok) sub(/^\t+/, "", l)
      if (l == mark) return 0
      if (index(lines[j], "$(") > 0 || index(lines[j], "`") > 0 ||
          substr(lines[j], length(lines[j]), 1) == bs) return 1
    }
    return 0
  }

  { lines[NR] = $0; total = NR }

  END {
    in_body = 0
    for (i = 1; i <= total; i++) {
      if (in_body) {
        line = lines[i]
        # <<- 形式は終了マーカー行の先頭タブを許容する
        if (tab_ok) sub(/^\t+/, "", line)
        if (line == marker) {
          in_body = 0
          # メッセージ本文の終端は、値の閉じ（EOF に続く )" ）まで含めて
          # 後段が読むため残す
          if (msg_body) print lines[i]
          msg_body = 0
          continue
        }
        # コミットメッセージの本文は「メッセージとして」検査する。ここに残す行は
        # データであってコマンドではないので、印を付けてセグメント分割から外す。
        # 付けないと本文に書いた `git commit -n` のようなコマンド例が実行として
        # 読まれ、フックの修正を説明するコミットが自分自身に弾かれる
        if (msg_body) { print MSG line; continue }
        # マーカーが無クォートなら本文の $( ) / ` ` はシェルが実行する。
        # 実行される行は検査対象に残す（データとして渡る他の行は落とす）
        # 本文のほかの部分（# やアポストロフィ）はデータなので、置換の部分だけを 1 行ずつ残す。
        # 行ごと残すと、後段が本文の # をコメント、アポストロフィを引用の始まりと読み違える
        if (!marker_quoted && (index(line, "$(") > 0 || index(line, "`") > 0 || line ~ /\\$/))
          print_substs(line)
        continue
      }

      print lines[i]

      # 例外は 2 つ:
      #   - commit -m "$(cat <<EOF ...)" -> 本文はコミットメッセージなので検査する
      #   - sh / bash <<EOF ...          -> 本文は実際に実行されるので検査する
      #
      # heredoc の受け手（`<<` の直前の引用外の区切りから後ろ）だけを見て決める。
      # 行のどこかに現れた語で判定すると、`echo '"'"'git commit'"'"'; sh <<EOF` の
      # シェル本文がメッセージ扱いになったり、逆に `git commit -F - <<EOF # bash` の
      # コメントの語でメッセージが本文扱いを外れたりする
      owner = heredoc_owner(lines[i])
      tail = heredoc_tail(lines[i])

      # シェルへ渡る heredoc を先に見る（実行される本文をデータとして扱わない）。
      # `cat <<EOF | sh` のように後ろでシェルへ流す形も実行される
      if (owner ~ /(^|[[:space:]|;&(])[^[:space:];&|(]*(sh|bash|zsh|dash|ksh)([[:space:]]|$)/ ||
          tail ~ /\|[[:space:]]*[^[:space:];&|(]*(sh|bash|zsh|dash|ksh)([[:space:]]|$)/) continue
      # eval / source / . も本文をそのまま実行する（`eval "$(cat <<EOF …)"`）
      if (owner ~ /(^|[[:space:]|;&(])(eval|source|\.)([[:space:]]|$)/) continue

      # git commit は引用の外・コメントの外に書かれたものだけを見る。
      # `echo "git commit -m \$(cat <<EOF"` の次の行は実行される（#404）
      commit_at = match(lines[i], /git[[:space:]]+commit/) ? RSTART : 0
      if (owner ~ /git[[:space:]]+commit/ && commit_at > 0 &&
          quote_state_at(lines[i], commit_at) == "" &&
          owner ~ /(^|[[:space:]])(-[A-Za-z]*[mF]|-[A-Za-z]*F-|--m[a-z]*|--fil[a-z]*)([[:space:]]|=|$)/) {
        # -F- は -F - を詰めて書いた形（#393）。外すと本文がコマンドとして読まれ、
        # 本文の引用符で後続の行（git push …）が引用の中に飲み込まれる
        # マーカーを引用した heredoc（<<'"'"'EOF'"'"'）の本文はシェルが展開しない。
        # メッセージとして残しつつ、コマンドとしては読まないよう印を付ける。
        # 無クォートの本文は実際に展開・実行されるので今までどおり素のまま残す
        candidate = heredoc_marker(lines[i])
        # -m "$(cat <<EOF …)" の << は二重引用符の中にあるが、置換の中なので
        # heredoc として効く。引用の中を飛ばす heredoc_marker では拾えないため、
        # 置換の開始から先を改めて見る
        # $( が引用の外か、ダブルクォートの中にあるときだけ（シングルクォートや
        # コメントの中の $( は置換ではない）
        sp = index(lines[i], "$(")
        st = (sp > 0) ? quote_state_at(lines[i], sp) : "#"
        if (candidate == "" && sp > 0 && (st == "" || st == DQ))
          candidate = heredoc_marker(substr(lines[i], sp + 2))
        # マーカーを引用しない本文も、シェルが実行する形（$( / バッククォート /
        # 行継続）がどこにも無ければ、展開されるのは変数だけでデータと同じ。印を付けて
        # メッセージとして扱う。付けないと本文の it'"'"'s を引用の開始と読み、後続の
        # コマンド（&& sh -c …）を見失う（#404）。実行する形があれば、その行が
        # 置換の続きかどうかを行単位では決められないので、従来どおり全行を素のまま残す
        if (candidate != "" && has_terminator(i + 1, candidate, tab_ok) &&
            (last_marker_quoted || !body_executes(i + 1, candidate, tab_ok))) {
          marker = candidate
          marker_quoted = last_marker_quoted
          msg_body = 1
          in_body = 1
        }
        continue
      }
      # メッセージの受け取り方が無い commit（`git commit` を含むだけの行を含む）は、
      # heredoc の本文をデータとしては扱わない。今までどおり素のまま残して検査する
      if (lines[i] ~ /git[[:space:]]+commit/) continue

      candidate = heredoc_marker(lines[i])
      # `gh pr create --body "$(cat <<EOF …)"` のように、引用の中の置換に書いた
      # heredoc も本文はデータ。拾わないと本文の引用符・バッククォート・括弧を
      # コマンドの一部として読み、後続のコマンドを見失う（#393）
      # `$(` から `<<` までに ) や " があれば、その << は置換の外（引用の中の文字列）
      sp = index(lines[i], "$(")
      st = (sp > 0) ? quote_state_at(lines[i], sp) : "#"
      if (candidate == "" && sp > 0 && (st == "" || st == DQ)) {
        after = substr(lines[i], sp + 2)
        if (index(after, "<<") > 0 &&
            substr(after, 1, index(after, "<<") - 1) !~ /[)"]/)
          candidate = heredoc_marker(after)
      }
      if (candidate != "" && has_terminator(i + 1, candidate, tab_ok)) {
        marker = candidate
        marker_quoted = last_marker_quoted
        in_body = 1
      }
    }
  }
')
# sh -c "…" / bash -c '…' / eval "…" の中身は実際に実行される。1 トークンのまま
# だと検査に当たらないので、引用を剥がしてサブシェル ( … ) として展開する。
# 外側が引用されている場合（コミットメッセージ中の言及）は展開しない
unwrap_pass() {
  awk '
    BEGIN {
      sq = sprintf("%c", 39); dq = sprintf("%c", 34); bs = sprintf("%c", 92)
      # 展開した中身の終わりの印。中身の末尾が `# コメント` のとき、後段の
      # コメント読み飛ばしが行末まで進むと、同じ行に続く本物のコマンド
      # （`sh -c '"'"'echo a # b'"'"'; git push origin production` の push）まで
      # 落としてしまう。コメントは引用の中で終わるので、その位置を伝える（#298）
      eoc = sprintf("%c", 3)
      # 前段の awk（heredoc の本文を扱うもの）がコミットメッセージの本文の行頭に
      # 付ける印。後段のセグメント分割と cmd_flags も同じ印を使う
      msg = sprintf("%c", 2)
      bt = sprintf("%c", 96)
      # 置換の出力をコマンドとして実行する形の置き換え先（後段の after_git が
      # __subst__ を判定不能として扱う）
      subst_value_u = "__subst__"
    }

    # 位置 pos と同じ行で、pos の時点で (( が開いているか。算術式の中の # は基数の
    # 指定（`(( 16#ff ))`）で、コメントではない。閉じた (( )) の後ろの # はコメント
    # （後段のセグメント分割の in_arith と同じ）
    function in_arith(text, pos,    k, l, o, c) {
      k = pos - 1
      while (k >= 1 && substr(text, k, 1) != "\n") k--
      l = substr(text, k + 1, pos - k - 1)
      o = gsub(/\(\(/, "", l); c = gsub(/\)\)/, "", l)
      return o > c
    }

    # text の位置 i の # が語の先頭に来ているか（= コメントの開始になりうるか）。
    # 直前が空白・改行・区切り（; & | (）で、それがエスケープされていないこと。
    # 行継続（\ + 改行）の直後は、継続の手前が語の区切りかどうかで決まる
    # （`a \<改行># x` はコメント、`a\<改行>#x` は a#x という 1 語）。
    # バックスラッシュは数えて偶奇で見る（`a\\ #` の空白はエスケープされていない）
    function hash_at_word_start(text, i,    p, k, nb) {
      if (i == 1) return 1
      p = substr(text, i - 1, 1)
      nb = 0; k = i - 2
      while (k >= 1 && substr(text, k, 1) == bs) { nb++; k-- }
      if (p == "\n" && nb % 2 == 1)
        return (k < 1 || substr(text, k, 1) ~ /[ \t\n;&|(]/)
      if (p !~ /[ \t\n;&|(]/) return 0
      return (nb % 2 == 0)
    }

    # 直前までの文字列 t の末尾の $ が、次のシングルクォートと組んで ANSI-C クォート
    # （$'"'"'…'"'"'）を開くか。$ がエスケープされている（\$'"'"'）とき、$$（PID）の 2 文字目の
    # とき、$ が前の $ に続くときは開かない（普通のシングルクォート）
    function ansi_open(t,    k, nb) {
      k = length(t)
      if (substr(t, k, 1) != "$") return 0
      nb = 0
      while (k - 1 - nb >= 1 && substr(t, k - 1 - nb, 1) == bs) nb++
      if (nb % 2 == 1) return 0
      if (nb == 0 && k > 1 && substr(t, k - 1, 1) == "$") return 0
      return 1
    }

    # text の位置 start から始まる $( … ) の中身の閉じ ) の位置（無ければ 0）。
    # 中の引用・入れ子の置換・バッククォートを追う（セグメント分割の subst_end と同じ読み方）
    function paren_end(text, start,    j, k, d, c, q2, len) {
      d = 1; q2 = ""; len = length(text)
      for (j = start; j <= len; j++) {
        c = substr(text, j, 1)
        if (q2 == sq) { if (c == sq) q2 = ""; continue }
        if (c == bs) { j++; continue }
        if (c == "$" && substr(text, j + 1, 1) == "(") {
          k = paren_end(text, j + 2); if (k == 0) return 0; j = k; continue
        }
        if (c == bt) { k = bt_end(text, j + 1); if (k == 0) return 0; j = k; continue }
        if (q2 == dq) { if (c == dq) q2 = ""; continue }
        if (c == sq || c == dq) { q2 = c; continue }
        # 語の先頭の # から行末まではコメント。中の引用符や ) を数えない
        if (c == "#" && (j == start || substr(text, j - 1, 1) ~ /[ \t\n;&|(]/)) {
          while (j <= len && substr(text, j, 1) != "\n") j++
          continue
        }
        if (c == "(") d++
        else if (c == ")") { d--; if (d == 0) return j }
      }
      return 0
    }
    # text の引用（シングル・ダブル）が閉じているか。バックスラッシュのエスケープと、
    # 語の先頭の # から行末までのコメントを読み飛ばす。sh -c の中身がシェルとして
    # 構文上閉じているかの判定に使う
    function quotes_closed(text,    j, c, q2, len) {
      q2 = ""; len = length(text)
      for (j = 1; j <= len; j++) {
        c = substr(text, j, 1)
        if (q2 == sq) { if (c == sq) q2 = ""; continue }
        if (c == bs) { j++; continue }
        if (q2 == "A") { if (c == sq) q2 = ""; continue }
        if (q2 == dq) { if (c == dq) q2 = ""; continue }
        if (c == sq) { q2 = ansi_open(substr(text, 1, j - 1)) ? "A" : sq; continue }
        if (c == dq) { q2 = dq; continue }
        if (c == "#" && (j == 1 || substr(text, j - 1, 1) ~ /[ \t\n;&|(]/)) {
          while (j <= len && substr(text, j, 1) != "\n") j++
        }
      }
      return q2 == ""
    }

    # text の位置 start から始まるバッククォートの置換の閉じの位置（無ければ 0）
    function bt_end(text, start,    j, c) {
      for (j = start; j <= length(text); j++) {
        c = substr(text, j, 1)
        if (c == bs) { j++; continue }
        if (c == bt) return j
      }
      return 0
    }

    # ANSI-C クォート（ドル記号 + 引用符）の中の空白のエスケープを元に戻す。
    # 戻さないと git\x20push のような書き方が 1 トークンのままで検査に当たらない
    function decode(text) {
      gsub(/\\x20|\\040|\\t|\\n/, " ", text)
      return text
    }
    { all = all $0 "\n" }

    END {
      # 引用と置換の状態は行をまたいで持ち越す（後段のセグメント分割と同じ読み方）。
      # 行ごとに戻すと、`echo "$(echo a<改行>)" && sh -c '"'"'git push …'"'"'` の 2 行目の
      # `)"` の " を新しい引用の開始と読み、後ろの sh -c が展開されない（#402）
      line = substr(all, 1, length(all) - 1); out = ""; state = ""; n = length(line); i = 1
      # ダブルクォートの中の $( … ) の中はコマンドなので、引用の外として読む。
      # 読まないと `echo "$(sh -c "git push …")"` の sh -c が展開されない（#400）。
      # sd は入れ子の深さ、pd[sd] はその置換の中で開いている括弧の数
      sd = 0; pb = 0; btd = 0
      while (i <= n) {
        ch = substr(line, i, 1)
        # 前段が印を付けたコミットメッセージの本文の行はデータ。行末まで素通しし、
        # 引用の状態を変えない（本文の it'"'"'s などで状態がずれないように）
        if (ch == msg && (i == 1 || substr(line, i - 1, 1) == "\n")) {
          j = index(substr(line, i), "\n")
          if (j == 0) { out = out substr(line, i); break }
          out = out substr(line, i, j); i += j; continue
        }
        # バックスラッシュは次の 1 文字を打ち消す（シングルクォートの中を除く）
        if (ch == bs && state != sq) {
          out = out ch substr(line, i + 1, 1); i += 2; continue
        }
        # バッククォートの置換。中はコマンドとして読み（中の sh -c も展開する）、
        # 閉じは中の引用の状態によらず次のバッククォート（シェルと同じ）。
        # 閉じで入る前の状態へ戻す。中の引用符（`echo "a`）を持ち越すと、状態を
        # 行をまたいで持ち越す分、次の行の sh -c が展開されなくなる
        if (btd && ch == bt) { state = bt_state; btd = 0; out = out ch; i++; continue }
        if (!btd && ch == bt && state != sq && state != "A") { bt_state = state; btd = 1; state = ""; out = out ch; i++; continue }
        if (state == dq && ch == "$" && substr(line, i + 1, 1) == "(") {
          out = out "$("; sd++; pd[sd] = 0; state = ""; i += 2; continue
        }
        if (state == "" && sd > 0) {
          if (ch == "(") pd[sd]++
          else if (ch == ")") {
            if (pd[sd] > 0) pd[sd]--
            else { sd--; state = dq; out = out ch; i++; continue }
          }
        }
        # A は ANSI-C クォート（$'"'"'…'"'"'）。中の \'"'"' は閉じではない（上のバックスラッシュの
        # 分岐で読み飛ばす）。シングルクォートとして読むと、`$'"'"'it\'"'"'s'"'"'` の閉じを
        # 開きと読み、後ろの sh -c が展開されない（#404）
        if (state != "") {
          out = out ch
          if (ch == state || (state == "A" && ch == sq)) state = ""
          i++; continue
        }
        # ${ … } の中の # はコメントではない（`${x:- #}`）。開いている数を数える
        if (ch == "$" && substr(line, i + 1, 1) == "{") { pb++; out = out "${"; i += 2; continue }
        if (ch == "}" && pb > 0) pb--
        # 引用の外で語の先頭に来た # から行末まではコメント。状態を変えずに素通しする。
        # 状態を行をまたいで持ち越すので、読まないと `# don'"'"'t push` の '"'"' を引用の
        # 開始と読み、次の行の sh -c が展開されない（#402）。
        # 判定は後段のセグメント分割（# の分岐）と揃える: 直前が空白か改行で、
        # その空白がエスケープされておらず、${ } と (( )) の中ではない
        if (ch == "#" && pb == 0 && hash_at_word_start(line, i) && !in_arith(line, i)) {
          j = i
          while (j <= n && substr(line, j, 1) != "\n" && substr(line, j, 1) != eoc) j++
          out = out substr(line, i, j - i); i = j; continue
        }
        if (ch == sq || ch == dq) {
          # -lc / -cx のようにフラグを束ねた形、ANSI-C クォート形式、
          # /bin/sh のようなパス付きの呼び出しも同じ扱いにする
          # 照合するのは out の末尾だけ。out はコマンド全体に伸びるので、全体を
          # 照合すると行の多いコマンドで処理時間が二乗で増える
          tail_out = (length(out) > 200) ? substr(out, length(out) - 199) : out
          is_shell = (tail_out ~ /(^|[[:space:];&|(])[^[:space:];&|(]*(sh|bash|zsh|dash|ksh)[[:space:]]+-[A-Za-z]*c[A-Za-z]*[[:space:]]+\$?$/)
          if (is_shell || tail_out ~ /(^|[[:space:];&|(])eval[[:space:]]+\$?$/) {
            # sh -c / eval の中身は複数行でもそのまま展開する（中の各行がコマンドとして
            # 実行される。#404 / #406）。ただし複数行の中身に heredoc がある形
            # （eval "$(cat <<EOF …)"）は展開せず、中身を読めないものとして後段の
            # 「確認を求める」に任せる
            # ダブルクォートの中身は \ の次の 1 文字を読み飛ばし、\" \\ \$ \` は
            # 戻してから展開する（シェルが中身を渡すときと同じ）。\" を閉じと読むと、
            # 後ろの引用がずれて後続のコマンドを見失う
            j = i + 1; inner = ""; bare = ""
            while (j <= n && substr(line, j, 1) != ch) {
              c2 = substr(line, j, 1)
              # ダブルクォートの中の $( … ) とバッククォートは、閉じまでを丸ごと中身に
              # 足す。中に書いた " を中身の閉じと読むと、展開する範囲と後ろの引用が
              # ずれて、後続の sh -c を見失う（#406）。置換の中の引用符は、下の
              # 「対になっているか」の数えから外す（bare に入れない）
              if (ch == dq && ((c2 == "$" && substr(line, j + 1, 1) == "(") || c2 == bt)) {
                e = (c2 == bt) ? bt_end(line, j + 1) : paren_end(line, j + 2)
                # ダブルクォートの中のバッククォートでは、シェルは \" を " に戻してから
                # 実行する（$( … ) の中は戻さない）
                if (e > 0) {
                  span = substr(line, j, e - j + 1)
                  if (c2 == bt) gsub(/\\"/, dq, span)
                  inner = inner span; j = e + 1; continue
                }
              }
              if (ch == dq && c2 == bs && j < n) {
                c3 = substr(line, j + 1, 1)
                inner = inner ((c3 == dq || c3 == bs || c3 == "$" || c3 == bt) ? c3 : c2 c3)
                bare = bare ((c3 == dq || c3 == bs || c3 == "$" || c3 == bt) ? c3 : c2 c3)
                j += 2; continue
              }
              inner = inner c2; bare = bare c2; j++
            }
            # 展開しない（従来どおり引用として読む）もの:
            #   - 閉じが無い
            #   - 複数行のダブルクォートの中身の引用符が対になっていない（展開すると
            #     後ろの行の引用がずれる。1 行の中身は従来どおり展開する）
            #   - 複数行の中身に heredoc がある（本文はメッセージ扱いの前段を通って
            #     いないので、コミットメッセージの本文までコマンドとして読んでしまう）
            if (ch == sq) bare = inner
            # 中身の先頭（コマンドの位置）が置換で、その中に git の語がある形
            # （eval "$(echo "git push …")"）は、置換の出力をコマンドとして実行する。
            # 何を実行するのか検査できないので、git のサブコマンドが置換で書かれた形として
            # 扱う（後段が判定不能として止める）
            lead = inner; sub(/^[ \t\n]+/, "", lead)
            # 先頭の置換の範囲（閉じまで）。git の語はこの範囲の中だけで探す。
            # 直後が / のもの（$(git rev-parse --show-toplevel)/scripts/x.sh のような
            # パスの組み立て）は、置換の出力をコマンドとして実行する形ではない
            le = 0
            if (substr(lead, 1, 2) == "$(") le = paren_end(lead, 3)
            else if (substr(lead, 1, 1) == bt) le = bt_end(lead, 2)
            lead_sub = (le > 0) ? substr(lead, 1, le) : ""
            if (j <= n && substr(line, j, 1) == ch && le > 0 &&
                !(index(inner, "\n") > 0 && index(inner, "<<") > 0) &&
                substr(lead, le + 1, 1) != "/" &&
                lead_sub ~ /(^|[^A-Za-z0-9_.\/-])git([^A-Za-z0-9_-]|$)/) {
              out = out "( git " subst_value_u " " eoc ")"; i = j + 1; continue
            }
            # 1 行の中身の引用が閉じていない（`bash -c "echo it'"'"'s"`）なら、中の sh は構文
            # エラーで何も実行しない。それでも中身はコマンドとして検査に残しつつ、引用符を
            # 外して展開する。そのまま展開すると、閉じない引用が後ろのコマンド
            # （; sh -c …）まで飲み込む（#406）
            if (ch == dq && index(inner, "\n") == 0 && !quotes_closed(bare)) {
              # # も潰す（引用の中の # が引用符を外したあとにコメントにならないように）
              gsub(sq, " ", inner); gsub(dq, " ", inner); gsub(/#/, " ", inner)
            }
            if (j <= n && substr(line, j, 1) == ch &&
                (ch == sq || index(inner, "\n") == 0 || quotes_closed(bare)) &&
                !(index(inner, "\n") > 0 && index(inner, "<<") > 0)) {
              out = out "( " decode(inner) " " eoc ")"; i = j + 1; continue
            }
          }
          # $ の直後のシングルクォートは ANSI-C クォート
          if (ch == sq && ansi_open(out)) { out = out ch; state = "A"; i++; continue }
          out = out ch; state = ch; i++; continue
        }
        out = out ch; i++
      }
      print out
    }
  '
}

# 入れ子（sh -c "eval '…'"）に備えて変化が無くなるまで繰り返す
unwrap_count=0
while [ "$unwrap_count" -lt 3 ]; do
  unwrapped=$(printf '%s' "$cmd" | unwrap_pass)
  [ "$unwrapped" = "$cmd" ] && break
  cmd=$unwrapped
  unwrap_count=$((unwrap_count + 1))
done

# gh pr merge の可否を決める（.claude/rules/merge-flow.md）。
# 引数は下の awk が出す 13 行（該当した数 / --repo / PR の指定 / --admin / 前置きの VAR=値 /
# --delete-branch / --match-head-commit の値 / gh api 経由 / ほかのコマンドの有無 /
# 読めない書き方 / コミットの件名・本文の上書き / squash 以外のマージ方法 / --auto）。
# 通してよければ戻り、そうでなければ deny か ask で終わる（下の merge_deny / merge_ask）。
# **確かめられないときは必ず ask に倒す**
# （gh が無い・未認証・API の失敗・出力が読めない）。通すのは条件を全部確かめられたときだけ。
#
# 検出しない形: gh の alias、gh 以外の HTTP クライアントからマージの API を叩く形、
# 中身を静的に読めない eval・置換の出力をコマンドにする形、文字列をシェルへパイプで流す形
# （echo '…' | sh）、GitHub MCP など Bash 以外の
# ツールでのマージ（このフックは Bash にしか掛からない）。jq が無い環境では、マージらしい語のあるコマンドに冒頭でまとめて承認を求める
#
# 止め方は 2 通り。Claude が待つか直せば解消するもの（CI の実行中、Copilot の指摘、
# コマンドの書き方）は merge_deny（exit 2。理由が Claude に返り、直して実行し直せる）。
# 人の判断が要るもの（リリース・他人の PR・Needs a closer look）と確かめられないものは
# merge_ask（ユーザーに承認を求める）
merge_ask() {
  # 持ち越していた人の判断が要る理由も、すべて承認の画面に出す
  if [ -n "${_pending_ask:-}" ] && [ "$1" != "$_pending_ask" ]; then
    set -- "$1
ほかに、人の判断が要る理由:
$_pending_ask"
  fi
  ask "PR のマージを止めました: $1
リリース以外の PR は、DoD・セルフレビュー（/review）・Copilot のレビューを指摘がなくなるまで回し、CI が緑なら AI がマージしてよい（.claude/rules/merge-flow.md）。これは人の判断が要るか、フックが確かめられない場合です。マージしてよいかはユーザーが決めます。"
}

# 人の判断が要る理由は、見つけた時点では ask にせず最後まで持ち越す。後ろに Claude が直せる
# 理由（CI が赤い・Copilot の指摘）があれば、そちらを先に deny で返すため。ユーザーが
# 「リリースだから」と承認したつもりで、赤い CI までまとめて通さないようにする。
# 確かめられない理由（API の失敗など）は後ろの検査ができないので、その場で ask にする
merge_ask_later() {
  if [ -n "$_pending_ask" ]; then
    _pending_ask="$_pending_ask
$1"
  else
    _pending_ask=$1
  fi
}

merge_deny() {
  # 持ち越していた人の判断が要る理由があれば添える（bot・他人の PR や release/* など、
  # Claude が直しを push してはいけない PR かどうかを読み取れるように）
  if [ -n "${_pending_ask:-}" ]; then
    printf '%s\n%s\n%s\n' "PR のマージを止めました: $1" \
      "ほかに、人の判断が要る理由:
$_pending_ask" \
      'この PR の head が自分の作業ブランチでない（bot・他人の PR、release/* など）なら、直しを push せずにユーザーへ伝えてください（人が GitHub の画面でマージする）。' >&2
    exit 2
  fi
  printf '%s\n%s\n' "PR のマージを止めました: $1" \
    'リリース以外の PR は、DoD・セルフレビュー（/review）・Copilot のレビューを指摘がなくなるまで回し、CI が緑ならマージしてよい（.claude/rules/merge-flow.md）。上の理由を直すか待ってから実行し直してください。自分では解消できない理由なら、マージせずにユーザーへ伝えてください。' >&2
  exit 2
}

# git の remote URL から「ホスト owner/repo」を出す（stop-pr-reminder.sh と同じ読み方）
remote_slug() {
  _ru=$(git -C "${CLAUDE_PROJECT_DIR:-.}" remote get-url "$1" 2>/dev/null) || return 1
  _rh=$(printf '%s' "$_ru" |
    sed -n -e 's#^git@\([^:]*\):.*#\1#p' -e 's#^ssh://\([^/]*\)/.*#\1#p' \
      -e 's#^[a-z][a-z0-9+.-]*://\([^/]*\)/.*#\1#p' | head -1)
  _rh=${_rh#*@}
  _rp=$(printf '%s' "$_ru" |
    sed -e 's#^git@[^:]*:#/#' -e 's#^ssh://[^/]*/#/#' \
      -e 's#^[a-z][a-z0-9+.-]*://[^/]*/#/#' -e 's#\.git$##' -e 's#^/##')
  case $_rp in (*/*/*|'') return 1 ;; (*/*) ;; (*) return 1 ;; esac
  [ -n "$_rh" ] || return 1
  printf '%s %s\n' "$_rh" "$_rp"
}

check_pr_merge() {
  _pending_ask=''
  # GitHub Actions 上のセッションは PR を出すところまでで止める（.claude/rules/merge-flow.md）。
  # settings.json の許可は Actions 上の Claude にも効くので、ここで必ず止める
  [ "${GITHUB_ACTIONS:-}" = true ] &&
    merge_deny 'GitHub Actions 上のセッションはマージしません。PR を出したところで止めて、マージは人か手元のセッションに任せてください。'
  _line() { printf '%s\n' "$1" | sed -n "$2p"; }
  _count=$(_line "$1" 1)
  _repo=$(_line "$1" 2)
  _selector=$(_line "$1" 3)
  _admin=$(_line "$1" 4)
  _env=$(_line "$1" 5)
  _delete=$(_line "$1" 6)
  _match=$(_line "$1" 7)
  _api=$(_line "$1" 8)
  _others=$(_line "$1" 9)
  _unknown=$(_line "$1" 10)
  _message=$(_line "$1" 11)
  _nonsquash=$(_line "$1" 12)
  _auto=$(_line "$1" 13)

  [ "$_api" = 1 ] && merge_deny 'gh api でマージの API を直接叩く形は、条件を確かめられません。`gh pr merge` を使ってください。'
  [ "$_count" = 1 ] || merge_deny '1 つのコマンドで複数の PR をマージしようとしています。1 件ずつ実行してください。'
  [ "$_unknown" = 1 ] && merge_deny 'マージのコマンドに、このフックが読めない書き方（知らないフラグ・束ねた短縮フラグ・コマンドの位置にない gh、--input や query=@file・シェル変数で渡す GraphQL（変数は -F 名前=値 で渡し、query は単引用で書く）、末尾が変数・置換の書き込みの gh api（エンドポイントは値をそのまま書く）など）があります。`gh pr merge <番号> --squash --match-head-commit <SHA>` の形で単独で実行してください。'
  [ "$_auto" = 1 ] && merge_deny '--auto（自動マージの予約）は使わないでください。予約したあとの push までマージされ、確かめた先端と変わりうる。CI を待ってから --auto なしで実行してください。'
  [ "$_others" = 1 ] && merge_deny 'マージは他のコマンドと繋げずに単独で実行してください（同じコマンドの中で push などをすると、確かめた PR とマージする PR がずれる。$(…) の置換も別のコマンドとして数えるので、SHA は値をそのまま書く）。'
  [ "$_admin" = 1 ] && merge_deny '--admin はブランチ保護（必須チェック・承認）を迂回します。'
  [ "$_delete" = 1 ] && merge_deny '--delete-branch はブランチの削除を伴います（ブランチの削除はユーザーに確認する操作）。外して実行してください。'
  [ "$_env" = 1 ] && merge_deny '前置きの VAR=値 / env / sudo は gh の向き先（認証・設定）を変えうるため、どの PR か確かめられません。外して実行してください。'
  # 環境変数で gh / git の向き先を変えると、調べた PR とマージする PR がずれる
  printf '%s\n' "$cmd" | grep -Eq '(GH_REPO|GH_HOST|GH_ENTERPRISE_TOKEN|GIT_DIR|GIT_WORK_TREE)' &&
    merge_deny 'GH_REPO / GH_HOST / GIT_DIR などで向き先を変えたマージは、どの PR か確かめられません。'
  case $_match in
    (*'$'* | *'`'*)
      merge_deny '--match-head-commit の値は置換ではなく、確かめた SHA をそのまま書いてください（置換の中身はフックからは読めない）。' ;;
  esac
  [ -n "$_match" ] ||
    merge_deny '--match-head-commit <確かめた最新コミットの SHA> を付けて実行してください（確かめたあとに push されたコミットをマージしないため）。'
  printf '%s' "$_match" | grep -Eqx '[0-9a-f]{40}' ||
    merge_deny '--match-head-commit には、確かめた最新コミットの完全な SHA（40 桁）を渡してください。'
  [ -n "${GH_REPO:-}" ] || [ -n "${GH_HOST:-}" ] &&
    merge_ask 'GH_REPO / GH_HOST が設定された環境では、どのリポジトリの PR か確かめられません。'
  command -v gh >/dev/null 2>&1 || merge_ask 'gh が無いため、PR の状態を確かめられません。'

  _hook_dir=$(dirname "$0")
  [ -f "$_hook_dir/config.sh" ] && . "$_hook_dir/config.sh"
  _remote=${HOOK_PR_REMOTE:-origin}
  _default_base=${HOOK_PR_BASE_BRANCH:-production}

  # 対象はこのリポジトリの PR だけ（自律性の境界はこのリポジトリが前提）
  _own=$(remote_slug "$_remote") || merge_ask "remote（$_remote）から owner/repo を読めませんでした。"

  set -- pr view
  [ -n "$_selector" ] && set -- "$@" "$_selector"
  [ -n "$_repo" ] && set -- "$@" --repo "$_repo"
  _view_err=$(mktemp "${TMPDIR:-/tmp}/pre-git-guard-merge.XXXXXX") ||
    merge_ask '一時ファイルを作れませんでした。'
  if ! _view=$(gh "$@" --json number,url,state,isDraft,baseRefName,headRefName,headRefOid,title,body,author,reviewDecision,latestReviews,commits,files,changedFiles,statusCheckRollup 2>"$_view_err"); then
    # Claude Code のリモートセッション（Web 等）では GitHub の GraphQL が使えず、gh pr view が
    # 失敗する。その環境では条件を確かめられないので、マージは人に回す（.claude/rules/merge-flow.md「止める条件」）
    if grep -q 'GraphQL' "$_view_err" 2>/dev/null && grep -q '403' "$_view_err" 2>/dev/null; then
      rm -f "$_view_err"
      merge_ask 'この環境では GitHub の GraphQL が使えず（リモートセッションなど）、PR の状態を確かめられません。マージは人が判断します。'
    fi
    rm -f "$_view_err"
    merge_ask 'gh pr view で PR の情報を取れませんでした（gh の認証・PR の指定を確認してください）。'
  fi
  rm -f "$_view_err"

  _field() { printf '%s' "$_view" | jq -r "$1" 2>/dev/null; }
  _number=$(_field '.number')
  _url=$(_field '.url')
  _state=$(_field '.state')
  _draft=$(_field '.isDraft')
  _base=$(_field '.baseRefName')
  _head_ref=$(_field '.headRefName')
  _head=$(_field '.headRefOid')
  _title=$(_field '.title')
  _author=$(_field '.author.login')
  _decision=$(_field '.reviewDecision // ""')

  case $_number in (''|*[!0-9]*) merge_ask 'PR の番号を読めませんでした。' ;; esac
  [ "$_state" = OPEN ] || merge_ask "PR #$_number は open ではありません（$_state）。"
  [ "$_draft" = false ] || merge_ask_later "PR #$_number は Draft です。"
  [ -n "$_head" ] && [ "$_head" != null ] || merge_ask '最新のコミットを読めませんでした。'
  [ "$_match" = "$_head" ] ||
    merge_deny "--match-head-commit の値が PR #$_number の最新コミット（$_head）と違います。新しい push があれば、レビューと CI を確かめ直してください。"
  # reviewDecision はレビューが必須でないブランチでは空になるので、各人の最新のレビューも見る
  [ "$(_field '[.latestReviews[]? | select(.state == "CHANGES_REQUESTED")] | length')" = 0 ] ||
    _decision=CHANGES_REQUESTED
  [ "$_decision" = CHANGES_REQUESTED ] &&
    merge_ask_later "PR #$_number に、人のレビューで変更の要求（Changes requested）が残っています。"

  # URL（https://<ホスト>/<owner>/<repo>/pull/<番号>）からリポジトリを決める
  _host=$(printf '%s' "$_url" | sed -n 's#^https://\([^/]*\)/[^/]*/[^/]*/pull/[0-9]*$#\1#p')
  _slug=$(printf '%s' "$_url" | sed -n 's#^https://[^/]*/\([^/]*/[^/]*\)/pull/[0-9]*$#\1#p')
  [ -n "$_host" ] && [ -n "$_slug" ] || merge_ask 'PR の URL からリポジトリを読めませんでした。'
  _lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
  [ "$(_lower "$_host $_slug")" = "$(_lower "$_own")" ] ||
    merge_ask_later "PR #$_number は $_slug の PR で、このリポジトリ（${_own#* }）のものではありません（remote の URL が ssh のホスト別名や改名前のままなら、それも確かめてください）。"

  if [ "$_host" = github.com ]; then
    set -- api
  else
    set -- api --hostname "$_host"
  fi

  # 自分（gh が認証しているアカウント）が出した PR だけ。bot（Renovate・Template Sync）や
  # 他の人の PR は、その人の判断を経ていない
  _me=$(gh "$@" user --jq .login 2>/dev/null) || merge_ask 'gh の認証アカウントを読めませんでした。'
  [ -n "$_me" ] && [ "$_author" = "$_me" ] ||
    merge_ask_later "PR #$_number の作成者（$_author）は、いま gh が認証しているアカウント（$_me）ではありません。"

  # commits / files が読めない・上限（100 件）で切れているときは確かめられない
  [ "$(_field '.commits | type')" = array ] || merge_ask 'コミットの一覧を読めませんでした。'
  [ "$(_field '.files | type')" = array ] || merge_ask '変更ファイルの一覧を読めませんでした。'
  _commits=$(_field '.commits | length')
  _files=$(_field '.files | length')
  _changed=$(_field '.changedFiles')
  [ "$_commits" -lt 100 ] 2>/dev/null || merge_ask 'コミットが 100 件以上あり、全部を確かめられません。'
  [ "$_files" -lt 100 ] 2>/dev/null && [ "$_files" = "$_changed" ] ||
    merge_ask '変更ファイルの一覧が全部取れていません（100 件以上、または件数が合わない）。'

  # --- リリースは人が決める ---
  # テンプレート本体は github.com の geckou/project-starter だけ（GitHub Enterprise 上の同名は派生として扱う）
  if [ "$(_lower "$_host")" = github.com ] && [ "$(_lower "$_slug")" = geckou/project-starter ]; then
    # テンプレート本体には release フローが無く、作業の PR は production へ直接出す。
    # ここでの「リリース」は、外向きの版を決める判断が要るもの（破壊的変更・公開パッケージの version）
    [ "$_base" = "$_default_base" ] ||
      merge_ask_later "PR #$_number のマージ先（$_base）は $_default_base ではありません。"
    # squash コミットの件名・本文は release-tag.yml の破壊的変更ゲートが読む。上書きされると
    # ここで見た文面と変わる
    [ "$_nonsquash" = 1 ] &&
      merge_deny '--merge / --rebase ではなく --squash でマージしてください（release-tag.yml の破壊的変更ゲートは squash コミットの件名を読む）。'
    [ "$_message" = 1 ] &&
      merge_deny '--subject / --body / --body-file で squash コミットの文面を上書きしています（破壊的変更の判定が変わりうる）。外して実行してください。'
    _field '.body // ""' | grep -Eq '^BREAKING[ -]CHANGE:' &&
      merge_ask_later "PR #$_number の本文に BREAKING CHANGE: があり、v1 タグの扱いの判断（リリース）が要ります。"
    printf '%s\n' "$_title" | grep -Eq '^[a-zA-Z]+(\([^)]*\))?!:' &&
      merge_ask_later "PR #$_number は破壊的変更（タイトルの type!:）で、v1 タグを進めるか次のメジャーを切るかの判断（リリース）が要ります。"
    _field '.commits[] | (.messageHeadline, .messageBody)' |
      grep -Eq '^([a-zA-Z]+(\([^)]*\))?!:|BREAKING[ -]CHANGE:)' &&
      merge_ask_later "PR #$_number のコミットに破壊的変更の書式（type!: / BREAKING CHANGE:）があり、v1 タグの扱いの判断（リリース）が要ります。"
    _field '.files[].path' | grep -Eq '^packages/[^/]+/package\.json$' &&
      merge_ask_later "PR #$_number は packages/*/package.json を変えています。version を上げていればマージで npm へ公開される（リリース）ため、人が判断します。"
  else
    # 派生プロジェクト: AI がマージしてよいのは release/* へ入れる PR だけ。
    # 既定ブランチ（production）へのマージは本番デプロイを発火するリリース
    [ "$_base" = "$_default_base" ] &&
      merge_ask_later "PR #$_number は $_default_base へのマージ（$_head_ref → $_default_base。本番に出すリリース）です。"
    case $_base in
      (release/*) ;;
      (*) merge_ask_later "PR #$_number のマージ先（$_base）は release/* ではありません。" ;;
    esac
  fi

  # --- CI ---
  # チェックが 1 つも無いのは「まだ走っていない」とみなす（このテンプレートの CI は
  # production / release/** / hotfix/** 向けの PR で必ず起動し、paths-ignore を持たない）
  # 同じコミットに同じチェックが何度も走ったとき（PR タイトルの修正で pr-title-lint が
  # 走り直すなど）は、チェックごとに最新の 1 件だけを見る（gh pr checks と同じ扱い）
  _checks=$(_field '[.statusCheckRollup[]?
      | . + {key: (if .__typename == "StatusContext" then "status:" + (.context // "")
          else "check:" + (.workflowName // "") + "/" + (.name // "") end)}]
    | group_by(.key)
    # 実行中を最優先、SKIPPED は最後（スキップされた後の起動で、前の失敗が隠れないように）
    | map(max_by(if .__typename == "CheckRun" and .status != "COMPLETED" then "9999"
        elif .__typename == "StatusContext" and .state == "PENDING" then "9999"
        elif .conclusion == "SKIPPED" then "0000" + (.startedAt // "")
        else "1" + (.startedAt // "") end))
    | [.[] | if .__typename == "StatusContext" then .state
        elif .status == "COMPLETED" then .conclusion else "PENDING" end]')
  [ -n "$_checks" ] && [ "$_checks" != null ] || merge_ask 'CI の結果を読めませんでした。'
  [ "$(printf '%s' "$_checks" | jq 'length' 2>/dev/null)" -gt 0 ] 2>/dev/null ||
    merge_deny "PR #$_number の CI がまだ 1 つも結果を出していません。終わるのを待ってください。"
  _not_green=$(printf '%s' "$_checks" | jq -r '[.[] | select(. != "SUCCESS" and . != "SKIPPED" and . != "NEUTRAL")] | length' 2>/dev/null)
  [ "$_not_green" = 0 ] ||
    merge_deny "PR #$_number の CI に緑でないチェックがあります（失敗・実行中を含む）。直すか、終わるのを待ってください。"
  # 別のチェック（PR Title Lint など）だけが緑で、CI 本体がまだ登録されていない・無効に
  # なっている形を通さないよう、必須のチェック（HOOK_MERGE_REQUIRED_CHECKS）が成功していることを見る。
  # ワークフロー名・チェック名のどちらか、または呼び出し側の「名前 / ジョブ」の形で一致すればよい
  set -f
  for _req in ${HOOK_MERGE_REQUIRED_CHECKS-CI}; do
    _req_ok=$(printf '%s' "$_view" | jq -r --arg r "$_req" '[.statusCheckRollup[]?
        | select((.__typename == "CheckRun" and .status == "COMPLETED" and .conclusion == "SUCCESS"
              and (.workflowName == $r or .name == $r or ((.name // "") | startswith($r + " / "))))
            or (.__typename == "StatusContext" and .state == "SUCCESS" and .context == $r))]
      | length' 2>/dev/null)
    [ "${_req_ok:-0}" -gt 0 ] 2>/dev/null ||
      merge_deny "PR #$_number で、必須のチェック「$_req」がまだ成功していません（未登録・実行中・スキップを含む）。終わるのを待ってください。そのワークフローを使わない構成なら、マージせずにユーザーへ伝えてください（.claude/hooks/config.sh の HOOK_MERGE_REQUIRED_CHECKS）。"
  done
  set +f

  # --- Copilot のレビュー ---
  # 最新のレビューが最新のコミットに対するもので、行への指摘が 0 件、総評が
  # 「Approval recommended」か「generated no (new) comments」であること（それ以外の総評は
  # 確かめられないものとして止める）。指摘を直して push したらレビューは古くなるので、
  # もう一度依頼する（.claude/docs/git-workflow.md「PR を出してからマージまで」）。
  # 1 ページ（100 件）が埋まっていたら、最新が次のページにありうるので確かめられないとする
  _reviews_count=$(gh "$@" "repos/$_slug/pulls/$_number/reviews?per_page=100" --jq 'length' 2>/dev/null) ||
    merge_ask 'Copilot のレビューを読めませんでした。'
  [ "$_reviews_count" -lt 100 ] 2>/dev/null ||
    merge_ask "PR #$_number のレビューが 100 件以上あり、最新の Copilot のレビューを確かめられません。"
  # 人（User）ごとの最新の判断（APPROVED / CHANGES_REQUESTED / DISMISSED。COMMENTED と PENDING は
  # 判断ではないので飛ばす）が Changes requested なら止める。latestReviews は Comment の
  # レビューで上書きされ、reviewDecision はレビューが必須でないブランチでは空になるため
  _requested=$(gh "$@" "repos/$_slug/pulls/$_number/reviews?per_page=100" --jq '
      [.[] | select(.user.type == "User" and (.state == "APPROVED" or .state == "CHANGES_REQUESTED" or .state == "DISMISSED"))]
      | group_by(.user.login) | map(last) | [.[] | select(.state == "CHANGES_REQUESTED")] | length' 2>/dev/null) ||
    merge_ask 'レビューの一覧を読めませんでした。'
  [ "$_requested" = 0 ] ||
    merge_ask_later "PR #$_number に、人のレビューで変更の要求（Changes requested）が残っています（その後のコメントだけのレビューでは取り消されない）。"
  _review=$(gh "$@" "repos/$_slug/pulls/$_number/reviews?per_page=100" \
    --jq '[.[] | select(.user.login == "copilot-pull-request-reviewer[bot]")] | last | if . == null then "" else "\(.id) \(.commit_id)" end' 2>/dev/null) ||
    merge_ask 'Copilot のレビューを読めませんでした。'
  [ -n "$_review" ] ||
    merge_deny "PR #$_number に Copilot のレビューがありません。届くまで待ってください（数分かかる。15 分来なければ 1 度だけ依頼し直す）。Copilot code review を入れていない構成なら、マージせずにユーザーへ伝えてください。"
  _review_id=${_review%% *}
  _review_commit=${_review#* }
  [ "$_review_commit" = "$_head" ] ||
    merge_deny "PR #$_number の Copilot の最新レビューは古いコミットに対するものです。指摘を直したあとは、もう一度 Copilot にレビューを依頼してください。"
  # 未解決のレビューのスレッド。Copilot は再レビューで同じ指摘を繰り返さないので、最新の
  # レビューだけを見ても前の回の指摘が残っているかは分からない。resolve していないスレッドを
  # 3 つに分ける（outdated かどうかは見ない。指摘した行が変わっただけで直ったとは限らない）:
  #   human    作成者が Bot でないスレッド（人のアカウントと、削除済みなどで作成者の分からない
  #            もの）。PR の作成者と同じアカウントでも数える（Mac の
  #            セッションは本人のアカウントで動くので、本人のコメントもここに入る。Claude は
  #            スレッドを自分から始めない）→ 人の問いかけなので人（ask）
  #   disputed bot（Copilot・Claude の自動レビューなど）の指摘に返信がある（同意できずに
  #            理由を返した）→ 退けるかは人（ask）
  #   fix      bot の指摘で、誰も返信していない → 直して resolve（deny）
  _owner=${_slug%%/*}
  _name=${_slug#*/}
  _threads=$(gh "$@" graphql \
    -f query='query($owner: String!, $name: String!, $number: Int!) { repository(owner: $owner, name: $name) { pullRequest(number: $number) { reviewThreads(first: 100) { totalCount nodes { isResolved isOutdated comments(first: 1) { totalCount nodes { id author { __typename login } } } } } } } }' \
    -f owner="$_owner" -f name="$_name" -F number="$_number" 2>/dev/null) ||
    merge_ask 'レビューのスレッドを読めませんでした。'
  _thread_counts=$(printf '%s' "$_threads" | jq -r '
    .data.repository.pullRequest.reviewThreads
    | if .totalCount > 100 then "many"
      else
        [.nodes[] | select(.isResolved | not)
          | (.comments.nodes[0].author // {}) as $a
          # 自動レビューとして扱うのは作成者が Bot と分かるものだけ。人のアカウントと、
          # 削除済みなどで作成者が分からないもの（author が null）は人の判断に回す
          | if $a.__typename != "Bot" then "human"
            elif .comments.totalCount > 1 then "disputed"
            else "fix" end] as $k
        | "\([$k[] | select(. == "fix")] | length) \([$k[] | select(. == "disputed")] | length) \([$k[] | select(. == "human")] | length)"
      end' 2>/dev/null)
  case $_thread_counts in
    (many) merge_ask "PR #$_number のレビューのスレッドが 100 件を超えていて、全部を確かめられません。" ;;
    ([0-9]*' '[0-9]*' '[0-9]*) ;;
    (*) merge_ask 'レビューのスレッドを読めませんでした。' ;;
  esac
  _fix_threads=${_thread_counts%% *}
  _human_threads=${_thread_counts##* }
  _disputed_threads=${_thread_counts#* }
  _disputed_threads=${_disputed_threads%% *}
  [ "$_human_threads" = 0 ] ||
    merge_ask_later "PR #$_number に、人が始めた（または作成者の分からない）未解決のレビューのスレッドが $_human_threads 件あります（本人のコメントを含む）。"
  [ "$_fix_threads" = 0 ] ||
    merge_deny "PR #$_number に、resolve していない自動レビュー（Copilot など）の指摘が $_fix_threads 件あります。直した指摘なら resolve して実行し直してください。同意できない指摘なら理由を返信して resolve せずに残し、マージせずにユーザーへ伝えてください。"
  # 最新レビューの行への指摘のうち、返信して残したスレッド（disputed）の始まりでないものは、
  # 直して push せずに resolve したもの。スレッドの最初のコメントの node id（GraphQL の id と
  # REST の node_id）で照合する。databaseId は 32 ビットの Int で、大きなコメント id を扱えない
  _review_comment_ids=$(gh "$@" "repos/$_slug/pulls/$_number/reviews/$_review_id/comments?per_page=100" --jq '[.[].node_id]' 2>/dev/null) ||
    merge_ask 'Copilot のレビューの指摘を読めませんでした。'
  _review_comments=$(printf '%s' "$_review_comment_ids" | jq 'length' 2>/dev/null)
  _disputed_ids=$(printf '%s' "$_threads" | jq -c '[.data.repository.pullRequest.reviewThreads.nodes[]
      | select((.isResolved | not) and .comments.totalCount > 1
          and ((.comments.nodes[0].author.__typename // "") == "Bot"))
      | .comments.nodes[0].id]' 2>/dev/null)
  _undisputed=$(jq -n --argjson r "${_review_comment_ids:-null}" --argjson d "${_disputed_ids:-null}" \
    'if ($r | type) == "array" and ($d | type) == "array" then [$r[] | select(. as $id | $d | index($id) | not)] | length else "x" end' 2>/dev/null)
  case $_review_comments$_undisputed in (''|*[!0-9]*) merge_ask 'Copilot のレビューの指摘を読めませんでした。' ;; esac
  [ "$_undisputed" = 0 ] ||
    merge_deny "PR #$_number の Copilot の最新レビューに、返信して残したもの以外の指摘があります（$_review_comments 件中 $_undisputed 件）。直して push し、もう一度レビューを依頼してください（指摘に同意できないなら、その判断はユーザーに。ユーザーが指摘を退けてスレッドを resolve した場合は、同じコミットのまま Copilot に再レビューを依頼する）。"
  [ "$_disputed_threads" = 0 ] ||
    merge_ask "PR #$_number に、返信して残した（同意できなかった）自動レビューの指摘が $_disputed_threads 件あります。退けてよいかはユーザーが判断します（Copilot の総評はまだ確かめていない）。"
  [ "$_review_comments" = 0 ] ||
    merge_deny "PR #$_number の Copilot の最新レビューに指摘が $_review_comments 件あります。直して push し、もう一度レビューを依頼してください（指摘に同意できないなら、その判断はユーザーに。ユーザーが指摘を退けてスレッドを resolve した場合は、同じコミットのまま Copilot に再レビューを依頼する）。"
  _review_body=$(gh "$@" "repos/$_slug/pulls/$_number/reviews/$_review_id" --jq '.body' 2>/dev/null) ||
    merge_ask 'Copilot のレビューの総評を読めませんでした。'
  # 判定するのは総評の見出し（最初の「### 🟢 Approval recommended」などの行）だけ。
  # 本文の要約には PR の中身が入るので、そこに同じ語があっても判定に使わない
  _verdict=$(printf '%s\n' "$_review_body" |
    grep -m1 -E '^#{1,6} .*(Approval recommended|Changes recommended|Needs a closer look)' || true)
  # 旧形式（見出しの無い総評）は「Copilot reviewed … generated no (new) comments」の行
  [ -n "$_verdict" ] || _verdict=$(printf '%s\n' "$_review_body" |
    grep -m1 -E '^Copilot reviewed .* generated no (new )?comments' || true)
  case $_verdict in
    (*'Changes recommended'*)
      merge_deny "PR #$_number の Copilot の総評が Changes recommended です。直して push し、もう一度レビューを依頼してください。" ;;
    (*'Needs a closer look'*)
      merge_ask_later "PR #$_number の Copilot の総評が Needs a closer look です（静的なレビューでは確かめられない点が残っている。人が判断します）。" ;;
    (*'Approval recommended'* | 'Copilot reviewed '*) ;;
    (*)
      merge_ask "PR #$_number の Copilot の総評を読み取れませんでした（Approval recommended でも generated no comments でもない）。人が判断します。" ;;
  esac

  [ -n "$_pending_ask" ] && merge_ask "$_pending_ask"
  return 0
}

# --- PR のマージ --------------------------------------------------------
# .claude/rules/merge-flow.md の関門。リリース以外の PR は、
# セルフレビューと Copilot のレビューが尽きていれば AI がマージしてよい。ここでは
# そのうち**機械的に確かめられる条件**（リリースでないこと・CI が緑・Copilot の最新の
# レビューが最新のコミットに対するもので、指摘が残っていないこと）を見て、満たして
# いれば通す。Claude が直せる理由ならブロック（deny）、人の判断が要る・確かめられないときは
# ユーザーの承認を求める（ask）。
# セルフレビューを回したかどうかはコマンドで判定できないので、手順（/review）に置く。
#
# git のサブコマンドではないので、下の git 向けの絞り込みより前に見る。
# 見るのは heredoc を落とし sh -c / eval を展開したあとの $cmd。$raw_cmd を
# 正規表現で見ると、heredoc 本文や --body の中の行に誤反応する一方で、
# sh -c 'gh pr merge …' は素通ししてしまう。
#
# クォートを保ったままトークンへ分割し、**コマンドの位置**に来た gh だけを見る。
# こうしないと `gh pr create --body 'gh pr merge 12 でマージする'` の本文が
# 別々のトークンとして読まれ、コマンド例を書いただけで止まる
merge_info_failed=0
merge_info=$(printf '%s\n' "$cmd" | awk '
  BEGIN { SQ = sprintf("%c", 39); DQ = sprintf("%c", 34); BS = sprintf("%c", 92); EOC = sprintf("%c", 3); MSG = sprintf("%c", 2); SUB = sprintf("%c", 4) }

  { all = all $0 "\n" }

  END {
    n = 0
    token = ""
    quote = ""
    has_token = 0
    # 置換（$(…) / `…`）は、引用の外でも二重引用の中でも、語の中に文字のまま残す（後ろの引数が
    # 同じコマンドの語として続くように）。中身は all の末尾に別の行として足し、あとで別の
    # コマンド（セグメント）として同じように読む。
    # tvar[k] は k 番目の語に、シェルが展開するもの（$X / ${X} / 置換）があったこと
    # tuq[k] は k 番目の語のうち、引用の外にあった文字（ブレース展開・グロブはここだけで起きる）
    cur_var = 0; nsub = 0; olen = length(all); uq = ""
    # 読み切れない形がある: 前段が読み切れなかった heredoc の本文（\005 の印）と、ANSI-C の
    # 引用（$ と単引用。中のエスケープや 16 進の文字で、シェルと区切りがずれる）。検出は普段どおり続け、マージが
    # 見つからなかったときに awk を失敗させて承認を求める（見つかったものは普段どおり止める）
    unr = (index(all, sprintf("%c", 5)) > 0 || index(all, "$" SQ) > 0)

    # トークン列を作る。セグメントの切れ目は制御文字 \001 で表す
    for (i = 1; i <= length(all); i++) {
      c = substr(all, i, 1)

      # 足した中身の始まりの印。前の語を確定し、引用の外から読み直す
      if (c == SUB) {
        if (has_token) { tokens[++n] = token; tvar[n] = cur_var; cur_var = 0; tuq[n] = uq; uq = ""; token = ""; has_token = 0 }
        tokens[++n] = "\001"; quote = ""; continue
      }
      if ((quote == DQ || quote == "") && ((c == "$" && substr(all, i + 1, 1) == "(") || c == "`")) {
        # 置換が多すぎる（入れ子を重ねた）入力は読み切れない。awk を失敗させて承認を求める
        if (++nsub > 500 || length(all) > 4 * olen + 4096) exit 3
        j = (c == "`") ? tick_close(all, i) : paren_close(all, i + 1)
        if (j > 0) {
          # 置換の中の case のパターンの ) は閉じと区別できない
          if (substr(all, i, j - i + 1) ~ /(^|[ \t;(])case[ \t]/) unr = 1
          token = token substr(all, i, j - i + 1)
          all = all SUB substr(all, (c == "`") ? i + 1 : i + 2, j - i - ((c == "`") ? 1 : 2)) "\n"
          has_token = 1; cur_var = 1; i = j; continue
        }
        # 閉じが見つからない（引用しない heredoc の本文のアポストロフィなどで数え違えた）ときは、置換として
        # 切り出さず、前の読み方に戻す（二重引用の中ではただの文字。引用の外では下へ進み、( で区切る）
        if (quote == DQ) { token = token c; has_token = 1; continue }
      }
      # 二重引用の中と引用の外の $ は、シェルが展開する（単引用の中の $ は展開しない）
      if ((quote == DQ || quote == "") && c == "$") cur_var = 1
      if (quote != "") {
        if (c == BS && quote == DQ) { token = token substr(all, i + 1, 1); i++; continue }
        if (c == quote) { quote = "" ; continue }
        token = token c
        continue
      }

      if (c == SQ || c == DQ) { quote = c; has_token = 1; continue }
      # 引用の外で語の先頭に来た # から行末まではコメント（改行は残して区切りにする）
      # 展開した sh -c / eval の中身のコメントは、展開の終わりの印（EOC）で終わる
      if (c == "#" && !has_token) {
        while (i + 1 <= length(all) && substr(all, i + 1, 1) != "\n" && substr(all, i + 1, 1) != EOC) i++
        continue
      }

      # 前段がコミットメッセージの本文の行頭に付けた印。本文はデータなので行末まで飛ばす
      if (c == MSG && (i == 1 || substr(all, i - 1, 1) == "\n" || substr(all, i - 1, 1) == SUB)) {
        while (i + 1 <= length(all) && substr(all, i + 1, 1) != "\n") i++
        continue
      }

      # 行継続（\ + 改行）は語の区切りでも語の一部でもない
      if (c == BS && substr(all, i + 1, 1) == "\n") { i++; continue }
      if (c == BS) { token = token substr(all, i + 1, 1); i++; has_token = 1; continue }

      if (c == " " || c == "\t") {
        if (has_token) { tokens[++n] = token; tvar[n] = cur_var; cur_var = 0; tuq[n] = uq; uq = ""; token = ""; has_token = 0 }
        continue
      }

      # 2>&1 / >&2 / &> の & はリダイレクトで、コマンドの区切りではない
      if (c == "&" && (substr(all, i - 1, 1) == ">" || substr(all, i - 1, 1) == "<" ||
          substr(all, i + 1, 1) == ">")) {
        token = token c; uq = uq c; has_token = 1; continue
      }

      if (c == "\n" || c == ";" || c == "&" || c == "|" || c == "(" || c == ")") {
        if (has_token) { tokens[++n] = token; tvar[n] = cur_var; cur_var = 0; tuq[n] = uq; uq = ""; token = ""; has_token = 0 }
        tokens[++n] = "\001"
        continue
      }

      token = token c; uq = uq c
      has_token = 1
    }
    if (has_token) { tokens[++n] = token; tvar[n] = cur_var; tuq[n] = uq }

    # セグメントごとに、コマンドの位置のトークンが gh かを見る。
    # 出すのは 1 行目に該当した数、続けて最初のものの --repo・PR の指定・--admin・
    # 前置きの VAR=値・--delete-branch・--match-head-commit の値・gh api 経由かどうか・
    # 該当したセグメント以外にコマンドがあるか（others）・読めない書き方・件名 / 本文の
    # 上書き・squash 以外のマージ方法・--auto（check_pr_merge の冒頭と同じ順）
    start = 1
    count = 0
    others = 0
    for (i = 1; i <= n + 1; i++) {
      if (i <= n && tokens[i] != "\001") continue
      g_repo = ""; g_selector = ""; g_admin = 0; g_env = 0; g_del = 0; g_match = ""; g_api = 0
      g_unknown = 0; g_message = 0; g_nonsquash = 0; g_auto = 0
      if (segment(start, i - 1)) {
        count++
        if (count == 1) {
          repo = g_repo; selector = g_selector; admin = g_admin; envp = g_env
          del_branch = g_del; match_head = g_match; api = g_api; unknown = g_unknown
          message = g_message; nonsquash = g_nonsquash; auto = g_auto
        }
      } else if (has_command(start, i - 1)) others = 1
      start = i + 1
    }
    if (count == 0 && unr) exit 3
    if (count > 0)
      printf "%d\n%s\n%s\n%d\n%d\n%d\n%s\n%d\n%d\n%d\n%d\n%d\n%d\n", count, repo, selector, admin, envp, del_branch, match_head, api, others, unknown, message, nonsquash, auto
  }

  # from..to に、展開の印以外の語があるか（= 何かのコマンドが走るか）。
  # sh -c "…" / eval "…" は展開で中身がサブシェル ( … ) になり、包んでいた
  # `sh -c` / `eval` だけがセグメントとして残る。これはコマンドとして数えない
  function has_command(from, to,   i, t, words, first) {
    words = 0
    for (i = from; i <= to; i++) {
      t = tokens[i]
      gsub(EOC, "", t)
      if (t == "") continue
      words++
      if (words == 1) { first = t; continue }
      if (!(first ~ /(^|\/)(sh|bash|zsh|dash|ksh)$/ && t ~ /^-[A-Za-z]*c[A-Za-z]*$/)) return 1
    }
    if (words == 0) return 0
    if (first == "eval" || (first == "}" && words == 1)) return 0
    if (first ~ /(^|\/)(sh|bash|zsh|dash|ksh)$/ && words == 2) return 0
    return 1
  }

  # 語が gh か（パス付きの /usr/bin/gh も含む）
  function is_gh(t) { return t ~ /(^|\/)gh$/ }

  # from..to のどこかに、gh … pr merge の並びがあるか（コマンドの位置かどうかを問わない）。
  # `if gh pr merge …` / `xargs gh pr merge` / `{ gh pr merge …; }` のような、コマンドの
  # 位置を読み切れない形を拾う。引用した文字列は 1 語のままなので、--body の本文には当たらない
  # バッククォートの置換（`gh pr merge …`）の gh も数える。gh より後ろに merge の語があれば
  # マージとみなす（-R の値などで位置引数の数え方がずれても取りこぼさないよう、粗く見る）
  function loose_merge(from, to,   k, j) {
    for (k = from; k <= to; k++) {
      if (!(is_gh(tokens[k]) || tokens[k] ~ /`gh$/)) continue
      for (j = k + 1; j <= to; j++) {
        if (tokens[j] == "api") return api_merge(j, to)
        if (tokens[j] == "merge") return 1
      }
    }
    return 0
  }

  # all の from にある ( と対になる ) の位置。引用とエスケープの中の括弧は数えない。
  # 閉じが無ければ末尾を返す
  function paren_close(str, from,   k, ch, depth, q) {
    depth = 0; q = ""
    for (k = from; k <= length(str); k++) {
      ch = substr(str, k, 1)
      # コミットメッセージの本文の行（行頭に MSG の印）はデータなので、引用も括弧も数えない
      if (ch == MSG && substr(str, k - 1, 1) == "\n") {
        while (k + 1 <= length(str) && substr(str, k + 1, 1) != "\n") k++
        continue
      }
      if (q != "") {
        if (ch == BS && q == DQ) k++
        else if (ch == q) q = ""
        continue
      }
      if (ch == SQ || ch == DQ) q = ch
      else if (ch == BS) k++
      else if (ch == "(") depth++
      else if (ch == ")") { depth--; if (depth == 0) return k }
      # 語の先頭の # から行末まではコメント
      else if (ch == "#" && (k == from || substr(str, k - 1, 1) ~ /[ \t\n;&|(]/)) {
        while (k + 1 <= length(str) && substr(str, k + 1, 1) != "\n") k++
      }
    }
    return 0
  }

  # all の from にあるバッククォートと対になるバッククォートの位置（無ければ末尾）
  function tick_close(str, from,   k, ch) {
    for (k = from + 1; k <= length(str); k++) {
      ch = substr(str, k, 1)
      if (ch == MSG && substr(str, k - 1, 1) == "\n") {
        while (k + 1 <= length(str) && substr(str, k + 1, 1) != "\n") k++
        continue
      }
      if (ch == BS) { k++; continue }
      if (ch == "`") return k
    }
    return 0
  }

  # gh api でマージの API を叩く形（REST の PUT …/pulls/<番号>/merge、GraphQL の
  # mergePullRequest / enablePullRequestAutoMerge / マージキューの enqueuePullRequest）
  # REST は書き込み（-X / --method が GET 以外、または -f / -F / --input でフィールドを渡して
  # gh が POST にするとき）だけを数え、マージ済みかを見る GET は通す
  # 見るのはエンドポイント（api の後ろの最初の位置引数）と、GraphQL のときの各語。返信の本文
  # （REST の -f body=…）にこれらの語があってもマージではない
  function api_merge(from, to,   k, hit, method, fields, endpoint, t, xvar) {
    hit = 0; method = ""; fields = 0; endpoint = ""; xvar = 0
    # api の語の位置から読む（呼び出し側によって from は gh のこともある）
    while (from <= to && tokens[from] != "api") from++
    for (k = from + 1; k <= to; k++) {
      t = tokens[k]
      if (t == "-X" || t == "--method" || t == "-f" || t == "-F" || t == "--field" ||
          t == "--raw-field" || t == "--input" || t == "-H" || t == "--header" ||
          t == "-q" || t == "--jq" || t == "-t" || t == "--template" || t == "--hostname" ||
          t == "-p" || t == "--preview" || t == "--cache") {
        if ((t == "-f" || t == "-F" || t == "--field" || t == "--raw-field") &&
            tokens[k + 1] ~ /^query=/ && tokens[k + 1] ~ /(mergePullRequest|enablePullRequestAutoMerge|enqueuePullRequest)/) return 1
        k++; continue
      }
      if (substr(t, 1, 1) == "-") continue
      # リダイレクト（2>err、> out）は引数ではない。対象が別の語なら一緒に飛ばす
      if (t ~ /^[0-9]*(>|<|&>)/) { if (t ~ /^[0-9]*(>>?|<|&>)$/) k++; continue }
      if (endpoint == "") { endpoint = t; continue }
      # 2 つ目からの位置引数。展開（$X / $(…)）は語分割で -X PUT などになりうるし、
      # エンドポイントが展開のときは、こちらがマージの API でありうる
      if (tvar[k]) xvar = 1
      if (t ~ /pulls\/[^\/]+\/(merge|ccr\/auto_merge)/) return 2
    }
    # gh は /graphql や graphql/ も GraphQL の API へ送るので、前後の / を外して比べる
    sub(/^https?:\/\/[^\/]+\/(api\/(v3\/)?)?/, "", endpoint)
    sub(/[?#].*/, "", endpoint)
    sub(/^\/+/, "", endpoint); sub(/\/+$/, "", endpoint)
    # 前が変数の "$API/graphql" も GraphQL の API とみなす
    if (endpoint ~ /(^|\/)graphql$/) endpoint = "graphql"
    if (endpoint ~ /pulls\/[^\/]+\/(merge|ccr\/auto_merge)([?\/]|$)/) hit = 1
    # GraphQL は query の渡し方（-f query=… / -fquery=… / --raw-field=query=… / --input）を問わず、
    # どこかの語にマージの mutation があればマージとみなす
    if (endpoint == "graphql") {
      for (k = from; k <= to; k++)
        if (tokens[k] ~ /(mergePullRequest|enablePullRequestAutoMerge|enqueuePullRequest)/) return 1
      # 本文をファイルや標準入力から渡す形（--input / -F query=@file）は、中身がフックから
      # 読めない。マージの mutation かもしれないので、読めない書き方として止める（2）
      for (k = from + 1; k <= to; k++)
        if (tokens[k] == "--input" || tokens[k] ~ /^--input=/ || tokens[k] ~ /^(-F|--field)?(=)?query=@/ ||
            ((tokens[k] == "-F" || tokens[k] == "--field") && tokens[k + 1] ~ /^query=@/)) return 2
      # query の値が変数や置換（query="$Q" / query="$(cat m.graphql)"）だと、中身が読めない。
      # 引用を外したあとの語なので、{ を含まない値と、置換を含む値を読めないものとする
      for (k = from + 1; k <= to; k++) {
        t = tokens[k]
        if (t !~ /^(-f|-F|--field|--raw-field)?=?query=/) continue
        sub(/^(-f|-F|--field|--raw-field)?=?query=/, "", t)
        if (t !~ /\{/ || t ~ /\$\(|`/ || tvar[k]) return 2
      }
    }
    for (k = from; k <= to; k++) {
      if (tokens[k] == "-X" || tokens[k] == "--method") method = toupper(tokens[k + 1])
      else if (tokens[k] ~ /^(-X|--method=)/) { method = toupper(tokens[k]); sub(/^(-X|--METHOD=)/, "", method) }
      if (tokens[k] ~ /^(-f|-F|--field|--raw-field|--input)/) fields = 1
    }
    # 書き込みのエンドポイントの最後が変数・置換（"$EP" / "$PR_URL/$X"）だと、マージの API かが読めない
    # 変数は / を含む値（repos/o/r/pulls/12 など）にも広がるので、末尾の区切りが変数・置換（の閉じ）か merge なら読めない
    if (!hit && endpoint ~ /[$`]/ && ((method != "" && method != "GET") || (method == "" && fields)) &&
        endpoint ~ /(^|\/)([^\/]*[$`)}][^\/]*|merge|auto_merge)$/) return 2
    if (!hit) return 0
    if (xvar) return 2
    if (method == "GET" && !fields) return 0
    if (method == "" && !fields) return 0
    return 1
  }

  # from..to が gh の PR マージなら 1。--repo の値・PR の指定（番号 / URL / ブランチ）・
  # 各フラグの有無を g_* に入れる。読めない書き方は g_unknown（確かめられない）にする
  function segment(from, to,   i, k, t, positional, seen, xp) {
    i = from


    # 先頭の VAR=値 と、実行を包むだけの語・予約語を読み飛ばす。VAR=値 と env は gh の
    # 向き先（GH_REPO / GH_HOST / GIT_DIR）を変えうるので、印を付けておく
    while (i <= to) {
      t = tokens[i]
      if (t ~ /^[A-Za-z_][A-Za-z_0-9]*=/) { g_env = 1; i++; continue }
      if (t == "env") {
        g_env = 1; i++
        # env のオプション（-u NAME など）も読み飛ばす
        while (i <= to && substr(tokens[i], 1, 1) == "-") { if (tokens[i] == "-u") i++; i++ }
        continue
      }
      # sudo / doas は別のユーザー（別の gh の認証・設定）として走らせうるので、env と同じく印を付ける
      if (t == "sudo" || t == "doas") {
        g_env = 1; i++
        while (i <= to && substr(tokens[i], 1, 1) == "-") {
          if (tokens[i] ~ /^-[ugpCDhrt]$/ || tokens[i] ~ /^--(user|group|prompt|chdir|host|role|type)$/) i++
          i++
        }
        continue
      }
      if (t == "command" || t == "nohup" || t == "time" || t == "exec" ||
          t == "if" || t == "then" || t == "else" || t == "elif" || t == "do" ||
          t == "while" || t == "until" || t == "!" || t == "{") { i++; continue }
      break
    }

    if (i > to || !is_gh(tokens[i])) {
      # コマンドの位置ではない gh pr merge（xargs 越しなど）は、読み切れないので止める
      if (loose_merge(from, to)) { g_unknown = 1; return 1 }
      # 展開できなかった sh -c / eval の中身（heredoc を含むものなど）に gh と merge がある形
      if (i <= to && (tokens[i] ~ /(^|\/)(sh|bash|zsh|dash|ksh)$/ || tokens[i] == "eval")) {
        for (k = i + 1; k <= to; k++)
          if (tokens[k] ~ /(^|[^A-Za-z0-9_-])gh[ \t\n]/ && tokens[k] ~ /merge/) { g_unknown = 1; return 1 }
      }
      # コマンド名が置換（$(echo gh) / `echo gh`）で、merge の語を含む形も読み切れない。
      # $( … ) は括弧で区切られるので、置換の後ろは「pr merge …」で始まるセグメントになる
      if (i <= to && (tokens[i] ~ /^[$`]/ || tvar[i] || (tokens[i] == "pr" && tokens[i + 1] == "merge"))) {
        for (k = i; k <= to; k++) if (tokens[k] == "merge") { g_unknown = 1; return 1 }
        # $GH api … / "$(which gh)" api … のマージの API も同じく読み切れない
        for (k = i + 1; k <= to; k++)
          if (tokens[k] == "api") { if (api_merge(k, to)) { g_unknown = 1; return 1 } break }
      }
      return 0
    }
    i++

    # gh のグローバルフラグ（-R / --repo だけを知っている）を飛ばし、位置引数の最初の 2 つを見る
    seen = 0
    while (i <= to) {
      t = tokens[i]

      if (substr(t, 1, 1) == "-") {
        if (t == "-R" || t == "--repo") { g_repo = tokens[i + 1]; i += 2; continue }
        if (t ~ /^--repo=/) { g_repo = substr(t, 8); i++; continue }
        # 知らないグローバルフラグ。マージでなければ関係ないので、ここでは印だけ付ける
        g_unknown = 1
        i++
        continue
      }

      positional[++seen] = t
      # サブコマンドの位置が展開（gh pr $(echo merge) / gh "$P" merge）だと、何をするか読めない
      if (tvar[i] && (seen == 1 || positional[1] == "pr")) { g_unknown = 1; return 1 }
      if (seen >= 2) break
      i++
    }

    if (positional[1] == "api") {
      k = api_merge(from, to)
      if (k == 2) { g_unknown = 1; return 1 }
      if (k) { g_api = 1; return 1 }
      return 0
    }

    if (!(positional[1] == "pr" && positional[2] == "merge")) return 0

    # merge の後ろの語に展開（$X / $(…)）があれば、値が読めない（引用しなければ語分割で
    # --admin などの別の引数にもなる）。--match-head-commit の値は check_pr_merge が専用の理由で止める
    # 同じく、ブレース展開・グロブ（-A {x,--admin} / -A *）も別の引数になりうる。値は決まった
    # 文字（英数字と . _ @ / : = + -）だけを読めるものとする（引用の中は展開されないので問わない）。
    # リダイレクトの行き先は引数ではない
    xp = 0
    for (k = i + 1; k <= to; k++) {
      t = tokens[k]
      gsub(EOC, "", t)
      if (t == "") continue
      if (t ~ /^[0-9]*(>|<|&>)/) { if (t ~ /^[0-9]*(>>?|<|&>)$/) k++; continue }
      if (tokens[k - 1] == "--match-head-commit" || t ~ /^--match-head-commit=/) continue
      if (tvar[k] || tuq[k] !~ /^[A-Za-z0-9._@\/:=+-]*$/) { g_unknown = 1; xp = 1 }
    }

    # merge の後ろ。**知っているフラグだけ**を読み、それ以外（--admin=true、束ねた -sd、
    # 値をくっつけた -Rowner/repo など）は確かめられないものとして g_unknown にする
    i++
    while (i <= to) {
      t = tokens[i]
      gsub(EOC, "", t)
      if (t == "") { i++; continue }
      # リダイレクト（2>&1、> out.txt）は引数ではない。対象が別の語なら一緒に飛ばす
      if (t ~ /^[0-9]*(>|<|&>)/) {
        if (t ~ /^[0-9]*(>>?|<|&>)$/) i++
        i++; continue
      }
      if (t == "-s" || t == "--squash") { i++; continue }
      if (t == "-m" || t == "--merge" || t == "-r" || t == "--rebase") { g_nonsquash = 1; i++; continue }
      # 自動マージの予約は、そのあとの push まで含めてマージしうる（確かめた先端と変わる）
      if (t == "--auto") { g_auto = 1; i++; continue }
      # --disable-auto は予約の取り消しで、マージではない
      # ただし展開があれば、何が渡るか読めないので止める
      if (t == "--disable-auto" || t == "--help" || t == "-h") return xp
      # 本当のコメントはトークナイザが落としているので、ここに来る # で始まる語は引用した
      # もの（'#42' / \#42）。コメントとして読み飛ばさず、PR の指定として扱う
      if (t == "--admin") { g_admin = 1; i++; continue }
      if (t == "-d" || t == "--delete-branch") { g_del = 1; i++; continue }
      # 2 回書くと、あとの値だけが確かめられる（前の値の置換が見えない）ので読めないものとする
      if (t == "--match-head-commit") { if (g_match != "") g_unknown = 1; g_match = tokens[i + 1]; i += 2; continue }
      if (t ~ /^--match-head-commit=/) { if (g_match != "") g_unknown = 1; g_match = substr(t, 21); i++; continue }
      if (t == "-R" || t == "--repo") { g_repo = tokens[i + 1]; i += 2; continue }
      if (t ~ /^--repo=/) { g_repo = substr(t, 8); i++; continue }
      # コミットの件名・本文を上書きするフラグ（squash コミットの文面が PR と変わる）
      if (t == "-b" || t == "--body" || t == "-t" || t == "--subject" || t == "-F" ||
          t == "--body-file") { g_message = 1; i += 2; continue }
      if (t ~ /^--(body|subject|body-file)=/) { g_message = 1; i++; continue }
      if (t == "-A" || t == "--author-email") { i += 2; continue }
      if (t ~ /^--author-email=/) { i++; continue }
      if (substr(t, 1, 1) == "-") { g_unknown = 1; i++; continue }
      if (g_selector == "") g_selector = t
      else g_unknown = 1
      i++
    }
    # PR の指定と --repo の値も、決まった文字だけ（-A --match-head-commit $X のように、上の
    # 飛ばしをすり抜けた語を通さない）
    if (g_selector ~ /[^A-Za-z0-9._@\/:#+-]/ || g_repo ~ /[^A-Za-z0-9._\/:-]/) g_unknown = 1
    return 1
  }
') || merge_info_failed=1

# 検出の awk 自体が失敗したら、マージかどうかも分からない（素通しにしない）
[ "$merge_info_failed" = 1 ] && printf '%s' "$raw_cmd" | tr -d "\\\\\"'" | grep -Eq 'gh|merge' &&
  merge_ask 'コマンドを読み取れませんでした（検出の awk が失敗）。'
[ -n "$merge_info" ] && check_pr_merge "$merge_info"
# 読めない heredoc の印はマージの検出だけに使う（以降の git の検査には渡さない）
cmd=$(printf '%s\n' "$cmd" | tr -d '\005')


printf '%s' "$cmd" | grep -q 'git' || exit 0

# --- 検査対象の絞り込み -------------------------------------------------
# このフックはこのリポジトリのブランチ運用を守るためのもので、別リポジトリの
# 運用には関知しない。コマンド文字列だけを見て判定すると、先頭の cd や
# git -C を無視して「隣のリポジトリへの commit」までこのリポジトリのルールで
# ブロックしてしまうため、実行ディレクトリを解釈して対象を絞る。

session_gitdir=$(git rev-parse --git-common-dir 2>/dev/null) || exit 0
session_gitdir=$(cd "$session_gitdir" 2>/dev/null && pwd -P) || exit 0

# git のグローバルオプション（サブコマンドより前に置くもの）
GIT_OPT_WITH_VALUE='-C|-c|--git-dir|--work-tree|--namespace|--exec-path|--super-prefix|--config-env|--attr-source'
GIT_OPT_BOOL='--no-pager|--paginate|-p|-P|--bare|--no-replace-objects|--literal-pathspecs|--icase-pathspecs|--glob-pathspecs|--noglob-pathspecs|--no-advice|--no-lazy-fetch|--no-optional-locks'

# パスを絶対パスへ解決する。解決できなければ何も出力せず 1 を返す（= 判定不能）
resolve_dir() {
  _path=$1
  case $_path in
    '~') _path=$HOME ;;
    '~/'*) _path=$HOME/${_path#'~/'} ;;
    # 変数・コマンド置換はフックからは展開できない
    *'$'* | *'`'*) return 1 ;;
  esac
  case $_path in
    /*) (cd "$_path" 2>/dev/null && pwd -P) ;;
    *) (cd "$2" 2>/dev/null && cd "$_path" 2>/dev/null && pwd -P) ;;
  esac
}

# 指定パスが属するリポジトリの共通 git dir（worktree でも本体を指す）
gitdir_of() {
  (cd "$1" 2>/dev/null &&
    _g=$(git rev-parse --git-common-dir 2>/dev/null) &&
    cd "$_g" 2>/dev/null && pwd -P)
}

unquote() { printf '%s' "$1" | sed -e "s/^'\(.*\)'$/\1/" -e 's/^"\(.*\)"$/\1/'; }

# コマンドを区切り文字（; & && | || 改行 括弧）で分割する。クォートの中の
# 区切り文字は無視する（コミットメッセージ中の ; で切らないため）。
# 括弧はサブシェルの開始・終了として印を出す（cd の効果を閉じ括弧で戻すため）。
NL='
'
SUB_OPEN=$(printf '\001(')
SUB_CLOSE=$(printf '\001)')
# セグメントの終端。改行を区切りにすると、クォートの中の改行（複数行のコミット
# メッセージ、commit -m の heredoc）でセグメントが割れてしまうため、区切りは
# 専用の行で表す
SEG_END=$(printf '\001.')
# 絞り込みループ（サブシェル）から親へ渡す印。変数は引き継げないため行として出す
MARK_DIR=$(printf '\001dir')
MARK_HOOKSPATH=$(printf '\001hookspath')
MARK_ENV_BYPASS=$(printf '\001envbypass')
MARK_ALIAS=$(printf '\001alias')
MARK_INDIRECT=$(printf '\001indirect')
MARK_UNDECIDABLE=$(printf '\001undecidable')
# サブコマンドの前に、許可リストに無いグローバルオプションが残った形。
# 判定不能として弾くが、直し方が違うのでメッセージを分ける（#354）
MARK_UNKNOWN_OPT=$(printf '\001unknown-opt')
# コマンド名が置換で書かれている（判定不能）ことを seg_cmd 経由で伝える印
SUBST_CMD=$(printf '\001subst')
# コマンド位置に置かれた置換（`which git` … / $(which git) …）の終わり。
# 直後のセグメントは「何か分からないコマンドの引数」なので判定不能として扱う
SUBST_CMD_END=$(printf '\001substend')
# セグメントの区切りが && だったか、それ以外（; 改行 | & ||）だったか。
# && は「前が成功したときだけ次が走る」ので、直前の checkout の結果を前提にできる。
# ; などは前が失敗しても次が走るため、前提にすると
# `git checkout -b feat/x ; git commit …` が production 上で通ってしまう
SEP_AND=$(printf '\001sep&&')
SEP_SEQ=$(printf '\001sep')
# 上を絞り込みループから親へ渡す印（順序が意味を持つので $cmd に残す）
MARK_SEQ=$(printf '\001seqbreak')

# 上流の awk がコミットメッセージの本文の行頭に付ける印
MSG_LINE=$(printf '\002')

# このフックが検査しているサブコマンド。コマンド名が置換で書かれていて
# 判定できないとき、これが後ろに続くかどうかで「git かもしれない」を判断する
GUARDED_SUBCOMMAND_RE='(^|[[:space:]])(commit|push|merge|rebase|pull|cherry-pick|checkout|switch|branch|config|worktree|tag)([[:space:]]|$)'

# husky を環境変数から無効化する経路。HUSKY=0 は husky v9 が公式に用意した
# 無効化手段、GIT_CONFIG_* は -c を使わずに core.hooksPath を注入する経路
# （GIT_CONFIG_PARAMETERS は git 内部用だが、外から与えても効く）。
# 対象は**設定を注入できる変数だけ**。GIT_CONFIG_GLOBAL / GIT_CONFIG_SYSTEM /
# GIT_CONFIG_NOSYSTEM はグローバル・システム設定の読み先を変えるだけで、
# リポジトリローカルの core.hooksPath（husky が書く）を上書きできない（#315）
ENV_BYPASS_RE='(HUSKY=0([[:space:]]|;|$)|GIT_CONFIG_(COUNT|KEY_[0-9]+|VALUE_[0-9]+|PARAMETERS)=)'

segments=$(printf '%s' "$cmd" | awk '
  BEGIN {
    sq = sprintf("%c", 39); dq = sprintf("%c", 34); bs = sprintf("%c", 92)
    bt = sprintf("%c", 96)
    # 上流の awk がコミットメッセージの本文に付ける印。この行はデータであって
    # コマンドではないので、区切り・引用・置換のどれとしても読まない
    msg = sprintf("%c", 2)
    sub_open = sprintf("%c(", 1); sub_close = sprintf("%c)", 1)
    seg_end = sprintf("%c.", 1)
    subst_cmd_end = sprintf("%csubstend", 1)
    sep_and = sprintf("%csep&&", 1); sep_seq = sprintf("%csep", 1)
    # unwrap_pass が sh -c / eval の中身の終わりに置く印（コメントの終端）
    eoc = sprintf("%c", 3)
  }
  # セグメントは改行を含みうるので、1 件ごとに終端の行を添えて渡す
  function emit(s) { print s; print seg_end }
  # 置換の直前が「空白と（あれば）引用符」だけ（want を除く）か。
  # 引用符は sq / dq 経由で落とす。この awk 全体がシェルの単一引用符で囲まれており、
  # 正規表現リテラルに単一引用符を書くとそこで文字列が閉じてしまうため
  function at_cmd_pos(s, want) {
    gsub(/[ \t]/, "", s)
    gsub(sq, "", s)
    gsub(dq, "", s)
    return (s == want) ? 1 : 0
  }
  # 行末のバックスラッシュは行の継続。文字として残すと `git commit -m \` の
  # 次の行のメッセージが、値ではなく別のトークンとして読まれる
    # seg の中で ${ が閉じていないか（開きの数が } の数より多い）
    # ${ の外にある } は数えない（`echo } ${x:= #}` を「閉じている」と読まない）
    function in_param(text,    k, len, ch, d) {
      d = 0
      len = length(text)
      for (k = 1; k <= len; k++) {
        ch = substr(text, k, 1)
        if (ch == "$" && substr(text, k + 1, 1) == "{") { d++; k++; continue }
        if (ch == "}" && d > 0) d--
      }
      return d > 0
    }
    # 位置 pos と同じ行で、pos の時点で (( が開いているか。算術式の中の # は基数の
    # 指定（`(( 16#ff ))` / `(( 1 #2 ))`）で、コメントではない。閉じた (( )) の
    # 後ろの # はコメント（`(( x = 1 )) # …`。#404）
    function in_arith(pos,    k, line, o, c) {
      k = pos - 1
      while (k >= 1 && substr(all, k, 1) != "\n") k--
      line = substr(all, k + 1, pos - k - 1)
      o = gsub(/\(\(/, "", line); c = gsub(/\)\)/, "", line)
      return o > c
    }
    # text の位置 i の # が語の先頭に来ているか（= コメントの開始になりうるか）。
    # 直前が空白・改行・区切り（; & | (）で、それがエスケープされていないこと。
    # 行継続（\ + 改行）の直後は、継続の手前が語の区切りかどうかで決まる
    # （`a \<改行># x` はコメント、`a\<改行>#x` は a#x という 1 語）。
    # バックスラッシュは数えて偶奇で見る（`a\\ #` の空白はエスケープされていない）
    function hash_at_word_start(text, i,    p, k, nb) {
      if (i == 1) return 1
      p = substr(text, i - 1, 1)
      nb = 0; k = i - 2
      while (k >= 1 && substr(text, k, 1) == bs) { nb++; k-- }
      if (p == "\n" && nb % 2 == 1)
        return (k < 1 || substr(text, k, 1) ~ /[ \t\n;&|(]/)
      if (p !~ /[ \t\n;&|(]/) return 0
      return (nb % 2 == 0)
    }

    # 直前までの文字列 t の末尾の $ が、次のシングルクォートと組んで ANSI-C クォート
    # （$'"'"'…'"'"'）を開くか。$ がエスケープされている（\$'"'"'）とき、$$（PID）の 2 文字目の
    # とき、$ が前の $ に続くときは開かない（普通のシングルクォート）
    function ansi_open(t,    k, nb) {
      k = length(t)
      if (substr(t, k, 1) != "$") return 0
      nb = 0
      while (k - 1 - nb >= 1 && substr(t, k - 1 - nb, 1) == bs) nb++
      if (nb % 2 == 1) return 0
      if (nb == 0 && k > 1 && substr(t, k - 1, 1) == "$") return 0
      return 1
    }

  # 引用の中から切り出した置換の位置に置く語。値は実行するまで分からないので、
  # フラグにも有効なブランチ名にも見えない形にする
  BEGIN { subst_value = "__subst__" }
  function cont(i) { return (substr(all, i + 1, 1) == "\n") }
  # start から closer までの置換の中身に git の呼び出しがあるか。
  # ダブルクォートの中の置換を切り出すかどうかの判定に使う（切り出すのは
  # 中身が実際に git を実行する形のときだけ）
  function subst_has_git(start, closer,   e, j, ch, body, k, nl, ln, hd, mk) {
    e = subst_end(start, closer)
    if (e == 0) e = length(all) + 1
    body = ""
    for (j = start; j < e; j++) {
      ch = substr(all, j, 1)
      # 印の付いた行はコミットメッセージの本文（データ）。本文に書いた
      # `git commit -n` のような例や括弧を、置換の中身として数えない。
      # 数えると -m "$(cat <<EOF …)" の置換が切り出され、メッセージの値が
      # 空になって規約どおりのコミットが弾かれる（#299）
      if (ch == msg) {
        while (j < e && substr(all, j, 1) != "\n") j++
        body = body "\n"
        continue
      }
      body = body ch
    }
    # heredoc の本文（`cat <<EOF` に渡すデータの行）は数えない。数えると
    # `eval "$(cat <<EOF … EOF)"` の本文が置換の中身として切り出される
    nl = split(body, ln, "\n"); body = ""; hd = ""
    for (k = 1; k <= nl; k++) {
      if (hd != "") { mk = ln[k]; sub(/^\t+/, "", mk); if (mk == hd) hd = ""; continue }
      body = body ln[k] "\n"
      if (match(ln[k], /<<-?[ \t]*[^ \t;&|()<>]+/) && substr(ln[k], RSTART + 2, 1) != "<") {
        hd = substr(ln[k], RSTART, RLENGTH)
        sub(/^<<-?[ \t]*/, "", hd)
        # 外すのは引用符とバックスラッシュだけ（1 段目の heredoc_marker と同じ規則）
        gsub(/[\\"]/, "", hd); gsub(sq, "", hd)
        # 終端の行が実在するときだけ heredoc として読み飛ばす。1 段目が本文と終端を
        # 消したあとの名残りや、引用の中・算術式の << で後ろを丸ごと落とさないため
        for (j = k + 1; j <= nl; j++) { mk = ln[j]; sub(/^\t+/, "", mk); if (mk == hd) break }
        if (j > nl) hd = ""
      }
    }
    # git の直前に来うるもの: 区切り・空白・改行・引用符・バッククォート、
    # パス（/usr/bin/git）、alias を外す \git（#400）
    return (body ~ /(^|[ \t\n;&|(`"\/\\])git[ \t]/ || body ~ ("(^|" sq ")git[ \t]")) ? 1 : 0
  }
  # start から始まる置換（closer が ")" なら $( … )、バッククォートなら ` … `）の
  # 閉じの位置。閉じが無ければ 0。
  # 中の引用・入れ子の置換を追う（#393）。追わないと、中に書いた引用符や ) を
  # 外側の引用の閉じ・置換の閉じとして読み、`echo "x `date`" && git push …` や
  # `-m "feat: $(echo ")")" && git push …` の後続のコマンドを引用の中に飲み込む
  function subst_end(start, closer,   j, k, d, ch, q2, len) {
    d = 1; q2 = ""; len = length(all)
    for (j = start; j <= len; j++) {
      ch = substr(all, j, 1)
      if (ch == msg) {
        while (j <= len && substr(all, j, 1) != "\n") j++
        continue
      }
      if (q2 == sq) { if (ch == sq) q2 = ""; continue }
      if (ch == bs) { j++; continue }
      # バッククォートの置換は、最初のエスケープされていないバッククォートで閉じる
      if (closer == bt) { if (ch == bt) return j; continue }
      if (ch == "$" && substr(all, j + 1, 1) == "(") {
        k = subst_end(j + 2, ")")
        if (k == 0) return 0
        j = k
        continue
      }
      if (ch == bt) {
        k = subst_end(j + 1, bt)
        if (k == 0) return 0
        j = k
        continue
      }
      if (q2 == dq) { if (ch == dq) q2 = ""; continue }
      if (ch == sq || ch == dq) { q2 = ch; continue }
      if (ch == "(") d++
      else if (ch == ")") { d--; if (d == 0) return j }
    }
    return 0
  }
  { all = all $0 "\n" }
  END {
    q = ""; seg = ""; n = length(all)
    for (i = 1; i <= n; i++) {
      c = substr(all, i, 1)
      # メッセージ本文の行は行末まで素通しでセグメントへ足す。引用の状態も
      # 変えない（-m "$(cat <<EOF …)" の値の途中に現れるため）
      if (c == msg) {
        # 印は落とさずに残す。行単位で見る後段（commit -n の検出）も
        # 「この行はメッセージ」と分かる必要がある
        seg = seg c
        j = i + 1
        while (j <= n && substr(all, j, 1) != "\n") { seg = seg substr(all, j, 1); j++ }
        i = j - 1
        continue
      }
      # 展開した中身の終わりの印は、コメントの終端としてだけ使う（下の # の分岐）
      if (c == eoc) continue
      if (q == sq) { seg = seg c; if (c == sq) q = ""; continue }
      # ANSI-C クォート（$'"'"'…'"'"'）。中の \'"'"' は閉じではない（#404）
      if (q == "A") {
        seg = seg c
        if (c == bs) { seg = seg substr(all, i + 1, 1); i++ }
        else if (c == sq) q = ""
        continue
      }
      if (q == dq) {
        if (c == bs) { if (cont(i)) { i++; continue }
                       seg = seg c substr(all, i + 1, 1); i++; continue }
        # ダブルクォートの中でも $( … ) とバッククォートはシェルが評価する。
        # 区切らないと `echo "$(git commit -n -m wip)"` の中身が外側の echo の
        # 一部として読まれ、検査から丸ごと落ちる（シングルクォートの中は
        # 評価されないので、上の q == sq の分岐は今までどおり素通しでよい）。
        #
        # ただし中身が git でないなら区切らない。`git commit -m "$(cat <<EOF …)"`
        # の置換まで切り出すと、メッセージの値が git のセグメントから消えて
        # 規約どおりのコミットでも弾かれる
        if (c == "$" && substr(all, i + 1, 1) == "(" && subst_has_git(i + 2, ")")) {
          depth++
          at_cmd[depth] = at_cmd_pos(seg, "")
          restore_dq[depth] = 1
          # 外側のセグメントはここで切らずに取っておき、置換を閉じたあとに続きを
          # 繋ぐ（置換のあった位置には subst_value を置く）。ここで切ると、
          #   - 開いたままの引用符が残り、後段（cmd_flags）が閉じを探して後続の
          #     コマンドまで値として飲み込む（#390）
          #   - 置換より後ろ（`…$(git …)" --no-verify` / `-b "$(git …)_bad"`）が
          #     git を含まない別のセグメントになり、検査から落ちる
          # 置換の中身は、外側より先に独立したセグメントとして出る
          saved_seg[depth] = seg; seg = ""
          emit(sub_open)
          q = ""
          i++
          continue
        }
        if (c == bt && subst_has_git(i + 1, bt)) {
          bt_dq = 1
          bt_at_cmd = at_cmd_pos(seg, "")
          bt_saved_seg = seg; seg = ""
          emit(sub_open)
          bt_open = 1
          q = ""
          continue
        }
        # git を含まない置換は切り出さず、閉じまでを値の一部としてそのまま足す。
        # 1 文字ずつ読むと、中の " を外側の引用の閉じとして読んでしまう（#393）
        # 中にさらに置換（$( / バッククォート）がある形は、1 文字ずつ読む従来の経路に
        # 任せる。丸ごと足すと、中の置換に書いた git が検査から消える
        if ((c == "$" && substr(all, i + 1, 1) == "(") || c == bt) {
          e = (c == bt) ? subst_end(i + 1, bt) : subst_end(i + 2, ")")
          k = (c == bt) ? i + 1 : i + 2
          inner = (e > 0) ? substr(all, k, e - k) : ""
          if (e > 0 && index(inner, bt) == 0 && index(inner, "$(") == 0) {
            seg = seg substr(all, i, e - i + 1)
            i = e
            continue
          }
        }
        seg = seg c
        if (c == dq) q = ""
        continue
      }
      if (c == bs) { if (cont(i)) { i++; continue }
                     seg = seg c substr(all, i + 1, 1); i++; continue }
      if (c == sq || c == dq) {
        q = (c == sq && ansi_open(seg)) ? "A" : c
        seg = seg c
        continue
      }
      # 引用の外で語の先頭に来た # から行末まではコメント。落とさないと、コメント中の
      # 語が refspec やフラグとして読まれる（`git push origin feat/x # not to production`
      # が production への push に見える。#298）。語の途中の #（`fix#12`）と引用の中の #
      # （`-m "fix: #12"`）はコメントではない。heredoc_marker と同じ規則。
      # 終端は改行のほか、sh -c / eval を展開した中身の終わり（eoc）と、
      # バッククォートの置換の閉じ（シェルは置換の文字列を先に切り出す）
      #
      # 「語の先頭」は直前の生の文字だけでは決まらない。次の形の # はコメントではなく、
      # シェルは行の続きを実行する。コメントとして落とすと、続きが検査から丸ごと消える:
      #   - 直前の空白がエスケープされている（`a\ #; git commit -n`）
      #   - 行継続の直後（`a\<改行>#b; …`）
      #   - ${ … } の中（`${x:= #}; …`）
      #   - (( … )) の中（`(( 1 #2 )); …`）
      # 判定に迷う形はコメント扱いしない（検査する側へ倒す）
      # 語の先頭の判定は hash_at_word_start（unwrap_pass と同じ）。区切り（;#）の直後、
      # 行継続の直後の行頭、閉じた (( )) の後ろもコメントの開始になる（#404）
      if (c == "#" && hash_at_word_start(all, i) && !in_param(seg) && !in_arith(i)) {
        j = i
        while (j <= n) {
          ch = substr(all, j, 1)
          if (ch == "\n" || ch == eoc || (bt_open && ch == bt)) break
          j++
        }
        i = j - 1
        continue
      }
      if (c == "(" || c == ")") {
        if (c == "(") {
          # $( … ) がコマンド位置に来ているか。直前が「空白と（あれば）引用符 + $」
          # だけなら、置換の結果がコマンド名になる。`echo $(date)` の $ は
          # 引数の位置なので対象外
          depth++
          at_cmd[depth] = at_cmd_pos(seg, "$")
          restore_dq[depth] = 0; restore_arg[depth] = 0
          # 引数の位置の置換（`git push $(git remote) production`）は、外側の
          # コマンドをここで切らずに取っておき、閉じたあとに続きを繋ぐ。
          # 切ると置換より後ろ（production）が git を含まない別のセグメントになり、
          # 検査から落ちる（#393）。ダブルクォートの中の置換と同じ扱い
          #
          # 置換の値は、中で git を呼ぶなら __subst__（ダブルクォートの中の
          # "$(git branch --show-current)" と同じ扱い）、呼ばないなら $ を残した
          # $__subst__ にする。$ が残っていれば、push 先の検査が「判定できない宛先」
          # として止める（`git push origin $(echo production)`。#237）
          if (!at_cmd[depth] && seg ~ /\$$/) {
            saved_seg[depth] = substr(seg, 1, length(seg) - 1)
            restore_arg[depth] = 1
            arg_value[depth] = subst_has_git(i + 1, ")") ? subst_value : "$" subst_value
          } else emit(seg)
          seg = ""
          emit(sub_open)
        } else {
          emit(seg); seg = ""
          emit(sub_close)
          if (depth > 0) {
            if (at_cmd[depth]) emit(subst_cmd_end)
            # ダブルクォートの中から入った置換なら、閉じたあとは再び引用の中
            if (restore_dq[depth]) {
              q = dq; seg = saved_seg[depth] subst_value; restore_dq[depth] = 0
            }
            if (restore_arg[depth]) {
              seg = saved_seg[depth] arg_value[depth]; restore_arg[depth] = 0
            }
            depth--
          }
        }
        continue
      }
      # バッククォートも $( ) と同じくコマンド置換。区切らないと
      # `git push origin production` が前のコマンドの一部として埋もれる
      if (c == bt) {
        if (!bt_open) bt_at_cmd = at_cmd_pos(seg, "")
        # 引数の位置の置換（`git push `git remote` production`）は外側を切らずに
        # 取っておく。$( … ) の restore_arg と同じ理由（#393）
        if (!bt_open && !bt_at_cmd) {
          bt_saved_seg = seg; bt_arg = 1
          bt_value = subst_has_git(i + 1, bt) ? subst_value : "$" subst_value
        }
        else emit(seg)
        seg = ""
        emit(bt_open ? sub_close : sub_open)
        if (bt_open && bt_at_cmd) emit(subst_cmd_end)
        # ダブルクォートの中から始まったバッククォートなら、閉じたあとは引用の中へ戻る
        if (bt_open && bt_dq) { q = dq; seg = bt_saved_seg subst_value; bt_dq = 0 }
        if (bt_open && bt_arg) { seg = bt_saved_seg bt_value; bt_arg = 0 }
        bt_open = 1 - bt_open
        continue
      }
      # 2>&1 や &> はリダイレクトであってコマンドの区切りではない。
      # 区切り扱いすると `git push 2>&1` が `git push 2>` になり判定から外れる
      if (c == "&" && (seg ~ />[[:space:]]*$/ || substr(all, i + 1, 1) == ">")) {
        seg = seg c
        continue
      }
      if (c == ";" || c == "\n" || c == "&" || c == "|") {
        emit(seg); seg = ""
        doubled = (substr(all, i + 1, 1) == c)
        if ((c == "&" || c == "|") && doubled) i++
        # 区切りの種類を印として残す。&& だけが「前が成功したとき」を保証する
        emit((c == "&" && doubled) ? sep_and : sep_seq)
        continue
      }
      seg = seg c
    }
    emit(seg)
  }
')

# cd / pushd の引数（最初の 1 語）を target に入れる。
# クォート付きのパスは閉じクォートまでを 1 引数として取る。
# 空白までで切ると `cd "/path/with spaces"` が解決できず、
# 別リポジトリなのに検査対象に残ってしまう
first_arg() {
  target=$1
  target=${target#"${target%%[![:space:]]*}"}
  case $target in
    (\'*) target=${target#\'}; target=${target%%\'*} ;;
    (\"*) target=${target#\"}; target=${target%%\"*} ;;
    (*) target=${target%%[[:space:]]*} ;;
  esac
}

# pushd のディレクトリスタックの区切りと、中身が分からなくなったことを表す印
PD_SEP=$(printf '\001')
PD_UNKNOWN='?'

# このリポジトリを対象にした git 呼び出しだけを残す。cd の効果は後続の
# セグメントへ引き継ぐが、サブシェルを抜けたら元へ戻す。戻さないと
# `(cd /other && git status) && git commit` の commit まで別リポジトリ扱いになり、
# production への直接コミットを素通しする抜け道になる。
cmd=$(printf '%s\n' "$segments" | {
  work_dir=$(pwd -P)
  prev_dir=$work_dir
  dir_stack=''
  # pushd / popd のスタック（新しい順。各要素の後ろに PD_SEP）。
  # cd と同じく追跡しないと、`pushd <別リポジトリ> && git commit …; popd` に
  # このリポジトリの規約を当ててしまう（#315）
  pd_stack=''
  buf=''
  # コマンド位置の置換（`which git` … / $(which git) …）の直後を待っている状態。
  # 区切りを跨いだら「別のコマンド」なので降ろす
  pending_subst=''

  # awk は 1 セグメントを「本体の行 + 終端の行」で渡す。行単位で読み直すと
  # クォートの中の改行でセグメントが割れ、commit -m の heredoc やコミット
  # メッセージの 2 行目以降が丸ごと検査から落ちる
  while IFS= read -r line; do
    if [ "$line" != "$SEG_END" ]; then
      buf=$buf$line$NL
      continue
    fi
    seg=${buf%"$NL"}
    buf=''

    case $seg in
      ("$SUB_OPEN")
        dir_stack="$work_dir$NL$prev_dir$NL$pd_stack$NL$dir_stack"
        continue
        ;;
      ("$SUB_CLOSE")
        if [ -n "$dir_stack" ]; then
          work_dir=${dir_stack%%"$NL"*}
          dir_stack=${dir_stack#*"$NL"}
          prev_dir=${dir_stack%%"$NL"*}
          dir_stack=${dir_stack#*"$NL"}
          pd_stack=${dir_stack%%"$NL"*}
          dir_stack=${dir_stack#*"$NL"}
        fi
        continue
        ;;
      ("$SUBST_CMD_END")
        pending_subst=1
        continue
        ;;
      ("$SEP_AND")
        pending_subst=''
        after_and=1
        continue
        ;;
      ("$SEP_SEQ")
        # && の直後の改行は区切りではない（`a &&⏎b` はシェル上 && で繋がっている）
        [ -n "$after_and" ] && continue
        # && 以外の区切り。前のコマンドが失敗しても次が走るので、
        # 直前のブランチ切り替えを前提にできないことを後段へ伝える
        pending_subst=''
        printf '%s\n' "$MARK_SEQ"
        continue
        ;;
    esac

    seg=${seg#"${seg%%[![:space:]]*}"}
    seg=${seg%"${seg##*[![:space:]]}"}
    [ -n "$seg" ] && after_and=''
    [ -z "$seg" ] && continue

    # 印だけで始まるセグメントはコミットメッセージの本文（データ）。
    # コマンドとして読むと、本文に書いた `git commit -n` のような例が
    # 「置換で書かれた git」に見えてしまう。件名の検証は $raw_cmd 側で行う
    case $seg in
      ("$MSG_LINE"*) continue ;;
    esac

    # コマンド位置の置換の直後は「何か分からないコマンドの引数」。
    # `which git` commit -n -m wip の commit … がここに来る。
    # 置換というだけで止めると `which node` script.js のような git と無関係な
    # 呼び出しまで巻き込むので、このフックが見ているサブコマンドが
    # 引数に現れるときだけ判定不能として扱う（seg_cmd 側の判定と同じ基準）
    if [ -n "$pending_subst" ]; then
      pending_subst=''
      if printf '%s' "$seg" | grep -Eq "$GUARDED_SUBCOMMAND_RE" &&
        { [ -z "$work_dir" ] ||
          [ "$(gitdir_of "$work_dir")" = "$session_gitdir" ]; }; then
        printf '%s\n' "$MARK_UNDECIDABLE"
        continue
      fi
    fi

    case $seg in
      (cd | cd[[:space:]]*)
        first_arg "${seg#cd}"
        last_dir=$work_dir
        case $target in
          ('') work_dir=$HOME ;;
          ('-') work_dir=$prev_dir ;;
          (*) work_dir=$(resolve_dir "$target" "$work_dir") || work_dir='' ;;
        esac
        prev_dir=$last_dir
        continue
        ;;
      (pushd | pushd[[:space:]]*)
        first_arg "${seg#pushd}"
        # `pushd > /dev/null` のリダイレクトは引数ではない
        case $target in
          ([\<\>]* | [0-9][\<\>]*) target='' ;;
        esac
        last_dir=$work_dir
        case $target in
          ('')
            # 引数なしはスタックの先頭と現在地の入れ替え。空なら何も起きない
            if [ -n "$pd_stack" ]; then
              pd_top=${pd_stack%%"$PD_SEP"*}
              if [ "$pd_top" = "$PD_UNKNOWN" ]; then
                work_dir=''
              else
                pd_stack="$work_dir$PD_SEP${pd_stack#*"$PD_SEP"}"
                work_dir=$pd_top
              fi
            fi
            ;;
          ([-+]*)
            # -n（移動しない）や +N / -N（回転）は追わない。以降は現在地もスタックも
            # 判定不能として、安全側（検査対象に残す）に倒す
            work_dir=''
            pd_stack="$PD_UNKNOWN$PD_SEP"
            ;;
          (*)
            pd_stack="$work_dir$PD_SEP$pd_stack"
            work_dir=$(resolve_dir "$target" "$work_dir") || work_dir=''
            ;;
        esac
        prev_dir=$last_dir
        continue
        ;;
      (popd | popd[[:space:]]*)
        last_dir=$work_dir
        if printf '%s' "${seg#popd}" | grep -Eq '(^|[[:space:]])[-+]'; then
          work_dir=''
          pd_stack="$PD_UNKNOWN$PD_SEP"
        elif [ -n "$pd_stack" ]; then
          # スタックが空の popd は失敗して現在地が変わらないので、何もしない
          pd_top=${pd_stack%%"$PD_SEP"*}
          if [ "$pd_top" = "$PD_UNKNOWN" ]; then
            work_dir=''
          else
            pd_stack=${pd_stack#*"$PD_SEP"}
            work_dir=$pd_top
          fi
        fi
        prev_dir=$last_dir
        continue
        ;;
    esac

    # 検査対象は「コマンドとして git を実行するセグメント」だけ。セグメント全体の
    # 部分一致にすると、gh pr create --body '... git push ...' のように本文へ
    # コマンド例を引用しただけで規約違反として弾いてしまう
    seg_cmd=$(printf '%s' "$seg" | awk -v subst_cmd="$SUBST_CMD" '
      BEGIN { sq = sprintf("%c", 39); dq = sprintf("%c", 34); bs = sprintf("%c", 92) }
      {
        # クォートを跨いでトークンへ分割する。空白区切りで読むと
        # `FOO='"'"'a b'"'"' git commit` の値の空白で語がずれ、コマンド語を取り違える
        n = 0; q = ""; tok = ""; len = length($0)
        for (i = 1; i <= len; i++) {
          c = substr($0, i, 1)
          if (q != "") { if (c == q) q = ""; else tok = tok c; continue }
          if (c == bs && i < len) { i++; tok = tok substr($0, i, 1); continue }
          if (c == sq || c == dq) { q = c; continue }
          if (c == " " || c == "\t") { if (tok != "") T[++n] = tok; tok = ""; continue }
          tok = tok c
        }
        if (tok != "") T[++n] = tok

        for (i = 1; i <= n; i++) {
          t = T[i]
          # 環境変数の前置き（FOO=bar git … / env FOO=bar git …）は読み飛ばす
          if (t ~ /^[A-Za-z_][A-Za-z_0-9]*=/) continue
          sub(/^.*\//, "", t)
          if (t == "env") { skip_env = 1; in_wrapper = 1; wrapper = t; continue }
          if (skip_env && (t == "-" || t == "-i" || t == "--ignore-environment" ||
                           t == "-0" || t == "--null")) continue
          if (skip_env && (t == "-u" || t == "--unset")) { i++; continue }
          # ラッパーが取るオプションも読み飛ばす。ラッパー名の直後を
          # コマンド名として確定すると、`sudo -u root git commit -n` の -u や
          # `command -p git commit -n` の -p が seg_cmd になり、git と判定されない。
          # 値を別トークンで取るかどうかはラッパーごとに違う（sudo の -p は
          # プロンプト文字列を取るが、command / time の -p は値を取らない）
          if (in_wrapper && substr(t, 1, 1) == "-" && t != "-") {
            if (wrapper == "sudo" && (t == "-u" || t == "-g" || t == "-p" ||
                t == "-C" || t == "-r" || t == "-t" || t == "-U" || t == "-h" ||
                t == "--user" || t == "--group" || t == "--prompt" ||
                t == "--close-from" || t == "--role" || t == "--type" ||
                t == "--other-user" || t == "--host")) i++
            else if (wrapper == "time" && (t == "-f" || t == "-o" ||
                t == "--format" || t == "--output")) i++
            else if (wrapper == "exec" && t == "-a") i++
            continue
          }
          # 実行を包むだけの語（gh 側の判定と同じ一覧）と、シェルの予約語を読み飛ばす。
          # セグメント先頭のトークンだけを見ていると `command git commit -n` /
          # `{ git commit -n; }` / `if true; then git commit -n; fi` が
          # 「git ではない」と判定され、--no-verify 禁止・コミットメッセージ規約・
          # production への直接コミット禁止の全部が丸ごと外れる
          if (t == "command" || t == "exec" || t == "nohup" || t == "sudo" ||
              t == "time" || t == "builtin") { in_wrapper = 1; wrapper = t; continue }
          if (t == "!" || t == "{" || t == "}" || t == "if" || t == "then" ||
              t == "elif" || t == "else" || t == "fi" || t == "while" ||
              t == "until" || t == "do" || t == "done") continue
          # 変数・コマンド置換で書かれたコマンドは、何が実行されるのか検査できない。
          # 素通しすると `g=git; $g commit -n -m wip` で検査を丸ごと外せる。
          # ただし置換というだけで止めると `$NODE scripts/x.mjs` のような
          # git と無関係なコマンドまで巻き込むので、このフックが見ている
          # サブコマンドが後ろに続くときだけ判定不能として扱う
          if (t ~ /[$]/ || t ~ /`/) {
            for (k = i + 1; k <= n; k++) {
              if (T[k] ~ /^(commit|push|merge|rebase|pull|cherry-pick|checkout|switch|branch|config|worktree|tag)$/) {
                print subst_cmd
                exit
              }
            }
            print t
            break
          }
          print t
          break
        }
        exit
      }')

    # 置換で書かれたコマンド名は deny（サブコマンドの置換と同じ扱い）。
    # ただし「このリポジトリで git を実行するコマンドだけを見る」方針は保つ。
    # git -C は解決できない（何のコマンドか分からない）ので cd の効果だけで見る
    if [ "$seg_cmd" = "$SUBST_CMD" ]; then
      if [ -n "$work_dir" ] &&
        [ "$(gitdir_of "$work_dir")" != "$session_gitdir" ]; then
        continue
      fi
      printf '%s\n' "$MARK_UNDECIDABLE"
      continue
    fi

    if [ "$seg_cmd" != "git" ]; then
      # 環境変数の設定は git とは別のセグメントに書ける（`export HUSKY=0; git commit`）。
      # git を含むセグメントだけを見ていると、この形の無効化が素通りする。
      # ただし後続へ効くのは export と代入だけのセグメントで、`HUSKY=0 yarn install`
      # のような 1 回限りの前置きは git に影響しない（CI で普通に使う形）。
      # 誤検出を避けるため、git を含まないセグメントの 1 行目だけを見る
      env_only=$(printf '%s' "$seg" | head -1 | tr -d "\"'")
      if printf '%s' "$env_only" | grep -Eqi "^export([[:space:]]+[^[:space:]]+)*[[:space:]]+$ENV_BYPASS_RE" ||
        { printf '%s' "$env_only" |
          grep -Eq '^([A-Za-z_][A-Za-z_0-9]*=[^[:space:]]*[[:space:]]*)+$' &&
          printf '%s' "$env_only" | grep -Eqi "$ENV_BYPASS_RE"; }; then
        printf '%s\n' "$MARK_ENV_BYPASS"
      fi

      # 間接実行は中身を検査できない。xargs へ git を渡す形と、パイプで
      # シェルへ流し込む形（引数の無い sh / bash）はユーザーに確認する
      case $seg_cmd in
        (xargs)
          printf '%s' "$seg" | grep -Eq '(^|[[:space:]])git([[:space:]]|$)' &&
            printf '%s\n' "$MARK_INDIRECT"
          ;;
        (sh | bash | zsh | dash | ksh)
          [ "$(printf '%s' "$seg" | awk '{ print NF; exit }')" = "1" ] &&
            printf '%s\n' "$MARK_INDIRECT"
          ;;
        # eval / source は文字列をそのまま実行する。リテラルなら上の
        # unwrap_pass で展開済みなので、ここへ来るのは中身を静的に読めない形
        # （eval "$(cat <<EOF …)" など）だけ
        (eval | source | .)
          printf '%s' "$seg" | grep -Eq '(^|[[:space:]])git([[:space:]]|$)' &&
            printf '%s\n' "$MARK_INDIRECT"
          ;;
      esac
      continue
    fi

    # /usr/bin/git のような絶対パス呼び出しを `git` へ正規化する。
    # 以降の判定は全て `git <サブコマンド>` の形を見るため、ここで揃えないと
    # パス付きの呼び出しだけが検査を素通りする
    seg=$(printf '%s' "$seg" |
      sed -E 's#(^|[[:space:]])[^[:space:]]*/git([[:space:]]|$)#\1git\2#g')

    # クォートやバックスラッシュで書かれたフラグ（"-m" / '-c' / \-m /
    # --no\-verify）を素の形へ揃える。シェルはどれも同じフラグとして渡すが、
    # 揃えないとトークンの一致も `git <サブコマンド>` の形も外れ、
    # その書き方だけが検査を素通りする
    seg=$(printf '%s' "$seg" | awk '
      BEGIN {
        sq = sprintf("%c", 39); dq = sprintf("%c", 34); bs = sprintf("%c", 92)
        bt = sprintf("%c", 96)
      }

      # クォートとバックスラッシュを取り除いた形。フラグに見えなければ空を返す
      # （値まで含んだ形 "-m wip" や --message=feat:\ x はフラグではない）
      function flagform(t,   c, r, i, ch) {
        c = substr(t, 1, 1)
        if ((c == sq || c == dq) && length(t) > 2 && substr(t, length(t), 1) == c)
          t = substr(t, 2, length(t) - 2)
        r = ""
        for (i = 1; i <= length(t); i++) {
          ch = substr(t, i, 1)
          if (ch == bs && i < length(t)) { i++; ch = substr(t, i, 1) }
          r = r ch
        }
        return (r ~ /^-[^ \t]*$/) ? r : ""
      }

      # 空白を含まないトークンは引用を剥がした形へ揃える。git 'commit' /
      # co"mmit" / c\ommit のような表記ゆれがサブコマンドの判定から外れていた
      function unqtok(t,   r, i, ch) {
        r = ""
        for (i = 1; i <= length(t); i++) {
          ch = substr(t, i, 1)
          if (ch == bs && i < length(t)) { i++; r = r substr(t, i, 1); continue }
          if (ch == sq || ch == dq) continue
          r = r ch
        }
        return r
      }

      function norm(t,   f, u) {
        f = flagform(t)
        if (f != "") return f
        u = unqtok(t)
        # 空白を含む値（コミットメッセージ等）は元のまま。引用を剥がすと
        # トークンの境界が変わってしまう
        #
        # 剥がした結果に引用符が残る形（エスケープされた引用符を含む値）も元のまま。
        # 釣り合わない引用符を 1 つだけ残すと、後段がそれを「開き」と読んで
        # 次の行まで値として扱う
        return (u == "" || u ~ /[ \t]/ || index(u, sq) > 0 || index(u, dq) > 0) ? t : u
      }

      # 引用の入れ子を追う。ctx は外側から順に並べた文脈（S: シングルクォート、
      # A: ANSI-C クォート、D: ダブルクォート、P: $( … )、V: ${ … }、B: バッククォート）。
      # 引用の状態は行をまたいで持ち越すので、読みがシェルとずれると、ずれたまま次の
      # 行まで「値の続き」として読んでしまう。" の中の $( … ) に書いた " と、
      # ANSI-C クォートの中のエスケープされた引用符を閉じとして数えない。
      # 戻り値は、c に続けて読み飛ばす文字数（エスケープされた 1 文字など）
      function qstep(c, nxt,   top) {
        top = substr(ctx, length(ctx), 1)
        if (top == "S") { if (c == sq) qpop(); return 0 }
        if (top == "A") {
          if (c == bs) return 1
          if (c == sq) qpop()
          return 0
        }
        if (c == bs) return 1
        if (top == "D") {
          if (c == dq) qpop()
          else if (c == "$" && nxt == "(") { ctx = ctx "P"; return 1 }
          else if (c == "$" && nxt == "{") { ctx = ctx "V"; return 1 }
          else if (c == bt) ctx = ctx "B"
          return 0
        }
        # ${ … } の中では " が入れ子の引用を開く（"${x:-"a b"}"）
        if (top == "V") {
          if (c == "}") qpop()
          else if (c == dq) ctx = ctx "D"
          else if (c == "$" && nxt == "(") { ctx = ctx "P"; return 1 }
          return 0
        }
        # P / B: 中はコマンドなので、引用符は新しい引用を開く
        if (top == "P" && c == ")") { qpop(); return 0 }
        if (top == "B" && c == bt) { qpop(); return 0 }
        if (c == sq) ctx = ctx "S"
        else if (c == dq) ctx = ctx "D"
        else if (c == "(" && top == "P") ctx = ctx "P"
        else if (c == "$" && nxt == sq) { ctx = ctx "A"; return 1 }
        return 0
      }
      function qpop() { ctx = substr(ctx, 1, length(ctx) - 1) }
      # 引用の外で、c が引用を開くなら ctx に積む。戻り値は qstep と同じ
      function qopen(c, nxt) {
        if (c == sq) { ctx = "S"; return 0 }
        if (c == dq) { ctx = "D"; return 0 }
        if (c == "$" && nxt == sq) { ctx = "A"; return 1 }
        return -1
      }

      # 引用の状態（ctx）は行をまたいで持ち越す。セグメントは複数行になりうる
      # （複数行の -m、commit -m の heredoc）。行ごとに初期化すると、最終行の
      # 閉じクォート（`本文"` / `)"`）が「開き」として読まれて剥がされ、後段
      # （cmd_flags）が閉じを探して後続のコマンドまで値として飲み込む（#390）。
      # 前の行から続く引用の中で始まったトークンは、値の一部なので元のまま出す
      function put(t, keep) {
        out = out (out == "" ? "" : " ") (keep ? t : norm(t))
      }

      {
        tok = ""; out = ""; n = length($0)
        raw = (ctx != "")
        for (i = 1; i <= n; i++) {
          c = substr($0, i, 1)
          nxt = substr($0, i + 1, 1)
          if (ctx != "") {
            tok = tok c
            if (qstep(c, nxt)) { tok = tok nxt; i++ }
            continue
          }
          if (c == bs) { tok = tok c nxt; i++; continue }
          skip = qopen(c, nxt)
          if (skip >= 0) { tok = tok c; if (skip) { tok = tok nxt; i++ }; continue }
          if (c == " " || c == "\t") {
            if (tok != "") { put(tok, raw); tok = ""; raw = 0 }
            continue
          }
          tok = tok c
        }
        # 引用が閉じないまま行が終わったトークンも、値の途中なので元のまま出す
        if (tok != "") put(tok, raw || ctx != "")
        print out
      }
    ')

    # git -C / --git-dir はセグメント単位で実行ディレクトリを上書きする
    git_dir_opt=$(printf '%s' "$seg" | awk '
      BEGIN { sq = sprintf("%c", 39); dq = sprintf("%c", 34) }
      # クォート付きの値は閉じクォートまで連結して 1 引数として返す
      function argval(j,   v, q, n) {
        v = $(j + 1)
        q = substr(v, 1, 1)
        if (q != sq && q != dq) return v
        n = j + 1
        while (!(length(v) > 1 && substr(v, length(v), 1) == q) && n < NF) {
          n++
          v = v " " $n
        }
        if (length(v) > 1 && substr(v, length(v), 1) == q) {
          v = substr(v, 2, length(v) - 2)
        }
        return v
      }
      {
        for (i = 1; i <= NF; i++) {
          if ($i != "git") continue
          for (j = i + 1; j <= NF; j++) {
            t = $j
            if (substr(t, 1, 1) != "-") break
            if (t == "-C" || t == "--git-dir") { print argval(j); exit }
            if (t ~ /^--git-dir=/) { sub(/^--git-dir=/, "", t); print t; exit }
            if (t == "-c" || t == "--work-tree" || t == "--namespace" ||
                t == "--exec-path" || t == "--super-prefix") j++
          }
          # セグメントは複数行になりうる（commit -m の heredoc）。最初の git
          # 呼び出しだけを見ないと、メッセージ本文の `git -C /other` で
          # 検査対象から外れてしまう
          exit
        }
      }
    ')

    target_dir=$work_dir
    if [ -n "$git_dir_opt" ]; then
      target_dir=$(resolve_dir "$(unquote "$git_dir_opt")" "$work_dir") || target_dir=''
    fi

    # 実行ディレクトリを特定できないときは安全側に倒して検査対象に残す
    if [ -n "$target_dir" ] && [ "$(gitdir_of "$target_dir")" != "$session_gitdir" ]; then
      continue
    fi

    # -c core.hooksPath=... は husky（commitlint / lint-staged）を無効化する。
    # 下でグローバルオプションを剥がす前に見ないと素通りするが、セグメント全体の
    # 部分一致にすると `git commit -m 'docs: -c core.hooksPath について'` でも当たる。
    # サブコマンドより前に置かれた -c / --config-env の値だけを見る。
    # 設定キーは大文字小文字を区別しないので、比較も区別しない
    #
    # 値を取るオプションの一覧は GIT_OPT_WITH_VALUE を正にする。ここに書き写すと、
    # 足したオプションの反映漏れで走査が途中で止まり、その後ろの -c を見落とす
    # （`git --attr-source HEAD -c core.hooksPath=… commit` が素通りしていた）
    conf_values=$(printf '%s' "$seg" |
      awk -v with_value="|$GIT_OPT_WITH_VALUE|" '
      {
        for (i = 1; i <= NF; i++) {
          if ($i != "git") continue
          for (j = i + 1; j <= NF; j++) {
            t = $j
            if (substr(t, 1, 1) != "-") break
            if (t == "-c" || t == "--config-env") { print $(j + 1); j++; continue }
            if (t ~ /^--config-env=/) { sub(/^--config-env=/, "", t); print t; continue }
            if (index(with_value, "|" t "|") > 0) j++
          }
          exit
        }
      }
    ')
    if printf '%s\n' "$conf_values" | tr -d "\"'" | grep -qi '^core\.hookspath'; then
      printf '%s\n' "$MARK_HOOKSPATH"
    fi

    # git -c alias.ci='commit --no-verify' ci のように、その場で alias を定義して
    # 呼ぶ形はサブコマンドが git の既知コマンドに見えず、検査が丸ごと外れる
    if printf '%s\n' "$conf_values" | tr -d "\"'" | grep -qi '^alias\.'; then
      printf '%s\n' "$MARK_ALIAS"
    fi

    # 環境変数の前置きでも husky は無効化できる。HUSKY=0 は husky v9 が公式に用意した
    # 無効化手段、GIT_CONFIG_* は -c を使わずに core.hooksPath を注入する経路。
    # git より前のトークンだけを見る（メッセージ中の言及で誤検出しないため）
    # break ではなく exit なのは、セグメントが複数行になりうるため。行ごとに
    # 見ると、メッセージ本文の行が丸ごと「git より前のトークン」として扱われる
    env_prefix=$(printf '%s' "$seg" | awk '
      { for (i = 1; i <= NF; i++) { if ($i == "git") exit; print $i } }
    ')
    if printf '%s\n' "$env_prefix" | tr -d "\"'" |
      grep -Eqi "$ENV_BYPASS_RE"; then
      printf '%s\n' "$MARK_ENV_BYPASS"
    fi

    # git config core.hooksPath は husky を「永続的に」外す。-c の 1 回きりの
    # 上書きより強いので、同じ迂回として扱う。
    # セグメント全体の部分一致にすると、この設定について書いたコミットメッセージや
    # ドキュメントでも当たるため、トークンとして解析する。
    # 値を伴わない読み出し（git config core.hooksPath / --get）は変更しないので許す
    config_hookspath=$(printf '%s' "$seg" |
      awk -v with_value="|$GIT_OPT_WITH_VALUE|" '
      {
        for (i = 1; i <= NF; i++) {
          if ($i != "git") continue
          for (j = i + 1; j <= NF; j++) {
            t = $j
            if (substr(t, 1, 1) == "-") {
              # 値を取るオプションは値ごと読み飛ばす（一覧は GIT_OPT_WITH_VALUE が正）
              if (index(with_value, "|" t "|") > 0) j++
              continue
            }
            if (t != "config") exit
            # config の後ろ: git 2.46 以降のサブコマンド形（config unset …）と
            # 従来のフラグ形（config --unset …）の両方を見る。
            # 値を書かない読み出しだけが「変更しない」
            mode = ""; key = ""; has_value = 0
            for (k = j + 1; k <= NF; k++) {
              t = $k
              if (substr(t, 1, 1) == "-") {
                if (t == "--file" || t == "-f" || t == "--blob") { k++; continue }
                if (t == "--unset" || t == "--unset-all") { mode = "unset"; continue }
                if (t == "--remove-section" || t == "--rename-section") {
                  mode = "section"; continue
                }
                if (t == "--get" || t == "--get-all" || t == "--get-regexp" ||
                    t == "--get-urlmatch" || t == "--list" || t == "-l") {
                  mode = "read"; continue
                }
                continue
              }
              if (key == "" && mode == "") {
                if (t == "unset") { mode = "unset"; continue }
                if (t == "set" || t == "add" || t == "replace-all") {
                  mode = "set"; continue
                }
                if (t == "remove-section" || t == "rename-section") {
                  mode = "section"; continue
                }
                if (t == "get" || t == "list" || t == "edit") {
                  mode = "read"; continue
                }
              }
              if (key == "") { key = t; continue }
              has_value = 1
              break
            }
            if (mode == "read" || key == "") exit
            # セクションごと消す形はキーを持たないので、印を付けて渡す
            if (mode == "section") print key ".__section__"
            else if (mode == "unset" || mode == "set" || has_value) print key
            exit
          }
          exit
        }
      }
    ')
    # --unset / --remove-section も husky を外す（v9 は core.hooksPath で動くため、
    # 消すことはフックの全消しと同じ）
    if printf '%s\n' "$config_hookspath" | tr -d "\"'" |
      grep -Eqi '^core\.(hookspath|__section__)$'; then
      printf '%s\n' "$MARK_HOOKSPATH"
    fi

    # alias を定義すると、以降その名前で commit / push が呼べてしまい、
    # サブコマンドが既知の名前に見えないため検査が丸ごと外れる
    if printf '%s\n' "$config_hookspath" | tr -d "\"'" |
      grep -qi '^alias\.'; then
      printf '%s\n' "$MARK_ALIAS"
    fi

    # 以降の判定が `git <サブコマンド>` の形だけを見ればよいよう、
    # サブコマンドより前のグローバルオプションを取り除く
    while :; do
      next=$(printf '%s' "$seg" | sed -E \
        -e "s/(^|[[:space:]])git[[:space:]]+($GIT_OPT_WITH_VALUE)([[:space:]]+|=)(\"[^\"]*\"|'[^']*'|[^[:space:]]+)[[:space:]]+/\1git /" \
        -e "s/(^|[[:space:]])git[[:space:]]+($GIT_OPT_BOOL)[[:space:]]+/\1git /")
      [ "$next" = "$seg" ] && break
      seg=$next
    done

    # サブコマンドが置換で書かれていると、フックからは何を実行するのか分からない。
    # 素通しすると `git $(echo commit) -n -m wip` のような形で規約を丸ごと外せる
    # （置換は括弧で別セグメントへ切り出されるため、ここでは `git` か `git $` になる）
    after_git=$(printf '%s' "$seg" |
      awk '{ for (i = 1; i <= NF; i++) if ($i == "git") { print $(i + 1); exit } exit }')
    #
    # 一覧に無いグローバルオプションが残った形（`git -p commit …`）も同じ扱いにする。
    # git のグローバルオプションは増えるので、許可リストの拡充だけでは追従できない。
    # ここを素通しすると after_git が `-…` になり、以降の判定が全て
    # `git[[:space:]]+(commit|push|…)` に一致せず**黙って通る**（fail-open）。
    # 判定できない形は通さない、に倒す（#354）
    # 引数の位置の置換は、外側のセグメントに __subst__ として残る（#393）
    case $after_git in
      ('' | '$'* | '`'* | __subst__* | '"__subst__'*)
        printf '%s\n' "$MARK_UNDECIDABLE"
        continue
        ;;
      (--version | -v | --help | -h | --exec-path | --html-path | --man-path | --info-path | --list-cmds=*)
        # サブコマンドを取らない情報表示。何も変えないので通す
        ;;
      (-*)
        printf '%s\n' "$MARK_UNKNOWN_OPT"
        continue
        ;;
    esac

    # 判定に使う「現在ブランチ」は、このセグメントが実際に動くディレクトリで見る。
    # セッションの HEAD で判定すると、git -C <同一リポの別 worktree> で逆の結果になる
    printf '%s%s\n' "$MARK_DIR" "$target_dir"
    printf '%s\n' "$seg"
  done
})

[ -n "$cmd" ] || exit 0

# --- 短縮フラグの束を 1 文字ずつに展開する ------------------------------
# git は `-am` のようにフラグを束ねて書ける。束のままだと -m / -F / -n の検出が
# 「単独トークンの -m」しか見ないため全て素通りし、コミット規約も -n 禁止も効かない。
# 値がくっついた形（-m"wip" / -am"wip"）もここで分離する。
# 束の中の -n はクォート内の文字列と区別できないと誤検出になるため、
# 展開時に印として出す（後段の正規表現では見ない）。
MARK_COMMIT_N=$(printf '\001commit-n')

cmd=$(printf '%s\n' "$cmd" | awk -v mark="$MARK_COMMIT_N" '
  BEGIN {
    sq = sprintf("%c", 39); dq = sprintf("%c", 34); bs = sprintf("%c", 92)
    bt = sprintf("%c", 96)
  }

  # 値を取る短縮フラグ。束ねた中にこれが出たら、後ろは全部その値になる
  #   m / F / t … commit のメッセージ・ファイル・テンプレート
  #   b / B / c / C … checkout / switch / worktree add のブランチ名
  BEGIN { VALUE_LETTERS = "mFtbBcC" }

  # 次のトークンを値として取るフラグか（束ねた -am も末尾の文字で見る）
  function takes_value(p) {
    if (p ~ /^-[A-Za-z]*[mFtbBcC]$/) return 1
    if (substr(p, 1, 2) != "--" || length(p) < 3) return 0
    p = substr(p, 3)
    return (substr("message", 1, length(p)) == p ||
      substr("file", 1, length(p)) == p ||
      substr("template", 1, length(p)) == p)
  }

  # `--` より後ろはパススペック、-m / -F / -t の次はその値。どちらもフラグでは
  # ないので展開しない（`-- -node` を `-n` の指定と読んでしまうため）
  function normalize(t,   res) {
    if (past_dd || takes_value(prev)) { prev = t; return t }
    if (t == "--") { past_dd = 1; prev = t; return t }
    res = expand(t)
    prev = t
    return res
  }

  # 引用の入れ子を追う。ctx は外側から順に並べた文脈（S: シングルクォート、
  # A: ANSI-C クォート、D: ダブルクォート、P: $( … )、V: ${ … }、B: バッククォート）。
  # 引用の状態は行をまたいで持ち越すので、読みがシェルとずれると、ずれたまま次の
  # 行まで「値の続き」として読んでしまう。" の中の $( … ) に書いた " と、
  # ANSI-C クォートの中のエスケープされた引用符を閉じとして数えない。
  # 戻り値は、c に続けて読み飛ばす文字数（エスケープされた 1 文字など）
  function qstep(c, nxt,   top) {
    top = substr(ctx, length(ctx), 1)
    if (top == "S") { if (c == sq) qpop(); return 0 }
    if (top == "A") {
      if (c == bs) return 1
      if (c == sq) qpop()
      return 0
    }
    if (c == bs) return 1
    if (top == "D") {
      if (c == dq) qpop()
      else if (c == "$" && nxt == "(") { ctx = ctx "P"; return 1 }
      else if (c == "$" && nxt == "{") { ctx = ctx "V"; return 1 }
      else if (c == bt) ctx = ctx "B"
      return 0
    }
    # ${ … } の中では " が入れ子の引用を開く（"${x:-"a b"}"）
    if (top == "V") {
      if (c == "}") qpop()
      else if (c == dq) ctx = ctx "D"
      else if (c == "$" && nxt == "(") { ctx = ctx "P"; return 1 }
      return 0
    }
    # P / B: 中はコマンドなので、引用符は新しい引用を開く
    if (top == "P" && c == ")") { qpop(); return 0 }
    if (top == "B" && c == bt) { qpop(); return 0 }
    if (c == sq) ctx = ctx "S"
    else if (c == dq) ctx = ctx "D"
    else if (c == "(" && top == "P") ctx = ctx "P"
    else if (c == "$" && nxt == sq) { ctx = ctx "A"; return 1 }
    return 0
  }
  function qpop() { ctx = substr(ctx, 1, length(ctx) - 1) }
  # 引用の外で、c が引用を開くなら ctx に積む。戻り値は qstep と同じ
  function qopen(c, nxt) {
    if (c == sq) { ctx = "S"; return 0 }
    if (c == dq) { ctx = "D"; return 0 }
    if (c == "$" && nxt == sq) { ctx = "A"; return 1 }
    return -1
  }

  # 1 行に複数のコマンドが残っている場合の区切り。通常は前段がセグメントへ分けて
  # いるが、前段の引用の読みがシェルとずれると（入れ子の引用符など）、&& や | の
  # 後ろが同じ行に残る。区切りを見ずに読み続けると、後ろのコマンドのフラグ
  # （`… && git log -n 3` / `… | head -n 3`）を commit の -n として数えてしまう
  # 区切りの後ろを新しいコマンドとして読み直す。ここまでの commit に -n があれば
  # 覚えておき（hit）、次の区切りまでが git commit かどうかを判定し直す
  function next_command(pos,   rest, cut, k, ops, m) {
    if (is_commit && saw_n) hit = 1
    saw_n = 0; prev = ""; past_dd = 0
    rest = substr(line, pos + 1)
    cut = length(rest) + 1
    m = split("&& || ; |", ops, " ")
    for (k = 1; k <= m; k++) {
      if (index(rest, ops[k]) > 0 && index(rest, ops[k]) < cut) cut = index(rest, ops[k])
    }
    rest = substr(rest, 1, cut - 1)
    # ( git commit … ) や $(git commit …) のように、git の直前が空白でない形も拾う
    is_commit = (rest ~ /(^|[^A-Za-z0-9_.\/-])git[ \t]+commit([ \t]|$)/)
  }

  # 値の一部（keep）は触らず、次のトークンの判定に使う prev だけ進める
  function value_or_flag(t, keep) {
    if (keep) { prev = t; return t }
    return normalize(t)
  }

  # -am -> -a -m、-m"wip" -> -m "wip"、-bfoo -> -b foo。
  # 値を取る文字が出たら、そこで分割を止めて残りを値として切り出す
  # （止めないと `-bfoo` が `-b -f -o -o` になり、ブランチ名が消える）。
  # 値や `--` 付きの長いオプションは触らない
  function expand(t,   j, ch, rest, res) {
    if (t !~ /^-[A-Za-z]/) return t
    res = ""
    j = 2
    while (j <= length(t) && substr(t, j, 1) ~ /[A-Za-z]/) {
      ch = substr(t, j, 1)
      if (ch == "n") saw_n = 1
      res = res (res == "" ? "" : " ") "-" ch
      j++
      if (index(VALUE_LETTERS, ch) > 0) break
    }
    rest = substr(t, j)
    if (rest != "") res = res " " rest
    return res
  }

  {
    line = $0
    # 印の付いた行はコミットメッセージの本文。フラグとしては読まない
    # （本文に書いた `git commit -n` のようなコマンド例で止めないため）
    if (substr(line, 1, 1) == sprintf("%c", 2)) { print line; next }
    # 絞り込みループが出した印の行（実行ディレクトリ等）もコマンドではない。
    # セグメントの境目でもあるので、閉じなかった引用を次のセグメントへ持ち越さない
    if (substr(line, 1, 1) == sprintf("%c", 1)) { ctx = ""; print line; next }

    # 引用が開いたまま行が終わっていたら、この行は同じコマンドの続き（複数行の -m、
    # commit -m の heredoc の閉じ `)"`）。行ごとに読み直すと、値を閉じたあとに書いた
    # フラグ（`…本文" -n` / `)" -an`）が commit のものとして読まれず、検証スキップの
    # 検出から外れる（#390）。is_commit などの状態を引き継いで読む
    continued = (ctx != "")

    if (!continued) {
      # checkout / switch / worktree も通す。`-qb feat/x`（束）と `-bfoo`（値の連結）は
      # 実 git で有効なブランチ作成なので、単独トークンの `-b` しか見ないと
      # 命名・分岐元・コミット先の判定がまとめて外れる（#354）
      if (line !~ /git[ \t]+(commit|push|checkout|switch|worktree)([ \t]|$)/) {
        print line
        next
      }

      is_commit = (line ~ /git[ \t]+commit([ \t]|$)/)
      prev = ""; past_dd = 0
    }

    saw_n = 0; hit = 0
    tok = ""; out = ""; n = length(line)
    # 前の行から続く引用の中で始まったトークンは値の一部。フラグとして展開しない
    raw = continued

    for (i = 1; i <= n; i++) {
      c = substr(line, i, 1)
      nxt = substr(line, i + 1, 1)
      # 引用の中（qstep が入れ子を追う）。ダブルクォートの中の \" を閉じとして
      # 数えると、以降のトークン分割が 1 つずれ、行の残りが丸ごと 1 トークンになる
      if (ctx != "") {
        tok = tok c
        if (qstep(c, nxt)) { tok = tok nxt; i++ }
        continue
      }
      if (c == bs) { tok = tok c nxt; i++; continue }
      skip = qopen(c, nxt)
      if (skip >= 0) { tok = tok c; if (skip) { tok = tok nxt; i++ }; continue }
      if (c == " " || c == "\t") {
        if (tok != "") {
          # 行末までがコメント。以降はフラグではない
          if (!raw && substr(tok, 1, 1) == "#") { out = out (out == "" ? "" : " ") substr(line, i - length(tok)); tok = ""; break }
          out = out (out == "" ? "" : " ") value_or_flag(tok, raw)
          tok = ""; raw = 0
        }
        continue
      }
      # 区切り（; | & && ||）。空白なしで書かれていても区切る（`"…";git log -n 3`）。
      # >& と &> はリダイレクトなので区切りではない
      if (c == ";" || c == "|" ||
          (c == "&" && nxt != ">" && substr(line, i - 1, 1) != ">")) {
        if (tok != "") { out = out (out == "" ? "" : " ") value_or_flag(tok, raw); tok = ""; raw = 0 }
        out = out (out == "" ? "" : " ") c
        next_command(i)
        continue
      }
      tok = tok c
    }
    # 引用が閉じないまま行が終わったトークンも、値の途中
    if (tok != "") out = out (out == "" ? "" : " ") value_or_flag(tok, raw || (continued && ctx != ""))

    print out
    if ((is_commit && saw_n) || hit) print mark
  }
')

# 印（実行ディレクトリ・メッセージ本文）が残っている形。commit ごとの -F / -t を
# 「その commit が動くディレクトリ」と対で取り出すのに使う（下の commit_opts）
cmd_marked=$cmd

hooks_path_bypass=$(printf '%s\n' "$cmd" | grep -c "^$MARK_HOOKSPATH$")
env_bypass=$(printf '%s\n' "$cmd" | grep -c "^$MARK_ENV_BYPASS$")
alias_bypass=$(printf '%s\n' "$cmd" | grep -c "^$MARK_ALIAS$")
indirect=$(printf '%s\n' "$cmd" | grep -c "^$MARK_INDIRECT$")
undecidable=$(printf '%s\n' "$cmd" | grep -c "^$MARK_UNDECIDABLE$")
unknown_opt=$(printf '%s\n' "$cmd" | grep -c "^$MARK_UNKNOWN_OPT$")
guard_dir=$(printf '%s\n' "$cmd" | sed -n "s/^$MARK_DIR//p" | head -1)
cmd=$(printf '%s\n' "$cmd" | grep -v "^$MARK_DIR" |
  grep -v "^$MARK_HOOKSPATH$" | grep -v "^$MARK_ENV_BYPASS$" |
  grep -v "^$MARK_ALIAS$" | grep -v "^$MARK_INDIRECT$" |
  grep -v "^$MARK_UNDECIDABLE$" | grep -v "^$MARK_UNKNOWN_OPT$")

commit_n_bundle=$(printf '%s\n' "$cmd" | grep -c "^$MARK_COMMIT_N$")
# メッセージ本文の印はここまでで役目を終える。以降はメッセージの値そのものを
# 見る判定（規約の検証・-F のパス）が続くので、印を落として素の本文へ戻す
cmd=$(printf '%s\n' "$cmd" | grep -v "^$MARK_COMMIT_N$")
# 本文の印を残した版。下のトークン分割（cmd_flags）は本文の行を値として読み飛ばす
# ために印を使う（#393）。印を落とすと、本文に書いた引用符や括弧で引用の入れ子が
# ずれ、後続のコマンドが値として飲み込まれる
cmd_msg_marked=$cmd
cmd=$(printf '%s\n' "$cmd" | tr -d '\002')

# 印だけが立っている（検査対象のコマンドが残っていない）場合も、下の判定へ進む。
# ここで抜けると、判定不能・alias・間接実行の検出が黙って捨てられる
if [ -z "$cmd" ] &&
  [ "${undecidable:-0}" -eq 0 ] && [ "${alias_bypass:-0}" -eq 0 ] &&
  [ "${unknown_opt:-0}" -eq 0 ] &&
  [ "${indirect:-0}" -eq 0 ] && [ "${hooks_path_bypass:-0}" -eq 0 ] &&
  [ "${env_bypass:-0}" -eq 0 ]; then
  exit 0
fi

# 引用の入れ子を追う awk の関数（qstep / qpop / qopen）。トークンへ分ける awk の
# 先頭に連結して使う。呼び出し側の BEGIN で sq / dq / bs / bt を定義しておくこと。
# 文脈 ctx は外側から順に並べた記号（S: シングルクォート、A: ANSI-C クォート、
# D: ダブルクォート、P: $( … )、V: ${ … }、B: バッククォート）。
# " の中の $( … ) に書いた引用符を、外側の引用の閉じとして数えない（#393）。
# 数えると `-m "feat: $(echo "x")" && git push …` の後ろが -m の値として消える。
# 正規化の 2 つの awk（normalize を持つもの）にも同じ関数の写しがあるので、直すときは揃えること
QUOTE_AWK='
  function qstep(c, nxt,   top) {
    top = substr(ctx, length(ctx), 1)
    if (top == "S") { if (c == sq) qpop(); return 0 }
    if (top == "A") {
      if (c == bs) return 1
      if (c == sq) qpop()
      return 0
    }
    if (c == bs) return 1
    if (top == "D") {
      if (c == dq) qpop()
      else if (c == "$" && nxt == "(") { ctx = ctx "P"; return 1 }
      else if (c == "$" && nxt == "{") { ctx = ctx "V"; return 1 }
      else if (c == bt) ctx = ctx "B"
      return 0
    }
    if (top == "V") {
      if (c == "}") qpop()
      else if (c == dq) ctx = ctx "D"
      else if (c == "$" && nxt == "(") { ctx = ctx "P"; return 1 }
      return 0
    }
    if (top == "P" && c == ")") { qpop(); return 0 }
    if (top == "B" && c == bt) { qpop(); return 0 }
    if (c == sq) ctx = ctx "S"
    else if (c == dq) ctx = ctx "D"
    else if (c == "(" && top == "P") ctx = ctx "P"
    else if (c == "$" && nxt == sq) { ctx = ctx "A"; return 1 }
    return 0
  }
  function qpop() { ctx = substr(ctx, 1, length(ctx) - 1) }
  function qopen(c, nxt) {
    if (c == sq) { ctx = "S"; return 0 }
    if (c == dq) { ctx = "D"; return 0 }
    if (c == "$" && nxt == sq) { ctx = "A"; return 1 }
    return -1
  }
'

# --- コミットメッセージの値を除いた「コマンドとして書かれたトークン」 --------
# 迂回・push 先・ブランチ名の検出は、メッセージの中身を見てはいけない。
# `-m 'docs: --no-verify を禁じた理由'` のような説明を書いただけで止まってしまう。
# 複数行のメッセージ（と commit -m の heredoc）は本文がそのまま残るため、
# 素の $cmd を見ていると本文の 1 行が git コマンドとして読まれる。
# メッセージの値そのものを見る判定（規約の検証・-F のパス）は $cmd を使う
cmd_flags=$(printf '%s\n' "$cmd_msg_marked" | awk "$QUOTE_AWK"'
  BEGIN {
    sq = sprintf("%c", 39); dq = sprintf("%c", 34); bs = sprintf("%c", 92)
    bt = sprintf("%c", 96); msg = sprintf("%c", 2)
  }


  # -m / --message（一意でない前方一致も含む。git が弾くかはここでは問わない）
  function is_message(t) {
    return (t == "-m" || (substr(t, 1, 2) == "--" && length(t) > 2 &&
      substr("message", 1, length(t) - 2) == substr(t, 3)))
  }

  # 引用の外で最初に現れる < / > の位置（無ければ 0）
  function redirect_at(t,    k, c, q) {
    q = ""
    for (k = 1; k <= length(t); k++) {
      c = substr(t, k, 1)
      if (q != "") { if (c == bs && q == dq) k++; else if (c == q) q = ""; continue }
      if (c == bs) { k++; continue }
      if (c == sq || c == dq) { q = c; continue }
      # &> / &>> も同じリダイレクト。& はシェルのメタ文字なので、語に続けて
      # 書いた `production&>/dev/null` は production と &> に分かれる
      if (c == "&" && substr(t, k + 1, 1) == ">") return k
      # <( … ) / >( … ) はプロセス置換で、リダイレクトではない
      if ((c == "<" || c == ">") && substr(t, k + 1, 1) == "(") continue
      if (c == "<" || c == ">") return k
    }
    return 0
  }

  { all = all $0 "\n" }

  END {
    # クォート・バックスラッシュを保ったままトークンへ分割する。
    # 改行はトークンの区切りであると同時に、行の区切りとして覚えておく
    # （行をまたいで `git push` と `production` が繋がらないようにするため）
    n = 0; ctx = ""; tok = ""; len = length(all)
    for (i = 1; i <= len; i++) {
      c = substr(all, i, 1)
      nxt = substr(all, i + 1, 1)
      # コミットメッセージの本文の行（前段が印を付けた行）は、行末まで値の一部。
      # 引用の状態は変えない
      if (c == msg) {
        j = i + 1
        while (j <= len && substr(all, j, 1) != "\n") { tok = tok substr(all, j, 1); j++ }
        i = j - 1
        continue
      }
      # 引用の中。\" は閉じクォートではない（qstep が読み飛ばす）。見落とすと
      # 本物の閉じクォートが開きとして読まれ、残りのコマンド全体が -m の値として消える
      if (ctx != "") {
        tok = tok c
        if (qstep(c, nxt)) { tok = tok nxt; i++ }
        continue
      }
      if (c == bs) { tok = tok c nxt; i++; continue }
      skip = qopen(c, nxt)
      if (skip >= 0) { tok = tok c; if (skip) { tok = tok nxt; i++ }; continue }
      if (c == " " || c == "\t" || c == "\n") {
        if (tok != "") { T[++n] = tok; eol[n] = 0 }
        if (c == "\n" && n > 0) eol[n] = 1
        tok = ""
        continue
      }
      tok = tok c
    }
    if (tok != "") { T[++n] = tok; eol[n] = 0 }

    # リダイレクトは引数ではないので外す（#397）。残すと
    #   - `git checkout -b feat/x 2>&1` の `2>&1` が分岐元として読まれる
    #   - `git push origin production>/dev/null` の宛先が `production>/dev/null` になり、
    #     production への push として検出されない
    # 対象は引用の外の < / >。演算子だけのトークン（`>` / `2>`）は次のトークン（対象の
    # ファイル）も外す。語の途中から始まる形（`production>/dev/null`）は手前を残す
    m = 0
    for (i = 1; i <= n; i++) {
      t = T[i]; p = redirect_at(t)
      if (p == 0) { U[++m] = t; ueol[m] = eol[i]; continue }
      head = substr(t, 1, p - 1)
      whole = (head == "" || head == "&" || head ~ /^[0-9]+$/ || head ~ /^\{[A-Za-z_][A-Za-z0-9_]*\}$/)
      if (!whole) { U[++m] = head; ueol[m] = 0 }
      rest = substr(t, p)
      sub(/^(&>>|&>|<<<|<<-|<<|<>|<&|<|>>|>&|>\||>)/, "", rest)
      # 行末で対象の無い演算子は、前段が括弧で切ったプロセス置換（`<(echo a)`）の
      # 名残り。リダイレクトではないので、語として残す
      if (rest == "" && (eol[i] || i == n)) {
        if (whole) { U[++m] = t; ueol[m] = eol[i] }
        else ueol[m] = eol[i]
        continue
      }
      # 対象が離れて書かれている（`> log`）
      if (rest == "") i++
      if (eol[i] && m > 0) ueol[m] = 1
    }
    n = m
    for (i = 1; i <= n; i++) { T[i] = U[i]; eol[i] = ueol[i] }

    # -m は commit のときだけメッセージを取る。switch / checkout の -m は
    # --merge なので、値として次のトークン（-c <ブランチ名>）を落としてはいけない。
    # サブコマンドは「git の後ろの最初の非フラグトークン」で判定する。ただの
    # `commit` という語（`git push origin commit` の refspec 等）に引きずられると、
    # 後続の本物の git commit を丸ごと隠せてしまう
    out = ""; drop = 0; is_commit = 0; in_git = 0; skip_val = 0
    for (i = 1; i <= n; i++) {
      t = T[i]
      if (drop) {
        drop = 0
      } else {
        if (t == "git") { in_git = 1; skip_val = 0; is_commit = 0 }
        else if (in_git) {
          if (skip_val) skip_val = 0
          else if (substr(t, 1, 1) == "-") {
            if (t == "-C" || t == "-c" || t == "--git-dir" || t == "--work-tree" ||
                t == "--namespace" || t == "--exec-path" || t == "--super-prefix" ||
                t == "--config-env") skip_val = 1
          } else { is_commit = (t == "commit"); in_git = 0 }
        }
        e = index(t, "=")
        if (is_commit && e > 1 && substr(t, 1, 1) == "-" &&
            is_message(substr(t, 1, e - 1)))
          t = substr(t, 1, e)
        else if (is_commit && is_message(t))
          drop = 1
        out = out (out == "" ? "" : " ") t
      }
      # 行をまたいで値を食べない（`git commit -m ; git push …` の git が消える）
      if (eol[i]) {
        print out
        out = ""; drop = 0; is_commit = 0; in_git = 0; skip_val = 0
      }
    }
    if (out != "") print out
  }
')

TYPES='feat|fix|refactor|style|docs|test|chore'

has() { printf '%s' "$cmd_flags" | grep -Eq "$1"; }

current=$(git -C "${guard_dir:-.}" rev-parse --abbrev-ref HEAD 2>/dev/null)

# --- 検証のスキップ禁止 -------------------------------------------------
# lint-staged（pre-commit のフォーマット / lint）を迂回されると壊れたコードが入る。
# commitlint 側は警告のみだが、迂回すればメッセージ規約への気付きも失われる。
# git は長いオプションを一意な前方一致で受けるため、--no-verif のような略記でも
# 検証は飛ぶ。--no-ver / --no-verb は --no-verbose と曖昧で git 自身が弾くので、
# --no-verify だけに一意に定まる --no-veri 以降を対象にする
if { has '(^|[[:space:]])git[[:space:]]+(commit|push|merge|rebase)' && has '(^|[[:space:]])--no-veri[a-z]*([[:space:]]|$)'; } ||
  [ "${commit_n_bundle:-0}" -gt 0 ]; then
  deny '--no-verify / commit -n による検証スキップは禁止です（commit / push / merge / rebase のいずれも）。pre-commit の lint-staged（フォーマット / lint）まで飛ばしてしまうため、失敗したら迂回せず原因を直してください。'
fi

if [ "${hooks_path_bypass:-0}" -gt 0 ]; then
  deny 'core.hooksPath による husky の無効化は禁止です（-c での上書き、git config での永続設定のどちらも --no-verify と同じ迂回）。失敗したら迂回せず原因を直してください。'
fi

if [ "${env_bypass:-0}" -gt 0 ]; then
  deny 'HUSKY=0 / GIT_CONFIG_*（GIT_CONFIG_COUNT 等の設定を注入する変数）の前置きによる husky の無効化は禁止です（--no-verify と同じ迂回）。失敗したら迂回せず原因を直してください。'
fi

if [ "${alias_bypass:-0}" -gt 0 ]; then
  deny 'git の alias 定義は使用できません（git -c alias.x=… / git config alias.x …）。alias 経由の呼び出しはサブコマンドが既知の名前に見えないため、コミットメッセージ規約・--no-verify 禁止・production への push 禁止の検査がすべて外れます。git のサブコマンドをそのまま書いてください。'
fi

if [ "${undecidable:-0}" -gt 0 ]; then
  deny 'git を変数・コマンド置換で書く形（git $(…) / git `…` / $g commit / "$(which git)" commit）は、何を実行するのか検査できないため使用できません。git とサブコマンドをそのまま書いてください。'
fi

if [ "${unknown_opt:-0}" -gt 0 ]; then
  deny 'このフックが知らないグローバルオプションが git とサブコマンドの間にあります。サブコマンドを特定できないと、コミットメッセージ規約・--no-verify 禁止・production への push 禁止の検査がすべて外れるため、通していません。オプションを外して `git <サブコマンド> …` の形で書いてください（必要なオプションなら .claude/hooks/pre-git-guard.sh の GIT_OPT_WITH_VALUE / GIT_OPT_BOOL に足してください）。'
fi

if [ "${indirect:-0}" -gt 0 ]; then
  ask 'git コマンドを間接的に実行しようとしています（xargs へ渡す / パイプでシェルへ流す / eval・source で実行する）。中身を検査できないため、実行してよいかユーザーに確認してください。'
fi

# --- コミット -----------------------------------------------------------
# コミットが起きるブランチは、フック実行時の HEAD とは限らない。
# .claude/rules/git.md「Git ブランチ運用」が勧める手順を 1 コマンドで書くと
# （`git checkout -b feat/x && git commit -m "feat: x"`）、HEAD だけで判定した
# 場合に production 上での「直接コミット」と誤判定してブロックしてしまう。
# git commit より前のセグメントにあるブランチ切り替えを拾って判定に使う。
#
#   trust    … checkout -b / -B、switch -c / -C、switch <名前>
#              （switch はパスを取らないので、名前は必ずブランチ）
#   verify   … checkout <名前>（パスかもしれないので、実在するブランチのときだけ採る）
#
# 1 コマンドに commit が複数あることもあるので、**commit ごとに**そのときの
# 切り替え状態を出す（最初の 1 件で打ち切ると
# `git checkout -b feat/x && git commit … && git checkout production && git commit …`
# の後半が feat/x のものとして通ってしまう）。切り替えが無い commit は空行で出す
switch_info=$(printf '%s\n' "$cmd_flags" | awk -v seq_break="$MARK_SEQ" '
  # && 以外の区切り（; 改行 | & ||）を跨いだら、直前の切り替えの成功を前提にできない。
  # `git checkout -b feat/x ; git commit …` は checkout が失敗しても commit が走る
  $0 == seq_break { found = ""; next }
  {
    for (i = 1; i <= NF; i++) {
      if ($i != "git") continue
      s = $(i + 1)
      if (s == "commit") { print found; continue }
      if (s != "checkout" && s != "switch") continue

      for (j = i + 2; j <= NF; j++) {
        t = $j
        if (t == "--") break
        if (substr(t, 1, 1) == "-") {
          if (t == "-b" || t == "-B" || t == "-c" || t == "-C" || t == "--create") {
            if (j < NF) found = "trust " $(j + 1)
            break
          }
          continue
        }
        found = ((s == "switch") ? "trust " : "verify ") t
        break
      }
    }
  }')

# 各 commit の行き先を解決する。1 つでも禁止先に落ちるなら deny
commit_targets=$(printf '%s\n' "$switch_info" | {
  while IFS= read -r info; do
    branch=''
    if [ -n "$info" ]; then
      kind=${info%% *}
      name=${info#* }
      # HEAD / @ は「現在ブランチから切る」形。名前としては使えない
      case $name in
        (HEAD | @ | '') name='' ;;
      esac

      if [ -n "$name" ]; then
        if [ "$kind" = trust ]; then
          branch=$name
        elif git -C "${guard_dir:-.}" show-ref --verify --quiet \
          "refs/heads/$name" 2>/dev/null; then
          branch=$name
        fi
      fi
    fi

    printf '%s\n' "${branch:-$current}"
  done
})

if has '(^|[[:space:]])git[[:space:]]+commit([[:space:]]|$)'; then
  # switch_info が空（cmd_flags に commit の行が無い形）でも現在ブランチで判定する
  [ -n "$commit_targets" ] || commit_targets=$current

  printf '%s\n' "$commit_targets" | grep -qx 'production' &&
    deny "production への直接コミットは禁止です（PR 必須）。作業ブランチを切ってください。"

  release_target=$(printf '%s\n' "$commit_targets" | grep -m1 '^release/') || release_target=''
  [ -n "$release_target" ] &&
    deny "release/* への直接コミットは禁止です（push がデプロイを発火するため。既定の deploy.yml では staging へ配る）。fix/* を切って release へ PR でマージしてください。コミット先: $release_target"

  msg_ng="コミットメッセージ規約違反です。'<type>: <description>' 形式にしてください（type: feat, fix, refactor, style, docs, test, chore）。例: 'feat: ユーザープロフィール画面を追加'"

  # メッセージの渡し方は -m / --message と -F / --file の 2 通り。
  # どちらも検証する（--amend --no-edit のようなメッセージ再利用は対象外）。
  # -m / --message の「値」を取り出して先頭行だけを見る。コマンド全体から type を
  # 探す形だと `git commit -m 'wip' -m 'feat: x'` のように、2 つ目に規約どおりの
  # メッセージを置くだけで通ってしまう（git が使うのは 1 つ目）。
  # git は長いオプションを一意な前方一致で受けるため `--mes` のような略記も拾う。
  # 1 コマンドに commit が複数あれば、commit ごとに 1 件ずつ出す（区切りは \004）。
  # 1 個目だけを見ると `git commit -m "feat: x" && git commit -m "wip"` が通る（#393）
  msg_raws=$(printf '%s\n' "$cmd" | awk "$QUOTE_AWK"'
    BEGIN {
      sq = sprintf("%c", 39); dq = sprintf("%c", 34)
      bs = sprintf("%c", 92); mark = sprintf("%c", 1)
      bt = sprintf("%c", 96); rs = sprintf("%c", 4)
    }

    # tok が full の一意な前方一致か（other にも一致するなら git 自身が曖昧として弾く）
    function isabbrev(tok, full, other,   t) {
      if (substr(tok, 1, 2) != "--") return 0
      t = substr(tok, 3)
      if (t == "") return 0
      if (substr(full, 1, length(t)) != t) return 0
      if (other != "" && substr(other, 1, length(t)) == t) return 0
      return 1
    }

    # 前後のクォートを剥がす。閉じクォートが無い場合は開きだけを剥がす
    # （クォートを閉じ忘れたコマンドでも、先頭行は検証できるため）
    function unq(v,   c) {
      c = substr(v, 1, 1)

      if (c != sq && c != dq) return v
      if (length(v) > 1 && substr(v, length(v), 1) == c)
        return substr(v, 2, length(v) - 2)

      return substr(v, 2)
    }

    { all = all $0 "\n" }

    END {
      if (all !~ /git[ \t]+commit([ \t\n]|$)/) exit

      # クォート・バックスラッシュを保ったままトークンへ分割する。
      # 引用の入れ子（" の中の $( … ) に書いた引用符）は QUOTE_AWK の qstep が追う。
      # 引用の外の区切り（; & | 改行）は、次の commit を探し直す位置として覚える
      n = 0; ctx = ""; tok = ""; len = length(all)
      for (i = 1; i <= len; i++) {
        c = substr(all, i, 1)
        nxt = substr(all, i + 1, 1)
        if (ctx != "") {
          tok = tok c
          if (qstep(c, nxt)) { tok = tok nxt; i++ }
          continue
        }
        if (c == bs) { tok = tok c nxt; i++; continue }
        skip = qopen(c, nxt)
        if (skip >= 0) { tok = tok c; if (skip) { tok = tok nxt; i++ }; continue }
        if (c == " " || c == "\t" || c == "\n" || c == ";" || c == "&" || c == "|") {
          if (tok != "") T[++n] = tok
          tok = ""
          if (c != " " && c != "\t") brk[n] = 1
          continue
        }
        tok = tok c
      }
      if (tok != "") T[++n] = tok

      seen = 0
      for (i = 1; i <= n; i++) {
        t = T[i]
        if (!seen) {
          if (t == "commit" && !brk[i]) seen = 1
          continue
        }
        if (t == "--") { seen = 0; continue }
        if (t == "-m" || t == "--message" || isabbrev(t, "message", "")) {
          printf "%s%s%s", mark, (i < n ? unq(T[i + 1]) : ""), rs
          seen = 0
          i++
          continue
        }
        e = index(t, "=")
        if (e > 1 && substr(t, 1, 1) == "-") {
          name = substr(t, 1, e - 1)
          if (name == "--message" || isabbrev(name, "message", "")) {
            printf "%s%s%s", mark, unq(substr(t, e + 1)), rs
            seen = 0
            continue
          }
        }
        # 区切りを越えたら、この commit のメッセージは無い（-F や --no-edit）
        if (brk[i]) seen = 0
      }
    }
  ')

  msg_rs=$(printf '\004')
  msg_rest=$msg_raws
  while [ -n "$msg_rest" ]; do
    msg_raw=${msg_rest%%"$msg_rs"*}
    msg_next=${msg_rest#*"$msg_rs"}
    [ "$msg_next" = "$msg_rest" ] && msg_next=''
    msg_rest=$msg_next
    [ -n "$msg_raw" ] || continue
    msg_val=${msg_raw#?}
    case "$msg_val" in
      *'$'* | *'`'*)
        # 変数・コマンド置換はフックからは展開できない。
        # commit -m "$(cat <<'EOF' ...)" は本文がコマンド文字列に現れるので、
        # heredoc の最初の非空行（= 件名。git の既定の cleanup が先頭の空行を
        # 落とすため）だけを検証する。どの行でもよいことにすると、件名が規約違反
        # でも本文に type らしい行を置くだけで通ってしまう
        subject=$(printf '%s\n' "$msg_val" | awk '
          NR == 1 && /<<-?[[:space:]]*[\\"'"'"']?[A-Za-z_][A-Za-z_0-9]*/ { body = 1; next }
          body && $0 !~ /^[[:space:]]*$/ { print; exit }
        ')

        if [ -n "$subject" ]; then
          printf '%s\n' "$subject" |
            grep -Eq "^($TYPES)(\([^)]+\))?!?: [^[:space:]]" || deny "$msg_ng"
        else
          # heredoc ではない置換（-m "$(build-msg)"）は値を取り出せない。
          # コマンド全体から type を探すことしかできない
          printf '%s' "$cmd" |
            grep -Eq "(^|[[:space:]\"'=])($TYPES)(\([^)]+\))?!?:(\\\\)?[[:space:]][^[:space:]]" ||
            deny "$msg_ng"
        fi
        ;;
      *)
        # `--message=feat:\ x` のように、シェルのエスケープ付きで渡される形も通す
        printf '%s\n' "$msg_val" | sed -n '1p' | sed 's/\\ / /g' |
          grep -Eq "^($TYPES)(\([^)]+\))?!?: [^[:space:]]" || deny "$msg_ng"
        ;;
    esac
  done

  # -F / --file と -t / --template は **git commit のセグメントに書かれたものだけ**を見る。
  # コマンド全体から探すと、`git commit -m … && git grep -F TODO` の -F や
  # `git checkout -t -b …` の -t に反応する（#301）。commit_opts は commit ごとに
  # 「T」（-t あり）か「F <実行ディレクトリ> <ファイル>」を 1 行で出す。
  # --fil 以降は --file に一意（--fi は --fixup と曖昧で git 自身が弾く）。
  # --te 以降は --template に一意（--t は --trailer と曖昧で git 自身が弾く）
  OPT_SEP=$(printf '\001')
  commit_opts=$(printf '%s\n' "$cmd_marked" | awk -v mark_dir="$MARK_DIR" '
    BEGIN {
      sq = sprintf("%c", 39); dq = sprintf("%c", 34); bs = sprintf("%c", 92)
      ctl = sprintf("%c", 1); msg = sprintf("%c", 2)
      text = ""; dir = ""
    }

    function is_message(t) {
      return (t == "-m" || (substr(t, 1, 2) == "--" && length(t) > 2 &&
        substr("message", 1, length(t) - 2) == substr(t, 3)))
    }

    # 前後のクォートを 1 組だけ剥がす（クォート付きのパスは 1 引数として渡る）
    function unq(v,   c) {
      c = substr(v, 1, 1)
      if ((c == sq || c == dq) && length(v) > 1 && substr(v, length(v), 1) == c)
        return substr(v, 2, length(v) - 2)
      return v
    }

    # 1 セグメント分をクォートを保ったままトークンへ分け、commit なら -F / -t を出す
    function flush(   n, q, tok, len, i, c, t, e, g) {
      n = 0; q = ""; tok = ""; len = length(text)
      for (i = 1; i <= len; i++) {
        c = substr(text, i, 1)
        if (q == sq) { tok = tok c; if (c == sq) q = ""; continue }
        if (q == dq) {
          if (c == bs) { tok = tok c substr(text, i + 1, 1); i++; continue }
          tok = tok c
          if (c == dq) q = ""
          continue
        }
        if (c == bs) { tok = tok c substr(text, i + 1, 1); i++; continue }
        if (c == sq || c == dq) { q = c; tok = tok c; continue }
        if (c == " " || c == "\t" || c == "\n") {
          if (tok != "") T[++n] = tok
          tok = ""
          continue
        }
        tok = tok c
      }
      if (tok != "") T[++n] = tok
      text = ""

      # サブコマンドは「git の直後」。グローバルオプションは上流で剥がしてある
      g = 0
      for (i = 1; i <= n; i++) if (T[i] == "git") { g = i; break }
      if (g == 0 || g + 1 > n || T[g + 1] != "commit") return

      for (i = g + 2; i <= n; i++) {
        t = T[i]
        # -m の値はメッセージ。中に書いた -F / -t はフラグではない
        if (is_message(t)) { i++; continue }
        if (substr(t, 1, 1) != "-") continue
        if (t == "-t" || t ~ /^--te[a-z]*(=|$)/) { print "T"; continue }
        if (t == "-F" || t ~ /^--fil[a-z]*$/) {
          print "F" ctl dir ctl (i < n ? unq(T[i + 1]) : "")
          i++
          continue
        }
        if (t ~ /^--fil[a-z]*=/) {
          e = index(t, "=")
          print "F" ctl dir ctl unq(substr(t, e + 1))
        }
      }
    }

    # 実行ディレクトリの印が git のセグメントの切れ目
    index($0, mark_dir) == 1 { flush(); dir = substr($0, length(mark_dir) + 1); next }
    # その他の印の行と、メッセージ本文の行はコマンドのトークンではない
    substr($0, 1, 1) == ctl || substr($0, 1, 1) == msg { next }
    { text = text $0 "\n" }
    END { flush() }
  ')

  # -t / --template はエディタ起動前提でメッセージを事前に検証できない
  if printf '%s\n' "$commit_opts" | grep -qx 'T'; then
    deny "-t / --template は使用できません。メッセージを事前に検証できないため、-m または -F でメッセージを渡してください。"
  fi

  # 1 コマンドに commit が複数あれば、それぞれの -F を検証する
  while IFS=$OPT_SEP read -r opt_kind msg_dir msg_file; do
    [ "$opt_kind" = "F" ] || continue

    # フックはコマンド文字列をそのまま見るため、変数や置換を含むパスは展開されない。
    # 検証できないものを黙って通すと素通りの経路になるので、リテラルのパスを求める。
    case "$msg_file" in
      *'$'* | *'`'* | '~'*)
        deny "コミットメッセージのファイル指定に変数・置換・~ が含まれるため、規約を検証できません。リテラルのパスで渡すか、-m でメッセージを渡してください: $msg_file"
        ;;
    esac

    case "$msg_file" in
      - | /dev/stdin | /dev/fd/0)
        # 標準入力はフックが既に読み切っているため、ファイルとしては読めない。
        # heredoc で渡された本文はコマンド文字列に残っているので、そこから件名を取る
        # （git の既定の cleanup が先頭の空行を落とすので、最初の非空行が件名）
        stdin_subject=$(printf '%s\n' "$raw_cmd" | awk '
          # メッセージを渡している git commit の行に付いた heredoc だけを見る。
          # 最初の heredoc を無条件に選ぶと、先行する別の heredoc（`cat <<X` 等）の
          # 本文を件名として検証してしまい、規約違反の件名が素通りする
          !body && /git[[:space:]]+commit/ && /(-F|--fil)/ &&
            /<<-?[[:space:]]*[\\"'"'"'"'"'"']?[A-Za-z_][A-Za-z_0-9]*/ { body = 1; next }
          body && $0 !~ /^[[:space:]]*$/ { print; exit }
        ')

        [ -n "$stdin_subject" ] ||
          deny "標準入力で渡されたコミットメッセージは検証できません（フックが stdin を読み切るため）。heredoc（git commit -F - <<'EOF' … EOF）か -m でメッセージを渡してください。"

        printf '%s\n' "$stdin_subject" |
          grep -Eq "^($TYPES)(\([^)]+\))?!?: [^[:space:]]" || deny "$msg_ng"
        ;;
      *)
        # 相対パスは、その commit が動くディレクトリ（直前の cd / git -C を反映したもの）を
        # 基準に解決する。フックの cwd で見ると `cd apps/web && git commit -F msg.txt` の
        # ファイルが「読めない」ことになる（#301）。ディレクトリを特定できなかった
        # ときは従来どおりフックの cwd で見る
        msg_path=$msg_file
        case "$msg_file" in
          /*) ;;
          *) [ -n "$msg_dir" ] && msg_path=$msg_dir/$msg_file ;;
        esac

        [ -r "$msg_path" ] ||
          deny "コミットメッセージのファイル '$msg_file' が読めないため規約を検証できません。先にファイルを作成するか、-m でメッセージを渡してください。"

        if ! grep -m1 -v '^[[:space:]]*$' "$msg_path" |
          grep -Eq "^($TYPES)(\([^)]+\))?!?: [^[:space:]]"; then
          deny "$msg_ng（'$msg_file' の1行目）"
        fi
        ;;
    esac
  done <<EOF
$commit_opts
EOF
fi

# --- push ---------------------------------------------------------------
if has '(^|[[:space:]])git[[:space:]]+push'; then
  # --all / --mirror は refspec を書かずに全ブランチ（production を含む）を更新する。
  # 宛先を 1 つずつ解決する下の判定では拾えないので、ここで落とす
  if has '(^|[[:space:]])git[[:space:]]+push[^|;&]*[[:space:]](--all|--mirror)([[:space:]]|$)'; then
    deny 'git push --all / --mirror は禁止です（production を含む全ブランチを更新するため）。push するブランチを明示してください。'
  fi

  # --prune は refspec に無いブランチをリモートから削除する。ブランチの削除は
  # 「その場で止めて聞く」対象（.claude/rules/workflow.md「自律性の境界」）
  if has '(^|[[:space:]])git[[:space:]]+push[^|;&]*[[:space:]]--prune([[:space:]]|$)'; then
    ask 'git push --prune はリモートのブランチを削除します（refspec に含まれないものが対象）。実行してよいかユーザーに確認してください。'
  fi

  # push の宛先ブランチを refspec から取り出す。
  # `git push` / `git push origin` / `git push origin HEAD` はどれも現在ブランチが
  # 宛先になるため、文字列に production が現れなくても production への push になる。
  # 各行を「<force か> <宛先>」で出す（宛先が現在ブランチなら @CURRENT）
  push_targets=$(printf '%s\n' "$cmd_flags" | awk '
    BEGIN { sq = sprintf("%c", 39); dq = sprintf("%c", 34) }

    # 前後のクォートを 1 組だけ剥がす
    function strip(v,   c) {
      c = substr(v, 1, 1)
      if (c == sq || c == dq) v = substr(v, 2)
      c = substr(v, length(v), 1)
      if (length(v) > 0 && (c == sq || c == dq)) v = substr(v, 1, length(v) - 1)
      return v
    }

    /(^|[[:space:]])git[[:space:]]+push([[:space:]]|$)/ {
      force = 0
      remote_seen = 0
      refspecs = 0
      started = 0
      tags_only = 0

      for (i = 1; i <= NF; i++) {
        if (!started) { if ($i == "push") started = 1; continue }

        if (substr($i, 1, 1) == "-") {
          if ($i ~ /^(--force([^-]|$)|--force-with-lease|-f$)/) force = 1
          # --tags は「refspec を書かない = 現在ブランチ」の例外。タグだけを送るので
          # ブランチは更新されない。--follow-tags はブランチの push にタグを添える
          # だけなので対象外
          if ($i == "--tags") tags_only = 1
          # 値を取るオプションは次のトークンを読み飛ばす
          if ($i == "-o" || $i == "--push-option" || $i == "--repo" ||
              $i == "--receive-pack" || $i == "--exec") i++
          continue
        }

        if (!remote_seen) { remote_seen = 1; continue }

        refspecs++
        dst = $i
        # クォートを剥がしてから解析する。剥がさないと `git push origin "production"`
        # や HEAD:production をクォートで囲んだ形が production と一致せず素通りする。
        # :dst 側にもクォートが残る形に備えて、分割の前後で剥がす
        dst = strip(dst)
        # 先頭の + は force push そのもの。git の標準形は +<src>:<dst> で、
        # + は **送信元側** に付く。: で分割したあとだけ見ていると
        # `git push origin +HEAD:release/1.0.0` が通常 push と判定される。
        # 分割の前に refspec 全体の先頭を見る
        if (sub(/^\+/, "", dst)) force = 1
        if (index(dst, ":") > 0) dst = substr(dst, index(dst, ":") + 1)
        dst = strip(dst)
        # heads/ を剥がす前に + を外さないと +heads/production が一致しない
        if (sub(/^\+/, "", dst)) force = 1
        # git は heads/production も refs/heads/production に解決する（DWIM）
        sub(/^(refs\/)?heads\//, "", dst)
        if (dst == "HEAD" || dst == "") dst = "@CURRENT"
        # グロブや変数・置換を含む refspec は宛先を決められない。
        # 素通しすると refs/heads/*:refs/heads/* で production まで更新できる
        if (dst ~ /[*$`]/) dst = "@UNSAFE"
        print force " " dst
      }

      # refspec を書かない形は現在ブランチが宛先（push.default = simple / current）。
      # ただし --tags だけの push はブランチを更新しないので宛先を持たない。
      # force が付いた場合だけは残す。タグの force push はリモートのタグを
      # 別のコミットへ動かす操作で、「履歴の書き換え」に当たる
      if (refspecs == 0) {
        if (!tags_only) print force " @CURRENT"
        else if (force) print force " @TAGS"
      }
    }
  ')

  # 1 コマンドで複数の宛先へ push できるため、最初に当たったものではなく
  # **全ての宛先を見てから最も重い判定**を採る。先に見つけたところで抜けると
  # `git push --force origin feat/x production` が、feat/x の ask（14）で
  # 確定して production の deny（10）に到達しない
  push_verdict=$(printf '%s\n' "$push_targets" | {
    worst=0

    while IFS=' ' read -r force dst; do
      [ -n "$dst" ] || continue
      [ "$dst" = "@CURRENT" ] && dst=$current
      verdict=0

      case "$dst" in
        (@UNSAFE) verdict=13 ;;
        # タグの force push。ブランチは更新しないので下の宛先別の判定には乗らない
        (@TAGS) verdict=15 ;;
        (production) verdict=10 ;;
      esac

      if [ "$verdict" -eq 0 ] && [ "$force" = "1" ]; then
        case "$dst" in
          (production | release/*) verdict=11 ;;
          # 履歴の書き換えは「その場で止めて聞く」対象（.claude/rules/workflow.md「自律性の境界」）。
          # 作業ブランチでも、他人がチェックアウトしていれば取り返しがつかない
          (*) verdict=14 ;;
        esac
      fi

      if [ "$verdict" -eq 0 ]; then
        case "$dst" in
          (release/* | hotfix/*) verdict=12 ;;
        esac
      fi

      # 重い順に 10（deny）> 11（deny）> 13（deny）> 12（ask）> 14（ask）> 15（ask）。
      # 数の大小ではないので、順位表を引いて比べる
      rank() {
        case "$1" in
          (10) printf '6' ;;
          (11) printf '5' ;;
          (13) printf '4' ;;
          (12) printf '3' ;;
          (14) printf '2' ;;
          (15) printf '1' ;;
          (*) printf '0' ;;
        esac
      }

      [ "$(rank "$verdict")" -gt "$(rank "$worst")" ] && worst=$verdict
    done

    printf '%s' "$worst"
  })

  case "$push_verdict" in
    10) deny 'production への直接 push は禁止です（PR 必須）。' ;;
    11) deny 'production / release/* への force push は禁止です。' ;;
    12)
      ask "release/* / hotfix/* への push はデプロイを発火します（既定の deploy.yml では staging へ配る。アプリ単独のリリース release/<アプリ>/<バージョン> は既定では配らない）。ブランチ作成時または PR マージ以外の push は禁止です。実行してよいかユーザーに確認してください。"
      ;;
    13)
      deny 'refspec にグロブ（*）や変数・コマンド置換を含む push は禁止です。宛先を決められないため、production への push かどうかを検査できません。push するブランチを明示してください。'
      ;;
    14)
      ask '作業ブランチへの force push は履歴の書き換えです（.claude/rules/workflow.md「自律性の境界」で「その場で止めて聞く」に置いている操作）。他の人がそのブランチをチェックアウトしていると取り返しがつきません。実行してよいかユーザーに確認してください。'
      ;;
    15)
      ask 'タグの force push は、リモートのタグを別のコミットへ動かす操作です（.claude/rules/workflow.md「自律性の境界」の「履歴の書き換え」）。取り込み済みの環境とタグの指す先がずれます。実行してよいかユーザーに確認してください。'
      ;;
  esac
fi

# --- ブランチの削除 -----------------------------------------------------
# ローカル（git branch -d/-D）もリモート（push --delete / push origin :branch）も
# 「その場で止めて聞く」対象（.claude/rules/workflow.md「自律性の境界」）。--prune は push の節で見る
#
# 短縮フラグは束ねて書ける（-df / -dr / -Dr）。expand() は commit / push の行にしか
# 掛からない（-m / -F / -t の値を飛ばす処理が commit 前提のため）ので、ここでは
# 束の中の d / D を直接見る。git branch の短縮フラグで d / D を含むのは削除だけ
if has '(^|[[:space:]])git[[:space:]]+branch[^|;&]*[[:space:]](-[A-Za-z]*[dD][A-Za-z]*|--delete)([[:space:]]|$)'; then
  ask 'ブランチの削除はユーザーが判断します（.claude/rules/workflow.md「自律性の境界」）。削除してよいかユーザーに確認してください。'
fi

if has '(^|[[:space:]])git[[:space:]]+push[^|;&]*[[:space:]](-d|--delete)([[:space:]]|$)' ||
  has '(^|[[:space:]])git[[:space:]]+push[^|;&]*[[:space:]]"?'"'"'?:'; then
  ask 'リモートのブランチ削除はユーザーが判断します（.claude/rules/workflow.md「自律性の境界」）。削除してよいかユーザーに確認してください。'
fi

# --- feat/* 同士のマージ ------------------------------------------------
# .claude/rules/git.md「マージルール」で禁止している。作業が絡まってレビュー単位が崩れ、
# 一方だけをリリースへ回す選択ができなくなる。
#
# 見るのは merge だけではない。rebase / pull / cherry-pick でも同じ結果
# （相手の作業が自分のブランチに載る）になるので、字面が merge かどうかで
# 分けると `git rebase feat/other` が素通りする。
# refs/heads/ 接頭辞（`git merge refs/heads/feat/other`）も剥がして比較する
# 取り込む相手のブランチ名を取り出す。自分のブランチをリモートから取り込むだけの
# `git pull origin <自分>` / `git rebase origin/<自分>` は「同士のマージ」ではない。
# pull を対象に入れた分、名前を見ないと日常操作が毎回確認待ちになる
merge_sources=$(printf '%s\n' "$cmd_flags" | awk '
  {
    for (i = 1; i <= NF; i++) {
      if ($i != "git") continue
      s = $(i + 1)
      if (s != "merge" && s != "rebase" && s != "pull" && s != "cherry-pick") continue

      for (j = i + 2; j <= NF; j++) {
        t = $j
        # -- は引数の区切りであって走査の終わりではない。ここで打ち切ると
        # `git merge -- feat/other` のように区切りの後ろへ置いた取り込み元を
        # 見落とす（checkout の -- は「以降はパス」なので、あちらは打ち切ってよい）
        if (t == "--") continue
        if (substr(t, 1, 1) == "-") continue
        # 接頭辞を剥がして比較できる形へ揃える。pull は <リモート> <ブランチ> の
        # 2 引数を取るので、非フラグを全部出して呼び出し側で見る
        sub(/^refs\/remotes\//, "", t)
        sub(/^refs\/heads\//, "", t)
        sub(/^origin\//, "", t)
        print t
      }
    }
  }')

if [ "${current#feat/}" != "$current" ]; then
  for source in $merge_sources; do
    case $source in
      feat/*) ;;
      *) continue ;;
    esac
    [ "$source" = "$current" ] && continue

    ask 'feat/* 同士の取り込み（merge / rebase / pull / cherry-pick）は .claude/rules/git.md「マージルール」で禁止しています（レビュー単位が崩れ、一方だけをリリースへ回せなくなります）。必要なら release/* 経由にするか、実行してよいかユーザーに確認してください。'
  done
fi

# --- アプリ単独のリリースの取り込み --------------------------------------
# release/<アプリ>/<バージョン> は apps/<アプリ>/ の外を含めない約束のリリースで、
# 作業ブランチへは取り込まない（.claude/docs/git-workflow.md「アプリ単独のリリース」）。
# 取り込むと、作業ブランチ経由で全体のリリースにそのアプリの未リリースの変更が混ざる
for source in $merge_sources; do
  case $source in
    release/*/*) ;;
    *) continue ;;
  esac
  [ "$source" = "$current" ] && continue

  ask "アプリ単独のリリース（$source）は作業ブランチへ取り込みません（.claude/docs/git-workflow.md「アプリ単独のリリース」）。全体のリリースに載せるなら release/<バージョン> を取り込んでください。実行してよいかユーザーに確認してください。"
done

# --- ブランチ作成 -------------------------------------------------------
# -B / -C（既存ブランチのリセット付き作成）も、間に挟まる他のフラグも見る。
# checkout -b / switch -c 以外にも、`git branch <名前>` と
# `git worktree add -b <名前>` でブランチは作れる（どちらも素通りしていた）。
# 短縮形だけでなく長い形（--create / --orphan）も見る。
# worktree add はパスとフラグの語順が自由なので、-b の前に非フラグが来る形も許す。
# `git branch` は直後が非フラグのときだけ作成（-d / -m / --list 等は別の操作）
# 短縮フラグは束ねて書ける（`checkout -qb <名前>`）。束の末尾だけを見るのは、
# `-b` / `-c` が値（ブランチ名）を取るため、後ろに別の文字が続く形は git 自身が
# 弾くから。単独トークンの `-b` しか見ないと束で素通りしていた（#354）
NEW_BRANCH_RE='(checkout([[:space:]]+-[^[:space:]]+)*[[:space:]]+(-[A-Za-z]*[bB]|--orphan)|switch([[:space:]]+-[^[:space:]]+)*[[:space:]]+(-[A-Za-z]*[cC]|--create|--orphan)|worktree[[:space:]]+add([[:space:]]+[^[:space:];&|]+)*[[:space:]]+-[A-Za-z]*[bB])'

# `git branch <名前> [<分岐元>]` もブランチを作る。直後が非フラグのときだけ対象に
# する（-d / -D / -m / -r / --list 等はブランチを作らない別の操作）。
# ただし作成の意味を変えないフラグ（--track / -f / -q 等）は間に挟まりうるので、
# それらは読み飛ばす。挟まった形だけ命名・分岐元の検査が素通りしていた
# -l は git 2.19 以降 --list（作成しない）なので入れない
BRANCH_CREATE_FLAG='(-f|--force|-q|--quiet|-t|--track(=[^[:space:];&|]+)?|--no-track|--create-reflog|--recurse-submodules)'
PLAIN_BRANCH_RE="branch([[:space:]]+$BRANCH_CREATE_FLAG)*[[:space:]]+[^-[:space:];&|][^[:space:];&|]*([[:space:]]+[^-[:space:];&|][^[:space:];&|]*)?"

# --orphan は「親を持たないブランチ」を作る。分岐元の検査は下で行うが、そこへ渡す
# 分岐元が無いので現在ブランチへフォールバックし、production 上で実行すると
# 「production から切った」ように見えて実際には何も継承していない状態が通ってしまう。
# 検査のしようがないので、書き方として禁じる
if has '(^|[[:space:]])git[[:space:]]+(checkout|switch)([[:space:]]+-[^[:space:]]+)*[[:space:]]+--orphan([[:space:]]|$)'; then
  deny "--orphan は分岐元を持たないブランチを作るため使用できません（全てのブランチは production から切る）。
  git checkout production && git pull && git checkout -b <名前>"
fi

newbranch=$(printf '%s' "$cmd_flags" |
  grep -oE "(^|[[:space:]])git[[:space:]]+$NEW_BRANCH_RE[[:space:]]+[^[:space:];&|]+" |
  head -1 | awk '{print $NF}')

plain_branch=''
if [ -z "$newbranch" ]; then
  plain_branch=$(printf '%s' "$cmd_flags" |
    grep -oE "(^|[[:space:]])git[[:space:]]+$PLAIN_BRANCH_RE" | head -1)
  # フラグが挟まると位置が動くので、branch の後ろの「最初の非フラグ」を名前とする
  newbranch=$(printf '%s' "$plain_branch" | awk '{ nonflag = 0
    for (i = 1; i <= NF; i++) {
      if (!seen) { if ($i == "branch") seen = 1; continue }
      if (substr($i, 1, 1) == "-") continue
      if (++nonflag == 1) { print $i; exit }
    } }')
fi

# `git worktree add <パス>`（-b 無し）は basename(パス) の名前でブランチを作る。
# <パス> の後ろに既存のコミット / ブランチを書いた形は作成ではないので対象外
if [ -z "$newbranch" ]; then
  newbranch=$(printf '%s' "$cmd_flags" | awk '
    { seen_git = 0; seen_worktree = 0; seen_add = 0
      creates = 1; nonflag = 0; path = ""
      for (i = 1; i <= NF; i++) {
        # 実際の `git worktree add` だけを見る。行のどこかの worktree から
        # 走査すると、`git log --grep worktree add ../x` のような引数でも
        # ブランチ作成と誤認する
        if (!seen_git) { if ($i == "git") seen_git = 1; continue }
        if (!seen_worktree) {
          if ($i == "worktree") { seen_worktree = 1; continue }
          if (substr($i, 1, 1) == "-") continue
          break
        }
        if (!seen_add) { if ($i == "add") seen_add = 1; else break; continue }
        if ($i ~ /^(-[A-Za-z]*[bB]|--detach|--orphan)$/) { creates = 0; break }
        if ($i == "--reason") { i++; continue }
        if (substr($i, 1, 1) == "-") continue
        if (++nonflag == 1) { path = $i; continue }
        # <パス> の次の非フラグは既存の commit-ish
        creates = 0
        break
      }
      if (seen_add && creates && nonflag == 1) {
        sub(/\/+$/, "", path)
        sub(/^.*\//, "", path)
        print path
        exit
      }
      # 見つからなければ次の行（＝次のセグメント）を見る。
      # ここで exit すると `git status && git worktree add ../x` が素通りする
    }')
fi

# `git branch -m|-M|-c|-C [<元>] <新しい名前>` も名前を作る。
#
# **改名（-m / -M）と複製（-c / -C）は別物。** 改名は同じブランチに別名を付けるだけで
# 分岐元を持たないが、複製は指定したブランチの先端に新しいブランチを作る＝分岐そのもの。
# 複製を「分岐元なし」として扱うと、`git branch -C feat/existing claude/new` で
# 分岐元の検査を丸ごと迂回できる
rename_only=''
copy_base=''
if [ -z "$newbranch" ]; then
  branch_form=$(printf '%s' "$cmd_flags" | awk '
    {
      seen_git = 0; seen_branch = 0; kind = ""; count = 0
      for (i = 1; i <= NF; i++) {
        if (!seen_git) { if ($i == "git") seen_git = 1; continue }
        if (!seen_branch) {
          if ($i == "branch") { seen_branch = 1; continue }
          if (substr($i, 1, 1) == "-") continue
          break
        }
        if ($i ~ /^(-[mM]|--move)$/) { kind = "move"; continue }
        if ($i ~ /^(-[cC]|--copy)$/) { kind = "copy"; continue }
        if (substr($i, 1, 1) == "-") continue
        names[++count] = $i
      }
      if (kind == "" || count == 0) next
      # <元> <新> の 2 つ書かれていれば元が分岐元。1 つなら現在ブランチが元
      print kind "\t" names[count] "\t" (count >= 2 ? names[count - 1] : "")
      exit
    }')

  if [ -n "$branch_form" ]; then
    newbranch=$(printf '%s' "$branch_form" | cut -f2)

    if [ "$(printf '%s' "$branch_form" | cut -f1)" = "copy" ]; then
      copy_base=$(unquote "$(printf '%s' "$branch_form" | cut -f3)")
      [ -n "$copy_base" ] || copy_base=$current
    else
      rename_only=1
    fi
  fi
fi

newbranch=$(unquote "$newbranch")

# claude/* はハーネス（Claude Code の Web / GitHub Action 等）がセッション用に
# 作るブランチで、命名も分岐元もこちらでは決められないため免除している。
# ただし免除するのは**そのセッションの中だけ**。既に claude/* にいるときに限る。
# production にいるときの `git checkout -b claude/Whatever feat/existing` まで
# 通してしまうと、命名・分岐元の検査を claude/ を付けるだけで外せることになる
harness_session=0
case "$current" in
  claude/*) harness_session=1 ;;
esac

if [ -n "$newbranch" ]; then
  case "$newbranch" in
    feat/* | fix/* | refactor/* | chore/* | test/* | docs/* | release/* | hotfix/*) ;;
    claude/*)
      [ "$harness_session" -eq 1 ] ||
        deny "claude/* はハーネスがセッション用に作るブランチで、自分で切るものではありません: $newbranch。作業ブランチは feat/ fix/ refactor/ chore/ test/ docs/ release/ hotfix/ のいずれかで始めてください。"
      ;;
    *)
      deny "ブランチ命名規則違反です: $newbranch。feat/ fix/ refactor/ chore/ test/ docs/ release/ hotfix/ のいずれかで始めてください（claude/* はハーネスのセッション用ブランチのための例外で、そのセッションの中でのみ使えます）。"
      ;;
  esac

  # プレフィックスの後ろはケバブケース（小文字英数字とハイフン）。
  # release/hotfix はバージョン表記（1.0.0 / 1.0.0-rc1）を使うためドットも許す。
  # release は アプリ単独のリリース release/<アプリ>/<バージョン> も許す
  # （<アプリ> はケバブケース。.claude/docs/git-workflow.md「アプリ単独のリリース」）
  branch_name=${newbranch#*/}
  case "$newbranch" in
    # 名前はハーネスが決めるので形式は問わない（到達するのは claude/* セッションの中だけ）
    claude/*) ;;
    release/*)
      printf '%s' "$branch_name" | grep -Eq '^([a-z0-9]+(-[a-z0-9]+)*/)?[a-z0-9]+([.-][a-z0-9]+)*$' ||
        deny "ブランチ名が命名規則に合いません: $newbranch。release/ の後ろはバージョン表記（例: release/1.0.0）か、アプリ単独のリリースなら <アプリ>/<バージョン>（例: release/site/0.1.0）にしてください。"
      ;;
    hotfix/*)
      printf '%s' "$branch_name" | grep -Eq '^[a-z0-9]+([.-][a-z0-9]+)*$' ||
        deny "ブランチ名が命名規則に合いません: $newbranch。hotfix/ の後ろはバージョン表記（例: hotfix/1.0.1）にしてください。"
      ;;
    *)
      printf '%s' "$branch_name" | grep -Eq '^[a-z0-9]+(-[a-z0-9]+)*$' ||
        deny "ブランチ名はケバブケース（小文字英数字とハイフン区切り）にしてください: $newbranch。例: feat/user-profile、チケット番号があれば feat/123-user-profile"
      ;;
  esac

  # ここから先は「新しく切る」ときの検査。改名（-m / -M）は分岐元を持たない
  [ -n "$rename_only" ] && exit 0

  # 最新の remote 情報を持たずに切ると、進行中の release/* を見落として
  # 何ヶ月も古い土台の上で作業を始めてしまう
  # git -C <別 worktree> のときはそちらの FETCH_HEAD を見る（セッション側ではない）
  gitdir=$(git -C "${guard_dir:-.}" rev-parse --git-dir 2>/dev/null)
  case $gitdir in
    /*) ;;
    *) gitdir=$(cd "${guard_dir:-.}" 2>/dev/null && cd "$gitdir" 2>/dev/null && pwd -P) ;;
  esac
  fetch_hint="先に次を実行して、進行中のリリースを確認してください:
  git fetch origin --prune && git branch -r --list 'origin/release/*'"

  if [ ! -e "$gitdir/FETCH_HEAD" ]; then
    deny "このリポジトリでまだ一度も fetch していません。$fetch_hint"
  # find が使えない環境では鮮度を判定できないので、ブロックせず通す
  elif fresh=$(find "$gitdir/FETCH_HEAD" -mmin -15 2>/dev/null) && [ -z "$fresh" ]; then
    deny "直近15分以内に fetch していません。git branch -a はローカルの参照しか表示しないため、$fetch_hint"
  fi

  # 分岐元は production（例外: QA 修正の fix/* は release/* から切る）
  # 分岐元はブランチ名より後ろの「最初の非フラグトークン」。そう決めないと
  # git checkout -b docs/example -q の -q を分岐元と誤認してしまう。
  newbranch_re=$(printf '%s' "$newbranch" | sed 's|[^a-zA-Z0-9_/-]|\\&|g')
  base=$(printf '%s' "$plain_branch" | awk '{ nonflag = 0
    for (i = 1; i <= NF; i++) {
      if (!seen) { if ($i == "branch") seen = 1; continue }
      if (substr($i, 1, 1) == "-") continue
      if (++nonflag == 2) { print $i; exit }
    } }')
  [ -n "$base" ] || base=$(printf '%s' "$cmd_flags" |
    grep -oE "$NEW_BRANCH_RE[[:space:]]+\"?'?$newbranch_re'?\"?([[:space:]]+[^[:space:];&|]+)*" |
    head -1 |
    awk '{ stage = 0; is_wt = 0; seen_add = 0; path_before = 0
           for (i = 1; i <= NF; i++) {
             # -b / -B / -c / -C（と長い形）の次の非フラグがブランチ名、その次が分岐元
             if (stage == 0) {
               if ($i == "worktree") { is_wt = 1; continue }
               if (is_wt && $i == "add") { seen_add = 1; continue }
               if ($i ~ /^(-[A-Za-z]*[bBcC]|--create|--orphan)$/) { stage = 1; continue }
               # worktree add のパスが -b より前に来た語順
               if (seen_add && substr($i, 1, 1) != "-") path_before = 1
               continue
             }
             if (substr($i, 1, 1) == "-") continue
             if (stage == 1) { stage = 2; continue }
             # worktree add は <path> [<commit-ish>] の順。パスを分岐元と誤認しない
             if (is_wt && !path_before && stage == 2) { stage = 3; continue }
             print $i; exit
           } }')
  # 複製（-c / -C）の分岐元は上の解析では取れない。先に決めたものを使う
  [ -n "$copy_base" ] && base=$copy_base

  # 同一コマンド内で production へ切り替えてから分岐する（ドキュメントの手順）ケースを
  # 現在ブランチ起点と誤判定しないよう、チェーンの前半を分岐元として扱う。
  #
  # 見方はコミット先の判定（switch_info）と揃える（#387）:
  #   - フラグは読み飛ばして最初の非フラグ語を切り替え先とする。`checkout` の直後に
  #     `production` が来る形だけを見ていると、`git checkout -q production && …` が外れる
  #   - ブランチを作るコマンドより**前**の切り替えだけを見る
  #   - && 以外の区切り（; 改行 | & ||）を跨いだら、切り替えの成功を前提にできない。
  #     `git checkout production ; git checkout -b feat/x` は checkout が失敗しても
  #     分岐が走り、現在ブランチから切られる
  if [ -z "$base" ]; then
    switched_to=$(printf '%s\n' "$cmd_flags" |
      awk -v seq_break="$MARK_SEQ" -v name="$newbranch" '
      BEGIN { sq = sprintf("%c", 39); dq = sprintf("%c", 34) }
      function bare(t) { gsub(sq, "", t); gsub(dq, "", t); return t }
      $0 == seq_break { found = ""; next }
      {
        g = 0
        for (i = 1; i <= NF; i++) if ($i == "git") { g = i; break }
        if (g == 0) next
        s = $(g + 1)
        if (s != "checkout" && s != "switch" && s != "branch" && s != "worktree") next

        # 作ろうとしているブランチの名前が現れる行が「分岐するコマンド」。
        # worktree add <パス> は basename(パス) が名前になる
        for (j = g + 2; j <= NF; j++) {
          t = bare($j)
          sub(/\/+$/, "", t)
          if (t == name || (s == "worktree" && length(t) > length(name) &&
              substr(t, length(t) - length(name)) == "/" name)) {
            print found
            exit
          }
        }
        if (s != "checkout" && s != "switch") next

        # パスの復元（`checkout production -- file` / `checkout -p production`）は
        # ブランチを切り替えない。切り替えとして数えると、現在ブランチのまま
        # 「production から切った」ことになる
        #
        # 復元とみなすのは checkout の、`--` の後ろにパスがある形・-p・ブランチ名の
        # 後ろに語が続く形（`checkout production README.md`）。`checkout <branch> --`
        # （後ろが空）は切り替え。switch にパスの復元は無い。
        # ブランチを作る形（-b <名前> <起点>）は語が 2 つあっても復元ではない
        restores = 0; creates = 0; words = 0; after_dd = -1
        for (j = g + 2; j <= NF; j++) {
          if (after_dd >= 0) { after_dd++; continue }
          if ($j == "--") { after_dd = 0; continue }
          if ($j == "-p" || $j == "--patch") restores = 1
          if ($j == "-b" || $j == "-B" || $j == "--orphan") creates = 1
          if (substr($j, 1, 1) != "-") words++
        }
        if (s == "checkout" && !creates && (restores || after_dd > 0 || words > 1)) next

        for (j = g + 2; j <= NF; j++) {
          t = $j
          if (t == "--") break
          # `checkout -` は直前のブランチへ戻る。行き先はここからは分からない
          if (t == "-") { found = ""; break }
          if (substr(t, 1, 1) == "-") {
            # 別のブランチを作って移る形。以降の現在地はそのブランチ
            if (t == "-b" || t == "-B" || t == "-c" || t == "-C" || t == "--create") {
              if (j < NF) found = bare($(j + 1))
              break
            }
            continue
          }
          found = bare(t)
          break
        }
      }')

    [ "$switched_to" = "production" ] && base="production"
  fi
  [ -z "$base" ] && base="$current"
  base=${base#refs/remotes/origin/}
  base=${base#origin/}
  base=${base#refs/heads/}
  # HEAD / @ は現在ブランチ。解決しないと production 上で `git checkout -b feat/x HEAD`
  # が「分岐元: HEAD」として拒否される
  case "$base" in
    HEAD | @) base=$current ;;
  esac

  case "$newbranch" in
    # セッションブランチの切り直し（マージ済み PR のあとに production から取り直す
    # 手順）を通す。それ以外の分岐元は claude/ を付けた検査逃れになるので拒否する
    claude/*)
      case "$base" in
        production | "$current") ;;
        *) deny "claude/* は production か現在のセッションブランチ（$current）から切ってください（現在の分岐元: $base）。ハーネスのセッション用ブランチのための例外であって、分岐元の検査を外すためのものではありません。" ;;
      esac
      ;;
    fix/*)
      case "$base" in
        production | release/*) ;;
        *) deny "fix/* は production または release/* から切ってください（現在の分岐元: $base）。" ;;
      esac
      ;;
    *)
      if [ "$base" != "production" ]; then
        deny "作業ブランチは production から切ってください（現在の分岐元: $base）。release/* から切るとそのリリース行きに固定され、次のリリースへ回す選択ができなくなります。
  git checkout production && git pull && git checkout -b $newbranch"
      fi
      ;;
  esac
fi

exit 0
