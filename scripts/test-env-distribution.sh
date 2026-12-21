#!/usr/bin/env bash
set -u

# scripts/use-env.sh が配る env ファイルの回帰テスト。
#
# 配布は「どのキーがどのファイルへ行くか」が全てで、間違えると
#   - 足りない: SSR や Functions で undefined になる（本番で初めて分かる）
#   - 多すぎる: 秘密が関数の環境変数として載り、閲覧者ロールから読める
# のどちらかになる。どちらも型チェックにもテストにも引っかからないため、ここで固定する。
#
# 検証するもの（[n] は下のセクション番号）:
#   [1] apps/web/.env が SSR で読むキーと NEXT_PUBLIC_* を持ち、秘密を持たない
#   [2] apps/functions/.env が許可リストのキーだけを持ち、秘密を持たない（functions 層のみ）
#   [3] .env.local / apps/web/.env.development.local は全文コピーされ、apps/web/.env.local は作らない
#   [4] 環境を切り替えると、前の環境の値が消えて新しい値が入る
#   [5] 許可リストのキーが Cloud Functions の予約語に当たらない
#   [6] デプロイ中は apps/web/.env.* が退避され、終わると戻る
#   [7] デプロイ前チェックの next build も、退避した状態で走る
#   [8] Firestore のデータベース ID が環境と食い違っていたら止める（firebase 層のみ）
#   [9] scripts/project-env-keys.sh で派生が足したキーも配る
#  [10] production 以外の SYNC_SUBSCRIPTION_CLAIMS=true を止める（billing 層のみ）
#
# 「ファイルが無いので grep が空振りして緑」を避けるため、内容を見る前に
# 必ず存在を主張する。層を持たない構成では、その層のセクションごと飛ばす。

cd "$(dirname "$0")/.."
REPO=$(pwd)

passed=0
failed=0

pass() {
  passed=$((passed + 1))
  echo "  [ok] $1"
}

fail() {
  failed=$((failed + 1))
  echo "  [NG] $1"
  if [ -n "${2:-}" ]; then
    echo "$2" | sed 's/^/       /'
  fi
}

# 集計して終わる。前提が欠けて以降を実行できないときも、ここまでの結果は出す
summarize() {
  echo ""
  echo "=== 結果: ${passed} 件成功 / ${failed} 件失敗 ==="

  [ "$failed" -eq 0 ]
}

# 内容を検査する前に、そのファイルが在ることを主張する。
# grep -q は対象が無ければ非ゼロを返すため、存在確認を挟まないと
# 「載っていない」系の assert がファイルごと消えても緑のままになる
require_file() {
  if [ -f "$1" ]; then
    pass "$2"
    return 0
  fi

  fail "$2（ファイルが無い）" "$1"
  return 1
}

WORK=$(mktemp -d) || exit 1

if [ -z "$WORK" ] || [ ! -d "$WORK" ]; then
  echo "作業ディレクトリを作れませんでした。" >&2
  exit 1
fi

trap 'rm -rf "$WORK"' EXIT

cp -R "$REPO/scripts" "$WORK/scripts"

# 「.env.<環境名> に無いキーの行は書かない」を検証するため、フィクスチャに
# 存在しないキーを許可リストへ足した版で回す（本体の許可リストは変えない）。
#
# use-env.sh の書式が変わってこの置換が当たらなくなると、検証したい状況が
# そもそも作られないまま全件緑になる。当たったことを下で必ず確かめる
UNSET_KEY_PATCH='WEB_SSR_ENV_KEYS=(\
  UNSET_KEY'
sed -i.bak "s/^WEB_SSR_ENV_KEYS=($/${UNSET_KEY_PATCH}/" "$WORK/scripts/use-env.sh" 2>/dev/null ||
  sed -i '' "s/^WEB_SSR_ENV_KEYS=($/${UNSET_KEY_PATCH}/" "$WORK/scripts/use-env.sh"
rm -f "$WORK/scripts/use-env.sh.bak"

if ! grep -q '^  UNSET_KEY$' "$WORK/scripts/use-env.sh"; then
  echo "テストの前提を作れませんでした。" >&2
  echo "  scripts/use-env.sh の WEB_SSR_ENV_KEYS=( の書式が変わって、" >&2
  echo "  テスト用のキーを差し込む置換が当たらなくなっています。" >&2
  echo "  このまま進めると「.env.<環境名> に無いキーの行は書かない」の検証が" >&2
  echo "  素通りするため、ここで止めます。" >&2
  exit 1
fi
mkdir -p "$WORK/apps/web" "$WORK/apps/functions" "$WORK/apps/mobile"

