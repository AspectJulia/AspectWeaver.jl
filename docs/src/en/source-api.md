# Source input API

[日本語](../ja/source-api.md)

This page collects the APIs that weave with a file or an AST as input.

| API | Input | Behavior |
| :--- | :--- | :--- |
| `include_weaved(scope, path)` and `@useasp` | A file; the part after `@useasp` is woven | Evaluates in `scope` and returns the value of the last expression |
| `asp_src(path)`／`asp_src_nr(path)` | A whole file | Transforms and evaluates／returns the transformed AST |
| `asp_code(expr)`／`asp_code_nr(expr)` | An `Expr` | Transforms and evaluates／returns the transformed AST |

The functions whose names start with `asp_` are created by `setupasp` in the registration Module. For `@weave` and `@asp`, which weave wrapped code in place, see [Top-level weaving](weave.md).

## Weaving a file from `@useasp` onward

To weave Advice from the middle of a file, place `@useasp` after the setup and load the file with `include_weaved`.

The following example creates `app.jl` in a temporary directory and loads it with `include_weaved`. The `@useasp` inside the string ends up at the top level of the real file.

```julia
using AspectWeaver

app_source = raw"""
using AspectWeaver
events = Symbol[]
aspects = [Aspect(@PointcutExecutionFunction(:work),
    @AdviceBefore(jp -> :(() -> push!(events, :enter))))]
setupasp(aspects; scope=@__MODULE__)

@useasp

function work(x)
    return x + 1
end
result = work(2)
@assert result == 3
@assert events == [:enter]
result
"""
mktempdir() do dir
    path = joinpath(dir, "app.jl")
    write(path, app_source)
    scope = Module(gensym(:Application))
    value = AspectWeaver.include_weaved(scope, path)
    @assert value == 3
    @assert Base.invokelatest(getfield, scope, :events) == [:enter]
end
```

`include_weaved(scope::Module, path::AbstractString)` is a loader that evaluates a file in the specified Module. Expressions before `@useasp` are evaluated once each as usual, and expressions after it are woven once each just before each one is evaluated. Definitions and global variables are placed in the specified Module, and the value of the last expression is returned. Source locations, relative paths and exception handling follow Julia's include. If there is no marker, the whole file is evaluated as usual.

In the [supported scope](introductions.md) of Introduction, conflicts between definitions during loading are detected before the expression is evaluated. Even if an error occurs midway, the side effects of the expressions evaluated so far remain.

### Splitting the loader into a file

If you split the loader into a file, create `app.jl` with the same contents and a `loader.jl` that reads it.

```julia
using AspectWeaver

app_source = raw"""
using AspectWeaver
events = Symbol[]
aspects = [Aspect(@PointcutExecutionFunction(:work),
    @AdviceBefore(jp -> :(() -> push!(events, :enter))))]
setupasp(aspects; scope=@__MODULE__)

@useasp

function work(x)
    return x + 1
end
result = work(2)
@assert result == 3
@assert events == [:enter]
result
"""

loader_source = raw"""
using AspectWeaver
scope = Module(gensym(:Application))
value = AspectWeaver.include_weaved(scope, joinpath(@__DIR__, "app.jl"))
@assert value == 3
@assert Base.invokelatest(getfield, scope, :events) == [:enter]
"""
mktempdir() do dir
    write(joinpath(dir, "app.jl"), app_source)
    loader = joinpath(dir, "loader.jl")
    write(loader, loader_source)
    Base.include(Module(gensym(:Loader)), loader)
end
```

To keep using the saved files, save the same two files to any directory and run `julia --project=/path/to/AspectWeaver loader.jl`. Replace `/path/to/AspectWeaver` with the AspectWeaver repository.

### Conditions on the marker and the registration target

`@useasp` is an argument-free marker placed on its own at the top level of the source file being loaded. It can also be written as `AspectWeaver.@useasp`. Uses that do not meet the following conditions are errors.

- Place it in a file loaded with `include_weaved`. It has no effect with a plain `julia app.jl`, `include` or REPL input.
- Place it only once in the same file. Do not place it inside a function, module, `begin` and so on. A quoted `:(@useasp)` or one inside `quote ... end` is treated as data.
- Before the marker, complete `setupasp` with `scope` set to the Module passed to the loader. The registration in the example can also be written as `@setupasp aspects`.

