# 参照と代入

[English](../en/references.md)

参照のjoinpointは添字とfieldの読出し（`a[i]`、`obj.field`）、代入のjoinpointは変数・配列要素・fieldへの書込み（`x = v`、`a[i] = v`、`obj.field = v`）と更新代入（`x += v`）である。選ぶPointcutは[Pointcutの種類](pointcuts.md#Pointcutの種類)にある。WithArgs版のAdviceは、読出しでは参照情報 `refs` を、代入では `refs` と右辺の値 `value` を受け取る。

```julia
using AspectWeaver

code = quote
    seen = Any[]
    scores = [10, 20]
    scores[2] = 25
    scores[1]
    seen
end
on_read = @AdviceBeforeWithArgs(jp -> :(refs -> push!(seen, (:read, refs))))
on_write = @AdviceBeforeWithArgs(jp -> :((refs, value) -> push!(seen, (:write, refs, value))))
aspects = [
    Aspect(@PointcutReferenceArray(:scores), on_read),
    Aspect(@PointcutAssignmentArray(:scores), on_write)
]
output = weave(code, aspects)
@assert Core.eval(Module(gensym(:RefAssign)), output) == [
    (:write, ((type = :index, value = 2),), 25),
    (:read, ((type = :index, value = 1),))]
```

Adviceの種類ごとの引数は[コールバックが受け取る引数](advices.md#コールバックが受け取る引数)を参照する。このページでは、評価の順序と、分割代入などの形ごとの参照情報を説明する。

WithArgs Adviceでも、配列の全添字と参照対象を一度ずつ評価する。`A[1,2]`、`A[begin,end]`、範囲、colon、splat、`arrays[1][end]` のような連鎖参照を保持する。`begin/end` は、それが属する添字の対象に対して解決する。

読出しでは対象オブジェクトを先に保存し、添字を左から順に評価する。ただし添字にsplatがあり、`begin`・`end` を含まない場合は、Juliaと同じく添字を対象より先に評価する。

`factory().field`、`factory()[end]`、`(x + y).re`、`(a, a)[1]` のように基底が変数名でない参照は、名前のない参照のjoinpointになる。基底の式は一度だけ評価して保存し、`begin/end` もその値に対して解決する。基底の式にある呼出しなどは、通常のjoinpointとして選べる。

代入の評価順はJuliaに合わせる。`arr[idx()]=rhs()` や `o.f[i]=rhs()` のように最後が添字の代入では、右辺を先に評価し、その後で対象と添字を評価する。`arr[idx()].b=rhs()` のように計算した対象のfieldへ代入する場合は、対象 `arr[idx()]` を右辺より先に評価する。`x.b=rhs()` の `x` は右辺の後に読む。`factory()[end]=rhs()` や `o.f[end]=rhs()` のように、変数名でない対象の添字に `end` がある場合は、対象を右辺より先に評価し、添字を右辺の後に評価する。Juliaは `factory()[begin]=rhs()` の `factory()` を2回評価するが、WithArgs Adviceを付けた代入では1回だけ評価する。`s.v[i] += rhs` のようにfieldを基底とする更新代入では、Juliaは基底 `s.v` を読出しと書込みで2回読むが、その基底の参照にAdviceを付けると1回だけ読む。

更新代入では対象・添字・旧値を先に取得し、その後で右辺を評価して演算結果を書き込む。

Julia 1.10で `call_scope=:fragment` のWithArgsの更新代入は、演算子が捕捉された局所変数かを見られないため、右辺の後に演算子を読む。右辺が捕捉された局所変数の演算子を再代入すると、Juliaは右辺の前に演算子を読むので、織り込んだコードは違う関数を呼ぶ。`call_scope=:complete` で全体のプログラムを渡せば、Juliaと同じ時点で読む（[条件](weave.md#call-Adviceへ渡す入力の範囲)）。

代入・更新代入・`.=` の左辺にある `a[i]` や `a.x` は書込み先なので、参照のjoinpointにしない。添字や対象を求める式（`a[a[1]] = v` の `a[1]` など）は、通常の読出しとして参照Adviceの対象になる。

分割代入 `x, y = rhs` へのWithArgs Adviceは、右辺の値全体を `value` として受け取る。参照情報は、変数から外側へ向かう `(type=:tuple, value=位置)`／`(type=:field, value=名前)` の列になる。元の左辺へその値を代入するため、選ばなかった変数も元のとおり束縛される。

プロパティの分割代入 `(; a, b) = rhs` の各変数と、残りを集める分割代入 `x, rest... = rhs` の `rest` も、assignmentのjoinpointとして選べる。代入の対象と `local`・`global` 宣言の型注釈（`x::T = v`、`local x::T`）は、signatureの注釈と同じく構文として扱い、その中の参照や呼出しはjoinpointにしない。global scopeの `x::T = v` にWithArgs Adviceを付けても、Juliaと同じく `T` を `v` より先に評価する。local変数の宣言では `v` を先に評価する。tupleの要素など他の位置の `x::T` と更新代入は実行されるので、joinpointになる。添字のない読出し `r[]` の `index_count = 0` と違い、opt-inの指定はいらない。`pattern` を省略した `PC(:assignment)` は、tupleの分割代入 `(a, b) = rhs` の変数と同じく、これらの変数も選ぶ。参照情報はtupleの分割代入と同じく変数から外側へ向かう列で、プロパティは `(type=:property, value=名前)`、残りを集める変数は `(type=:rest, value=位置)` となる。位置は左辺のtupleの中の位置であり、`front..., z = rhs` の `front` は `(type=:rest, value=1)`、`z` は `(type=:tuple, value=2)` となる。`(x, (; c)) = rhs` の `c` は `(type=:property, value=:c)`、`(type=:tuple, value=2)` の順になる。`(u, (v, w)...) = rhs` や `(k, o.f...) = rhs` のように集めた値をさらに分割したりfieldへ代入したりする場合も、同じ規則で並べる。WithArgs Adviceは右辺を1回だけ評価し、値全体を `value` として受け取る。その後でJuliaが元の左辺へ分割して代入するため、`getproperty` と `iterate` を呼ぶ回数と順は元のコードと変わらない。`(; a::Int) = rhs` や `x, rest::Tuple... = rhs` の型注釈は、その変数だけの `type` 条件として照合する。

XMLの `ref` 属性では、プロパティを `(;%)`、残りを集める変数を `(,...%)` のように表す。`...` を対象の前に書くため、`PC(:assignment_struct)` は `(k, o.f...) = rhs` のようにfieldへ集める場合だけ一致し、`PC(:assignment_array)` はどちらにも一致しない。`(n, f().g...) = rhs` のように名前のない対象と、`_...` は選ばない。

要素に添字を含む分割代入 `a[1], c = rhs` や `i, a[i] = rhs` では、Juliaと同じく、各要素の添字を、右辺の評価と前の要素への代入が済んだ後で評価する。Adviceは代入の前に実行するので、添字の参照情報は未解決を表す `(type=:index, value=nothing)` となる。評価順は変えないため、`i, a[i] = rhs` の `a[i]` には代入後の `i` を使う。

変数だけを分割した更新代入 `(x, y) += rhs` へのWithArgs Adviceは、通常の更新代入と同じく参照情報、右辺の値 `value`、演算子 `op` を受け取る。参照情報は各変数の位置 `(type=:tuple, value=位置)` の列になる。Juliaと同じく、旧値のtuple `(x, y)` を右辺より先に読み、演算結果を各変数へ分割して代入する。

WithArgsの参照情報では、1添字の `value` はその添字、複数添字の `value` はタプルとなる。分割代入の要素の添字は前述のとおり `nothing` となる。添字式をAdvice用に再評価しない。

## 型を保持する代入情報

assignmentと更新代入では、WithArgsマクロの形式を省略すると `:typed` となり、`refs` をTupleで渡す。各要素の `(type, value)`、右辺全体の `value`、更新演算子のSymbol `op` は明示的な `:mutable` と同じ。直接の配列・field、連鎖参照、単純な変数、分割代入、変数だけを分割した更新代入に使える。最後の添字にsplatがある代入では、Juliaと同じく添字式を右辺より先に評価し、右辺の後で展開する。更新代入ではgetterとsetterで元のiteratorをそれぞれ展開し、参照情報にはgetterで解決した添字を渡す。

```julia
using AspectWeaver
seen = Any[]
before = @AdviceBeforeWithArgs :typed (jp -> :((refs, value) -> push!(seen, (refs, value))))
update = @AdviceBeforeWithArgs :typed (jp -> :((refs, value, op) -> push!(seen, (refs, value, op))))
ex = weave(:(a[1] = 3), [Aspect(@PointcutAssignmentArray(:a), before)])
a = [0]
Core.eval(@__MODULE__, ex)
@assert seen == [(((type=:index, value=1),), 3)]
```

コンテナの共有範囲は[呼出しの型保持形式](calls.md#型を保持する引数情報)と同じで、Tupleは右辺値や添字値を深くコピーしない。明示的な `:mutable` のvectorへの追加や要素置換は、代入先も型保持形式に渡す値も変えない。性能は[素のJuliaとの性能比較](runtime-performance-current.md)を参照。

対象・添字・右辺の評価途中で失敗した場合、終了時Adviceには追加情報をそれぞれ `nothing` として渡す。解決後のBefore、演算、setter、AfterReturningの失敗では解決済み情報を渡す。

要素に添字やfieldを含む分割した更新代入は、両形式とも理由付きの未対応診断となる。`factory().field = rhs` や `factory()[i] += rhs` のように名前のない基底への代入も、両形式で選択できる。基底の式は一度だけ評価する。

## 型を保持する読出し情報

referenceの読出しでも、4種のWithArgsマクロの形式を省略すると `:typed` となり、`refs` がTupleになる。BeforeとAfterは `refs`、AfterReturningは `value, refs`、AfterThrowingは `exception, refs` を受け取る。複数添字、`begin/end`、範囲、colon、splat、連鎖参照とfieldに対応する。対象と添字は可変形式と同じ順序で一度ずつ評価する。

```julia
using AspectWeaver
seen = Any[]
before = @AdviceBeforeWithArgs :typed (jp -> :(refs -> push!(seen, refs)))
running = @AdviceAfterReturningWithArgs :typed (jp -> :((value, refs) -> push!(seen, value)))
throwing = @AdviceAfterThrowingWithArgs :typed (jp -> :((exception, refs) -> push!(seen, exception)))
after = @AdviceAfterWithArgs :typed (jp -> :(refs -> push!(seen, refs)))
a = [7]
ex = weave(:(a[1]), [Aspect(@PointcutXPath("//ref[@name='a']"), before & running & throwing & after)])
@assert Core.eval(@__MODULE__, ex) == 7
@assert seen == [((type=:index, value=1),), 7, ((type=:index, value=1),)]
```

コンテナの共有範囲は代入と同じである。対象・添字や途中の連鎖参照の解決に失敗すると、終了時Adviceの `refs` は `nothing` になる。解決後のBefore、最終getter、AfterReturningの失敗では解決済み情報を渡す。

名前のない基底の参照も両形式で同じ規則に従う。`refs` には基底より外側のfieldと添字だけが入る。たとえば可変形式では、`factory()[end]` の `refs` は `[(type=:index, value=最後の添字)]` となる。

`a[1][end]` の内外を `//ref` で同時に選ぶと、内側の参照の結果が外側の参照の基底になる。外側の `refs` には内側の参照より外の部分だけが入る。連鎖全体を外側の参照1つで受け取る場合は、`//ref[not(ancestor::ref)]` のように外側の参照だけを選ぶ。
