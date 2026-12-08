// Next.js アプリ向けのプリセット。
//
//   // apps/web/eslint.config.mjs
//   import next from '@geckou/eslint-config/next'
//
//   export default next
//
// eslint-config-next は 16 から flat config を直接配る（FlatCompat で読み込むと
// プラグインの循環参照で落ちる）。next / prettier の設定と、それが持ち込むプラグインは
// このパッケージの依存として解決するため、参照する側は eslint-config-next 等を持たなくてよい。
import js from '@eslint/js'
import nextCoreWebVitals from 'eslint-config-next/core-web-vitals'
import nextTypescript from 'eslint-config-next/typescript'
import prettier from 'eslint-config-prettier'

import { commonIgnores, sharedRules } from './rules.js'

export default [
  { ignores: [...commonIgnores, '.next/**', 'next-env.d.ts'] },
  js.configs.recommended,
  ...nextCoreWebVitals,
  ...nextTypescript,
  prettier,
  {
    rules: {
      ...sharedRules,
      'import/order': [
        'warn',
        {
          groups: [
            'builtin',
            'external',
            'internal',
            'parent',
            'sibling',
            'index',
          ],
          'newlines-between': 'always',
          alphabetize: { order: 'asc' },
        },
      ],
    },
  },
]
