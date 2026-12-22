# アーキテクチャパターン

> このドキュメントは**全部入りの構成**（core + firebase + functions + mobile + billing）を前提に書いている。
> どの層が何を持ち込むかは `.claude/docs/layers.md` と `layers.json` を参照。
> 層を外した構成では、その層に属するセクションは読み飛ばしてよい。

## API 方針

バックエンド API は **Firebase Cloud Functions**（`apps/functions/src/api.ts`）に集約する。
Next.js の API Routes（`app/api/`）は使わない。

理由: Mobile アプリからも同じ API を呼ぶため。
Next.js の API Routes は Web からしかアクセスできないが、
Cloud Functions なら Web・Mobile・外部サービス（Webhook 等）全てから共通で使える。

<!-- layer:firebase:start -->

**例外**: セッション Cookie の発行・破棄を行う `app/api/session/` のみ API Routes を許可する
（`apps/web/src/app/api/session/route.ts`）。Cookie は Web 固有かつ same-origin で
設定する必要があり、`proxy.ts` のルート保護がこの Cookie を前提とするため。

<!-- layer:firebase:end -->

### functions 層を含まない構成

この規約は**全構成で共通**とする。構成によって API の書き方が変わると、
後から Mobile を足すときに API を移植し直すことになり、`/new-function` も使えなくなるため。

`apps/functions` を持たない構成（core / core + firebase）は、**API を持たない**。
API・Firestore / Auth トリガー・スケジュール実行のいずれかが必要になった時点で
functions 層を足す（`/add-functions`）。「API Routes で代用する」という選択肢は取らない。

なお `hosting.frameworksBackend` による SSR 用の関数は、framework アダプタが自動生成して
Cloud Functions (2nd gen) にデプロイするもので、`apps/functions` とは別物。
core の時点で存在し、Blaze プランもこの時点で必須になる。

<!-- layer:firebase:start -->

## Firebase の使い分け

| 場面                             | ファイル                             | SDK              | 説明                                                             |
| -------------------------------- | ------------------------------------ | ---------------- | ---------------------------------------------------------------- |
| クライアント（ログイン UI 等）   | `apps/web/src/lib/firebase.ts`       | `firebase`       | `'use client'` 必須                                              |
| サーバー（SSR / Server Actions） | `apps/web/src/lib/firebase-admin.ts` | `firebase-admin` | `server-only` で保護。クライアントから import するとビルドエラー |
| Functions                        | `apps/functions/src/`                | `firebase-admin` | `initializeApp()` は `index.ts` で1回のみ                        |

### `packages/shared` は ESM と CJS の両方を出す

`packages/shared` は **`dist`（CJS）と `dist/esm`（ESM）の二本立て**で、`package.json` の
`exports` が `import` 条件で後者を指す（`tsconfig.esm.json` + `scripts/emit-esm-package-json.sh`）。
web / mobile は `import` で解決し、`require` で解決する利用側（`apps/mobile/tailwind.config.js` の
`require('@geckou/shared/theme')` 等）は `default` 経由で CJS を読む。**どちらか一方だけでは
必ず片方が壊れる。**（`apps/functions` はどちらも読まない — `esbuild --bundle` が
`apps/functions/tsconfig.json` の `paths` で `packages/shared/src` を直接束ねるため、
`exports` の解決を通らない。）

CJS だけを出していたときは、shared 内の `require('firebase/…')` と、アプリが直接書いた
`import … from 'firebase/…'` が **firebase SDK の別実装**を掴んでいた（firebase は
`exports` の `require` / `import` で実装を出し分ける）。firebase は `db` / `auth` を
instanceof で検査するので、`initFirebase` が返した `db` を `doc()` に渡すと
`Expected first argument to collection() to be a CollectionReference…` で弾かれ、
**Firestore への通信が一切できなくなる**（#377）。

この出力はバンドラ（Next.js / Metro）専用で、素の Node の ESM からは読めない
（相対 import が拡張子なしで出る）。Node から直接読む経路を作るときは
`tsconfig.esm.json` のコメントを参照。

そのため次の 2 つを守る。**どちらも型チェックにもテストにも引っかからない。**

- **`exports` にサブパスを足すときは `types` / `import` / `default` の 3 条件を揃える。**
  1 つでも `import` 条件を落とすと、そのサブパスだけ上の状態に戻る。これは
  `scripts/check-module-formats.mjs` が CI で機械的に検査する（→ `.claude/docs/hooks.md`）
- **shared から使う npm パッケージは `import` 条件（ESM ビルド）を持つものを選ぶ。**
  依存側が CJS だけだと、shared を ESM にしても連鎖の先で CJS に落ちる。
  **こちらは機械的に検査していない**（チェッカーは `packages/*` の `exports` しか見ない）
  ので、パッケージを足すときに人が `exports` を見る。`@geckou/firebase-client` は
  0.3.0 から持つ。`@geckou/billing` は今も CJS だけだが、`@geckou/billing/entitlement`
  が出すのは SDK のインスタンスを持たない純関数なので実害が無い
  （インスタンスの同一性を要求する依存を足すときだけ問題になる）

