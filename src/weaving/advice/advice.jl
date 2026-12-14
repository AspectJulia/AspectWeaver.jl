abstract type Advice end

abstract type AdviceInsert <: Advice end

abstract type AdviceReplace <: Advice end

struct AdviceNoArg{F} <: AdviceInsert
    generator::F
end

struct AdviceWithArgs{F} <: AdviceInsert
    generator::F
    layout::Symbol

    function AdviceWithArgs(generator::F, layout::Symbol = :typed) where {F}
        layout in (:mutable, :typed) ||
            throw(ArgumentError("WithArgs layout must be :mutable or :typed"))
        new{F}(generator, layout)
    end
end

"""Layout of a WithArgs macro call `(generator)` or `(:layout, generator)`."""
function withargs_layout(args, name)
    length(args) in (1, 2) || throw(
        ArgumentError(
            "$name expects a generator, optionally preceded by :typed or :mutable"
        )
    )
    layout =
        length(args) == 1 ? :typed : first(args) isa QuoteNode ? first(args).value : nothing
    layout in (:mutable, :typed) ||
        throw(ArgumentError("$name layout must be :mutable or :typed"))
    layout
end

function withargs_macro(field, args)
    layout = withargs_layout(args, "WithArgs")
    :(Advices(; $field = AdviceWithArgs($(esc(last(args))), $(QuoteNode(layout)))))
end

struct AdviceRewrite{F} <: AdviceReplace
    generator::F
end

struct AdviceAround{F} <: AdviceReplace
    generator::F
    layout::Union{Nothing, Symbol}

    function AdviceAround(generator::F, layout = nothing) where {F}
        layout in (nothing, :typed, :mutable) ||
            throw(ArgumentError("AroundWithArgs layout must be :mutable or :typed"))
        new{F}(generator, layout)
    end
end

advice_has_context(advice::Advice) =
    advice isa AdviceWithArgs || (advice isa AdviceAround && !isnothing(advice.layout))

struct AdviceAppendFront{F} <: AdviceReplace
    generator::F
end

struct AdviceAppendBack{F} <: AdviceReplace
    generator::F
end

struct Advices
    before::Union{Nothing, AdviceInsert}
    around::Union{Nothing, AdviceReplace}
    after_returning::Union{Nothing, AdviceInsert}
    after_throwing::Union{Nothing, AdviceInsert}
    after::Union{Nothing, AdviceInsert}
    after_completion::Union{Nothing, AdviceInsert}

    function Advices(;
        before = nothing,
        around = nothing,
        after_returning = nothing,
        after_throwing = nothing,
        after = nothing,
        after_completion = nothing
    )
        new(before, around, after_returning, after_throwing, after, after_completion)
    end

end

advices_have_context(advices::Advices) = any(
    advice -> !isnothing(advice) && advice_has_context(advice),
    (
        advices.before,
        advices.around,
        advices.after_returning,
        advices.after_throwing,
        advices.after
    )
)

import Base.&

function (&)(a::Advices, b::Advices)
    values = map(fieldnames(Advices)) do field
        left, right = getfield(a, field), getfield(b, field)
        if !isnothing(left) && !isnothing(right)
            throw(ArgumentError("Cannot combine multiple $field advices with &"))
        end
        isnothing(left) ? right : left
    end
    Advices(
        before = values[1],
        around = values[2],
        after_returning = values[3],
        after_throwing = values[4],
        after = values[5],
        after_completion = values[6]
    )
end

macro define_insertion_advice(name::Symbol, field::Symbol)
    field in (:before, :after_returning, :after_throwing, :after) ||
        throw(ArgumentError("unsupported insertion advice field $field"))
    ordinary = macro_declaration(
        __source__,
        :($name(func)),
        :(Advices(; $field = AdviceNoArg(func)))
    )
    contextual = :(@export_macrowithalias macro $(Symbol(name, :WithArgs))(args...)
        withargs_macro($(QuoteNode(field)), args)
    end)
    esc(Expr(:block, ordinary, contextual))
end

@declare_macro AdviceNothing() = Advices()

@define_insertion_advice AdviceBefore before
@define_insertion_advice AdviceAfterReturning after_returning
@define_insertion_advice AdviceAfterThrowing after_throwing
@define_insertion_advice AdviceAfter after

"""
The state one Advice layer has reached when its AfterCompletion callback runs: what
the layer sends outward after its own Before, Around, target and other exit Advice.
`phase` is `:layer` once the layer has been entered and `:setup` for an outcome before
it, as a call frame evaluates its callee and arguments before it enters its layers.
"""
abstract type CompletionEvent end

"""
    Returned(value, phase)

The layer ended with the normal `value`, after its exit Advice ended normally.
A plain `return` in an execution body is the function's normal return.
"""
struct Returned{T} <: CompletionEvent
    value::T
    phase::Symbol
end

"""
    Threw(exception, phase)

`exception` is the one the layer sends outward at that point, such as the one an
AfterThrowing or After of the same layer threw in place of the target's.
"""
struct Threw{E} <: CompletionEvent
    exception::E
    phase::Symbol
end

"""
    Transferred(phase)

The layer was left by a control transfer (`return`, `break`, `continue`) in a call
operand, without the call's normal value.
"""
struct Transferred <: CompletionEvent
    phase::Symbol
end

export CompletionEvent, Returned, Threw, Transferred

# `@AdviceAfterCompletion(jp -> :(event -> ...))`: receives its layer's final state
# once, as a `CompletionEvent`, at ordinary call and execution joinpoints. Its normal
# return value is discarded.
@declare_macro AdviceAfterCompletion(func) = Advices(; after_completion = AdviceNoArg(func))

include("advicearound.jl")
