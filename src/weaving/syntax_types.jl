# Types shared by joinpoints, index nodes and their tables. Joinpoints are included
# before the index, so the types they declare are defined here.

"""One step of a reference path: `x[i]`, `x.f`, a tuple slot, or an unparsed base."""
abstract type Referer end

struct IndexReferer <: Referer
    refexpr
end

struct FieldReferer <: Referer
    refname
end

struct TupleReferer <: Referer
    nth::Int
end

"""The property `name` of a destructured value, `(; name) = value`."""
struct PropertyReferer <: Referer
    name::Symbol
end

"""The elements a slurping target at tuple position `nth` collects, `(x, rest...) = value`."""
struct RestReferer <: Referer
    nth::Int
end

"""A step that destructures the assigned value rather than storing into an object."""
const DestructuringReferer = Union{TupleReferer, PropertyReferer, RestReferer}

struct Unresolved <: Referer
    refexpr
end

"""A call or definition name: a Symbol, a computed or qualified Expr, a bound
`GlobalRef` (kept, not reduced to its Symbol), or none."""
const NameSyntax = Union{Nothing, Symbol, Expr, GlobalRef}

"""Source file and line of an indexed position, either unknown."""
const SourceLocation = Tuple{Union{Nothing, String}, Union{Nothing, Int}}

# Syntax lists whose element type varies (siblings, children, arguments, attributes) are
# declared `Array`. Declaring them `Vector` made every node constructor convert through
# the `Vector` UnionAll at run time, which slowed indexing by about 5%.
