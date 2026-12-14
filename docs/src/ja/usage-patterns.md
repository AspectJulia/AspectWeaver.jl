# 目的から選ぶ利用パターン

[English](../en/usage-patterns.md)

処理の前後に記録を加える場合はBefore／終了時Advice、戻り値や実行回数を変える場合はAroundを選ぶ。各節のコードは独立しており、ASTを `weave` して独立したModuleで評価する。`@assert` が通ったら、対象名とAdviceの本体を置き換えて使う。既存ファイルへの適用は[ソース読込み](source-api.md)、トップレベルへの定義は[織込み](weave.md)を参照する。

## 記録する

### 呼出し回数を記録する

対象関数の本体を変えずに、選んだ呼出しの直前でカウンターを増やす。ここで選ぶのは入力AST内の `save_order` 呼出しである。

```julia
import AspectWeaver
using AspectWeaver.Weaving: Aspect, PC, @AdviceBefore, weave

input = quote
    calls = Ref(0)
    save_order(id) = id + 100
    values = (save_order(1), save_order(2))
    (values, calls[])
end
aspect = Aspect(PC(:call_function; pattern=:save_order),
    @AdviceBefore(_ -> :(() -> (calls[] += 1))))
output = weave(input, [aspect])
@assert Core.eval(Module(gensym(:CountCalls)), output) == ((101, 102), 2)
```

#### カウンターの置き場所

例ではカウンター `calls` を入力の中に定義したが、カウンターを織込みの対象に含める必要はない。Adviceが返す式は、選んだjoinpointの位置にそのまま埋め込まれる。式の中の名前はAdviceを書いた場所ではなく、織り込んだコードを実行する場所で解決される。その位置から見える場所にカウンターがあればよい。

| 置き場所 | Adviceの書き方 | 同名のローカル変数の影響 |
| :--- | :--- | :--- |
| 入力の中 | `:(calls[] += 1)` | 受ける |
| 織り込んだコードを評価するModuleのglobal変数 | `:(calls[] += 1)` | 受ける |
| 同じglobal変数をModuleごと指定する | `:($(GlobalRef(scope, :calls))[] += 1)` | 受けない |
| Adviceを書いた側の値 | `:($counter[] += 1)` | 受けない。`$` でオブジェクトそのものを式に埋め込む |

##### 名前が衝突する例

名前で参照すると、joinpointの位置で見えるローカル変数が優先される。次の例では、対象の関数 `checkout` の中に同名の `calls` がある。Adviceはglobal変数ではなくこのローカル変数を増やし、エラーも出ない。

```julia
import AspectWeaver
using AspectWeaver.Weaving: Aspect, PC, @AdviceBefore, weave

input = quote
    save_order(id) = id + 100
    function checkout()
        calls = Ref(100)  # 対象のコードにある同名のローカル変数
        save_order(1)
        calls[]
    end
    checkout()
end
aspect = Aspect(PC(:call_function; pattern=:save_order),
    @AdviceBefore(_ -> :(() -> (calls[] += 1))))
scope = Module(gensym(:NameClash))
Core.eval(scope, :(calls = Ref(0)))
@assert Core.eval(scope, weave(input, [aspect])) == 101  # ローカルの `calls` が増えた
@assert Core.eval(scope, :(calls[])) == 0                # 数えたいカウンターは0のまま
```

ローカル変数が `calls = 5` のように整数なら、`calls[] += 1` は `MethodError` で止まる。どちらの場合も、原因は対象のコードの中身にあり、Adviceの側からは見えない。

##### 衝突させない例

`$` でオブジェクトを埋め込むと、式にはオブジェクトそのものが入る。ローカル変数の名前とは関係なく、Adviceを書いた側の `counter` が増える。

```julia
import AspectWeaver
using AspectWeaver.Weaving: Aspect, PC, @AdviceBefore, weave

input = quote
    save_order(id) = id + 100
    function checkout()
        calls = Ref(100)  # 対象のコードにある同名のローカル変数
        save_order(1)
        calls[]
    end
    checkout()
end
counter = Ref(0)
aspect = Aspect(PC(:call_function; pattern=:save_order),
    @AdviceBefore(_ -> :(() -> ($counter[] += 1))))
@assert Core.eval(Module(gensym(:Embedded)), weave(input, [aspect])) == 100
@assert counter[] == 1
```

global変数を使う場合は、`GlobalRef` でModuleと名前を組にして指定する。ローカル変数があっても、指定したModuleのglobal変数を参照する。

