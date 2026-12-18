import { getFirestore, type Firestore } from 'firebase-admin/firestore'

/**
 * この環境のデータを置く Firestore データベースの ID。
 *
 * 環境ごとに名前付きデータベースを持つ（production は (default)、develop / staging は
 * 環境名と同じ ID）。`staging-api` は `.env.staging` の FIRESTORE_DATABASE_ID で動く
 * （deploy.sh が環境ごとに apps/functions/.env を作り直す）。未設定なら (default)。
 *
 * Firestore エミュレーターにつながっているときは (default) を使う。firebase.json の firestore は
 * (default) を指す 1 つで、エミュレーターのルールはそれに対してしか読み込まれないため
 * （→ .claude/docs/git-workflow.md「Firestore は環境ごとにデータベースを分ける」）。
 *
 * 判定は FUNCTIONS_EMULATOR ではなく FIRESTORE_EMULATOR_HOST で行う。Functions だけを
 * エミュレーターで動かす（`--only functions`）と、Admin SDK は本物のプロジェクトへつながる。
 * そこで (default) を選ぶと、develop の設定のまま本番のデータを読み書きしてしまう
 */
export function firestoreDatabaseId(): string {
  if (process.env.FIRESTORE_EMULATOR_HOST) return '(default)'

  return process.env.FIRESTORE_DATABASE_ID || '(default)'
}

/**
 * この環境の Firestore。関数から Firestore を使うときは getFirestore() ではなくこれを使う
 * （引数なしの getFirestore() は常に (default) = 本番のデータベースを返す）。
 *
 * リクエスト時に呼ぶこと。モジュールの読み込み時に呼ぶと、initializeApp() より前に
 * 走りうる（index.ts の import 順に依存する）
 */
export function getDb(): Firestore {
  return getFirestore(firestoreDatabaseId())
}
