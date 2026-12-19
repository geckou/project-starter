#!/bin/bash
set -e

# 使い方: bash scripts/use-env.sh [develop|staging|production]

ENV=${1:-develop}

# firebase use はルート package.json に固定した firebase-tools（node_modules/.bin）で
# 実行する。yarn env:* 経由なら yarn が PATH に入れるが、直接呼ぶ経路では入らない（#381）。
# 固定していない派生では node_modules/.bin/firebase が無く、従来どおり PATH 上の CLI に落ちる
export PATH="$PWD/node_modules/.bin:$PATH"

if [ ! -f ".env.${ENV}" ]; then
  echo "[error] .env.${ENV} が見つかりません"
  echo "  作成: cp .env.example .env.${ENV} で作成し、値を入力してください"
  echo "  使い方: bash scripts/use-env.sh [develop|staging|production]"
  exit 1
fi

# apps/web/.env に配布するサーバー専用の変数（SSR 実行時に読まれる値）。
#
# framework-backed hosting（firebase.json の frameworksBackend）では、SSR 用の関数を
# firebase-tools が自動生成する。そのとき **hosting.source の .env** が関数の環境変数に
# なる（firebase-tools 15 の lib/frameworks/index.js）。use-env.sh が
# 全文コピー（apps/web/.env.development.local）を書くだけでは、サーバー専用の変数が SSR 側で undefined になる
# （proxy の Basic 認証が dev/stg で効かない等）。
#
# 秘密はここに入れない。apps/functions/.env と同じ理由で、関数の環境変数は
# 閲覧者ロールでも Cloud Console / gcloud functions describe から読める。
# FIREBASE_SERVICE_ACCOUNT_KEY も入れない（Cloud Functions では ADC が自動で使われる。
# そもそも FIREBASE_ は予約プレフィックスなので、入れると firebase deploy が落ちる）
WEB_SSR_ENV_KEYS=(
  BASIC_AUTH_CREDENTIALS
)

# apps/web/.env には NEXT_PUBLIC_* も入れる。
# deploy.sh はデプロイ中だけ apps/web/.env.* を退避するため（全文コピーが
# 関数へ同梱されると、サーバー秘密まで載る。#329）、そのあいだの
# next build は .env から NEXT_PUBLIC_* を読む。プレフィックスで機械的に拾うので、
# 変数を足しても許可リストの更新は要らない。
# NEXT_PUBLIC_* はブラウザに露出する前提の値なので、関数の環境変数に載っても増える
# リスクは無い
web_public_env_keys() {
  grep -oE '^NEXT_PUBLIC_[A-Z0-9_]+=' ".env.${ENV}" | sed 's/=$//' | sort -u
}

# Cloud Functions の環境変数は ^[A-Z_][A-Z0-9_]*$ しか受け付けない
# （firebase-tools の lib/functions/env.js の validateKey）。
# NEXT_PUBLIC_apiUrl のような混在ケースの名前は firebase deploy が弾くので、
# **黙って落とさずにここで気付かせる**
warn_unsupported_public_keys() {
  local unsupported
  unsupported=$(grep -oE '^NEXT_PUBLIC_[A-Za-z0-9_]+=' ".env.${ENV}" | sed 's/=$//' |
    grep -vE '^NEXT_PUBLIC_[A-Z0-9_]+$' | sort -u || true)

  if [ -n "${unsupported}" ]; then
    echo "[warn] 大文字以外を含む NEXT_PUBLIC_* があります（apps/web/.env に載せません）"
    printf '%s\n' "${unsupported}" | sed 's/^/  - /'
    echo "  Cloud Functions の環境変数は大文字・数字・アンダースコアのみ受け付けます"
    echo "  （firebase deploy が弾きます）。名前を大文字に変えてください。"
  fi
}

# layer:functions:start
# apps/functions/.env に配布する変数。
# Functions の .env はデプロイ時に関数の環境変数として取り込まれるため、
# ルートの .env をまるごとコピーせず、必要なキーだけを許可リストで抽出する
# （FIREBASE_SERVICE_ACCOUNT_KEY 等の不要なサーバー秘密を載せないため）。
# Functions に新しい環境変数を追加したらここにも追記すること
#
# 秘密（決済キー・Webhook の署名シークレット）はここに入れない。
# .env の値は関数の環境変数としてデプロイされ、閲覧者ロールでも
# Cloud Console / gcloud functions describe から読める。
# 秘密は Secret Manager へ（firebase functions:secrets:set。
# → apps/functions/src/lib/billing.ts と .claude/docs/billing.md）
FUNCTIONS_ENV_KEYS=(
  ALLOWED_ORIGINS
  # layer:billing:start
  REVENUECAT_ALLOW_SANDBOX
  STRIPE_ALLOW_TEST_MODE
  STRIPE_PRICE_IDS
  STRIPE_SUCCESS_URL
  STRIPE_CANCEL_URL
  STRIPE_PORTAL_RETURN_URL
  SYNC_SUBSCRIPTION_CLAIMS
  # layer:billing:end
  # layer:firebase:start
  FIRESTORE_DATABASE_ID
  # layer:firebase:end
  SENTRY_DSN
)
# layer:functions:end

