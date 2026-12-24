# CLAUDE.md

このプロジェクトの Claude Code 向け設定。

> **このリポジトリ（`geckou/project-starter`）はテンプレート本体**で、ここから scaffold したものを
> 「派生プロジェクト」と呼ぶ。本体の保守にしか要らない話は `.claude/docs/` と `packages/README.md` に置く。
> 共通ルールのうち、節の頭に **［派生専用］** とあるものは、テンプレート本体では使わない。
>
> **このファイルには、プロジェクトごとに違う情報だけを書く。** 進め方・自律性の境界・完了条件・PR とマージ・
> テスト方針・コーディング規約・ブランチ運用・フックとスキルなどの共通ルールは **`.claude/rules/`** にあり、
> Claude Code がセッションの開始時に自動で読み込む（Template Sync で派生プロジェクトにも届く。CLAUDE.md は
> 同期の対象外）。共通ルールの一覧と、派生で変えるときの書き方は `.claude/rules/README.md`。

## プロジェクト概要

Turborepo モノレポ。Next.js 16 (Web) + Expo 52 (Mobile) + Firebase Cloud Functions。
共有コードは `packages/shared` に集約。このテンプレートは2つの層でできている。

- **第0層（制約層）** — `.claude/hooks/`、`.claude/rules/` の共通ルール、プロセス系スキル、
  commitlint・ESLint 共通ルール・Prettier。**スタックに依存しない。** AI と人間に規約を機械的に
  強制するのが役割で、**スタックから独立に保つ**のが設計方針。スタック依存の値はフック本体に
  直書きせず `.claude/hooks/config.sh` に集める
- **スタック層** — Turborepo 構成・Firebase・課金。参照実装であり、案件によって差し替わる

共有できる実装は npm パッケージとして外部リポジトリへ切り出している（`@geckou/billing` は
[`geckou/kit`](https://github.com/geckou/kit)、`@geckou/ui-*` は [`geckou/ui`](https://github.com/geckou/ui)）。
第0層の設定も `packages/*-config` として npm へ公開し、各プロジェクトは参照 1 行だけを持つ（→ `packages/README.md`）。

## スタック層の構成（層マニフェスト）

```
core              LP が作れる最小構成（Next.js + Hosting + CI/deploy + 環境切替）
 └ firebase       Auth + Firestore + Storage + rules + emulator + Admin SDK
      └ functions apps/functions（API・トリガー・スケジュール実行の器）
           ├ mobile   Expo（iOS / Android）
           └ billing  Stripe / RevenueCat の配線
```

どの層に何が属するかは **`layers.json`（層マニフェスト）が正**。**ファイルを追加・移動・削除したら
`layers.json` も更新する** — 実態と乖離した瞬間に嘘になるが、型チェックにもテストにも引っかからない
（CI が検出する）。1つのファイルに複数の層が混ざる場合はコメントのマーカーで囲み、`blocks` にも登録する
（→ `.claude/docs/layers.md`）。API の置き場所は全構成で `apps/functions` に統一し、functions 層を
持たない構成は API を持たない（「API Routes で代用する」は選ばない）。

## プロダクトの目的（北極星）

> ⚠️ scaffold 後、`planning.md` の「一言で言うと」「目的・ゴール」から転記する。企画書側を更新したらここも更新する。

**<XXX に困っている YYY が、ZZZ するための、Web/Mobile アプリ>** ／ 北極星指標（KPI）: <1行で記入>
実装の判断に迷ったら「この作業は上記の目的に資するか」に立ち返る。

## プロジェクトドキュメント

プロダクトの「何を作るか」「どう作るか」は `.claude/docs/` で管理する。実装時はまずこれらを読み、
全体像を把握してから作業を始めること。**技術仕様は `spec.md`、進捗・タスク状態は `roadmap.md` の
機能ステータス表を正とする。** 企画書（`planning.md`）は背景・ターゲット・優先度の参考。
ユーザー確認待ちの判断は `questions.md`（任せた作業では `agent-question` ラベルの Issue。→ `.claude/rules/workflow.md`「自律性の境界」）。一覧は `.claude/rules/tooling.md`「詳細リファレンス」。

Figma: `<Figma URL>`（⚠️ scaffold 後に実際の URL へ置換。未使用なら行ごと削除）

## 共通ルールの上書き

`.claude/rules/` の共通ルールと違う方針をとるときだけ、ここに書く。**ここに書いたことは、共通ルールより
優先する**（共通ルールのファイルを直接書き換えると、次の Template Sync で戻る）。書くときは、どのファイルの
どの節を変えるかを明記する。

（なし）
