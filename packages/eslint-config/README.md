# @geckou/eslint-config

geckou のプロジェクト共通の ESLint 設定（flat config）。各プロジェクトは参照 1 行だけを持ち、
ルール本体はこのパッケージが持つ。

## インストール

```bash
yarn add -D @geckou/eslint-config eslint
```

`eslint` は peerDependency。プラグイン類はこのパッケージが依存として持つので、個別に入れる必要はない。

## 使い方

プリセットは 5 つ。**重ねて使わない**（それぞれ単独で完結する。重ねると同じプラグインを
別々の実体で登録することになり、ESLint が `Cannot redefine plugin` で落ちる）。

| サブパス | 対象 |
| --- | --- |
| `.` | TypeScript パッケージ（Cloud Functions・共有パッケージ等） |
| `./next` | Next.js アプリ |
| `./expo` | Expo アプリ |
| `./vue` | Vue 3 パッケージ |
| `./react` | React パッケージ（Next.js を使わないコンポーネントライブラリ等） |

```js
// eslint.config.mjs（TypeScript パッケージ）
import geckou from '@geckou/eslint-config'

export default geckou
```

```js
// apps/web/eslint.config.mjs
import next from '@geckou/eslint-config/next'

export default next
```

```js
// apps/mobile/eslint.config.mjs
import expo from '@geckou/eslint-config/expo'

export default expo
```

```js
// Vue パッケージの eslint.config.mjs
import vue from '@geckou/eslint-config/vue'

export default vue
```

Vue と React が同居するリポジトリでは、**それぞれのディレクトリに絞って**並べる。
対象が重なると同じファイルに 2 つのプリセットが当たる。

```js
// リポジトリ直下の eslint.config.mjs
import react from '@geckou/eslint-config/react'
import vue from '@geckou/eslint-config/vue'

export default [
  ...vue.map((config) => ({ ...config, files: ['packages/vue/**/*.{vue,ts}'] })),
  ...react.map((config) => ({ ...config, files: ['packages/react/**/*.{ts,tsx}'] })),
]
```

## 方針

- **ESLint 本体の推奨（`eslint:recommended`）を含む。** typescript-eslint の `recommended` は
  これを含まないため、各プリセットで明示的に足している（`no-useless-escape` / `no-empty` /
  `no-fallthrough` など）。`no-undef` は TypeScript が見るので `.ts` / `.tsx` / `.vue` では無効
- **フォーマット系のルールは持たない。** Prettier に委譲する（`eslint-config-prettier` で無効化済み）。
  フォーマットは [`@geckou/prettier-config`](https://www.npmjs.com/package/@geckou/prettier-config) を使う
- 共通の値（無視するパス・共有ルール）は `rules.js` に置き、各プリセットから参照する。
  `rules.js` はプラグインを読み込まないので、どのプリセットから参照しても多重定義にならない

## 0.5.0 での変更

- `next` プリセットは `eslint-config-next@16` の flat config を直接読む（16 を FlatCompat で読み込むと落ちる）。
  Next.js 16 と組み合わせて使う
- `eslint-config-next@16` は `eslint-plugin-react-hooks@7` を使う。React Compiler 系のルール
  （`react-hooks/set-state-in-effect` 等）が加わるので、0.4 では出なかった指摘が出うる

ルールを変えるときは [`geckou/project-starter`](https://github.com/geckou/project-starter) の
`packages/eslint-config/` を直す。
