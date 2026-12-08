import { initFirebase } from '@geckou/shared/firebase'
// getReactNativePersistence は react-native ビルドにのみ存在し、
// firebase/auth の公開型定義には含まれない（firebase-js-sdk の既知問題）。
// 実体は Metro が exports の react-native 条件で解決する
// @ts-ignore: react-native ビルド専用 API のため公開型定義に存在しない
import { initializeAuth, getReactNativePersistence } from 'firebase/auth'
import AsyncStorage from '@react-native-async-storage/async-storage'
import Constants from 'expo-constants'
import { getFirestore } from 'firebase/firestore'

const extra = Constants.expoConfig?.extra ?? {}

const firebaseConfig = {
  apiKey: extra.firebaseApiKey ?? '',
  authDomain: extra.firebaseAuthDomain ?? '',
  projectId: extra.firebaseProjectId ?? '',
  storageBucket: extra.firebaseStorageBucket ?? '',
  messagingSenderId: extra.firebaseMessagingSenderId ?? '',
  appId: extra.firebaseAppId ?? '',
}

// 環境変数が未設定の場合（テンプレート初期状態）は初期化をスキップ。
// 一部だけ設定された不完全な状態でも初期化しないよう、必須項目が全て揃っているかで判定する
const isConfigured = Object.values(firebaseConfig).every(
  (value) => value !== ''
)

// React Native では getAuth() だと永続化されず、アプリ再起動でログイン状態が消える。
// AsyncStorage を使った永続化付きで Auth を初期化する
const { app, auth } = isConfigured
  ? initFirebase(firebaseConfig, (firebaseApp) =>
      initializeAuth(firebaseApp, {
        persistence: getReactNativePersistence(AsyncStorage),
      })
    )
  : { app: null, auth: null }

// この環境のデータを置く Firestore データベース。production は (default)、develop / staging は
// 環境名と同じ ID の名前付きデータベース（→ .claude/docs/git-workflow.md「Firestore は環境ごとに
// データベースを分ける」）。initFirebase が返す db は常に (default) を向くので使わない
const db = app
  ? getFirestore(app, extra.firestoreDatabaseId || '(default)')
  : null

export { app, auth, db }
