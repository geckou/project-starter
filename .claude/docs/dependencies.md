# 依存更新の方針

依存の更新は **Renovate の shared preset** で行う。ルール本体はテンプレート側の
`renovate/*.json` にあり、各プロジェクトは `renovate.json5` から `extends` するだけ。
**設定のコピーを配らない**ので、ルールの変更は preset の1コミットで全派生へ即時に届く
（`.github/workflows/ci.yml` を reusable workflow として参照するのと同じ形）。

## 構成

| ファイル | 役割 |
| --- | --- |
| `renovate.json5` | 各プロジェクトが持つ参照だけの設定。Template Sync で配る |
| `renovate/default.json` | 共通ルール（グルーピング・automerge・メジャーの扱い・脆弱性） |
| `renovate/mobile.json` | mobile 層のルール（Expo 系の全面 ignore、React / Tailwind のメジャー固定） |
| `renovate/automerge.json` | minor / patch の自動マージ（**opt-in**。既定では extends しない） |

`renovate.json5` が JSON5 なのは、**理由をコメントで残すため**と、mobile 層のマーカーを
書けるようにするため（JSON にはコメントが書けず、範囲を囲めない）。preset 側は JSON なので、
判断の理由は各ルールの `description` に書く（Renovate が Dependency Dashboard に表示する）。

## 決めていること

- **minor / patch は1本にまとめる。自動マージは既定で無効。** `production` へのマージは
  本番デプロイを発火するため、自動マージを既定にすると依存更新が staging を経ずに本番へ出る。
  自動マージしたい構成（`production` への push が本番デプロイに繋がらない、あるいは
  その形で流してよいと判断した場合）は `renovate.json5` の `extends` に
  `github>geckou/project-starter//renovate/automerge` を足す。
  **足した時点で歯止めが無くなる**: `.github/rulesets/production.json` の
  `required_approving_review_count` は既定 0 なので、承認待ちで止まることなく本番まで通る。
  preset が opt-in であること自体が唯一の歯止めなので、足す前に `production` への push が
  何を発火するかを確認する。
  逆に、複数人でレビューを回すために承認を 1 以上へ上げている構成では、Renovate は
  ブランチ保護の条件が満たされるまで待って自動マージが効かない。その場合は ruleset で
  Renovate を bypass actor に加えるか、レビュー要件自体を見直す
- **メジャーは自動では PR を作らない。** CI が緑でも壊れていることがあるため
  （NativeWind と Tailwind の組み合わせは CI で検証されない）。Dependency Dashboard
  （Renovate が自動生成する Issue）に承認待ちで並ぶので、必要なタイミングでチェックを入れて上げる。
  `enabled: false` ではなく `dependencyDashboardApproval: true` を使うのは、
  無効化すると Dashboard にも出てこなくなるため
- **GitHub Actions のメジャーは対象に残す。** 失敗すれば CI が即座に赤くなり検知できる
- **サードパーティ Action はコミット SHA で固定する（`pinDigests`）。** タグは差し替え可能で、
  乗っ取られると書き込み権限のトークンごと持っていかれる（`template-sync.yml` は
  App のインストールトークンか `TEMPLATE_SYNC_TOKEN`、`claude.yml` は `contents: write` を渡している）。
  Renovate が SHA を追跡し、`# v2.5.3` のバージョン注釈ごと更新 PR を出す
- **`@geckou/*` の 0.x はレンジを上げないと届かない。** `^0.6.0` は 0.7.0 を含まない
  （0.x では minor が破壊的変更を持ちうるという semver の規定）。Renovate はこれを
  major 相当として扱うため、**Dependency Dashboard の承認待ちに並ぶ**。
  「テンプレート側の修正は Renovate の更新 PR として届く」（`architecture.md`）の前提は
  ここで、Dashboard にチェックを入れるまでは届かない。`^1.0.0` 以降は minor / patch の
  まとめ PR に乗る
- **Firebase SDK は自動マージしない。** 認証・課金の挙動に直結するため目視で確認する
- **脆弱性の修正は常に PR を作る。** メジャー全面 ignore の対象外。自動マージはしない
- **Expo 系は Renovate に触らせない。** `expo install --fix` 前提でバージョン整合が厳しいため、
  Expo SDK のアップグレードとしてまとめて手動で行う（脆弱性の修正も止まる点に注意）

