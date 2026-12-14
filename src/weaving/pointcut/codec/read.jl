# Never needed outside strings: comments, commands, interpolation, macros and
# ternaries. Rejecting them leaves no construct that joins `,`-separated items.
const _DSL_REJECTED = ('#', '`', '$', '@', '?')

# A raw string, as after `var`, interpolates nothing.
function _dsl_skip_string(text, i; raw = false)
    delimiter = startswith(SubString(text, i), "\"\"\"") ? "\"\"\"" : "\""
    j = i + ncodeunits(delimiter)
    while j <= ncodeunits(text)
        if text[j] == '\\'
            j = nextind(text, j)
            j <= ncodeunits(text) && (j = nextind(text, j))
        elseif text[j] == '$' && !raw
            _dsl_fail("string interpolation is not permitted; write \\\$ for a dollar sign")
        elseif startswith(SubString(text, j), delimiter)
            return j + ncodeunits(delimiter)
        else
            j = nextind(text, j)
        end
    end
    _dsl_fail("unterminated string")
end

function _dsl_skip_char(text, i)
    j = nextind(text, i)
    if j <= ncodeunits(text) && text[j] == '\\'
        # `\n`, `\'`, `\x41`, `é`: an escape hides no brackets. An invalid sequence
        # such as `'\xc0\x80'` is several escapes in one literal.
        while j <= ncodeunits(text) && text[j] == '\\'
            j = nextind(text, j)
            j <= ncodeunits(text) && (j = nextind(text, j))
            digits = 0
            while j <= ncodeunits(text) && digits < 8 && isxdigit(text[j])
                j = nextind(text, j)
                digits += 1
            end
        end
    elseif j <= ncodeunits(text)
        j = nextind(text, j)
    end
    j <= ncodeunits(text) && text[j] == '\'' || _dsl_fail("invalid character literal")
    j + 1
end

"""Reject text the parser might nest deeper than `max_parse_depth`, before parsing.

Strings and characters are skipped as Julia lexes them, and `'` is read only as
a character (never adjoint). Outside them, keywords and `_DSL_REJECTED` are
rejected, and every operator character, opening bracket or word operator adds a
level to the bracketed item it is in. Items separated by `,` or `;` are siblings.
"""
function _dsl_scan(text::String, max_parse_depth::Int = _DSL_SCAN_DEPTH)
    # Per open bracket: its closer, levels in the current item, the deepest
    # bracket nested in that item, and the deepest finished item. `path` sums the
    # levels of the enclosing items.
    closers, levels, inner, deepest, path = Char[], [0], [0], [0], Int[]
    bound() = max(deepest[end], levels[end] + 1 + inner[end])
    i = 1
    while i <= ncodeunits(text)
        c = text[i]
        next = nextind(text, i)
        if c == '"'
            next = _dsl_skip_string(text, i)
        elseif c == '\''
            # After a name, number, closing bracket, string or Char, `'` is an adjoint;
            # after an operator such as `-`, `!`, `:` or `<`, it opens a Char.
            previous = i == 1 ? ' ' : text[prevind(text, i)]
            (isletter(previous) || isdigit(previous) || previous in "_)]}\"'") &&
                _dsl_fail("the adjoint ' is not supported")
            next = _dsl_skip_char(text, i)
        elseif isletter(c) || isdigit(c) || c == '_'
            while next <= ncodeunits(text) &&
                  (isletter(text[next]) || isdigit(text[next]) || text[next] in "_!")
                next = nextind(text, next)
            end
            word = SubString(text, i, prevind(text, next))
            # `var"..."` and string macros such as `r"..."` interpolate nothing.
            next <= ncodeunits(text) &&
                text[next] == '"' &&
                (next = _dsl_skip_string(text, next; raw = true))
            # A keyword is allowed only as a quoted Symbol such as `PC(:module)`, also
            # after an operator, as in `a => :end`.
            j = i > 1 && codeunit(text, i - 1) == UInt8(':') ? prevind(text, i - 1) : -1
            while j > 0 && isspace(text[j])
                j = prevind(text, j)
            end
            quoted =
                j == 0 ||
                j > 0 && !(isletter(text[j]) || isdigit(text[j]) || text[j] in "_)]}\"'")
            word in _DSL_KEYWORDS &&
                !quoted &&
                _dsl_fail("the keyword $word is not permitted")
            word in ("where", "in", "isa") && (levels[end] += 1)
        elseif c in "([{"
            levels[end] += 1
            push!(closers, ")]}"[findfirst(c, "([{")])
            push!(path, levels[end] + 2 + (isempty(path) ? 0 : path[end]))
            push!(levels, 0), push!(inner, 0), push!(deepest, 0)
        elseif c in ")]}"
            !isempty(closers) && pop!(closers) == c ||
                _dsl_fail("unbalanced or mismatched brackets")
            value = bound() + 2
            pop!(path)
            pop!(levels), pop!(inner), pop!(deepest)
            inner[end] = max(inner[end], value)
        elseif c in ",;"
            isempty(closers) && _dsl_fail("expected a single expression")
            deepest[end] = bound()
            levels[end] = inner[end] = 0
        elseif c in _DSL_REJECTED
            _dsl_fail("$c is not permitted outside strings")
        elseif !isspace(c)
            levels[end] += 1
        end
        bound() + (isempty(path) ? 0 : path[end]) <= max_parse_depth ||
            _dsl_fail("nesting limit exceeded")
        i = next
    end
    isempty(closers) || _dsl_fail("unclosed bracket")
    nothing