# [6] で deploy.sh を回すために要るもの（firebase.json / package.json / git）
cat >"$WORK/firebase.json" <<'JSON'
{ "hosting": { "source": "apps/web" } }
JSON
cat >"$WORK/package.json" <<'JSON'
{ "name": "fixture", "private": true, "workspaces": ["apps/*"] }
JSON
cat >"$WORK/apps/web/package.json" <<'JSON'
{ "name": "@fixture/web", "version": "0.0.0" }
JSON
cat >"$WORK/apps/functions/package.json" <<'JSON'
{ "name": "@fixture/functions", "version": "0.0.0" }
JSON
git -C "$WORK" init -q .

# use-env.sh の末尾は firebase use を呼ぶ。CLI もログインも無い環境で回すため
# スタブを PATH の先頭に置く
mkdir -p "$WORK/bin"
printf '#!/bin/sh\nexit 0\n' >"$WORK/bin/firebase"
chmod +x "$WORK/bin/firebase"

SECRET_VALUE='SHOULD_NOT_BE_DISTRIBUTED'

cat >"$WORK/.env.staging" <<ENVFILE
BASIC_AUTH_CREDENTIALS=user:staging-password
NEXT_PUBLIC_GTM_ID=GTM-STAGING
ALLOWED_ORIGINS=https://staging.example.com
FIREBASE_SERVICE_ACCOUNT_KEY=${SECRET_VALUE}
STRIPE_SECRET_KEY=${SECRET_VALUE}
ENVFILE

cat >"$WORK/.env.production" <<'ENVFILE'
BASIC_AUTH_CREDENTIALS=user:production-password
NEXT_PUBLIC_GTM_ID=GTM-PRODUCTION
ALLOWED_ORIGINS=https://example.com
ENVFILE

run_use_env() {
  (cd "$WORK" && PATH="$WORK/bin:$PATH" bash scripts/use-env.sh "$1" >"$WORK/use-env.log" 2>&1)
}

echo "=== use-env.sh の配布内容 ==="
echo ""

# functions 層を持たない構成（core / core + firebase）では apps/functions/.env を
# 配らない。採用の判定は use-env.sh に許可リストの宣言が残っているかで行う
# （layers.json を持たない古い派生でも動く）。
#
# ここで層マーカーの文字列そのものを書かないこと。書くと remove-layer.mjs が
# **このファイルのその行を本物のマーカーとみなし**、対応する end が無いため
# ファイル末尾まで削り落とす（実際に踏んで 276 行が 104 行になった）
HAS_FUNCTIONS_LAYER=false
if grep -q '^FUNCTIONS_ENV_KEYS=(' "$REPO/scripts/use-env.sh"; then
  HAS_FUNCTIONS_LAYER=true
fi

echo "[1] apps/web/.env（framework-backed hosting の SSR 関数が読む）"

# 以前の use-env.sh が書いた apps/web/.env.local が残っている状態から始める（[3] で消えることを見る）
printf 'FIREBASE_API_KEY=%s\n' "$SECRET_VALUE" >"$WORK/apps/web/.env.local"

if ! run_use_env staging; then
  fail "use-env.sh staging が失敗した" "$(cat "$WORK/use-env.log")"
else
  pass "use-env.sh staging が通る"
fi

if require_file "$WORK/apps/web/.env" "apps/web/.env が生成される"; then
  if grep -qx 'BASIC_AUTH_CREDENTIALS=user:staging-password' "$WORK/apps/web/.env"; then
    pass "SSR で読むキーが載る（BASIC_AUTH_CREDENTIALS）"
  else
    fail "BASIC_AUTH_CREDENTIALS が apps/web/.env に無い（dev/stg の Basic 認証が効かない）" \
      "$(cat "$WORK/apps/web/.env")"
  fi

  if grep -q "$SECRET_VALUE" "$WORK/apps/web/.env"; then
    fail "apps/web/.env に秘密が載っている（関数の環境変数は閲覧者ロールから読める）" \
      "$(grep -n "$SECRET_VALUE" "$WORK/apps/web/.env")"
  else
    pass "apps/web/.env に秘密が載らない"
  fi

  # deploy.sh はデプロイ中 apps/web/.env.* を退避するため、その間の next build は
  # .env から NEXT_PUBLIC_* を読む。載っていないとビルド成果物から値が消える
  if grep -qx 'NEXT_PUBLIC_GTM_ID=GTM-STAGING' "$WORK/apps/web/.env"; then
    pass "apps/web/.env に NEXT_PUBLIC_* が載る（apps/web/.env.* 退避中のビルド用）"
  else
    fail "apps/web/.env に NEXT_PUBLIC_* が無い（退避中のビルドで値が消える）" \
      "$(cat "$WORK/apps/web/.env")"
  fi

  # .env.<環境名> に無いキーは行を書かない（空の値で上書きしない）
  if grep -q '^UNSET_KEY=' "$WORK/apps/web/.env"; then
    fail "許可リストにあるが .env.staging に無いキーの行が書かれている" \
      "$(grep -n '^UNSET_KEY=' "$WORK/apps/web/.env")"
  else
    pass ".env.<環境名> に無いキーは行を書かない"
  fi
