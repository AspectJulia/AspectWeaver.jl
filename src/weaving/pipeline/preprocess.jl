const aj_macros_to_expand = [Symbol("@attr")]

# The compatibility package `AspectJulia` re-exports the same bindings.
const OWN_QUALIFIERS =
    (:AspectWeaver, :AspectJulia, :(AspectWeaver.Weaving), :(AspectJulia.Weaving))

own_qualifier(q) = any(==(q), OWN_QUALIFIERS) ? (@__MODULE__) : nothing

"""Whether `name` names one of `macros`, which this module defines: bare, qualified by
`AspectWeaver`, `AspectJulia` or their `Weaving` submodule, or a `GlobalRef` to the same
binding."""
function names_own_macro(name, macros)
    ref = macro_reference(name, @__MODULE__, own_qualifier)
    isnothing(ref) && return false
    owner, macroname = ref
    owner isa Module && macroname in macros || return false
    name isa GlobalRef || return true
    # A user module's binding may be newer than the caller's world.
    isdefined(@__MODULE__, macroname) &&
        Base.invokelatest(isdefined, owner, macroname) &&
        Base.invokelatest(getglobal, owner, macroname) === getglobal(@__MODULE__, macroname)
end

"""Whether `e` is a call of one of `macros`; see `names_own_macro`."""
expands_macro(e, macros) = Meta.isexpr(e, :macrocall) && names_own_macro(e.args[1], macros)

"""The metadata form of an `@attr` call recognised by `expands_macro`.

Only `@attr` is applied: the macros in its target are user code, expanded when the
output is evaluated in its own module. Any other form is passed to the macro, which
raises the `ArgumentError` that expanding it raises.
"""
function expand_own_macro(e::Expr)
    args = e.args
    length(args) == 4 && args[4] isa Expr ||
        return var"@attr"(args[2], @__MODULE__, args[3:end]...)
    attributed(args[3], args[4])
end

function attribute_chain_tag(e, macros)
    e isa Expr && expands_macro(e, macros) && length(e.args) == 4 || return nothing
    e.args[2] isa LineNumberNode && e.args[4] isa Expr || return nothing
    tag = e.args[3] isa QuoteNode ? e.args[3].value : e.args[3]
    tag isa Symbol && !occursin(r"\s", string(tag)) ? tag : nothing
end

"""Whether `v` is a well-formed `@attr tag ex`, outside quoted data."""
strips_attr(v, quoted::Bool) =
    !quoted && expands_macro(v, aj_macros_to_expand) && length(v.args) == 4

"""Rebuild one Expr, applying f once per child in order without traversing itself."""
function rebuild_expr_args(f, ex::Expr)::Expr
    rebuilt = Expr(ex.head)
    sizehint!(rebuilt.args, length(ex.args))
    for child in ex.args
        push!(rebuilt.args, f(child))
    end
    rebuilt
end


# Values that Base's `deepcopy` returns as they are; `GlobalRef` and types hold a Module.
const UNCOPIED_LEAF = Union{
    Symbol,
    String,
    LineNumberNode,
    GlobalRef,
    Type,
    Method,
    Core.MethodInstance,
    Task,
    Regex
}

# `Memory` (Julia 1.11 and later) holds elements as an array does.
const ELEMENT_CONTAINERS =
    isdefined(Base, :GenericMemory) ? Union{Array, Base.GenericMemory} : Array

"""Whether the elements of the container `x` need no copy or scan."""
plain_elements(x) = isbitstype(eltype(x)) || eltype(x) <: UNCOPIED_LEAF

