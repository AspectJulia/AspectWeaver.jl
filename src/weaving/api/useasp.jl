export include_weaved, @useasp

# The former package name stays a marker root for published sources.
const USEASP_ROOTS = (:AspectWeaver, :AspectJulia)

function is_useasp_marker(ex)
    Meta.isexpr(ex, :macrocall) || return false
    name = ex.args[1]
    name == Symbol("@useasp") || (
        Meta.isexpr(name, :.) &&
        length(name.args) == 2 &&
        (
            name.args[1] in USEASP_ROOTS || (
                Meta.isexpr(name.args[1], :.) &&
                name.args[1].args[1] in USEASP_ROOTS &&
                name.args[1].args[2:end] == [QuoteNode(:Weaving)]
            )
        ) &&
        name.args[2] == QuoteNode(Symbol("@useasp"))
    )
end

# Quoted markers are data.
contains_useasp(ex) =
    ex isa Expr &&
    !(ex.head in (:quote, :inert)) &&
    (is_useasp_marker(ex) || any(contains_useasp, ex.args))

function reject_nested_useasp(ex)
    contains_useasp(ex) && throw(
        ArgumentError(
            "@useasp must be a standalone file-top-level marker in include_weaved; inherited includes cannot contain it"
        )
    )
    nothing
end

"""Mark the remaining file for weaving when loaded by `include_weaved`."""
macro useasp(args...)
    throw(
        ArgumentError(
            "@useasp is only valid as a standalone file-top-level marker in include_weaved"
        )
    )
end

function registered_owner(scope::Module, missing_message, invalid_message)
    state, slot = registration_slot(scope)
    state === SlotAbsent && throw(ArgumentError(missing_message))
    state === SlotForeign && throw(ArgumentError(invalid_message))
    slot[]
end

"""Whether `ex` is a parser error node, `Expr(:error, ...)` or `Expr(:incomplete, ...)`,
as `Meta.parseall` returns for invalid or unfinished source."""
is_parser_error(ex) = ex isa Expr && ex.head in (:error, :incomplete)

function useasp_source_index(path)
    # Metadata only: native include remains responsible for syntax errors and eval.
    ast = try
        read_source(path)
    catch err
        is_fatal_exception(err) && rethrow()
        return nothing
    end
    Meta.isexpr(ast, :toplevel) || return nothing
    entries = Tuple{LineNumberNode, Any}[]
    location = LineNumberNode(1, Symbol(path))
    for ex in ast.args
        if ex isa LineNumberNode
            location = ex
        else
            push!(entries, (location, ex))
        end
    end
    entries
end

# Bounds of an inlined child file's statements. The weaver keeps top-level leaves
# in place, so the woven statements between them belong to that file.
struct StaticChildStart
    path::String
end
struct StaticChildEnd end

"""`static_solve_include` for one file-level statement, bounding inlined files.

A literal `include` that is itself a file-level statement is replaced by its
file's statements between `StaticChildStart` and `StaticChildEnd`, recursively;
includes nested in other syntax are expanded as `static_solve_include` does.
"""
function useasp_expand_statement(ex, dir)
    # A block of file-level statements (`begin include("x.jl") end`) keeps each literal
    # include framed as a file of its own; `weave` flattens the block. A block that
    # declares a `local` stays one statement, so its includes run as `include` runs.
    kept = Meta.isexpr(ex, :block) && any(declares_local, ex.args)
    Meta.isexpr(ex, (:block, :toplevel)) &&
        !kept &&
        return Expr(
            ex.head,
            [
                child isa LineNumberNode ? child : useasp_expand_statement(child, dir) for
                child in ex.args
            ]...
        )
    # Includes below a module or another retained statement keep StaticInclude's
    # file boundary and evaluate in the module where the generated call appears.
    is_literal_include(ex) || return static_solve_include(ex, dir; toplevel = false)
    path = literal_include_path(ex, dir)
    statements = Any[StaticChildStart(path)]
    for child in read_static_include(path).args
        push!(
            statements,
            child isa LineNumberNode ? child :
            useasp_expand_statement(child, dirname(path))
        )
    end
    push!(statements, StaticChildEnd())
    Expr(:toplevel, statements...)
end

"""The statements after `position`, with literal children inlined, read ahead.

Their source signatures let an introduction omit an original-arity constructor
that a later source constructor replaces, as weaving the whole file does. A
statement that cannot be read ahead is skipped; it reports its error when reached.
"""
function useasp_later_statements(source_index, position, dir)
    statements = Any[]
    for (_, ex) in source_index[(position+1):end]
        is_parser_error(ex) && continue
        try
            push!(statements, useasp_expand_statement(ex, dir))
        catch err
            is_fatal_exception(err) && rethrow()
        end
    end
    statements