fi

echo ""

if [ "$HAS_FUNCTIONS_LAYER" = true ]; then
  echo "[2] apps/functions/.env（Functions が読む）"

  if require_file "$WORK/apps/functions/.env" "apps/functions/.env が生成される"; then
    if grep -qx 'ALLOWED_ORIGINS=https://staging.example.com' "$WORK/apps/functions/.env"; then
      pass "許可リストのキーが載る（ALLOWED_ORIGINS）"
    else
      fail "ALLOWED_ORIGINS が apps/functions/.env に無い" \
        "$(cat "$WORK/apps/functions/.env")"
    fi

    if grep -q "$SECRET_VALUE" "$WORK/apps/functions/.env"; then
      fail "apps/functions/.env に秘密が載っている" \
        "$(grep -n "$SECRET_VALUE" "$WORK/apps/functions/.env")"
    else
      pass "apps/functions/.env に秘密が載らない"
    fi
  fi
else
  echo "[2] apps/functions/.env — functions 層が無いので飛ばす"
fi

echo ""
echo "[3] 全文コピー（ローカル開発の next dev が読む）"

for target in .env.local apps/web/.env.development.local apps/web/.env.production.local; do
  if require_file "$WORK/$target" "$target が生成される"; then
    if grep -q "$SECRET_VALUE" "$WORK/$target"; then
      pass "$target は全文（サーバー専用の値も含む）"
    else
      fail "$target が全文になっていない" "$(cat "$WORK/$target")"
    fi
  fi
done

# apps/web/.env.local は Firebase エミュレーターが SSR 関数の環境変数として読む。
# 全文コピーが入ると FIREBASE_* が予約プレフィックスの検査に当たり、SSR 関数ごと
# 読み込めなくなる（#415）。以前の版が書いたものも消えていること
if [ -e "$WORK/apps/web/.env.local" ]; then
  fail "apps/web/.env.local が残っている（エミュレーターが FIREBASE_* を読んで SSR 関数が失敗する）" \
    "$(cat "$WORK/apps/web/.env.local")"
else
  pass "apps/web/.env.local を作らない（以前の版が書いたものも消す）"
fi

echo ""
echo "[4] 環境の切り替え"

if ! run_use_env production; then
  fail "use-env.sh production が失敗した" "$(cat "$WORK/use-env.log")"
else
  pass "use-env.sh production が通る"
fi

if grep -q 'staging-password' "$WORK/apps/web/.env" 2>/dev/null; then
  fail "apps/web/.env に前の環境の値が残っている（別環境の設定で SSR が動く）" \
    "$(cat "$WORK/apps/web/.env")"
else
  pass "apps/web/.env に前の環境の値が残らない"
fi

# 「消える」だけでなく「新しい値が入る」ことも見る。
# 見ないと、生成が空になるバグを通してしまう
if grep -qx 'BASIC_AUTH_CREDENTIALS=user:production-password' "$WORK/apps/web/.env" 2>/dev/null; then
  pass "apps/web/.env に切り替え先の値が入る"
else
  fail "apps/web/.env に切り替え先の値が入っていない" "$(cat "$WORK/apps/web/.env" 2>&1)"
fi

if [ "$HAS_FUNCTIONS_LAYER" = true ]; then
  if grep -q 'staging.example.com' "$WORK/apps/functions/.env" 2>/dev/null; then
    fail "apps/functions/.env に前の環境の値が残っている" \
      "$(cat "$WORK/apps/functions/.env")"
  else
    pass "apps/functions/.env に前の環境の値が残らない"
  fi

  if grep -qx 'ALLOWED_ORIGINS=https://example.com' "$WORK/apps/functions/.env" 2>/dev/null; then
    pass "apps/functions/.env に切り替え先の値が入る"
  else
    fail "apps/functions/.env に切り替え先の値が入っていない" \
      "$(cat "$WORK/apps/functions/.env" 2>&1)"
  fi
fi

echo ""
echo "[5] 許可リストのキーが Cloud Functions の予約語に当たらない"