# 派生プロジェクト固有のキー（scripts/project-env-keys.sh。テンプレートには無いので同期で上書きされない）。
#
# このファイルは Template Sync の対象なので、上の許可リストを派生が書き換えると
# 次の同期で戻る。かといってこのファイルごと .templatesyncignore に入れると、
# テンプレート側の修正（秘密の混入防止・データベース ID の検査など）が届かなくなる。
# 派生が足すキーは scripts/project-env-keys.sh に次の形で書く（無ければ何も足さない）:
#
#   EXTRA_WEB_SSR_ENV_KEYS=(MY_SSR_KEY)
#   EXTRA_FUNCTIONS_ENV_KEYS=(LLM_PROVIDER OPENAI_MODEL)
#
# 秘密を足してはいけない理由は上の 2 つの許可リストと同じ（関数の環境変数は閲覧者ロールから読める）。
# scripts/test-env-distribution.sh の [5] がこのファイルのキーも予約語と照合する
PROJECT_ENV_KEYS_FILE=scripts/project-env-keys.sh
EXTRA_WEB_SSR_ENV_KEYS=()
EXTRA_FUNCTIONS_ENV_KEYS=()

if [ -f "${PROJECT_ENV_KEYS_FILE}" ]; then
  # shellcheck source=/dev/null
  . "${PROJECT_ENV_KEYS_FILE}"
fi

WEB_SSR_ENV_KEYS+=(${EXTRA_WEB_SSR_ENV_KEYS[@]+"${EXTRA_WEB_SSR_ENV_KEYS[@]}"})
# layer:functions:start
FUNCTIONS_ENV_KEYS+=(${EXTRA_FUNCTIONS_ENV_KEYS[@]+"${EXTRA_FUNCTIONS_ENV_KEYS[@]}"})
# layer:functions:end

