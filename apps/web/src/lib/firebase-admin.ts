import 'server-only'

import {
  cert,
  getApps,
  initializeApp,
  type ServiceAccount,
} from 'firebase-admin/app'
import { getAuth } from 'firebase-admin/auth'
import { getFirestore } from 'firebase-admin/firestore'

function getAdminApp() {
  if (getApps().length > 0) {
    return getApps()[0]
  }

  // JSON string of service account key (Vercel 等の環境変数ベースのデプロイ向け)
  const serviceAccountJson = process.env.FIREBASE_SERVICE_ACCOUNT_KEY
  if (serviceAccountJson) {
    const serviceAccount: ServiceAccount = JSON.parse(serviceAccountJson)
    return initializeApp({ credential: cert(serviceAccount) })
  }

  // Application Default Credentials (Cloud Run, Cloud Functions, ローカルの gcloud auth)
  return initializeApp()
}

// 初期化を試み、失敗したときだけ「未設定」として扱う。
//
// 環境変数の有無で判定してはいけない。Cloud Functions / Cloud Run の ADC は
// メタデータサーバー経由で認証するため GOOGLE_APPLICATION_CREDENTIALS が付かず、
// 「本番は ADC を使う」という .env.example どおりの設定で保護ページが 500 になる。
// テンプレート初期状態（認証情報がまったく無い）でもビルドは通す必要があるため、
// throw は握って Proxy へフォールバックする。
//
// ここで捕まるのは FIREBASE_SERVICE_ACCOUNT_KEY の内容が不正な場合だけ。
// 認証情報やプロジェクト ID が**無い**だけでは initializeApp() は throw せず、
// verifySessionCookie 等の呼び出し時に reject する。そちらは呼び出し側が
// isInvalidSessionError（session-cookie.ts）で「無効なセッション」と区別する（#302）
function initAdminApp() {
  try {
    return getAdminApp()
  } catch (error) {
    console.warn('firebase-admin の初期化に失敗しました', error)
    return null
  }
}

const adminApp = initAdminApp()

// 未設定のままアクセスした場合に原因が分かるエラーを投げる
// （null のままだと「Cannot read properties of null」になり原因が追えない）
function createNotConfiguredProxy<T extends object>(): T {
  return new Proxy({} as T, {
    get() {
      throw new Error(
        'firebase-admin を初期化できませんでした。Cloud Run / Cloud Functions では ADC が自動で使われます。それ以外の環境では FIREBASE_SERVICE_ACCOUNT_KEY または GOOGLE_APPLICATION_CREDENTIALS を設定してください'
      )
    },
  })
}

export const adminAuth = adminApp
  ? getAuth(adminApp)
  : createNotConfiguredProxy<ReturnType<typeof getAuth>>()
// この環境のデータを置くデータベース（クライアントの firebase-firestore.ts と同じ値を読む）。
// エミュレーターでは (default) を使う。ルールが (default) に対してしか読み込まれないため
// （→ firebase-firestore.ts）。
//
// エミュレーターかどうかは FIRESTORE_EMULATOR_HOST だけで決める。Admin SDK の接続先を
// 変えるのはこの変数で、クライアントのフラグ（NEXT_PUBLIC_USE_FIREBASE_EMULATOR）だけが
// true のときは実環境に繋がる。そこで (default) を選ぶと、develop / staging の SSR が
// 本番のデータを読み書きする
const firestoreDatabaseId = process.env.FIRESTORE_EMULATOR_HOST
  ? '(default)'
  : process.env.NEXT_PUBLIC_FIRESTORE_DATABASE_ID || '(default)'

if (
  process.env.NEXT_PUBLIC_USE_FIREBASE_EMULATOR === 'true' &&
  !process.env.FIRESTORE_EMULATOR_HOST
) {
  console.warn(
    'NEXT_PUBLIC_USE_FIREBASE_EMULATOR=true ですが FIRESTORE_EMULATOR_HOST が未設定のため、サーバー側（firebase-admin）は実環境の Firestore に接続します'
  )
}

export const adminDb = adminApp
  ? getFirestore(adminApp, firestoreDatabaseId)
  : createNotConfiguredProxy<ReturnType<typeof getFirestore>>()