# firebase-tools の lib/functions/env.js が弾くもの。当たると firebase deploy が
# Failed to validate key で止まる（秘密の混入より先に、デプロイ自体が落ちる）
RESERVED_PREFIXES='X_GOOGLE_ FIREBASE_ EXT_'
RESERVED_KEYS='FIREBASE_CONFIG CLOUD_RUNTIME_CONFIG EVENTARC_CLOUD_EVENT_SOURCE ENTRY_POINT GCP_PROJECT GCLOUD_PROJECT GOOGLE_CLOUD_PROJECT FUNCTION_TRIGGER_TYPE FUNCTION_NAME FUNCTION_MEMORY_MB FUNCTION_TIMEOUT_SEC FUNCTION_IDENTITY FUNCTION_REGION FUNCTION_TARGET FUNCTION_SIGNATURE_TYPE K_SERVICE K_REVISION PORT K_CONFIGURATION'

# use-env.sh の許可リストに載っているキーを取り出す
allowlist_keys=$(
  sed -n '/^WEB_SSR_ENV_KEYS=(/,/^)/p;/^FUNCTIONS_ENV_KEYS=(/,/^)/p' "$REPO/scripts/use-env.sh" |
    grep -vE '^(WEB_SSR_ENV_KEYS|FUNCTIONS_ENV_KEYS)=\(|^\)|^\s*#' |
    tr -d ' \t' | grep -v '^$'
)

# 派生が scripts/project-env-keys.sh で足したキーも同じく照合する（書式は自由なので、
# 読み込んだ結果の配列を見る）
if [ -f "$REPO/scripts/project-env-keys.sh" ]; then
  project_keys=$(
    bash -c '
      EXTRA_WEB_SSR_ENV_KEYS=()
      EXTRA_FUNCTIONS_ENV_KEYS=()
      . "$1"
      printf "%s\n" ${EXTRA_WEB_SSR_ENV_KEYS[@]+"${EXTRA_WEB_SSR_ENV_KEYS[@]}"} \
        ${EXTRA_FUNCTIONS_ENV_KEYS[@]+"${EXTRA_FUNCTIONS_ENV_KEYS[@]}"}
    ' _ "$REPO/scripts/project-env-keys.sh"
  )
  allowlist_keys=$(printf '%s\n%s\n' "$allowlist_keys" "$project_keys" | grep -v '^$')
fi

if [ -z "$allowlist_keys" ]; then
  fail "use-env.sh から許可リストを読み取れない" "検査が素通りしてしまいます"
else
  reserved_hits=""

  while IFS= read -r key; do
    [ -n "$key" ] || continue

    for reserved in $RESERVED_KEYS; do
      [ "$key" = "$reserved" ] && reserved_hits="${reserved_hits}${key}（予約キー）
"
    done

    for prefix in $RESERVED_PREFIXES; do
      case "$key" in
        "$prefix"*) reserved_hits="${reserved_hits}${key}（予約プレフィックス ${prefix}）
" ;;
      esac
    done
  done <<EOF
$allowlist_keys
EOF

  if [ -z "$reserved_hits" ]; then
    pass "許可リストのキーは全て予約語に当たらない"
  else
    fail "許可リストに Cloud Functions の予約語がある（firebase deploy が失敗する）" \
      "$(printf '%s' "$reserved_hits")"
  fi
fi

echo ""
echo "[6] デプロイ中は apps/web/.env.* を退避する（関数へ同梱させない）"

# firebase をスタブに差し替え、deploy.sh が firebase deploy を呼んだ時点の
# ファイルの状態を記録する。framework-backed hosting は apps/web/.env.* を
# 関数のソースへ同梱するため、その瞬間に全文コピーが在ってはいけない（#329）
cat >"$WORK/bin/firebase" <<'STUB'
#!/bin/sh
# deploy のときだけ、その時点の apps/web/ の状態を記録する。
# アダプタが関数のソースを組み立てるのはこの瞬間なので、ここで見えるものが
# そのまま同梱される
case "$1" in
  deploy)
    ls -a apps/web 2>/dev/null | grep -E '^\.env' >>"$DEPLOY_SNAPSHOT"
    cat apps/web/.env 2>/dev/null >>"$DEPLOY_ENV_CONTENT"
    ;;
esac
exit 0
STUB
chmod +x "$WORK/bin/firebase"

DEPLOY_SNAPSHOT="$WORK/deploy-snapshot.txt"
DEPLOY_ENV_CONTENT="$WORK/deploy-env-content.txt"
: >"$DEPLOY_SNAPSHOT"
: >"$DEPLOY_ENV_CONTENT"
export DEPLOY_SNAPSHOT DEPLOY_ENV_CONTENT

# 退避をすり抜ける経路が無いか見るため、全文コピー以外も置いておく
printf 'LEAK_CHECK=%s\n' "$SECRET_VALUE" >"$WORK/apps/web/.env.test.local"

