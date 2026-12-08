/**
 * 関数を配る環境。
 *
 * 全環境の関数は 1 つの Firebase プロジェクトに同居する。環境別の関数（api）は
 * 環境ごとに 1 つずつ作り（index.ts の develop / staging グループと production の名前）、
 * それぞれが自分の環境の設定（シークレット等）を読む
 * （→ .claude/docs/git-workflow.md「Functions は環境別と全環境共通に分けて配る」）
 */
export type FunctionEnvironment = 'develop' | 'staging' | 'production'