At the marker, the latest successful `setupasp` registration of that Module is selected. Registrations that changed `toolsetname_header` are also candidates. The selected registration is used until the end of that load, and does not switch even if another registration is created midway or by a nested load. Changes to the Aspect array passed to the selected registration are reflected in subsequent transformations.

### Loading another file from the remainder

After the marker, an unquoted literal `include("child.jl")` loads the child file through the existing preprocessing and weaves it once with the same registration. The relative path of each include is based on the parent directory of the including file. A child file loaded this way cannot contain `@useasp`.

`include(path)` with a computed path and `Base.include(...)` are outside this preprocessing, and do not carry weaving over to the child file. To place an independent marker in a child file as well, call `include_weaved` explicitly. The marker and registration selection of each call are independent.

### Transforming the loaded expressions

`include_weaved(mapexpr, scope, path)`, like `Base.include(mapexpr, scope, path)`, transforms each top-level expression of the file with `mapexpr` before it is evaluated. It can also be written as `include_weaved(scope, path) do ex ... end`. The two-argument form is the same as `include_weaved(identity, scope, path)`. The following example replaces `OFFSET` with `10` before weaving.

```julia
using AspectWeaver

app_source = raw"""
using AspectWeaver
events = Symbol[]
aspects = [Aspect(@PointcutExecutionFunction(:work),
    @AdviceBefore(jp -> :(() -> push!(events, :enter))))]
setupasp(aspects; scope=@__MODULE__)

@useasp

work(x) = x + OFFSET
work(2)
"""
replace_offset(ex) = ex === :OFFSET ? 10 :
    ex isa Expr ? Expr(ex.head, map(replace_offset, ex.args)...) : ex
mktempdir() do dir
    path = joinpath(dir, "app.jl")
    write(path, app_source)
    scope = Module(gensym(:Application))
    value = AspectWeaver.include_weaved(replace_offset, scope, path)
    @assert value == 12
    @assert Base.invokelatest(getfield, scope, :events) == [:enter]
end
```

- `mapexpr` is called once for each ordinary top-level expression of the original file, in file order. Before the marker the transformed expression is evaluated as usual, and after it the transformed expression is woven and then evaluated.
- It is not called on the `@useasp` marker or on parser error expressions. It is not called on its own results, on the expressions of child files loaded by a literal `include`, or on the expressions of a file loaded by another explicitly called `include_weaved` either. Pass that call's own `mapexpr` to the other `include_weaved`.
- A result that contains an unquoted `@useasp` is an `ArgumentError`. A literal `include("child.jl")` written in a result after the marker loads and weaves the child file, as it does when written in the original file.
- Expressions are evaluated at the line of the original expression. An exception inside `mapexpr` also becomes a `LoadError` with the file and line of the original expression.
- Introduction conflict checks use the transformed expressions, both before and after the marker. With a `mapexpr` other than `identity`, the later expressions are not read ahead at the marker, because the transformed definitions cannot be known from the expressions before transformation. In that case an original-arity constructor written after a struct that received an introduced field is a conflict error at that constructor's expression.

## Transforming whole files and ASTs

The `asp_src(path)` that `setupasp` creates in the specified scope transforms a whole file and registers it. `asp_src_nr(path)` returns the AST without registering. For a different `toolsetname_header`, read the prefix accordingly. Multiple statements and multiple modules are accepted, and the order of ordinary statements and modules is preserved. With `preserve_module=true`, the original module and the renamed module are placed in order at the original position.

The following example transforms a whole file into an AST with `asp_src_nr` and evaluates that AST. The function lives in the registration Module, so it is taken from the Module and called.

