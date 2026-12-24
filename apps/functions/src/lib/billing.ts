import { createBilling, type Billing } from '@geckou/billing'
import { getAuth } from 'firebase-admin/auth'
import { defineSecret, type SecretParam } from 'firebase-functions/params'

import type { FunctionEnvironment } from './environment'
import {
  onSubscriptionDowngraded,
  onSubscriptionUpgraded,
} from './entitlement-hooks'
import { getDb } from './firestore'

/**
 * @geckou/billing の配線。
 *
 * ロジックはパッケージ側にあり、このファイルは環境変数と
 * firebase-admin のインスタンスを注入するだけ。
 * 権利変化フック（entitlement-hooks.ts）はこのプロジェクトで編集する。
 */

/** シークレットの基本の名前。production はこの名前のまま、他の環境は `_<環境名>` を付ける */
const SECRET_NAMES = [
  'STRIPE_SECRET_KEY',
  'STRIPE_WEBHOOK_SECRET',
  'REVENUECAT_WEBHOOK_AUTH',
] as const

type SecretName = (typeof SECRET_NAMES)[number]

/**
 * 環境ごとのシークレット名。production は `STRIPE_SECRET_KEY`、staging は
 * `STRIPE_SECRET_KEY_STAGING`、develop は `STRIPE_SECRET_KEY_DEVELOP`。
 *
 * 全環境の関数が 1 つの Firebase プロジェクト（1 つの Secret Manager）に同居するため、
 * 名前を分けないと `staging-api` にも本番のキーがマウントされ、staging の QA で
 * 本番の決済が走る（Q-008）。production の名前を変えないのは、既存の本番の
 * シークレットをそのまま使い続けるため
 */
export function billingSecretName(
  name: SecretName,
  env: FunctionEnvironment
): string {
  return env === 'production' ? name : `${name}_${env.toUpperCase()}`
}

/**
 * 秘密は Secret Manager から取る。
 *
 * `.env` に書いた値は関数の環境変数としてデプロイされ、Cloud Console や
 * `gcloud functions describe` から閲覧者ロールでも読める。決済キーと Webhook の
 * 署名シークレットは、それが漏れた時点で任意の課金操作と偽イベントの注入を許す。
 *
 * 値は `firebase functions:secrets:set <名前>` で登録し、billingSecrets(env) を
 * api.ts の `onRequest({ secrets })` に渡すことで、その関数だけにマウントされる
 * （→ `.claude/docs/billing.md`）。エミュレーターでは `apps/functions/.secret.local`
 * を読む。
 *
 * 環境ごとに 1 回だけ宣言する（defineSecret は同じ名前を二度宣言しない前提で持つ）
 */
const declaredSecrets = new Map<
  FunctionEnvironment,
  Record<SecretName, SecretParam>
>()

function secretsFor(env: FunctionEnvironment): Record<SecretName, SecretParam> {
  let secrets = declaredSecrets.get(env)

  if (!secrets) {
    secrets = Object.fromEntries(
      SECRET_NAMES.map((name) => [
        name,
        defineSecret(billingSecretName(name, env)),
      ])
    ) as Record<SecretName, SecretParam>
    declaredSecrets.set(env, secrets)
  }

  return secrets
}

/**
 * この環境の配線が使うシークレット一式。
 * `onRequest({ secrets: billingSecrets(env) })` に渡した関数だけが値を読める。
 *
 * ⚠️ 宣言した秘密はデプロイ時に Secret Manager 側で解決される。index.ts が全環境の api を
 * 作るため、`--only` で配る関数を絞っても**全環境の 9 つが存在していないと非対話デプロイ（CI）が落ちる。**
 * Stripe だけ / IAP だけの構成や、課金を試さない環境でも、使わない分はダミー値で作っておく
 * （値が空文字なら下の配線は無効のまま動く。→ `.claude/docs/billing.md`）
 */
export function billingSecrets(env: FunctionEnvironment): SecretParam[] {
  const secrets = secretsFor(env)

  return SECRET_NAMES.map((name) => secrets[name])
}

/** production の api が使うシークレット（billingSecrets('production') と同じ） */
export const BILLING_SECRETS = billingSecrets('production')

/**
 * 購入を許可する price ID の一覧。
 * クライアントから任意の price を渡されないよう、サーバー側で許可リストを持つ
 */
function getAllowedPriceIds(): string[] {
  return (process.env.STRIPE_PRICE_IDS ?? '')
    .split(',')
    .map((priceId) => priceId.trim())
    .filter((priceId) => priceId !== '')
}

/**
 * 権利状態をカスタムクレームへ同期するか。**production でだけ同期する。**
 *
 * Firebase Auth は全環境で 1 つ（相乗り構成）なので、カスタムクレームも全環境で共有される。
 * develop / staging はテストモード / Sandbox の購入を適用する（STRIPE_ALLOW_TEST_MODE /
 * REVENUECAT_ALLOW_SANDBOX）ため、そこでクレームを書くと、テストカードの購入で
 * 本番のルールが通るようになる（逆に staging での解約が本番の有料会員のクレームを消す）。
 * production 以外で SYNC_SUBSCRIPTION_CLAIMS=true が来ても同期せず、警告だけ出す
 */
