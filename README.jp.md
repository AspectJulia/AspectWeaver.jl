# AspectWeaver.jl

[English](README.md)

[![Documentation][archive-badge-1-image]][archive-badge-1-link]
[![PDF][archive-badge-2-image]][archive-badge-2-link]
[![Build Status][archive-badge-3-image]][archive-badge-3-link]
[![Coverage][archive-badge-4-image]][archive-badge-4-link]

AspectWeaver（旧名：AspectJulia）は、Juliaの構文木へAdviceを織り込む開発中のアスペクト指向プログラミング（AOP）パッケージである。名前・構文・属性・XPathで処理を加える箇所を選び、選択した箇所にBefore／AfterなどのAdviceを組み込める。通常の関数呼出しと対応する関数実行には、元の処理を `proceed` で0回以上呼び出すAroundも利用でき、処理の置換や委譲を記述できる。

織込みでは、実行前に構文木を変換して新しいASTを作る。`@AdviceRewrite` のgeneratorは、選択した元の式を受け取り、置換する構文木を `Expr` として返せる。公開マクロで対象コードを囲んで織り込む方法に加え、同じ設定を繰り返し使うための `setupasp` と `@asp`、コードを実行せずに変換後のASTを得る `weave` を提供している。Adviceごとの対応範囲や入力スコープの条件は、[文書の入口](docs/README.jp.md)から確認する。

## 利用を始める

Julia 1.10以降の1.xに対応する。CIは最小系列1.10と通常リリース版をWindows／Linuxで必須検証し、先行版は参考ジョブとして扱う。LoggingはJulia付属の1.x、EzXMLは1.2以降の1.xを利用する。

callのWithArgs／Aroundには、入力スコープとJuliaのバージョンに応じた適用条件がある。評価を伴う引数の評価順には、Julia 1.10系と1.11〜1.14系が対応しており、断片入力も条件付きで利用できる。[call Adviceへ渡す入力の範囲](docs/src/ja/weave.md#call-adviceへ渡す入力の範囲)を参照する。

チェックアウトしたリポジトリで依存をインストールする。

```sh
julia --project=. -e 'using Pkg; Pkg.instantiate()'
```

同じprojectでJuliaを起動すると、公開マクロと `setupasp` を使える。

```julia
using AspectWeaver
events = Symbol[]
aspects = [Aspect(@PointcutCallFunction(:identity),
    @AdviceBefore(jp -> :(() -> push!(events, :before))))]
setupasp(aspects; scope=@__MODULE__)
@asp begin
    value = identity(3)
end
@assert value == 3
@assert events == [:before]
```

登録せずにASTだけを得る場合は `weave` を使う。

```julia
using AspectWeaver
input = :(identity(3))
output = weave(input)
@assert input == :(identity(3))
@assert Core.eval(Module(:Preview), output) == 3
```

## 他のAOP実装との比較

○：対応、△：適用範囲に制限あり、×：この形式の専用APIなし、？：未確認（未対応とは判定しない）、—：対象外。

| 実装 | 言語・環境 | 対象の選択 | `cflow`（実行中の呼出し経路） | 織込み・適用時点 | ASTの直接書換え | Before／After | Around／proceed | 型・メンバーへの追加 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| AspectWeaver | Julia | 名前・構文・属性・XPath、実行時の引数の型・値 | △ `CFlow`／`CFlowBelow`（織込み範囲内の呼出し経路） | AST変換時 | ○ generatorで `Expr` を生成・置換 | △ 対応構文に限定 | △ call・executionの `proceed`（引数の置換、Aspect単位の層） | △ メソッド・outer constructor・親型・既定値付きfield |
| [AspectJ](https://eclipse.dev/aspectj/doc/latest/devguide/ltw.html) | Java | call／execution／field、`args`・`cflow` | ○ `cflow`／`cflowbelow` | コンパイル時・後／ロード時 | × Adviceを宣言 | ○ | ○ `proceed` | ○ inter-type宣言 |
| [AspectC++](https://www.aspectc.org/doc/ac-languageref.pdf) | C++ | call／execution／変数、`cflow` | ○ `cflow`（引数に制限） | ソース変換時 | × Adviceを宣言 | ○ | ○ `tjp->proceed()` | ○ class slice |
| [Spring AOP](https://docs.spring.io/spring-framework/reference/core/aop/proxying.html) | Java / Spring | beanのmethod execution | × 未サポート | 実行時プロキシ | × プロキシで適用 | ○ | ○ `proceed` | △ interface実装の導入 |
| [PostSharp](https://doc.postsharp.net/postsharp/introduction/overview/how-it-works) | C#・VB / .NET | 属性などで対象メソッドを指定 | ？ 未確認 | ビルド時のMSIL書換え | × MSILを書換え | ○ 境界イベント | ○ `args.Proceed()` | ？ |
| [Cassette](https://julia.mit.edu/Cassette.jl/latest/contextualdispatch.html) | Julia | context・関数・引数型のdispatch | × 専用Pointcutなし | コンパイル時のIR変換 | × lowered IRを変換 | △ `prehook`／`posthook` | ○ `overdub`／`recurse` | — |

各項目の範囲と資料は[AOP実装との比較](docs/src/ja/aop-comparison.md)を参照する。

## 文書

- [文書の入口](docs/README.jp.md)
- [利用ガイドと基本の考え方](docs/src/ja/index.md)
- [Pointcutの選択](docs/src/ja/pointcuts.md)
- [Advice](docs/src/ja/advices.md)
- [AspectJuliaからの移行](docs/src/ja/migration.md)
- [目的から選ぶ利用パターン](docs/src/ja/usage-patterns.md)
- [CSV・DataFrames・Optimの実ソースで試す](docs/src/ja/sample-usage.md)
- [AOP実装との比較](docs/src/ja/aop-comparison.md)
- [素のJuliaとの性能比較](docs/src/ja/runtime-performance-current.md)
- [織込みの性能](docs/src/ja/weave-performance.md)
- [パッケージ内のmodule構成](docs/src/ja/modules.md)
- [PointcutとAspectをmoduleで再利用する](docs/src/ja/aspect-bundles.md)
- [開発と検証](docs/src/ja/development.md)
- [変更履歴](CHANGELOG.md)

[archive-badge-1-image]: https://img.shields.io/badge/docs-README-blue.svg
[archive-badge-1-link]: docs/README.jp.md
[archive-badge-2-image]: https://img.shields.io/badge/docs-PDF-blue.svg
[archive-badge-2-link]: https://github.com/AspectJulia/AspectWeaver.jl/releases/download/v1.1.0/AspectWeaver-documentation.jp.pdf
[archive-badge-3-image]: https://github.com/AspectJulia/AspectWeaver.jl/actions/workflows/CI.yml/badge.svg?branch=v1.1.0
[archive-badge-3-link]: https://github.com/AspectJulia/AspectWeaver.jl/actions/workflows/CI.yml
[archive-badge-4-image]: https://codecov.io/gh/AspectJulia/AspectWeaver.jl/branch/main/graph/badge.svg
[archive-badge-4-link]: https://codecov.io/gh/AspectJulia/AspectWeaver.jl
