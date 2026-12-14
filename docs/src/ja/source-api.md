# ソース入力API

[English](../en/source-api.md)

ファイルやASTを入力にして織り込むAPIをまとめる。

| API | 入力 | 動作 |
| :--- | :--- | :--- |
| `include_weaved(scope, path)` と `@useasp` | ファイル。`@useasp` より後の部分を織り込む | `scope` で評価し、最後の式の値を返す |
| `asp_src(path)`／`asp_src_nr(path)` | ファイル全体 | 変換して評価する／変換後のASTを返す |
| `asp_code(expr)`／`asp_code_nr(expr)` | `Expr` | 変換して評価する／変換後のASTを返す |

`asp_` で始まる関数は、`setupasp` が登録先のModuleに作る。囲んだコードをその場で織り込む `@weave` と `@asp` は[トップレベルの織込み](weave.md)を参照する。

## `@useasp` 以降のファイルを織り込む

ファイルの途中からAdviceを織り込むには、設定の後に `@useasp` を置き、`include_weaved` で読み込む。

次の例は、一時ディレクトリに `app.jl` を作り、`include_weaved` で読み込む。文字列内の `@useasp` は、実ファイルのトップレベルに置かれる。

```julia
using AspectWeaver

app_source = raw"""
using AspectWeaver
events = Symbol[]
aspects = [Aspect(@PointcutExecutionFunction(:work),
    @AdviceBefore(jp -> :(() -> push!(events, :enter))))]
setupasp(aspects; scope=@__MODULE__)

@useasp

function work(x)
    return x + 1
end
result = work(2)
@assert result == 3
@assert events == [:enter]
result
"""
mktempdir() do dir
    path = joinpath(dir, "app.jl")
    write(path, app_source)
    scope = Module(gensym(:Application))
    value = AspectWeaver.include_weaved(scope, path)
    @assert value == 3
    @assert Base.invokelatest(getfield, scope, :events) == [:enter]
end
```

`include_weaved(scope::Module, path::AbstractString)` は、指定Moduleでファイルを評価するloader。`@useasp` より前の式は通常どおり1回ずつ評価し、後の式は各式の評価直前に1回ずつ織り込む。定義とグローバル変数は指定Moduleに置き、最後の式の値を返す。ソース位置、相対パスと例外の扱いはJuliaのincludeに従う。markerがなければ、ファイル全体を通常どおり評価する。

Introductionの[対応範囲](introductions.md)では、読込み中の定義の衝突をその式の評価前に検出する。途中でエラーになっても、それまでに評価した式の副作用は残る。

### loaderをファイルに分ける

loaderをファイルに分ける場合は、同じ内容の `app.jl` と、それを読む `loader.jl` を作る。

```julia
using AspectWeaver

app_source = raw"""
using AspectWeaver
events = Symbol[]
aspects = [Aspect(@PointcutExecutionFunction(:work),
    @AdviceBefore(jp -> :(() -> push!(events, :enter))))]
setupasp(aspects; scope=@__MODULE__)

@useasp

function work(x)
    return x + 1
end
result = work(2)
@assert result == 3
@assert events == [:enter]
result
"""

loader_source = raw"""
using AspectWeaver
scope = Module(gensym(:Application))
value = AspectWeaver.include_weaved(scope, joinpath(@__DIR__, "app.jl"))
@assert value == 3
@assert Base.invokelatest(getfield, scope, :events) == [:enter]
"""
mktempdir() do dir
    write(joinpath(dir, "app.jl"), app_source)
    loader = joinpath(dir, "loader.jl")
    write(loader, loader_source)
    Base.include(Module(gensym(:Loader)), loader)
end
```

保存したファイルを使い続ける場合は、同じ2ファイルを任意のディレクトリへ保存し、`julia --project=/path/to/AspectWeaver loader.jl` を実行する。`/path/to/AspectWeaver` はAspectWeaverのリポジトリに置き換える。

### markerと登録先の条件

`@useasp` は、読み込む元ファイルのトップレベルに単独で置く引数なしのmarker。`AspectWeaver.@useasp` とも書ける。次の条件を満たさない使い方はエラーになる。

- `include_weaved` で読み込むファイル内に置く。通常の `julia app.jl`、`include` やREPL入力では有効にならない。
- 同じファイルに1回だけ置く。関数、module、`begin` などの内側には置かない。引用した `:(@useasp)` や `quote ... end` の中はデータとして扱う。
- markerの前に、loaderへ渡したModuleを `scope` に指定して `setupasp` を完了する。例の登録は `@setupasp aspects` でも書ける。