```julia
import AspectWeaver
using AspectWeaver.Weaving: Aspect, PC, @AdviceBefore, weave

input = quote
    save_order(id) = id + 100
    function checkout()
        calls = Ref(100)  # 対象のコードにある同名のローカル変数
        save_order(1)
        calls[]
    end
    checkout()
end
scope = Module(gensym(:Pinned))
Core.eval(scope, :(calls = Ref(0)))
aspect = Aspect(PC(:call_function; pattern=:save_order),
    @AdviceBefore(_ -> :(() -> ($(GlobalRef(scope, :calls))[] += 1))))
@assert Core.eval(scope, weave(input, [aspect])) == 100
@assert Core.eval(scope, :(calls[])) == 1
```

##### 注意点

- 対象のコードの中身を知らない場合は、`$` か `GlobalRef` で参照する。名前で書くと、同名のローカル変数があったときに、エラーにならずに別のオブジェクトを更新することがある。
- `$` で埋め込むのは、織り込んだ時点のオブジェクトである。織り込んだ後で `counter = Ref(0)` と別のオブジェクトを代入しても、織り込んだコードは前のオブジェクトを更新し続ける。
- `$` で埋め込む値は `Ref` や `Dict` のように中身を変えられるオブジェクトにする。整数を `$n += 1` と埋め込むと数値への代入になり、`invalid assignment location` の構文エラーになる。
- 埋め込んだオブジェクトは、織り込んだプロセスの中でだけ有効である。織り込んだ式を文字列やファイルに書き出して別のプロセスで読む場合は、global変数を参照する。
- 複数のスレッドから同時に呼ばれる場合、`counter[] += 1` は加算が欠けることがある。`Threads.Atomic{Int}` を埋め込み、`Threads.atomic_add!` で増やす。

