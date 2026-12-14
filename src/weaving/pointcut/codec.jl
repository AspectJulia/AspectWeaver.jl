# The text format is Julia syntax: evaluated after `using AspectWeaver`, it builds
# an equal Pointcut. The reader never evaluates it. It parses with Meta.parse and
# interprets only the forms listed in codec/read.jl; names are never resolved.
const _DSL_BYTES = 1_048_576
const _DSL_NODES = 100_000
const _DSL_DEPTH = 128
# Display stops nesting here. It is above `_DSL_DEPTH`, so that display of any
# value that the format accepts is not cut short.
const _DSL_SHOW_DEPTH = 512
# Bound on the nesting the parser may meet, estimated before parsing. Meta.parse
# recurses per level; on a default task stack Julia 1.10 overflows near 700 levels.
const _DSL_SCAN_DEPTH = 512
const _DSL_INTS = (Int8, Int16, Int32, Int64, Int128)
const _DSL_SCALARS = (_DSL_INTS..., map(unsigned, _DSL_INTS)..., Float16, Float32, Float64)
const _DSL_DATA = (Any, Nothing, Bool, Char, String, Symbol, Expr, QuoteNode)
const _DSL_ELEMENTS = (_DSL_DATA..., LineNumberNode, ArgumentSpec, _DSL_SCALARS...)
# Element and conversion names the reader accepts, with the usual aliases.
const _DSL_TYPES = Dict{Symbol, Type}(
    :Int => Int,
    :UInt => UInt,
    (nameof(T) => T for T in _DSL_ELEMENTS)...
)
# Conditions written as `Name(field)` and `Name(pointcut)`.
const _DSL_VALUE_CONDITIONS = Union{
    NamePrefix,
    Tagged,
    Broadcasting,
    ModulePath,
    RuntimeIf,
    RuntimeTarget,
    InSourceFile,
    ReferenceKind
}
const _DSL_SCOPE_CONDITIONS = Union{Within, CFlow, CFlowBelow}
const _DSL_CONDITIONS = Union{
    _DSL_VALUE_CONDITIONS,
    _DSL_SCOPE_CONDITIONS,
    RuntimeArgs,
    AtSource,
    HasKeyword,
    HasWhereUpperBound
}
# Never needed by the format; the reader rejects them as words outside strings.
const _DSL_KEYWORDS = Set(
    split(
        "baremodule begin break catch const continue do else elseif end export finally " *
        "for function global if import let local macro module quote return struct try " *
        "using while"
    )
)

"""
    PointcutDSLLimits(; max_bytes, max_nodes, max_depth, max_parse_depth)

Limits on one read of the pointcut DSL, passed as
`parse_pointcut(text; limits)` or `parse_condition(text; limits)`.

- `max_bytes`: size of the text in bytes (UTF-8 code units, not characters).
  Default 1 MiB (1,048,576).
- `max_nodes`: syntax nodes interpreted. Default 100,000.
- `max_depth`: nesting depth while interpreting. Default 128.
- `max_parse_depth`: nesting the parser may meet, estimated from the text before
  it is passed to `Meta.parse`. Default 512.

Each limit is an integer from 1 to its default: a limit can be tightened but not
raised. Omitted keywords keep their defaults. The value read is written again
under the same limits, so a successful read also fits `max_bytes`, `max_nodes`
and `max_depth` when written. The limits apply only to the call that receives
them.
"""
struct PointcutDSLLimits
    max_bytes::Int
    max_nodes::Int
    max_depth::Int
    max_parse_depth::Int
    function PointcutDSLLimits(;
        max_bytes::Integer = _DSL_BYTES,
        max_nodes::Integer = _DSL_NODES,
        max_depth::Integer = _DSL_DEPTH,
        max_parse_depth::Integer = _DSL_SCAN_DEPTH
    )
        for (name, value, default) in (
            (:max_bytes, max_bytes, _DSL_BYTES),
            (:max_nodes, max_nodes, _DSL_NODES),
            (:max_depth, max_depth, _DSL_DEPTH),
            (:max_parse_depth, max_parse_depth, _DSL_SCAN_DEPTH)
        )
            1 <= value <= default || throw(
                ArgumentError(
                    "PointcutDSLLimits: $name must be from 1 to $default, got $value"
                )
            )
        end
        new(max_bytes, max_nodes, max_depth, max_parse_depth)
    end
end
const _DSL_DEFAULT_LIMITS = PointcutDSLLimits()
export PointcutDSLLimits

# `strict` writes and reads with limits and checks; display (`show`) never throws
# for format reasons and prints unsupported parts with their own display.
mutable struct _DSLState
    nodes::Int
    strict::Bool
    # The limits of this call; display does not check them.
    limits::PointcutDSLLimits
    # Bytes the strict writer has dropped after the text passed the byte limit.
    dropped::Int
    # Objects that display is writing on the current path, by identity.
    path::Base.IdSet{Any}
end
_DSLState(nodes, strict, limits = _DSL_DEFAULT_LIMITS) =
    _DSLState(nodes, strict, limits, 0, Base.IdSet{Any}())
_dsl_fail(message) = throw(ArgumentError("pointcut DSL: " * message))
function _dsl_visit!(state::_DSLState, depth)
    state.strict || return nothing
    state.nodes += 1
    depth <= state.limits.max_depth || _dsl_fail("nesting limit exceeded")
    state.nodes <= state.limits.max_nodes || _dsl_fail("node limit exceeded")
    nothing
end
_dsl_excerpt(text, n = 80) = length(text) <= n ? text : first(text, n) * "…"

"""Count the nodes of quoted syntax against the limits."""
function _dsl_quoted!(x, state, depth)
    Base.@nospecialize x
    _dsl_visit!(state, depth)
    x isa QuoteNode && _dsl_quoted!(x.value, state, depth + 1)
    x isa Expr && foreach(a -> _dsl_quoted!(a, state, depth + 1), x.args)
    nothing
end

include("codec/write.jl")
include("codec/read.jl")