end

"""Replace each bounded run of woven statements by a call that evaluates it as `include`."""
function group_static_children(scope::Module, woven::Expr)
    stack = [Any[]]
    paths = String[]
    for statement in woven.args
        if statement isa StaticChildStart
            push!(paths, statement.path)
            push!(stack, Any[])
        elseif statement isa StaticChildEnd
            body = Expr(:toplevel, pop!(stack)...)
            push!(
                stack[end],
                :($include_static_child($scope, $(pop!(paths)), $(QuoteNode(body))))
            )
        else
            push!(stack[end], statement)
        end
    end
    Expr(:toplevel, only(stack)...)
end

"""Evaluate an inlined file's woven statements with the environment `include` sets.

As `Base.include`, `SOURCE_PATH` names the file while its statements run and is
restored afterwards, each statement is evaluated in the latest world, and a
failure is wrapped in a `LoadError` at the failing statement.
"""
function include_static_child(scope::Module, path::String, body::Expr)
    # Saved before the callbacks, as `Base.include` saves it.
    previous = task_local_save(:SOURCE_PATH)
    # Callback failures belong to the caller, before the child's LoadError boundary.
    for callback in Base.include_callbacks
        Base.invokelatest(callback, scope, path)
    end
    previous.storage[:SOURCE_PATH] = path
    try
        location = LineNumberNode(1, Symbol(path))
        result = nothing
        try
            for statement in body.args
                if statement isa LineNumberNode
                    location = statement
                    continue
                end
                result = Core.eval(scope, Expr(:toplevel, location, statement))
            end
        catch err
            rethrow(LoadError(path, location.line, err))
        end
        result
    finally
        task_local_restore!(previous)
    end
end

"""
    include_weaved(scope::Module, path::AbstractString; call_scope=:fragment)
    include_weaved(mapexpr::Function, scope::Module, path::AbstractString; call_scope=:fragment)

Load a file in `scope`, weaving expressions after its standalone `@useasp` marker.

The latest successful `setupasp(...; scope)` registration, including a custom
toolset header, is captured at the marker. Without a marker the file is loaded
normally. Literal bare `include("child.jl")` in the woven suffix inherits weaving;
such children cannot contain a marker. Other include forms retain their normal
behavior. Each explicit `include_weaved` call has independent activation state.

Executing an inherited child notifies `Base.include_callbacks` in registration
order and in the latest world, before changing `SOURCE_PATH` or evaluating the
child. Repeated runtime includes notify on every execution; inspection and
read-ahead do not notify. This experimental Julia hook reports file execution,
not support for reapplying advice when an external tool reloads a file. Direct
`weave` can inline file-level includes without this execution boundary.

`mapexpr` is called once on each ordinary top-level expression of the file, in
order, before and after the marker, and its result is evaluated, or woven and
evaluated, in place of the expression. It is not called on the marker, on
parser error expressions, on its own results, or on the expressions of included
files. Its result cannot contain an unquoted `@useasp`. The two-argument form is
`include_weaved(identity, scope, path)`. With another `mapexpr`, expressions
after the marker are not read ahead for introductions, since their mapped form
is not yet known.

`call_scope` is the input scope declaration of each woven top-level statement, as
in `weave`. `call_scope=:complete` declares each statement after the marker, with
its literally included children, a complete expanded lexical program; each is
evaluated at top level of `scope`, so locals of the caller are not lexically
visible to it. A nested explicit `include_weaved` uses its own `call_scope`. An
invalid value is rejected before the file is read.
"""
include_weaved(scope::Module, path::AbstractString; call_scope::Symbol = :fragment) =
    include_weaved(identity, scope, path; call_scope)

"""
Phase of one `include_weaved` call:

- `UseaspPrefix`: before the marker. Each statement is evaluated natively and kept in
  `prefix`, whose declarations the marker replays into the collision context.
- `UseaspActive`: after the marker. Each statement is woven with the registration
  captured at the marker, and the collision context spans the rest of the file.

`useasp_activate!` is the only transition. A second marker, a marker with arguments,
a missing registration and a statement that differs from the source read ahead throw
instead. `formal/tla/IncludeWeaved.tla` checks this protocol.
"""
@enum UseaspPhase UseaspPrefix UseaspActive