# 事前チェック（type-check / lint / test / build）は node_modules が要るので飛ばす。
# 検証したいのは env ファイルの出し入れだけ。
#
# deploy.sh は派生プロジェクトが自分の版に書き換えることがある（`.templatesyncignore` に
# `scripts/deploy.sh` を足した場合は、その版が同期後も残る）。その版が SKIP_CHECKS を
# 落としていると事前チェックに入って `yarn type-check` で止まり、「env の配り方が壊れている」
# ように見える失敗になる。原因を名指しできるよう先に見る（#341）
# ファイルが無いのか、契約が無いのかを分ける。grep 直呼びだと、対象が無いときも
# 「SKIP_CHECKS に対応していない」と報告してしまう（grep はエラー時も非ゼロを返す）
if ! require_file "$WORK/scripts/deploy.sh" "scripts/deploy.sh がある"; then
  summarize
  exit
elif ! grep -q 'SKIP_CHECKS' "$WORK/scripts/deploy.sh"; then
  fail "deploy.sh が SKIP_CHECKS に対応していない（[6] を実行できない）" \
    "scripts/deploy.sh のデプロイ前チェックを SKIP_CHECKS=1 で省略できるようにしてください。
このテストは node_modules の無い一時ツリーで deploy.sh を回すため、省略できないと
env の配り方とは無関係な理由（yarn type-check）で止まります。
.github/workflows/deploy.yml も同じ理由で SKIP_CHECKS=1 を渡しています
（→ .claude/docs/git-workflow.md「deploy.sh を書き換えるときに保つ約束」）。"

  # 以降の [6] は deploy.sh を回せた前提なので、続けても実行できない理由で赤が増えるだけ
  summarize
  exit
fi

if (cd "$WORK" && PATH="$WORK/bin:$PATH" SKIP_CHECKS=1 \
  bash scripts/deploy.sh staging --only hosting >"$WORK/deploy.log" 2>&1); then
  pass "deploy.sh が通る（firebase はスタブ）"
else
  fail "deploy.sh が失敗した" "$(tail -20 "$WORK/deploy.log")"
fi

if [ -s "$DEPLOY_SNAPSHOT" ]; then
  pass "firebase deploy が呼ばれた"

  if grep -qx '.env.development.local' "$DEPLOY_SNAPSHOT"; then
    fail "デプロイ中に apps/web/.env.development.local が残っている（秘密が関数へ同梱される）" \
      "$(cat "$DEPLOY_SNAPSHOT")"
  else
    pass "デプロイ中は apps/web/.env.development.local（全文コピー）が無い"
  fi

  if grep -qx '.env' "$DEPLOY_SNAPSHOT"; then
    pass "デプロイ中も apps/web/.env は在る（ビルドと SSR がこれを読む）"
  else
    fail "デプロイ中に apps/web/.env が無い（NEXT_PUBLIC_* とサーバー変数が届かない）" \
      "$(cat "$DEPLOY_SNAPSHOT")"
  fi
else
  fail "firebase deploy が呼ばれていない（検証が素通りしている）" "$(tail -20 "$WORK/deploy.log")"
fi

# 「その瞬間の apps/web/.env の中身」を直接見る。これがそのまま関数の環境変数になる
if [ -s "$DEPLOY_ENV_CONTENT" ]; then
  if grep -q "$SECRET_VALUE" "$DEPLOY_ENV_CONTENT"; then
    fail "デプロイ時点の apps/web/.env に秘密が入っている" \
      "$(grep -n "$SECRET_VALUE" "$DEPLOY_ENV_CONTENT")"
  else
    pass "デプロイ時点の apps/web/.env に秘密が無い"
  fi

  if grep -q '^NEXT_PUBLIC_' "$DEPLOY_ENV_CONTENT"; then
    pass "デプロイ時点の apps/web/.env に NEXT_PUBLIC_* が入っている"
  else
    fail "デプロイ時点の apps/web/.env に NEXT_PUBLIC_* が無い（ビルドで値が消える）" \
      "$(cat "$DEPLOY_ENV_CONTENT")"
  fi
else
  fail "デプロイ時点の apps/web/.env を読めていない" "$(cat "$WORK/deploy.log" | tail -10)"
fi

# 全文コピー以外の .env.* も同梱されるので、まとめて退避されている必要がある
if grep -qxE '[.]env[.](production|test)[.]local' "$DEPLOY_SNAPSHOT" 2>/dev/null; then
  fail "デプロイ中に apps/web/.env.production.local / .env.test.local が残っている（同じ経路で同梱される）" \
    "$(cat "$DEPLOY_SNAPSHOT")"
else
  pass "デプロイ中は全文コピー以外の .env.* も退避されている"
fi

