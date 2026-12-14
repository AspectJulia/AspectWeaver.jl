export PointcutCondition,
    FilteredPointcut,
    NamePrefix,
    Tagged,
    ModulePath,
    Broadcasting,
    Within,
    WithinModule,
    InSourceFile,
    AtSource,
    HasKeyword,
    HasWhereUpperBound,
    ReferenceKind

"""A finite, source-syntax condition; combine with a Pointcut using `&`."""
abstract type PointcutCondition end

"""Match the existing XML name attribute by literal prefix."""
struct NamePrefix <: PointcutCondition
    prefix::String
end

"""Match an exact whitespace-delimited @attr token."""
struct Tagged <: PointcutCondition
    tag::Symbol
    function Tagged(tag::Symbol)
        text = string(tag)
        !isempty(text) && !occursin(r"\s", text) ||
            throw(ArgumentError("tag must be a nonempty Symbol without whitespace"))
        new(tag)
    end
end

"""
    Broadcasting(broadcast::Bool = true)

Select only broadcast calls and assignments (`f.(xs)`, `xs .+ ys`, `dest .= rhs`,
`dest .+= rhs`), or with `false` only the others.
"""
struct Broadcasting <: PointcutCondition
    broadcast::Bool
end
Broadcasting() = Broadcasting(true)

"""Match a module's complete XML module ancestry, including itself, from the input AST root."""
struct ModulePath <: PointcutCondition
    path::Tuple{Vararg{Symbol}}
    function ModulePath(path::Tuple)
        !isempty(path) && all(x -> x isa Symbol && !isempty(string(x)), path) ||
            throw(ArgumentError("module path must be a nonempty tuple of nonempty Symbols"))
        new(path)
    end
end
ModulePath(path) =
    throw(ArgumentError("module path must be a nonempty tuple of nonempty Symbols"))

"""The normalized absolute file of a recorded source location, or `nothing` when the
file is unknown or relative. Conditions and both selection routes compare this text."""
source_file_key(::Nothing) = nothing
source_file_key(file::AbstractString) = isabspath(file) ? normpath(file) : nothing

"""`path` as an absolute normalized file name: absolute as given, or resolved against an
absolute `base` directory, never against the working directory."""
function source_condition_path(path::AbstractString, base)
    isempty(path) && throw(ArgumentError("source file path must be nonempty"))
    if !isabspath(path)
        base isa AbstractString && isabspath(base) || throw(
            ArgumentError(
                "source file path must be absolute, or relative with an absolute base directory"
            )
        )
        path = joinpath(base, path)
    end
    normpath(path)
end

"""
    InSourceFile(path; base = nothing)

Select occurrences whose recorded source file is `path`. The joinpoint's file is the
one of its recorded line node in the target AST (chosen as described for `AtSource`),
not the file where the Pointcut was written (`pc.file`). `path` is absolute, or
relative to the absolute directory `base`; both it and recorded files are compared
after `normpath`. An occurrence whose file is unknown or relative never matches.
"""
struct InSourceFile <: PointcutCondition
    path::String
    InSourceFile(path::AbstractString; base = nothing) =
        new(source_condition_path(path, base))
end

"""
    AtSource(path; base = nothing, first_line, last_line = first_line)

Select occurrences whose recorded source file is `path`, as in `InSourceFile`, and whose
recorded line is within `first_line:last_line`. The recorded line is one line node,
not the lines the occurrence's expression spans. An expression with a line node among
its arguments records the first one. Any other occurrence records the last line node
before it among the enclosing expression's arguments, or else the enclosing
expression's record, which can be a later line: in
`Expr(:toplevel, :(u(0)), LineNumberNode(2, file), :(f(1)))` both calls record
`file:2`. `weave` flattens nested top-level `:block` and `:toplevel` statements first.
An occurrence whose file or line is unknown (no line node applies) never matches.
"""
struct AtSource <: PointcutCondition
    path::String
    first_line::Int
    last_line::Int
    function AtSource(
        path::AbstractString;
        base = nothing,
        first_line::Int,
        last_line::Int = first_line
    )
        1 <= first_line <= last_line ||
            throw(ArgumentError("source lines must satisfy 1 <= first_line <= last_line"))
        new(source_condition_path(path, base), first_line, last_line)
    end
end

for T in (InSourceFile, AtSource)
    @eval Base.:(==)(a::$T, b::$T) = fields_equal(a, b)
    @eval Base.hash(x::$T, h::UInt) = fields_hash(x, h)