markerでは、そのModuleの最新の成功した `setupasp` 登録を選ぶ。`toolsetname_header` を変えた登録も対象になる。選んだ登録はその読込みの末尾まで使い、途中や入れ子の読込みで別の登録を作っても切り替わらない。選んだ登録に渡したAspect配列の変更は、その後の変換へ反映される。

### 末尾から別のファイルを読む

marker以降の、引用されていないリテラルの `include("child.jl")` は、既存の前処理で子ファイルを読み込み、同じ登録で1回織り込む。各includeの相対パスは、そのファイルの親ディレクトリを基準にする。この形で読む子ファイルには `@useasp` を置けない。

パスを計算する `include(path)` や `Base.include(...)` は、この前処理の対象外であり、子ファイルへの織込みを引き継がない。子ファイルにも独立したmarkerを置く場合は、明示的に `include_weaved` を呼ぶ。各呼出しのmarkerと登録の選択は独立する。

### 読み込む式を変換する

`include_weaved(mapexpr, scope, path)` は、`Base.include(mapexpr, scope, path)` と同じく、ファイルのトップレベルの式を評価の前に `mapexpr` で変換する。`include_weaved(scope, path) do ex ... end` とも書ける。2引数の形は `include_weaved(identity, scope, path)` と同じである。次の例は、`OFFSET` を `10` に置き換えてから織り込む。

```julia
using AspectWeaver

app_source = raw"""
using AspectWeaver
events = Symbol[]
aspects = [Aspect(@PointcutExecutionFunction(:work),
    @AdviceBefore(jp -> :(() -> push!(events, :enter))))]
setupasp(aspects; scope=@__MODULE__)

@useasp

work(x) = x + OFFSET
work(2)
"""
replace_offset(ex) = ex === :OFFSET ? 10 :
    ex isa Expr ? Expr(ex.head, map(replace_offset, ex.args)...) : ex
mktempdir() do dir
    path = joinpath(dir, "app.jl")
    write(path, app_source)
    scope = Module(gensym(:Application))
    value = AspectWeaver.include_weaved(replace_offset, scope, path)
    @assert value == 12
    @assert Base.invokelatest(getfield, scope, :events) == [:enter]
end
```

- `mapexpr` は、元のファイルの普通のトップレベルの式ごとに1回、ファイルの順に呼ばれる。markerより前では変換した式を通常どおり評価し、後では変換した式を織り込んでから評価する。
- markerの `@useasp` とparserのエラーの式には呼ばない。変換の結果、リテラルの `include` で読む子ファイルの式、明示的に呼んだ別の `include_weaved` で読むファイルの式にも呼ばない。別の `include_weaved` には、その呼出しの `mapexpr` を渡す。
- 変換の結果に、引用されていない `@useasp` を含めると `ArgumentError` になる。marker以降の結果に書いたリテラルの `include("child.jl")` は、元のファイルに書いた場合と同じく子ファイルを読み込んで織り込む。
- 評価の位置は元の式の行とする。`mapexpr` の中の例外も、元の式のファイルと行を持つ `LoadError` になる。
- Introductionの衝突の検査は、markerの前と後のどちらでも変換した式で行う。`identity` 以外の `mapexpr` では、markerの位置で後の式を先読みしない。変換前の式からは変換後の定義が分からないためである。このとき、fieldを導入したstructの後に元のarityのconstructorを書くと、そのconstructorの式で衝突のエラーになる。

## ファイル全体とASTを変換する

`setupasp` が指定scopeに作る `asp_src(path)` はファイル全体を変換して登録する。`asp_src_nr(path)` は登録せずASTを返す。別の `toolsetname_header` では接頭辞を読み替える。複数文と複数moduleを受け付け、通常文とmoduleの順序を保つ。`preserve_module=true` では元moduleと改名したmoduleを元の位置に順に配置する。

次の例は、`asp_src_nr` でファイル全体をASTに変換し、そのASTを評価する。関数は登録先のModuleにあるので、Moduleから取り出して呼ぶ。

```julia
using AspectWeaver

source = """
work(x) = x + 1
work(2)
"""
mktempdir() do dir
    path = joinpath(dir, "work.jl")
    write(path, source)
    scope = Module(gensym(:WholeFile))
    events = Symbol[]
    aspects = [Aspect(@PointcutExecutionFunction(:work),
        @AdviceBefore(jp -> :(() -> push!($events, :enter))))]
    setupasp(aspects; scope = scope)
    transform = Base.invokelatest(getfield, scope, :asp_src_nr)
    output = Base.invokelatest(transform, path)
    @assert Core.eval(scope, output) == 3
    @assert events == [:enter]
end
```