"""Whether a Module is reachable from `x` through array elements, dictionary entries
and fields, which `deepcopy` would refuse to copy. Mutable values in `clean` are known
to reach none."""
function holds_module(@nospecialize(x), seen::Base.IdSet{Any}, clean::Base.IdSet{Any})
    x isa Module && return true
    (isbits(x) || x isa UNCOPIED_LEAF) && return false
    if ismutable(x)
        (x in seen || x in clean) && return false
        push!(seen, x)
    end
    if x isa ELEMENT_CONTAINERS
        plain_elements(x) && return false
        for i in eachindex(x)
            isassigned(x, i) && holds_module(x[i], seen, clean) && return true
        end
    elseif x isa Core.SimpleVector
        for value in x
            holds_module(value, seen, clean) && return true
        end
    elseif x isa AbstractDict
        for (k, v) in x
            (holds_module(k, seen, clean) || holds_module(v, seen, clean)) && return true
        end
    else
        for i = 1:nfields(x)
            isdefined(x, i) && holds_module(getfield(x, i), seen, clean) && return true
        end
    end
    false
end

# The table entry under which one copy remembers the mutable values it scanned.
const MODULE_FREE_KEY = Ref{Nothing}(nothing)

"""Whether no Module is reachable from `x`. A scan that finds none proves it for every
mutable value it visited, which later leaves of the same copy need not scan again."""
function module_free(@nospecialize(x), stackdict::IdDict{Any, Any})
    clean = get!(() -> Base.IdSet{Any}(), stackdict, MODULE_FREE_KEY)::Base.IdSet{Any}
    x in clean && return true
    seen = Base.IdSet{Any}()
    holds_module(x, seen, clean) && return false
    union!(clean, seen)
    true
end

"""Whether `T` uses a Base copy method that the syntax copier rebuilds."""
function generic_deepcopy(T::DataType)
    sig = which(Base.deepcopy_internal, Tuple{T, IdDict{Any, Any}}).sig
    sig === Tuple{typeof(Base.deepcopy_internal), Any, IdDict} ||
        T <: Tuple && sig === Tuple{typeof(Base.deepcopy_internal), Tuple, IdDict} ||
        T <: Vector && (
            sig === Tuple{typeof(Base.deepcopy_internal), Array, IdDict} ||
            sig ==
            (Tuple{typeof(Base.deepcopy_internal), Array{S, N}, IdDict} where {S, N})
        ) ||
        T <: Dict &&
        sig === Tuple{typeof(Base.deepcopy_internal), Union{Dict, IdDict}, IdDict}
end

"""
A cache whose entries hold for one world age. `stamp` is the world the entries were
computed in. The first lookup in another world empties the cache and takes that world as
its stamp. `NO_WORLD` is a stamp no running world has. The lock serializes lookups from
several threads. A package image keeps the entries and the stamp of the precompilation
run, whose world numbers a later session reuses, so `__init__` resets the stamp to
`NO_WORLD` at load. `formal/tla/WorldCache.tla` checks this protocol.
"""
mutable struct WorldStampedCache{K, V}
    const lock::ReentrantLock
    const entries::Dict{K, V}
    stamp::UInt
end

const NO_WORLD = typemax(UInt)

WorldStampedCache{K, V}() where {K, V} =
    WorldStampedCache{K, V}(ReentrantLock(), Dict{K, V}(), NO_WORLD)

"""The entry of `key`, computed by `f()` in the current world when it has none."""
world_cached!(f, cache::WorldStampedCache, key) = lock(cache.lock) do
    # `which` sees the latest world; later method definitions invalidate its result.
    world = Base.get_world_counter()
    if cache.stamp != world
        empty!(cache.entries)
        cache.stamp = world
    end
    get!(f, cache.entries, key)
end

reset_world!(cache::WorldStampedCache) = lock(cache.lock) do
    cache.stamp = NO_WORLD
    nothing
end

const GENERIC_DEEPCOPY = WorldStampedCache{DataType, Bool}()

generic_copy_type(T::DataType) =
    world_cached!(() -> generic_deepcopy(T), GENERIC_DEEPCOPY, T)