end

"""Positional values and `name=value` keywords of a call, in written order."""
function _dsl_arguments(args, state, depth)
    positional, keywords = Any[], Pair{Symbol, Any}[]
    # Short lists are searched; a Set takes over once a call has many keywords.
    seen = nothing
    for arg in args, ex in (Meta.isexpr(arg, :parameters) ? arg.args : (arg,))
        if Meta.isexpr(arg, :parameters) || Meta.isexpr(ex, :kw)
            Meta.isexpr(ex, :kw, 2) && ex.args[1] isa Symbol ||
                _dsl_fail("keyword arguments must be written name=value")
            name = ex.args[1]
            duplicate = if isnothing(seen)
                length(keywords) >= 16 && (seen = Set{Symbol}(first.(keywords)))
                any(p -> p.first === name, keywords)
            else
                name in seen
            end
            duplicate && _dsl_fail("duplicate keyword $name")
            isnothing(seen) || push!(seen, name)
            push!(keywords, name => _dsl_eval(ex.args[2], state, depth + 3))
        else
            push!(positional, _dsl_eval(ex, state, depth + 1))
        end
    end
    positional, keywords
end

"""`T[values...]`, or `[values...]` with the element type Julia's `vect` gives it."""
function _dsl_vector(T, values)
    if isnothing(T)
        promoted = foldl((t, v) -> promote_type(t, typeof(v)), values; init = Union{})
        T = promoted === Union{} ? Any : promoted
    end
    try
        convert(Vector{T}, values)
    catch error
        error isa Union{InexactError, MethodError} || rethrow()
        _dsl_fail("the elements cannot be stored in $(nameof(T))[...]")
    end
end

const _DSL_NUMBER = Union{_DSL_SCALARS...}
# One-argument calls by the argument type they require; constructors validate more.
const _DSL_UNARY = Dict{Symbol, Tuple{Type, Any}}(
    (
        nameof(f) => (T, f) for (T, fs) in (
            String => (Symbol, NamePrefix),
            Symbol => (Tagged, ReferenceKind),
            Bool => (Broadcasting,),
            Any => (ModulePath, WithinModule, RuntimeIf, RuntimeTarget),
            Pointcut => (Within,),
            _DSL_NUMBER => (-, _DSL_SCALARS...)
        ) for f in fs
    )...,
    :Int => (_DSL_NUMBER, Int),
    :UInt => (_DSL_NUMBER, UInt)
)

# Calls checked only by the methods they reach; one-argument calls check their type.
const _DSL_CALLS = Dict{Symbol, Any}(
    :PC => Pointcut,
    :Pointcut => Pointcut,
    :| => |,
    :& => &,
    :Except => Except,
    :RuntimeArgs => RuntimeArgs,
    :CFlow => CFlow,
    :CFlowBelow => CFlowBelow,
    :ArgumentSpec => ArgumentSpec,
    :InSourceFile => InSourceFile,
    :AtSource => AtSource,
    :HasKeyword => HasKeyword,
    :HasWhereUpperBound => HasWhereUpperBound
)

