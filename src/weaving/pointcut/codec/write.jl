# Display prints this for an object met again inside itself, and `…` for a value
# nested deeper than `_DSL_SHOW_DEPTH`; the strict writer rejects both by its limits.
const _DSL_CYCLE = "#= circular reference =#"

"""Write `x` one level down with `write_content(io, x, state, depth)`, which decides
only the text. Every nested value enters here, which applies the limits and, in
display, the cycle check over the objects on the current path."""
function _dsl_nested(write_content, io::IOBuffer, x, state, depth)
    Base.@nospecialize x
    _dsl_visit!(state, depth)
    if state.strict
        # The text is printed into an IOBuffer. Once it passes the byte limit, the
        # strict writer drops what it has written but still checks the rest, so
        # that any other error is reported first, as when the limit is checked on
        # the whole text.
        if position(io) > state.limits.max_bytes
            state.dropped += position(io)
            truncate(io, 0)
        end
        return write_content(io, x, state, depth)
    end
    depth > _DSL_SHOW_DEPTH && return print(io, '…')
    # Every cycle passes through a mutable object. Hashing an immutable value for
    # IdSet can recurse through its fields before the display depth limit applies.
    (!ismutable(x) || x isa Union{String, Symbol}) &&
        return write_content(io, x, state, depth)
    x in state.path && return print(io, _DSL_CYCLE)
    push!(state.path, x)
    try
        write_content(io, x, state, depth)
    finally
        delete!(state.path, x)
    end
end

function _dsl_symbol(io::IOBuffer, s::Symbol)
    text = String(s)
    plain = occursin(r"\A[A-Za-z_][A-Za-z_0-9!]*\z", text) && !(text in ("true", "false"))
    plain && return print(io, ':', text)
    print(io, "Symbol(")
    show(io, text)
    print(io, ')')
end

function _dsl_keyword(k::Symbol, state)
    text = String(k)
    # `isidentifier` raises on invalid UTF-8, which `var"..."` still displays.
    plain = Base.isvalid(text) && Base.isidentifier(text) && !(text in _DSL_KEYWORDS)
    written = plain ? text : "var\"" * Base.escape_raw_string(text) * "\""
    # The parser normalizes identifiers, also inside `var"..."`: `µ` reads as `μ`.
    state.strict &&
        !isascii(text) &&
        Meta.parse(written; raise = false) !== k &&
        _dsl_fail("the keyword name $(repr(text)) does not read back as the same name")
    written
end

function _dsl_literal(io::IOBuffer, x::Real)
    if x isa AbstractFloat
        isnan(x) && return print(io, "NaN")
        isinf(x) && return print(io, x > 0 ? "Inf" : "-Inf")
        return show(io, Float64(x))
    end
    typemin(Int) <= x <= typemax(Int) && return print(io, x)
    # A full-width hex literal reads as the unsigned type of that width; a decimal
    # outside Int reads as an Int128 literal.
    x isa Unsigned || return print(io, x)
    print(io, "0x", string(x; base = 16, pad = 2 * sizeof(x)))
end

"""Whether `dump(a; maxdepth = n)` and `dump(b; maxdepth = n)` print the same text.
Unlike `isequal(1, Int8(1))`, literal types count. Syntax is compared without
printing; other values that are not identical are printed."""
function _dsl_same(a, b, n; lines::Bool = true)
    Base.@nospecialize a b
    a === b && return true
    typeof(a) === typeof(b) || return false
    # Displayed syntax keeps its source lines, which the text does not carry.
    !lines && a isa LineNumberNode && return true
    if a isa Expr
        # `dump` shows the head and the argument count one level down and the
        # arguments two levels down.
        n > 0 || return true
        a.head === b.head && length(a.args) == length(b.args) || return false
        n > 1 || return true
        for i in eachindex(a.args)
            _dsl_same(a.args[i], b.args[i], n - 2; lines) || return false
        end
        return true
    elseif a isa QuoteNode
        return n <= 0 || _dsl_same(a.value, b.value, n - 1; lines)
    end
    a isa Union{Symbol, String} && return false
    # Not identical can still print alike, as NaNs with different payloads do.
    structure(e) = sprint(io -> dump(io, e; maxdepth = n))
    structure(a) == structure(b)