function copy_syntax_vector(x::Vector, stackdict::IdDict{Any, Any}, owner = nothing)
    copied = @static isdefined(Base, :Memory) ? typeof(x)(undef, 0) : similar(x)
    stackdict[x] = copied
    # Register the Expr before its arguments, so cycles point at its final vector.
    isnothing(owner) || (stackdict[owner] = Base.exprarray(owner.head, copied))
    @static if isdefined(Base, :Memory)
        # Reshaped arrays and views can share this vector's backing storage. Match
        # Base's Memory memoization so their copies keep that sharing and offset.
        ref = getfield(x, :ref)
        memory = getfield(ref, :mem)
        copied_memory = get(stackdict, memory, nothing)
        if copied_memory === nothing
            copied_memory = typeof(memory)(undef, length(memory))
            stackdict[memory] = copied_memory
            for i in eachindex(memory)
                isassigned(memory, i) || continue
                @inbounds copied_memory[i] = leaf_deepcopy(memory[i], stackdict)
            end
        end
        copied_ref = Base.memoryref(copied_memory)
        offset = Base.memoryrefoffset(ref)
        offset == 1 || (copied_ref = Core.memoryrefnew(copied_ref, offset, true))
        setfield!(copied, :ref, copied_ref)
        setfield!(copied, :size, size(x))
    else
        for i in eachindex(x)
            isassigned(x, i) || continue
            @inbounds copied[i] = leaf_deepcopy(x[i], stackdict)
        end
    end
    copied
end

"""`Base.deepcopy_internal(x, stackdict)` for a leaf value of a syntax tree.

Expr values take `expr_deepcopy`. Vectors, `Dict`s and immutable structs, tuples and
named tuples that use Base's generic copy are rebuilt here as Base rebuilds them, so
the syntax inside them also takes the Expr path and a Module inside them (an expanded
docstring's `:module => M`) passes through as it does in the tree, with aliasing kept
through `stackdict`. Everything else goes through `Base.deepcopy_internal`, unless a
Module is reachable from it. Specialized vector and dictionary methods can preserve
the Module and still copy the data. Try these with a private memo so a rejected
copy cannot leave partially built containers in the shared table."""
function leaf_deepcopy(@nospecialize(x), stackdict::IdDict{Any, Any})
    x isa Expr && return expr_deepcopy(x, stackdict)
    (isbits(x) || x isa Union{UNCOPIED_LEAF, Module} || x === MODULE_FREE_KEY) && return x
    if x isa Vector && generic_copy_type(typeof(x))
        # Base copies plain elements with `copy` and records the vector in the table.
        plain_elements(x) && return Base.deepcopy_internal(x, stackdict)
        haskey(stackdict, x) && return stackdict[x]
        return copy_syntax_vector(x, stackdict)
    elseif x isa Dict && generic_copy_type(typeof(x))
        haskey(stackdict, x) && return stackdict[x]
        copied = empty(x)
        stackdict[x] = copied
        for (k, v) in x
            copied[leaf_deepcopy(k, stackdict)] = leaf_deepcopy(v, stackdict)
        end
        return copied
    end
    T = typeof(x)
    if T isa DataType && !ismutabletype(T) && fieldcount(T) > 0 && generic_copy_type(T)
        # Base copies each element or field and builds a new value of the copies.
        x isa Tuple && return (Any[leaf_deepcopy(xi, stackdict) for xi in x]...,)
        n = nfields(x)
        fields = Vector{Any}(undef, n)
        for i = 1:n
            if !isdefined(x, i)
                n = i - 1 # the rest are undefined too
                break
            end
            fields[i] = leaf_deepcopy(getfield(x, i), stackdict)
        end
        return ccall(:jl_new_structv, Any, (Any, Ptr{Any}, UInt32), T, fields, n)::T
    end
    # A mutable value met again is already copied or shared; scanning it again would
    # make a value interpolated at every joinpoint quadratic.
    ismutable(x) && haskey(stackdict, x) && return stackdict[x]
    module_free(x, stackdict) && return Base.deepcopy_internal(x, stackdict)
    if x isa Union{Vector, Dict}
        memo = copy(stackdict)
        result = try
            Base.deepcopy_internal(x, memo)
        catch err
            err isa ErrorException && err.msg == "deepcopy of Modules not supported" ||
                rethrow()
            frames = stacktrace(catch_backtrace())
            origin = findfirst(f -> f.func === :deepcopy_internal, frames)
            !isnothing(origin) && parentmodule(frames[origin]) === Base || rethrow()
            return stackdict[x] = x
        end
        merge!(stackdict, memo)
        return result
    end
    ismutable(x) && (stackdict[x] = x)
    x
