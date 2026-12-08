'use client'

import {
  connectFirestoreEmulator,
  getFirestore,
  type Firestore,
} from 'firebase/firestore'

import { app, connectEmulatorOnce } from '@/lib/firebase-app'

/**
 * この環境のデータを置く Firestore データベースの ID。
 *
 * 環境ごとに名前付きデータベースを持つ（production は (default)、develop / staging は
 * 環境名と同じ ID）。値は `.env.<環境名>` の NEXT_PUBLIC_FIRESTORE_DATABASE_ID で、
 * 未設定なら (default) を使う（→ .claude/docs/git-workflow.md「Firestore は環境ごとに
 * データベースを分ける」）。
 *
 * エミュレーターでは使わない。firebase.json の firestore は (default) を指す 1 つで、
 * エミュレーターのルールはそれに対して読み込まれるため、名前付きデータベースを向けると
 * ルールが手元で効いていることを確かめられない
 */
export const firestoreDatabaseId =
  process.env.NEXT_PUBLIC_USE_FIREBASE_EMULATOR === 'true'
    ? '(default)'
    : process.env.NEXT_PUBLIC_FIRESTORE_DATABASE_ID || '(default)'

// クライアントから Firestore を読む（リアルタイム購読等）ページだけが import する。
// ポートは firebase.json の emulators.firestore と揃える
export const db: Firestore | null = app
  ? getFirestore(app, firestoreDatabaseId)
  : null

if (db) {
  connectEmulatorOnce('firestore', () =>
    connectFirestoreEmulator(db, 'localhost', 8080)
  )
}
