abstract type Pointcut end

"""
    pointcut_source(pc::Pointcut) -> Union{Nothing, Tuple{Any, Any}}

Source `(file, line)` where `pc` was written, or `nothing` when it is unknown.
The default reads `file` and `line` fields when the type has both, so extension
types without them need no method.
"""
pointcut_source(pc::Pointcut) =
    hasfield(typeof(pc), :file) && hasfield(typeof(pc), :line) ?
    (getfield(pc, :file), getfield(pc, :line)) : nothing

"""Source location of `pc` for messages: `file:line` or `unknown source`."""
function pointcut_location(pc::Pointcut)
    source = pointcut_source(pc)
    isnothing(source) ? "unknown source" : "$(source[1]):$(source[2])"
end

# `show` prints the syntax that `parse_pointcut` reads; see codec/write.jl.
"""The text of the marker that woven code carries before the code of `pc`'s Advice."""
debug_marker_text(pc::Pointcut) = "AOP: $pc ##= $(pointcut_location(pc)) =##"

"""The marker statement placed before the code that `pc`'s Advice inserts.

A `LineNumberNode` would name a file other than the method's own; from Julia 1.12
such a node turns the frames of the surrounding code into `macro expansion` frames
without a source line. A `meta` statement carries the text and no debug information.
"""
debug_marker(pc::Pointcut) = Expr(:meta, :aop, debug_marker_text(pc))

const Matcher = Union{Symbol, String}
const OptionalMatcher = Union{Nothing, Matcher}

# libxml2 rejects an XPath `concat` call with about 996 arguments ("Recursion limit
# exceeded"); 993 is the most that a call pointcut on the XML index evaluates. Each
# nested call costs about 10 more of that budget, so groups of 128 keep the depth low.
const XPATH_CONCAT_MAX_ARGS = 993
const XPATH_CONCAT_GROUP = 128

"""Whether `c` is a character of XML 1.0, which the index and an XPath literal can hold."""
xml_char(c::Char) =
    Base.isvalid(c) && (
        c in ('\t', '\n', '\r') ||
        '\x20' <= c <= '\ud7ff' ||
        '\ue000' <= c <= '\ufffd' ||
        c >= '\U10000'
    )

"""
    xpath_literal(value)

XPath 1.0 string literal for `value`. A value with both quote kinds becomes
`concat(...)`, split on the less frequent kind (`'` on a tie) so that the
expression has as few arguments as possible. When that call would exceed the
argument limit of libxml2, the arguments are grouped into nested `concat` calls.
"""
function xpath_literal(value::AbstractString)
    # libxml2 would raise its own error from inside the query.
    all(xml_char, value) || throw(
        ArgumentError(
            "the text $(repr(value)) contains a character outside the XML character range or invalid UTF-8, which the XML index cannot select"
        )
    )
    !occursin('\'', value) && return "'" * value * "'"
    !occursin('"', value) && return "\"" * value * "\""
    # Quotes are ASCII, so counting code units counts the characters.
    singles = doubles = 0
    for unit in codeunits(value)
        singles += unit == 0x27
        doubles += unit == 0x22
    end
    split_quote, other_quote = singles <= doubles ? ("'", "\"") : ("\"", "'")
    2 * min(singles, doubles) + 1 > XPATH_CONCAT_MAX_ARGS &&
        return nested_concat(value, split_quote, other_quote)
    # Close the part, emit the split quote wrapped in the other kind, reopen.
    separator =
        string(split_quote, ',', other_quote, split_quote, other_quote, ',', split_quote)
    string(
        "concat(",
        split_quote,
        replace(value, split_quote => separator),
        split_quote,
        ")"
    )
end

# `concat` arguments of `xpath_literal`, grouped into calls of at most
# `XPATH_CONCAT_GROUP` arguments level by level until one expression remains.
function nested_concat(value, split_quote, other_quote)
    quoted = string(other_quote, split_quote, other_quote)
    args = String[]
    for part in eachsplit(value, split_quote)
        isempty(args) || push!(args, quoted)
        push!(args, string(split_quote, part, split_quote))
    end
    while length(args) > 1
        args = [
            length(group) == 1 ? only(group) : string("concat(", join(group, ','), ")")
            for group in Iterators.partition(args, XPATH_CONCAT_GROUP)
        ]
    end
    only(args)
end

"""Name condition shared by pointcuts: a Symbol matches exactly, a String by substring."""
function name_predicate(pattern::Matcher)
    literal = xpath_literal(string(pattern))
    pattern isa Symbol ? "@name=$literal" : "contains(@name, $literal)"
end
name_predicate(::Nothing) = "true()"

"""
    @pointcut_macro Name(params...) = Constructor(args...)

Define the public macro `@Name` and its aliases, which expand to
`Constructor(args..., file, line)` with the caller's source location.
"""
macro pointcut_macro(ex)
    signature, call = macro_signature(ex)
    location = (Expr(:$, :(string(__source__.file))), Expr(:$, :(__source__.line)))
    located = Expr(:call, call.args..., location...)
    esc(macro_declaration(__source__, signature, located))
end

function validate(::Any, ::Advices)
    true
end

# Built-in pointcuts and conditions compare their stored fields with `isequal` and
# hash them, so values rebuilt from the same data are equal. The default `===` would
# tell apart vectors and expressions built separately, such as those read back from
# the DSL.
function fields_equal(@nospecialize(a), @nospecialize(b))
    typeof(a) === typeof(b) || return false
    for i = 1:nfields(a)
        isequal(getfield(a, i), getfield(b, i)) || return false
    end
    true
end
function fields_hash(@nospecialize(x), h::UInt)
    h = hash(typeof(x), h)
    for i = 1:nfields(x)
        h = hash(getfield(x, i), h)
    end
    h
end

include("xpath.jl")

include("assignment.jl")
include("assignment_mutable.jl")
include("callfunction.jl")
include("execfunction.jl")
include("object.jl")
include("selectors.jl")
include("default_argument.jl")
include("conditions.jl")
include("algebra.jl")

for T in (
    PointcutXPath,
    PointcutAssignment,
    PointcutAssignmentMutable,
    PointcutCallFunction,
    PointcutExecutionFunction,
    PointcutExecutionSyntax,
    PointcutObject,
    PointcutSelector,
    PointcutDefaultArgument,
    NamePrefix,
    Tagged,
    Broadcasting,
    ModulePath,
    ReferenceKind,
    Within,
    FilteredPointcut,
    UnionPointcut,
    IntersectionPointcut,
    ExceptPointcut
)
    @eval Base.:(==)(@nospecialize(a::$T), @nospecialize(b::$T)) = fields_equal(a, b)
    @eval Base.hash(@nospecialize(x::$T), h::UInt) = fields_hash(x, h)
end

include("dynamic.jl")
include("factory.jl")
include("codec.jl")
export parse_pointcut, parse_condition
