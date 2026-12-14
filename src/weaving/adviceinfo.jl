struct AdviceInfo
    advice::Advice
    pointcut::Pointcut
    param::JoinPointParam
end

"""Advice that one aspect contributes at one AST position."""
struct AdviceLayer
    before::Union{Nothing, AdviceInfo}
    around::Union{Nothing, AdviceInfo}
    after_returning::Union{Nothing, AdviceInfo}
    after_throwing::Union{Nothing, AdviceInfo}
    after::Union{Nothing, AdviceInfo}
    after_completion::Union{Nothing, AdviceInfo}
    # `true`, or a dynamic guard from `dynamic_guard` decided when the layer is entered.
    guard::Any
end

function AdviceLayer(
    advices::Advices,
    pointcut::Pointcut,
    param::JoinPointParam;
    guard = true
)
    info(advice) = isnothing(advice) ? nothing : AdviceInfo(advice, pointcut, param)
    # Without Advice there is nothing for a dynamic condition to decide, so it is not run.
    any(name -> !isnothing(getfield(advices, name)), fieldnames(Advices)) || (guard = true)
    AdviceLayer(
        info(advices.before),
        info(advices.around),
        info(advices.after_returning),
        info(advices.after_throwing),
        info(advices.after),
        info(advices.after_completion),
        guard
    )
end

"""Whether the layer's Around slot holds AST advice (Rewrite, AppendFront or AppendBack)."""
ast_layer(layer::AdviceLayer) =
    !isnothing(layer.around) &&
    layer.around.advice isa Union{AdviceRewrite, AdviceAppendFront, AdviceAppendBack}
rewrite_layer(layer::AdviceLayer) =
    !isnothing(layer.around) && layer.around.advice isa AdviceRewrite

# Most advice sets have one or two advice kinds. Empty kinds and entries share these
# vectors, which are never mutated; the first addition replaces them (see `add_info!`).
const NO_ADVICE_INFOS = AdviceInfo[]
const NO_CFLOW_ENTRIES = UInt128[]

# Kind vectors and `layers` are appended together; `layers` runs from the highest
# precedence (outermost) to the lowest.
mutable struct AdviceInfoSet

    debuginfo_pointcuts::Vector{Pointcut}
    layers::Vector{AdviceLayer}

    before::Vector{AdviceInfo}
    around::Vector{AdviceInfo}
    after_returning::Vector{AdviceInfo}
    after_throwing::Vector{AdviceInfo}
    after::Vector{AdviceInfo}
    after_completion::Vector{AdviceInfo}

    # Control-flow state identities entered at this joinpoint (those with scoped,
    # Task-propagated state also in `cflow_propagated`), and the joinpoint used
    # when the position is only an entry.
    cflow_entries::Vector{UInt128}
    cflow_propagated::Vector{UInt128}
    cflow_lookup::Union{Nothing, Set{UInt128}}
    entry_param::Union{Nothing, JoinPointParam}
    entry_pointcut::Union{Nothing, Pointcut}

    function AdviceInfoSet(
        advices::Advices,
        pointcut::Pointcut,
        param::JoinPointParam;
        guard = true
    )
        init(advice) =
            isnothing(advice) ? NO_ADVICE_INFOS : [AdviceInfo(advice, pointcut, param)]

        new(
            [pointcut],
            [AdviceLayer(advices, pointcut, param; guard)],
            init(advices.before),
            init(advices.around),
            init(advices.after_returning),
            init(advices.after_throwing),
            init(advices.after),
            init(advices.after_completion),
            NO_CFLOW_ENTRIES,
            NO_CFLOW_ENTRIES,
            nothing,
            param,
            pointcut
        )
    end

    function AdviceInfoSet(entry::Pointcut, param::JoinPointParam)
        new(
            [entry],
            AdviceLayer[],
            NO_ADVICE_INFOS,
            NO_ADVICE_INFOS,
            NO_ADVICE_INFOS,
            NO_ADVICE_INFOS,
            NO_ADVICE_INFOS,
            NO_ADVICE_INFOS,
            NO_CFLOW_ENTRIES,
            NO_CFLOW_ENTRIES,
            nothing,
            param,
            entry
        )
    end
end

const ADVICE_KINDS =
    (:before, :around, :after_returning, :after_throwing, :after, :after_completion)
@inline advice_groups(aiset) = (
    getfield(aiset, ADVICE_KINDS[1]),
    getfield(aiset, ADVICE_KINDS[2]),
    getfield(aiset, ADVICE_KINDS[3]),
    getfield(aiset, ADVICE_KINDS[4]),
    getfield(aiset, ADVICE_KINDS[5]),
    getfield(aiset, ADVICE_KINDS[6])
)

Base.convert(::Type{String}, ais::AdviceInfoSet) = begin
    "AdviceInfoSet($(join(["$field=$(getfield(ais, field))" for field in fieldnames(typeof(ais))],","))))"
