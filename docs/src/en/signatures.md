# Function argument conditions

[日本語](../ja/signatures.md)

`@PointcutExecutionFunction(:f, condition)` matches the argument syntax written in a function definition. It does not check runtime values or types, or method dispatch. Omitting the condition or passing `nothing` places no constraint on the arguments, and passing `[]` matches only definitions without arguments.

The three dedicated macros for anonymous functions ([Selecting anonymous functions by source syntax](pointcuts.md#Selecting-anonymous-functions-by-source-syntax)) take the same condition as their first argument. For example, `@PointcutExecutionArrow([AType(:Int, :x)])` matches `x::Int -> ...`.

Write one helper for each argument declaration, and pass them as a Vector in the order of the declarations. Choose the helper by the kind of argument and by whether the type annotation is matched.

| Kind of argument | Any type annotation | Matches the type annotation |
| :--- | :--- | :--- |
| Positional argument `x` | `AAny(name=nothing)` | `AType(type, name=nothing)` |
| Variadic positional argument `xs...` | `VAAny(name=nothing)` | `VAType(type, name=nothing)` |
| Keyword argument `; key` | `KAAny(name)` | `KAType(type, name)` |
| Variadic keyword argument `; kwargs...` | `KVAAny(name)` | `KVAType(type, name)` |

Every helper takes the `hasdefault` keyword (default `false`), which requires the presence or absence of a default value. Passing `nothing` as `name` accepts any name.

| Example condition | Matching definition | Non-matching definition |
| :--- | :--- | :--- |
| `[AAny(:x)]` | `f(x)` | `f(y)` |
| `[AAny()]` | `f(x::Int)` | `f(x,y)` |
| `[AType(:Int)]` | `f(x::Int)` | `f(x::Float64)` |
| `[AAny(hasdefault=true)]` | `f(x=1)` | `f(x)` |
| `[VAAny()]` | `f(xs...)` | `f(xs)` |
| `[KAAny(:key)]` | `f(; key)` | `f(key)` |
| `[KAType(:Int, :key; hasdefault=true)]` | `f(; key::Int=1)` | `f(; key::Int)` |
| `[KVAAny(:kwargs)]` | `f(; kwargs...)` | `f(; kwargs)` |

The number of conditions must equal the number of argument declarations in the definition. Positional arguments are distinguished by order, and keyword arguments are normalized to name order. Parts with the name or type omitted become wildcards, but whether an argument is variadic and whether it has a default value must match. The default value itself is not compared. To require only one keyword declaration without constraining the other arguments, use the condition `HasKeyword`, as in `PC(:execution_function) & HasKeyword(:timeout)` ([Selecting by keyword declaration](pointcuts.md#Selecting-by-keyword-declaration)).

A keyword argument condition whose name is `nothing` (such as `KAAny(nothing)`) is assigned to a declaration whose name no named keyword argument condition gives. A named condition is assigned to the declaration of its name, and no declaration is assigned two conditions. Whether an argument is variadic, whether it has a default value, and its type are compared with the declaration assigned, and the definition matches when every condition can be assigned to a distinct declaration by these rules. Therefore `[KAAny(:x), KAAny(nothing)]` matches both `f(; x, y)` and `f(; y, x)`, and `[KAAny(:z), KAAny(nothing)]` does not match `f(; x, y)`. Neither the order in which the conditions are written nor the order of the declared names changes the result.

A condition whose name is `nothing` (a condition that omits the name, such as `AAny()`) accepts any name, but a condition that gives `Symbol("")` explicitly matches only an argument declared with the name `var""`. Therefore `[AAny(Symbol(""))]` matches `f(var"")` and does not match the unnamed `f(::Int)`. The same holds for keyword argument conditions. The `arg1_name` attribute in the XML index holds the empty String for an unnamed argument as well, so the `arg1_hasname` attribute (`'true'` or `'false'`) tells whether the argument has a name.

A type condition can be given as a Symbol or as quoted type syntax. `AType(:(Vector{Int}))` matches `x :: Vector{ Int }` and does not depend on whitespace or display parentheses. Aliases such as `Int` and `Int64` are never resolved at run time. Passing a type object uses the name of that type, so `AType(Int)` matches the syntax `Int64`. Types with type parameters, Union, UnionAll and `Tuple{}`, whose name is `Tuple`, cannot be represented by a single name, so they are not accepted as type objects and `ArgumentError` is returned. The types of functions such as `typeof(sin)` and of anonymous functions also return `ArgumentError`, because their names are generated names such as `#sin` that match neither a written annotation nor a binding. Pass quoted syntax, as in `AType(:(Vector{Int}))` or `AType(:(typeof(sin)))`. `RuntimeArgs` treats type objects by the same rules.

`@nospecialize(x)` and `@specialize(x)` around an argument declaration in a signature are recognized as Base specialization annotations, and the declaration inside them is matched. The forms qualified with `Base.` or `Core.` and the form without parentheses, such as `@nospecialize x`, are treated the same. Therefore `[AAny(:x)]` matches `f(@nospecialize(x))`, `[AType(:Real, :z)]` matches `f(@nospecialize(z::Real))`, and `[VAAny(:xs)]` matches `f(@nospecialize(xs...))`. A default value written either as `@nospecialize(x = 1)` or as `@nospecialize(x) = 1` makes an argument with a default value, and the keyword argument `f(; @nospecialize(k = 1))` follows the same rules. Other macros, and a form that writes several names such as `@nospecialize(x, y)`, are not expanded and are treated as unnamed declarations. WithArgs and Around execution Advice also receive annotated arguments by name, and the generated method keeps the original annotations. The macro-expanded `Expr(:meta, :nospecialize, x)` is an unnamed declaration, so WithArgs and Around execution Advice on it raise an `ArgumentError` (an `:unsupported` diagnostic when not strict).

```julia
using AspectWeaver
code = :(relaxed(@nospecialize(x), @nospecialize(z::Real)) = (x, z))
selected(args) = length(
    select_joinpoints(code, @PointcutExecutionFunction(:relaxed, args)).occurrences
)
@assert selected([AAny(:x), AType(:Real, :z)]) == 1
@assert selected([AAny(:y), AType(:Real, :z)]) == 0
```

The `hasdefault` of the helpers that take a type defaults to `false`. For typed variadic keyword arguments, use `KVAType(T, name)`. Every helper returns a common `ArgumentSpec`.

The arguments of lambdas and do blocks are indexed with the same attributes. In `(a, b=1) -> ...`, `b=1` is the argument `b` with a default value, and in `(a; b=1) -> ...`, `b` is a keyword argument. `@PointcutXPath("//function[not(@name)]")` selects only anonymous functions, and can be narrowed with attributes such as `[@argcount='1']` or `[@arg1_type='s:Int']`. The value of a type attribute is the syntax of the type annotation written as a string, and a type name given as a Symbol is prefixed with `s:`. Therefore `x::Int` matches `'s:Int'` and does not match `'Int'`. A `\`, `(`, `)` or `,` in a name is preceded by `\` (`var"a,b"` becomes `'s:a\,b'`). When a name is matched by String, an empty String also matches anonymous functions. For how this differs from omitting the name condition of `execution_function` and from an empty `NamePrefix`, see [`Pointcut` factory](pointcuts.md#Pointcut-factory).

```julia
using AspectWeaver
code = :(g = (x::Int) -> x)
selected(xpath) = length(select_joinpoints(code, @PointcutXPath(xpath)).occurrences)
@assert selected("//function[not(@name)][@arg1_type='s:Int']") == 1
@assert selected("//function[not(@name)][@arg1_type='Int']") == 0
```

WithArgs Advice also supports unnamed typed arguments such as `f(::Int)` and passes the value to `info.args`. Type annotations, `where` and the dispatch of the original method are preserved, and the joinpoint the generator receives keeps the original syntax of the unnamed argument. The generated method gives generated names to unnamed and `_` arguments, so under WithArgs and Around the argument names that `methods` displays differ from the original method; dispatch is unchanged.

## Runtime information for destructured arguments

Both NoArg and WithArgs execution Advice can be used on destructured arguments of named and anonymous functions. WithArgs `info.args` has one element per positional argument declaration, and for a destructured argument the element holds the original object that was passed. No copy collecting the destructured variables is made. The default `:typed` passes argument information as a Tuple, and an explicit `:mutable` passes it as a Vector.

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

Ordinary `function f(...) ... end` and the short form `f(...) = ...` handle nested Tuple patterns, argument type annotations, default values, variadic arguments, `where` and return type annotations. Anonymous functions can also use argument declarations that the Julia version in use accepts for that syntax. Anonymous `function (...)::T` is rejected by Julia itself, so it cannot be used as syntax for adding a return type annotation. Property destructuring `(; a, b)`, including the annotated `(; a, b)::NamedTuple`, follows the same rules as tuple destructuring.

When WithArgs is involved, after default values are evaluated and the method is dispatched, the return type expression is evaluated, the arguments are destructured once in declaration order, and then Before Advice runs. The destructured variables become local variables of the function. If argument evaluation, dispatch, default values, evaluation of the return type, or destructuring fails, the function's execution Advice does not run. A `return` written in the return type expression leaves the method as in Julia, and neither Advice nor the body runs. When only the return type expression of a method with keywords uses `@__FUNCTION__`, Julia 1.13 returns the hidden keyword body, while woven code returns the original function. Once the body has started, return, finally, return-value type conversion and exit Advice follow the rules in [Control flow](control-flow.md).

Destructured names cannot be referenced from the default values of subsequent positional or keyword arguments. For example, the default value `x` in `f((x,y), z=x)` is resolved from the outer scope, following Julia's own rules. Even if Before Advice modifies the original input object, the local variables already destructured at that point are not recomputed.

## Execution Advice for anonymous functions

To select by original syntax, three dedicated macros are available. In XPath, `//function[@syntax='do']`, `//function[@syntax='arrow']` and `//function[@syntax='anonymous-function']` can be combined with signature attributes. For working examples of selection with dedicated macros and with OR, see [Basic Pointcuts](pointcuts.md#Selecting-anonymous-functions-by-source-syntax).

The following example receives the arguments before destructuring with `:typed` WithArgs Advice when an arrow, a `function (...)` and a do block run. The Advice does not run when the function is created; it runs on each call.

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
