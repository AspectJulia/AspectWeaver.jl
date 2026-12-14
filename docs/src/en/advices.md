# Advice

[日本語](../ja/advices.md)

Advice is the processing added at the joinpoints a Pointcut selects. The first half of this page explains the kinds of Advice, how to write them, the arguments a callback receives, and how to create an Aspect. The second half gives the detailed rules for Around, `@generated` functions, adding expressions and precedence. For how to select joinpoints, see [Selecting Pointcuts](pointcuts.md).

## Kinds of Advice

Advice is created with a macro for each point at which it runs.

| Macro | When it runs | Typical use |
| :--- | :--- | :--- |
| `@AdviceBefore` | Before the target starts | Recording, checking preconditions |
| `@AdviceAfterReturning` | After the target ends normally; receives the resulting value | Recording and checking return values |
| `@AdviceAfterThrowing` | When the target throws; receives the exception | Recording exceptions |
| `@AdviceAfter` | When the target ends, both on normal exit and on an exception | Cleanup |
| `@AdviceAfterCompletion` | After the exit Advice above has been processed; receives the final state of the layer | Checking the outcome in one place ([Receiving the final state of a layer](control-flow.md#Receiving-the-final-state-of-a-layer)) |
| `@AdviceAround` | Runs in place of the target and calls the original processing through `proceed` | Changing return values, caching, retrying, replacing ([Around](#Around)) |
| `@AdviceRewrite` | Replaces the selected expression with another at weaving time | Transforming syntax ([Replacing an expression](#Replacing-an-expression)) |
| `@AdviceAppendFront`／`@AdviceAppendBack` | Adds an expression before／after the selected expression at weaving time | Inserting expressions ([Adding expressions and composing Advice](#Adding-expressions-and-composing-Advice)) |
| `@AdviceNothing` | Adds nothing | Checking only the number of selections |

Before, AfterReturning, AfterThrowing, After and Around have a `WithArgs` variant (such as `@AdviceBeforeWithArgs`) that receives runtime arguments and other information. Each macro also has short names such as `@ADBefore` (in the same form as the table in [Pointcut factory](pointcuts.md#Pointcut-factory)).

Which Advice can be used depends on the selected syntax.

| Selected syntax | Usable Advice |
| :--- | :--- |
| Function call (call), execution of a function body (execution) | All. The WithArgs variants and Around cannot be used on broadcast calls |
| Assignment, updating assignment, reference | Before, exit Advice, their WithArgs variants, Rewrite and Append. Around cannot be used |
| for, generator | Before, exit Advice, Rewrite and Append |
| struct | Before, exit Advice, Rewrite and Append |
| module | Before, Rewrite and Append |

The constraints for each syntax are in [Pointcut supported scope](pointcuts.md#Supported-scope) and [Supported targets and unsupported syntax](#Supported-targets-and-unsupported-syntax).

## Generators and callbacks

The argument of an Advice macro is a function called a generator. A generator is called at weaving time, once for each selected joinpoint. It receives the joinpoint information `jp` and returns an `Expr` that represents the function called at run time (the callback). The callback is called each time the woven code passes that joinpoint.

The following example attaches four kinds of Advice to the body of the function `divide`. Advice of different kinds is combined into one with `&`.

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

AfterThrowing does not stop the exception. When the callback ends normally, the same exception is thrown again to the caller. For the paths taken when an exception occurs, see [Advice at exit](control-flow.md).

Inside a generator, information obtained from `jp` can be embedded in the expression. The following example turns the name of each selected call into a string at weaving time and embeds it in the callback.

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
    label = string("call ", jp.name)   # evaluated at weaving time, once per selected call
    :(() -> push!(log, $label))        # called at run time, each time that call is reached
end)
pc = @PointcutCallFunction(:load) | @PointcutCallFunction(:save)
output = weave(code, [Aspect(pc, trace)])
@assert Core.eval(Module(gensym(:Generator)), output) == ["call save", "call load"]
```

In `save(load(1))`, the Before of the outer call to `save` runs first, and the argument `load(1)` is evaluated after it.

A name written in the callback expression (`log` in the example) is resolved where the woven code is evaluated. To use a value from the side that wrote the Advice, embed it in the expression with `$`. For when to use which, see [Where the counter lives](usage-patterns.md#Where-the-counter-lives).

## Arguments a callback receives

The callback of an Advice that receives no argument information takes the following arguments.

| Advice | Form of the callback | Value received |
| :--- | :--- | :--- |
| Before, After | `() -> ...` | None |
| AfterReturning | `value -> ...` | The result of the target: the value of the call for a call, the return value for an execution, the assigned value for an assignment, and `nothing` for a for loop or a struct |
| AfterThrowing | `exception -> ...` | The thrown exception |
| AfterCompletion | `event -> ...` | One of `Returned`, `Threw` and `Transferred` |
| Around | `proceed -> ...` | `proceed`, which calls the original processing |

The return value of a callback is not used. The exception is Around, whose return value becomes the result of the joinpoint.

The callback of a `WithArgs` variant receives runtime information about the joinpoint after the arguments above. The additional arguments depend on the selected syntax.

| Selected syntax | Before, After | AfterReturning | AfterThrowing | Around |
| :--- | :--- | :--- | :--- | :--- |
| call | `(refs, info)` | `(value, refs, info)` | `(exception, refs, info)` | `(proceed, refs, info)` |
| execution | `info` | `(value, info)` | `(exception, info)` | `(proceed, info)` |
| reference | `refs` | `(value, refs)` | `(exception, refs)` | Not applicable |
| assignment | `(refs, value)` | `(result, refs, value)` | `(exception, refs, value)` | Not applicable |
| updating assignment | `(refs, value, op)` | `(result, refs, value, op)` | `(exception, refs, value, op)` | Not applicable |

| Argument | Contents |
| :--- | :--- |
| `info` | The argument values. `info.args` is a Tuple of the positional arguments and `info.kargs` is a NamedTuple of the keyword arguments |
| `refs` | The chain of references from the base variable outward: `((type=:index, value=1),)` for `a[1]`, `((type=:field, value=:x),)` for `obj.x`, and empty for a call without references such as `f(1)` |
| `value` | The value of the right-hand side of the assignment |
| `op` | The operator Symbol of an updating assignment, `:+` for `x += 1` |
| `result` | The value after the assignment |

The following example attaches a WithArgs Advice to both the call and the execution of the same function.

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

The WithArgs variants and Around on a call evaluate the callee and the arguments before the Advice. To check that the original evaluation order can be preserved, there are conditions on the scope of the input passed to weaving. In this example the callback refers to `seen` inside the input, so the whole input is passed with `call_scope = :complete`. For the conditions, see [Call Advice input scope](weave.md#Call-Advice-input-scope). Advice on an execution has no such condition.

By default, `info` and `refs` are passed as a type-preserving Tuple and NamedTuple (`:typed`). To receive a Vector and a Dict, specify `:mutable`, as in `@AdviceBeforeWithArgs :mutable (jp -> ...)`. For the differences between the forms and the details for each syntax, see [Call Advice with WithArgs](calls.md) and [References and assignment](references.md).

## The joinpoint a generator receives

The generator argument `jp` holds static information about the selected syntax. Every type has the following two fields.

| Field | Contents |
| :--- | :--- |
| `pointcut` | The Pointcut that selected the joinpoint |
| `original_full_expr` | The whole selected expression |

The other fields depend on the selected syntax.

| Selected syntax | Type of `jp` | Fields |
| :--- | :--- | :--- |
| Function call | `JoinPointCallFunction` | `name`, `referers`, `original_arg_exprs` (the argument expressions) |
| Execution of a function body (including anonymous functions) | `JoinPointExecutionFunction` | `name` (`nothing` for an anonymous function), `original_arg_exprs` (the argument declarations), `original_body_expr` (the body) |
| Assignment | `JoinPointAssignment` | `name`, `referers`, `original_value_expr` (the right-hand side expression) |
| Updating assignment | `JoinPointReferenceAssignment` | The fields of an assignment, and `op` (the operator Symbol) |
| Reference | `JoinPointReference` | `name`, `referers` |
| module, struct | `JoinPointObject` | `name`, `jptype` (`:module` or `:struct`), `flag` (not a baremodule for a module, mutable for a struct), `original_body_expr` (the body) |
| Other syntax, such as for, generator and macro calls | `JoinPointDefault` | Only the two common fields |

- `name` is the name used for matching. It is a Symbol for calls and function definitions, and the base `:M` for a qualified call such as `M.f(1)`. It is `nothing` for a call without a name (`factory()(x)`) and for an anonymous function.
- `referers` is the syntax of the indices and fields that follow the base name. It holds the element for `.f` in `M.f(1)` and for `[1]` in `a[1] = v`.
- `original_arg_exprs` is the argument list as in Julia's syntax tree. Keywords written after `;` are collected in a leading `Expr(:parameters, ...)`.
- When the joinpoint is selected with XPath, the type of `jp` is also determined by the selected syntax.
- `JoinPointAssignmentArray` and `JoinPointAssignmentStruct` are aliases of `JoinPointAssignment`, `JoinPointReferenceArray` and `JoinPointReferenceStruct` of `JoinPointReference`, and `JoinPointModule` and `JoinPointStruct` of `JoinPointObject`.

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

The position in the input (file and line) is obtained with `joinpoint_location(jp)`, described in [Locating the target in a generator](#Locating-the-target-in-a-generator).

## Creating an Aspect

`Aspect(pointcut, advice; name = nothing)` pairs one Pointcut with Advice.

- Pass one Advice macro value as `advice`. To attach several, combine them with `&`, as in `@AdviceBefore(...) & @AdviceAfter(...)`. An Aspect can hold only one Advice of each kind. Around, Rewrite, AppendFront and AppendBack use the same slot, so only one of them can be included.
- `name` is a Symbol that refers to the Aspect in precedence constraints ([Aspect precedence](#Aspect-precedence)).
- Pairing a Pointcut with Advice that cannot be used on the selected syntax results in an `ArgumentError`, either when the `Aspect` is created or at weaving time.

Weaving takes a list of Aspects. When several Aspects select the same position, each Aspect forms one layer, and the Aspect at the head of the list becomes the outer layer.

## Replacing an expression

`@AdviceRewrite` replaces the selected expression with another at weaving time. The following example replaces the call to `increment` with an expression that doubles it.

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

The generator of `@AdviceRewrite` receives `(joinpoint, original_expression)` (the joinpoint and the original expression) and returns the replacement `Expr`. This is an AST replacement at weave time and has no `proceed` that continues to the original processing at run time. Returning the original expression unchanged keeps the original processing. In execution, the original expression evaluates the original body at its function boundary and returns its value: as with `proceed()` of Around, a `return` in the body ends only that expression. Code that the replacement places after the original expression therefore runs even when the body returns explicitly, unlike the same block written with the body inlined.

## Around

The generator of `@AdviceAround` receives joinpoint information at weaving time and returns an `Expr` representing a function used at run time. That function is passed `proceed`. Calling `proceed` executes the original call (call) or the function body (execution).

### Running the call

The value returned by `proceed()` is the result of the original processing, and the value returned by the Around function becomes the final result. If `proceed` is not called, the original processing is not executed; if it is called several times, the processing is executed that many times.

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

Because the generated callback refers to `seen`, the example passes the whole input, including its definition, and specifies `call_scope=:complete` ([conditions](weave.md#Call-Advice-input-scope)).

### Handling call arguments

For regular calls and do-syntax calls, `proceed()` uses the callee, positional arguments and keyword arguments as they were. To replace the arguments, use `proceed(new_args::Tuple, new_kwargs::NamedTuple)`. An empty Tuple and NamedTuple can also be passed as replacement arguments, but the callee does not change.

The callee and each argument expression are evaluated once each before the Around function runs. No matter how many times `proceed` is called, the original expressions are not re-evaluated. If there is another Around inside, its `proceed` receives the arguments replaced by the outer one.

### Running the function body (execution)

When applied to function execution, `proceed` runs the body of the selected method with new bindings, without re-dispatching. Each call runs the function body in a new local scope. Default argument values are evaluated only once, when the function is called.

`proceed()` runs the body with the current arguments. `proceed(args::Tuple, kwargs::NamedTuple)` runs it with replaced bindings. `args` holds one value per declared positional argument; a variadic positional argument `xs...` is one Tuple element. `kwargs` holds every declared keyword argument name (including `kw...`) except names made only of underscores. The layout is the same as typed `info`, so `proceed(info.args, info.kargs)` gives the same result as `proceed()`. A mismatched count or name raises an `ArgumentError`.

Replaced values are not checked against the signature's type annotations or keyword type conditions. `where` variables keep the types fixed by the original call and do not follow the types of replaced values. Default expressions are not evaluated again. With a return type annotation, conversion applies to the value of each `proceed` and to the value that the Around function returns. An exception caught inside Around can be handled or rethrown.

Execution Advice, including plain Before, rejects a return-type expression with `ArgumentError` when a closure it creates references a local initialized in the body or an argument reassigned there. It also rejects cases where unexpanded macros or other opaque constructs prevent verification of this sharing. With `strict=false`, the Advice is left out with an `:unsupported` diagnostic. Evaluating the type and running the body in separate function calls cannot preserve the binding shared by the closure and the body. This restriction does not apply when the body only mutates elements of an array argument, or when the closure is created inside the body.

For a function with a tuple-destructuring argument (`f((a, b))`), `info` and replacement use the whole value before destructuring. Destructuring runs at the start of the body for every `proceed`, on the current values. When `proceed` is not called, nothing is destructured, so destructuring cannot fail.

With execution Advice, type inference of the function body gives the same result as for the original function. `@nospecialize`, `@specialize`, `@inline` and `@noinline` at the beginning of the body are also copied to the original method. `@nospecialize(x)` and `@specialize(x)` on an argument in the signature stay in the declaration of the original method, and are also placed on the argument of the same name of the generated function that runs the body. For `@propagate_inbounds` functions the caller's `@inbounds` is propagated into the body, except for a body run through Around's `proceed`, where bounds checks are not elided.

### Obtaining argument information

With `@AdviceAroundWithArgs`, `(proceed, refs, info)` is passed for calls and `(proceed, info)` for executions. The forms are those of [Type-preserving argument information](calls.md#Type-preserving-argument-information). When an outer Advice replaces the call arguments, inner WithArgs-form Advice also receives the replaced values, and its `info` shows the current arguments.

### Order and exit-time Advice

The Advice that one Aspect attaches at a position forms one layer, and each Advice runs at the point below. For the order of layers, see [Aspect precedence](#Aspect-precedence).

| Advice | When it runs |
| :--- | :--- |
| Before | Before the target processing starts |
| AfterReturning | After the target processing finishes normally |
| AfterThrowing | When the target processing throws an exception |
| After | When the target processing finishes |

When the Around of a higher layer calls `proceed`, the lower layers (including their Before, Around and exit Advice) and the original processing run. If `proceed` is never called, the lower layers do not run; if it is called twice, they run twice. The Before and exit Advice of the higher layer itself run once.

The `info` that exit Advice receives is the value at the time its layer was entered. For the paths taken when an exception occurs, see [Advice at exit](control-flow.md).

### Supported targets and unsupported syntax

Around can be used with regular calls (including do-syntax calls) and with executions of named and anonymous functions that have a supported argument form (including do callbacks). Tuple destructuring `f((a, b))` and property destructuring `f((; a, b))` are destructured again from the whole argument on every `proceed`. It cannot be applied to the following targets.

| Unsupported target | Examples |
| :--- | :--- |
| Call forms | broadcast, pipes whose joinpoint position is ambiguous |
| Assignment, reference and iteration syntax | assignment, update assignment, reference, for, generator expressions. The AST replacement `@AdviceRewrite` can be used |
| Execution of `@generated` functions | The returned code is fixed when it is generated and cannot hold a function that calls `proceed`. Before, After, AfterReturning and AfterThrowing can be used ([Advice on `@generated` functions](#Advice-on-@generated-functions)) |
| module／struct／macro definitions | definitions of each construct |
| Control transfer and construction | `@goto`／`@label` in the target body, `new` in inner constructors |

When the execution body holds a nested function (`function`, an arrow, a short-form method or a do-block), a `@label` in it and the `@goto` that jumps to it are accepted if both stay inside that same function. `proceed` moves the body into another function, but these `@goto`／`@label` stay inside the nested function and keep their jump target. As before, a `@goto`／`@label` in the target body itself, `new` in inner constructors (including inside a nested function) and any of these run by a quote interpolation are rejected. Only jumps closed inside a nested function are admitted; with `strict=false` the Aspect is still skipped with a diagnostic as before.

Application to calls is subject to the [input scope and supported runtime conditions](weave.md#Call-Advice-input-scope); if they cannot be confirmed, weaving stops in strict mode, and with `strict=false` application to that call is skipped with a diagnostic. For how this differs from the syntax Pointcuts can select, see [Pointcut supported scope](pointcuts.md#Supported-scope).

## Advice on `@generated` functions

Plain Before, After, AfterReturning and AfterThrowing with no arguments can be woven into `@generated function f(...) ... end`. Named positional arguments, type annotations, varargs, `where`, default values, keywords, return type annotations, and the short form `@generated f(x) = ...` are supported. The callback runs every time the function is actually called. It does not run during the generator's code generation, or from compilation or type inference alone. One execution of the public function is selected; the generator's construction code and the code inside the returned quote are not runtime selection targets. With default values Julia creates several methods, but only the full method that the others call is woven, so Before runs once per call.

After, AfterThrowing and AfterReturning wrap the code the generator returns when that code is generated. After wraps it in `try`/`finally` and AfterThrowing in `try`/`catch`. AfterReturning receives the value of the returned code, so it cannot capture the value when the returned code contains an explicit `return`; in that case an `ArgumentError` is thrown when the code is generated. A `return` in the body of a nested function (`function`, an arrow, a do-block or a short-form method) is not counted, because it leaves only that function. Argument types and `where` bounds are counted, because they are evaluated where the function is defined. Note that Julia rejects closures in code returned by a generator, so whether code containing a nested function can actually run is left to Julia. Unexpanded macros in executable positions are also rejected because their expansion may contain a `return`. A macro in the body of a nested function is not rejected, because its expansion also leaves only that function. Macros that remain quoted data are allowed; macros in executable quote interpolation are rejected. Around is not supported, because the returned code cannot hold a function that calls `proceed`. WithArgs forms of Advice cannot be used either.

Return type annotations also retain native Julia behavior; AspectWeaver adds no conversion. On Julia 1.10.12 and 1.13.1, `@generated function target(x)::Int; :x; end` returns `1.5::Float64` from `target(1.5)`, and AfterReturning receives that value. To require conversion, include `convert(Int, x)` in the code returned by the generator. If that conversion fails, AfterThrowing receives the exception.

The callback is built from `GlobalRef`s with explicit targets and literals. It is limited to the body of an arrow (no arguments for Before and After; one argument receiving the value or exception for AfterReturning and AfterThrowing), or a callable expression made of call, ref, dot, tuple, vect, curly, and block. Inside an arrow body, return, if, short-circuit logical expressions, and assignment to an external target can also be used. A call can also pass keyword arguments, written either as `record(; phase = :before)` or as `record(phase = :before)`. The keyword name is treated as part of the syntax, and its value is subject to the same restrictions as other arguments. The shorthand `record(; phase)` is allowed only when the name is the arrow's own argument. Splatting such as `kws...` is not supported. For example, pass the counter target as `GlobalRef(Main, :counter)` and the operation as `GlobalRef(Base, :+)`. Bare `Main`, `get`, and `+` are rejected as lexical names, so they are not implicitly converted to GlobalRef. Names other than the arrow's own argument, reading or reassigning the function's arguments or static parameters, sharing with unknown body locals, nested closures, macros, and similar constructs are not supported.

When a docstring (`"doc" @generated f(x) = ...` or `@doc "doc" @generated ...`) or Base's `@inline` directly wraps `@generated`, these are removed, the inner definition is woven, and the result is wrapped again in the same macros. Unqualified `@generated`, `@doc` and `@inline` are treated as the Base macros of the same names. Anonymous or destructured arguments, signatures such as callables and qualified names, definitions wrapped in other unexpanded macros, and the optional-generated form produce diagnostics. The macro-expanded form (a definition whose body branches on `Expr(:generated)`) cannot move into a frame, so every Advice on it raises an `ArgumentError` (an `:unsupported` diagnostic when not strict); weave the definition before macro expansion.

With `strict=false`, a rejected point keeps the original AST and leaves one selection, zero applications, and a diagnostic. `strict=true` throws an exception. Advice generator calls and side effects that occurred before the rejection are not undone.

## Adding expressions and composing Advice

The generators of `@AdviceAppendFront` and `@AdviceAppendBack` receive only the joinpoint and return the `Expr` to add. Front runs in the order "added expression → original expression" and returns the value of the original expression. Back runs in the order "original expression → added expression" and returns the value of the added expression. Both follow the same evaluation rules as a regular block, so if an earlier expression exits through an exception or return, the later expression is not executed. For execution, a `return` in the original body also skips the AppendBack expression, which runs only when the body reaches its last expression. The AppendBack expression is evaluated outside the function boundary of the original body, so it sees the arguments the body received, but not the body's locals or the body's reassignments of arguments. When an Around or Rewrite layer lies between the original body and the AppendBack, that layer ends normally, so the AppendBack expression runs. For execution, a `return` in the added or replacing expression leaves that Aspect's layer, and its value goes through the return type conversion and exit Advice as the layer's normal return value ([Advice at exit](control-flow.md)).

When AST Advice inserted at a call contains an explicit `return` from the caller, a `break` or `continue` targeting a loop outside the Advice, or a `@goto` to a `@label` outside the Advice, combining it with WithArgs, Around, dynamic conditions or another feature that wraps the call in an internal function is unsupported. Moving the code into that function would change the return target and leave the `break`, `continue` or `@goto` without a target, so weaving raises `ArgumentError`. Such transfers inside nested functions, arrows or do-blocks, a `break` or `continue` that stays within a loop of the added code, a `@goto` to a `@label` in the added code, and code that remains quoted data are exempt; executable quote interpolation is checked. With `strict=false`, the offending AST Advice layer is skipped with a diagnostic while the other layers are retained.

If the generator's arguments do not match, or its return value is not an `Expr`, an `ArgumentError` is raised. An exception inside the generator is logged, and the original exception is rethrown. Both reports include, after the Pointcut and its definition location, the number and name of the Aspect, the kind of joinpoint, the kind of the target expression, the AST position, and the file and line. For example: `... for Aspect 2 (:audit) on JoinPointCallFunction Expr(:call) at AST position (4,) in app.jl:2; got Int64`. For an Aspect without a name the name is omitted, and for an AST without line numbers the source is shown as `unknown source:?`. Execution Advice is attached to the function body, so the kind of expression is `Expr(:block)`, or `Expr(:macrocall)` for a `@generated` function. For the diagnostic fields, see [Diagnosing weave results](diagnostics.md).

Advice of different kinds, such as `Before & After`, can be composed. Composing two of the same kind raises an `ArgumentError`. Around, AppendFront and AppendBack use the same around slot. The generator is called once at weaving time for each registration of matching Advice. Even when the same Advice value is registered in several Aspects, it is generated per registration.

A single position can match several joinpoints (`|>` and `f`), as in `x |> f`. Each Advice's generator receives the joinpoint selected by its own Pointcut. Because argument information is resolved only once at that position, WithArgs Advice must be attached to the same joinpoint. If WithArgs Advice for different joinpoints overlap at the same position, an `ArgumentError` is raised.

Because the targets of all Aspects are determined first, new calls generated by Advice are not selected again in the same weaving.

## Locating the target in a generator

Inside a generator, `joinpoint_location(jp)` returns the `JoinPointLocation` of the site the generator is generating code for; `jp` is the joinpoint the generator received. `position` is the tuple of child indices in the AST that this weave selects on: the AST after Introductions, which is the `selection_input` of a `preview_weave` with the same arguments. It equals the `location.position` of `select_joinpoints(...).occurrences` on the original input only when no Introduction changes the selection input; otherwise the two differ. See [Selection and before-and-after comparison](debugging.md#Selection-and-before-and-after-comparison). `file` and `line` are present when the input has line information and `nothing` otherwise. The location is computed only when called, so a weave whose generators never call it does no extra work.

It returns `nothing` for a joinpoint built by hand, for a joinpoint a generator kept after `weave` returned (the weave tables are not kept alive), when called from a task other than the one running the generator, and for a generator run outside `weave`.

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

## Aspect precedence

The Advice that one Aspect attaches at a position forms one layer. Within a layer, Before, Around and AfterReturning run in this order, and AfterThrowing/After monitor the whole layer. AfterCompletion receives the final state of the layer outside them ([Receiving the final state of a layer](control-flow.md#Receiving-the-final-state-of-a-layer)). The layer of a higher-precedence Aspect is further outside. When Aspects are registered as `[A, B]` without constraints, the first, A, is higher, and the run order is:

1. A.Before
2. A.Around
3. B.Before
4. B.Around
5. the original processing
6. B's AfterReturning/AfterThrowing/After
7. A's AfterReturning/AfterThrowing/After

Nested expressions are matched independently.

`Aspect(pointcut, advices; name=:A)` gives a Symbol name that is unique within the registration list. When omitted, the name is `nothing`. The name is an identifier for referring to constraints in that registration list and is not registered globally.

Passing `precedence=[:A => :B]` to `weave` or `setupasp` gives A precedence over B, and at a shared position A's layer wraps B's layer.

```julia
using AspectWeaver
pc = @PointcutExecutionFunction(:work)
a = Aspect(pc, @AdviceBefore(jp -> :(() -> println("A"))); name=:A)
b = Aspect(pc, @AdviceBefore(jp -> :(() -> println("B"))); name=:B)
setupasp([a, b]; scope=@__MODULE__, precedence=[:A => :B])
```

Constraints are specified as a vector whose elements are `Symbol => Symbol` pairs. Before transformation, the names and constraints of all registrations are validated, and duplicate names, unknown names, self-constraints and cycles are rejected as `ArgumentError`. Specifying the same constraint more than once is allowed.

Within what the constraints allow, the order favors the smaller original registration position. With constraints, the relative order of pairs not directly connected by a constraint may also change.

Aspects that did not match are also included in validation and order resolution, and those that match each position are applied in the resolved order. For example, given `A => U` and `U => B`, A takes precedence over B even at positions where U does not match. The `aspect_index` in diagnostics shows the registration position before reordering. `setupasp` carries the constraints over to each of its code, source and macro entry points.

### Explaining precedence

As before, the `ArgumentError` for a cycle shows `Cyclic aspect precedence involving` followed by the names of all Aspects whose order could not be resolved, and then adds details. For each cyclic component it shows one cycle made only of input constraints, in the form `cycle A => B => A`, and after `waiting on a cycle:` it shows the Aspects that are not part of a cycle and only wait on one. For example, passing `[:A => :B, :B => :A, :B => :C]` for `A, B, C, D` gives `Cyclic aspect precedence involving A, B, C; cycle A => B => A; waiting on a cycle: C`. D has no constraints, so its order is resolved.

`explain_precedence(aspects, precedence; pair=nothing)` and `explain_precedence(snapshot; pair=nothing)` return a NamedTuple that explains the precedence without running any Advice generator. Errors in names and constraints raise the same `ArgumentError` as `weave`; only a cycle is explained instead of raised. Positions are registration positions (for a snapshot, positions in `snapshot.aspects`, the same as in `order`).

| Field | Content |
| :--- | :--- |
| `valid` | Whether a valid order exists |
| `order` | The valid order from high to low. `nothing` if there is a cycle |
| `processed` | The Aspects whose order was resolved before a cycle stopped resolution. The same as `order` if valid |
| `cyclic_components` | Among the Aspects whose order was not resolved, the strongly connected components that contain a cycle. Ascending within a component; components are in the order of their first position |
| `cycle_witnesses` | For each component, a shortest cycle `[p1, ..., pk]` through its first position. `p1 => p2`, ..., `pk => p1` are all input constraints |
| `blocked_downstream` | Among the Aspects whose order was not resolved, those that are not part of a cycle and wait on one |
| `pair` | `nothing` unless `pair` is given; otherwise the explanation for those two |

Pass a pair of names or a pair of positions as `pair=a => b`. Specify an Aspect without a name by its position. The resulting `pair` has the following fields.

- `query`: the two given positions `(a, b)`
- `path`/`reverse_path`: a shortest path that follows constraints from a to b, and from b to a. Empty if there is none
- `reason`: `:constraint` (there is a path from a to b, and a comes first because the constraints require it), `:reverse_constraint` (the reverse direction), `:cycle` (there are paths in both directions, a cycle), `:selection` (there is no path, and the relative order came from the choice) or `:unresolved` (there is no path, and there is no order because of a cycle)
- `order_positions`: the places of the two in `order`. `nothing` if there is no order
- `eligible_steps`: the step at which each became eligible: the step after all its preceding Aspects in the constraints were placed, or 1 if there are none. `nothing` if there is no order

`:selection` shows only that the constraints do not require that relative order. No path does not mean that the two could be chosen at the same time. The order is built by placing, at each step, the eligible Aspect with the earliest registration position, so at the step where the earlier one was chosen, the other one was either not yet eligible (its `eligible_steps` is later) or eligible with a later registration position. For a snapshot made by `filter_aspects(...; precedence=:project)`, the projected constraints form the paths.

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

In the last example, D was eligible from the first step, but A became eligible at the second step and was placed first because its registration position is earlier than D's.
