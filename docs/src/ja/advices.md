# Advice

[English](../en/advices.md)

AdviceはPointcutで選んだjoinpointに加える処理である。このページの前半では、Adviceの種類、書き方、コールバックが受け取る引数、Aspectの作り方を説明する。後半では、Around、`@generated` 関数、式の追加、優先順位の詳しい規則を示す。joinpointの選び方は[Pointcutの選択](pointcuts.md)を参照する。

## Adviceの種類

Adviceは働く時点ごとのマクロで作る。

| マクロ | 働く時点 | 主な用途 |
| :--- | :--- | :--- |
| `@AdviceBefore` | 対象の処理を始める前 | 記録、事前条件の検査 |
| `@AdviceAfterReturning` | 対象の処理が正常に終わった後。結果の値を受け取る | 戻り値の記録と検査 |
| `@AdviceAfterThrowing` | 対象の処理が例外を送出したとき。例外を受け取る | 例外の記録 |
| `@AdviceAfter` | 正常終了と例外のどちらでも、対象の処理が終わったとき | 後始末 |
| `@AdviceAfterCompletion` | 上の終了時Adviceまで処理した後。層の最終状態を受け取る | 結果の一括確認（[層の最終状態を受け取る](control-flow.md#層の最終状態を受け取る)） |
| `@AdviceAround` | 対象の処理の代わりに実行する。`proceed` で元の処理を呼ぶ | 戻り値の変更、キャッシュ、再試行、差替え（[Around](#Around)） |
| `@AdviceRewrite` | 織込み時に、選んだ式を別の式に置き換える | 構文の変換（[式を置き換える](#式を置き換える)） |
| `@AdviceAppendFront`／`@AdviceAppendBack` | 織込み時に、選んだ式の前／後に式を加える | 式の挿入（[式の追加とAdviceの合成](#式の追加とAdviceの合成)） |
| `@AdviceNothing` | 何も加えない | 選択件数だけの確認 |

Before、AfterReturning、AfterThrowing、After、Aroundには、実行時の引数などを受け取る `WithArgs` 版（`@AdviceBeforeWithArgs` など）がある。各マクロには `@ADBefore` のような短縮名もある（[Pointcut factory](pointcuts.md#Pointcut-factory)の表と同じ形）。

使えるAdviceは選んだ構文で決まる。

| 選んだ構文 | 使えるAdvice |
| :--- | :--- |
| 関数の呼出し（call）、関数本体の実行（execution） | すべて。broadcastの呼出しにはWithArgs版とAroundを使えない |
| 代入、更新代入、参照 | Before、終了時Advice、それらのWithArgs版、Rewrite、Append。Aroundは使えない |
| for、generator | Before、終了時Advice、Rewrite、Append |
| struct | Before、終了時Advice、Rewrite、Append |
| module | Before、Rewrite、Append |

構文ごとの制約は[Pointcutの対応範囲](pointcuts.md#対応範囲)と[適用対象と未対応の構文](#適用対象と未対応の構文)にある。

## generatorとコールバック

Adviceマクロの引数はgeneratorと呼ぶ関数である。generatorは織込み時に、選んだjoinpointごとに1回呼ばれる。joinpointの情報 `jp` を受け取り、実行時に呼ぶ関数（コールバック）を表す `Expr` を返す。コールバックは、織り込んだコードがそのjoinpointを通るたびに呼ばれる。

次の例は関数 `divide` の本体に4種類のAdviceを付ける。種類の異なるAdviceは `&` で1つにまとめる。

```julia
using AspectWeaver

code = quote
    events = Any[]
    function divide(x, y)
        y == 0 && error("division by zero")
        x / y
    end
    divide(6, 3)
    try
        divide(1, 0)
    catch
    end
    events
end
advice = @AdviceBefore(jp -> :(() -> push!(events, :before))) &
    @AdviceAfterReturning(jp -> :(value -> push!(events, (:returned, value)))) &
    @AdviceAfterThrowing(jp -> :(err -> push!(events, (:threw, typeof(err))))) &
    @AdviceAfter(jp -> :(() -> push!(events, :after)))
output = weave(code, [Aspect(@PointcutExecutionFunction(:divide), advice)])
@assert Core.eval(Module(gensym(:AdviceKinds)), output) == [
    :before, (:returned, 2.0), :after,
    :before, (:threw, ErrorException), :after]
```

AfterThrowingは例外を止めない。コールバックが正常に終わると、同じ例外を呼出元へ送出し直す。例外が起きたときの経路は[終了時のAdvice](control-flow.md)を参照する。

generatorの中では、`jp` から得た情報を式に埋め込める。次の例は選んだ呼出しの名前を織込み時に文字列にし、コールバックに埋め込む。

```julia
using AspectWeaver

code = quote
    log = String[]
    load(x) = x
    save(x) = x
    save(load(1))
    log
end
trace = @AdviceBefore(jp -> begin
    label = string("call ", jp.name)   # 織込み時に、選んだ呼出しごとに1回評価する
    :(() -> push!(log, $label))        # 実行時に、その呼出しを通るたびに呼ぶ
end)
pc = @PointcutCallFunction(:load) | @PointcutCallFunction(:save)
output = weave(code, [Aspect(pc, trace)])
@assert Core.eval(Module(gensym(:Generator)), output) == ["call save", "call load"]
```

`save(load(1))` では、外側の `save` の呼出しのBeforeが先に働き、その後で引数の `load(1)` を評価する。

コールバックの式に書いた名前（上の例の `log`）は、織り込んだコードを評価する場所で解決される。Adviceを書いた側の値を使う場合は、`$` で式に埋め込む。使い分けは[カウンターの置き場所](usage-patterns.md#カウンターの置き場所)を参照する。

## コールバックが受け取る引数

引数情報を受け取らないAdviceのコールバックは、次の引数を取る。

| Advice | コールバックの形 | 受け取る値 |
| :--- | :--- | :--- |
| Before、After | `() -> ...` | なし |
| AfterReturning | `value -> ...` | 対象の処理の結果。callは呼出しの値、executionは戻り値、代入は代入した値、forとstructは `nothing` |
| AfterThrowing | `exception -> ...` | 送出された例外 |
| AfterCompletion | `event -> ...` | `Returned`・`Threw`・`Transferred` のいずれか |
| Around | `proceed -> ...` | 元の処理を呼ぶ `proceed` |

コールバックの返り値は使わない。例外はAroundで、返り値がそのjoinpointの結果になる。

`WithArgs` 版のコールバックは、上の引数の後に、joinpointの実行時の情報を受け取る。追加で受け取る引数は選んだ構文で決まる。

| 選んだ構文 | Before、After | AfterReturning | AfterThrowing | Around |
| :--- | :--- | :--- | :--- | :--- |
| call | `(refs, info)` | `(value, refs, info)` | `(exception, refs, info)` | `(proceed, refs, info)` |
| execution | `info` | `(value, info)` | `(exception, info)` | `(proceed, info)` |
| 参照 | `refs` | `(value, refs)` | `(exception, refs)` | 対象外 |
| 代入 | `(refs, value)` | `(result, refs, value)` | `(exception, refs, value)` | 対象外 |
| 更新代入 | `(refs, value, op)` | `(result, refs, value, op)` | `(exception, refs, value, op)` | 対象外 |

| 引数 | 内容 |
| :--- | :--- |
| `info` | 引数の値。`info.args` は位置引数のTuple、`info.kargs` はキーワード引数のNamedTuple |
| `refs` | 基点の変数から外側へ向かう参照の列。`a[1]` なら `((type=:index, value=1),)`、`obj.x` なら `((type=:field, value=:x),)`、`f(1)` のように参照のない呼出しでは空 |
| `value` | 代入の右辺の値 |
| `op` | 更新代入の演算子のSymbol。`x += 1` なら `:+` |
| `result` | 代入した後の値 |

次の例は、同じ関数の呼出しと本体の実行のそれぞれにWithArgs版のAdviceを付ける。

```julia
using AspectWeaver

code = quote
    seen = Any[]
    scale(x; factor = 2) = x * factor
    scale(3; factor = 10)
    seen
end
on_call = @AdviceBeforeWithArgs(jp -> :((refs, info) -> push!(seen, (:call, info.args, info.kargs))))
on_execution = @AdviceAfterReturningWithArgs(jp -> :((value, info) -> push!(seen, (:execution, value, info.args))))
aspects = [
    Aspect(@PointcutCallFunction(:scale), on_call),
    Aspect(@PointcutExecutionFunction(:scale), on_execution)
]
output = weave(code, aspects; call_scope = :complete)
@assert Core.eval(Module(gensym(:WithArgs)), output) == [
    (:call, (3,), (factor = 10,)),
    (:execution, 30, (3,))]
```

callへのWithArgs版とAroundは、呼出し先と引数をAdviceより先に評価する。元の評価順を保てるかを確かめるため、織込みに渡す入力の範囲に条件がある。この例では、コールバックが入力の中の `seen` を参照するので、入力全体を渡して `call_scope = :complete` を指定した。条件は[call Adviceへ渡す入力の範囲](weave.md#call-Adviceへ渡す入力の範囲)を参照する。executionへのAdviceには、この条件はない。

`info` と `refs` は既定では型を保つTupleとNamedTuple（`:typed`）で渡る。VectorとDictで受け取る場合は、`@AdviceBeforeWithArgs :mutable (jp -> ...)` のように `:mutable` を指定する。形式の違いと各構文の詳細は、[WithArgsを使う呼出しAdvice](calls.md)と[参照と代入](references.md)を参照する。

## generatorが受け取るjoinpoint

generatorの引数 `jp` は選んだ構文の静的な情報を持つ。どの型にも、次の2つのフィールドがある。

| フィールド | 内容 |
| :--- | :--- |
| `pointcut` | そのjoinpointを選んだPointcut |
| `original_full_expr` | 選んだ式の全体 |

そのほかのフィールドは選んだ構文で決まる。

| 選んだ構文 | `jp` の型 | フィールド |
| :--- | :--- | :--- |
| 関数の呼出し | `JoinPointCallFunction` | `name`、`referers`、`original_arg_exprs`（引数の式の列） |
| 関数本体の実行（無名関数を含む） | `JoinPointExecutionFunction` | `name`（無名関数では `nothing`）、`original_arg_exprs`（引数の宣言の列）、`original_body_expr`（本体） |
| 代入 | `JoinPointAssignment` | `name`、`referers`、`original_value_expr`（右辺の式） |
| 更新代入 | `JoinPointReferenceAssignment` | 代入と同じフィールドと、`op`（演算子のSymbol） |
| 参照 | `JoinPointReference` | `name`、`referers` |
| module、struct | `JoinPointObject` | `name`、`jptype`（`:module` か `:struct`）、`flag`（moduleではbaremoduleでないこと、structではmutableであること）、`original_body_expr`（本体） |
| for、generator、macroの呼出しなど、その他の構文 | `JoinPointDefault` | 共通の2つだけ |

- `name` は、照合に使う名前である。呼出しと関数定義ではSymbolで、`M.f(1)` のように修飾した呼出しでは基点の `:M` になる。名前のない呼出し（`factory()(x)`）や無名関数では `nothing` になる。
- `referers` は、基点の名前に続く添字とfieldの構文の列である。`M.f(1)` では `.f`、`a[1] = v` では `[1]` に当たる要素を持つ。
- `original_arg_exprs` は、Juliaの構文木での引数の並びである。`;` の後に書いたkeywordは先頭の `Expr(:parameters, ...)` にまとまる。
- XPathで選んだ場合も、`jp` の型は選んだ構文で決まる。
- `JoinPointAssignmentArray`・`JoinPointAssignmentStruct` は `JoinPointAssignment`、`JoinPointReferenceArray`・`JoinPointReferenceStruct` は `JoinPointReference`、`JoinPointModule`・`JoinPointStruct` は `JoinPointObject` の別名である。

```julia
using AspectWeaver

kinds = Any[]
inspect = @AdviceBefore(jp -> begin
    push!(kinds, (typeof(jp), jp.name, jp.original_full_expr))
    :(() -> nothing)
end)
weave(:(total = add(1, 2)), [
    Aspect(@PointcutCallFunction(:add), inspect),
    Aspect(@PointcutAssignment(:total), inspect)
])
@assert kinds == [
    (JoinPointCallFunction, :add, :(add(1, 2))),
    (JoinPointAssignment, :total, :(total = add(1, 2)))]
```

入力の中での位置（ファイルと行）は、[generatorが対象の位置を知る](#generatorが対象の位置を知る)の `joinpoint_location(jp)` で得る。

## Aspectを作る

`Aspect(pointcut, advice; name = nothing)` は、Pointcut1つとAdviceを組にする。

- `advice` には、Adviceマクロの値を1つ渡す。複数のAdviceを付ける場合は、`@AdviceBefore(...) & @AdviceAfter(...)` のように `&` でまとめる。同じ種類のAdviceは1つのAspectに1つだけ入れられる。Around、Rewrite、AppendFront、AppendBackは同じ枠を使うので、このうち1つだけを入れられる。
- `name` は、優先順位の制約でそのAspectを指すためのSymbolである（[Aspectの優先順位](#Aspectの優先順位)）。
- 選んだ構文に使えないAdviceを組にすると、`Aspect` を作る時点か織込み時に `ArgumentError` になる。

織込みにはAspectの列を渡す。同じ位置を複数のAspectが選ぶと、Aspectごとに1つの層ができ、列の先頭のAspectが外側の層になる。

## 式を置き換える

`@AdviceRewrite` は、選んだ式を織込み時に別の式へ置き換える。次の例は `increment` の呼出しを、その2倍の式に置き換える。

```julia
using AspectWeaver

code = quote
    increment(x) = x + 1
    increment(2)
end
double = @AdviceRewrite((jp, original) -> :(2 * $original))
output = weave(code, [Aspect(@PointcutCallFunction(:increment), double)])
@assert Core.eval(Module(gensym(:Rewrite)), output) == 6
```

`@AdviceRewrite` のgeneratorは `(joinpoint, 元の式)` を受け取り、置換する `Expr` を返す。これはweave時のAST置換であり、実行時に元の処理へ進む `proceed` は持たない。元の式をそのまま返せば元の処理を保持できる。executionでは、元の式は元の本体を関数の境界で評価して値を返す式であり、Aroundの `proceed()` と同じく、本体の `return` はこの式だけを抜ける。そのため、置換後の式で元の式の後に置いたコードは、本体が明示的に `return` したときも実行する。本体を同じblockに直接書いた場合とは異なる。

## Around

`@AdviceAround` のgeneratorは、織込み時にjoinpointの情報を受け取り、実行時に使う関数を表す `Expr` を返す。その関数には `proceed` が渡される。`proceed` を呼ぶと、元の呼出し（call）または関数本体（execution）が実行される。

### 呼出し（call）を実行する

`proceed()` が返す値は元の処理結果で、Around関数が返す値が最終結果になる。`proceed` を呼ばなければ元の処理は実行されず、複数回呼ぶとその回数だけ実行される。

```julia
using AspectWeaver

code = quote
    seen = Symbol[]
    target(x) = x + 1
    value = target(4)
    (value, copy(seen))
end
around = @AdviceAround(jp -> :(proceed -> begin
    push!(seen, :before)
    result = proceed()
    push!(seen, :after)
    2 * result
end))
output = weave(code, [Aspect(@PointcutCallFunction(:target), around)];
    call_scope=:complete)
@assert Core.eval(Module(gensym(:AroundExample)), output) ==
        (10, [:before, :after])
```

generatorが `seen` を参照するため、その定義を含む入力全体を渡して `call_scope=:complete` を指定する（[条件](weave.md#call-Adviceへ渡す入力の範囲)）。

### 呼出し引数の扱い

通常の呼出しとdo構文の呼出しでは、`proceed()` は呼出し先、位置引数、キーワード引数を元のまま使う。引数を置き換えるには `proceed(new_args::Tuple, new_kwargs::NamedTuple)` を使う。空のTupleとNamedTupleも置換後の引数として渡せるが、呼出し先は変わらない。

呼出し先と各引数式は、Around関数が動く前に一度ずつ評価する。`proceed` を何回呼んでも、元の式は再評価しない。内側に別のAroundがある場合、その `proceed` には外側が置き換えた引数が渡る。

### 関数本体の実行（execution）

関数の実行に適用した場合、`proceed` は再dispatchせずに、選んだメソッドの本体を新しい束縛で実行する。呼び出すたびに関数本体を新しいローカルスコープで実行する。引数の既定値は、関数を呼び出すときに一度だけ評価する。

`proceed()` は現在の引数のまま本体を実行する。`proceed(args::Tuple, kwargs::NamedTuple)` は束縛を置き換えて実行する。`args` には宣言した位置引数ごとに1つの値を入れる。可変長の位置引数 `xs...` はTupleの1要素とする。`kwargs` には、宣言したkeyword引数（`kw...` を含む）の名前を、アンダースコアだけの名前を除いてすべて入れる。形式は型を保つ `info` と同じで、`proceed(info.args, info.kargs)` は `proceed()` と同じ結果になる。個数や名前が合わなければ `ArgumentError` になる。

置換した値には、署名の型注釈もkeywordの型条件も適用しない。where変数は元の呼出しで決まった型を保ち、置換した値の型には追従しない。既定値の式は再評価しない。戻り値の型注釈がある場合、各 `proceed` の戻り値と、Around関数が返す値に型変換を適用する。Around内で捕捉した例外は、処理することも再送出することもできる。

戻り値型の式が作るclosureから、本体で初期化するlocal変数や再代入する引数を参照する場合、通常のBeforeを含むexecution Adviceは `ArgumentError` で拒否する。未展開マクロなどで、この共有関係を確認できない場合も拒否する。`strict=false` では `:unsupported` の診断を残して、そのAdviceを省く。型の評価と本体の実行を別の関数呼出しに分けると、closureと本体で同じ束縛を共有できないためである。引数に渡した配列の要素変更だけを行う場合や、本体内でclosureを作る場合は、この制限の対象にならない。

タプルを分解する引数（`f((a, b))`）を持つ関数では、`info` と置換の対象は分解前の値全体である。分解は `proceed` のたびに本体の先頭で、現在の値に対して行う。`proceed` を呼ばなければ分解しないため、分解の失敗も起こらない。

execution Adviceを付けても、関数本体の型推論の結果は元の関数と同じになる。本体の先頭にある `@nospecialize`、`@specialize`、`@inline`、`@noinline` は元のメソッドにも複製する。signatureの引数に付けた `@nospecialize(x)` と `@specialize(x)` は元のメソッドの宣言に残し、本体を実行する生成した関数の同じ名前の引数にも付ける。`@propagate_inbounds` の関数では、呼出し元の `@inbounds` を本体まで伝える。ただし、Aroundの `proceed` を通る本体には伝えないため、境界検査は省略されない。

### 引数情報の取得

`@AdviceAroundWithArgs` では、callに `(proceed, refs, info)`、executionに `(proceed, info)` が渡る。形式は[型を保持する引数情報](calls.md#型を保持する引数情報)と同じである。外側が呼出し引数を置き換えると、内側のWithArgs形式のAdviceにも置き換え後の値が渡り、その `info` は現在の引数を示す。

### 順序と終了時Advice

1つのAspectが同じ位置に付けるAdviceは1つの層になり、各Adviceは次の時点で実行する。層の順序は[Aspectの優先順位](#Aspectの優先順位)を参照する。

| Advice | 実行時点 |
| :--- | :--- |
| Before | 対象の処理を始める前 |
| AfterReturning | 対象の処理が正常に終わった後 |
| AfterThrowing | 対象の処理が例外を送出したとき |
| After | 対象の処理が終わったとき |

高い層のAroundが `proceed` を呼ぶと、それより低い層（Before、Around、終了時Adviceを含む）と元の処理が実行される。`proceed` を0回しか呼ばなければ低い層は実行せず、2回呼べば2回実行する。高い層自身のBeforeと終了時Adviceは1回だけ実行する。

終了時Adviceが受け取る `info` は、その層に入った時点の値である。例外が起きたときの経路は[終了時のAdvice](control-flow.md)を参照する。

### 適用対象と未対応の構文

Aroundを使えるのは、通常の呼出し（do構文の呼出しを含む）と、対応する引数形式を持つ名前付き・無名関数の実行（do callbackを含む）である。タプルの分解 `f((a, b))` とプロパティの分解 `f((; a, b))` は `proceed` のたびに引数全体から分解し直す。次の対象には適用できない。

| 未対応の対象 | 例 |
| :--- | :--- |
| 呼出しの形式 | broadcast、joinpointの位置が曖昧なpipe |
| 代入・参照と反復構文 | 代入（assignment）、更新代入（update assignment）、参照（reference）、for、generator式。AST置換の `@AdviceRewrite` は使える |
| `@generated` 関数の実行 | 返すコードは生成時に決まり、`proceed` を呼ぶ関数を置けない。Before・After・AfterReturning・AfterThrowingは使える（[`@generated` 関数へのAdvice](#@generated-関数へのAdvice)） |
| module／struct／macro定義 | 各構文の定義 |
| 制御移動と構築 | 対象の本体にある `@goto`／`@label`、inner constructorの `new` |

executionの本体に入れ子の関数（`function`、arrow、短縮形のメソッド、do-block）があり、その中の `@label` と、そこへ飛ぶ `@goto` が同じ関数の中で完結している場合は対象になる。`proceed` は本体を別の関数に移すが、これらの `@goto`／`@label` は入れ子の関数の中に残り、飛び先を失わないためである。対象の本体にある `@goto`／`@label`、入れ子の関数の中を含むinner constructorの `new`、引用の補間で実行するこれらは、従来どおり拒否する。受け入れるのは入れ子の関数の中で完結する飛びだけで、`strict=false` では従来どおり診断を残してそのAspectを省く。

callへの適用には[入力の範囲と対応ランタイムの条件](weave.md#call-Adviceへ渡す入力の範囲)があり、確認できなければstrictでは停止し、`strict=false` ではそのcallへの適用を省いて診断を残す。Pointcutで選べる構文との違いは[Pointcutの対応範囲](pointcuts.md#対応範囲)を参照する。

## `@generated` 関数へのAdvice

`@generated function f(...) ... end` には、引数を受け取らない通常のBefore・After・AfterReturning・AfterThrowingを織り込める。名前付きの位置引数、型指定、可変長引数、`where`、既定値、keyword、戻り値型注釈と、短縮形 `@generated f(x) = ...` に対応する。コールバックは関数を実際に呼び出すたびに実行し、generatorのコード生成時や、compile・型推論だけでは実行しない。選択するのは公開関数の実行1件で、generatorの構築処理と返却quote内のコードは実行時の選択対象にしない。既定値があるとJuliaは複数のmethodを作るが、織り込むのは他のmethodが呼び出す完全なmethodだけなので、Beforeは1回の呼出しにつき1回だけ実行する。

After・AfterThrowing・AfterReturningは、generatorが返したコードを生成時に包んで実行する。Afterは `try`／`finally`、AfterThrowingは `try`／`catch` で包む。AfterReturningは返したコードの値を受け取るため、返したコードに明示的な `return` があると値を捕捉できず、コードの生成時に `ArgumentError` を送出する。入れ子の関数（`function`、arrow、do-block、短縮形のメソッド）の本体にある `return` は、その関数だけを抜けるため数えない。ただし引数の型と `where` の境界は、関数を定義する位置で評価するため数える。なお、Juliaはgeneratorが返すコードにclosureを含めることを拒否する。入れ子の関数を含むコードを実際に実行できるかは、Juliaの判定に従う。実行位置に未展開のマクロがある場合も、展開後に `return` を含む可能性があるため拒否する。入れ子の関数の本体にあるマクロは、展開後もその関数だけを抜けるため対象外である。引用データ内に留まるマクロはこの制限の対象外だが、実行される補間内のマクロは対象になる。Aroundは返すコードに `proceed` を呼ぶ関数を置けないため未対応で、WithArgs形式のAdviceも使えない。

戻り値型注釈の扱いも元のJuliaに従い、AspectWeaverは変換を追加しない。Julia 1.10.12と1.13.1では、`@generated function target(x)::Int; :x; end` は `target(1.5)` から `1.5::Float64` を返し、AfterReturningもこの値を受け取る。変換を必要とする場合は、generatorが返すコードに `convert(Int, x)` を含める。その変換が失敗するとAfterThrowingが例外を受け取る。

コールバックは参照先を明示した `GlobalRef` とリテラルで組み立てる。使える形は、arrowの本体か、call・ref・dot・tuple・vect・curly・blockからなるcallable式に限る。arrowは、Before・Afterでは無引数、AfterReturning・AfterThrowingでは値または例外を受け取る1引数にする。arrow本体ではreturn・if・短絡論理式・外部の参照先への代入も使える。callにはkeyword引数も渡せる。`record(; phase = :before)` と `record(phase = :before)` のどちらの書き方でもよい。keywordの名前は構文の一部として扱い、値には他の引数と同じ制限を適用する。`record(; phase)` のような省略形は、arrow自身の引数の名前の場合だけ使える。`kws...` のような展開は使えない。例えばcounterの参照先を `GlobalRef(Main, :counter)`、演算を `GlobalRef(Base, :+)` として渡す。bareな `Main`・`get`・`+` も字句名として拒否し、暗黙に `GlobalRef` へ変換しない。arrow自身の引数以外の名前、関数の引数やstatic parameterの読取り・再代入、未知の本体localとの共有、入れ子のclosure、マクロなどは未対応である。

docstring（`"doc" @generated f(x) = ...` や `@doc "doc" @generated ...`）とBaseの `@inline` が `@generated` を直接包む場合は、これらを外して内側の定義を織り込み、同じmacroで包み直す。無修飾の `@generated`・`@doc`・`@inline` はBaseの同名マクロを指す。無名または分解する引数、callable・修飾名などのsignature、他の未展開macroに包まれた定義、optional-generated形式は診断する。マクロ展開後の形（本体が `Expr(:generated)` で分岐する定義）はフレームに移せないため、どのAdviceも `ArgumentError`（非strictでは `:unsupported` の診断）になる。展開前の定義を織り込む。

`strict=false` で拒否した箇所は元のASTを保ち、選択1件・適用0件と診断を残す。`strict=true` では例外を送出する。拒否までに起きたAdvice generatorの呼出しや副作用は取り消さない。

## 式の追加とAdviceの合成

`@AdviceAppendFront` と `@AdviceAppendBack` のgeneratorはjoinpointだけを受け取り、追加する `Expr` を返す。Frontは「追加式→元の式」の順に実行し、元の式の値を返す。Backは「元の式→追加式」の順に実行し、追加式の値を返す。いずれも通常のblockと同じ評価規則に従うため、先の式が例外やreturnで抜けると後の式は実行しない。executionでは元の本体の `return` もAppendBackの追加式を止め、追加式は本体が最後の式まで進んだときだけ実行する。AppendBackの追加式は元の本体の関数境界の外で評価するため、本体が受け取った引数は見えるが、本体のlocal変数と本体内での引数への再代入は見えない。元の本体とAppendBackの間にAroundやRewriteの層があると、その層が正常に終わるため、AppendBackの追加式を実行する。executionでは、追加式や置換後の式の `return` はそのAspectの層を抜け、その値は層の正常な返り値として戻り値型の変換と終了時Adviceを通る（[終了時のAdvice](control-flow.md)）。

callに挿入するAST Adviceに、呼出し元の関数を抜ける明示的な `return`、Adviceの外のループを対象とする `break`／`continue`、Adviceの外の `@label` へ飛ぶ `@goto` がある場合、WithArgs・Around・動的条件などでcallを内部関数に包む組合せは未対応である。内部関数への移動で `return` の対象が変わり、`break`／`continue`／`@goto` の飛び先がなくなるため、織込み時に `ArgumentError` を送出する。追加式に含まれる入れ子の関数・arrow・do-block内のこれらの制御移動、追加式自身のループで完結する `break`／`continue`、追加式の中の `@label` へ飛ぶ `@goto`、引用データ内に留まるものはこの制限の対象外である。引用の補間で実行するものは対象になる。`strict=false` では該当するAST Adviceの層を省き、他の層を保持して診断を残す。

generatorの引数が合わない場合や、返却値が `Expr` でない場合は `ArgumentError` になる。generator内部の例外はログに記録したうえで、元の例外を再送出する。どちらの報告にも、Pointcutとその定義位置に続けて、Aspectの番号と名前、joinpointの種類、対象の式の種類、AST位置、ファイルと行を含める。例えば `... for Aspect 2 (:audit) on JoinPointCallFunction Expr(:call) at AST position (4,) in app.jl:2; got Int64` となる。名前のないAspectでは名前を省き、行番号のないASTでは `unknown source:?` と示す。executionのAdviceは関数の本体に付くため、式の種類は `Expr(:block)`、`@generated` 関数では `Expr(:macrocall)` になる。診断の項目は[変換結果の診断](diagnostics.md)を参照。

`Before & After` のように種類の異なるAdviceは合成できる。同じ種類を二つ合成すると `ArgumentError` になる。Around、AppendFront、AppendBackは同じaround枠を使う。generatorは一致したAdviceの各登録箇所につき織込み時に1回呼ぶ。同じAdvice値を複数のAspectに登録した場合も、登録箇所ごとに生成する。

`x |> f` のように、1つの位置が複数のjoinpoint（`|>` と `f`）に一致することがある。各Adviceのgeneratorは、自分のpointcutが選んだjoinpointを受け取る。引数情報はその位置で1回だけ解決するため、WithArgs Adviceは同じjoinpointに付いている必要がある。異なるjoinpointへのWithArgs Adviceが同じ位置で重なると `ArgumentError` になる。

全Aspectの対象を先に決めるため、Adviceが生成した新しい呼出しは同じ織込みでは再選択されない。

## generatorが対象の位置を知る

generatorの中で `joinpoint_location(jp)` を呼ぶと、そのgeneratorが今コードを生成している対象の `JoinPointLocation` を返す。`jp` はgeneratorが受け取ったjoinpointである。`position` は、そのweaveが選択に使うAST（Introduction適用後のAST。同じ引数の `preview_weave` の `selection_input`）における子番号のtupleである。元の入力に対する `select_joinpoints(...).occurrences` の `location.position` と一致するのは、Introductionが選択対象のASTを変えない場合に限る。変える場合は両者がずれる。詳しくは[選択と前後比較](debugging.md#選択と前後比較)を参照。入力に行番号情報があれば `file` と `line` を持ち、なければ `nothing` である。位置は呼んだときにだけ求める。呼ばないweaveに追加の処理は加わらない。

次のものには `nothing` を返す。手で作ったjoinpoint、weaveが戻った後にgeneratorが保持していたjoinpoint（weaveの表は保持しない）、generatorを実行したtask以外から呼んだ場合、weave以外で実行したgenerator。

```julia
using AspectWeaver

code = Meta.parseall("target(1)
target(2)
"; filename = "located.jl")
lines = Int[]
before = @AdviceBefore(jp -> begin
    push!(lines, joinpoint_location(jp).line)
    :(() -> nothing)
end)
weave(code, [Aspect(@PointcutCallFunction(:target), before)])
@assert sort(lines) == [1, 2]
@assert joinpoint_location(JoinPointDefault(@PointcutCallFunction(:target), :(target(1)))) === nothing
```

## Aspectの優先順位

1つのAspectが同じ位置に付けるAdviceは1つの層になる。層の中では、Before、Around、AfterReturningの順に実行し、全体をAfterThrowing／Afterの監視で囲む。AfterCompletionは、さらにその外側で層の最終状態を受け取る（[層の最終状態を受け取る](control-flow.md#層の最終状態を受け取る)）。優先順位の高いAspectの層ほど外側になる。制約を指定せずに `[A, B]` の順で登録すると、先頭のAが高くなる。このときの実行順は次のとおりである。

1. A.Before
2. A.Around
3. B.Before
4. B.Around
5. 元の処理
6. BのAfterReturning／AfterThrowing／After
7. AのAfterReturning／AfterThrowing／After

入れ子の式はそれぞれ独立して照合する。

`Aspect(pointcut, advices; name=:A)` で、登録列内で一意のSymbol名を付けられる。省略時の名前は `nothing` である。名前はその登録列の制約を参照するための識別子であり、グローバルには登録しない。

`weave` または `setupasp` に `precedence=[:A => :B]` を渡すと、AをBより優先し、同じ位置ではAの層がBの層を包む。

```julia
using AspectWeaver
pc = @PointcutExecutionFunction(:work)
a = Aspect(pc, @AdviceBefore(jp -> :(() -> println("A"))); name=:A)
b = Aspect(pc, @AdviceBefore(jp -> :(() -> println("B"))); name=:B)
setupasp([a, b]; scope=@__MODULE__, precedence=[:A => :B])
```

制約は `Symbol => Symbol` のペアを要素に持つベクトルで指定する。変換前に全登録の名前と制約を検証し、重複名、未知名、自己制約、循環を `ArgumentError` として拒否する。同じ制約の重複指定は許容する。

順序は、制約を満たす範囲で元の登録位置が小さいものを優先して決める。制約があると、制約で直接結ばれていない組の相対順も変わり得る。

照合しなかったAspectも検証と順序解決に含め、解決後の順序から各位置に一致するものを適用する。例えば `A => U` と `U => B` があれば、Uが一致しない位置でもAはBより優先する。診断の `aspect_index` は並べ替え前の登録位置を示す。`setupasp` はコード・ソース・マクロの各入口へ制約を引き継ぐ。

### 優先順位を説明する

循環の `ArgumentError` は、従来どおり `Cyclic aspect precedence involving` に続けて順序を決められなかった全てのAspectの名前を示し、その後に詳細を足す。循環する成分ごとに入力の制約だけで作った閉路を1つ `cycle A => B => A` の形で示し、循環に加わらず循環を待つだけのAspectを `waiting on a cycle:` の後に示す。例えば `A, B, C, D` に `[:A => :B, :B => :A, :B => :C]` を渡すと、`Cyclic aspect precedence involving A, B, C; cycle A => B => A; waiting on a cycle: C` となる。Dは制約がないため順序が決まる。

`explain_precedence(aspects, precedence; pair=nothing)` と `explain_precedence(snapshot; pair=nothing)` は、Adviceのgeneratorを実行せずに優先順位を説明するNamedTupleを返す。名前と制約の誤りは `weave` と同じ `ArgumentError` を送出し、循環だけは送出せずに説明する。位置は登録の位置（snapshotでは `snapshot.aspects` の位置で、`order` と同じ）で示す。

| フィールド | 内容 |
| :--- | :--- |
| `valid` | 有効な順序があるか |
| `order` | 高い順の有効な順序。循環があれば `nothing` |
| `processed` | 循環で止まる前に順序が決まったAspect。有効なら `order` と同じ |
| `cyclic_components` | 順序が決まらなかったAspectのうち、循環を含む強連結成分。成分の中は昇順、成分は最初の位置の順 |
| `cycle_witnesses` | 成分ごとに、最初の位置を通る最短の閉路 `[p1, ..., pk]`。`p1 => p2`、…、`pk => p1` はどれも入力の制約にある |
| `blocked_downstream` | 順序が決まらなかったAspectのうち、循環に加わらず循環を待つもの |
| `pair` | `pair` を指定しなければ `nothing`。指定すればその2つの説明 |

`pair=a => b` には名前のペアか位置のペアを渡す。名前のないAspectは位置で指定する。結果の `pair` は次のフィールドを持つ。

- `query`：指定した2つの位置 `(a, b)`
- `path`／`reverse_path`：制約をたどってaからbへ、bからaへ着く最短の経路。なければ空
- `reason`：`:constraint`（aからbへの経路があり、aが前になるのは制約が必須とするため）、`:reverse_constraint`（逆向き）、`:cycle`（両向きの経路があり循環する）、`:selection`（経路がなく、前後は選び方で決まった）、`:unresolved`（経路がなく、循環のため順序がない）
- `order_positions`：`order` での2つの位置。順序がなければ `nothing`
- `eligible_steps`：それぞれが選べるようになった段。全ての制約上の前のAspectが置かれた次の段で、前がなければ1。順序がなければ `nothing`

`:selection` は、制約がその前後を要求しないことだけを示す。経路がないことは、2つを同じ時点で選べたことを意味しない。順序は各段で選べるAspectのうち登録の位置が最も早いものを置いて作るため、前に置かれた方を選んだ段では、もう一方がまだ選べなかった（`eligible_steps` が後）か、選べたが登録の位置が後だった。`filter_aspects(...; precedence=:project)` で作ったsnapshotでは、射影した制約が経路になる。

```julia
using AspectWeaver

pc = PC(:call_function; pattern=:identity)
aspects = [Aspect(pc, @AdviceBefore(jp -> :(() -> nothing)); name=name)
    for name in (:A, :B, :C, :D)]
cyclic = explain_precedence(aspects, [:A => :B, :B => :A, :B => :C])
@assert !cyclic.valid && cyclic.order === nothing
@assert cyclic.cyclic_components == [[1, 2]] && cyclic.cycle_witnesses == [[1, 2]]
@assert cyclic.blocked_downstream == [3] && cyclic.processed == [4]

explained = explain_precedence(aspects, [:A => :C, :B => :A]; pair=:B => :C)
@assert explained.order == [2, 1, 3, 4]
@assert explained.pair.reason == :constraint && explained.pair.path == [2, 1, 3]
chosen = explain_precedence(aspects, [:A => :C, :B => :A]; pair=:A => :D).pair
@assert chosen.reason == :selection
@assert chosen.order_positions == (2, 4) && chosen.eligible_steps == (2, 1)
```

最後の例では、Dは最初の段から選べたが、Aは2段目に選べるようになり、登録の位置がDより早いため先に置かれた。
