
"""
Offset of the `isnotbare` argument in `module` Expr arguments. Julia 1.14
prepends the syntax version, so `isnotbare`, the name and the body shift by one.
"""
module_args_offset(args) = !isempty(args) && first(args) isa VersionNumber ? 1 : 0

"""Whether `err` must propagate instead of becoming a result or diagnostic."""
is_fatal_exception(err) =
    err isa InterruptException || err isa OutOfMemoryError || err isa StackOverflowError

"""The module that a macro call's `name` refers to, with the macro's own name, or `nothing`.

A bare name refers to `default`, a `GlobalRef` to its module, and `q.@m`, read by
`dotargs` as `(q, QuoteNode(m))`, to `qualifier(q)`: a module, or `nothing` for a `q`
that names none of the owners. Inlined so the returned tuple is not allocated.
"""
@inline function macro_reference(name, default::Module, qualifier, dotargs = dot_name_args)
    name isa Symbol && return (default, name)
    name isa GlobalRef && return (name.mod, name.name)
    args = dotargs(name)
    !isnothing(args) && args[2] isa QuoteNode || return nothing
    (qualifier(args[1]), args[2].value)
end

@inline base_core_macro_qualifier(q) = q === :Base ? Base : q === :Core ? Core : nothing

dot_name_args(name) = Meta.isexpr(name, :., 2) ? name.args : nothing

"""Get nth element of Array"""
@inline function getn(n::Integer, ary::AbstractArray)
    get(ary, n, nothing)
end

"""Get nth element of Tuple"""
@inline function getn(n::Integer, ary::Tuple)
    1 <= n <= length(ary) ? ary[n] : nothing
end

"""Generate function to get nth element"""
@inline getn(n::Integer) = Base.Fix1(getn, n)


"""Post-order traversal of a tree the caller owns and that shares no `Expr` node.

Children are replaced in their argument arrays instead of rebuilding each node. `f`
sees each `Expr` after its children; leaves are kept as they are.
"""
function owned_postwalk!(f, x)
    x isa Expr || return x
    args = x.args
    for i in eachindex(args)
        a = args[i]
        a isa Expr || continue
        b = owned_postwalk!(f, a)
        b === a || (args[i] = b)
    end
    f(x)
end

"""Shorten only an approved leading API family."""
function shortname(name::Symbol)
    text = String(name)
    for (prefix, abbreviation) in ("Pointcut" => "PC", "Advice" => "AD")
        startswith(text, prefix) || continue
        return Symbol(abbreviation, chop(text; head = length(prefix), tail = 0))
    end
    name
end

"""Apply the approved API prefix and terminology abbreviations."""
function veryshortname(name::Symbol)
    text = String(shortname(name))
    for (term, abbreviation) in (
        "Function" => "Func",
        "Execution" => "Exec",
        "Reference" => "Ref",
        "Array" => "Arr",
        "Assignment" => "Assign",
        "Mutable" => "Mut",
        "WithArgs" => "Args",
        "Anonymous" => "Anon",
        "Running" => "Run",
        "Returning" => "Return",
        "Throwing" => "Throw"
    )
        text = replace(text, term => abbreviation)
    end
    Symbol(text)
end

public_aliases(name::Symbol) = unique([name, shortname(name), veryshortname(name)])

"""Export the canonical macro and the approved abbreviated forms."""
macro export_macrowithalias(ex::Expr)
    macroname = ex.args[1].args[1]
    names = public_aliases(macroname)

    exprs = [
        Expr(:macro, Expr(:call, name, ex.args[1].args[2:end]...), ex.args[2:end]...)
        for name in names
    ]

    exports = Expr(:export, [Symbol("@", name) for name in names]...)

    esc(
        Expr(
            :toplevel,
            exprs...,
            exports,
            Expr(:macrocall, Symbol("@debug"), __source__, Expr(:string, "export ", names))
        )
    )
end

"""Split a `Name(params...) = expansion` declaration."""
function macro_signature(ex)
    Meta.isexpr(ex, :(=)) && Meta.isexpr(ex.args[1], :call) ||
        throw(ArgumentError("expected Name(params...) = expansion"))
    signature, body = ex.args
    signature, Meta.isexpr(body, :block) ? last(body.args) : body
end

"""
The public macro `signature` (with its aliases) whose expansion is `expansion`, with
each parameter replaced by the caller's expression. The expansion keeps `source`, the
declaration line.
"""
function macro_declaration(source, signature, expansion)
    params = Set(p isa Symbol ? p : p.args[1] for p in signature.args[2:end])
    caller(x) =
        x isa Symbol && x in params ? Expr(:$, :(esc($x))) :
        x isa Expr ? Expr(x.head, map(caller, x.args)...) : x
    body = Expr(:quote, Expr(:block, source, caller(expansion)))
    Expr(
        :macrocall,
        Symbol("@export_macrowithalias"),
        source,
        Expr(:macro, signature, Expr(:block, source, body))
    )
end

"""
    @declare_macro Name(params...) = expansion

Define the public macro `@Name` and its aliases, which expand to `expansion` with each
parameter replaced by the caller's expression.
"""
macro declare_macro(ex)
    esc(macro_declaration(__source__, macro_signature(ex)...))
end

"""
The state of one `task_local_storage` key saved by `task_local_save`: whether the key
was present, and its value. A caller saves, sets the key, and restores the saved state
with `task_local_restore!` in a `finally` block of the same Task, so nested settings of
one key are undone in reverse order and an exception leaves the key as it was. Restoring
deletes a key that was absent and keeps a stored `nothing`. `formal/tla/TaskLocalSlot.tla`
checks this protocol.
"""
struct TaskLocalSaved
    storage::IdDict{Any, Any}
    key::Symbol
    present::Bool
    value::Any
end

function task_local_save(key::Symbol)
    storage = task_local_storage()
    present = haskey(storage, key)
    TaskLocalSaved(storage, key, present, present ? storage[key] : nothing)
end

function task_local_restore!(saved::TaskLocalSaved)
    if saved.present
        saved.storage[saved.key] = saved.value
    else
        delete!(saved.storage, saved.key)
    end
    nothing
end
