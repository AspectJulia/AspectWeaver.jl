abstract type AJNodeType end

export @attr

struct AttributeNode <: AJNodeType
    name::Symbol
end

"""Marks a typed assignment `x::T = v` written at global scope (`weave`). Julia
declares the binding's type, evaluating `T`, before it evaluates `v`, while a local
declaration evaluates `T` afterwards; only the position tells them apart."""
struct GlobalTypedAssignment <: AJNodeType end

function appendmeta(name::Symbol, v::Expr)
    occursin(r"\s", string(name)) &&
        throw(ArgumentError("attribute tags cannot contain whitespace"))
    tags = unique([ex_meta(v); name])
    Expr(v.head, ex_args(v)..., AttributeNode.(tags)...)
end

"""`ex` with the tag of `@attr tag ex`; the macros inside `ex` are not expanded."""
function attributed(tag, ex::Expr)
    name = tag isa QuoteNode ? tag.value : tag
    name isa Symbol || throw(ArgumentError("attribute tag must be a Symbol"))
    appendmeta(name, ex)
end

# Weaving reads `@attr` before expansion (`expand_own_macro`); expanded by Julia, the
# tag is metadata only and the expression runs unchanged.
macro attr(tag, ex::Expr)
    attributed(tag, ex)
    esc(ex)
end

const ATTR_FORM_MESSAGE =
    "@attr takes a tag and an expression, as `@attr tag ex` (for example " *
    "`@attr tracked f(1)`); stack tags as `@attr tracked @attr second f(1)`. " *
    "A bare symbol or literal target, a missing target and extra arguments are " *
    "not supported"

# Every other form, including a bare Symbol or literal as the target.
macro attr(args...)
    throw(ArgumentError(ATTR_FORM_MESSAGE))
end

function ex_meta(st)
    tags = nothing
    for value in ex_rawargs(st)
        value isa AttributeNode || continue
        if isnothing(tags)
            tags = Symbol[value.name]
        else
            push!(tags, value.name)
        end
    end
    isnothing(tags) ? Any[] : unique!(tags)
end

"""`Expr(head, args...)` followed by the attribute nodes of `original`, so that
rebuilding a node from replaced arguments keeps its tags."""
function ex_rebuild(original::Expr, head::Symbol, args...)
    rebuilt = Expr(head, args...)
    for value in original.args
        value isa AJNodeType && push!(rebuilt.args, value)
    end
    rebuilt
end