export function shouldSyncClaims(
  env: FunctionEnvironment,
  value: string | undefined
): boolean {
  if (value !== 'true') return false
  if (env === 'production') return true

  console.warn(
    `[billing] ${env} では SYNC_SUBSCRIPTION_CLAIMS を無視します（Auth が全環境で共通のため、本番の権利になる）`
  )

  return false
}

/** getBilling が参照する env 一式。テストでの差し替えをキャッシュ無効化で拾う */
const BILLING_ENV_KEYS = [
  'STRIPE_SECRET_KEY',
  'STRIPE_WEBHOOK_SECRET',
  'STRIPE_PRICE_IDS',
  'STRIPE_ALLOW_TEST_MODE',
  'STRIPE_SUCCESS_URL',
  'STRIPE_CANCEL_URL',
  'STRIPE_PORTAL_RETURN_URL',
  'REVENUECAT_WEBHOOK_AUTH',
  'REVENUECAT_ALLOW_SANDBOX',
  'SYNC_SUBSCRIPTION_CLAIMS',
  'FIRESTORE_DATABASE_ID',
] as const

/** キャッシュキーの区切り。値に現れない文字を使う（NUL） */
const ENV_KEY_SEPARATOR = String.fromCharCode(0)

function currentEnvKey(env: FunctionEnvironment): string {
  const keys = [
    ...BILLING_ENV_KEYS,
    ...SECRET_NAMES.map((name) => billingSecretName(name, env)),
  ]

  return keys.map((key) => process.env[key] ?? '').join(ENV_KEY_SEPARATOR)
}

const cached = new Map<
  FunctionEnvironment,
  { billing: Billing; envKey: string }
>()

/**
 * 課金の配線を返す。リクエスト時に呼ぶこと。
 *
 * async なのは `stripe` SDK を動的 import するため。モジュールの先頭で import すると
 * index.ts → api.ts の連鎖でスケジュール関数・トリガーまで含む全関数の
 * コールドスタートに乗る（esbuild の `--external:stripe` により実ロードされる）。
 * Stripe を使わない構成では一度も使われないコストになる。
 */
/**
 * 秘密の値。前後の空白を落とす。
 *
 * Secret Manager は空のペイロードを受け付けない（400 Secret Payload cannot be empty）。
 * 使わない環境の秘密は空白 1 文字のダミーで作り、ここで空文字として扱う（配線は無効のまま）
 */
function secretValue(secret: { value(): string }): string {
  return secret.value().trim()
}

export async function getBilling(
  env: FunctionEnvironment = 'production'
): Promise<Billing> {
  const envKey = currentEnvKey(env)
  const hit = cached.get(env)

  // 環境変数が差し替わった場合（主にテスト）に備えて変化を見る
  if (hit && hit.envKey === envKey) return hit.billing

  const { STRIPE_SECRET_KEY, STRIPE_WEBHOOK_SECRET, REVENUECAT_WEBHOOK_AUTH } =
    secretsFor(env)

  // .value() は未設定のとき警告を出す。キャッシュ判定より前に読むと、
  // このキーだけ警告の回数が他の 2 つと揃わない
  const secretKey = secretValue(STRIPE_SECRET_KEY)

  // Web 決済（Stripe）を使わないプロジェクトでは STRIPE_SECRET_KEY 未設定のまま
  // でよい（/billing/* は 503、Stripe Webhook は 500 を返す）
  const stripe = secretKey
    ? {
        client: new (await import('stripe')).default(secretKey),
        webhookSecret: secretValue(STRIPE_WEBHOOK_SECRET),
        allowedPriceIds: getAllowedPriceIds(),
        // テストモード（event.livemode === false）の Webhook は既定で無視される。
        // テスト用の Webhook シークレットを本番の Functions に配線したときに、
        // テストモードの購入で本番の権利が付くのを防ぐため（RevenueCat の
        // allowSandbox と同じ扱い）。テストキーで動かす環境では true にしないと
        // Webhook が「反映されない」で止まる
        allowTestMode: process.env.STRIPE_ALLOW_TEST_MODE === 'true',
        successUrl: process.env.STRIPE_SUCCESS_URL,
        cancelUrl: process.env.STRIPE_CANCEL_URL,
        portalReturnUrl: process.env.STRIPE_PORTAL_RETURN_URL,
      }
    : undefined

  const revenuecatAuth = secretValue(REVENUECAT_WEBHOOK_AUTH)

  const billing = createBilling({
    firestore: getDb(),
    auth: getAuth(),
    stripe,
    revenuecat: revenuecatAuth
      ? {
          webhookAuth: revenuecatAuth,
          // Sandbox（TestFlight / 内部テストトラック）の購入は既定で無視される。
          // develop 環境だけ true にしないと、IAP の検証手順が「反映されない」で止まる
          allowSandbox: process.env.REVENUECAT_ALLOW_SANDBOX === 'true',
        }
      : undefined,
    syncClaims: shouldSyncClaims(env, process.env.SYNC_SUBSCRIPTION_CLAIMS),
    onSubscriptionUpgraded,
    onSubscriptionDowngraded,
  })
  cached.set(env, { billing, envKey })

  return billing
}
