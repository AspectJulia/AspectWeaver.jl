# Continuations carry values, never the caller's unevaluated operand expressions.
@inline function call_proceed_replacement(replacement, keywords)
    usage = "Call proceed expects () or (args::Tuple, kwargs::NamedTuple)"
    isempty(keywords) || throw(ArgumentError(usage))
    isempty(replacement) && return nothing
    length(replacement) == 2 && replacement[1] isa Tuple && replacement[2] isa NamedTuple ||
        throw(ArgumentError(usage))
    replacement
end

struct RuntimeCallProceed{F, A, K}
    target::F
    args::A
    kwargs::K
end

function (proceed::RuntimeCallProceed)(replacement...; kwargs...)
    replacement = call_proceed_replacement(replacement, kwargs)
    if isnothing(replacement)
        proceed.target(proceed.args, proceed.kwargs)
    else
        proceed.target(replacement[1], replacement[2])
    end
end

# A literal power also passes on whether the replaced operands keep its literal exponent.
struct RuntimeLiteralPowerProceed{F, A, K, L}
    target::F
    args::A
    kwargs::K
    literal::L
end

function (proceed::RuntimeLiteralPowerProceed)(replacement...; kwargs...)
    replacement = call_proceed_replacement(replacement, kwargs)
    if isnothing(replacement)
        proceed.target(proceed.args, proceed.kwargs, proceed.literal)
    else
        args, keywords = replacement
        proceed.target(args, keywords, literal_power_after(proceed.literal, args, keywords))
    end
end

# Execution proceed re-runs the selected body with new bindings; it never re-dispatches.
# `args` holds one value per positional binding and `kwargs` one per keyword binding,
# in the same layout as typed execution information.
struct RuntimeExecutionProceed{F, A <: Tuple, K <: NamedTuple}
    target::F
    args::A
    kwargs::K
end

function (proceed::RuntimeExecutionProceed)(replacement...; kwargs...)
    usage = "Execution proceed expects () or (args::Tuple, kwargs::NamedTuple) with one value per declared binding"
    isempty(kwargs) || throw(ArgumentError(usage))
    isempty(replacement) && return proceed.target(proceed.args, proceed.kwargs)
    length(replacement) == 2 && replacement[1] isa Tuple && replacement[2] isa NamedTuple ||
        throw(ArgumentError(usage))
    args, keywords = replacement
    length(args) == length(proceed.args) || throw(
        ArgumentError(
            "Execution proceed expects $(length(proceed.args)) positional bindings; got $(length(args))"
        )
    )
    # NamedTuple names are compile-time constants; this check folds without allocating.
    length(keywords) == length(proceed.kwargs) &&
    all(name -> haskey(proceed.kwargs, name), keys(keywords)) || throw(
        ArgumentError(
            "Execution proceed expects keyword bindings $(keys(proceed.kwargs)); got $(keys(keywords))"
        )
    )
    proceed.target(args, keywords)
end

"""
Return the reason an Around execution body is unsupported, or `nothing`. A `@goto`/`@label`
closed inside a nested function (`function`, `->`, `do` block or short-form method) stays
in that function's frame and is exempt; `nested` is true inside such a frame. Constructor
`new` is rejected at any depth.
"""
function runtime_execution_hazard(ex, nested::Bool = false)
    ex isa Expr || return nothing
    ex.head == :inert && return nothing
    if ex.head == :quote
        # Quoted syntax is data; only interpolations run when the quote is built.
        hazard = nothing
        foreach_quote_interpolation(ex) do arg
            isnothing(hazard) && (hazard = runtime_execution_hazard(arg, nested))
        end
        return hazard
    elseif ex.head == :new
        return "goto/label and constructor new are unsupported in Around execution"
    elseif ex.head in (:symbolicgoto, :symboliclabel, :goto, :label)
        nested ||
            return "goto/label and constructor new are unsupported in Around execution"
    elseif ex.head == :macrocall && !isempty(ex.args)
        name = ex.args[1]
        if name isa GlobalRef && name.mod === Base
            name = name.name
        elseif Meta.isexpr(name, :(.)) && length(name.args) == 2
            name = name.args[2] isa QuoteNode ? name.args[2].value : name.args[2]
        end
        if !nested && name in (Symbol("@goto"), Symbol("@label"))
            return "goto/label are unsupported in Around execution"
        end
    end
    inner =
        nested ||
        ex.head in (:function, :->) ||
        ex.head == :(=) && !isempty(ex.args) && has_function_head(ex.args[1])
    for arg in ex.args
        hazard = runtime_execution_hazard(arg, inner)
        isnothing(hazard) || return hazard
    end
    nothing
