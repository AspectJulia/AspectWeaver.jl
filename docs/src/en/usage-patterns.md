# Usage patterns by goal

[日本語](../ja/usage-patterns.md)

To add records before and after processing, choose Before or an on-exit Advice; to change the return value or the number of executions, choose Around. The code in each section is independent: it weaves an AST with `weave` and evaluates it in an independent Module. Once the `@assert` passes, replace the target name and the Advice body. For applying weaving to existing files, see [source loading](source-api.md); for defining at the top level, see [weaving](weave.md).

## Recording

### Counting calls

Increment a counter just before the selected calls without changing the body of the target function. What is selected here are the `save_order` calls in the input AST.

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

#### Where the counter lives

The example defines the counter `calls` inside the input, but the counter does not have to be part of the woven code. The expression an Advice returns is inserted as is at the selected joinpoint, so names in it are resolved where the woven code runs, not where the Advice was written. The counter only has to be visible from that position.

| Location | Advice | Affected by a local variable of the same name |
| :--- | :--- | :--- |
| Inside the input | `:(calls[] += 1)` | Yes |
| A global in the Module that evaluates the woven code | `:(calls[] += 1)` | Yes |
| The same global, named together with its Module | `:($(GlobalRef(scope, :calls))[] += 1)` | No |
| A value on the side that writes the Advice | `:($counter[] += 1)` | No. `$` embeds the object itself in the expression |

##### A name that clashes

A name refers to the local variable visible at the joinpoint first. In the next example the target function `checkout` has its own `calls`. The Advice increments that local variable instead of the global one, and no error is raised.

```julia
import AspectWeaver
using AspectWeaver.Weaving: Aspect, PC, @AdviceBefore, weave

input = quote
    save_order(id) = id + 100
    function checkout()
        calls = Ref(100)  # a local variable of the same name in the target code
        save_order(1)
        calls[]
    end
    checkout()
end
aspect = Aspect(PC(:call_function; pattern=:save_order),
    @AdviceBefore(_ -> :(() -> (calls[] += 1))))
scope = Module(gensym(:NameClash))
Core.eval(scope, :(calls = Ref(0)))
@assert Core.eval(scope, weave(input, [aspect])) == 101  # the local `calls` was incremented
@assert Core.eval(scope, :(calls[])) == 0                # the intended counter stays 0
```

If the local variable is an integer, as in `calls = 5`, `calls[] += 1` stops with a `MethodError`. In both cases the cause lies in the target code and cannot be seen from the Advice.

##### Avoiding the clash

Embedding the object with `$` puts the object itself, not a name, into the expression. The `counter` on the Advice side is incremented whatever the local variables are called.

```julia
import AspectWeaver
using AspectWeaver.Weaving: Aspect, PC, @AdviceBefore, weave

input = quote
    save_order(id) = id + 100
    function checkout()
        calls = Ref(100)  # a local variable of the same name in the target code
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

To use a global variable, name it together with its Module with `GlobalRef`. It refers to the global in that Module even when a local variable has the same name.

```julia
import AspectWeaver
using AspectWeaver.Weaving: Aspect, PC, @AdviceBefore, weave

input = quote
    save_order(id) = id + 100
    function checkout()
        calls = Ref(100)  # a local variable of the same name in the target code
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

##### Points to note

- When you do not know what the target code contains, refer to the counter with `$` or `GlobalRef`, not by name. With a name, a local variable of the same name can make the Advice update another object without any error.
- `$` embeds the object as it is at weaving time. If you later assign another object with `counter = Ref(0)`, the woven code keeps updating the previous one.
- Embed an object whose contents can change, such as a `Ref` or a `Dict`. Embedding an integer as `$n += 1` becomes an assignment to a number and fails with the syntax error `invalid assignment location`.
- An embedded object is valid only in the process that wove the code. If you write the woven expression to a string or a file and read it in another process, refer to a global variable instead.
- When the code is called from several threads at once, `counter[] += 1` can lose increments. Embed a `Threads.Atomic{Int}` and increment it with `Threads.atomic_add!`.

