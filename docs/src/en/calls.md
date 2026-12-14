# Call Advice with WithArgs

[日本語](../ja/calls.md)

The WithArgs variants of Advice on a function call (call) receive the actual arguments of the call at run time. Use them to record or check arguments. Unlike Before and the other Advice that receive no arguments, they evaluate the callee and the arguments before the Advice, so there are conditions on the forms of call and the scope of input for which the evaluation order can be preserved. This page explains that supported scope and the forms of the information received.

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

The callback receives `(refs, info)`. `info` holds the argument values. `refs` is the reference information when the callee is a reference, as in `obj.method(x)` or `fs[i](x)`, and is empty for a call by name alone such as `pad(...)`. For the arguments of each kind of Advice, see [Arguments a callback receives](advices.md#Arguments-a-callback-receives).

The callee and the arguments are evaluated under Julia's rules in the scope that contains the original call. A WithArgs Advice receives the evaluated values. `info.args` becomes a Tuple of the positional arguments, and `info.kargs` becomes a NamedTuple of the keyword arguments. A splat contains the expanded values. For `ccall`, `cglobal` and `llvmcall`, the callee and the arguments are lowering-time syntax, so WithArgs Advice and Around raise `ArgumentError` at selection time. The same applies to qualified names such as `Base.ccall` and `GlobalRef(Base, :llvmcall)`. Ordinary Advice that receives no values can be used.

When surrounding bindings are needed, pass complete input and specify `call_scope=:complete`.

With `call_scope=:complete`, default argument expressions are analyzed too. Julia evaluates defaults in methods other than the body, so an outer local variable that a default reads, assigns or refers to from a closure is treated as captured. A positional default can refer to the earlier positional arguments, and a keyword default to all positional arguments and the earlier keyword arguments. A name equal to a later argument or to a local variable of the body, and the name of a destructured argument, refer to the outer variable. A closure in a default that refers to an argument does not capture the argument of the body. Constructs that are not analyzed inside a default (comprehensions, generators, `try`, macro calls and so on) and `local` and `global` declarations written directly in a default leave the outer captures undetermined, so the outer calls are also rejected. Signatures with a return type annotation or `where` are rejected likewise.

| Call form | Support (when the conditions of [Call Advice input scope](weave.md#Call-Advice-input-scope) are met) |
| :--- | :--- |
| `f(x)`, `f(; x)`, `f(; x=1)` | Supported |
| Splat of positional and keyword arguments, and mixtures of them | Supported. Expansion follows Julia's call rules |
| `f(x::T)` | Supported. The type assertion is executed |
| `factory()(x)` | Supported. The callee is evaluated before the arguments |
| `Module.f(x)` | Supported. The name is matched on the base `Module`, and the reference information is `.f` |
| `map(xs) do x ... end`, nested calls | Supported |
| A keyword written with `=>`, as in `f(; :a => 1)` | The `=>` call can be selected, but Advice cannot be applied to it. Strict mode raises an `ArgumentError`; lenient mode records a diagnostic and skips it. Write the keyword as `name=value` |
| Reference Advice on the callee `s.fn` of `s.fn(x; k=1)` | Unsupported. Julia reads the callee of a keyword call after the arguments, so the order cannot be kept. Select the call instead |
| `fs[i](x)`, `arrays[1][end](x)` | Supported. The target and the indices are evaluated once each, and the resolved indices are included in the reference information |
| `Ref{Int}(x)`, `Vector{T}(undef, n)` | Supported. The type application is kept as written, and the type arguments are evaluated once each before the value arguments. The name is matched by the text of the type application, as in `pattern="Ref{Int}"` |
| `(f::T)(x)`, `(fs[i]::T)(x)` | Supported. The type assertion is evaluated and checked before the value arguments. The name is matched on the base `f` or `fs` |
| WithArgs Advice on broadcast forms | Not supported ([Broadcast selection and Advice](pointcuts.md#Broadcast-selection-and-Advice)) |

Argument expressions are not moved into a new let, so the local/global bindings referenced by assignments inside the arguments are preserved. The point at which the callee is read follows the Julia version, the original capture and the call syntax. Once the callee and the arguments are determined and control enters the Advice, reassigning `f` in that Advice does not change the callee of the current call.

`refs` is the sequence of reference information going outward from the base; a field becomes `(type=:field, value=:name)` and an index becomes `(type=:index, value=resolved_index)`. Values of multiple indices and splats are represented as tuples. If an exception occurs while evaluating the callee or the arguments, both `refs` and `info` passed to the completion Advice are `nothing`.

## Type-preserving argument information

For call and execution, omitting the form of a WithArgs macro uses `:typed`. In this form `info.args` is a Tuple and `info.kargs` is a NamedTuple, and the `refs` of a call is also a Tuple. The index `value` and the order of positional arguments are the same, and a call's splat contains the expanded values.

Execution information corresponds to the formal parameters. For example, in `work(x, xs...; k=3, kwargs...)` the second element of `info.args` is a Tuple of the whole `xs`, and extra keywords are kept together in `info.kargs.kwargs`. An explicit `:mutable` also works per formal parameter, and keywords are read from `info.kargs[:kwargs]`. A keyword whose name is only underscores, such as `_` or `__`, is not in `info.kargs`, because Julia cannot read its value. The keyword keeps its public name, so callers can pass it as before.

```julia
using AspectWeaver
before = @AdviceBeforeWithArgs :typed (jp -> :((refs, info) -> println(info.args[1])))
after = @AdviceAfterWithArgs :typed (jp -> :((refs, info) -> println(info.kargs)))
execution = @AdviceBeforeWithArgs :typed (jp -> :(info -> println(info.args)))
```

When weaving the call `before`/`after` into a fragment, the `println` in the generated expression also becomes a name that references an outer binding, so pass complete input or make the binding explicit with `GlobalRef` ([Call Advice input scope](weave.md#Call-Advice-input-scope)).

The same leading specifier can also be used with `@AdviceAfterReturningWithArgs` and `@AdviceAfterThrowingWithArgs`. The number of arguments of the generator and of the runtime callback does not change. To use the mutable form, specify `:mutable` explicitly, as in `@AdviceBeforeWithArgs :mutable (jp -> ...)`. For `:typed` on reference reads, assignment and update assignment, see [References and assignment](references.md). `:typed` on any other joinpoint, and an undefined form name, are `ArgumentError`.

The elements of a Tuple/NamedTuple are the evaluated values themselves; no deep copy is made. For example, if `info.args[1]` is an array, mutating the elements of that array is visible to the target function even in the type-preserving form. Advice in the mutable form and in the type-preserving form can be used together at the same position. The argument evaluation order, the `nothing` passed for an exception during evaluation, and the order of completion Advice are common to both forms.

With an explicit `:mutable`, the argument array of a call is a new Vector with the same element type and contents as `collect`. Replacing elements of that array or dictionary inside an Advice still passes the original evaluated arguments to the target. Without keyword arguments, `info.kargs` is a shared, read-only empty `Base.ImmutableDict`, and adding an entry raises `MethodError`. Advice that writes to `info.kargs` first makes its own dictionary with `Dict(info.kargs)`.

Allocations and execution time depend on the Advice, the body and Julia's optimizations; allocation-free execution is not guaranteed on all paths, even in the type-preserving form. For current measurements, see [Performance comparison with plain Julia](runtime-performance-current.md).