end

"""Whether a recorded `(file, line)` satisfies a source condition."""
source_matches(c::InSourceFile, file, line) = source_file_key(file) == c.path
source_matches(c::AtSource, file, line) =
    !isnothing(line) &&
    c.first_line <= line <= c.last_line &&
    source_file_key(file) == c.path

"""
    HasKeyword(name; type = nothing, hasdefault = nothing, variadic = nothing)

Select function definitions that declare the keyword parameter `name`, with any other
positional and keyword parameters. `type` requires its annotation, compared as syntax
the way `KAType` compares it (`type = :Real` or `Real`, not a subtype nor `Base.Real`).
`hasdefault` and `variadic` require a default (`timeout = 1`) or its absence and a
keyword vararg (`opts...`) or another keyword; `nothing` leaves a field open. Other
occurrences, including calls passing the keyword, never match.
"""
struct HasKeyword <: PointcutCondition
    name::Symbol
    type::Any
    hasdefault::Union{Nothing, Bool}
    variadic::Union{Nothing, Bool}
    function HasKeyword(
        name::Symbol;
        type = nothing,
        hasdefault = nothing,
        variadic = nothing
    )
        isempty(string(name)) &&
            throw(ArgumentError("keyword name must be a nonempty Symbol"))
        hasdefault isa Union{Nothing, Bool} ||
            throw(ArgumentError("hasdefault must be true, false or nothing"))
        variadic isa Union{Nothing, Bool} ||
            throw(ArgumentError("variadic must be true, false or nothing"))
        new(name, type_syntax(type), hasdefault, variadic)
    end
end
HasKeyword(name; kwargs...) = throw(ArgumentError("keyword name must be a nonempty Symbol"))
Base.:(==)(a::HasKeyword, b::HasKeyword) = fields_equal(a, b)
Base.hash(x::HasKeyword, h::UInt) = fields_hash(x, h)

"""The value that `c` requires of each of `KEYWORD_RECORD_FIELDS`, in that order, or
`nothing` where it leaves the field open. The name is always required."""
keyword_record_required(c::HasKeyword) =
    (c.name, c.variadic, c.hasdefault, isnothing(c.type) ? nothing : syntax_key(c.type))

"""Whether keyword declaration `spec` has the values that `required` gives, as
`keyword_record_required` lists them."""
function keyword_record_holds(required, spec::ArgumentSpec)
    # The type key is made only when the type is required.
    type_key = isnothing(last(required)) ? "" : signature_type_key(spec)
    all(map(KEYWORD_RECORD_FIELDS, required) do field, value
        isnothing(value) || isequal(field.declared(spec, type_key), value)
    end)
end

"""
    HasWhereUpperBound(bound; parameter = nothing)

Select method definitions whose own `where` declaration writes the upper bound `bound`
for a type parameter, named `parameter` unless `nothing`: `f(x::T) where {T <: Real}`,
`where {Int <: T <: Real}`, and in `where {S <: Vector{T}} where {T <: Real}` each of
`S` and `T`. `bound` is compared as syntax, the way `AType` compares annotations
(`:Real` or `Real`; not a subtype, an alias nor `Base.Real`). `where T` and a lower
bound alone (`where {T >: Int}`) declare no upper bound, and a `where` inside an
argument or return type (`x::(Vector{T} where {T <: Real})`, and the short form
`f(x)::T where {T <: Real} = x`, which Julia parses as the return type
`T where {T <: Real}`) is not the method's declaration. Other occurrences never match.
"""
struct HasWhereUpperBound <: PointcutCondition
    bound::Any
    parameter::Union{Nothing, Symbol}
    function HasWhereUpperBound(bound; parameter = nothing)
        isnothing(bound) && throw(ArgumentError("where upper bound must not be nothing"))
        isnothing(parameter) ||
            parameter isa Symbol && !isempty(string(parameter)) ||
            throw(ArgumentError("where parameter must be a nonempty Symbol or nothing"))
        new(type_syntax(bound), parameter)
    end
end
Base.:(==)(a::HasWhereUpperBound, b::HasWhereUpperBound) = fields_equal(a, b)
Base.hash(x::HasWhereUpperBound, h::UInt) = fields_hash(x, h)