# 退避したものは必ず戻す。戻らないとローカル開発が壊れる
for restored in .env.development.local .env.production.local .env.test.local; do
  if [ -f "$WORK/apps/web/$restored" ]; then
    pass "デプロイ後に apps/web/$restored が戻る"
  else
    fail "apps/web/$restored が戻っていない（ローカル開発が壊れる）" \
      "$(ls -a "$WORK/apps/web")"
  fi
done

# 退避ディレクトリを残さない
if [ -d "$WORK/.deploy-env-stash" ]; then
  fail "退避ディレクトリが残っている" "$(ls -a "$WORK/.deploy-env-stash")"
else
  pass "退避ディレクトリを残さない"
fi

echo ""
echo "[7] デプロイ前チェックのビルドも退避した状態で走る"

# 事前チェックのビルドが全文コピー（.env.production.local）を読むと、firebase deploy の
# 中のビルド（apps/web/.env だけを読む）と結果が食い違い、WEB_SSR_ENV_KEYS の
# 載せ忘れを事前チェックで拾えない。yarn をスタブにして、yarn build が呼ばれた時点の
# apps/web/ を記録する（type-check / lint / test は何もしない）
BUILD_SNAPSHOT="$WORK/build-snapshot.txt"
: >"$BUILD_SNAPSHOT"
export BUILD_SNAPSHOT

cat >"$WORK/bin/yarn" <<'STUB'
#!/bin/sh
case "$1" in
  build) ls -a apps/web 2>/dev/null | grep -E '^[.]env' >>"$BUILD_SNAPSHOT" ;;
esac
exit 0
STUB
chmod +x "$WORK/bin/yarn"

if (cd "$WORK" && PATH="$WORK/bin:$PATH" \
  bash scripts/deploy.sh staging --only hosting >"$WORK/deploy-checks.log" 2>&1); then
  pass "事前チェック込みの deploy.sh が通る（yarn と firebase はスタブ）"
else
  fail "事前チェック込みの deploy.sh が失敗した" "$(tail -20 "$WORK/deploy-checks.log")"
fi

if [ ! -s "$BUILD_SNAPSHOT" ]; then
  fail "事前チェックの yarn build が呼ばれていない（検証が素通りしている）" \
    "$(tail -20 "$WORK/deploy-checks.log")"
elif grep -qxE '[.]env[.].+' "$BUILD_SNAPSHOT"; then
  fail "事前チェックのビルド中に apps/web/.env.* が残っている（デプロイ時のビルドと env が食い違う）" \
    "$(cat "$BUILD_SNAPSHOT")"
else
  pass "事前チェックのビルド中は apps/web/.env だけが在る"
fi

for restored in .env.development.local .env.production.local; do
  if [ -f "$WORK/apps/web/$restored" ]; then
    pass "事前チェック込みのデプロイ後も apps/web/$restored が戻る"
  else
    fail "apps/web/$restored が戻っていない（ローカル開発が壊れる）" "$(ls -a "$WORK/apps/web")"
  fi
done

# 事前チェックが失敗したときも退避を戻す。workspace 依存のバックアップはまだ作られて
# いないので、呼び出し元のシェルにある同名の変数（BACKUP_DIR）を消してはいけない
cat >"$WORK/bin/yarn" <<'STUB'
#!/bin/sh
case "$1" in
  build) exit 1 ;;
esac
exit 0
STUB
chmod +x "$WORK/bin/yarn"

UNRELATED_DIR="$WORK/unrelated-dir"
mkdir -p "$UNRELATED_DIR"
cp "$WORK/apps/web/package.json" "$WORK/web-package-before.json"

if (cd "$WORK" && PATH="$WORK/bin:$PATH" BACKUP_DIR="$UNRELATED_DIR" \
  bash scripts/deploy.sh staging --only hosting >"$WORK/deploy-fail.log" 2>&1); then
  fail "事前チェックの build が失敗しても deploy.sh が成功扱いになった" "$(tail -20 "$WORK/deploy-fail.log")"
else
  pass "事前チェックの build が失敗すると deploy.sh も失敗する"
fi

if [ -f "$WORK/apps/web/.env.production.local" ] && [ ! -d "$WORK/.deploy-env-stash" ]; then
  pass "事前チェックが失敗しても apps/web/.env.* を戻し、退避ディレクトリを残さない"
else
  fail "事前チェックの失敗後に退避が戻っていない" "$(ls -a "$WORK/apps/web" "$WORK/.deploy-env-stash" 2>&1)"
fi

if [ -d "$UNRELATED_DIR" ]; then
  pass "事前チェックの失敗時に、呼び出し元の BACKUP_DIR を消さない"
else
  fail "事前チェックの失敗時に、呼び出し元の BACKUP_DIR が消えた"
fi

if cmp -s "$WORK/apps/web/package.json" "$WORK/web-package-before.json"; then
  pass "事前チェックの失敗時に apps/web/package.json を変えない"