"""The activation state of one `include_weaved` call. `position` counts the statements
that `Base.include` passed to `useasp_load!`."""
mutable struct UseaspLoad
    const scope::Module
    const source_index::Union{Nothing, Vector{Tuple{LineNumberNode, Any}}}
    const mapexpr::Function
    # Read-ahead predicts later definitions from their original syntax, which only the
    # identity mapper keeps.
    const read_ahead::Bool
    const call_scope::Symbol
    phase::UseaspPhase
    position::Int
    owner::Union{Nothing, RegisteredWeaver}
    collision_context::Union{Nothing, IntroductionCollisionContext}
    const prefix::Vector{Any}
end

UseaspLoad(scope, source_index, mapexpr, call_scope) = UseaspLoad(
    scope,
    source_index,
    mapexpr,
    mapexpr === identity,
    call_scope,
    UseaspPrefix,
    0,
    nothing,
    nothing,
    Any[]
)

"""The marker: capture the registration and replay the prefix (`UseaspPrefix` to
`UseaspActive`)."""
function useasp_activate!(load::UseaspLoad, ex)
    length(ex.args) == 2 || throw(ArgumentError("@useasp does not accept arguments"))
    load.phase === UseaspPrefix ||
        throw(ArgumentError("@useasp may appear only once per include_weaved file"))
    owner = Base.invokelatest(
        registered_owner,
        load.scope,
        "@useasp requires setupasp(aspects; scope=@__MODULE__) before the marker",
        "invalid reserved AspectWeaver registration binding"
    )
    context = IntroductionCollisionContext()
    introduce(load.prefix, Introduction[]; collision_context = context)
    empty!(load.prefix)
    if load.read_ahead
        dir = dirname(Base.source_path())
        later = useasp_later_statements(load.source_index, load.position, dir)
        record_later_introduction_source!(context, later)
    end
    load.owner = owner
    load.collision_context = context
    load.phase = UseaspActive
    nothing
end

"""The value `Base.include` evaluates for the next statement `ex` of the file."""
function useasp_load!(load::UseaspLoad, ex)
    load.position += 1
    # Parser error nodes must reach native evaluation at their original position.
    is_parser_error(ex) && return ex
    index = load.source_index
    if isnothing(index) ||
       load.position > length(index) ||
       !isequal(ex, index[load.position][2])
        throw(
            ArgumentError(
                "include_weaved source changed while loading; expression metadata does not match"
            )
        )
    end
    location = index[load.position][1]
    is_useasp_marker(ex) && return useasp_activate!(load, ex)
    reject_nested_useasp(ex)
    if !load.read_ahead
        ex = Base.invokelatest(load.mapexpr, ex)
        # Checked even for the same object, which a mapper may have mutated.
        contains_useasp(ex) &&
            throw(ArgumentError("include_weaved mapexpr must not return a @useasp marker"))
    end
    if load.phase === UseaspPrefix
        # A custom mapper can reuse this syntax on its next invocation.
        push!(load.prefix, load.read_ahead ? ex : copy_introduction_syntax(ex))
        return ex
    end
    # Native include owns SOURCE_PATH and evaluation of this file. Inline literal
    # children once, validating their original markers before the normal weaving
    # passes; file-level children are evaluated as their own includes.
    dir = dirname(Base.source_path())
    prepared = Expr(:toplevel, location, useasp_expand_statement(ex, dir))
    reject_nested_useasp(prepared)
    woven = Base.invokelatest(
        load.owner,
        prepared,
        dir;
        preserve_source = true,
        introduction_context = load.collision_context,
        call_scope = load.call_scope
    )
    group_static_children(load.scope, woven)
end

"""After `Base.include` returned: every statement read ahead was passed to the load."""
function useasp_finish(load::UseaspLoad)
    !isnothing(load.source_index) &&
        load.position != length(load.source_index) &&
        throw(
            ArgumentError(
                "include_weaved source changed while loading; expression count does not match"
            )
        )
    nothing
end

function include_weaved(
    mapexpr::Function,
    scope::Module,
    path::AbstractString;
    call_scope::Symbol = :fragment
)
    # Checked before the prefix runs; a later rejection would follow its effects.
    checked_call_scope(call_scope)
    source = normpath(joinpath(Base.source_dir(), path))
    load = UseaspLoad(scope, useasp_source_index(source), mapexpr, call_scope)
    value = Base.include(ex -> useasp_load!(load, ex), scope, path)
    useasp_finish(load)
    value
end