function _dsl_bounded_pointcut(value, limit)
    value isa Union{CompositePointcut, ExceptPointcut, FilteredPointcut, Within} ||
        return value
    pending = Tuple{Any, Int}[(value, 1)]
    while !isempty(pending)
        node, depth = pop!(pending)
        depth <= limit || _dsl_fail("nesting limit exceeded")
        if node isa CompositePointcut
            push!(pending, (node.left, depth + 1), (node.right, depth + 1))
        elseif node isa ExceptPointcut
            push!(pending, (node.base, depth + 1), (node.exclude, depth + 1))
        elseif node isa FilteredPointcut
            push!(pending, (node.base, depth + 1))
            for condition in node.conditions
                condition isa Within && push!(pending, (condition, depth + 1))
            end
        elseif node isa Within
            push!(pending, (node.scope, depth + 1))
        end
    end
    value
end

function _dsl_call(name::Symbol, args, state, depth)
    # Checked before any argument is interpreted.
    f, unary = get(_DSL_CALLS, name, nothing), get(_DSL_UNARY, name, nothing)
    isnothing(f) && isnothing(unary) && _dsl_fail("calling $name is not permitted")
    positional, keywords = _dsl_arguments(args, state, depth)
    # `|(a, b, c, ...)` of pointcuts nests one level per operand. Reject oversized
    # chains before an enclosing constructor recursively inspects that tree.
    f in (|, &) &&
        isempty(keywords) &&
        length(positional) > state.limits.max_depth &&
        all(p -> p isa Pointcut, positional) &&
        _dsl_fail("nesting limit exceeded")
    # `(&)(pc, c1, c2, ...)` of conditions adds them at once instead of one by one.
    f === (&) &&
        isempty(keywords) &&
        length(positional) > 2 &&
        positional[1] isa Pointcut &&
        all(p -> p isa PointcutCondition, @view positional[2:end]) &&
        return _dsl_bounded_pointcut(
            add_conditions(positional[1], @view positional[2:end]),
            state.limits.max_depth
        )
    # Bound each constructed subtree before a parent can recursively inspect it.
    isnothing(unary) &&
        return _dsl_bounded_pointcut(f(positional...; keywords...), state.limits.max_depth)
    T, f = unary
    what = T === Any ? "" : T === _DSL_NUMBER ? "number " : "$(nameof(T)) "
    isempty(keywords) && length(positional) == 1 && only(positional) isa T ||
        _dsl_fail("$name expects one $(what)argument")
    f(only(positional))
end

# Meta.parse reads integer literals too wide for Int64 or UInt64 as these macro calls.
# Compare module and name: a GlobalRef is not a reliable Dict key on Julia 1.10.
function _dsl_wide(ref)
    ref isa GlobalRef && ref.mod === Core || return nothing
    ref.name === Symbol("@int128_str") && return Int128
    ref.name === Symbol("@uint128_str") && return UInt128
    return nothing
end

"""Interpret one whitelisted syntax form; everything else is rejected."""
function _dsl_eval(ex, state, depth)
    Base.@nospecialize ex
    _dsl_visit!(state, depth)
    ex isa Union{Nothing, Bool, String, Char, _DSL_NUMBER} && return ex
    if ex isa Symbol
        ex === :nothing && return nothing
        ex in (:NaN, :Inf) && return ex === :NaN ? NaN : Inf
        _dsl_fail(
            "the name $ex is not permitted; write a Symbol as :name or Symbol(\"...\")"
        )
    elseif ex isa QuoteNode
        ex.value isa Union{Symbol, Bool, String, Char, _DSL_NUMBER} ||
            _dsl_fail("unsupported quoted value")
        return ex.value
    end
    ex isa Expr || _dsl_fail("unsupported syntax $(typeof(ex))")
    head, args = ex.head, ex.args
    if head === :quote && length(args) == 1
        # Quoted syntax is data, kept as written; the scan has rejected `$`.
        _dsl_quoted!(args[1], state, depth + 1)
        return args[1]
    elseif head === :tuple
        return Tuple(_dsl_eval(a, state, depth + 1) for a in args)
    elseif head in (:vect, :ref)
        T = head === :ref ? get(_DSL_TYPES, get(args, 1, nothing), nothing) : nothing
        head === :ref &&
            isnothing(T) &&
            _dsl_fail(
                "typed vectors must use one of the element types " *
                join(map(nameof, _DSL_ELEMENTS), ", ")
            )
        items = head === :ref ? @view(args[2:end]) : args
        return _dsl_vector(T, Any[_dsl_eval(a, state, depth + 1) for a in items])
    elseif head === :macrocall && length(args) == 3 && !isnothing(_dsl_wide(args[1]))
        value = tryparse(_dsl_wide(args[1]), string(args[3]))
        value === nothing && _dsl_fail("invalid integer literal")
        return value
    elseif head === :call && !isempty(args) && args[1] isa Symbol
        try
            return _dsl_call(args[1], @view(args[2:end]), state, depth)
        catch error
            error isa ArgumentError && startswith(error.msg, "pointcut DSL: ") && rethrow()
            error isa
            Union{ArgumentError, MethodError, TypeError, InexactError, UndefKeywordError} ||
                rethrow()
            _dsl_fail("$(args[1]): " * _dsl_excerpt(diagnostic_message(error)))
        end
    end
    _dsl_fail(
        "unsupported syntax $(head === :call ? "call" : repr(head)); only PC(...), |, &, Except, conditions and data are permitted"
    )
