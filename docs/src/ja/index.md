```@meta
CurrentModule = AspectWeaver
```

# AspectWeaver.jl

[English](../en/index.md)

AspectWeaverはJuliaの構文木へAdviceを織り込む。名前や構文を静的に選択し、実行前に新しいASTを作る。実行時のdispatchや型推論による選択ではない。通常callと対応するfunction executionには、`proceed` で元の処理を0回以上呼ぶAroundも使える。選択とAdvice適用の境界は[Pointcutの対応範囲](pointcuts.md#対応範囲)、Aroundの実行規則は[Advice guide](advices.md#Around)を参照。

旧名はAspectJuliaである。`using AspectJulia` を使う既存のコードは、互換パッケージ `lib/AspectJulia` でそのまま動く。導入方法と移行時の違いは[AspectJuliaからの移行](migration.md)を参照する。

## インストールと最小例

Julia 1.10以降の1.xで使える。自分のprojectで使う場合は、リポジトリのURLを指定してパッケージを追加する。

```sh
julia --project=. -e 'using Pkg; Pkg.add(url = "https://github.com/AspectJulia/AspectWeaver.jl")'
```

チェックアウトしたリポジトリの中で試す場合は、リポジトリのルートで依存を用意する。

```sh
julia --project=. -e 'using Pkg; Pkg.instantiate()'
```

`@weave` で対象コードを囲むと、呼出元のトップレベルへAdviceを織り込める。Aspect列は、マクロ展開時に利用できるグローバル変数として先に用意する。

```julia
using AspectWeaver
events = Symbol[]
aspects = [Aspect(@PointcutExecutionFunction(:work),
    @AdviceBefore(jp -> :(() -> push!(events, :enter))))]

@weave aspects begin
    function work(x)
        return x + 1
    end
end
@assert work(2) == 3
@assert events == [:enter]
```

## 基本の考え方

「どこに」処理を加えるかをPointcut、「何を」加えるかをAdviceで表し、この2つを組にしたAspectを織込みに渡す。

| 用語 | 意味 |
| :--- | :--- |
| joinpoint | Adviceを加えられる構文上の箇所。関数の呼出し、関数本体の実行、代入、参照、ループ、module・structの定義など |
| Pointcut | joinpointを選ぶ値。`@PointcutExecutionFunction(:work)` は関数 `work` の本体を選ぶ。種類は[Pointcutの種類](pointcuts.md#Pointcutの種類)にある |
| Advice | 選んだjoinpointに加える処理。前（Before）、後（After系）、置換え（Around）など、働く時点ごとにマクロがある。種類は[Adviceの種類](advices.md#Adviceの種類)にある |
| Aspect | Pointcut1つとAdviceの組。`Aspect(pointcut, advice)` で作る |
| 織込み（weave） | Aspectの列に従って構文木を変換する処理 |

Adviceは織込み時と実行時の2段階で働く。上の例の `@AdviceBefore(jp -> :(() -> push!(events, :enter)))` は、次の2つの部分からなる。

| 部分 | 例での記述 | 呼ばれる時点 | 使える情報 |
| :--- | :--- | :--- | :--- |
| generator | `jp -> 式` | 織込み時。選んだjoinpointごとに1回 | 関数名や元の式など、構文から分かる情報（`jp`） |
| コールバック | generatorが返す式 `:(() -> push!(events, :enter))` | 実行時。そのjoinpointを通るたび | 引数や戻り値など、実行時の値 |

generatorが返す式は、織り込んだコードの中に埋め込まれる。式の中の名前（上の例の `events`）は、Adviceを書いた場所ではなく、織り込んだコードを評価する場所で解決される。書き方の選択肢は[カウンターの置き場所](usage-patterns.md#カウンターの置き場所)を参照する。

織込みは構文に対して行う。対象になるのは、織込みに渡したコードの中に書かれたjoinpointだけである。別のファイルや、渡していない関数の本体にある呼出しは対象にならない。

## 織込みの入口

織込みの入口は対象のコードの与え方で選ぶ。

| 入口 | 対象 | 参照先 |
| :--- | :--- | :--- |
| `@weave aspects begin ... end` | 囲んだコード。その場で実行する | [トップレベルの織込み](weave.md) |
| `@setupasp aspects` と `@asp begin ... end` | 囲んだコード。同じ設定を複数の箇所で使う | [同じ設定を登録する](weave.md#同じ設定を-@setupasp-で登録する) |
| `@useasp` と `include_weaved` | ファイルの `@useasp` より後の部分 | [ソース入力API](source-api.md) |
| `weave(expr, aspects)` | `Expr`。実行せずに変換後のASTを返す | [ASTだけを得る](weave.md#weave-でASTだけを得る) |

同じ設定を繰り返し使う場合は、`@setupasp aspects` で呼出元Moduleにツールを登録し、別のトップレベル評価で `@asp` を使う。例、展開時評価の制約、返値と定義の扱いは[トップレベルの織込み](weave.md)を参照。

callのWithArgs／Aroundで引数が周囲の束縛を読む場合は、完全な入力を渡して `call_scope=:complete` を指定する。条件は[call Adviceへ渡す入力の範囲](weave.md#call-Adviceへ渡す入力の範囲)を参照。

ファイルの途中から織り込む場合は、設定の後に `@useasp` を置き、`AspectWeaver.include_weaved(Main, "app.jl")` で読み込む。[ファイルの実行例](source-api.md)を参照。

ASTだけを得る公開変換APIは `weave`。対象コードを実行せず、元ASTも変更しない。

```jldoctest
julia> using AspectWeaver

julia> input = :(identity(3)); output = weave(input);

julia> Core.eval(Module(:Preview), output)
3

julia> input == :(identity(3))
true
```

## 利用ガイド

初めて使う場合は、[Pointcutの選択](pointcuts.md)、[Advice](advices.md)、[目的から選ぶ利用パターン](usage-patterns.md)の順に読む。

### 対象を選び、処理を加える

| ページ | 内容 |
| :--- | :--- |
| [Pointcutの選択](pointcuts.md) | Pointcutの種類、名前の照合、条件、合成、実行時の条件、対応範囲 |
| [関数の引数条件](signatures.md) | 関数定義の引数の宣言による選択、無名関数と分解引数 |
| [属性タグ](attributes.md) | `@attr` で式に印を付け、`Tagged` で選ぶ |
| [Advice](advices.md) | Adviceの種類、generatorとコールバック、Around、Aspectの優先順位 |
| [終了時のAdvice](control-flow.md) | AfterReturning・AfterThrowing・Afterと例外の規則、AfterCompletion |
| [WithArgsを使う呼出しAdvice](calls.md) | 呼出しの引数を受け取るAdviceと引数情報の形式 |
| [参照と代入](references.md) | 参照・代入のAdviceが受け取る情報と評価順 |
| [Introduction](introductions.md) | 選んだstructへのメソッド・親型・fieldの追加 |
| [Introductionの制約と衝突判定](introduction-constraints.md) | fieldの導入とconstructorの規則、メソッドの衝突の検査 |

### 織り込んで実行する

| ページ | 内容 |
| :--- | :--- |
| [トップレベルの織込みとAST変換](weave.md) | `@weave`、`@setupasp` と `@asp`、`weave`、`call_scope` |
| [ソース入力API](source-api.md) | `@useasp` と `include_weaved`、ファイル全体の変換 |
| [設定と例外](configuration.md) | `AspConfig` の項目 |
| [PointcutとAspectをmoduleで再利用する](aspect-bundles.md) | `AspectBundle` による提供と利用 |
| [設定の確認と変更](aspect-configuration.md) | Aspectの列と設定のsnapshotの作成、絞り込み、並べ替え |
| [目的から選ぶ利用パターン](usage-patterns.md) | 記録、検査、キャッシュ、再試行、テストでの差替えなどの例 |
| [実ソースの利用手順](sample-usage.md) | 3つの構文を含む関数への織込みの例と、CSV・DataFrames・Optimのソースでの確認手順 |

### 結果を確かめる

| ページ | 内容 |
| :--- | :--- |
| [変換結果の診断](diagnostics.md) | 選択・適用の件数、未対応の構文、strictと寛容モード |
| [選択と生成コードの調査](debugging.md) | 選択の確認、変換前後の比較、選択の理由、動作の比較 |
| [印を付けた式からPointcut候補を得る](suggestions.md) | `@attr` で印を付けた式からのPointcut候補の生成と絞り込み |
| [部分対応の検査と準備済み入力の再利用](inspection.md) | 失敗した工程の調査、同じ入力の繰返し調査 |
| [CIやエディタ向けのデータに変換する](report-data.md) | 調査と診断の結果の、版番号付きの値とJSONへの変換 |

### 仕様と背景

| ページ | 内容 |
| :--- | :--- |
| [公開APIと対応表](api.md) | 入口・調査APIの一覧、PointcutとAdviceの対応表 |
| [ASTの構文対応](syntax.md) | 構文ごとのjoinpointとXML要素 |
| [AspectWeaverの仕組み](architecture.md) | 織込みの工程、選択の方法、Adviceの層 |
| [パッケージ内のmodule構成](modules.md) | `Weaving` と `Tools` の役割、必要なAPIだけの取込み |
| [対応環境と検証](compatibility.md) | 対応するJuliaの版 |
| [AspectJuliaからの移行](migration.md) | 旧名のパッケージとの違い |
| [形式検証](formal-verification.md)、[状態モデル](state-models.md) | 証明とモデル検査の範囲 |
| [AOP実装との比較](aop-comparison.md) | 他のAOP実装との機能の比較 |
| [素のJuliaとの性能比較](runtime-performance-current.md)、[織込みの性能](weave-performance.md) | 実行時と織込み時の費用 |

掲載したJulia例は `test/examples.jl` とDocumenterのdoctestで検証する。ローカルビルド手順は[開発ガイド](development.md#文書の確認)を参照。
