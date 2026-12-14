# AOP実装との比較

[English](../en/aop-comparison.md)

AspectWeaverは、入力したJuliaの構文木（AST）から対象を選び、実行前に処理を追加・置換するAOP拡張である。選択した呼出しの記録、関数実行の監視、戻り値の加工を、対象の処理から分けて記述できる。採用を検討するときは、選べる対象と、織込みに渡すコードの範囲を先に確認する。[利用パターン](usage-patterns.md)には実行結果を確認する例をまとめた。

AOP（Aspect-Oriented Programming）では、処理を加える箇所をPointcutで選び、Adviceを適用する。次の比較は公式資料と現実装に基づく。

## 代表的なAOP実装との比較

ASTの直接書換えは、利用者のgeneratorが選択した元の式を受け取り、置換する構文木を返せる機能を指す。

○：対応、△：適用範囲に制限あり、×：この形式の専用APIなし、？：未確認（未対応とは判定しない）、—：対象外。

| 実装 | 言語・環境 | 対象の選択 | `cflow`（実行中の呼出し経路） | 織込み・適用時点 | ASTの直接書換え | Before／After | Around／proceed | 型・メンバーへの追加 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| AspectWeaver | Julia | 名前・構文・属性・XPath、実行時の引数の型・値 | △ `CFlow`／`CFlowBelow`（織込み範囲内の呼出し経路） | AST変換時 | ○ generatorで `Expr` を生成・置換 | △ 対応構文に限定 | △ call・executionの `proceed`（引数の置換、Aspect単位の層） | △ メソッド・outer constructor・親型・既定値付きfield |
| [AspectJ](https://eclipse.dev/aspectj/doc/latest/devguide/ltw.html) | Java | call／execution／field、`args`・`cflow` | ○ `cflow`／`cflowbelow` | コンパイル時・後／ロード時 | × Adviceを宣言 | ○ | ○ `proceed` | ○ inter-type宣言 |
| [AspectC++](https://www.aspectc.org/doc/ac-languageref.pdf) | C++ | call／execution／変数、`cflow` | ○ `cflow`（引数に制限） | ソース変換時 | × Adviceを宣言 | ○ | ○ `tjp->proceed()` | ○ class slice |
| [Spring AOP](https://docs.spring.io/spring-framework/reference/core/aop/proxying.html) | Java / Spring | beanのmethod execution | × 未サポート | 実行時プロキシ | × プロキシで適用 | ○ | ○ `proceed` | △ interface実装の導入 |
| [PostSharp](https://doc.postsharp.net/postsharp/introduction/overview/how-it-works) | C#・VB / .NET | 属性などで対象メソッドを指定 | ？ 未確認 | ビルド時のMSIL書換え | × MSILを書換え | ○ 境界イベント | ○ `args.Proceed()` | ？ |
| [Cassette](https://julia.mit.edu/Cassette.jl/latest/contextualdispatch.html) | Julia | context・関数・引数型のdispatch | × 専用Pointcutなし | コンパイル時のIR変換 | × lowered IRを変換 | △ `prehook`／`posthook` | ○ `overdub`／`recurse` | — |

### AspectWeaverの対応範囲

- 対象の選択：静的な引数条件と字句上の範囲でも絞れる。実行時の引数の型・値とcflowは、織り込んだcall・execution・代入・参照で[動的条件](pointcuts.md#実行時の条件)として判定する。動的条件はAST置換のAdviceにも付けられる。`propagate_tasks=true` を指定すると、cflowの状態を子Taskへ引き継ぐ（Julia 1.11以降）。[Pointcut](pointcuts.md)、[引数条件](signatures.md)
- Before／After：AspectJとAspectC++は、言語仕様で定義されたjoinpointにAdviceを適用する。AspectWeaverの対象は入力AST内の対応構文であり、融合途中のbroadcast式には適用できない。`@generated` 関数にはBeforeと終了時Adviceを使え、AroundとWithArgs形式は使えない。macro定義へのBefore／Afterは定義の評価時に働き、macroを呼ぶたびに実行するフックにはならない。callのWithArgsには入力範囲の条件がある。[構文の対応](syntax.md)、[`@generated` 関数へのAdvice](advices.md#@generated-関数へのAdvice)、[終了時のAdvice](control-flow.md)、[call Adviceへ渡す入力の範囲](weave.md#call-Adviceへ渡す入力の範囲)
- Around／proceed：AspectJとAspectC++では、Aroundから元のjoinpointへ委譲し、優先順位の低いAdviceを実行するかどうかを制御できる。AspectWeaverのAroundを使えるのは、通常のcall（do構文を含む）と関数のexecutionであり、tupleとpropertyの分解引数も扱う。`proceed(args, kwargs)` で引数を置き換えられる。Aspectごとに層を作り、高い層の `proceed` は低い層のAdviceを呼出し回数ぶん実行する。順序はAspect名と `precedence` で指定する。`@AdviceRewrite` によるAST置換には、実行時の `proceed` は渡されない。[Advice](advices.md)、[AspectJの順序規則](https://eclipse.dev/aspectj/doc/latest/progguide/semantics.html)、[AspectC++の言語参照 §7〜9](https://www.aspectc.org/doc/ac-languageref.pdf)
- 型・メンバーへの追加：AspectJのinter-type宣言とAspectC++のclass sliceは、fieldやメンバー、継承関係も扱う。AspectWeaverの `Introduction` は選択したstructに通常メソッド（位置引数の既定値とvarargsを含む）、outer constructor、親型、既定値付きfieldを追加する。fieldはinner constructorを持つstructにも追加できる。inner constructorの導入、既存DataTypeの変更、一般的なinterface導入は提供しない。[Introduction](introductions.md)

### 他の実装の補足

| 実装 | 補足と資料 |
| :--- | :--- |
| AspectJ | `this`・`target` などの動的条件もあり、順序は `declare precedence` で指定する。[言語仕様](https://eclipse.dev/aspectj/doc/latest/progguide/semantics.html)、[LTW](https://eclipse.dev/aspectj/doc/latest/devguide/ltw.html) |
| AspectC++ 2.5 | 参照・アクセスなども選べ、順序Adviceがある。実行時条件があることだけから、実行時に織込みを変更できるとは判断しない。[言語参照 §4・§6.1・§7〜9](https://www.aspectc.org/doc/ac-languageref.pdf) |
| Spring AOP | 自己呼出しはプロキシを迂回する。順序は `@Order`／`Ordered` で指定し、`@DeclareParents` でinterface実装を導入する。[Pointcut](https://docs.spring.io/spring-framework/reference/core/aop/ataspectj/pointcuts.html)、[プロキシ](https://docs.spring.io/spring-framework/reference/core/aop/proxying.html)、[Advice](https://docs.spring.io/spring-framework/reference/core/aop/ataspectj/advice.html)、[導入](https://docs.spring.io/spring-framework/reference/core/aop/ataspectj/introductions.html) |
| PostSharp | 確認したのはmethod boundaryとmethod interceptionである。`OnInvoke` から `args.Proceed()` へ委譲し、境界Adviceは `OnEntry`／`OnSuccess`／`OnException`／`OnExit` である。ほかの対象、Introduction、複数Aspectの順序規則は未確認。[仕組み](https://doc.postsharp.net/postsharp/introduction/overview/how-it-works)、[interception](https://doc.postsharp.net/postsharp/custompatterns/aspects/method-interception)、[境界Advice](https://doc.postsharp.net/postsharp/custompatterns/aspects/tutorials/method-decorator) |
| Cassette | `overdub` は `@generated` 関数であり、入力の型から変換したlowered IRを返す。`prehook`／`posthook` は呼出しの前後に実行し、呼出しの値は `overdub` の戻り値になる。[文脈によるdispatch](https://julia.mit.edu/Cassette.jl/latest/contextualdispatch.html)、[overdub](https://julia.mit.edu/Cassette.jl/latest/overdub.html) |

## AspectWeaverを使う具体的な利点

### Juliaの構文を選び、通常のコードで処理を加える

`PC` の条件を `&` と `|` で合成し、関数名、引数個数、字句上の範囲や属性で対象を絞れる。呼出しだけでなく参照・代入や定義も選べる。[Pointcut](pointcuts.md)、[構文の対応](syntax.md)、[回数を記録する例](usage-patterns.md#呼出し回数を記録する)

### ASTの生成とプログラムの実行を分けられる

`@AdviceRewrite` のgeneratorは元の式を受け取って置換する `Expr` を返すため、入力コード自体の変換も記述できる。`weave` は元ASTを変更せずに変換後のASTを返し、`select_joinpoints` と `preview_weave` で選択箇所と生成ASTを評価前に調べられる。変換時に実行される処理は[調査APIが実行する処理](debugging.md#調査APIが実行する処理)にある。[Advice](advices.md)、[実行前に確かめる例](usage-patterns.md#実行前に対象と生成ASTを確かめる)

### 実行制御と設定を段階的に組み合わせられる

Aroundで元の処理の実行回数や結果を制御し、AfterThrowing／Afterで例外時と終了時の処理を分離できる。名前付きPointcutとAspectをまとめるAspectBundleと、設定snapshotの検査・filter・並べ替えで、同じ入力に対するAspectの組合せを比べられる。[戻り値を変える例](usage-patterns.md#元の処理を実行して戻り値を変える)、[例外を記録する例](usage-patterns.md#例外を記録し、終了処理を行う)、[AspectBundle](aspect-bundles.md)、[設定の調査](aspect-configuration.md#設定の確認と変更)

## 制限の由来

| 機能・操作 | AspectWeaverの対応範囲 | 制限の分類 | Juliaでの代替手段・条件 |
| :--- | :--- | :--- | :--- |
| Around | 通常callと対応するfunction executionに限定。broadcast、代入・参照などには使えない（[対応範囲](pointcuts.md#対応範囲)） | 実装上の制限 | broadcastでは融合や評価順を保つ変換が必要。JuliaがAround相当の処理を禁止しているわけではない |
| 型・値による条件 | `RuntimeArgs`／`RuntimeIf`で実行時に判定。dispatchとsubtypeの専用Pointcutは未提供。`AType(:Int)` は定義中の型注釈の構文を照合し、AspectJの `args` のような実行時の型条件ではない | 実装と変換方式 | ASTの型注釈照合と、実行時の値・型による判定を区別する（[引数条件](signatures.md)） |
| 入力AST外のコードへの適用 | 織込みに渡したASTと読み込んだソースが対象。ロード済みコードや依存ライブラリ全体への網羅的な適用は保証しない（[ソース読込み](source-api.md)） | 変換方式の境界 | 別のコード読込み・IR変換機構まで対象にするには、別途設計と検証が必要 |
| Taskをまたぐcflow | 既定では子Taskへ状態を伝えない。`propagate_tasks=true` を指定すると、子Taskは作成時点の状態を引き継ぐ（Julia 1.11以降） | 設計選択 | 伝播はscoped valueの継承に従う。親が入口を出た後も、入口の実行中に作った子Taskでは条件が真になる |
| struct定義へのfield追加 | 既定値付きのfieldに限定。inner constructorがある場合は、すべての `new(...)` が元のfield数の引数を渡すこと。`@kwdef` とinner constructorの併用、分類できないconstructorは対象外（[Introduction](introductions.md)） | 実装上の制限 | 評価前のASTを書き換える。位置引数constructorの引数の数が増える |
| 既存DataTypeとそのインスタンスへのfield追加 | 同じ型の同一性と既存オブジェクトを保つ変更は提供しない | 言語・実行時の制約 | 定義前のAST変換や、別の型の作成と区別する |
| 具象型を継承する新しい具象型 | 提供しない | 言語仕様 | Juliaの具象型はfinalであり、ユーザー定義の型の親にはできない。抽象型や合成を使う |
| DSL再読込み時のCFlow状態共有 | 新しい状態IDを作る | 設計選択 | 複数のweaveで共有する場合は、同じ `CFlow`／`CFlowBelow` の値を再利用する |
| Adviceの状態と並行実行 | 状態の共有・解放・Task間の同期は利用側が管理する。対象ごとにAspectを生成する機構はない | 設計選択 | Adviceから参照する状態を利用側で設計する |

Juliaの型再定義はバージョンで扱いが異なる。Julia 1.12以降ではstructの再定義が可能だが、新旧の定義は別の型になる。既存の型やインスタンスの構造をその場で拡張する操作とは異なる。[型の仕様](https://docs.julialang.org/en/v1/manual/types/)と[型再定義とworld age](https://docs.julialang.org/en/v1/manual/worldage/#World-age-and-const-struct-redefinitions)を参照する。

Adviceが生成した呼出しは、同じ織込みでは再選択しない（[式の追加とAdviceの合成](advices.md#式の追加とAdviceの合成)）。性能の見方は[素のJuliaとの性能比較](runtime-performance-current.md#利用時の判断)を参照する。

## 資料と検証範囲

外部実装はリンクした公式仕様・公式repository・著者論文の記述を確認した。AspectC++は言語参照2.5（2026-01-16）、版の固定されないWeb資料は参照時点の内容を対象とする。外部実装を実行して互換性を検証した結果ではない。

AspectWeaverは公開APIと実装・テスト定義を照合した。具体的な例と測定の範囲は[利用パターン](usage-patterns.md)と[現在の性能報告](runtime-performance-current.md)を参照する。