else
  fail "事前チェックの失敗時に apps/web/package.json が変わった" \
    "$(diff "$WORK/web-package-before.json" "$WORK/apps/web/package.json")"
fi

# firebase 層を持たない構成（core）では検査そのものが無い。
# 採用の判定は [2] と同じく use-env.sh の宣言で行う（層マーカーの文字列は書かない）
if grep -q 'EXPECTED_FIRESTORE_DATABASE=' "$REPO/scripts/use-env.sh"; then
  echo ""
  echo "[8] Firestore のデータベース ID（環境ごとの名前付きデータベース）"

  printf 'NEXT_PUBLIC_FIRESTORE_DATABASE_ID=staging\nFIRESTORE_DATABASE_ID=staging\n' >"$WORK/.env.staging"

  if run_use_env staging && ! grep -q 'FIRESTORE_DATABASE_ID' "$WORK/use-env.log"; then
    pass "環境名と同じ ID なら通り、警告しない"
  else
    fail "環境名と同じ ID で止まるか警告した" "$(cat "$WORK/use-env.log")"
  fi

  if [ "$HAS_FUNCTIONS_LAYER" = true ]; then
    if grep -qx 'FIRESTORE_DATABASE_ID=staging' "$WORK/apps/functions/.env" 2>/dev/null; then
      pass "apps/functions/.env に FIRESTORE_DATABASE_ID を配る（staging-api が staging のデータベースを使う）"
    else
      fail "apps/functions/.env に FIRESTORE_DATABASE_ID が無い" "$(cat "$WORK/apps/functions/.env" 2>&1)"
    fi
  fi

  # dotenv は行末コメントを値に含めない。読む側と同じ値で比べないと、正しい設定で止まる
  printf 'NEXT_PUBLIC_FIRESTORE_DATABASE_ID=staging # 環境用\nFIRESTORE_DATABASE_ID="staging" # 環境用\n' >"$WORK/.env.staging"

  if run_use_env staging; then
    pass "行末コメント・引用符付きでも環境名と同じ ID として通す"
  else
    fail "行末コメント付きの正しい ID で止まった" "$(cat "$WORK/use-env.log")"
  fi

  printf 'NEXT_PUBLIC_FIRESTORE_DATABASE_ID=develop\nFIRESTORE_DATABASE_ID=develop\n' >"$WORK/.env.staging"

  if run_use_env staging; then
    fail "別の環境の ID でも通った（staging のアプリが develop のデータを使う）" "$(cat "$WORK/use-env.log")"
  elif grep -q 'FIRESTORE_DATABASE_ID=develop' "$WORK/use-env.log"; then
    pass "別の環境の ID なら止め、食い違ったキーを示す"
  else
    fail "止まったが理由が出ていない" "$(cat "$WORK/use-env.log")"
  fi

  printf 'NEXT_PUBLIC_FIRESTORE_DATABASE_ID=staging\n' >"$WORK/.env.staging"

  if run_use_env staging; then
    fail "片方のキーだけでも通った（staging-api が本番のデータベースを使う）" "$(cat "$WORK/use-env.log")"
  elif grep -q 'FIRESTORE_DATABASE_ID（未設定）' "$WORK/use-env.log"; then
    pass "Web と Functions / Mobile のキーが片方だけなら止める"
  else
    fail "片方だけで止まったが理由が出ていない" "$(cat "$WORK/use-env.log")"
  fi

  printf 'NEXT_PUBLIC_FIRESTORE_DATABASE_ID=staging\nFIRESTORE_DATABASE_ID=staging\n' >"$WORK/.env.production"

  if run_use_env production; then
    fail "production で名前付きデータベースを指しても通った" "$(cat "$WORK/use-env.log")"
  else
    pass "production は (default) 以外を指したら止める"
  fi

  printf 'ALLOWED_ORIGINS=https://staging.example.com\n' >"$WORK/.env.staging"

  if run_use_env staging && grep -q '(default)（本番）のデータを読み書きします' "$WORK/use-env.log"; then
    pass "staging で未設定なら通すが、本番のデータベースを使うことを警告する"
  else
    fail "staging で未設定のときの扱いが違う" "$(cat "$WORK/use-env.log")"
  fi

  printf 'ALLOWED_ORIGINS=https://example.com\n' >"$WORK/.env.production"

  if run_use_env production && ! grep -q 'FIRESTORE_DATABASE_ID' "$WORK/use-env.log"; then
    pass "production で未設定なら (default) として警告しない"
  else
    fail "production で未設定のときに止まるか警告した" "$(cat "$WORK/use-env.log")"
  fi
fi


echo ""
echo "[9] scripts/project-env-keys.sh で派生が足したキー"