end

"""Whether the quoted Symbol `sym` needs the `:var"..."` form to read back."""
function _dsl_var_quoted(sym::Symbol)
    text = String(sym)
    # Operators written with `$`, `?`, `'` or other rejected characters cannot stand
    # bare in the text the reader accepts.
    bare(c) = !(c == '\'' || c in _DSL_REJECTED)
    !(
        Base.isvalid(text) &&
        (Base.isidentifier(text) || Base.isoperator(sym) && all(bare, text))
    )
end

"""Whether `e` holds a quoted Symbol that `_dsl_var_quoted` applies to, outside the name
of a field access or qualified macro, which prints as `a.var"x y"` itself."""
_dsl_needs_var(e) =
    if e isa QuoteNode
        e.value isa Symbol && _dsl_var_quoted(e.value)
    elseif e isa Expr
        if e.head === :. && length(e.args) == 2 && e.args[2] isa QuoteNode
            _dsl_needs_var(e.args[1])
        else
            any(_dsl_needs_var, e.args)
        end
    else
        false
    end

"""A prefix `__aop_quoted_<n>_` absent from `plain`, with `n` the smallest free number,
so that its length does not follow the length of the text it must avoid."""
function _dsl_placeholder_tag(plain)
    base = "__aop_quoted_"
    used = Set{SubString{String}}()
    start = firstindex(plain)
    last_byte = ncodeunits(plain)
    while true
        found = findnext(base, plain, start)
        isnothing(found) && break
        # `base` and digits are ASCII, so these byte offsets are character boundaries.
        first_digit = stop = last(found) + 1
        while stop <= last_byte && UInt8('0') <= codeunit(plain, stop) <= UInt8('9')
            stop += 1
        end
        stop > first_digit &&
            stop <= last_byte &&
            codeunit(plain, stop) == UInt8('_') &&
            push!(used, SubString(plain, first_digit, stop - 1))
        start = nextind(plain, first(found))
    end
    n = 0
    while string(n) in used
        n += 1
    end
    string(base, n, '_')
end

function _dsl_ast_text(x)
    plain = repr(x)
    _dsl_needs_var(x) || return plain
    placeholders = Pair{String, String}[]
    # A placeholder must not occur in the text already.
    tag = _dsl_placeholder_tag(plain)
    function substitute(e)
        if e isa QuoteNode && e.value isa Symbol
            _dsl_var_quoted(e.value) || return e
            name = "$(tag)$(length(placeholders) + 1)__"
            text = String(e.value)
            push!(placeholders, name => ":var\"" * Base.escape_raw_string(text) * "\"")
            return Symbol(name)
        end
        e isa Expr || return e
        e.head === :. &&
            length(e.args) == 2 &&
            e.args[2] isa QuoteNode &&
            return Expr(:., substitute(e.args[1]), e.args[2])
        Expr(e.head, map(substitute, e.args)...)
    end
    text = repr(substitute(x))
    # One pass over the text; each placeholder carries its index.
    pattern = Regex(tag * "(\\d+)__")
    replace(
        text,
        pattern =>
            name -> last(
                placeholders[parse(
                    Int,
                    SubString(name, length(tag) + 1, length(name) - 2)
                )]
            )
    )
end

"""Stands in displayed syntax for a branch that display cuts off."""
struct _DSLCut
    text::String
end
Base.show(io::IO, cut::_DSLCut) = print(io, cut.text)

"""`x`, or if a branch repeats an enclosing node or passes the display depth, a copy
with that branch replaced by its mark. Unchanged subtrees stay the same objects."""
function _dsl_bounded(x, path::Base.IdSet{Any}, depth)
    Base.@nospecialize x
    x isa Union{Expr, QuoteNode} || return x
    depth > _DSL_SHOW_DEPTH && return _DSLCut("…")
    if x isa QuoteNode
        value = _dsl_bounded(x.value, path, depth + 1)
        return value === x.value ? x : QuoteNode(value)
    end
    x in path && return _DSLCut(_DSL_CYCLE)
    push!(path, x)
    args = x.args
    for (i, arg) in enumerate(x.args)
        bounded = _dsl_bounded(arg, path, depth + 1)
        bounded === arg && continue
        args === x.args && (args = copy(x.args))
        args[i] = bounded
    end
    delete!(path, x)
    args === x.args ? x : Expr(x.head, args...)
