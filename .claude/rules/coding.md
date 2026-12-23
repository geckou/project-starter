# テスト方針とコーディング規約

> 共通ルール（テンプレートの本文。Template Sync で派生プロジェクトにも届く）。派生で変えたいときは、ここではなく CLAUDE.md の「共通ルールの上書き」に書く（→ `.claude/rules/README.md`）。CLAUDE.md の「共通ルールの上書き」に書かれたことがあれば、そちらに従う。

## テスト方針

テストは `vitest`。ファイルは `tests/` に `<対象>.test.ts` で作成する。

| 対象 | テスト内容 | 必須度 |
|---|---|---|
| API エンドポイント | 正常系 + 認証エラーの最低2ケース | 必須 |
| Firestore / Storage ルール | 許可 / 拒否の各パターン（`yarn test:rules`） | 必須 |
| 共有ユーティリティ | 入力バリエーション | 必須 |
| Zustand Store | 状態変更の基本動作 | 推奨 |
| UI コンポーネント | テスト不要（Figma + 目視確認） | - |

## コーディング規約

インデントはスペース2つ、LF、UTF-8。シングルクォート、セミコロン省略。**フォーマット系ルールは
Prettier に委譲**（ESLint では設定しない）。複数行ブロック間は空白行を挟む（1行コードは連続可）。
略語は避け、意味が明確な命名にする（`button` ○ / `btn` ×）。

| 対象 | ケース | 例 |
|---|---|---|
| ファイル名（通常 / コンポーネント） | ケバブ / パスカル | `user-profile.ts` / `UserProfile.tsx` |
| 変数・関数 | キャメル | `userName`, `fetchData` |
| 定数 | コンスタント | `MAX_RETRY_COUNT` |
| 型名 | パスカル | `ChatRoom`, `ApiResponse` |
| CSS クラス名 | スネーク | `user_icon` |

**TypeScript**: 原則 `const`（やむを得ない場合のみ `let`）、`===` / `!==`、配列は複数形、
`type` を使う（`interface` は使わない）。

**React / Next.js**: コンポーネントは関数宣言（`function Name()`。アロー関数は使わない）+ named
export（default export は `page.tsx` / `layout.tsx` 等の規約ファイルのみ）。Server Component を
デフォルトにし、必要時のみ `'use client'`。セマンティック HTML + Tailwind CSS。アイコンは汎用なものを
`@geckou/ui-react` から取り、固有のものだけ `components/icons/`。定数は `lib/constants/`。ESLint の
ルール本体は `@geckou/eslint-config` にあり、各ワークスペースの `eslint.config.mjs` が参照する。