**既に scaffold 済みの派生プロジェクトは手で当てる。** `packages/` は Template Sync の
対象外（`.templatesyncignore`）なので、同期では届かない。当てるのは 6 点。

1. `packages/shared/tsconfig.esm.json` をテンプレートから**そのままコピーする**
   （`declaration` / `composite` を切る指定まで含めて必要。`module` と `outDir` だけ
   足した版では `composite: true` を継承して別物になる）
2. `packages/shared/tsconfig.json` に `"tsBuildInfoFile": "./dist/tsconfig.tsbuildinfo"`
   を足す（無いと `rm -rf dist` 後のビルドが ESM だけの片肺になる）
3. `packages/shared/package.json` の `build` を
   `tsc && tsc -p tsconfig.esm.json && bash ../../scripts/emit-esm-package-json.sh dist/esm` に、
   `dev` を同じ emit + 2 本の `tsc --watch` にする
4. `exports` の各サブパスに `import` 条件（`./dist/esm/…`）を足す
5. `@geckou/firebase-client` を `^0.3.0` に上げる
6. ルートの `package.json` に `"check:module-formats": "node scripts/check-module-formats.mjs"`
   を足す（スクリプト本体は同期で届くが、ルートの `package.json` は同期対象外）

## 認証フロー

```
1. /login ページ（Client Component）で Firebase Auth のログイン
2. proxy.ts でセッション Cookie をチェックしルート保護
3. Server Component では firebase-admin でトークン検証
4. クライアントでは onAuthStateChanged で認証状態を監視
```

参考実装:

- ログインページ: `apps/web/src/app/login/page.tsx`
- プロキシ（Next 15 までの middleware）: `apps/web/src/proxy.ts`

### session cookie の名前は `__session` 固定

Cookie 名は `apps/web/src/lib/session-cookie.ts` の `SESSION_COOKIE_NAME` に集約し、
proxy・API Route・保護ページはそこから import する。値は `__session` から変えない。

Firebase Hosting は Cloud Functions / Cloud Run へ転送するリクエストから `__session` 以外の
cookie を落とす。apps/web は framework-backed Hosting で SSR するため、別名にすると
デプロイ環境でだけログインがループする（proxy に cookie が届かず `/login` へ戻る）。
ローカルの `next dev` は CDN を通らないので再現しない。

`__session` を使うと Hosting の CDN は cookie 付きの応答をキャッシュしなくなる。
proxy が付ける `private, no-store` と目的が重なるが、どちらも外さない。

### session cookie の発行は「直近のサインイン」に限る

`/api/session` の POST は `verifyIdToken(idToken, true)` を通し、`auth_time` が 5 分以内の
ID トークンだけを cookie に交換する（Firebase の公式手順）。見ないと、有効期限 1 時間の
ID トークンが 1 つ漏れただけで**5 日有効な cookie へ格上げ**できてしまう。
古い ID トークンは 401（`Recent sign-in required`）になるので、クライアント側は
再サインイン（または `getIdToken(true)` ではなく再認証）へ誘導する。

### サインアウトは全デバイスのセッションを失効させる

`/api/session` の DELETE は cookie を消すだけでなく `revokeRefreshTokens(uid)` を呼ぶ。
これはそのユーザーの**全リフレッシュトークン**を失効させるので、**Web でログアウトすると
mobile のログインも切れる。**

Firebase Auth には「この session cookie だけを失効させる」API が無く、cookie の削除だけでは
漏れた cookie が最長 5 日そのまま使えてしまう。奪われた cookie を能動的に無効化できることを
優先して、全デバイス失効を選んでいる。**mobile を持つ派生プロジェクトでこの挙動が
不都合なら、`revokeRefreshTokens` の呼び出しを外す**（cookie 削除のみになる）。

あわせて非対称がある。session cookie 側は失効前提の設計（保護ページは
`verifySessionCookie(cookie, true)` で見る）だが、`apps/functions` の `requireAuth`
（`createRequireAuth`）は `checkRevoked` を渡しておらず既定の `false` のままなので、
**API 側は失効後も最大 1 時間 ID トークンが通る。** ここを揃えたい場合は
`checkRevoked: true` にする（Auth への追加リクエストが 1 回増える）。

## データ取得パターン

Server Component で Firestore からデータを取得する（SSR）:

```typescript
// apps/web/src/app/dashboard/page.tsx
import { cookies } from 'next/headers'
import { redirect } from 'next/navigation'

import { adminAuth, adminDb } from '@/lib/firebase-admin'
import { nullIfInvalidSession, SESSION_COOKIE_NAME } from '@/lib/session-cookie'

export default async function DashboardPage() {
  // proxy は Cookie の存在チェックのみ（全リクエストで走るので重い検証を置かない）。
  // セッション Cookie の実検証は保護ページ側で行う
  const sessionCookie = (await cookies()).get(SESSION_COOKIE_NAME)?.value
  if (!sessionCookie) redirect('/login?redirect=/dashboard')

  const decoded = await adminAuth
    .verifySessionCookie(sessionCookie, true)
    .catch(nullIfInvalidSession)
  if (!decoded) redirect('/login?redirect=/dashboard')

  // 検証済みの uid にスコープして読む。コレクション全件を読む形にしない
  const userDoc = await adminDb.collection('users').doc(decoded.uid).get()
  const user = userDoc.data()

  return <p>{user?.displayName}</p>
}
```

