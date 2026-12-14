# 関数の引数条件

[English](../en/signatures.md)

`@PointcutExecutionFunction(:f, 条件)` は、関数定義に書かれた引数の構文を照合する。実行時の値や型、メソッドのdispatchは判定しない。条件を省略するか `nothing` を渡すと引数に制約を付けず、`[]` を渡すと引数のない定義だけに一致する。

無名関数用の三つの専用マクロ（[元構文による無名関数の選択](pointcuts.md#元構文による無名関数の選択)）も、同じ条件を第1引数に取る。例えば `@PointcutExecutionArrow([AType(:Int, :x)])` は `x::Int -> ...` に一致する。

条件は引数の宣言1つにつき1つのヘルパーで書き、宣言の順に並べたVectorで渡す。ヘルパーは引数の種類と、型注釈を照合するかどうかで選ぶ。

| 引数の種類 | 型注釈を問わない | 型注釈を照合する |
| :--- | :--- | :--- |
| 位置引数 `x` | `AAny(name=nothing)` | `AType(type, name=nothing)` |
| 可変長の位置引数 `xs...` | `VAAny(name=nothing)` | `VAType(type, name=nothing)` |
| キーワード引数 `; key` | `KAAny(name)` | `KAType(type, name)` |
| 可変長のキーワード引数 `; kwargs...` | `KVAAny(name)` | `KVAType(type, name)` |

どのヘルパーも既定値の有無を求める `hasdefault` keyword（既定は `false`）を取る。`name` に `nothing` を渡すと名前を問わない。

| 条件の例 | 一致する定義 | 一致しない定義 |
| :--- | :--- | :--- |
| `[AAny(:x)]` | `f(x)` | `f(y)` |
| `[AAny()]` | `f(x::Int)` | `f(x,y)` |
| `[AType(:Int)]` | `f(x::Int)` | `f(x::Float64)` |
| `[AAny(hasdefault=true)]` | `f(x=1)` | `f(x)` |
| `[VAAny()]` | `f(xs...)` | `f(xs)` |
| `[KAAny(:key)]` | `f(; key)` | `f(key)` |
| `[KAType(:Int, :key; hasdefault=true)]` | `f(; key::Int=1)` | `f(; key::Int)` |
| `[KVAAny(:kwargs)]` | `f(; kwargs...)` | `f(; kwargs)` |

条件の個数は定義の引数宣言数と一致させる。位置引数は順序を区別し、キーワード引数は名前順に正規化する。名前・型を省略した部分はワイルドカードになるが、可変長かどうかと既定値の有無は一致を要求する。既定値そのものは比較しない。他の引数を問わずに1つのkeywordの宣言だけを求める場合は、`PC(:execution_function) & HasKeyword(:timeout)` のように条件 `HasKeyword` を使う（[keywordの宣言で絞る](pointcuts.md#keywordの宣言で絞る)）。

名前を `nothing` にしたキーワード引数の条件（`KAAny(nothing)` など）は、名前付きのキーワード引数の条件が名前を与えない宣言に当てる。名前付きの条件は同じ名前の宣言に当て、1つの宣言に2つの条件を当てない。可変長かどうか、既定値の有無、型は当てた宣言と比べ、全ての条件をこの規則で別々の宣言に当てられれば一致する。そのため `[KAAny(:x), KAAny(nothing)]` は `f(; x, y)` にも `f(; y, x)` にも一致し、`[KAAny(:z), KAAny(nothing)]` は `f(; x, y)` に一致しない。条件を書く順と宣言の名前の順は結果を変えない。

条件の名前を `nothing` にする（`AAny()` のように名前を省く）と名前を問わないが、`Symbol("")` を明示した条件は `var""` という名前で宣言した引数にだけ一致する。そのため `[AAny(Symbol(""))]` は `f(var"")` に一致し、名前のない `f(::Int)` には一致しない。キーワード引数の条件も同じである。XML索引の `arg1_name` 属性は名前のない引数にも空のStringを入れるため、名前の有無は `arg1_hasname` 属性（`'true'` か `'false'`）で表す。

型条件はSymbolまたは引用した型構文で指定できる。`AType(:(Vector{Int}))` は `x :: Vector{ Int }` に一致し、空白や表示上の括弧には依存しない。`Int` と `Int64` のような別名を実行時に解決することはない。型オブジェクトを渡すとその型の名前になるため、`AType(Int)` は `Int64` という構文を照合する。型引数を持つ型、Union、UnionAll、名前が `Tuple` になる `Tuple{}` は1つの名前で表せないため、型オブジェクトとしては受け付けず `ArgumentError` を返す。`typeof(sin)` などの関数の型と無名関数の型も、名前が `#sin` のような内部名になり、書かれた注釈とも束縛とも一致しないため、同じく `ArgumentError` を返す。`AType(:(Vector{Int}))` や `AType(:(typeof(sin)))` のように引用した構文を渡す。`RuntimeArgs` も型オブジェクトを同じ規則で扱う。

signatureで引数の宣言を囲む `@nospecialize(x)` と `@specialize(x)` は、Baseの特殊化の注釈として認識し、内側の宣言を照合する。`Base.` や `Core.` を付けた形と、`@nospecialize x` のような括弧を省いた形も同じである。そのため `[AAny(:x)]` は `f(@nospecialize(x))` に、`[AType(:Real, :z)]` は `f(@nospecialize(z::Real))` に、`[VAAny(:xs)]` は `f(@nospecialize(xs...))` に一致する。既定値は `@nospecialize(x = 1)` と `@nospecialize(x) = 1` のどちらの書き方でも既定値ありの引数となり、keyword引数の `f(; @nospecialize(k = 1))` も同じ規則で扱う。これ以外のマクロと、`@nospecialize(x, y)` のように複数の名前を書いた形は展開せず、名前のない宣言として扱う。WithArgsとAroundのexecution Adviceも注釈付きの引数を名前で受け取り、生成するメソッドは元の注釈を保つ。マクロ展開後の `Expr(:meta, :nospecialize, x)` は名前のない宣言なので、WithArgsとAroundのexecution Adviceは `ArgumentError`（非strictでは `:unsupported` の診断）になる。

```julia
using AspectWeaver
code = :(relaxed(@nospecialize(x), @nospecialize(z::Real)) = (x, z))
selected(args) = length(
    select_joinpoints(code, @PointcutExecutionFunction(:relaxed, args)).occurrences
)
@assert selected([AAny(:x), AType(:Real, :z)]) == 1
@assert selected([AAny(:y), AType(:Real, :z)]) == 0
```

型を指定するヘルパーの `hasdefault` は省略時に `false`。型付きの可変長キーワード引数には `KVAType(T, name)` を使う。どのヘルパーも共通の `ArgumentSpec` を返す。

lambdaとdoブロックの引数も同じ属性で索引化する。`(a, b=1) -> ...` の `b=1` は既定値ありの引数 `b` で、`(a; b=1) -> ...` の `b` はキーワード引数になる。`@PointcutXPath("//function[not(@name)]")` は無名関数だけを選択し、`[@argcount='1']` や `[@arg1_type='s:Int']` などの属性で絞り込める。型の属性値は型注釈の構文を文字列にしたもので、Symbolの型名には `s:` を前に付ける。そのため `x::Int` は `'s:Int'` に一致し、`'Int'` には一致しない。名前が `\`、`(`、`)`、`,` を含む場合は、その文字の前に `\` を付ける（`var"a,b"` は `'s:a\,b'`）。名前をStringで照合する場合、空のStringは無名関数にも一致する。`execution_function` で名前の条件を省いた場合や空の `NamePrefix` との違いは[`Pointcut` factory](pointcuts.md#Pointcut-factory)を参照。

```julia
using AspectWeaver
code = :(g = (x::Int) -> x)
selected(xpath) = length(select_joinpoints(code, @PointcutXPath(xpath)).occurrences)
@assert selected("//function[not(@name)][@arg1_type='s:Int']") == 1
@assert selected("//function[not(@name)][@arg1_type='Int']") == 0
```

WithArgs Adviceは `f(::Int)` のような無名の型付き引数にも対応し、`info.args` へ値を渡す。型注釈、`where`、元のメソッドのdispatchを保持し、generatorが受け取るjoinpointには元の無名引数の構文を残す。生成するメソッドは無名の引数と `_` の引数に生成名を付けるため、WithArgsとAroundでは `methods` が表示する引数名が元のメソッドと異なる。dispatchは変わらない。

## 分解引数の実行時情報

名前付き関数と無名関数の分解引数には、NoArgとWithArgsの両方のexecution Adviceを使える。WithArgsの `info.args` は位置引数の宣言ごとに1要素を持ち、分解引数の要素には渡された元のオブジェクトを保持する。分解した変数を集めたコピーは作らない。既定の `:typed` では引数情報をTuple、明示的な `:mutable` ではVectorで渡す。

```julia
using AspectWeaver
for layout in (:mutable, :typed)
    before = layout == :typed ?
        @AdviceBeforeWithArgs(:typed, jp -> :(info -> push!(seen, info.args[1] === input))) :
        @AdviceBeforeWithArgs(:mutable, jp -> :(info -> push!(seen, info.args[1] === input)))
    code = quote
        seen = Bool[]
        input = [2, 3]
        function addpair((x, y)::Vector{Int})::Int
            x + y
        end
        value = addpair(input)
        @assert value == 5
        @assert seen == [true]
    end
    output = weave(code, [Aspect(@PointcutExecutionFunction(:addpair), before)])
    Core.eval(Module(gensym(:DestructuredExample)), output)
end
```

通常の `function f(...) ... end` と短縮形 `f(...) = ...` で、入れ子のTupleパターン、引数の型注釈、既定値、可変長引数、`where`、戻り値型注釈を扱う。無名関数でも、使用するJulia版がその構文で受け付ける引数宣言を使える。匿名の `function (...)::T` はJulia本体が拒否するため、戻り値型注釈を追加する構文としては使えない。プロパティ分解 `(; a, b)` と、型注釈付きの `(; a, b)::NamedTuple` も、タプルの分解と同じ規則で扱う。

WithArgsを含む場合、既定値の評価とメソッドのdispatchを済ませた後、戻り値型の式を評価し、引数を宣言順に一度だけ分解してからBefore Adviceを実行する。分解した変数は関数内のローカル変数となる。引数評価、dispatch、既定値、戻り値型の評価、分解で失敗した場合、その関数のexecution Adviceは実行しない。戻り値型の式に書いた `return` はJuliaと同じくメソッドを抜け、Adviceも本体も実行しない。keywordを持つ関数で戻り値型の式だけが `@__FUNCTION__` を使う場合、Julia 1.13は内部のkeyword本体を返すが、織り込んだコードは元の関数を返す。本体が開始した後のreturn、finally、戻り値の型変換と終了時Adviceの規則は[制御フロー](control-flow.md)に従う。

分解した名前は、後続の位置引数やキーワード引数の既定値から参照できない。例えば `f((x,y), z=x)` の既定値 `x` は、Julia本来の規則どおり外側のスコープから解決する。Before Adviceが元の入力オブジェクトを変更しても、その時点で分解済みのローカル変数を再計算しない。

## 無名関数のexecution Advice

元構文ごとに選ぶ場合は三つの専用マクロを使える。XPathでは `//function[@syntax='do']`、`//function[@syntax='arrow']`、`//function[@syntax='anonymous-function']` とsignature属性を組み合わせられる。専用マクロとORによる選択の実行例は[基本Pointcut](pointcuts.md#元構文による無名関数の選択)を参照。

次の例は、arrow、`function (...)`、doブロックの実行時に、分解前の引数を`:typed`のWithArgs Adviceで受け取る。Adviceは関数を作った時点では実行されず、呼出しごとに実行される。

```julia
using AspectWeaver
before = @AdviceBeforeWithArgs(:typed, jp -> :(info -> push!(seen, info.args[1])))
code = quote
    seen = Any[]
    arrow = ((x, y),) -> x + y
    block = function ((x, y),)
        x * y
    end
    @assert isempty(seen)
    @assert arrow((2, 3)) == 5
    @assert block((2, 3)) == 6
    values = map([(2, 3)]) do (x, y)
        x - y
    end
    @assert values == [-1]
    @assert seen == [(2, 3), (2, 3), (2, 3)]
end
output = weave(code, [Aspect(@PointcutXPath("//function[not(@name)]"), before)])
Core.eval(Module(gensym(:AnonymousExample)), output)
```