"""The parts of a where binder as `(; name, lower, upper, syntax)`, or `nothing` when it
does not declare a named parameter: `T`, `T <: U`, `T >: L`, `L <: T <: U` and
`U >: T >: L`. A missing bound is `nothing`; `syntax` is the binder itself."""
function parse_where_parameter(@nospecialize(binder))
    binder isa Symbol &&
        return (; name = binder, lower = nothing, upper = nothing, syntax = binder)
    args = ex_args(binder)
    if ex_isexpr(binder, :(<:)) || ex_isexpr(binder, :(>:))
        length(args) == 2 && args[1] isa Symbol || return nothing
        upper = ex_isexpr(binder, :(<:))
        return (;
            name = args[1],
            lower = upper ? nothing : args[2],
            upper = upper ? args[2] : nothing,
            syntax = binder
        )
    end
    ex_isexpr(binder, :comparison) && length(args) == 5 && args[3] isa Symbol ||
        return nothing
    args[2] === args[4] === :(<:) &&
        return (; name = args[3], lower = args[1], upper = args[5], syntax = binder)
    args[2] === args[4] === :(>:) &&
        return (; name = args[3], lower = args[5], upper = args[1], syntax = binder)
    nothing
end

"""The `(parameter, upper bound)` of a where binder that writes an upper bound, or
`nothing`: `T <: U`, `L <: T <: U` and `U >: T >: L`. `T` and `T >: L` have none."""
function where_upper_bound(@nospecialize(binder))
    parts = parse_where_parameter(binder)
    isnothing(parts) || isnothing(parts.upper) ? nothing : (parts.name, parts.upper)
end

"""The binders of the `where` declarations that wrap the signature of method definition
`ex` (`function`, `=` or `->`), in source order. A `where` inside an argument or return
type is not one: the return annotation `::` is passed by its value side only."""
function method_where_binders(@nospecialize(ex))
    binders = Any[]
    ex_head(ex) in (:function, :(=), :(->)) && !isempty(ex_args(ex)) || return binders
    collect_where_binders!(binders, ex_args(ex)[1])
end
function collect_where_binders!(binders, @nospecialize(signature))
    if ex_isexpr(signature, :where) && !isempty(ex_args(signature))
        # The inner declaration comes first in the source.
        collect_where_binders!(binders, ex_args(signature)[1])
        append!(binders, ex_args(signature)[2:end])
    elseif ex_isexpr(signature, :(::)) && length(ex_args(signature)) == 2
        collect_where_binders!(binders, ex_args(signature)[1])
    end
    binders
end

"""The `(parameter, upper bound)` pairs that method definition `ex` writes on its own
`where` declarations, in source order."""
method_where_upper_bounds(@nospecialize(ex)) = Tuple{Symbol, Any}[
    b for b in map(where_upper_bound, method_where_binders(ex)) if !isnothing(b)
]

"""The `_ajwherebounds` attribute of a method definition, or `nothing` without an
explicit upper bound: `;`, then for each bound in source order the `syntax_key` of the
bound and the parameter name, each after `|`, and a closing `;`, as in
`;|s:Real|T;`. Each record therefore starts with `;|` and ends with `;`, which no field
text contains (see `write_record_text`)."""
function where_bound_records(@nospecialize(ex))
    bounds = method_where_upper_bounds(ex)
    isempty(bounds) && return nothing
    io = IOBuffer()
    print(io, ';')
    for (name, bound) in bounds
        print(io, '|')
        write_record_text(io, syntax_key(bound))
        print(io, '|')
        write_record_text(io, String(name))
        print(io, ';')
    end
    String(take!(io))
end

"""Whether `(parameter, upper bound)` pair `bound` satisfies `c`."""
where_bound_holds(c::HasWhereUpperBound, bound) =
    (isnothing(c.parameter) || first(bound) === c.parameter) &&
    syntax_key(last(bound)) == syntax_key(c.bound)

const REFERENCE_KINDS = (:index, :field)

"""
    ReferenceKind(kind)

Select reference reads whose last operation, the outermost step of the chain, is an
index (`kind = :index`: `a[i]`, `a[i][j]`, `obj.field[i]`, `f()[1]`) or a field
(`kind = :field`: `obj.field`, `a[i].field`, `f().x`). The other steps do not matter,
unlike the `@ref` text that `:reference_array` and `:reference_struct` compare. A read
without an index, `r[]`, is an index read, selected only beside `index_count = 0`.
Other occurrences, assignments included, never match.
"""
struct ReferenceKind <: PointcutCondition
    kind::Symbol
    function ReferenceKind(kind::Symbol)
        kind in REFERENCE_KINDS ||
            throw(ArgumentError("reference kind must be one of $REFERENCE_KINDS"))
        new(kind)
    end