**検証の失敗を `.catch(() => null)` で全部握らない。** firebase-admin は認証情報やプロジェクト ID が
無くても初期化では throw せず、検証の時点で reject する。全部を「未ログイン」として `/login` へ戻すと、
設定漏れがログインループとして現れる。`nullIfInvalidSession` は cookie が無効なときだけ null を返し、
それ以外は原因を付けて throw する（`error.tsx` とサーバーログに出る）。

クライアントでリアルタイム更新が必要な場合のみ `'use client'` + Firebase クライアント SDK を使う。

参考実装: `apps/web/src/app/dashboard/`（page + loading + error セット）

<!-- layer:firebase:end -->

## ページの基本構成

新しいページは以下の3ファイルセットで作る:

```
app/<path>/
├── page.tsx      # メインコンテンツ（Server Component 推奨）
├── loading.tsx   # Suspense 用のローディング UI
└── error.tsx     # エラーバウンダリ（'use client' 必須）
```

## 環境変数の配置

| 種類               | ファイル               | 例                                     |
| ------------------ | ---------------------- | -------------------------------------- |
| Web クライアント用 | `.env.local`（ルート） | `NEXT_PUBLIC_FIREBASE_*`               |
| Mobile 用          | `apps/mobile/.env.local`（use-env.sh が配布） | `FIREBASE_*`（app.config.ts の extra 経由） |
| サーバー専用       | `.env.local`（ルート） | `FIREBASE_SERVICE_ACCOUNT_KEY`         |
| SSR 実行時（関数の環境変数） | `apps/web/.env`（use-env.sh が許可リストのキーのみ生成） | `BASIC_AUTH_CREDENTIALS` |
| Functions 専用     | `apps/functions/.env`（use-env.sh が許可リストのキーのみ生成） | `ALLOWED_ORIGINS`, `STRIPE_PRICE_IDS` |
| Functions の秘密   | Secret Manager（`firebase functions:secrets:set`）。エミュレーターは `apps/functions/.secret.local` | `STRIPE_SECRET_KEY`, `STRIPE_WEBHOOK_SECRET`, `REVENUECAT_WEBHOOK_AUTH` |

`NEXT_PUBLIC_` プレフィックスはブラウザに露出する。サーバー用の値には絶対に付けない。

すべての環境変数はルートの `.env.<環境名>` を単一の正とし、`yarn env:<環境名>`
（`scripts/use-env.sh`）が各所へ配布する。`apps/functions/.env` だけは全文コピーではなく、
`FUNCTIONS_ENV_KEYS` の許可リストに載ったキーだけを抽出して生成する。Functions の `.env` は
デプロイ時に関数の環境変数として取り込まれるため、`FIREBASE_SERVICE_ACCOUNT_KEY` のような
不要なサーバー秘密を載せないための措置。**Functions に環境変数を追加したら
`scripts/project-env-keys.sh` の `EXTRA_FUNCTIONS_ENV_KEYS`（テンプレート本体が持つキーは `scripts/use-env.sh` の `FUNCTIONS_ENV_KEYS`） にも追記すること。**

**秘密は `.env` に置かない。** `.env` の値は関数の環境変数としてデプロイされ、閲覧者ロールでも
Cloud Console / `gcloud functions describe` から読める。外部サービスの API キーや Webhook の
署名シークレットは Secret Manager に置き、`defineSecret()` で宣言して
`onRequest({ secrets })` に渡した関数だけにマウントする。
**秘密を差し替えたら再デプロイが要る**（関数は登録時点のバージョンに固定される）。

<!-- layer:billing:start -->

決済まわりの配線は `apps/functions/src/lib/billing.ts` / `api.ts` にある（手順は
`.claude/docs/billing.md`）。

<!-- layer:billing:end -->

外部サービスのテスト用キーと本番キーは環境ごとに分ける（Secret Manager は
Firebase プロジェクトごとに別なので、環境の切り替えでキーも入れ替わる）。
`production` 以外の `.env` に Stripe の本番キー（`sk_live_` / `rk_live_`）が残っていると
`yarn env:<環境名>` はエラーで停止する。

**本番ビルドで必須の値は、未設定なら起動時に落とす。** `NEXT_PUBLIC_API_BASE_URL` /
`EXPO_PUBLIC_API_BASE_URL` は未設定だと Functions エミュレーター（`localhost:5001`）へ
フォールバックするため、`.env.production` への書き忘れが「本番の全 API が Failed to fetch」
として現れる。`api-client.ts` は `NODE_ENV === 'production'`（Expo は `__DEV__ === false`）で
未設定なら `throw` する。Functions 側の `ALLOWED_ORIGINS` と同じ方針。

### framework-backed hosting の env の届き方