end

"""A quoted expression that Meta.parse reads back as the same expression."""
function _dsl_ast(io::IOBuffer, x, state, depth)
    if state.strict
        _dsl_quoted!(x, state, depth)
    else
        # A cut branch cannot read back, so the text is displayed as an interpolation.
        bounded = _dsl_bounded(x, Base.IdSet{Any}(), depth)
        bounded === x || return print(io, ":(\$(", _dsl_ast_text(bounded), "))")
    end
    text = _dsl_ast_text(x)
    parsed = try
        Meta.parse(text)
    catch err
        is_fatal_exception(err) && rethrow()
        nothing
    end
    same =
        _dsl_same(parsed, Expr(:quote, x), 2 * state.limits.max_depth; lines = state.strict)
    same && return print(io, text)
    state.strict && _dsl_fail(
        "unsupported value: the expression $(_dsl_excerpt(text)) does not read back as the same expression"
    )
    # A name the parser normalizes (`:·`, `:µ`) would read back as another value;
    # displayed as an interpolation, the text is rejected instead.
    print(io, ":(\$(", text, "))")
end

"""Write each item with `write_item(io, item)`, separated by `, `."""
function _dsl_join(write_item, io::IOBuffer, items)
    separate = false
    for item in items
        separate && print(io, ", ")
        separate = true
        write_item(io, item)
    end
end

_dsl_data(io::IOBuffer, x, state, depth) =
    _dsl_nested(_dsl_data_content, io, x, state, depth)
_dsl_scalar(io::IOBuffer, x, state, depth) = _dsl_literal(io, x)

function _dsl_data_content(io::IOBuffer, x, state, depth)
    Base.@nospecialize x
    # Past the byte limit only the checks matter, and these values pass them all.
    state.dropped > 0 &&
        x isa Union{Nothing, Bool, String, Char, Symbol, _DSL_SCALARS...} &&
        return nothing
    child(io, v) = _dsl_data(io, v, state, depth + 1)
    x isa Union{Nothing, Bool, String, Char} && return show(io, x)
    x isa Symbol && return _dsl_symbol(io, x)
    x isa Union{Int, Float64} && return _dsl_literal(io, x)
    if typeof(x) in _DSL_SCALARS
        print(io, nameof(typeof(x)), '(')
        _dsl_literal(io, x)
        return print(io, ')')
    end
    x isa Union{Expr, QuoteNode} && return _dsl_ast(io, x, state, depth)
    if x isa ArgumentSpec
        print(io, "ArgumentSpec(")
        fields = (x.kind, x.symbol, x.type, x.isvariadic, x.hasdefault, x.expression)
        _dsl_join(child, io, fields)
        return print(io, ')')
    elseif x isa Tuple
        print(io, '(')
        _dsl_join(child, io, x)
        return print(io, length(x) == 1 ? ",)" : ")")
    elseif x isa Vector && eltype(x) in _DSL_ELEMENTS
        T = eltype(x)
        print(io, nameof(T), '[')
        if T in _DSL_SCALARS
            # Literals convert exactly to a scalar element type.
            _dsl_join(io, x) do io, v
                _dsl_nested(_dsl_scalar, io, v, state, depth + 1)
            end
        else
            _dsl_join(child, io, x)
        end
        return print(io, ']')
    end
    state.strict || return show(io, x)
    _dsl_fail("unsupported value $(_dsl_excerpt(repr(x)))")
end

"""Display of extension values, which keep their own `show`."""
function _dsl_foreign(io::IOBuffer, x)
    # The generic method would display through this function again.
    x isa Pointcut &&
        which(show, Tuple{IO, typeof(x)}) === which(show, Tuple{IO, Pointcut}) &&
        return Base.show_default(io, x)
    show(io, x)
end

_dsl_condition(io::IOBuffer, c, state, depth) =
    _dsl_nested(_dsl_condition_content, io, c, state, depth)