end

"""`deepcopy` with a direct path for Expr nodes, through the caller's table.

Expr objects, argument vectors and backing memory share the copy table, so reshaped
arrays retain their aliases. Immutable syntax leaves and Modules pass through.
"""
function expr_deepcopy(x::Expr, stackdict::IdDict{Any, Any})
    y = get(stackdict, x, nothing)
    y === nothing || return y::Expr
    if haskey(stackdict, x.args)
        y = Base.exprarray(x.head, stackdict[x.args])
        stackdict[x] = y
        return y
    end
    copy_syntax_vector(x.args, stackdict, x)
    stackdict[x]::Expr
end


"""`leaf_deepcopy` for values holding syntax trees."""
syntax_deepcopy_internal(@nospecialize(x), stackdict::IdDict{Any, Any}) =
    leaf_deepcopy(x, stackdict)

"""`deepcopy(x)`, faster for syntax trees; see `expr_deepcopy`."""
ast_deepcopy(x) = x isa Expr ? expr_deepcopy(x, IdDict{Any, Any}()) : deepcopy(x)

# The AST copies, named by purpose. Each is a full `deepcopy` of the syntax tree, so the
# copy shares no mutable value with its source:
# - `copy_input`: a private snapshot of a caller's AST, kept by a context or a preview,
#   or a tree that a later weave may mutate. The caller's input is never changed.
# - `copy_for_result`: an AST handed to a public result (`SelectionResult`,
#   `SupportInspection`, `PointcutSuggestions`, `WeavePreview` or a context property),
#   independent of every stored tree and of every other result.
# Emit (`copy_for_emit`) and display (`copy_for_display`) copy less and say why there.
"""A private `deepcopy` of a caller's AST; see the comment above."""
copy_input(x) = ast_deepcopy(x)

"""An independent `deepcopy` of an AST for a public result; see the comment above."""
copy_for_result(x) = ast_deepcopy(x)

"""Copy a leaf or quoted subtree as `deepcopy` of the whole AST would."""
copy_unrebuilt(x, stackdict) =
    isbits(x) || x isa Union{Symbol, String, LineNumberNode, GlobalRef, Module} ? x :
    leaf_deepcopy(x, stackdict)

"""Parse a file that preprocessing inlines in place of a literal `include`.

The file is registered with `include_dependency`, as `include` registers the
files it reads, so a precompiled package is invalidated when the file changes.
"""
function read_static_include(path::AbstractString)
    @debug "Including $(path)"
    code = read(path, String)
    Base.include_dependency(abspath(path))
    Meta.parseall(code, filename = path)
end

is_literal_include(ex) =
    Meta.isexpr(ex, :call) &&
    length(ex.args) == 2 &&
    ex.args[1] == :include &&
    ex.args[2] isa String

"""The file a literal `include` names, resolved against `dir` and normalized, as
`include` resolves it, so `@__FILE__` and the line nodes of the file read the same."""
literal_include_path(ex, dir) =
    abspath(isabspath(ex.args[2]) ? ex.args[2] : joinpath(dir, ex.args[2]))

"""Marks the statements of a file included from a position that is not a file-level
statement, such as a function body, `let`, `try`, `if` or the right side of `=`.

`Expr(:block, StaticInclude(path), Expr(:toplevel, statements...))` keeps the file's
statements in place so that they are woven. `post_weave` turns it into a call of
`include_static_child`, which evaluates them at the global scope of the calling module
with the file's `SOURCE_PATH`, as `include` evaluates a file from any position.
"""
struct StaticInclude
    path::String