`hosting.frameworksBackend` を使う構成では、SSR 用の Cloud Functions を firebase-tools が
自動生成する。`apps/web/` の env ファイルは**3 通りの届き方**をする。以下は
firebase-tools 15 の `lib/frameworks/index.js` と `lib/functions/env.js` を読んで確かめたもの
（ルート `package.json` の devDependencies に固定してある版。#381）。

| 届き方 | 対象のファイル | 効くところ |
| --- | --- | --- |
| ビルドに埋め込まれる | Next.js の規約どおり（`.env.production.local` → `.env.local` → `.env.production` → `.env`）。手元の `next build` / `next start` は `use-env.sh` の全文コピー（`.env.production.local`）も読む。`deploy.sh` の中（事前チェック・デプロイ）は退避済みなので `.env` | `NEXT_PUBLIC_*` |
| **関数の環境変数**になる | `.env` / `.env.<Firebase プロジェクト ID>` / `.env.<.firebaserc のエイリアス>` | SSR・proxy |
| ファイルとして同梱され、実行時に Next が読む | `apps/web/.env.*` 全部（`deploy.sh` は `.env.*` を退避して同梱を防ぐ） | SSR・proxy |

**`next build` はローカルで走り、しかも 2 回走る。** `yarn deploy:<環境名>` の事前チェックで
1 回、`firebase deploy` の中でアダプタがもう 1 回。`deploy.sh` は**事前チェックの前に**
`apps/web/.env.*` を退避するので、2 回とも同じ env（`apps/web/.env`）でビルドする。
全文コピーが在るまま事前チェックを走らせると、`WEB_SSR_ENV_KEYS` に載せ忘れた値が要るページでも
事前チェックが通り、デプロイ後に初めて欠ける。関数へ配られるのは**後者**なので、
`NEXT_PUBLIC_*` は `apps/web/.env` から読ませる。Cloud Build 側でビルドし直すわけではない。

> アダプタは 2 回目のビルドが非ゼロ終了しても reject しない（`frameworks/next/index.js` の
> `buildProcess.on("exit", (code) => resolve(code))`）。事前チェックが緑でも、
> デプロイ時のビルドで値が欠けていないかはデプロイ後の画面で確かめる。

**サーバー専用の値は `apps/web/.env` に置く。** 3 行目の経路（Next が実行時に読む）だけに
頼ると、`.env.*` が同梱されるかどうかというアダプタの実装に依存する。`use-env.sh` が
`WEB_SSR_ENV_KEYS` の許可リストで `apps/web/.env` を生成しているのはこのため。
**SSR で読むサーバー専用の変数を足したら、`scripts/use-env.sh` の `WEB_SSR_ENV_KEYS` にも
追記すること**（`apps/functions/.env` と同じ）。

> ⚠️ **`apps/web/.env.production` を作らないこと。** `production` は `.firebaserc` の
> エイリアス名でもあるため、firebase-tools はこれを**関数の環境変数として全文読み込む**。
> `FIREBASE_*` を含んでいると予約プレフィックスの検査に当たり、`firebase deploy` が
> `Failed to validate key` で止まる。`.env.<Firebase プロジェクト ID>` も同じ。
> ビルド時の `NEXT_PUBLIC_*` は `apps/web/.env` で届くので、この経路は要らない。

**`apps/web/.env.*` はデプロイ中だけ退避する。** `apps/web/.env.development.local` / `.env.production.local` は `.env.<環境名>` の
全文コピーなので、そのまま同梱されると `FIREBASE_SERVICE_ACCOUNT_KEY` のようなサーバー秘密まで
関数のソースに入る。`deploy.sh` は事前チェック（`next build` を含む）の前に `apps/web/.env.*` を全部退避し、終了時に戻す
（全文コピーだけでなく、手で置いた `.env.test.local` 等も同梱されるため）。
そのあいだに必要な値は `apps/web/.env` が持つ:

- `next build` が読む `NEXT_PUBLIC_*`（`.env.<環境名>` からプレフィックスで機械的に拾う）
- SSR 実行時に読むサーバー専用の値（`WEB_SSR_ENV_KEYS` の許可リスト）

**apps/web の全文コピーは `.env.local` ではなく `.env.development.local` と `.env.production.local` に置く（#415）。**
Firebase エミュレーターでも、アダプタは `apps/web/.env.*` を SSR 関数のソースへコピーし、
Functions エミュレーターはそのうち `.env.local` を**関数の環境変数として**読む
（firebase-tools 15 の `lib/functions/env.js`）。全文コピーには `FIREBASE_*`
（Mobile 用の設定・`FIREBASE_SERVICE_ACCOUNT_KEY`）が入るので、予約プレフィックスの検査に当たって
SSR 関数の読み込みが `Failed to load environment variables from .env.local` で失敗する。
この 2 つはエミュレーターが読まない名前で、`next dev` は前者を、`next build` / `next start` は後者を
読むので、ローカルでの挙動は変わらない。
**`apps/web/.env.local` を手で作らないこと**
（`use-env.sh` は以前の版が作ったものを消す）。

**手で `firebase deploy` を叩くとこの退避は効かない。** `yarn deploy:<環境名>` を使うこと
（`yarn firebase:deploy` も `deploy.sh` を通らない）。