function _dsl_condition_content(io::IOBuffer, c, state, depth)
    data(io, x) = _dsl_data(io, x, state, depth + 1)
    name = nameof(typeof(c))
    if c isa RuntimeIf && c.name isa GlobalRef
        ref = c.name
        # A live module object has no text that reads back as the same object.
        state.strict && _dsl_fail(
            "RuntimeIf bound to the module $(sprint(show, ref.mod)) cannot be written: " *
            "read back, the text would resolve $(repr(ref.name)) by name instead of in that module object"
        )
        print(io, "RuntimeIf(GlobalRef(")
        show(io, ref.mod)
        print(io, ", ")
        data(io, ref.name)
        return print(io, "))")
    elseif c isa _DSL_VALUE_CONDITIONS
        print(io, name, '(')
        data(io, getfield(c, 1))
        return print(io, ')')
    elseif c isa _DSL_SCOPE_CONDITIONS
        print(io, name, '(')
        _dsl_pointcut(io, getfield(c, 1), state, depth + 1)
        c isa Within || !c.propagate_tasks || print(io, "; propagate_tasks = true")
        return print(io, ')')
    elseif c isa AtSource
        # The normalized absolute file and integer lines read back as written.
        print(io, "AtSource(")
        data(io, c.path)
        print(io, "; first_line = ")
        data(io, c.first_line)
        print(io, ", last_line = ")
        data(io, c.last_line)
        return print(io, ')')
    elseif c isa HasKeyword
        # The name, then only the fields that the condition requires.
        print(io, "HasKeyword(")
        data(io, c.name)
        separator = "; "
        for (key, value) in
            ((:type, c.type), (:hasdefault, c.hasdefault), (:variadic, c.variadic))
            isnothing(value) && continue
            print(io, separator, key, " = ")
            data(io, value)
            separator = ", "
        end
        return print(io, ')')
    elseif c isa HasWhereUpperBound
        print(io, "HasWhereUpperBound(")
        data(io, c.bound)
        isnothing(c.parameter) || (print(io, "; parameter = "); data(io, c.parameter))
        return print(io, ')')
    elseif c isa RuntimeArgs
        print(io, "RuntimeArgs(")
        _dsl_join(data, io, c.positional)
        if c.rest
            isempty(c.positional) || print(io, ", ")
            data(io, Symbol("..."))
        end
        isempty(c.keywords) || print(io, "; ")
        _dsl_join(io, c.keywords) do io, (k, v)
            print(io, _dsl_keyword(k, state), " = ")
            data(io, v)
        end
        return print(io, ')')
    end
    state.strict || return _dsl_foreign(io, c)
    _dsl_fail("unsupported pointcut condition $(typeof(c))")
end

"""The `PC` kind of a built-in leaf pointcut and the canonical kind whose fields it
holds, or `nothing`. Invalid fields map to a kind that the factory rejects or rebuilds
differently."""
function _dsl_kind(pc)
    pc isa PointcutXPath && return :xpath, :xpath
    pc isa PointcutCallFunction && return :call_function, :call_function
    pc isa PointcutExecutionFunction && return :execution_function, :execution_function
    pc isa PointcutAssignment && return :assignment, :assignment
    if pc isa PointcutAssignmentMutable
        kind = pc.jptype == :ref ? :assignment_array : :assignment_struct
        return kind, kind
    end
    pc isa PointcutExecutionSyntax &&
        return Symbol("execution_", replace(pc.syntax, "do" => "do_block", "-" => "_")),
        :execution_do_block
    pc isa PointcutObject && return pc.pctype, pc.pctype == :module ? :module : :struct
    pc isa PointcutSelector && return pc.kind, pc.kind
    pc isa PointcutDefaultArgument && return :default_argument, :default_argument
    nothing
end

_dsl_field(pc, key) =
    key in (:notbare, :mutable) ? pc.flag :
    key in (:iterc, :op, :index_count) ? pc.parameter : getfield(pc, key)

"""The `PC` kind and keyword fields of a built-in leaf pointcut, or `nothing`."""
function _dsl_leaf(pc)
    kinds = _dsl_kind(pc)
    isnothing(kinds) && return nothing
    kind, shape = kinds
    # Optional fields added later are written only when set, keeping earlier text.
    keys = filter(
        key -> !(key in (:type, :index_count) && isnothing(_dsl_field(pc, key))),
        PC_KIND_FIELDS[shape]
    )
    kind, NamedTuple{keys}(map(key -> _dsl_field(pc, key), keys))