# 本体の許可リストを書き換えずに、派生固有のキーを配れること。
# 派生がこのファイルを持っていれば $WORK/scripts に一緒にコピーされているので、退避してから差し替える
PROJECT_KEYS_FILE="$WORK/scripts/project-env-keys.sh"
if [ -f "$PROJECT_KEYS_FILE" ]; then
  mv "$PROJECT_KEYS_FILE" "$WORK/project-env-keys.sh.orig"
fi

cat >"$PROJECT_KEYS_FILE" <<'KEYS'
EXTRA_WEB_SSR_ENV_KEYS=(PROJECT_SSR_KEY)
EXTRA_FUNCTIONS_ENV_KEYS=(PROJECT_FUNCTIONS_KEY)
KEYS

cat >"$WORK/.env.staging" <<ENVFILE
ALLOWED_ORIGINS=https://staging.example.com
PROJECT_SSR_KEY=ssr-value
PROJECT_FUNCTIONS_KEY=functions-value
STRIPE_SECRET_KEY=${SECRET_VALUE}
ENVFILE

if ! run_use_env staging; then
  fail "project-env-keys.sh があると use-env.sh staging が失敗する" "$(cat "$WORK/use-env.log")"
else
  if grep -qx 'PROJECT_SSR_KEY=ssr-value' "$WORK/apps/web/.env"; then
    pass "EXTRA_WEB_SSR_ENV_KEYS のキーが apps/web/.env に載る"
  else
    fail "EXTRA_WEB_SSR_ENV_KEYS のキーが apps/web/.env に無い" "$(cat "$WORK/apps/web/.env")"
  fi

  if [ "$HAS_FUNCTIONS_LAYER" = true ]; then
    if grep -qx 'PROJECT_FUNCTIONS_KEY=functions-value' "$WORK/apps/functions/.env"; then
      pass "EXTRA_FUNCTIONS_ENV_KEYS のキーが apps/functions/.env に載る"
    else
      fail "EXTRA_FUNCTIONS_ENV_KEYS のキーが apps/functions/.env に無い" \
        "$(cat "$WORK/apps/functions/.env")"
    fi

    if grep -q '^PROJECT_SSR_KEY=' "$WORK/apps/functions/.env"; then
      fail "SSR 用に足したキーが apps/functions/.env にも載っている" "$(cat "$WORK/apps/functions/.env")"
    else
      pass "SSR 用に足したキーは apps/functions/.env に載らない"
    fi
  fi

  if grep -q "$SECRET_VALUE" "$WORK/apps/web/.env" "$WORK/apps/functions/.env" 2>/dev/null; then
    fail "足したキー以外の秘密まで載っている" "$(grep -n "$SECRET_VALUE" "$WORK/apps/web/.env" "$WORK/apps/functions/.env")"
  else
    pass "足したキー以外は従来どおり載らない"
  fi
fi

rm -f "$PROJECT_KEYS_FILE"
if [ -f "$WORK/project-env-keys.sh.orig" ]; then
  mv "$WORK/project-env-keys.sh.orig" "$PROJECT_KEYS_FILE"
fi

# 課金のガードは billing 層を外した構成には無い。use-env.sh が値を読んでいるかで判定する
# （層マーカーの文字列はここに書かない。[1] の上の注意を参照）
if grep -q 'read_env_value SYNC_SUBSCRIPTION_CLAIMS' "$REPO/scripts/use-env.sh"; then
  echo ""
  echo "[10] カスタムクレームの同期は production 以外で止める（billing 層のみ）"

  for env_name in staging develop; do
    printf 'SYNC_SUBSCRIPTION_CLAIMS=true\n' >"$WORK/.env.${env_name}"

    # 止まったこと自体ではなく、このガードで止まったことを見る（別の理由で落ちても緑にしない）
    if run_use_env "$env_name"; then
      fail "${env_name} で SYNC_SUBSCRIPTION_CLAIMS=true が通った（Auth が共通なので本番の権利になる）" \
        "$(cat "$WORK/use-env.log")"
    elif grep -q "SYNC_SUBSCRIPTION_CLAIMS=true になっています" "$WORK/use-env.log"; then
      pass "${env_name} で SYNC_SUBSCRIPTION_CLAIMS=true なら止める"
    else
      fail "${env_name} で別の理由で止まった" "$(cat "$WORK/use-env.log")"
    fi
  done

  printf 'SYNC_SUBSCRIPTION_CLAIMS=true\n' >"$WORK/.env.production"

  if run_use_env production; then
    pass "production では SYNC_SUBSCRIPTION_CLAIMS=true を通す"
  else
    fail "production の SYNC_SUBSCRIPTION_CLAIMS=true で止まった" "$(cat "$WORK/use-env.log")"
  fi
fi

summarize
