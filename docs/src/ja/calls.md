# WithArgsを使う呼出しAdvice

[English](../en/calls.md)

関数の呼出し（call）に付けるWithArgs版のAdviceは、呼出しの実引数を実行時に受け取る。引数の記録や検査に使う。引数を受け取らないBeforeなどと違い、呼出し先と引数をAdviceより先に評価するので、評価順を保てる呼出しの形と入力の範囲に条件がある。このページでは、その対応範囲と、受け取る情報の形式を説明する。

```julia
using AspectWeaver

code = quote
    seen = Any[]
    pad(xs, n; fill = 0) = vcat(xs, repeat([fill], n))
    pad([1], 2; fill = 9)
    seen
end
record = @AdviceBeforeWithArgs(jp -> :((refs, info) -> push!(seen, (info.args, info.kargs))))
output = weave(code, [Aspect(@PointcutCallFunction(:pad), record)]; call_scope = :complete)
@assert Core.eval(Module(gensym(:CallArgs)), output) == [(([1], 2), (fill = 9,))]
```

コールバックは `(refs, info)` を受け取る。`info` は引数の値、`refs` は `obj.method(x)` や `fs[i](x)` のように呼出し先が参照のときの参照情報で、`pad(...)` のような名前だけの呼出しでは空になる。Adviceの種類ごとの引数は[コールバックが受け取る引数](advices.md#コールバックが受け取る引数)を参照する。

呼出し先と引数は、元の呼出しがあるスコープでJuliaの規則に従って評価する。WithArgs Adviceには評価済みの値を渡す。`info.args` は位置引数のTuple、`info.kargs` はキーワード引数のNamedTupleになる。splatは展開後の値を含む。`ccall`、`cglobal`、`llvmcall` は呼出し先と引数がlowering時の構文なので、WithArgs AdviceとAroundでは選択時に `ArgumentError` にする。`Base.ccall` や `GlobalRef(Base, :llvmcall)` のような修飾名も同じである。値を受け取らない通常のAdviceは使える。

周囲の束縛が必要な場合は、完全な入力を渡して `call_scope=:complete` を指定する。

`call_scope=:complete` では、引数の既定値の式も解析する。Juliaは既定値を本体と別のmethodで評価するので、既定値が読む・代入する・closureで参照する外側のローカル変数は、captureされた変数として扱う。位置引数の既定値からは先行の位置引数を参照でき、keyword引数の既定値からはすべての位置引数と先行のkeyword引数を参照できる。後続の引数や本体のローカル変数と同じ名前と、分解した引数の名前は、外側の変数を指す。既定値の中のclosureが引数を参照しても、本体の引数のcaptureにはならない。既定値の中の解析しない構文（内包表記、generator、`try`、マクロ呼出しなど）と、既定値に直接書いた `local`・`global` の宣言は、外側のcaptureを確定できないため、外側のcallも拒否する。戻り値の型注釈や `where` を持つsignatureも同様に拒否する。

| 呼出し形式 | 対応（[call Adviceへ渡す入力の範囲](weave.md#call-Adviceへ渡す入力の範囲)の条件を満たす場合） |
| :--- | :--- |
| `f(x)`、`f(; x)`、`f(; x=1)` | 対応 |
| 位置引数・キーワードのsplatとその混在 | 対応。展開はJuliaの呼出し規則に従う |
| `f(x::T)` | 対応。型アサーションを実行する |
| `factory()(x)` | 対応。calleeを引数より先に評価する |
| `Module.f(x)` | 対応。名前は基点の `Module` で照合し、参照情報は `.f` |
| `map(xs) do x ... end`、入れ子の呼出し | 対応 |
| `f(; :a => 1)` のように `=>` で書いたkeyword | `=>` のcallは選べるが、Adviceの適用は未対応。strictでは `ArgumentError`、非strictでは診断して飛ばす。`name=value` で書く |
| `s.fn(x; k=1)` のcallee `s.fn` への参照のAdvice | 未対応。Juliaはkeyword付きcallのcalleeを引数の後に読むため、順序を保てない。callを選ぶ |
| `fs[i](x)`、`arrays[1][end](x)` | 対応。対象と添字を一度ずつ評価し、解決した添字を参照情報に含める |
| `Ref{Int}(x)`、`Vector{T}(undef, n)` | 対応。型の適用は書いたとおりに残し、型引数を値の引数より先に一度ずつ評価する。名前は `pattern="Ref{Int}"` のように型の適用の文字列で照合する |
| `(f::T)(x)`、`(fs[i]::T)(x)` | 対応。型の表明を値の引数より先に評価して検査する。名前は基点の `f` や `fs` で照合する |
| broadcast形式へのWithArgs Advice | 未対応（[broadcastの選択とAdvice](pointcuts.md#broadcastの選択とAdvice)） |

引数式は新しいletに移動しないため、引数内の代入が参照するlocal／globalの束縛を維持する。calleeを読む時点は、Juliaのバージョン、元のcaptureと呼出し構文に従う。呼出し先と引数が確定してAdviceへ入った後は、そのAdviceが `f` を再代入しても今回の呼出し先は変えない。

`refs` は基点から外側へ向かう参照情報の列で、fieldは `(type=:field, value=:名前)`、添字は `(type=:index, value=解決した添字)` となる。複数添字とsplatの値はタプルで表す。calleeや引数の評価中に例外が発生した場合、終了時Adviceに渡す `refs` と `info` はともに `nothing` となる。

## 型を保持する引数情報

callとexecutionでは、WithArgsマクロの形式を省略すると `:typed` を使う。この形式では `info.args` がTuple、`info.kargs` がNamedTupleとなり、callの `refs` もTupleになる。添字の `value` と位置引数の並びは同じで、callのsplatは展開後の値を含む。

executionの情報は仮引数に対応する。たとえば `work(x, xs...; k=3, kwargs...)` では `info.args` の第2要素は `xs` 全体のTupleであり、余分なkeywordは `info.kargs.kwargs` にまとめて保持する。明示的な `:mutable` も同じ仮引数単位で、keywordは `info.kargs[:kwargs]` から読む。`_` や `__` のようにアンダースコアだけの名前のkeywordは、Juliaで値を読めないため `info.kargs` に入らない。そのkeywordの名前は公開のまま保つので、呼出し側は従来どおり渡せる。

```julia
using AspectWeaver
before = @AdviceBeforeWithArgs :typed (jp -> :((refs, info) -> println(info.args[1])))
after = @AdviceAfterWithArgs :typed (jp -> :((refs, info) -> println(info.kargs)))
execution = @AdviceBeforeWithArgs :typed (jp -> :(info -> println(info.args)))
```

call用の `before`／`after` を断片へ織り込む場合は、生成式の `println` も外側の束縛を参照する名前になるため、完全な入力を渡すか `GlobalRef` で束縛を明示する（[call Adviceへ渡す入力の範囲](weave.md#call-Adviceへ渡す入力の範囲)）。

同じ先頭指定は `@AdviceAfterReturningWithArgs` と `@AdviceAfterThrowingWithArgs` にも使える。generatorと実行時コールバックの引数の個数は変わらない。可変形式を使う場合は、`@AdviceBeforeWithArgs :mutable (jp -> ...)` のように `:mutable` を明示する。referenceの読出し、assignmentと更新代入の `:typed` は[参照と代入](references.md)を参照。それ以外のjoinpointへの `:typed` と、未定義の形式名は `ArgumentError` となる。

Tuple／NamedTupleの要素は評価済みの値そのもので、深いコピーは作らない。たとえば `info.args[1]` が配列なら、型保持形式でもその配列の要素変更は対象関数から見える。可変形式と型保持形式のAdviceは同じ位置で併用できる。引数の評価順、評価途中の例外に渡す `nothing`、終了時Adviceの順序は両形式で共通する。

明示的な `:mutable` では、callの引数配列は `collect` と同じ要素型・内容の新しいVectorである。Advice内でその配列や辞書の要素を置き換えても、対象には元の評価済み引数を渡す。キーワード引数のない呼出しでは、`info.kargs` は共有された読出し専用の空の `Base.ImmutableDict` で、要素を追加すると `MethodError` になる。`info.kargs` に書き込むAdviceは、`Dict(info.kargs)` で自分の辞書を作ってから書き込む。

割当や実行時間はAdvice、本体とJuliaの最適化に依存し、型保持形式でも全経路の無割当は保証しない。現在の測定は[素のJuliaとの性能比較](runtime-performance-current.md)を参照。