```julia
using AspectWeaver

source = """
work(x) = x + 1
work(2)
"""
mktempdir() do dir
    path = joinpath(dir, "work.jl")
    write(path, source)
    scope = Module(gensym(:WholeFile))
    events = Symbol[]
    aspects = [Aspect(@PointcutExecutionFunction(:work),
        @AdviceBefore(jp -> :(() -> push!($events, :enter))))]
    setupasp(aspects; scope = scope)
    transform = Base.invokelatest(getfield, scope, :asp_src_nr)
    output = Base.invokelatest(transform, path)
    @assert Core.eval(scope, output) == 3
    @assert events == [:enter]
end
```

The APIs that take a file use the parent directory of the absolutized input file as the base for include. Nested includes are based on the parent of each file. A literal `include` outside a top-level statement position, such as in a function body, is also resolved at transformation time, not at run time, against the parent of the file that contains it. Its child file is woven and evaluated at run time in the global scope of the Module with the child file's `SOURCE_PATH` set, as Julia's include does. `@asp` and `@asp_nr` are based on the calling file, and in a REPL with no file (`none`, `REPL[...]`) they use the working directory. `asp_code` and `asp_code_nr` use the working directory at call time.

The APIs that take code accept the AST of a single expression, block, toplevel or module. Transformation does not modify the input AST, and the same AST can be reused with a different line-number preservation setting. The outermost node of the returned AST is `:toplevel`, and it can be evaluated with `Core.eval(scope, ast)`.

### call Advice and the input scope

The registered `asp_code`, `asp_code_nr`, `asp_src` and `asp_src_nr` default to `call_scope=:fragment`, and `call_scope=:complete` can be specified with a keyword. The same applies to registrations with a changed prefix. Even an API that reads a complete file does not declare completeness automatically. For the conditions of this setting and the calls allowed in fragments, see [Scope of input passed to call Advice](weave.md#Call-Advice-input-scope).

```julia
using AspectWeaver

scope = Module(gensym(:RegisteredCall))
aspect = Aspect(@PointcutCallFunction(:identity),
    @AdviceBeforeWithArgs(jp -> :((args, info) -> 0)))
setupasp([aspect]; scope=scope)
input = quote
    function work(x)
        identity(x)
    end
    work(3)
end
transform = getfield(scope, :asp_code_nr)
output = Base.invokelatest(transform, input; call_scope=:complete)
@assert Core.eval(scope, output) == 3
```

The registration macros `@asp` and `@asp_nr` are used with the fragment default. With `@weave`, you can specify `@weave aspects call_scope=:complete begin ... end`. If a call that requires complete input is rejected by a registration macro, pass the complete lexical program as a whole to the function APIs above or to `weave`.

`include_weaved(scope, path; call_scope=:complete)` and `include_weaved(mapexpr, scope, path; call_scope=:complete)` weave each top-level statement after the marker as complete input. The default is `call_scope=:fragment`; without the keyword, each statement is transformed as a fragment. As with Julia's include, each statement is evaluated at the top level of the specified Module, so the local variables of the function that called the loader are not lexical bindings of the file. The whole statement containing the call, including function signatures and bodies, assignments and the captures of the original closures, is therefore analyzed as one complete lexical program.

```julia
using AspectWeaver

app_source = raw"""
using AspectWeaver
seen = Any[]
aspects = [Aspect(@PointcutCallFunction(:identity),
    @AdviceBeforeWithArgs(jp -> :((refs, info) -> push!(seen, info.args))))]
setupasp(aspects; scope=@__MODULE__)

@useasp

function work(x)
    identity(x)
end
work(3)
"""
mktempdir() do dir
    path = joinpath(dir, "app.jl")
    write(path, app_source)
    scope = Module(gensym(:CompleteLoader))
    value = AspectWeaver.include_weaved(scope, path; call_scope=:complete)
    @assert value == 3
    @assert Base.invokelatest(getfield, scope, :seen) == [(3,)]
end
```

- The setting also applies to the statements of child files that a statement loads with a literal `include("child.jl")`. Another explicitly called `include_weaved` follows the `call_scope` of that call.
- Macros and syntax whose completeness cannot be analyzed (unexpanded macros, calls inside a struct definition and so on) are rejected for the same reasons as when `call_scope=:complete` is passed to `weave`.
- A value other than `:fragment` and `:complete` is rejected with an `ArgumentError` before the file is read. No statement before the marker is evaluated.