## 派生プロジェクトでの前提

既存の派生プロジェクトを参照方式へ切り替えるときは、**設定ファイル側（下の 4）と
第0層の設定（ESLint / Prettier / commitlint）は
`node scripts/adopt-references.mjs --repo <派生のパス>` が生成する**
（→ `.claude/docs/git-workflow.md`「切り替え手順（派生プロジェクト側）」）。
1〜3・5 は管理画面での操作なのでスクリプトからはできない。実行すると残作業として印字される。
依存を入れ替えるため、実行後に `yarn install` で `yarn.lock` を更新する。

1. Renovate の GitHub App を派生プロジェクトにインストールする。preset 側
   （`geckou/project-starter`）は public なので、追加のアクセス設定は要らない
2. **Silent mode を切る。** App を入れただけでは PR が来ない。Mend の管理画面
   （app.mend.io）でリポジトリの Settings > Dependencies を開き、**Silent mode を OFF**、
   **Automated PRs を ON** にする。Silent mode はジョブを実行しても PR も
   Dependency Dashboard も作らないモードで、**組織の既定が Silent になっていることがある**。
   ジョブが DONE なのに何も起きないときはこれを疑う（設定ファイルの問題ではない）。
   リポジトリごとに上書きするより、組織側の既定を変えるほうが以後の派生で手当てが要らない
3. **脆弱性アラートを使うための設定を有効にする。** `vulnerabilityAlerts` は GitHub の
   アラートを読んで PR を作る仕組みなので、リポジトリ設定で **Dependency graph** と
   **Dependabot alerts** を有効化し、App に alerts の読み取りを許可する。
   private リポジトリでは既定で無効なことがあり、**気付かないままセキュリティ更新だけ
   止まる**（Settings > Advanced Security から有効化する）
4. `renovate.json5` を置く（Template Sync で配られる。既存プロジェクトへの後付けは
   `scripts/adopt-references.mjs` が生成する）
5. Dependabot とは**併存させない**。同じ更新で PR が二重に立つため、
   Dependabot の設定ファイル（`.github/` 配下）が残っていれば削除する
   （テンプレート側では削除済み）
6. `renovate/*` から `production` への PR は `branch-guard.yml` が例外として許可する
   （依存更新はリリース単位に束ねる意味が薄いため）。マージ = 本番デプロイになる点は
   変わらないので、タイミングは人が選ぶ

## Next.js 16 への更新（派生プロジェクト）

テンプレートは Next.js 16（`^16.5.0`）に上げた（#412）。`apps/` とルートの `package.json` は
Template Sync の対象外なので、**派生プロジェクトでは手で上げる**。16.0.x には `next/font/google` の
修正（拡張子の無いフォント URL でビルドが落ちる。#411）が入っていないので、下限は 16.5.0。

1. `next` を `^16.5.0` に上げる（`apps/web/package.json` とルートの `package.json`）
2. `@geckou/eslint-config` を `^0.5.0` に上げる（参照している全ワークスペース）。0.5.0 から
   `eslint-config-next@16` の flat config を直接読む（16 を FlatCompat で読み込むと落ちる）
3. `apps/web/src/middleware.ts` を `proxy.ts` に改名し、`export function middleware` を
   `export function proxy` にする（`npx @next/codemod@canary middleware-to-proxy .` でもよい）。
   テストの import も直す。`config` に `runtime` を書いていたら消す（proxy は Node.js runtime 固定で、
   書くと `next build` が落ちる）。Edge runtime でしか動かない処理に頼っているなら、`middleware.ts` のまま残す
4. `layers.json` の `apps/web/src/middleware.ts` / `apps/web/tests/middleware.test.ts` を新しいパスに直す
   （`layers.json` も同期対象外）
5. `yarn install` のあと `yarn build` を 1 回通す。`next build` が `apps/web/tsconfig.json` を書き換える
   （`jsx: "react-jsx"` と `.next/dev/types/**/*.ts` の追加）ので、その差分もコミットする