カウンターをどこに置くかと、どの呼出しを数えるかは別の問題である。数えられるのは、織込みの入力に含めたコードの中の呼出しだけである。別ファイルや、入力に含めなかった関数本体の呼出しまで数える場合は、そのコードも入力に含める。[Pointcutの対応範囲](pointcuts.md#対応範囲)を参照する。

### 引数と戻り値を記録する

関数の実行（execution）を選び、BeforeWithArgsで引数を、AfterReturningで戻り値を記録する。

```julia
import AspectWeaver
using AspectWeaver.Weaving: Aspect, PC, @AdviceBeforeWithArgs, @AdviceAfterReturning, weave

input = quote
    add(x, y; scale=1) = (x + y) * scale
    add(1, 2) + add(3, 4; scale=10)
end
records = Any[]
advice = @AdviceBeforeWithArgs(jp -> :(info -> push!($records, (:args, info.args, info.kargs)))) &
    @AdviceAfterReturning(jp -> :(value -> push!($records, (:returned, value))))
output = weave(input, [Aspect(PC(:execution_function; pattern=:add), advice)])
@assert Core.eval(Module(gensym(:LogCalls)), output) == 73
@assert records == [(:args, (1, 2), (scale=1,)), (:returned, 3),
    (:args, (3, 4), (scale=10,)), (:returned, 70)]
```

`info.kargs` には省略したキーワード引数の既定値も入る。記録先の `records` は `$` で式に埋め込む。名前で書かない理由は[カウンターの置き場所](#カウンターの置き場所)を参照する。以降の例も同じ書き方をする。`info` の形式は[型を保持する引数情報](calls.md#型を保持する引数情報)にある。

### 関数ごとの実行時間を集計する

Aroundで `proceed()` の前後の時刻を測り、関数名ごとに合計する。関数名は、generatorが受け取るjoinpointの `name` から得る。

```julia
import AspectWeaver
using AspectWeaver.Weaving: Aspect, PC, @AdviceAround, weave

input = quote
    load(n) = sum(1:n)
    save(x) = x
    save(load(1000)) + save(load(10))
end
elapsed = Dict{Symbol,UInt64}()
timer = @AdviceAround(jp -> begin
    name = QuoteNode(jp.name)
    :(proceed -> begin
        started = time_ns()
        value = proceed()
        $elapsed[$name] = get($elapsed, $name, 0) + (time_ns() - started)
        value
    end)
end)
pc = PC(:execution_function; pattern=:load) | PC(:execution_function; pattern=:save)
output = weave(input, [Aspect(pc, timer)])
@assert Core.eval(Module(gensym(:TimeCalls)), output) == 500555
@assert sort!(collect(keys(elapsed))) == [:load, :save]
```

generatorは選んだ関数ごとに織込み時に1回呼ばれるので、`name` には各関数の名前が入る。二つのPointcutは `|` で合成した。例外で抜けた回も計る場合は、`proceed()` を `try`／`finally` で囲む。

### 変数への代入を記録する

代入のPointcutは更新代入（`+=` など）も選ぶ。AfterReturningには代入後の値が渡る。

```julia
import AspectWeaver
using AspectWeaver.Weaving: Aspect, PC, @AdviceAfterReturning, weave

input = quote
    function total_of(xs)
        total = 0
        for x in xs
            total += x
        end
        total = min(total, 12)
        total
    end
    total_of([5, 10])
end
changes = Any[]
watch = @AdviceAfterReturning(jp -> :(value -> push!($changes, value)))
output = weave(input, [Aspect(PC(:assignment; pattern=:total), watch)])
@assert Core.eval(Module(gensym(:Watch)), output) == 12
@assert changes == [0, 5, 15, 12]
```

代入先や右辺を受け取るWithArgs形式では、代入と更新代入とでコールバックの引数が異なる。[参照と代入](references.md)を参照する。

## 検査する

### 引数と戻り値を検査する

事前条件をBeforeWithArgsで、事後条件をAfterReturningで検査し、満たさなければ例外を送出する。

```julia
import AspectWeaver
using AspectWeaver.Weaving: Aspect, PC, @AdviceBeforeWithArgs, @AdviceAfterReturning, weave

input = quote
    withdraw(balance, amount) = balance - amount
    attempt(f) = try f() catch err err end
    (withdraw(100, 30), attempt(() -> withdraw(100, -5)), attempt(() -> withdraw(10, 20)))
end
contract = @AdviceBeforeWithArgs(jp -> :(info ->
    info.args[2] > 0 || throw(ArgumentError("amount must be positive")))) &
    @AdviceAfterReturning(jp -> :(value ->
    value >= 0 || throw(DomainError(value, "balance must not be negative"))))
output = weave(input, [Aspect(PC(:execution_function; pattern=:withdraw), contract)])
ok, bad_input, bad_result = Core.eval(Module(gensym(:Contract)), output)
@assert ok == 70
@assert bad_input isa ArgumentError
@assert bad_result isa DomainError
```

Beforeが例外を送出すると、関数本体は実行されない。Adviceが送出した例外は、元の処理の例外と同じく呼出し元へ伝わる。

### 例外を記録し、終了処理を行う

AfterThrowingで例外を観測し、Afterで正常・異常終了に共通する処理を行う。下の例では、捕捉した例外が元の例外と同じこと、成功時にも失敗時にも終了記録が残ることを確認する。

```julia
import AspectWeaver
using AspectWeaver.Weaving: Aspect, PC, @AdviceAfterThrowing, @AdviceAfter, weave

input = quote
    events = Symbol[]
    failure = ErrorException("failed")
    work(ok) = ok ? 7 : throw(failure)
    function run()
        value = work(true)
        caught = try
            work(false)
            nothing
        catch err
            err
        end
        (value, caught === failure, events)
    end
    run()
end
advice = @AdviceAfterThrowing(_ -> :(err -> push!(events, :error))) &
    @AdviceAfter(_ -> :(() -> push!(events, :finished)))
output = weave(input, [Aspect(PC(:call_function; pattern=:work), advice)])
@assert Core.eval(Module(gensym(:ObserveFailure)), output) ==
    (7, true, [:finished, :error, :finished])
```

AfterThrowingが正常に終わると元の例外を再送出する。After自体が例外を送出すると、その例外が進行中の例外に優先するため、解放処理での失敗も設計に含める。[returnと例外](control-flow.md)に各失敗箇所の規則がある。

## 元の処理の実行を制御する

### 元の処理を実行して戻り値を変える

Aroundの `proceed()` で元の処理を呼び、結果を加工する。前後の記録も同じAdviceにまとめられる。

```julia
import AspectWeaver
using AspectWeaver.Weaving: Aspect, PC, @AdviceAround, weave

input = quote
    events = Symbol[]
    price(x) = x + 1
    value = price(4)
    (value, events)
end
around = @AdviceAround(_ -> :(proceed -> begin
    push!(events, :enter)
    value = proceed()
    push!(events, :leave)
    2 * value
end))
output = weave(input, [Aspect(PC(:call_function; pattern=:price), around)];
    call_scope=:complete)
@assert Core.eval(Module(gensym(:AdjustResult)), output) == (10, [:enter, :leave])
```

元の `price(4)` は `5` を返し、Adviceが `10` に変える。`proceed` を呼ばなければ元の処理を省略し、複数回呼べばその回数だけ実行する。callの引数式はAroundの前に一度評価される。引数置換やexecutionの制限は[Around](advices.md#Around)を参照する。

Adviceが参照する `events` を含む入力全体を渡すため、`call_scope=:complete` を指定する（[条件](weave.md#call-Adviceへ渡す入力の範囲)）。

### 結果をキャッシュする

同じ引数での結果が保存済みなら、`proceed` を呼ばずにその値を返す。

```julia
import AspectWeaver
using AspectWeaver.Weaving: Aspect, PC, @AdviceAroundWithArgs, weave

input = quote
    fib(n) = n < 2 ? n : fib(n - 1) + fib(n - 2)
    fib(60)
end
cache = Dict{Tuple,Any}()
memo = @AdviceAroundWithArgs(jp -> :((proceed, info) ->
    haskey($cache, info.args) ? $cache[info.args] : ($cache[info.args] = proceed())))
output = weave(input, [Aspect(PC(:execution_function; pattern=:fib), memo)])
@assert Core.eval(Module(gensym(:Memoize)), output) == 1548008755920
@assert length(cache) == 61
```

executionへのAdviceは、本体の中の再帰呼出しにも働く。キャッシュがなければ、`fib(60)` は現実的な時間では終わらない。キーに使う `info.args` は位置引数のTupleである。

### 失敗した呼出しを再試行する

`proceed` を複数回呼ぶと、元の処理をその回数だけ実行する。

```julia
import AspectWeaver
using AspectWeaver.Weaving: Aspect, PC, @AdviceAround, weave

input = quote
    attempts = Ref(0)
    function fetch_rate()
        attempts[] += 1
        attempts[] < 3 && error("temporary failure")
        1.25
    end
    (fetch_rate(), attempts[])
end
retry = @AdviceAround(jp -> :(proceed -> begin
    for attempt in 1:5
        try
            return proceed()
        catch
            attempt == 5 && rethrow()
        end
    end
end))
output = weave(input, [Aspect(PC(:call_function; pattern=:fetch_rate), retry)];
    call_scope=:complete)
@assert Core.eval(Module(gensym(:Retry)), output) == (1.25, 3)
```

callへのAroundが `for` や `try` を含む関数を返すと、既定の `call_scope=:fragment` では拒否される。この例は完全なトップレベルの入力を渡し、`call_scope=:complete` を指定する。条件は[call Adviceへ渡す入力の範囲](weave.md#call-Adviceへ渡す入力の範囲)を参照する。

### テストで依存先を差し替える

`proceed` を呼ばないAroundは、元の処理の代わりに動く。ネットワークへの送信など、テストで実行できない呼出しを置き換えられる。

```julia
import AspectWeaver
using AspectWeaver.Weaving: Aspect, PC, @AdviceAroundWithArgs, weave

input = quote
    send_mail(to, body) = error("no network in tests")
    function register(user)
        send_mail(user, "welcome")
        :registered
    end
    register("alice@example.com")
end
sent = Any[]
stub = @AdviceAroundWithArgs(jp -> :((proceed, refs, info) -> push!($sent, info.args)))
output = weave(input, [Aspect(PC(:call_function; pattern=:send_mail), stub)];
    call_scope=:complete)
@assert Core.eval(Module(gensym(:Stub)), output) == :registered
@assert sent == [("alice@example.com", "welcome")]
```

引数の `user` は変数なので、callのWithArgsには `call_scope=:complete` が要る。`send_mail` の定義は変わらないため、織り込んでいないコードからの呼出しは元のまま実行される。

## 対象を絞る

### moduleの内側に限る

`|` で選んだ呼出しのうち、`&` と `WithinModule` で `Shop.Storage` の中に書かれたものだけを残す。

```julia
import AspectWeaver
using AspectWeaver.Weaving: Aspect, PC, WithinModule, @AdviceBefore, weave

input = quote
    module Shop
        module Storage
            save(x) = x
            load(x) = x
            work() = (save(1), load(2))
        end
        module Api
            save(x) = x
            work() = save(3)
        end
    end
    (Shop.Storage.work(), Shop.Api.work())
end
hits = Symbol[]
pc = (PC(:call_function; pattern=:save) | PC(:call_function; pattern=:load)) &
    WithinModule((:Shop, :Storage))
mark = @AdviceBefore(jp -> :(() -> push!($hits, $(QuoteNode(jp.name)))))
output = weave(input, [Aspect(pc, mark)])
@assert Core.eval(Module(gensym(:Within)), output) == ((1, 2), 3)
@assert hits == [:save, :load]
```

`Api` の `save` は選ばれない。関数の本体に限る `Within(PC(:execution_function; pattern=:work))` や、名前の接頭辞・タグによる条件は[条件を組み合わせる](pointcuts.md#条件を組み合わせる)を参照する。

### broadcastを除く

`Broadcasting(false)` を付けると、`scale.(xs)` のようなbroadcastを除き、通常の呼出しだけを選ぶ。

```julia
import AspectWeaver
using AspectWeaver.Weaving: Aspect, PC, Broadcasting, @AdviceBefore, weave

input = quote
    scale(x) = 2x
    (scale(3), scale.([1, 2]))
end
hits = Ref(0)
pc = PC(:call_function; pattern=:scale) & Broadcasting(false)
output = weave(input, [Aspect(pc, @AdviceBefore(jp -> :(() -> ($hits[] += 1))))])
@assert Core.eval(Module(gensym(:NoBroadcast)), output) == (6, [2, 4])
@assert hits[] == 1
```

同じ名前のbroadcastがあると、WithArgsやAroundはその位置でエラーになる。この条件で除けば、通常の呼出しにだけ適用できる。broadcastに適用できるAdviceは[broadcastの選択とAdvice](pointcuts.md#broadcastの選択とAdvice)を参照する。

### 実行前に対象と生成ASTを確かめる

選択とpreviewを先に行うと、名前や引数個数の条件を絞ってから実行できる。previewはAdviceのgeneratorを実行するが、生成後のプログラム本体は評価しない。

```julia
import AspectWeaver
using AspectWeaver.Weaving: Aspect, PC, @AdviceBefore
using AspectWeaver.Tools: select_joinpoints, preview_weave, render_preview

input = quote
    events = Symbol[]
    value = identity(7)
    (value, events)
end
original = deepcopy(input)
pc = PC(:call_function; pattern=:identity, argc=1)
aspect = Aspect(pc, @AdviceBefore(_ -> :(() -> push!(events, :before))))
selection = select_joinpoints(input, pc)
preview = preview_weave(input, [aspect])
@assert length(selection.occurrences) == 1
@assert preview.summary.applied_count == 1
@assert input == original
@assert Core.eval(Module(gensym(:CheckedPreview)), preview.after) == (7, [:before])
println(render_preview(preview; view=:generated))
```

```text
Generated (AST display):
$(Expr(:toplevel, :(events = Symbol[]), :(value = begin
          begin
              begin
                  ((()->begin
                          $(Expr(:meta, :inline))
                          push!(events, :before)
                      end))()
                  identity(7)
              end
          end
      end), :((value, events))))
```

最後の `Core.eval` が生成ASTを実行する。選択条件がまだ決まっていない場合は、[印からPointcut候補を得る手順](suggestions.md#印を付けた式からPointcut候補を得る)を使う。繰り返し調査には[準備済み入力](inspection.md)、複数moduleでの再利用には[AspectBundle](aspect-bundles.md)が使える。

## 複数のAspectを重ねる

### 優先順位で実行順を決める

同じ位置に一致したAspectは、優先順位の高いものほど外側の層になる。`precedence` を指定しなければ、先に登録したものが高い。

```julia
import AspectWeaver
using AspectWeaver.Weaving: Aspect, PC, @AdviceBefore, @AdviceAfter, @AdviceAround, weave

input = quote
    work() = :done
    work()
end
order = Symbol[]
pc = PC(:execution_function; pattern=:work)
tracing = Aspect(pc, @AdviceBefore(jp -> :(() -> push!($order, :trace_before))) &
    @AdviceAfter(jp -> :(() -> push!($order, :trace_after))); name=:tracing)
auth = Aspect(pc, @AdviceAround(jp -> :(proceed -> begin
    push!($order, :auth_enter)
    value = proceed()
    push!($order, :auth_leave)
    value
end)); name=:auth)

@assert Core.eval(Module(gensym(:Default)), weave(input, [tracing, auth])) == :done
@assert order == [:trace_before, :auth_enter, :auth_leave, :trace_after]

empty!(order)
output = weave(input, [tracing, auth]; precedence=[:auth => :tracing])
@assert Core.eval(Module(gensym(:AuthFirst)), output) == :done
@assert order == [:auth_enter, :trace_before, :trace_after, :auth_leave]
```

`precedence=[:auth => :tracing]` で `auth` を外側にすると、`tracing` のBeforeとAfterは `auth` の `proceed()` の中で実行される。層の中の順序と制約の検証は[Aspectの優先順位](advices.md#Aspectの優先順位)を参照する。

## 次の参照先

用語と処理の流れは[AspectWeaverの仕組み](architecture.md)、APIの適用範囲は[公開APIと対応表](api.md)、想定した箇所へ入らない場合の調査は[選択と生成コードの調査](debugging.md)を参照する。費用を評価する場合は、[素のJuliaとの性能比較](runtime-performance-current.md)の条件と限界を確認する。