end

# The built-in finite conditions: each is one XPath predicate on the element itself,
# also decided by the walk. Add a new such condition here.
const BuiltinCondition = Union{
    NamePrefix,
    Tagged,
    ModulePath,
    Broadcasting,
    InSourceFile,
    AtSource,
    HasKeyword,
    HasWhereUpperBound,
    ReferenceKind
}

"""Require a strict lexical ancestor selected by scope; never use runtime call ancestry."""
struct Within <: PointcutCondition
    scope::Pointcut
    function Within(scope::Pointcut)
        require_static_pointcut(
            scope,
            "Within scopes are lexical and must not contain dynamic conditions"
        )
        new(scope)
    end
end

module_pointcut(::Pointcut) = false
module_pointcut(pc::PointcutObject) = pc.pctype == :module

"""A base selector and a flat immutable tuple of finite conditions."""
struct FilteredPointcut{P <: Pointcut, C <: Tuple} <: Pointcut
    base::P
    conditions::C
    function FilteredPointcut(
        @nospecialize(base::Pointcut),
        @nospecialize(conditions::Tuple)
    )
        check_filtered(base, conditions)
        new{typeof(base), typeof(conditions)}(base, conditions)
    end
end
module_pointcut(pc::FilteredPointcut) = module_pointcut(pc.base)

# Compiled once: each count of conditions is a new tuple type.
Base.@nospecializeinfer function check_filtered(
    @nospecialize(base::Pointcut),
    @nospecialize(conditions::Tuple)
)
    base isa FilteredPointcut &&
        throw(ArgumentError("FilteredPointcut base must be unfiltered"))
    # Indexed: iterating a tuple of unknown type dispatches per element.
    n = length(conditions)
    for i = 1:n
        getfield(conditions, i) isa PointcutCondition ||
            throw(ArgumentError("expected pointcut conditions"))
    end
    for i = 1:n
        getfield(conditions, i) isa ModulePath &&
            !module_pointcut(base) &&
            throw(ArgumentError("ModulePath requires a module pointcut"))
    end
    nothing
end

Base.:&(pc::Pointcut, condition::PointcutCondition) = FilteredPointcut(pc, (condition,))
Base.:&(@nospecialize(pc::FilteredPointcut), @nospecialize(condition::PointcutCondition)) =
    FilteredPointcut(getfield(pc, :base), (getfield(pc, :conditions)..., condition))

# `pc & c1 & c2 & ...` for PointcutConditions, built at once with the same checks and result.
function add_conditions(@nospecialize(pc::Pointcut), conditions)
    isempty(conditions) && return pc
    pc isa FilteredPointcut || return FilteredPointcut(pc, Tuple(conditions))
    FilteredPointcut(getfield(pc, :base), (getfield(pc, :conditions)..., conditions...))
end

WithinModule(path::Tuple) = Within(Pointcut(:module) & ModulePath(path))
WithinModule(path) =
    throw(ArgumentError("module path must be a nonempty tuple of nonempty Symbols"))

function Base.getproperty(pc::FilteredPointcut, name::Symbol)
    name in (:file, :line) && return getproperty(getfield(pc, :base), name)
    getfield(pc, name)
end
Base.propertynames(pc::FilteredPointcut, private::Bool = false) =
    (fieldnames(typeof(pc))..., :file, :line)
pointcut_source(pc::FilteredPointcut) = pointcut_source(getfield(pc, :base))

condition_predicate(
    c::NamePrefix
) = "@name and starts-with(@name, $(xpath_literal(c.prefix)))"
condition_predicate(
    c::Tagged
) = "contains(concat(' ', normalize-space(@attr), ' '), $(xpath_literal(" " * string(c.tag) * " ")))"
condition_predicate(c::Broadcasting) =
    c.broadcast ? "@parallel='true'" : "not(@parallel='true')"
