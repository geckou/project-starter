import { initializeApp } from 'firebase-admin/app'

import { api, createApi } from './api'

initializeApp()

// 関数は「環境別」か「全環境共通」のどちらかに必ず分類する（#408）。
// 分類は ../function-environments.json にも書く — deploy.sh / deploy.yml はそれを読んで
// `firebase deploy --only functions:<名前>` の対象を決める。ここと一致していることは
// tests/function-environments.test.ts が検査する（宣言漏れの関数が配られない事故を防ぐ）。
// → .claude/docs/git-workflow.md「Functions は環境別と全環境共通に分けて配る」

// --- 環境別 ---
// 環境ごとに 1 つずつ配る（HTTP API のように、クライアントが環境ごとの URL を選ぶもの）。
// Firestore / Storage / Auth のトリガーはここに入れない — Storage と Auth は全環境で 1 つなので、
// 3 環境ぶんが同じ書き込みで全部発火する（→ 全環境共通に置く）。Firestore のトリガーは
// database を指定しなければ (default)（本番）だけを見るので、全環境共通に置けば本番でだけ動く。
// develop / staging は `<環境名>-<名前>`、production は `<名前>` のままで配る。
// production の名前を変えないのは、配信済みのクライアントが持つ URL を壊さないため。
// 環境ごとに別のインスタンスを作り、それぞれが自分の環境のシークレットを読む
// （staging-api が STRIPE_SECRET_KEY_STAGING を読む。→ lib/billing.ts の billingSecretName）

// --- 全環境共通 ---
// production のデプロイでだけ配る（Firestore / Storage / Auth のトリガー、スケジュール実行など）
// export { dailyCleanup } from './scheduled'
// export { onUserCreate } from './triggers'

// production
export { api }

// develop / staging（グループ。デプロイ後の名前は develop-api / staging-api）
export const develop = {
  api: createApi('develop'),
}
export const staging = {
  api: createApi('staging'),
}