**退避で SSR に届かなくなる値がある。** 以前は `.env.<環境名>` の全キーが `apps/web/.env.local` 経由で
関数に同梱され、Next.js が実行時に読んでいた。退避後に届くのは `apps/web/.env` の中身だけなので、
**`WEB_SSR_ENV_KEYS` に載せ忘れた値は例外もログも出さずに `undefined` になる。**
`deploy.sh` はデプロイのたびに、届かなくなる非 `NEXT_PUBLIC_*` のキーを一覧で出す。
Mobile / Functions 専用の値ならそのままでよい。

> 退避の復元は EXIT / INT / TERM トラップで行うが、**本物の Ctrl-C は取りこぼす**
> （プロセスグループ全体への SIGINT で、待機中の子が死ぬと bash 自身も
> トラップを通らずに終了する）。そのため退避先は `.deploy-env-stash/` に固定し、
> 次に `yarn deploy:<環境名>` を実行したときに戻す。すぐ戻したいときは
> `yarn env:<環境名>` で作り直せる。

配布の内容は `scripts/test-env-distribution.sh` が固定している（どのキーがどのファイルへ行くか、
秘密が載らないか、許可リストが Cloud Functions の予約語に当たらないか、全文コピーが
`apps/web/.env.local` に行かないか、デプロイ中に `apps/web/.env.*` が退避され終了後に戻るか）。

## 状態管理（Zustand）

グローバル状態は Zustand で管理する。store は `packages/shared` の `stores` に置き、
Web・Mobile で共有する。新しい store はそこに作り、`index.ts` から export する。

<!-- layer:firebase:start -->

参考実装は認証状態を持つ `useAuthStore`（`packages/shared/src/stores/auth-store.ts`）。

```typescript
// 使い方（どのクライアントコンポーネントからでも）
import { useAuthStore } from '@geckou/shared/stores'

const { user, loading } = useAuthStore()
```

## Firebase Storage

ファイルアップロード・ダウンロードのヘルパーは `packages/shared/src/storage/` に集約。

```typescript
import { uploadFile, deleteFile, getFileUrl } from '@geckou/shared/storage'
```

Firebase の初期化は SDK ごとに分けてある（`apps/web/src/lib/firebase-app.ts` が app、
`firebase.ts` が Auth、`firebase-firestore.ts` が Firestore、`firebase-storage.ts` が Storage）。
Auth しか要らないページに Firestore SDK が乗らないようにするため。
**エミュレーターへの接続は各 SDK のモジュールが持つ**が、`NEXT_PUBLIC_USE_FIREBASE_EMULATOR=true`
のときは `firebase-app.ts` が Firestore / Storage を動的 import して接続を確定させるので、
利用側で意識する必要はない（本番のバンドルには入らない）。

**Firestore のデータベースは環境ごとに違う**（develop / staging は名前付きデータベース、本番は `(default)`）。
`firebase-firestore.ts` の `db` と `firebase-admin.ts` の `adminDb` は `NEXT_PUBLIC_FIRESTORE_DATABASE_ID`
を見てその環境のデータベースを返すので、**`getFirestore()` を直接呼ばずにこの 2 つを使う**（引数なしでは
常に本番の `(default)` を返す）。Functions は `apps/functions/src/lib/firestore.ts` の `getDb()`
（→ `.claude/docs/git-workflow.md`「Firestore は環境ごとにデータベースを分ける」）。

### アップロードの制限（`storage.rules`）

`users/{uid}/**` への書き込みは本人のみで、さらに次の 2 つを満たすものに限る。

| 制限 | 値 | 理由 |
| --- | --- | --- |
| サイズ | 10MB 未満 | 無制限だと課金と悪用の入口になる |
| 種別 | `image/(png\|jpeg\|gif\|webp\|heic\|heif\|avif)` | 参照実装の想定（アバター・写真）。`heic` / `heif` は iOS のカメラロールの既定なので外さない。`image/*` にしない理由は下記 |

**SVG は意図的に外している。** SVG は `<script>` を含められ、`getDownloadURL` の URL は
インラインで配信されるため、`firebasestorage.googleapis.com` オリジン上でのスクリプト実行
（stored XSS）になる。アバター・写真用途なら不要。足すなら配信側の対策
（`Content-Disposition: attachment` 等）とセットで判断する。

画像以外も置くプロジェクトは `contentType` の列挙を広げる。削除は
`request.resource` を持たないため、この 2 条件を課さない（`allow delete` を別に書く）。
拒否ケースは `tests/storage-rules.test.ts` にあり、`yarn test:rules` で検証する。

<!-- layer:firebase:end -->

<!-- layer:mobile:start -->

## プッシュ通知（FCM）

| 場面       | ファイル                                       | 用途                          |
| ---------- | ---------------------------------------------- | ----------------------------- |
| Mobile受信 | `apps/mobile/src/lib/push-notifications.ts`    | 権限リクエスト・トークン取得  |
| Server送信 | `apps/functions/src/lib/push-notifications.ts` | FCM 経由で通知送信            |

## EAS ビルドに値を届ける

