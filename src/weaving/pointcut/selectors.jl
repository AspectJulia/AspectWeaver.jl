"""XML element of a read without an index, `r[]`. Julia parses and lowers a typed empty
array `T[]` as the same read, `getindex(T)`. Such a read is an occurrence only in an
index built for a selection that asks for it, so other selections and the XML of every
other index are unchanged; the separate element keeps `//ref` from selecting it."""
const ZERO_INDEX_ELEMENT = "zeroref"

"""XML elements of an undotted short-circuit expression, `x && y` or `x || y`, and of an
undotted chained comparison, `a < b <= c`. Like `ZERO_INDEX_ELEMENT`, they are
occurrences only in an index built for a selection that asks for them
(`selects_operations`); see `OPERATION_KINDS`."""
const SHORT_CIRCUIT_ELEMENT = "shortcircuit"
const COMPARISON_ELEMENT = "comparison"

"""Heads of undotted short-circuit expressions; their dotted forms are broadcasts."""
const SHORT_CIRCUIT_HEADS = (Symbol("&&"), Symbol("||"))

"""Selector kinds of whole short-circuit and chained comparison expressions."""
const OPERATION_KINDS = (:short_circuit, :chained_comparison)

"""A finite selector for reference, update-assignment, loop and macro XML nodes.

`:reference_array` with `parameter = 0` (`index_count = 0`) selects the reads without
an index, `r[]`, instead of the indexed reads; see `ZERO_INDEX_ELEMENT`.

`:short_circuit` selects a whole undotted `x && y` or `x || y`, the operator given by
`parameter` (`Symbol("&&")`, `Symbol("||")` or `nothing` for either), and
`:chained_comparison` a whole undotted chained comparison (`Expr(:comparison, ...)`).
Neither takes a pattern; see `SHORT_CIRCUIT_ELEMENT`.

`:macro_call` and `:macro_definition` select by the XML route only: a macro call by
its name as written in the XML, with `@` and any qualification (`Symbol("@trace")`,
`Symbol("Helpers.var\"@trace\"")`), a macro definition by its name without `@`
(`:trace`)."""
struct PointcutSelector <: Pointcut
    kind::Symbol
    pattern::OptionalMatcher
    parameter::Union{Nothing, Symbol, Int}
    file::String
    line::Int
    function PointcutSelector(
        kind::Symbol,
        pattern,
        parameter = nothing,
        file::String = "",
        line::Int = 0
    )
        if kind in OPERATION_KINDS
            isnothing(pattern) || throw(ArgumentError("$kind does not accept a pattern"))
            if kind == :short_circuit
                isnothing(parameter) ||
                    parameter in SHORT_CIRCUIT_HEADS ||
                    throw(
                        ArgumentError(
                            "op must be Symbol(\"&&\"), Symbol(\"||\") or nothing"
                        )
                    )
            else
                isnothing(parameter) ||
                    throw(ArgumentError("$kind does not accept an extra parameter"))
            end
        elseif kind in (:for, :generator)
            isnothing(pattern) || throw(ArgumentError("$kind does not accept a pattern"))
            isnothing(parameter) ||
                (parameter isa Int && !(parameter isa Bool) && parameter > 0) ||
                throw(ArgumentError("iterc must be a positive Int or nothing"))
        elseif kind in (
            :reference,
            :reference_array,
            :reference_struct,
            :update_assignment,
            :macro_call,
            :macro_definition
        )
            pattern isa OptionalMatcher ||
                throw(ArgumentError("pattern must be a Symbol, String or nothing"))
            if kind == :update_assignment
                operators =
                    (:+, :-, :*, :/, ://, :\, :^, :÷, :%, :|, :&, :⊻, :<<, :>>, :>>>)
                isnothing(parameter) ||
                    (parameter isa Symbol && parameter in operators) ||
                    throw(
                        ArgumentError(
                            "op must be a supported update operator Symbol or nothing"
                        )
                    )
            elseif kind == :reference_array
                isnothing(parameter) ||
                    parameter isa Int && !(parameter isa Bool) && parameter == 0 ||
                    throw(ArgumentError("index_count must be 0 or nothing"))
            else
                isnothing(parameter) ||
                    throw(ArgumentError("$kind does not accept an extra parameter"))
            end
        else
            throw(ArgumentError("Unknown selector kind: $kind"))
        end
        new(kind, pattern, parameter, file, line)
    end
end

validate(pc::PointcutSelector, advices::Advices) =
    pc.kind in OPERATION_KINDS ? validate_operation_advices(advices) : true

"""Advice of a whole short-circuit expression or chained comparison: Before,
AfterReturning, AfterThrowing and After, none of them WithArgs. The operands are not
evaluated before the joinpoint, so there is no argument information, and a proceed
closure or a rewrite would move a `return` in an operand away from its function."""
function validate_operation_advices(advices::Advices)
    any(
        a -> !isnothing(a) && advice_has_context(a),
        (advices.before, advices.after_returning, advices.after_throwing, advices.after)
    ) && throw(
        ArgumentError(
            "Short-circuit and chained comparison pointcuts do not support WithArgs advice"
        )
    )
    isnothing(advices.around) || throw(
        ArgumentError(
            "Short-circuit and chained comparison pointcuts support only Before, AfterReturning, AfterThrowing and After advice"
        )
    )
    true
end

function to_xpath(pc::PointcutSelector)
    if pc.kind in (:for, :generator)
        path = pc.kind == :for ? "//for[not(@comprehension)]" : "//for[@comprehension]"
        return isnothing(pc.parameter) ? path :
               path * "[@iterc=$(xpath_literal(string(pc.parameter)))]"
    end
    if pc.kind == :short_circuit
        path = "//$SHORT_CIRCUIT_ELEMENT"
        return isnothing(pc.parameter) ? path :
               path * "[@op=$(xpath_literal(string(pc.parameter)))]"
    end
    pc.kind == :chained_comparison && return "//$COMPARISON_ELEMENT"
    name = name_predicate(pc.pattern)
    pc.kind == :macro_call && return "//macrocall[$name]"
    pc.kind == :macro_definition && return "//macro[$name]"
    pc.kind == :reference && return "//ref[$name]"
    pc.kind == :reference_array &&
        pc.parameter === 0 &&
        return "//$ZERO_INDEX_ELEMENT[$name][@ref='%[]']"
    pc.kind == :reference_array && return "//ref[$name][@ref='%[]']"
    pc.kind == :reference_struct && return "//ref[$name][contains(@ref, '%.')]"
    path = "//assign[$name][@op]"
    isnothing(pc.parameter) ? path : path * "[@op=$(xpath_literal(string(pc.parameter)))]"
end

@pointcut_macro PointcutReference(pattern) = PointcutSelector(:reference, pattern, nothing)
@pointcut_macro PointcutReferenceArray(pattern) =
    PointcutSelector(:reference_array, pattern, nothing)
@pointcut_macro PointcutReferenceStruct(pattern) =
    PointcutSelector(:reference_struct, pattern, nothing)
@pointcut_macro PointcutUpdateAssignment(pattern, op = nothing) =
    PointcutSelector(:update_assignment, pattern, op)
@pointcut_macro PointcutFor(iterc = nothing) = PointcutSelector(:for, nothing, iterc)
@pointcut_macro PointcutGenerator(iterc = nothing) =
    PointcutSelector(:generator, nothing, iterc)