end

Base.show(io::IO, ais::AdviceInfoSet) = print(io, convert(String, ais))


function appendadviceinfo!(
    aiset::AdviceInfoSet,
    advices::Advices,
    pointcut::Pointcut,
    param::JoinPointParam;
    guard = true
)::AdviceInfoSet

    push!(getfield(aiset, :debuginfo_pointcuts), pointcut)
    push!(getfield(aiset, :layers), AdviceLayer(advices, pointcut, param; guard))
    before = getfield(advices, :before)
    if !isnothing(before)
        add_info!(aiset, :before, AdviceInfo(before, pointcut, param))
    end
    around = getfield(advices, :around)
    if !isnothing(around)
        add_info!(aiset, :around, AdviceInfo(around, pointcut, param))
    end
    after_returning = getfield(advices, :after_returning)
    if !isnothing(after_returning)
        add_info!(aiset, :after_returning, AdviceInfo(after_returning, pointcut, param))
    end
    after_throwing = getfield(advices, :after_throwing)
    if !isnothing(after_throwing)
        add_info!(aiset, :after_throwing, AdviceInfo(after_throwing, pointcut, param))
    end
    after = getfield(advices, :after)
    if !isnothing(after)
        add_info!(aiset, :after, AdviceInfo(after, pointcut, param))
    end
    after_completion = getfield(advices, :after_completion)
    if !isnothing(after_completion)
        add_info!(aiset, :after_completion, AdviceInfo(after_completion, pointcut, param))
    end

    aiset
end

"""Append `info` to the `kind` vector of `aiset`, replacing a shared empty vector."""
function add_info!(aiset::AdviceInfoSet, kind::Symbol, info::AdviceInfo)
    infos = getfield(aiset, kind)::Vector{AdviceInfo}
    infos === NO_ADVICE_INFOS ? setfield!(aiset, kind, [info]) : push!(infos, info)
    aiset
end

const CFLOW_LOOKUP_THRESHOLD = 256

has_cflow_entry(aiset::AdviceInfoSet, id::UInt128) =
    isnothing(aiset.cflow_lookup) ? id in aiset.cflow_entries : id in aiset.cflow_lookup

"""Record `condition`'s state as entered at `aiset`, replacing shared empty vectors."""
function add_cflow_entry!(aiset::AdviceInfoSet, condition)
    id = condition.id
    has_cflow_entry(aiset, id) && return aiset
    entries = aiset.cflow_entries
    entries === NO_CFLOW_ENTRIES ? (aiset.cflow_entries = [id]) : push!(entries, id)
    if !isnothing(aiset.cflow_lookup)
        push!(aiset.cflow_lookup, id)
    elseif length(aiset.cflow_entries) >= CFLOW_LOOKUP_THRESHOLD
        aiset.cflow_lookup = Set(aiset.cflow_entries)
    end
    if condition.propagate_tasks
        scoped = aiset.cflow_propagated
        scoped === NO_CFLOW_ENTRIES ? (aiset.cflow_propagated = [id]) : push!(scoped, id)
    end
    aiset
end

function has_noadvice(aiset::AdviceInfoSet)::Bool
    isempty(aiset.before) &&
        isempty(aiset.around) &&
        isempty(aiset.after_returning) &&
        isempty(aiset.after_throwing) &&
        isempty(aiset.after) &&
        isempty(aiset.after_completion) &&
        isempty(aiset.cflow_entries)
end

# Construction assigns one param to every group; each append is checked by
# the weaver, so the first nonempty group represents the established type.
function compatible_param_type(aiset::AdviceInfoSet, param::JoinPointParam)
    for group in advice_groups(aiset)
        isempty(group) || return typeof(first(group).param) === typeof(param)
    end
    isnothing(aiset.entry_param) || typeof(aiset.entry_param) === typeof(param)
end

# Kind vectors and `layers` hold the same advice, so each layer is decided alone.
"""Whether `layer` needs the joinpoint's operands evaluated before its advice runs."""
function need_preresolveargs(layer::AdviceLayer)::Bool
    # Guarded layers close over the call, so operands must remain in caller scope
    # even when the guard does not need argument information.
    layer.guard !== true && return true
    !isnothing(layer.around) && layer.around.advice isa AdviceAround && return true
    for ai in (layer.before, layer.after_returning, layer.after_throwing, layer.after)
        !isnothing(ai) &&
            ai.advice isa AdviceWithArgs &&
            need_preresolveargs(ai.param) &&
            return true
    end
    false
end

function need_preresolveargs(aiset::AdviceInfoSet)::Bool
    # A call entry is counted after its operands are evaluated, inside the call frame;
    # an execution entry is counted without reading its arguments.
    !isempty(aiset.cflow_entries) &&
    !(aiset.entry_param isa JoinPointParamExecutionFunction) ||
        any(need_preresolveargs, aiset.layers)
end