end

"""
Return the reason an Around at `param` is unsupported, or `nothing`. `hazards`, when
given, keeps the hazard of each execution body (by identity) for one selection, so that
many Aspects selecting one execution walk its body once; the reason stays per call.
"""
function validate_runtime_around(param; hazards = nothing)
    if param isa JoinPointParamCallFunction
        try
            callee, _ = call_parts(param.original_full_expr)
            callee == :(|>) && return ArgumentError(
                "Around does not support pipe calls with multiple logical callees"
            )
        catch err
            err isa ArgumentError || rethrow()
            return ArgumentError(
                "Around supports ordinary call/do joinpoints only: $(err.msg)"
            )
        end
    elseif param isa JoinPointParamExecutionFunction
        body = param.original_body_expr
        hazard =
            isnothing(hazards) ? runtime_execution_hazard(body) :
            get!(() -> runtime_execution_hazard(body), hazards, body)
        isnothing(hazard) || return ArgumentError(hazard)
    else
        # A proceed closure around an assignment or reference would turn a top-level
        # assignment into a closure local and box reassigned locals.
        reason =
            param isa Union{
                JoinPointParamAssignment,
                JoinPointParamReferenceAssignment,
                JoinPointParamReference
            } ?
            "; a proceed closure would change assignment scope and box captured locals, so use @AdviceRewrite" :
            ""
        return ArgumentError(
            "Around supports only ordinary call/do and function execution joinpoints; selected $(typeof(param))$reason"
        )
    end
    nothing
end

"""Names of the bindings that an Around proceed at `param` may replace."""
function runtime_around_bindings(param, prefix; analysis = nothing)
    if param isa JoinPointParamCallFunction
        symbols = call_frame_symbols(prefix)
        isnothing(literal_power_exponent(param)) ? Any[symbols.args, symbols.kwargs] :
        Any[symbols.args, symbols.kwargs, literal_power_symbol(prefix)]
    else
        analysis.bindings
    end
end

function runtime_around_target(
    param,
    target,
    generated,
    context,
    prefix;
    analysis = nothing
)
    if param isa JoinPointParamCallFunction
        bindings = runtime_around_bindings(param, prefix)
        inner = Expr(:function, Expr(:tuple, bindings...), target)
        proceed = Expr(
            :call,
            GlobalRef(
                @__MODULE__,
                length(bindings) == 2 ? :RuntimeCallProceed : :RuntimeLiteralPowerProceed
            ),
            inner,
            bindings...
        )
    else
        positional = execution_positional(analysis)
        keywords = execution_keywords(analysis)
        args, kwargs = gensym(prefix), gensym(prefix)
        # Local rebinding gives inner layers and the frame the replaced values.
        rebind = Any[
            [
                Expr(:local, Expr(:(=), s, Expr(:ref, args, i))) for
                (i, s) in enumerate(positional)
            ]...,
            [
                Expr(
                    :local,
                    Expr(
                        :(=),
                        s,
                        Expr(:call, GlobalRef(Base, :getfield), kwargs, QuoteNode(s))
                    )
                ) for s in keywords
            ]...
        ]
        inner = Expr(:function, Expr(:tuple, args, kwargs), Expr(:block, rebind..., target))
        proceed = Expr(
            :call,
            GlobalRef(@__MODULE__, :RuntimeExecutionProceed),
            inner,
            Expr(:tuple, positional...),
            Expr(:tuple, Expr(:parameters, [Expr(:kw, s, s) for s in keywords]...))
        )
    end
    Expr(:call, generated, proceed, context...)
end