6. `next/font` の暫定対応（`postinstall` で `loader.js` を書き換えるスクリプト等）を入れていたら外す
7. ルートの `resolutions` に `"eslint-plugin-react-hooks": "^5"` があれば外す。テンプレートでは外した
   （`eslint-config-next@16` は v7 を要求し、v5 に押さえると公開している設定と違うルールで lint することになる）。
   v7 は React Compiler 系のルール（`react-hooks/set-state-in-effect` 等）を足すので、派生のコードで新しく指摘が出うる
8. 先にこの更新を済ませてから `/add-firebase` を使う。firebase 層のルート保護は `proxy.ts` に入るので、
   `middleware.ts` のままの派生に足すと、Next 15 では読まれない `proxy.ts` ができてルート保護が効かない
9. `firebase-tools` を 15.32.0 以上に上げる（`yarn upgrade firebase-tools@^15`。レンジが `^15` のままでも、
   `yarn.lock` に古い版が固定されていれば `yarn install` だけでは上がらない）。proxy は Node.js runtime で動くので、
   frameworks 統合は `.next/server/functions-config-manifest.json` の `/_middleware` を見て proxy の有無を判定する。
   この判定を持たない版では proxy が無いものとして扱われ、**静的ページが Hosting から直接配信されて proxy の
   Basic 認証を通らない**（15.32.0 には判定があることを確認済み。どの版から入ったかは未確認）
10. staging へデプロイして確かめる。静的ページにも Basic 認証がかかることを見る。frameworks 統合が対応を謳う Next は
    `12 - 16.0` で、16.5 では `You may encounter errors` の警告が出る（警告だけで止まらない）

## Node のバージョンは 3 か所を揃える

Node の要求バージョンは `.nvmrc`（開発機と CI。`ci.yml` / `deploy.yml` が読む）で決めているが、
同じ値を前提にした設定が別に 2 か所ある。**`.nvmrc` は Template Sync で届き、残りは届かない**
（`apps/` と `firebase.json` は派生のもの）ので、`.nvmrc` の同期を取り込んだら手で揃える。

| 場所 | 何を決めるか | 同期 |
|---|---|---|
| `.nvmrc` / `scripts/setup.sh` の検査 | 開発機と CI の Node | 届く |
| `apps/functions/package.json` の `engines.node` と `build` の `--target` | Functions のビルド対象。**`.nvmrc` と食い違うと `yarn install` が engines の検査で落ちる** | 届かない |
| `firebase.json` の `functions.runtime` | Cloud Functions のランタイム | 届かない |

- **Web の SSR 関数も `.nvmrc` に追従する。** `apps/web` は `engines` を持たないので、
  framework-backed Hosting の SSR 関数は「デプロイを実行した Node」のバージョンで作られる
  （`deploy.yml` は `.nvmrc` を読む）。Functions だけの話ではない
- mobile 層を EAS でビルドする場合、ビルド機の Node も `engines` を満たす必要がある
  （**未確認**: EAS の既定の Node。足りなければ `eas.json` の `build.<profile>.node` で指定する）

現在の値は 24（24.12 以上）。`firebase-admin` が引く `@firebase/database-compat` が
`>=24.12.0` を要求するため（#392）。

## 配れないもの（構造的な死角）

ルート `package.json` の `resolutions` は **preset では配れない**。
Renovate preset は設定を配る仕組みであって、`package.json` にフィールドを注入はしない。
`.templatesyncignore` がルート `package.json` を除外しているため Template Sync でも届かない。

```json
"resolutions": {
  "tar": ">=7.5.11",
  "@xmldom/xmldom": ">=0.8.12",
  "@tootallnate/once": ">=3.0.1",
  "vite": "~7.3.2"
}
```

トランジティブ依存の脆弱性は `vulnerabilityAlerts` による remediation で多くが代替できるが、
明示的なピン留めが必要になるケースは残る。その場合は**派生への反映要否を Issue / PR に明記する**
（共有実装の修正と同じ暫定運用）。

**配布経路を整えると「もう全部自動で流れる」と錯覚しやすく、`resolutions` はその死角に入る。**
穴が空いていること自体を、ここに明示しておく。
