# AspectWeaver.jl の文書

[English](README.md)

## 利用を始める

| 目的 | 参照先 |
| --- | --- |
| パッケージの使い方と基本の考え方を知る | [利用ガイド](src/ja/index.md) |
| 処理を加える箇所を選ぶ（Pointcutの種類、条件、合成） | [Pointcutの選択](src/ja/pointcuts.md) |
| 加える処理を書く（Adviceの種類、コールバックの引数、Around） | [Advice](src/ja/advices.md) |
| 織込みの入口を選ぶ（`@weave`、`@asp`、`weave`、ファイルの読込み） | [トップレベルの織込みとAST変換](src/ja/weave.md)、[ソース入力API](src/ja/source-api.md) |
| 動く例を選ぶ | [目的から選ぶ利用パターン](src/ja/usage-patterns.md) |
| 旧名のパッケージを使うコードを移行する | [AspectJuliaからの移行](src/ja/migration.md) |
| ほかの方式との違いを知る | [AOP実装との比較](src/ja/aop-comparison.md) |
| 開発環境と検証方法を確認する | [開発手順](src/ja/development.md) |

各ガイドはDocumenterのビルドにも使い、掲載するJulia例をテストから実行する。AOPの概念名は英語の `Aspect`、`Advice`、`Pointcut` で統一する。

## 仕様と調査

| 目的 | 参照先 |
| --- | --- |
| 公開APIと対応範囲を確認する | [公開APIと対応表](src/ja/api.md)、[Pointcutの対応範囲](src/ja/pointcuts.md#対応範囲)、[型導入](src/ja/introductions.md)、[診断](src/ja/diagnostics.md)、[互換性](src/ja/compatibility.md) |
| 終了時のAdviceと例外の規則を確認する | [終了時のAdvice](src/ja/control-flow.md) |
| 参照・代入のAdviceが受け取る情報を確認する | [参照と代入](src/ja/references.md) |
| `@attr` の印で対象を選ぶ | [属性タグ](src/ja/attributes.md) |
| `AspConfig` の項目を確認する | [設定と例外](src/ja/configuration.md) |
| 構文ごとのjoinpointとXML要素を確認する | [ASTの構文対応](src/ja/syntax.md)、[仕組み](src/ja/architecture.md) |
| callのWithArgs／Aroundへ渡す入力を選ぶ | [断片入力と完全スコープの使い分け](src/ja/weave.md#call-adviceへ渡す入力の範囲) |
| コアと調査APIの名前空間、既存APIとの互換性、機能を追加する場所を調べる | [パッケージ内のmodule構成](src/ja/modules.md) |
| 名前付きPointcutとAspectを別のmoduleやprojectで再利用する | [PointcutとAspectをmoduleで再利用する](src/ja/aspect-bundles.md) |
| 選ばれたjoinpoint、織込み前後のAST、選択の理由、動作の違いを調べる | [選択と生成コードの調査](src/ja/debugging.md) |
| 印を付けた式からPointcut候補を得る | [印を付けた式からPointcut候補を得る](src/ja/suggestions.md) |
| Aspectの列と設定を確認し、絞り込み、並べ替える | [設定の確認と変更](src/ja/aspect-configuration.md) |
| 調査と診断の結果をCIやエディタ向けの値にする | [CIやエディタ向けのデータに変換する](src/ja/report-data.md) |
| Introductionが拒否された理由を調べる | [Introductionの制約と衝突判定](src/ja/introduction-constraints.md) |
| 失敗した工程を含む結果を調べ、同じ入力を繰り返し調査する | [部分対応の検査と準備済み入力の再利用](src/ja/inspection.md) |
| 引数情報の型保持形式と可変形式を確認する | [WithArgs](src/ja/calls.md) |
| 無名関数の選択と分解引数を確認する | [関数の引数条件](src/ja/signatures.md) |

callの入力スコープの説明には既定の `call_scope=:fragment` で使える条件と、`call_scope=:complete` に必要な入力・対応版・再挿入の制約をまとめている。引数情報は型保持形式（`:typed`）が既定であり、互換用の可変形式は `:mutable` を明示して使う。

## 性能と実ソース

| 目的 | 参照先 |
| --- | --- |
| 追加処理の費用を調べる | [素のJuliaとの性能比較](src/ja/runtime-performance-current.md) |
| 織込みの時間・割当、読込みと初回の時間を確認する | [織込みの性能](src/ja/weave-performance.md) |
| CSV・DataFrames・Optimの実ソースで選択・織込み・返値の確認を試す | [実ソースの利用手順](src/ja/sample-usage.md) |