# .env.<環境名> から指定キーの値を取り出す（前後のクォートは除去する）
read_env_value() {
  local key=$1
  local line
  line=$(grep -E "^${key}=" ".env.${ENV}" | tail -n 1 || true)
  if [ -z "${line}" ]; then
    return 0
  fi

  # dotenv（Next.js / Functions が読む側）と同じ値にする。引用符で囲んだ値は閉じ引用符まで、
  # 囲まない値は行末コメント（空白 + #）を落とす。比べる値がずれると、正しい設定でも
  # 環境の食い違いとして止まる
  local value=${line#*=}
  case $value in
    (\"*)
      value=${value#\"}
      value=${value%%\"*}
      ;;
    (\'*)
      value=${value#\'}
      value=${value%%\'*}
      ;;
    (*)
      value=$(printf '%s' "${value}" | sed -E 's/[[:space:]]+#.*$//; s/[[:space:]]+$//')
      ;;
  esac
  printf '%s' "${value}"
}

# 許可リストのキーだけを抜き出して env ファイルを生成する。
#   write_env_file <出力先> <用途の説明> <キー…>
# 毎回作り直すのは、残ったまま環境を切り替えると前の環境の値が配られるため
write_env_file() {
  local destination=$1
  local description=$2
  shift 2

  {
    echo "# このファイルは scripts/use-env.sh が .env.${ENV} から生成しています。"
    echo "# 直接編集しても yarn env:<環境名> の実行で上書きされます。"
    echo "# 値を変更する場合は .env.${ENV} を編集してください。"
    echo "#"
    echo "# ${description}"
    echo ""

    local key line
    for key in "$@"; do
      line=$(grep -E "^${key}=" ".env.${ENV}" | tail -n 1 || true)
      if [ -n "${line}" ]; then
        echo "${line}"
      fi
    done
  } >"${destination}"
}

# layer:billing:start
# 本番キーの誤用ガード。
# development 環境に本番キーが入っていると、開発中の操作が実際の決済として
# 処理され、実在するカードに課金される。取り返しがつかないのでここで止める。
# STRIPE_SECRET_KEY は Secret Manager 管理になったので通常は空だが、
# 移行前の .env や手元の作業ファイルに残っている場合に備えて検査は残す
STRIPE_KEY=$(read_env_value STRIPE_SECRET_KEY)

if [ "${ENV}" != "production" ]; then
  case "${STRIPE_KEY}" in
    sk_live_* | rk_live_*)
      echo "[error] .env.${ENV} に本番の Stripe キーが設定されています"
      echo "  検出したキー: ${STRIPE_KEY:0:11}..."
      echo "  production 以外ではテストキー（sk_test_ / rk_test_）を使ってください。"
      echo "  本番キーのままだと開発中の操作が実際のカードに課金されます。"
      exit 1
      ;;
  esac
fi

# カスタムクレームは Firebase Auth に書かれ、Auth は全環境で 1 つ。production 以外で
# 同期すると、テストモードの購入で本番のルールが通る。Functions 側も production 以外では
# 同期しない（apps/functions/src/lib/billing.ts の shouldSyncClaims）が、設定の誤りとして
# ここで止める
if [ "${ENV}" != "production" ] && [ "$(read_env_value SYNC_SUBSCRIPTION_CLAIMS)" = "true" ]; then
  echo "[error] .env.${ENV} で SYNC_SUBSCRIPTION_CLAIMS=true になっています"
  echo "  カスタムクレームは全環境で共通の Auth に書かれ、テストの購入で本番の権利が付きます。"
  echo "  production 以外では空にしてください。"
  exit 1
fi

if [ "${ENV}" = "production" ]; then
  case "${STRIPE_KEY}" in
    sk_test_* | rk_test_*)
      echo "[warn] .env.production に Stripe のテストキーが設定されています"
      echo "  本番で決済を受け付ける場合は本番キー（sk_live_）に差し替えてください。"
      ;;
  esac
fi

# テストモード許可のまま本番へ行くのを止める。
# .env.develop を複製して .env.production を作る運用だとフラグが残りやすく、
# 残ると「本番でテストモードの購入を適用しない」というガード自体が無力になる
if [ "${ENV}" = "production" ]; then
  if [ "$(read_env_value STRIPE_ALLOW_TEST_MODE)" = "true" ]; then
    echo "[error] .env.production で STRIPE_ALLOW_TEST_MODE=true になっています"
    echo "  テストモードの購入で本番の権利が付きます。空にしてください。"
    exit 1
  fi

  if [ "$(read_env_value REVENUECAT_ALLOW_SANDBOX)" = "true" ]; then
    echo "[error] .env.production で REVENUECAT_ALLOW_SANDBOX=true になっています"
    echo "  Sandbox の購入で本番の権利が付きます。空にしてください。"
    exit 1
  fi
fi
# layer:billing:end

# layer:firebase:start
# Firestore のデータベースの取り違えを止める。
#
# 環境ごとに名前付きデータベースを持ち、ID は環境名と決めている（production は (default)）。
# ルールとインデックスは deploy.sh がその ID のデータベースへ配る（scripts/lib/deploy-targets.mjs の
# firestoreDatabaseFor）。アプリが読む値がこれと食い違うと、staging のアプリが本番のデータを
# 読み書きするか、ルールの配られていないデータベースを使う
# （→ .claude/docs/git-workflow.md「Firestore は環境ごとにデータベースを分ける」）
case "${ENV}" in
  production) EXPECTED_FIRESTORE_DATABASE="(default)" ;;
  develop | staging) EXPECTED_FIRESTORE_DATABASE="${ENV}" ;;
  *) EXPECTED_FIRESTORE_DATABASE="" ;;
esac

if [ -n "${EXPECTED_FIRESTORE_DATABASE}" ]; then
  # Web（NEXT_PUBLIC_）と Functions / Mobile は別のキーを読む。片方だけ設定されていると、
  # staging の Web は staging のデータベース、staging-api は (default)（本番）を使う。
  # 片方だけ・値が違うは止める。両方とも未設定は、この仕組みを取り込む前の派生のために警告に留める
  WEB_FIRESTORE_DATABASE=$(read_env_value NEXT_PUBLIC_FIRESTORE_DATABASE_ID)
  SERVER_FIRESTORE_DATABASE=$(read_env_value FIRESTORE_DATABASE_ID)

  if [ "${WEB_FIRESTORE_DATABASE}" != "${SERVER_FIRESTORE_DATABASE}" ]; then
    echo "[error] .env.${ENV} の NEXT_PUBLIC_FIRESTORE_DATABASE_ID（${WEB_FIRESTORE_DATABASE:-未設定}）と FIRESTORE_DATABASE_ID（${SERVER_FIRESTORE_DATABASE:-未設定}）が違います"
    echo "  Web と Functions / Mobile が別のデータベースを使います。両方に同じ値（${EXPECTED_FIRESTORE_DATABASE}）を設定してください"
    exit 1
  fi

  if [ -z "${WEB_FIRESTORE_DATABASE}" ] && [ "${ENV}" != "production" ]; then
    echo "[warn] .env.${ENV} に Firestore のデータベース ID がありません。(default)（本番）のデータを読み書きします"
    echo "  環境ごとにデータを分けるなら NEXT_PUBLIC_FIRESTORE_DATABASE_ID / FIRESTORE_DATABASE_ID に ${EXPECTED_FIRESTORE_DATABASE} を設定してください"
  fi

  for firestore_key in NEXT_PUBLIC_FIRESTORE_DATABASE_ID FIRESTORE_DATABASE_ID; do
    firestore_value=$(read_env_value "${firestore_key}")

    if [ -n "${firestore_value}" ] && [ "${firestore_value}" != "${EXPECTED_FIRESTORE_DATABASE}" ]; then
      echo "[error] .env.${ENV} の ${firestore_key}=${firestore_value} が ${ENV} のデータベース（${EXPECTED_FIRESTORE_DATABASE}）と違います"
      echo "  ルールとインデックスは ${EXPECTED_FIRESTORE_DATABASE} に配られます。値を揃えてください"
      exit 1
    fi
  done
fi
# layer:firebase:end

# 全文コピー（ルートの .env.local と apps/web/.env.development.local）。
#
# apps/web 側を .env.local ではなく .env.development.local にするのは、Firebase の
# エミュレーターのため（#415）。framework-backed hosting は apps/web/.env.* を SSR 関数の
# ソースへ丸ごとコピーし、Functions エミュレーターはそのうち .env.local を
# 関数の環境変数として読む（firebase-tools 15 の lib/functions/env.js）。全文コピーには
# FIREBASE_ で始まるキー（Mobile 用の設定・FIREBASE_SERVICE_ACCOUNT_KEY）が入っており、
# 予約プレフィックスの検査に当たって SSR 関数の読み込みごと失敗する。
# .env.development.local はエミュレーターが読まない名前で、next dev は .env.local と
# 同じく読むので、ローカル開発の挙動は変わらない。
# 本番モード（next build / next start）でのローカル確認のため .env.production.local にも置く
# （FIREBASE_SERVICE_ACCOUNT_KEY が要る /api/session 等）。これもエミュレーターは読まない。
# どちらもデプロイ中は deploy.sh が apps/web/.env.* ごと退避するので、関数には同梱されない
cp ".env.${ENV}" .env.local
cp ".env.${ENV}" apps/web/.env.development.local
cp ".env.${ENV}" apps/web/.env.production.local

# 以前の use-env.sh が書いた apps/web/.env.local を消す（全文コピーなので、残すと
# エミュレーターがそれを読み、同じ失敗が続く）。以前もこのスクリプトが毎回
# 無条件に上書きしていたファイルなので、消しても失うものは変わらない
if [ -f apps/web/.env.local ]; then
  rm -f apps/web/.env.local
  echo "[done] 以前の apps/web/.env.local を削除しました（apps/web/.env.development.local へ移行）"
fi

echo "[done] .env.${ENV} → .env.local, apps/web/.env.development.local, apps/web/.env.production.local にコピーしました"

# apps/web/.env を許可リストのキーだけで生成する
warn_unsupported_public_keys

# shellcheck disable=SC2046
write_env_file apps/web/.env \
  "framework-backed hosting では、このファイルの内容が SSR 関数の環境変数になります。" \
  "${WEB_SSR_ENV_KEYS[@]}" $(web_public_env_keys)
echo "[done] .env.${ENV} → apps/web/.env を生成しました（SSR で読むキーと NEXT_PUBLIC_*）"

# layer:mobile:start
# Expo (app.config.ts) は apps/mobile/ の .env.local を読む
cp ".env.${ENV}" apps/mobile/.env.local
echo "[done] .env.${ENV} → apps/mobile/.env.local にコピーしました"
# layer:mobile:end

# layer:functions:start
# apps/functions/.env を許可リストのキーだけで生成する。
# ここを配布しないと、環境を切り替えても Functions だけ前の環境のキーが残り、
# 例えば develop に切り替えたつもりで本番の Stripe / RevenueCat を叩いてしまう
write_env_file apps/functions/.env \
  "デプロイ時に、このファイルの内容が関数の環境変数として取り込まれます。" \
  "${FUNCTIONS_ENV_KEYS[@]}"
echo "[done] .env.${ENV} → apps/functions/.env を生成しました（Functions 用のキーのみ）"
# layer:functions:end

# Firebase プロジェクトを切り替え。
# ここで失敗を握りつぶすと、アクティブなプロジェクトが前の環境（例: production）の
# ままになり、次の firebase deploy が意図しない環境へ飛ぶため、必ず失敗させる
if firebase use "${ENV}"; then
  echo "[done] Firebase プロジェクトを ${ENV} に切り替えました"
else
  echo "[error] firebase use ${ENV} に失敗しました"
  echo "  .firebaserc に ${ENV} のエイリアスがあるか、firebase login 済みかを確認してください。"
  echo "  切り替えないまま進めると、次のデプロイが前の環境（本番の可能性あり）へ飛びます。"
  exit 1
fi

echo ""
echo "現在の環境: ${ENV}"