end

is_static_include(ex) =
    Meta.isexpr(ex, :block) && !isempty(ex.args) && ex.args[1] isa StaticInclude

# `include` sets `SOURCE_PATH` to the absolute, normalized path.
static_include(path, child::Expr) =
    Expr(:block, StaticInclude(abspath(path)), Expr(:toplevel, child.args...))

# The statements of a file expanded in place of a file-level `include`. An empty file
# leaves a `nothing` statement, the value of its `include`.
inlined_child(child::Expr) =
    all(a -> a isa LineNumberNode, child.args) ? Expr(:toplevel, child.args..., nothing) :
    child

"""Whether a child of `e`, which is in a file-level statement position when
`statement`, is in such a position too: a statement of a top-level sequence, a
`begin` block of them or a module body, or the argument of an expanded macro. A
`begin` block that declares a `local` stays one statement (`top_statements`), so an
`include` inside it runs at global scope as `include` runs it."""
child_statement(
    e::Expr,
    statement::Bool,
    expands,
    root::Bool = false,
    local_cache = nothing
) =
    statement && (
        e.head in (:toplevel, :module) ||
        e.head == :block && (root || !any(a -> declares_local(a, local_cache), e.args)) ||
        expands(e)
    )

# With a `stackdict`, the result shares nothing mutable with `expr`: rebuilt nodes are
# fresh, and leaves and quoted subtrees are copied through one table, as `deepcopy`
# would. Included files are parsed fresh and are not copied again.
# With `toplevel`, `expr` is a file-level statement; see `StaticInclude`.
@inline function static_solve_include(
    expr,
    dir;
    stackdict::Union{Nothing, IdDict{Any, Any}} = nothing,
    toplevel::Bool = true
)
    expands(e) = expands_macro(e, aj_macros_to_expand)
    local_cache =
        expr isa Expr && expr.head in (:block, :toplevel, :module, :macrocall) ?
        IdDict{Expr, Bool}() : nothing
    function visit(e, statement, root = false)
        e isa Expr || return isnothing(stackdict) ? e : copy_unrebuilt(e, stackdict)
        e.head in (:quote, :inert) &&
            return isnothing(stackdict) ? e : copy_unrebuilt(e, stackdict)
        if is_literal_include(e)
            path = literal_include_path(e, dir)
            child = static_solve_include(
                read_static_include(path),
                dirname(path);
                toplevel = statement
            )
            statement ? inlined_child(child) : static_include(path, child)
        else
            inner = child_statement(e, statement, expands, root, local_cache)
            rebuild_expr_args(child -> visit(child, inner), e)
        end
    end
    visit(expr, toplevel, true)
end

function squash_toplevel_inside_block(ex)
    if ex isa Expr
        rebuilt = Expr(ex.head)
        sizehint!(rebuilt.args, length(ex.args))
        squashes = Meta.isexpr(ex, :block) && !is_static_include(ex)
        for child in ex.args
            if squashes && Meta.isexpr(child, :toplevel)
                for statement in child.args
                    push!(rebuilt.args, squash_toplevel_inside_block(statement))
                end
            else
                push!(rebuilt.args, squash_toplevel_inside_block(child))
            end
        end
        rebuilt
    else
        ex
    end
end

"""Whether the left side of `=` is a method signature: a call under any `::` and `where`.
A malformed call is not one, so indexing still reports it."""
function method_signature(lhs)
    while Meta.isexpr(lhs, (:(::), :where)) && !isempty(lhs.args)
        lhs = lhs.args[1]
    end
    Meta.isexpr(lhs, :call) && !isempty(lhs.args)
end