# `_ajrefkind` is written on every reference read; see `reference_kind`.
condition_predicate(c::ReferenceKind) = "@_ajrefkind=$(xpath_literal(string(c.kind)))"
# `_ajfile` and `_ajline` are written only for a known absolute file and a known line.
condition_predicate(c::InSourceFile) = "@_ajfile=$(xpath_literal(c.path))"
function source_line_bound(value::Int, lower::Bool)
    op = lower ? ">" : "<"
    value <= 9007199254740991 && return "@_ajline$op=$value"
    # XPath 1.0 numbers cannot distinguish adjacent integers above 2^53.
    # Decimal width and two exact chunks cover every positive Int line number.
    digits = string(value)
    width = length(digits)
    split = width - 9
    high = parse(Int, digits[1:split])
    low = parse(Int, digits[(split+1):end])
    prefix = "substring(@_ajline,1,$split)"
    suffix = "substring(@_ajline,$(split+1))"
    # The width test counts a minus sign as a digit, so a lower bound first excludes
    # lines below one; an upper bound is only ever joined with a lower bound of at least one.
    guard = lower ? "@_ajline>=1 and " : ""
    "($guard(string-length(@_ajline)$op$width or " *
    "(string-length(@_ajline)=$width and " *
    "($prefix$op$high or ($prefix=$high and $suffix$op=$low)))))"
end

condition_predicate(c::AtSource) =
    "@_ajfile=$(xpath_literal(c.path)) and " *
    source_line_bound(c.first_line, true) *
    " and " *
    source_line_bound(c.last_line, false)
# A record of `_ajkeywords` holds the required values: the fields up to the last required
# one, from `;|`, end with `|`, or with `;` after the type. An open field before it is a
# flag, which is either of two values; the name is always required.
function condition_predicate(c::HasKeyword)
    required = keyword_record_required(c)
    n = findlast(!isnothing, required)
    patterns = [";"]
    for value in required[1:n]
        patterns = [
            pattern * "|" * sprint(write_record_text, field_text(v)) for
            pattern in patterns for v in (isnothing(value) ? (false, true) : (value,))
        ]
    end
    ending = n == length(required) ? ";" : "|"
    join(
        (
            "contains(@_ajkeywords,$(xpath_literal(pattern * ending)))" for
            pattern in patterns
        ),
        " or "
    )
end
# A record of `_ajwherebounds` has the bound, then the parameter when one is required.
function condition_predicate(c::HasWhereUpperBound)
    pattern = ";|" * sprint(write_record_text, syntax_key(c.bound)) * "|"
    isnothing(c.parameter) ||
        (pattern *= sprint(write_record_text, String(c.parameter)) * ";")
    "contains(@_ajwherebounds,$(xpath_literal(pattern)))"
end
function condition_predicate(c::ModulePath)
    parts = [
        "self::module",
        "count(ancestor::module)=$(length(c.path)-1)",
        "@name=$(xpath_literal(string(last(c.path))))"
    ]
    for (i, name) in enumerate(reverse(c.path[1:(end-1)]))
        push!(parts, "ancestor::module[$i][@name=$(xpath_literal(string(name)))]")
    end
    join(parts, " and ")
end
function condition_predicate(c::Within)
    predicate = condition_xpath_predicate(c)
    isnothing(predicate) && throw(
        ArgumentError(
            "XPath string conversion cannot guarantee Within scope equivalence for these selectors; weave supports them at the input document"
        )
    )
    predicate
end
# The predicate form of a condition for `xpath_predicate`, or `nothing`.
condition_xpath_predicate(::PointcutCondition) = nothing
condition_xpath_predicate(c::BuiltinCondition) = condition_predicate(c)
function condition_xpath_predicate(c::Within)
    scope = xpath_predicate(c.scope)
    # ancestor excludes the context node itself.
    isnothing(scope) ? nothing : "ancestor::*[" * scope * "]"
end

selection_key(pc::Pointcut) = (:xpath, to_xpath(pc))
selection_key(pc::FilteredPointcut) =
    (:filtered, selection_key(pc.base), map(condition_selection_key, pc.conditions))
condition_selection_key(c::PointcutCondition) = (:predicate, condition_predicate(c))
condition_selection_key(c::Within) = (:within, selection_key(c.scope))

# Custom predicates use each candidate's singleton context, including numeric predicates.
condition_filter_predicate(c::PointcutCondition) = "self::*[" * condition_predicate(c) * "]"
condition_filter_predicate(c::Union{BuiltinCondition, Within}) = condition_predicate(c)

function to_xpath(pc::FilteredPointcut)
    "(" *
    to_xpath(pc.base) *
    ")" *
    join(("[" * condition_filter_predicate(c) * "]" for c in pc.conditions))
end

validate(pc::Pointcut, advices::Advices) = validate(typeof(pc), advices)
validate(pc::FilteredPointcut, advices::Advices) = validate(pc.base, advices)