ファイルを受け取るAPIは、絶対化した入力ファイルの親ディレクトリをincludeの基準とする。入れ子includeは各ファイルの親を基準とする。関数本体などトップレベルの文以外の位置にあるリテラルの `include` も、実行時ではなく変換時に、そのincludeを書いたファイルの親を基準に解決する。その子ファイルは織り込んだうえで、Juliaのincludeと同じく実行時にModuleのグローバルscopeで、子ファイルの `SOURCE_PATH` を設定して評価する。`@asp` と `@asp_nr` は呼出元ファイルを基準とし、ファイルのないREPL（`none`、`REPL[...]`）では作業ディレクトリを使う。`asp_code` と `asp_code_nr` は呼出時の作業ディレクトリを使う。

コードを受け取るAPIは、単一式、block、toplevel、moduleのASTを受け付ける。変換は入力ASTを変更せず、行番号を保持するかの設定を変えて同じASTを再利用できる。返すASTの外側は `:toplevel` であり、`Core.eval(scope, ast)` で評価できる。

### call Adviceと入力scope

登録された `asp_code`、`asp_code_nr`、`asp_src`、`asp_src_nr` は `call_scope=:fragment` を既定とし、keywordで `call_scope=:complete` を指定できる。接頭辞を変えた登録でも同じ。完全なファイルを読むAPIであっても、完全性を自動宣言しない。指定の条件と、断片で許可されるcallは[call Adviceへ渡す入力の範囲](weave.md#call-Adviceへ渡す入力の範囲)を参照。

```julia
using AspectWeaver

scope = Module(gensym(:RegisteredCall))
aspect = Aspect(@PointcutCallFunction(:identity),
    @AdviceBeforeWithArgs(jp -> :((args, info) -> 0)))
setupasp([aspect]; scope=scope)
input = quote
    function work(x)
        identity(x)
    end
    work(3)
end
transform = getfield(scope, :asp_code_nr)
output = Base.invokelatest(transform, input; call_scope=:complete)
@assert Core.eval(scope, output) == 3
```

登録マクロの `@asp` と `@asp_nr` はfragment既定で使う。`@weave` では `@weave aspects call_scope=:complete begin ... end` と指定できる。完全入力を必要とするcallが登録マクロで拒否された場合は、完全な字句プログラムをまとめて上記の関数か `weave` に渡す。

`include_weaved(scope, path; call_scope=:complete)` と `include_weaved(mapexpr, scope, path; call_scope=:complete)` は、marker以降の各トップレベルの文を完全な入力として織り込む。既定は `call_scope=:fragment` で、指定しなければ各文を断片として変換する。Juliaのincludeと同じく、各文は指定Moduleのトップレベルで評価されるため、loaderを呼んだ関数の局所変数はファイルの字句の束縛にならない。そのため、callを含む文全体（関数のsignatureと本体、代入、元のclosureの捕捉を含む）を1つの完全な字句プログラムとして解析する。

```julia
using AspectWeaver

app_source = raw"""
using AspectWeaver
seen = Any[]
aspects = [Aspect(@PointcutCallFunction(:identity),
    @AdviceBeforeWithArgs(jp -> :((refs, info) -> push!(seen, info.args))))]
setupasp(aspects; scope=@__MODULE__)

@useasp

function work(x)
    identity(x)
end
work(3)
"""
mktempdir() do dir
    path = joinpath(dir, "app.jl")
    write(path, app_source)
    scope = Module(gensym(:CompleteLoader))
    value = AspectWeaver.include_weaved(scope, path; call_scope=:complete)
    @assert value == 3
    @assert Base.invokelatest(getfield, scope, :seen) == [(3,)]
end
```

- 指定は、その文がリテラルの `include("child.jl")` で読む子ファイルの文にも適用する。明示的に呼んだ別の `include_weaved` は、その呼出しの `call_scope` に従う。
- 完全性を解析できないマクロや構文（展開しないマクロ、structの定義の中のcallなど）は、`weave` に `call_scope=:complete` を渡した場合と同じ理由で拒否する。
- `:fragment` と `:complete` 以外の値は、ファイルを読み込む前に `ArgumentError` で拒否する。markerより前の文は評価されない。