end

"""Read `text` with the limits and the whitelisted syntax, and return the value
when it is a `T` that the strict writer can write back. Both public readers share
this; only the expected root type differs."""
function _dsl_read(
    text::AbstractString,
    ::Type{T},
    limits::PointcutDSLLimits;
    reread::Bool = true
) where {T}
    # Checked before a large SubString is copied.
    text isa SubString{String} &&
        ncodeunits(text) > limits.max_bytes &&
        _dsl_fail("byte limit exceeded")
    input = String(text)
    ncodeunits(input) <= limits.max_bytes || _dsl_fail("byte limit exceeded")
    # Character classification below raises on invalid UTF-8; no value is written so.
    Base.isvalid(input) || _dsl_fail("invalid UTF-8")
    _dsl_scan(input, limits.max_parse_depth)
    ex = try
        Meta.parse(input; raise = true)
    catch error
        error isa Meta.ParseError || rethrow()
        _dsl_fail(
            "invalid Julia syntax: " * _dsl_excerpt(replace(error.msg, r"\s+" => " "))
        )
    end
    value = _dsl_eval(ex, _DSLState(0, true, limits), 1)
    value isa T || _dsl_fail("expected a $(nameof(T)), got a $(typeof(value))")
    # Everything returned can be written back and read again under the same limits.
    # The written form of `(&)(pc, c1, ...)` or `|(a, b, ...)` is a chain that is read
    # one operator at a time, so it needs more interpretation depth than the call
    # form; reading the written text proves it fits.
    reread && _dsl_read(_dsl_write(value, limits), T, limits; reread = false)
    value
end

"""
    parse_pointcut(text; limits = PointcutDSLLimits()) -> Pointcut

Read the text that `show` writes for a Pointcut, as in `repr(pc)` or `string(pc)`. The text is parsed with `Meta.parse`
and never evaluated: only `PC(...)`, `|`, `&`, `Except`, the condition constructors
and literal data (Symbols, strings, numbers, quoted expressions, tuples and vectors)
are interpreted, and anything else raises ArgumentError. `&` binds more tightly
than `|`. A condition on its own, such as `Tagged(:x)`, is rejected; read it with
[`parse_condition`](@ref).

`limits` sets tighter limits for this call only; see [`PointcutDSLLimits`](@ref).
"""
parse_pointcut(
    text::AbstractString;
    limits::PointcutDSLLimits = _DSL_DEFAULT_LIMITS
)::Pointcut = _dsl_read(text, Pointcut, limits)

"""
    parse_condition(text; limits = PointcutDSLLimits()) -> PointcutCondition

Read the text that `show` writes for a built-in pointcut condition, as in
`repr(c)` or `string(c)`, with the syntax and limits of [`parse_pointcut`](@ref),
including its `limits` keyword.
The text must be one condition, such as `Tagged(:tracked)` or `Within(PC(:module))`;
a Pointcut or any other value raises ArgumentError.

A control-flow condition (`CFlow`, `CFlowBelow`) owns runtime state, and every
read builds a new state. Pointcuts share that state only when they use the same
value: read the text once and join that value to each pointcut.
"""
parse_condition(
    text::AbstractString;
    limits::PointcutDSLLimits = _DSL_DEFAULT_LIMITS
)::PointcutCondition = _dsl_read(text, PointcutCondition, limits)