Where the counter lives and which calls are counted are separate questions. Only calls in the code passed to weaving are counted. To also count calls in other files or in function bodies that were not part of the input, include that code in the input. See [Pointcut supported scope](pointcuts.md#Supported-scope).

### Logging arguments and return values

Select the function execution, record the arguments with BeforeWithArgs and the return value with AfterReturning.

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

`info.kargs` also holds the default values of omitted keyword arguments. The destination `records` is embedded in the expression with `$`. For why it is not referred to by name, see [where the counter lives](#Where-the-counter-lives); the following examples do the same. The shape of `info` is described in [type-preserving argument information](calls.md#Type-preserving-argument-information).

### Totaling execution time per function

Measure the time before and after `proceed()` with Around and add it up per function name. The function name comes from the `name` of the joinpoint the generator receives.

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

The generator is called once per selected function at weaving time, so `name` holds the name of each function. The two Pointcuts are combined with `|`. To also time runs that exit with an exception, wrap `proceed()` in `try`/`finally`.

### Recording assignments to a variable

The assignment Pointcut also selects update assignments such as `+=`. AfterReturning receives the value after the assignment.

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

In the WithArgs forms that receive the target and the right-hand side, the callback arguments differ between assignments and update assignments. See [references and assignments](references.md).

## Checking

### Checking arguments and return values

Check preconditions with BeforeWithArgs and postconditions with AfterReturning, and throw an exception when they do not hold.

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

When Before throws, the function body does not run. An exception thrown by an Advice reaches the caller just like an exception from the original processing.

### Recording exceptions and running cleanup

Observe exceptions with AfterThrowing, and use After for processing common to normal and abnormal exit. The example below checks that the caught exception is the same as the original exception and that the exit record is left on both success and failure.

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

When AfterThrowing finishes normally, the original exception is rethrown. If After itself throws, that exception takes precedence over the exception in progress, so account for failures in cleanup code in your design. [return and exceptions](control-flow.md) has the rules for each failure point.

## Controlling the original processing

### Running the original processing and changing the return value

Call the original processing with `proceed()` of Around and post-process the result. Records before and after can be combined in the same Advice.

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

The original `price(4)` returns `5`, and the Advice changes it to `10`. If `proceed` is not called, the original processing is skipped; if it is called several times, the processing runs that many times. The argument expressions of the call are evaluated once before Around. For restrictions on argument replacement and execution, see [Around](advices.md#Around).

The example passes the whole input, including `events`, which the Advice refers to, so it specifies `call_scope=:complete` ([conditions](weave.md#Call-Advice-input-scope)).

### Caching results

If a result for the same arguments is already stored, return it without calling `proceed`.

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

Advice on an execution also applies to the recursive calls inside the body. Without the cache, `fib(60)` would not finish in a practical time. The key `info.args` is the Tuple of positional arguments.

### Retrying a failed call

Calling `proceed` several times runs the original processing that many times.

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

When an Around on a call returns a function containing `for` or `try`, the default `call_scope=:fragment` rejects it. This example passes a complete top-level input and specifies `call_scope=:complete`. See [call Advice input scope](weave.md#Call-Advice-input-scope) for the conditions.

### Replacing a dependency in tests

An Around that does not call `proceed` runs instead of the original processing. It can replace calls that cannot run in tests, such as sending over the network.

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

The argument `user` is a variable, so call WithArgs needs `call_scope=:complete`. The definition of `send_mail` does not change, so calls from code that was not woven still run the original.

## Narrowing targets

### Limiting to inside a module

Of the calls selected with `|`, keep only those written inside `Shop.Storage` by adding `WithinModule` with `&`.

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

The `save` in `Api` is not selected. For limiting to a function body with `Within(PC(:execution_function; pattern=:work))`, and for conditions on name prefixes and tags, see [combining conditions](pointcuts.md#Combining-conditions).

### Excluding broadcasts

With `Broadcasting(false)`, broadcasts such as `scale.(xs)` are excluded and only ordinary calls are selected.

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

If a broadcast of the same name exists, WithArgs and Around fail at that location. Excluding it with this condition lets them apply to the ordinary calls only. For the Advice that can apply to broadcasts, see [broadcast selection and Advice](pointcuts.md#Broadcast-selection-and-Advice).

### Checking targets and the generated AST before execution

Running selection and preview first lets you narrow conditions such as names and argument counts before execution. preview runs the Advice generators but does not evaluate the body of the generated program.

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

The final `Core.eval` runs the generated AST. If the selection conditions are not settled yet, use [the procedure for getting Pointcut candidates from markers](suggestions.md#Getting-Pointcut-candidates-from-marked-expressions). For repeated investigation, [prepared inputs](inspection.md) are available, and for reuse across multiple modules, [AspectBundle](aspect-bundles.md).

## Layering several Aspects

### Setting the order with precedence

When several Aspects match the same location, the one with higher precedence becomes the outer layer. Without `precedence`, the one registered first is higher.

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

With `precedence=[:auth => :tracing]`, `auth` becomes the outer layer and the Before and After of `tracing` run inside the `proceed()` of `auth`. For the order within a layer and the validation of constraints, see [Aspect precedence](advices.md#Aspect-precedence).

## Where to go next

For terms and the processing flow, see [How AspectWeaver works](architecture.md). For the scope of the API, see [Public API and support table](api.md); for investigating cases where weaving does not reach the expected location, see [Inspecting selection and generated code](debugging.md). When evaluating cost, check the conditions and limits of [Performance comparison with plain Julia](runtime-performance-current.md).