end

_dsl_pointcut(io::IOBuffer, pc, state, depth) =
    _dsl_nested(_dsl_pointcut_content, io, pc, state, depth)

function _dsl_pointcut_content(io::IOBuffer, pc, state, depth)
    Base.@nospecialize pc
    sub(x) = _dsl_pointcut(io, x, state, depth + 1)
    data(x) = _dsl_data(io, x, state, depth + 1)
    if pc isa Union{UnionPointcut, IntersectionPointcut}
        # A left-nested chain of one operator is written flat, as `a | b | c` reads;
        # nested parentheses would need a parse depth that grows with its length.
        operator = pc isa UnionPointcut ? " | " : " & "
        print(io, '(')
        pending = Tuple{Pointcut, Int}[]
        left, d = pc.left, depth + 1
        while typeof(left) === typeof(pc) && (state.strict || d <= _DSL_SHOW_DEPTH)
            _dsl_visit!(state, d)
            push!(pending, (left.right, d + 1))
            left, d = left.left, d + 1
        end
        _dsl_pointcut(io, left, state, d)
        while !isempty(pending)
            right, level = pop!(pending)
            print(io, operator)
            _dsl_pointcut(io, right, state, level)
        end
        print(io, operator)
        sub(pc.right)
        return print(io, ')')
    elseif pc isa ExceptPointcut
        print(io, "Except(")
        sub(pc.base)
        print(io, ", ")
        sub(pc.exclude)
        return print(io, ')')
    elseif pc isa FilteredPointcut
        # Without conditions it is written, and read back, as its base. The
        # conditions follow in one flat chain, which `&` reads one by one.
        isempty(pc.conditions) || print(io, '(')
        sub(pc.base)
        for condition in pc.conditions
            print(io, " & ")
            _dsl_condition(io, condition, state, depth + 1)
        end
        isempty(pc.conditions) || print(io, ')')
        return nothing
    end
    leaf = _dsl_leaf(pc)
    if isnothing(leaf)
        state.strict || return _dsl_foreign(io, pc)
        _dsl_fail("unsupported pointcut $(typeof(pc))")
    end
    kind, fields = leaf
    if state.strict
        # Factory validation is deliberately shared with ordinary API construction,
        # and the factory must rebuild exactly these fields.
        rebuilt = Pointcut(kind; fields..., file = pc.file, line = pc.line)
        typeof(rebuilt) === typeof(pc) &&
        all(f -> isequal(getfield(rebuilt, f), getfield(pc, f)), fieldnames(typeof(pc))) ||
            _dsl_fail("$(typeof(pc)) fields are not in the form the factory builds")
    end
    print(io, "PC(:", kind, "; ")
    _dsl_join(io, pairs(fields)) do io, (k, v)
        print(io, k, '=')
        data(v)
    end
    isempty(fields) || print(io, ", ")
    print(io, "file=")
    data(pc.file)
    print(io, ", line=")
    data(pc.line)
    print(io, ')')
end

function _dsl_text(write_value, x, strict::Bool, limits = _DSL_DEFAULT_LIMITS)
    io = IOBuffer()
    state = _DSLState(0, strict, limits)
    write_value(io, x, state, 1)
    strict &&
        state.dropped + position(io) > limits.max_bytes &&
        _dsl_fail("byte limit exceeded")
    String(take!(io))
end

# The strict writer. A read checks its value with it under the same limits.
_dsl_write(pc::Pointcut, limits = _DSL_DEFAULT_LIMITS) =
    _dsl_text(_dsl_pointcut, pc, true, limits)
_dsl_write(c::PointcutCondition, limits = _DSL_DEFAULT_LIMITS) =
    _dsl_text(_dsl_condition, c, true, limits)

Base.show(io::IO, pc::Pointcut) = print(io, _dsl_text(_dsl_pointcut, pc, false))
Base.show(io::IO, c::_DSL_CONDITIONS) = print(io, _dsl_text(_dsl_condition, c, false))
