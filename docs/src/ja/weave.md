# トップレベルの織込みとAST変換

[English](../en/weave.md)

織込みの入口は対象のコードの与え方と結果の扱いで選ぶ。

| 入口 | 対象 | 結果 |
| :--- | :--- | :--- |
| `@weave aspects begin ... end` | 囲んだコード | その場で実行し、最後の式の値を返す |
| `@setupasp aspects` の後の `@asp begin ... end` | 囲んだコード | その場で実行する。Aspect列と設定は登録したものを使う |
| `weave(expr, aspects)` | `Expr` | 変換後のASTを返す。実行しない |
| `include_weaved(scope, path)` | ファイルの `@useasp` より後の部分 | `scope` で評価する（[ソース入力API](source-api.md)） |
| `asp_code(expr)`、`asp_src(path)` | `Expr`、ファイル全体 | 登録した設定で変換して評価する。`asp_code_nr`・`asp_src_nr` はASTを返す（[ファイル全体とASTを変換する](source-api.md#ファイル全体とASTを変換する)） |

1か所だけ織り込むなら `@weave`、同じAspect列を複数の箇所で使うなら `@setupasp` と `@asp`、変換結果を調べたり自分で評価したりするなら `weave` を使う。

## `@weave` で囲んだコードを実行する

関数定義や代入を呼出元のトップレベルに置くには、対象を `@weave aspects begin ... end` で囲む。次の例では、`work` の実行前にAdviceを呼び、結果を `result` に保存する。

```julia
using AspectWeaver
events = Symbol[]
aspects = [Aspect(@PointcutExecutionFunction(:work),
    @AdviceBefore(jp -> :(() -> push!(events, :enter))))]

@weave aspects begin
    function work(x)
        return x + 1
    end
    result = work(2)
    result
end

@assert result == 3
@assert events == [:enter]
@assert work(4) == 5
```

`work` と `result` は呼出元のModuleに定義される。囲んだコードのために別Moduleやローカルスコープを作らず、最後の式の値を返す。macroの結果は1つのblockとして評価されるので、本体の直下に `local` 宣言があるとその範囲は本体全体になる。本体の中のliteral `include` は、macroが最上位か関数本体かを知れないため、その場に展開せず、`include` と同じく実行時にModuleのglobal scopeで評価する。子ファイルは展開時に織り込む。トップレベルで合法な `using`、`import`、`export`、`const`、`struct`、`macro` の宣言も置ける。`return` は、その場所でのJulia本来の挙動に従い、マクロが新たな関数の戻り先を作ることはない。織込みの対象は、明示的に囲んだコードに限る。

### Aspectと設定を先に用意する

`@weave` はマクロ展開時にAspect列とオプションを読み取る。これらの式は、書いた順に各1回、呼出元Moduleのグローバル環境で評価する。その時点で利用可能な値を使い、関数のローカル変数や、囲んだコードの実行で初めて作る変数は渡せない。プログラム本体は変換後のコードとして実行する。Adviceのgeneratorは変換中に呼び出すため、その副作用にも注意する。

オプションはAspect列と本体の間に `name=value` として指定する。

```julia
using AspectWeaver
events = Symbol[]
aspects = [Aspect(@PointcutExecutionFunction(:work),
    @AdviceBefore(jp -> :(() -> push!(events, :enter))))]

work(x) = x + 1

@weave aspects config=AspConfig(preserve_linenumbernodes=true) begin
    work(2)
end
```

指定できる名前は `config`、`dir`、`sym_prefix`、`strict`、`diagnostics`、`precedence`、`introductions`、`call_scope` の8つで、意味は[`weave` のkeyword](#weave-でASTだけを得る)と同じである。ほかの名前は `ArgumentError` になる。`expect_matches` と `max_output_nodes` は `@weave` では指定できず、`weave` と `preview_weave` で使う。設定の既定値は `weave` と同じで、`preserve_linenumbernodes=false` となる。`dir` は呼出元ファイルの親ディレクトリ、ファイルのないREPLでは作業ディレクトリを使う。引用されていないリテラルの `include("path.jl")` は、この基準で変換中に読み込む。`call_scope=:complete` は本体が完全なプログラムであることを前提にするため、関数本体など最上位でない位置では指定しない。

## 同じ設定を `@setupasp` で登録する

複数の領域で同じ設定を使う場合は、呼出元Moduleにツールを登録する。次の各例は単独で実行でき、後の例では登録と `@asp` を別々のトップレベル評価として実行する。

```julia
using AspectWeaver
events = Symbol[]
aspects = [Aspect(@PointcutExecutionFunction(:work),
    @AdviceBefore(jp -> :(() -> push!(events, :enter))))]

@setupasp aspects config=AspConfig()
```

```julia
using AspectWeaver
events = Symbol[]
aspects = [Aspect(@PointcutExecutionFunction(:work),
    @AdviceBefore(jp -> :(() -> push!(events, :enter))))]

@setupasp aspects config=AspConfig()

@asp begin
    function work(x)
        return x + 1
    end
end
@assert work(2) == 3
```

関数の形は `setupasp(aspects; config=AspConfig(), scope=Main, sym_prefix=gensym(), precedence=[], introductions=[])` である。`scope` に、変換用の関数（`asp_code`・`asp_src`・`asp_code_nr`・`asp_src_nr`）とマクロ（`@asp`・`@asp_nr`）を登録する。名前の接頭辞 `asp` は `AspConfig` の `toolsetname_header` で変えられる。登録できるかを事前に調べるには `check_registration` を使う（[公開APIと対応表](api.md#変換の入口)）。

`@setupasp` は実行時に `setupasp(...; scope=呼出元Module)` を呼ぶ補助マクロで、`config`、`sym_prefix`、`precedence`、`introductions` を指定できる。`scope` の明示指定は受け付けない。登録と `@asp` を同じ外側の `begin ... end` にまとめると、登録の実行より先に `@asp` が展開されるため、初回の登録には使えない。REPLでも、登録を実行してから次の入力で `@asp` を使う。

既存の `setupasp(aspects; scope=@__MODULE__)` と、その後の `@asp begin ... end` でもトップレベルのコードを扱える。`@asp` と `@asp_nr` は本体を `@weave` と同じ規則で変換する（本体直下の `local` の範囲、literal `include` の実行時評価）。`setupasp` の `scope` 既定値は `Main` なので、別Moduleで使う場合は登録先を指定する。`@setupasp` はこの指定を補い、`@weave` はツールの事前登録を省く。

ファイル内の設定に続けて末尾を織り込む場合は、`@useasp` を置いて `include_weaved` で読み込む。[ファイルの実行例とscopeの条件](source-api.md)を参照。

## `weave` でASTだけを得る

変換前後と選択箇所を一緒に調べる場合は[選択と生成コードの調査](debugging.md)の `preview_weave` を使う。保存済みの生成ASTは `render_preview` で表示できる。

`weave(expr, aspects=Aspect[]; ...)` は新しいASTを返す。keywordは次のとおりである。

| keyword | 既定値 | 内容 |
| :--- | :--- | :--- |
| `config` | `AspConfig()` | 織込みの設定（[設定と例外](configuration.md)） |
| `dir` | `pwd()` | リテラルの `include("path.jl")` を読むときの基準のディレクトリ |
| `strict` | `config.strict`（`true`） | 未対応の構文へのAdviceを `ArgumentError` にするか（[変換結果の診断](diagnostics.md)） |
| `diagnostics` | `nothing` | `WeaveDiagnostic[]` を渡すと、選択と適用の結果を追記する |
| `precedence` | 制約なし | Aspectの優先順位の制約（[Aspectの優先順位](advices.md#Aspectの優先順位)） |
| `introductions` | なし | structに宣言を加える `Introduction` の列（[Introduction](introductions.md)） |
| `call_scope` | `:fragment` | callのWithArgsとAroundに渡す入力の範囲（[call Adviceへ渡す入力の範囲](#call-Adviceへ渡す入力の範囲)） |
| `expect_matches` | `nothing` | 名前付きAspectごとの選択件数の宣言（[選択件数の契約](diagnostics.md#選択件数の契約)） |
| `max_output_nodes` | `nothing` | 生成コードの大きさの上限（[出力の大きさの上限](diagnostics.md#出力の大きさの上限)） |
| `sym_prefix` | 呼出しごとの `gensym` | 生成コードの一時変数の名前に付ける接頭辞。通常は指定しない |
| `preserve_source` | `false` | `true` では、設定によらず出力に入力の行番号を残す |

入力は変更せず、対象プログラム、生成されたAdviceコールバック、関数定義、module定義を実行・登録しない。返されたASTは呼出側が `Core.eval(scope, ast)` で評価できる。[優先順位の制約](advices.md#Aspectの優先順位)はgeneratorの呼出し前に検証する。

変換中にはAdviceのgeneratorを呼び出す。generator自身の副作用は利用者が管理する。前処理として、引用されていない `include("literal/path.jl")` を `dir` を基準に読み込み、`@attr` を内部メタデータへ変換する。トップレベルの文以外の位置（関数本体、`let`、`try`、`if`、closure、`=` の右辺）にあるリテラルの `include` は、子ファイルを織り込んだうえで、Juliaのincludeと同じく実行時にModuleのグローバルscopeで、子ファイルの `SOURCE_PATH` を設定して評価する。その相対パスは、Juliaのincludeと違い、実行時ではなく変換時に同じ基準で解決する。その場に展開した子ファイルが空のときは、`include` の値である `nothing` の文を残す。空のAspect列でも前処理は行う。引用されたコード内のincludeやマクロは展開しない。調査用APIとの違いは[調査APIが実行する処理](debugging.md#調査APIが実行する処理)を参照。`setupasp` で登録したツールも同じ変換を使い、`*_nr` はASTを返す。

```julia
using AspectWeaver
input = :(identity(3))
output = weave(input)
@assert Core.eval(Module(:Preview), output) == 3
```

## call Adviceへ渡す入力の範囲

WithArgs付きAdviceやAroundなど、呼出しの対象と引数を先に確定するAdviceでは、元のcalleeの評価順を保存する必要がある。`call_scope` は、その判断に使える入力の範囲を指定する。既定値は `:fragment`。選択だけを行うAPIや、この確定処理を使わないAdviceには完全入力の宣言は要らない。

| 入力 | 扱い |
| :--- | :--- |
| `:fragment` で引数が評価を伴わないリテラル | 許可。数値、文字列、引用値や、それらだけのtupleなどが該当する |
| `:fragment` でcallee自体が呼出し・添字・プロパティ式・型の適用 `T{...}`・型の表明 `x::T` | 対応ランタイムでは、引数より先に対象を値として確定できるため許可 |
| `:fragment` でsymbolや `GlobalRef` のcalleeに評価を伴い得る引数を渡す | 周囲の束縛・captureが不明なので、対象のcall Adviceを診断付きで拒否 |
| `:complete` | 必要な入力内の束縛・代入・captureを解析し、対応する構文の評価順を保存する。global scopeでは、`local` を宣言するトップレベルの文の中も含めて、`try`・generator・内包表記の中の呼出しを拒否する |

表の許可条件を満たす場合も、生成Adviceによるcaptureの監査を行う。断片では、generatorも未知の外側のローカル束縛に依存しない必要がある。通常の引数宣言、リテラル、引数を使う式、明示したローカル一時変数などを使い、外部のhelperは `GlobalRef` で束縛を特定する。たとえばリテラル引数の断片でも、生成Adviceが裸の名前で `push!(events, ...)` を参照すれば、その名前が未提示の外側のローカル変数をcaptureする可能性があるため拒否される。完全入力を渡すか、helperと保存先の束縛を明示する。

この検査では裸の `nothing` も未束縛の名前として扱う。何もしないBeforeコールバックには、次の例のように `0` を返す式を使える。Aroundなら、自分の引数だけを参照する `p -> p()` がこの条件を満たす。型付き引数やデフォルト引数を持つgeneratorなど、確認できない構文は断片では拒否される。

未束縛の名前で拒否するとき、エラーの文言は最初の名前と回避の方法を示す。generatorの中で `:((args, info) -> $nothing)` のように値を補間すると、生成コードには名前ではなく値が入るので、この検査を通る。周囲の束縛を含む完全な入力を渡せる場合は、`call_scope=:complete` も使える。

次の例は、引数の `3` が評価を伴わないため、断片のまま織り込める。

```julia
using AspectWeaver

aspect = Aspect(@PointcutCallFunction(:identity),
    @AdviceBeforeWithArgs(jp -> :((args, info) -> 0)))
output = weave(:(identity(3)), [aspect])
@assert Core.eval(Module(gensym(:LiteralCall)), output) == 3
```

一方、引数がローカル変数を読む場合は、その呼出しを含む完全な字句プログラムを渡す。次の例はトップレベルを根とし、関数の引数と本体を同じ入力に含めている。

```julia
using AspectWeaver

aspect = Aspect(@PointcutCallFunction(:identity),
    @AdviceBeforeWithArgs(jp -> :((args, info) -> 0)))
input = quote
    function work(x)
        identity(x)
    end
    work(3)
end
output = weave(input, [aspect]; call_scope=:complete)
@assert Core.eval(Module(gensym(:CompleteCall)), output) == 3
```

`call_scope=:complete` は、呼出側が「トップレベルを根とする、展開済みの完全な外側の字句プログラムを渡した」と宣言する指定である。外側のローカル束縛、代入、元のclosureによるcaptureを含める。関数全体を渡したという外形だけでは十分でない。`:complete` でも、次の場合は対象のcallを拒否するか、保証の対象外となる。

- 未展開のマクロや束縛を変える `eval` などにより、評価順の保存に必要なscope情報を確認できない場合は、対象のcallを拒否する。
- 解析できない子scopeや、型付きsignatureの内部に隠れた参照のために、外側のローカル変数のcaptureを確定できない場合は、影響する外側のcallも拒否する。引数の既定値の式は解析する（[既定値の規則](calls.md)）。
- `struct` の定義の本体（内部constructorを含む）の中のcallは、本体のscopeを解析しないため拒否する。トップレベルやmoduleの直下の `struct` の定義は、型の名前のglobalな束縛を作るだけなので、定義の外のcallの解析を妨げない。`let` などのローカルscopeの中の `struct` の定義は、そのscopeと外側のローカルscopeのcallも拒否する。
- 返されたASTを新しい外側の関数・closureへ挿入したり、外側のcaptureを後から追加したりする使い方は保証の対象外とする。

未展開のマクロなどでscopeを解析できずに拒否するとき、エラーの文言（`strict=false` では診断の文言）は、解析を止めた最初の構文の種類と名前を示し、位置が分かればfile:lineも加える。たとえば `(first: macro call Threads.@spawn at script.jl:3)` となる。囲むscopeの1か所の構文がそのscope全体の解析を止めるので、その構文と関係のない名前を読むcallも拒否される。回避するには、`macroexpand(Main, input)` などで展開した式を渡すか、その構文を外す。マクロ以外の構文では、構文を外すか、callをそのscopeの外へ移す。`struct` の定義の本体の中のcallの文言は、上の `struct` の項目の理由を示す。

評価を伴う引数の評価順に対応するランタイムはJulia 1.10系と1.11〜1.14系。calleeを読む時点は束縛や呼出し構文に依存し、keyword・splatも元のJuliaの構文に従う。未確認のランタイムや対応外の構文へ推測で適用しない。Julia 1.10で更新代入の演算子を読む時点の、`:fragment` の制限は[参照と代入](references.md)を参照。拒否時の確認方法と回避策は[診断](diagnostics.md#callの評価順を確定できない場合)を参照。