**EAS のビルドには `apps/mobile/.env.local` が届かない。** `.gitignore` に入っているので
アップロードされず、`use-env.sh` も通らない。届かないまま配布ビルドを作ると、`firebase.ts` は
初期化をスキップして `auth` / `db` が `null` になり、`api-client.ts` は
`EXPO_PUBLIC_API_BASE_URL` が無いので起動直後に `throw` する。

`.env.<環境名>` の Mobile 用の値を、**EAS の Environment Variables に環境ごとに登録する**
（expo.dev > プロジェクト > Environment variables、または `eas env:set`。古い eas-cli では `eas env:create`）。`eas.json` の各
プロファイルは `environment` で読む組を決めている。どの環境のバックエンドに向けるかは、その組に
入れる値で決まる。

| EAS のプロファイル / 環境 | 入れる値の元 |
| --- | --- |
| `development` | `.env.develop` |
| `preview` | `.env.staging` |
| `production` | `.env.production` |

| 変数 | 公開範囲 | 備考 |
| --- | --- | --- |
| `FIREBASE_API_KEY` ほか `FIREBASE_*` の 6 つ | Plain text | `app.config.ts` の `extra` が読む |
| `FIRESTORE_DATABASE_ID` | Plain text | production は空（`(default)`） |
| `EXPO_PUBLIC_API_BASE_URL` | Plain text | `develop-api` / `staging-api` / `api` |
| `EXPO_PUBLIC_SENTRY_DSN` | Plain text | Sentry を使う場合 |
| `SENTRY_AUTH_TOKEN` / `SENTRY_ORG` / `SENTRY_PROJECT` | 下記「ソースマップのアップロードに要る変数」 | 無いとソースマップを上げない |
| `GOOGLE_SERVICES_JSON` | **File**（Secret） | 下記。Firebase は全環境で 1 プロジェクトなので、3 つの環境に同じファイルを登録する |

<!-- layer:billing:start -->

課金を使うなら `REVENUECAT_API_KEY_APPLE` / `REVENUECAT_API_KEY_GOOGLE`（Plain text）も足す。

<!-- layer:billing:end -->

**`google-services.json` も `.gitignore`（`**/google*.json`）で除外される。** EAS では File 型の
変数 `GOOGLE_SERVICES_JSON` に登録する。`app.config.ts` の `googleServicesFile()` は、その変数が
あればビルド中に置かれたファイルを、無ければ手元の `apps/mobile/google-services.json` を、
どちらも無ければ何も指さない。無いと Android でプッシュ通知のトークン取得が失敗する。
**`android.package` を変えたら、Firebase に新しいパッケージ名の Android アプリを足して
ファイルを取り直し、EAS の変数も登録し直す**（ファイルにパッケージ名が入っており、一致しないと
ビルドが落ちる）。

`@geckou/shared` は `dist` を指す `exports` で解決されるが、`dist` も `.gitignore` にある。
EAS は `turbo` の `^build` を通らないため、`apps/mobile/package.json` の
`eas-build-post-install` が依存ワークスペースをビルドする。消すとバンドルが
「モジュールが見つからない」で落ちる。

<!-- layer:mobile:end -->

## エラー監視（Sentry）

| 場所      | ファイル                             | パッケージ             |
| --------- | ------------------------------------ | ---------------------- |
| Web       | `apps/web/src/lib/sentry.ts`        | `@sentry/nextjs`       |
| Mobile    | `apps/mobile/src/lib/sentry.ts`     | `@sentry/react-native` |
| Functions | `apps/functions/src/lib/sentry.ts`  | `@sentry/node`         |

※ Sentry パッケージのインストール後、各ファイルの抑制コメントを削除すること。
Functions は先頭の `// @ts-nocheck` の 1 行、Web は `// @ts-ignore` と
直上の `// eslint-disable-next-line` の 2 行、Mobile は型の import に付いた `// @ts-ignore` の 1 行。

<!-- layer:mobile:start -->

### Mobile（`@sentry/react-native`）

`@sentry/react-native` は任意依存で、入れていなくてもビルドは通る（`sentry.ts` は try の中の
`require`、`metro.config.js` と `app.config.ts` は解決できるかを見て分岐する）。
入れて `EXPO_PUBLIC_SENTRY_DSN` を設定すると、次が有効になる。

| 何が | どこで | 条件 |
| --- | --- | --- |
| 初期化と `environment` | `src/lib/sentry.ts` の `initSentry()`（`src/app/_layout.tsx` が呼ぶ） | DSN がある |
| ルートの `Sentry.wrap`（タップのパンくず・画面の計測） | `wrapWithSentry()` | 初期化したときだけ。未初期化で包むと「wrap が init より先」の警告が出る |
| `console.error` の転送 | `src/lib/sentry-console.ts` | 初期化済みで `__DEV__` でない |
| Debug ID の埋め込み | `metro.config.js`（`getSentryExpoConfig`） | パッケージがある |
| ソースマップ・dSYM のアップロード | `app.config.ts`（`@sentry/react-native/expo` プラグイン） | 下の 3 変数が全て揃ったビルド |