"""`e` with a function body that is not a block put in the block Julia lowers it to.

Julia accepts `Expr(:function, sig, body)`, `Expr(:->, args, body)` and a method
`Expr(:(=), sig, body)` whose body is a bare expression. Indexing classifies the body
position as the execution, so without the block the expression there, such as a call,
would not be indexed as its own joinpoint. The block takes the body's position and the
expression becomes its only statement, as in parsed source.
"""
function block_function_body!(e::Expr)
    e.head in (:function, :(->), :(=)) || return e
    firstslot = secondslot = 0
    for i in eachindex(e.args)
        e.args[i] isa AJNodeType && continue
        if firstslot == 0
            firstslot = i
        elseif secondslot == 0
            secondslot = i
        else
            return e
        end
    end
    secondslot != 0 && !Meta.isexpr(e.args[secondslot], :block) || return e
    e.head !== :(=) || method_signature(e.args[firstslot]) || return e
    e.args[secondslot] = Expr(:block, e.args[secondslot])
    e
end

"""One file that `prepare_source` read for a literal `include`, as recorded when the
caller passes `included`: the absolute, normalized `path`; the file the `include` was
read from (`from`) and its `line`, or `nothing` when unknown; and `mode`, `:static`
when the file's statements replace the `include` in place, or `:runtime` when they
are evaluated at the module's global scope by `include_static_child` (`StaticInclude`).
"""
const IncludeRecord = @NamedTuple{
    path::String,
    from::Union{Nothing, String},
    line::Union{Nothing, Int},
    mode::Symbol
}

"""The including file of a record: the file preprocessing read the `include` from, or
else the file the nearest preceding line node names, as written."""
function include_origin(source, line)
    isnothing(source) || return source
    isnothing(line) || isnothing(line.file) ? nothing : String(line.file)
end

"""Resolve includes, squash toplevels, expand selected macros and wrap function bodies
in blocks during one rebuild of the tree.

As in that order, a `:toplevel` produced by expanding a macro is not spliced into its
block, and quoted code is copied and squashed but its macros are not expanded.
With `included`, each file read for a literal `include` is pushed to it as an
`IncludeRecord` before its own includes, in source order; `source` is the normalized
path of the file `expr` was read from, when preprocessing read it.
"""
function prepare_source(
    expr,
    dir,
    macros;
    stackdict::Union{Nothing, IdDict{Any, Any}} = nothing,
    expand_dot::Bool = false,
    toplevel::Bool = true,
    included::Union{Nothing, Vector{IncludeRecord}} = nothing,
    source::Union{Nothing, String} = nothing
)
    expands(e) = expands_macro(e, macros)
    # Only input expressions are queried; rebuilt and included trees use fresh caches.
    local_cache =
        expr isa Expr && expr.head in (:block, :toplevel, :module, :macrocall) ?
        IdDict{Expr, Bool}() : nothing
    # The line node preceding the visited expression, tracked only while recording.
    line = Ref{Union{Nothing, LineNumberNode}}(nothing)
    function visit(e, statement, root = false)
        isnothing(included) || e isa LineNumberNode && (line[] = e)
        e isa Expr || return isnothing(stackdict) ? e : copy_unrebuilt(e, stackdict)
        e.head in (:quote, :inert) && return squash_toplevel_inside_block(
            isnothing(stackdict) ? e : copy_unrebuilt(e, stackdict)
        )
        # As Julia expands macros, the outer `@.` rewrites before inner ones.
        expand_dot &&
            is_base_dot_macro(e) &&
            return visit(Base.Broadcast.__dot__(e.args[3]), statement)
        if is_literal_include(e)
            path = literal_include_path(e, dir)
            parsed = read_static_include(path)
            file = abspath(path)
            isnothing(included) || push!(
                included,
                (
                    path = file,
                    from = include_origin(source, line[]),
                    line = isnothing(line[]) ? nothing : line[].line,
                    mode = statement ? :static : :runtime
                )
            )
            child = prepare_source(
                parsed,
                dirname(path),
                macros;
                expand_dot,
                toplevel = statement,
                included,
                source = file
            )
            return statement ? inlined_child(child) : static_include(path, child)
        end
        tag = attribute_chain_tag(e, macros)
        if !isnothing(tag) && !isnothing(attribute_chain_tag(e.args[4], macros))
            tags = Symbol[]
            target = e
            while !isnothing(tag)
                push!(tags, tag)
                isnothing(included) || (line[] = target.args[2])
                target = target.args[4]
                tag = attribute_chain_tag(target, macros)
            end
            target = visit(target, statement)
            # Macro expansion appends inner tags first. Invalid wrappers still
            # take the ordinary path, retaining its error and include order.
            names = ex_meta(target)
            append!(names, Iterators.reverse(tags))
            unique!(names)
            return Expr(target.head, ex_args(target)..., AttributeNode.(names)...)
        end
        block = e.head === :block && !is_static_include(e)
        inner = child_statement(e, statement, expands, root, local_cache)
        rebuilt = Expr(e.head)
        sizehint!(rebuilt.args, length(e.args))
        for child in e.args
            result = visit(child, inner)
            if block && Meta.isexpr(result, :toplevel) && !expands(child)
                append!(rebuilt.args, result.args)
            else
                push!(rebuilt.args, result)
            end
        end
        expands(rebuilt) ? expand_own_macro(rebuilt) : block_function_body!(rebuilt)
    end
    visit(expr, toplevel, true)
