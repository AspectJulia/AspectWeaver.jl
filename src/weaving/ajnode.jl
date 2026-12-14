
# Internal Expr(:aj, ...) representation (not a separate Julia type)
## head : :aj
## args[1] : AdviceInfoSet
## args[2] : Expr head
## args[3:end] : Expr args

@inline ex_head(v)::Union{Nothing, Symbol} =
    v isa Expr ? (Meta.isexpr(v, :aj) ? v.args[2] : v.head) : nothing

@inline ex_isexpr(ex, head::Symbol)::Bool =
    Meta.isexpr(ex, head) || (Meta.isexpr(ex, :aj) && ex.args[2] == head)

"""Whether `ex` has head `head` and `n` arguments, not counting attribute nodes."""
ex_isexpr(ex, head::Symbol, n::Int)::Bool = ex_isexpr(ex, head) && length(ex_args(ex)) == n

@inline ex_rawargs(v) = v isa Expr ? (Meta.isexpr(v, :aj) ? v.args[3:end] : v.args) : []
# Positions in the structure index count these arguments; attribute nodes are metadata.
# The common case without attribute nodes returns the argument array without copying.
function ex_args(v)
    v isa Expr || return []
    raw = v.args
    first = v.head === :aj ? 3 : 1
    dropped = 0
    for i = first:length(raw)
        raw[i] isa AJNodeType && (dropped += 1)
    end
    first == 1 && dropped == 0 && return raw
    args = Vector{Any}(undef, length(raw) - first + 1 - dropped)
    n = 0
    for i = first:length(raw)
        a = raw[i]
        a isa AJNodeType || (args[n+=1] = a)
    end
    args
end

@inline ex_parse(v) = (ex_head(v), ex_args(v))

"""`Expr(ex_head(v), ex_args(v)...)` without splatting: a native node sharing `v`'s children."""
function ex_unwrap(v::Expr)
    args = ex_args(v)
    Base.exprarray(ex_head(v)::Symbol, args === v.args ? copy(args) : args)
end

@inline expr_argument_getter(n) = (v) -> ex_args(v) |> getn(n)

"""Fresh native copy: unwrap :aj nodes and drop attribute nodes; non-Expr leaves are shared."""
to_nativeexpr(v) = v isa Expr ? native_copy(v) : v

"""`to_nativeexpr.(xs)` for a vector, with the element type broadcasting chooses.

Broadcasting compiles its widening path once per pair of element types. This widens
the same way, starting from the first copy's type and joining with
`promote_typejoin` only for copies that are not already of the current type.
"""
function native_copies(@nospecialize(xs))
    xs isa Vector && !isempty(xs) || return to_nativeexpr.(xs)
    # Every copy of an Expr is an Expr, so this common input keeps its element type.
    if xs isa Vector{Expr}
        expressions = Vector{Expr}(undef, length(xs))
        for i in eachindex(xs)
            expressions[i] = native_copy(xs[i])
        end
        return expressions
    end
    # Without Expr elements every copy is the element itself; widen over the input.
    any_expr(xs) || return collect_as(narrowed_eltype(xs), xs)
    copies = Vector{Any}(undef, length(xs))
    T = Union{}
    for i in eachindex(xs)
        copied = to_nativeexpr(xs[i])
        copies[i] = copied
        S = typeof(copied)
        T = i == 1 ? S : S === T || copied isa T ? T : Base.promote_typejoin(T, S)
    end
    T === Any ? copies : collect_as(T, copies)
end

any_expr(@nospecialize(xs)) = (for x in xs
    x isa Expr && return true
end; false)

"""`map(f, xs)` with the element type `map` chooses for a vector, compiled once.

`map` compiles its widening path for each element type it meets. This widens the same
way: the first result's type, joined with `promote_typejoin` only for results that are
not already of the current type. Other inputs, and empty vectors, use `map`.
"""
function narrowed_map(f, @nospecialize(xs))
    xs isa Vector && !isempty(xs) || return map(f, xs)
    results = Vector{Any}(undef, length(xs))
    for i in eachindex(xs)
        results[i] = f(xs[i])
    end
    narrowed_vector(results)
end

"""The values of a nonempty `results`, in the vector `collect` would build for them."""
function narrowed_vector(results::Vector{Any})
    T = narrowed_eltype(results)
    T === Any ? results : collect_as(T, results)
end

"""The element type `collect` would choose for a nonempty `results`, without building it:
the first value's type, joined with `promote_typejoin` only for values not of it."""
function narrowed_eltype(results::Vector)
    T = typeof(results[1])
    for i = 2:length(results)
        result = results[i]
        S = typeof(result)
        S === T || result isa T || (T = Base.promote_typejoin(T, S))
    end
    T
end

"""`[parts...]` (`Base.vect`), compiled once: the element type folds `promote_type`
over the parts' types from the left, and each part is converted to it."""
function promoted_vector(parts::Vector{Any})
    isempty(parts) && return Any[]
    T = typeof(parts[1])
    for i = 2:length(parts)
        S = typeof(parts[i])
        S === T || (T = promote_type(T, S))
    end
    collect_as(T, parts)
end

"""`[a..., b...]` and `[a..., b]`-style vector literals through `promoted_vector`."""
function spliced(@nospecialize(collections...))
    parts = Any[]
    for c in collections
        # Base.append! compiled once per collection type at run time.
        for x in c
            push!(parts, x)
        end
    end
    promoted_vector(parts)
end

# `values` as a `Vector{T}`: one dispatch on `T` builds and fills it. A package-owned
# method, so its per-type specializations are kept in the package image, while
# Base.copyto! reached by dynamic dispatch compiled on first use.
function collect_as(::Type{T}, values::Vector) where {T}
    out = Vector{T}(undef, length(values))
    for i in eachindex(values)
        @inbounds out[i] = values[i]
    end
    out
end

function native_copy(v::Expr)
    aj = v.head === :aj
    raw = v.args
    first = aj ? 3 : 1
    out = Vector{Any}(undef, length(raw) - first + 1)
    n = 0
    @inbounds for i = first:length(raw)
        a = raw[i]
        a isa AJNodeType && continue
        out[n+=1] = a isa Expr ? native_copy(a) : a
    end
    n < length(out) && resize!(out, n)
    # Base.copy(::Expr) builds with the same constructor, without an extra empty array.
    Base.exprarray(aj ? raw[2]::Symbol : v.head, out)
end