- **`environment` は EAS のビルドプロファイル名**（`development` / `preview` / `production`。
  手元のビルドは `local`）。`app.config.ts` が `EAS_BUILD_PROFILE` を `extra.sentryEnvironment` に
  入れる。渡さないと配布ビルドが全て `production` になり、preview と本番を区別できない
- **catch して握るエラーは `console.error` で出す。** Sentry に自動で届くのは未処理の例外だけ
  なので、`console.error` を包んで転送している（引数に `Error` があれば `captureException`、
  無ければ `captureMessage`）。`console.warn` は転送しない。開発中（`__DEV__`）も転送しない
  （React の開発時警告まで送ってしまうため）
- **`Sentry.wrap` は描画中の例外を拾わない**（ErrorBoundary を含まない）。拾いたい画面には
  `Sentry.ErrorBoundary` を別に置く
- `sentry.ts` の `Sentry` は未インストールなら `null`。直接呼ぶときは `Sentry?.captureException(error)`

#### ソースマップのアップロードに要る変数

次の 3 つを **EAS の Environment Variables**（expo.dev > プロジェクト > Environment variables、
または `eas env:set`。古い eas-cli では `eas env:create`）に登録する。ネイティブビルドの中でだけ
使う値なので、`.env.<環境名>` ではなくビルドする側（EAS）に置く。

| 変数 | 内容 | 公開範囲 |
| --- | --- | --- |
| `SENTRY_AUTH_TOKEN` | Sentry の Organization Auth Token（ソースマップのアップロード権限） | **Secret** |
| `SENTRY_ORG` | Organization の slug | Plain text でよい |
| `SENTRY_PROJECT` | Project の slug | Plain text でよい |

**3 つが揃ったビルドにだけプラグインが入る。** 1 つでも欠けたまま入れると、Xcode の
「Bundle React Native code and images」で sentry-cli のアップロードが失敗し、ビルドごと止まる。
揃っていない環境（手元のビルド、変数を登録していないプロファイル）ではアップロードしないだけで、
ビルドは通る。プラグインはネイティブプロジェクトに組み込まれるので、変数を足した後は
ネイティブのビルドをやり直す（OTA 更新では反映されない）。

<!-- layer:mobile:end -->

## i18n（多言語対応）

翻訳ファイルは `packages/shared/src/i18n/` に集約。Web・Mobile で共有する。

```typescript
import { getTranslation, ja, en } from '@geckou/shared/i18n'

getTranslation(ja, 'common.loading') // → '読み込み中...'
```

新しい翻訳キーを追加する場合は `ja.ts` と `en.ts` の両方に追加すること。

<!-- layer:billing:start -->

## 課金

> セットアップ・実装の手順は `.claude/docs/billing.md` を参照。ここでは構成と設計判断のみ扱う。

### 方針: モバイルは IAP、Web は Stripe

購入経路を2つ持ち、**権利状態は Firestore の `users/{uid}.subscription` に一本化する**。

| 経路 | 決済手段 | 手数料 | 用途 |
| --- | --- | --- | --- |
| Mobile アプリ内 | IAP（RevenueCat 経由） | Apple 26% / Google 30%（中小 15%） | アプリ内でその場で買わせたいプロダクト |
| Web（ブラウザ） | Stripe | 3.6% 前後 | LP・Web サービスから契約させる |

**なぜこの形か。** アプリ内課金は Face ID の1タップで完結するためコンバージョンが圧倒的に高い一方、
手数料が最も重い。逆に Web からの直接契約はストアが一切関与しないため、手数料はカード決済分だけで済む。
「アプリでは取りこぼさない、Web に来た人からは安く取る」を両立させるのがこの構成の狙い。

**リンクアウト（アプリ内から Web 決済へ誘導）は採用していない。**
2025年12月施行のスマホ新法で日本でも解禁されたが、Apple 15% / Google 20% のストア手数料が別途かかるうえ、
Apple / Google への月次の取引報告（External Purchase Server API / external payments API）を
恒久的に運用する義務が発生するため、割に合わない。採用する場合はその報告基盤の実装が別途必要になる。

### どちらか一方だけ使う

両方とも環境変数が未設定なら無効になるので、プロダクトに応じて片方だけ使える。

- **Web だけで売る**: `STRIPE_*` のみ設定。RevenueCat の依存は mobile 側に残るが未初期化で無害
- **アプリ内課金だけ**: `REVENUECAT_*` のみ設定。`/billing/*` エンドポイントは 503 を返す

### ファイル構成