end

"""Add `GlobalTypedAssignment` to each `x::T = v` that is a statement at global scope,
reached only through blocks, conditionals and module bodies. A block that declares a
`local` is left unmarked, since a marked name would then declare it both ways."""
function mark_global_typed_assignments!(ex, local_cache = IdDict{Expr, Bool}())
    if Meta.isexpr(ex, :(=))
        args = ex_args(ex)
        !isempty(args) &&
            global_typed_target(args[1]) &&
            push!(ex.args, GlobalTypedAssignment())
    elseif Meta.isexpr(ex, (:toplevel, :block, :module, :if, :elseif)) &&
           !any(a -> declares_local(a, local_cache), ex.args)
        foreach(
            statement -> mark_global_typed_assignments!(statement, local_cache),
            ex.args
        )
    end
    ex
end

global_typed_target(lhs) = ex_isexpr(lhs, :(::), 2) && ex_args(lhs)[1] isa Symbol

"""Preprocess an AST; `copy=true` first copies it as `deepcopy` would, in the same pass.
`expand_dot=true` replaces Base's `@.` by its expansion (`AspConfig.expand_dot_macro`).
`included` receives an `IncludeRecord` per file read; see `prepare_source`. With
`toplevel=false`, the AST is not a file-level statement and every literal `include` in it
runs at run time."""
function pre_weave(
    dir,
    preserve_linenumbernodes;
    copy::Bool = false,
    expand_dot::Bool = false,
    included::Union{Nothing, Vector{IncludeRecord}} = nothing,
    toplevel::Bool = true
)
    (v::Any) -> begin
        p2 = prepare_source(
            v,
            dir,
            aj_macros_to_expand;
            stackdict = copy ? IdDict{Any, Any}() : nothing,
            expand_dot,
            included,
            toplevel
        )
        p3 = (preserve_linenumbernodes ? identity : strip_linenums!)(p2)
        p3
    end
end

mutable struct IncludeResultName
    source
    symbol::Union{Nothing, Symbol}
end

function include_result_name!(state::IncludeResultName)
    !isnothing(state.symbol) && return state.symbol
    names = execution_symbols!(Set{Symbol}(), state.source)
    candidate = INCLUDED_VALUE
    suffix = 0
    while candidate in names
        suffix += 1
        candidate = Symbol(INCLUDED_VALUE, '#', suffix)
    end
    state.symbol = candidate
end

post_weave_visit(v) = v isa Expr ? post_weave_visit(v, IncludeResultName(v, nothing)) : v

