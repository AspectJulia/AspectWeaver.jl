# References and assignment

[日本語](../ja/references.md)

A reference joinpoint is a read of an index or a field (`a[i]`, `obj.field`). An assignment joinpoint is a write to a variable, an array element or a field (`x = v`, `a[i] = v`, `obj.field = v`) or an updating assignment (`x += v`). The Pointcuts that select them are listed in [Kinds of Pointcut](pointcuts.md#Kinds-of-Pointcut). The WithArgs variants of Advice receive the reference information `refs` for a read, and `refs` and the right-hand side value `value` for an assignment.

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

For the arguments of each kind of Advice, see [Arguments a callback receives](advices.md#Arguments-a-callback-receives). This page explains the evaluation order and the reference information for each form, such as destructuring assignment.

WithArgs Advice also evaluates every index of an array and the reference target once each. It preserves chained references such as `A[1,2]`, `A[begin,end]`, ranges, colon, splat and `arrays[1][end]`. `begin/end` is resolved against the target of the index it belongs to.

On a read, the target object is saved first and the indices are evaluated from left to right. When an index has a splat and contains neither `begin` nor `end`, the indices are evaluated before the object, as in Julia.

A reference whose base is not a variable name, such as `factory().field`, `factory()[end]`, `(x + y).re` or `(a, a)[1]`, is a reference joinpoint without a name. The base expression is evaluated once and saved, and `begin/end` are resolved against that value. Calls and other joinpoints in the base expression can be selected as usual.

The evaluation order of assignment matches Julia. In an assignment whose last element is an index, such as `arr[idx()]=rhs()` or `o.f[i]=rhs()`, the right-hand side is evaluated first, and then the target and the indices. When assigning to a field of a computed target, as in `arr[idx()].b=rhs()`, the target `arr[idx()]` is evaluated before the right-hand side. The `x` in `x.b=rhs()` is read after the right-hand side. When the target object is not a variable name and its index contains `end`, as in `factory()[end]=rhs()` or `o.f[end]=rhs()`, the object is evaluated before the right-hand side and the indices after it. Julia evaluates `factory()` in `factory()[begin]=rhs()` twice; an assignment with WithArgs Advice evaluates it once. In an update assignment whose base is a field, such as `s.v[i] += rhs`, Julia reads the base `s.v` twice, for the read and for the write; with Advice on that base reference it is read once.

In an update assignment, the target, the indices and the old value are obtained first, and then the right-hand side is evaluated and the result of the operation is written.

In Julia 1.10, a WithArgs update assignment with `call_scope=:fragment` reads the operator after the right-hand side, because it cannot see whether the operator is a captured local variable. If the right-hand side reassigns a captured local operator, Julia reads the operator before the right-hand side, so the woven code calls a different function. Passing the whole program with `call_scope=:complete` reads it at the same point as Julia ([conditions](weave.md#Call-Advice-input-scope)).

`a[i]` or `a.x` on the left-hand side of an assignment, an update assignment or `.=` is a write destination, so it is not a reference joinpoint. Expressions that compute an index or a target (such as the `a[1]` in `a[a[1]] = v`) are ordinary reads and are targets of reference Advice.

WithArgs Advice on a destructuring assignment `x, y = rhs` receives the whole value of the right-hand side as `value`. The reference information is a sequence of `(type=:tuple, value=position)`/`(type=:field, value=name)` going outward from the variable. Because the value is assigned to the original left-hand side, variables that were not selected are also bound as in the original.

Each variable of a property destructuring `(; a, b) = rhs`, and `rest` of a slurping destructuring `x, rest... = rhs`, can also be selected as an assignment joinpoint. The type annotation of an assignment target or of a `local`/`global` declaration (`x::T = v`, `local x::T`) is treated as syntax, like the annotation of a signature, so references and calls inside it are not joinpoints. With WithArgs Advice on a global `x::T = v`, `T` is evaluated before `v`, as in Julia. A local declaration evaluates `v` first. An `x::T` or an update assignment in another position, such as a tuple element, runs and is a joinpoint. Unlike the read without an index `r[]` with `index_count = 0`, this needs no opt-in: `PC(:assignment)` without `pattern` also selects these variables, as it selects the variables of a tuple destructuring `(a, b) = rhs`. As for a tuple destructuring, the reference information is a sequence going outward from the variable: a property is `(type=:property, value=name)` and a slurping variable is `(type=:rest, value=position)`. The position is the position in the tuple of the left-hand side, so in `front..., z = rhs`, `front` is `(type=:rest, value=1)` and `z` is `(type=:tuple, value=2)`. The `c` of `(x, (; c)) = rhs` is `(type=:property, value=:c)` followed by `(type=:tuple, value=2)`. When the collected value is destructured further or assigned to a field, as in `(u, (v, w)...) = rhs` or `(k, o.f...) = rhs`, the steps are listed by the same rule. WithArgs Advice evaluates the right-hand side once and receives the whole value as `value`. Julia then destructures it into the original left-hand side, so `getproperty` and `iterate` are called the same number of times and in the same order as in the original code. The type annotations of `(; a::Int) = rhs` and `x, rest::Tuple... = rhs` are matched as the `type` condition of that variable only.

In the XML `ref` attribute, a property is written `(;%)` and a slurping variable `(,...%)`. Because `...` is written before the target, `PC(:assignment_struct)` matches only when the elements are collected into a field, as in `(k, o.f...) = rhs`, and `PC(:assignment_array)` matches neither. A target without a name, as in `(n, f().g...) = rhs`, and `_...` are not selected.

In a destructuring assignment whose elements contain indices, such as `a[1], c = rhs` or `i, a[i] = rhs`, each element's indices are evaluated after the right-hand side and after the assignments to the earlier elements, as in Julia. The Advice runs before the assignment, so the reference information of such an index is `(type=:index, value=nothing)`, meaning unresolved. The evaluation order is not changed, so `a[i]` in `i, a[i] = rhs` uses `i` after its assignment.

WithArgs Advice on a destructured update assignment of variables only, `(x, y) += rhs`, receives the reference information, the right-hand side value `value` and the operator `op`, as for an ordinary update assignment. The reference information is the position of each variable, `(type=:tuple, value=position)`. As in Julia, the old tuple `(x, y)` is read before the right-hand side, and the result of the operation is destructured into the variables.

In WithArgs reference information, the `value` of a single index is that index, and the `value` of multiple indices is a tuple. An index of a destructuring element is `nothing`, as described above. Index expressions are not re-evaluated for the Advice.

## Type-preserving assignment information

For assignment and update assignment, omitting the form of a WithArgs macro gives `:typed`, and `refs` is passed as a Tuple. The `(type, value)` of each element, the `value` of the whole right-hand side and the update operator Symbol `op` are the same as with an explicit `:mutable`. It can be used for direct arrays/fields, chained references, simple variables, destructuring assignments and destructured update assignments of variables only. In an assignment with a splat in the last index, the index expression is evaluated before the right-hand side, as in Julia, and expanded after the right-hand side. In an update assignment, the getter and the setter each expand the original iterator, and the indices resolved by the getter are passed in the reference information.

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

Container sharing is the same as in the [type-preserving form for calls](calls.md#Type-preserving-argument-information): the Tuple does not deep-copy right-hand-side or index values. Adding to or replacing elements of the vector of an explicit `:mutable` changes neither the assignment destination nor the values passed to the type-preserving form. For performance, see [Performance comparison with plain Julia](runtime-performance-current.md).

If evaluation of the target, the indices or the right-hand side fails partway, the completion Advice receives `nothing` for each piece of additional information. When the Before after resolution, the operation, the setter or AfterReturning fails, the resolved information is passed.

A destructured update assignment whose elements contain indices or fields produces an unsupported diagnostic with a reason in both forms. Assignments to an unnamed base, such as `factory().field = rhs` and `factory()[i] += rhs`, can also be selected in both forms. The base expression is evaluated once.

## Type-preserving read information

For reference reads as well, omitting the form of the four WithArgs macros gives `:typed`, and `refs` becomes a Tuple. Before and After receive `refs`, AfterReturning receives `value, refs`, and AfterThrowing receives `exception, refs`. Multiple indices, `begin/end`, ranges, colon, splat, chained references and fields are supported, and the target and the indices are evaluated once each in the same order as the mutable form.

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

Container sharing is the same as for assignment. If resolving the target, the indices or an intermediate chained reference fails, the `refs` of the completion Advice is `nothing`. When the Before after resolution, the final getter or AfterReturning fails, the resolved information is passed.

A reference with an unnamed base follows the same rules in both forms. Its `refs` contain only the fields and indices outside the base. For example, in the mutable form the `refs` of `factory()[end]` are `[(type=:index, value=last index)]`.

When both the inner and outer references of `a[1][end]` are selected with `//ref`, the result of the inner reference becomes the base of the outer one, and the outer `refs` contain only the part outside the inner reference. To receive the whole chain in one outer reference, select only the outer reference, as in `//ref[not(ancestor::ref)]`.