決済ロジックの本体は **[`@geckou/billing`](https://github.com/geckou/kit)**（npm パッケージ）にある。
権利状態の反映（冪等性・順序制御）・Stripe / RevenueCat Webhook・Checkout / ポータル作成・
カスタムクレーム同期はパッケージ側で実装され、修正は Renovate の更新 PR として届く
（`renovate.json5`。→ `.claude/docs/dependencies.md`）。ただし `@geckou/*` が 0.x の間は
minor が `^` のレンジを跨がないため、Dependency Dashboard で承認するまで PR が出ない。
リポジトリ内に残るのは配線と、プロジェクトごとに編集するフックのみ。

| 層 | ファイル | 役割 |
| --- | --- | --- |
| 共有 | `packages/shared/src/billing/index.ts` | `@geckou/billing/entitlement` の re-export（`isSubscriptionActive` / `hasPlan` / `Subscription` 型） |
| Functions | `apps/functions/src/lib/billing.ts` | `createBilling()` の配線（env・firebase-admin・フックの注入） |
| Functions | `apps/functions/src/lib/entitlement-hooks.ts` | 権利変化フック（**派生プロジェクトが編集する場所**） |
| Functions | `apps/functions/src/api.ts` | Webhook / `/billing/*` の Express アダプタ |
| Web | `apps/web/src/lib/billing.ts` | Checkout / カスタマーポータルの起動 |
| Web | `apps/web/src/app/billing/page.tsx` | 購入・管理画面の参考実装 |
| Mobile | `apps/mobile/src/lib/revenuecat.ts` | IAP の初期化・Firebase UID との紐付け |

### 権利状態の判定

画面側は経路を意識せず、共有ヘルパーだけを見る。

```typescript
import { isSubscriptionActive } from '@geckou/shared'

if (isSubscriptionActive(user.subscription)) {
  // 有料機能を出す
}
```

`status` は4種類。`cancelled` は「自動更新が止まっただけ」で `currentPeriodEnd` までは利用できる点に注意
（`isSubscriptionActive` がこの判定を吸収する）。

| status | 意味 | 利用可否 |
| --- | --- | --- |
| `active` | 有効 | 可 |
| `in_grace_period` | 支払い失敗中（リトライ猶予期間。Stripe の `past_due` / RevenueCat の `BILLING_ISSUE`） | `currentPeriodEnd` があればその日時まで可（無ければ可） |
| `cancelled` | 自動更新が停止 | `currentPeriodEnd` まで可 |
| `expired` | 失効 | 不可 |

### セキュリティ上の要点

- **`subscription` と `stripeCustomerId` はクライアントから書き込めない**（`firestore.rules` で拒否）。
  これが無いとユーザーが自分を `active` に書き換えて有料機能を使えてしまう
- **Webhook は冪等**。処理済みイベントを `billing_events/{source}_{eventId}` に記録し、
  再送を二重適用しない。反映済みより古いイベントでの上書きも防ぐ
- **Stripe の署名検証には生のボディが必要**。Cloud Functions では Functions Framework が
  自前のハンドラより前に JSON をパースするため、後段の `express.raw()` はスキップされ
  `req.body` はオブジェクトになる。生のボディは `req.rawBody` にしか無いので、
  `api.ts` の `extractRawBody()` が `req.rawBody ?? req.body` で取り出す
  （`express.raw()` は Express 単体で動かすとき用。`express.json()` より前に置く）
- **購入可能な price はサーバー側の許可リスト**（`STRIPE_PRICE_IDS`）で検証する
- **ルールから権利状態を参照したい場合のみ** `SYNC_SUBSCRIPTION_CLAIMS=true` を設定する。
  Webhook が Firebase Auth のカスタムクレームにも同期し、`request.auth.token.subscriptionActive`
  で判定できるようになる（デフォルトは無効。画面の表示制御だけなら Firestore を読めば足りる）。
  **production でだけ効く** — Auth は全環境で共通なので、develop / staging で同期すると
  テストモードの購入で本番の権利が付く（`yarn env:*` が止め、Functions も無視する）
- **Checkout の戻り先 URL は環境変数で固定**（クライアント入力を使うとオープンリダイレクトになる）

<!-- layer:billing:end -->

## Tailwind CSS / デザイントークン

デザイントークン（色・フォント・角丸等）は `packages/shared/src/theme/index.ts` に集約し、Web・Mobile の両方の Tailwind 設定から参照している。

| 項目 | Web | Mobile |
|---|---|---|
| Tailwind バージョン | v4 (`@tailwindcss/postcss`) | v3 (NativeWind v4 が v3 に依存) |
| 設定ファイル | `apps/web/tailwind.config.ts` | `apps/mobile/tailwind.config.js` |
| 共有テーマ | `@geckou/shared/theme` を import | `@geckou/shared/theme` を require |

**バージョンが異なるのは意図的。** NativeWind v4 は Tailwind v4 に未対応のため v3 を使う。共有テーマを JS オブジェクトで定義することで、どちらの config 形式にも対応できている。

新しいトークン（spacing、shadow 等）を追加する場合は `packages/shared/src/theme/index.ts` に追加すれば両方に反映される。

## コンポーネントの整理方針

```
components/
├── icons/        # プロジェクト固有のアイコン
├── auth/         # 認証関連（LoginForm, AuthGuard 等）
└── <feature>/    # 機能別（dashboard/, settings/ 等）
```

**汎用 UI（Button, Modal, Input 等）とアイコンは `@geckou/ui-react` から取る**（`packages/README.md`）。
`components/` に置くのはプロジェクト固有のものだけ。`components/icons/` も同じで、
`@geckou/ui-react` に無いアイコンだけを置く。小規模なうちは `components/` 直下でよい。
増えてきたら機能別に分ける。