function post_weave_visit(v, result_name::IncludeResultName)
    v isa Expr || return v
    is_static_include(v) && return static_include_call(v, result_name)
    rebuilt = Expr(v.head)
    sizehint!(rebuilt.args, length(v.args))
    for child in v.args
        child isa AJNodeType && continue
        # Leaves are kept as they are; recursing compiled per literal type.
        push!(rebuilt.args, child isa Expr ? post_weave_visit(child, result_name) : child)
    end
    rebuilt
end

# Julia 1.12 and later refresh the world after a bare `include` call, and after no
# other call; the methods a file defines must be callable by the statements after it.
# Lowering's own form refreshes at top level and lowers to nothing in a function body,
# where a world age increment is not allowed; it is used only where it lowers.
const WORLD_REFRESH = Symbol("latestworld-if-toplevel")
const INCLUDED_VALUE = Symbol("#aop#included")

"""Whether lowering accepts a form with head `head`. `Meta.lower` answers a form it
rejects with an `:error` expression; it does not throw."""
lowers_form(head::Symbol) =
    !Meta.isexpr(
        Meta.lower(@__MODULE__, Expr(:block, Expr(head), nothing)),
        (:error, :incomplete)
    )

const INCLUDE_REFRESHES_WORLD = VERSION >= v"1.12-" && lowers_form(WORLD_REFRESH)

"""The call that evaluates a woven `StaticInclude` block in the calling module, with
the world refreshed after it at top level as after a bare `include`."""
function static_include_call(v::Expr, result_name = IncludeResultName(v, nothing))
    body = v.args[findfirst(a -> Meta.isexpr(a, :toplevel), v.args)]
    call = Expr(
        :call,
        GlobalRef(@__MODULE__, :include_static_child),
        Expr(:macrocall, GlobalRef(Base, Symbol("@__MODULE__")), LineNumberNode(0)),
        v.args[1].path,
        QuoteNode(post_weave_visit(body, result_name))
    )
    INCLUDE_REFRESHES_WORLD || return call
    # The local lives in the enclosing scope. Pick a deterministic unused name
    # from the complete emitted tree, including statically included children.
    value = include_result_name!(result_name)
    Expr(:block, Expr(:local, Expr(:(=), value, call)), Expr(WORLD_REFRESH), value)
end

post_weave() = post_weave_visit

"""An anonymous advice function marked for inlining, as `@inline` marks it.

Inlining the call lets the compiler drop argument containers the advice never reads
(for `:mutable` WithArgs, unused `refs` and keyword dictionaries). Other expressions
are returned unchanged; the generated expression itself is not modified.
"""
function inline_advice(code)
    code isa Expr && length(code.args) == 2 || return code
    anonymous =
        code.head === :-> || code.head === :function && Meta.isexpr(code.args[1], :tuple)
    anonymous || return code
    body = code.args[2]
    statements = Meta.isexpr(body, :block) ? body.args : Any[body]
    Expr(code.head, code.args[1], Expr(:block, Expr(:meta, :inline), statements...))
end

"""Strip attributes and postprocess the copied tree in one pass. Rebuild each Expr
and copy leaves through one shared table as `deepcopy` would. Quoted
`@attr` calls are kept, as preprocessing keeps them; quoted metadata is removed."""
function sanitized_copy(x)
    stackdict = IdDict{Any, Any}()
    function visit(v, quoted::Bool)
        if strips_attr(v, quoted)
            visit(v.args[4], quoted)
        elseif v isa Expr
            args = v.args
            rebuilt = Vector{Any}(undef, length(args))
            n = 0
            inner = quoted || v.head in (:quote, :inert)
            for child in args
                copied = visit(child, inner)
                copied isa AJNodeType || (rebuilt[n+=1] = copied)
            end
            n < length(rebuilt) && resize!(rebuilt, n)
            copied = Base.exprarray(v.head, rebuilt)
            !inner && is_static_include(copied) ? static_include_call(copied) : copied
        else
            copy_unrebuilt(v, stackdict)
        end
    end
    visit(x, false)
end
