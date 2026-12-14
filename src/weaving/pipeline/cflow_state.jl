# Control-flow state is a per-Task counter keyed by a CFlow/CFlowBelow identity.
# task_local_storage is not inherited by child Tasks, so state never leaks into them
# unless the condition opts in with `propagate_tasks` (see `CFLOW_SCOPED`).
export CFlowContext, capture_cflow_context, with_cflow_context

const CFLOW_STATE_KEY = :AspectWeaver_cflow_state

struct CFlowKey
    id::UInt128
end

# Hash a native word cheaply, but retain every ID bit when resolving collisions.
@inline Base.hash(key::CFlowKey, h::UInt) = xor(key.id % UInt, h)
@inline Base.isequal(a::CFlowKey, b::CFlowKey) = isequal(a.id, b.id)
@inline Base.:(==)(a::CFlowKey, b::CFlowKey) = a.id == b.id

@inline function cflow_counts()
    storage = task_local_storage()
    counts = get(storage, CFLOW_STATE_KEY, nothing)
    if isnothing(counts)
        counts = Dict{CFlowKey, Int}()
        storage[CFLOW_STATE_KEY] = counts
    end
    counts::Dict{CFlowKey, Int}
end

@inline function cflow_enter!(counts::Dict{CFlowKey, Int}, id::UInt128)
    key = CFlowKey(id)
    counts[key] = get(counts, key, 0) + 1
    nothing
end

@inline function cflow_exit!(counts::Dict{CFlowKey, Int}, id::UInt128)
    key = CFlowKey(id)
    remaining = counts[key] - 1
    remaining == 0 ? delete!(counts, key) : (counts[key] = remaining)
    nothing
end

@inline function cflow_depth(id::UInt128)
    counts = get(task_local_storage(), CFLOW_STATE_KEY, nothing)
    isnothing(counts) ? 0 : get(counts::Dict{CFlowKey, Int}, CFlowKey(id), 0)
end

# `propagate_tasks` state is one scoped value, which a Task inherits from the scope
# that creates it. The value holds one count per active ID, sorted by ID, so a lookup
# does not depend on nesting depth. Entering builds new memory and never mutates a
# published one, which any scope or Task may still hold.
@static if isdefined(Base, :ScopedValues)
    const CFlowCounts = Memory{Pair{UInt128, Int}}
    const CFLOW_SCOPED = Base.ScopedValues.ScopedValue{CFlowCounts}(CFlowCounts(undef, 0))

    """Index of `id` in the first `n` sorted `counts`, or the negated insertion index."""
    function cflow_index(counts::CFlowCounts, id::UInt128, n = length(counts))
        lo, hi = 1, n
        while lo <= hi
            mid = (lo + hi) >>> 1
            key = first(@inbounds counts[mid])
            key == id && return mid
            key < id ? (lo = mid + 1) : (hi = mid - 1)
        end
        -lo
    end

    function cflow_scoped_depth(id::UInt128)
        counts = CFLOW_SCOPED[]
        i = cflow_index(counts, id)
        i > 0 ? last(@inbounds counts[i]) : 0
    end

    """End of the run of equal ids that starts at `j` in the sorted `ids`."""
    @inline function cflow_run_end(ids, j)
        id = @inbounds ids[j]
        while j < length(ids) && @inbounds(ids[j+1]) == id
            j += 1
        end
        j
    end

    """`old` with one more count for each occurrence in the sorted `ids`, as new memory."""
    function cflow_merge(old::CFlowCounts, ids)
        n = length(old)
        # Size exactly, so the published memory has no unused tail.
        added, j = 0, 1
        while j <= length(ids)
            last_j = cflow_run_end(ids, j)
            added += cflow_index(old, @inbounds ids[j]) < 0
            j = last_j + 1
        end
        counts = CFlowCounts(undef, n + added)
        # Copy each run of `old` between entered ids once, in one ascending pass.
        src, dst, j = 1, 1, 1
        while j <= length(ids)
            last_j = cflow_run_end(ids, j)
            id = @inbounds ids[j]
            i = cflow_index(old, id)
            stop = i > 0 ? i : -i
            copyto!(counts, dst, old, src, stop - src)
            dst += stop - src
            entered = last_j - j + 1
            counts[dst] = id => (i > 0 ? last(old[i]) + entered : entered)
            src = i > 0 ? i + 1 : stop
            dst += 1
            j = last_j + 1
        end
        copyto!(counts, dst, old, src, n - src + 1)
        counts
    end

    """`old` with one more count for each occurrence in `ids`, inserting new ids one by one."""
    @inline function cflow_insert(old::CFlowCounts, ids)
        n = length(old)
        # Size exactly, so the published memory has no unused tail.
        added = 0
        for j in eachindex(ids)
            id = ids[j]
            cflow_index(old, id) > 0 && continue
            fresh = true
            for k = 1:(j-1)
                fresh &= ids[k] != id
            end
            added += fresh
        end
        counts = CFlowCounts(undef, n + added)
        copyto!(counts, 1, old, 1, n)
        for id in ids
            i = cflow_index(counts, id, n)
            if i > 0
                counts[i] = id => last(counts[i]) + 1
            else
                copyto!(counts, -i + 1, counts, -i, n + i + 1)
                counts[-i] = id => 1
                n += 1
            end
        end
        counts
    end

    # Above this many ids, entering new ids sorts them and merges in one pass instead
    # of comparing every pair and shifting the memory per insertion.
    const CFLOW_INSERT_LIMIT = 16

    """The scope that enters `ids`; the same form `Base.ScopedValues.@with` builds."""
    function cflow_sorted_scope(ids::UInt128...)
        old = CFLOW_SCOPED[]
        counts = if length(ids) <= CFLOW_INSERT_LIMIT
            cflow_insert(old, ids)
        else
            fresh = false
            for id in ids
                cflow_index(old, id) < 0 && (fresh = true; break)
            end
            # A recursive entry finds every id and inserts nothing.
            fresh ? cflow_merge(old, ids) : cflow_insert(old, ids)
        end
        parent = Core.current_scope()::Union{Nothing, Base.ScopedValues.Scope}
        Base.ScopedValues.Scope(parent, CFLOW_SCOPED => counts)
    end
end

# A captured context holds the published counts only, never the sender's scope, so
# applying it leaves every other scoped value of the worker unchanged.
@static if isdefined(Base, :ScopedValues)
    struct CFlowContext
        counts::CFlowCounts
    end
    capture_cflow_context() = CFlowContext(CFLOW_SCOPED[])
    with_cflow_context(f, context::CFlowContext) =
        Base.ScopedValues.with(f, CFLOW_SCOPED => context.counts)
else
    # Julia 1.10 has no `propagate_tasks=true` condition, so no state to carry.
    struct CFlowContext end
    capture_cflow_context() = CFlowContext()
    with_cflow_context(f, ::CFlowContext) = f()
end

"""
    CFlowContext

The state of every `propagate_tasks=true` `CFlow`/`CFlowBelow` captured by
[`capture_cflow_context`](@ref), to apply on an existing Task with
[`with_cflow_context`](@ref). The value is immutable and holds the counts of the
entries that were active at the capture until the value is dropped. Per-Task
conditions (`propagate_tasks=false`) are never part of it.
"""
CFlowContext

"""
    capture_cflow_context() -> CFlowContext

The state of the propagated (`propagate_tasks=true`) control-flow conditions in the
current Task at this call. Later entries and exits do not change it. Use it in the
same process only. On Julia 1.10, where those conditions do not exist, the context
is empty.
"""
capture_cflow_context

"""
    with_cflow_context(f, context::CFlowContext)

Call `f()` with the propagated control-flow state set to `context`, and return its
value. Only that state changes: other scoped values of the current Task stay. The
previous state returns when `f` returns or throws, and Tasks created inside `f`
inherit `context`. One context may be applied any number of times, on any Task.
Per-Task conditions keep the state of the current Task. On Julia 1.10 this calls
`f()` unchanged.
"""
with_cflow_context

"""Run `body` with the scoped entries `ids`; the scope ends on any exit."""
cflow_scoped_frame(body, ids) = Expr(
    :tryfinally,
    body,
    nothing,
    Expr(:call, GlobalRef(@__MODULE__, :cflow_sorted_scope), sort(collect(ids))...)
)

"""The `:_` position of `RuntimeArgs`; evaluated type names are never this value."""
struct RuntimeWildcard end
const RUNTIME_WILDCARD = RuntimeWildcard()

@inline runtime_type_match(value, ::RuntimeWildcard) = true
@inline runtime_type_match(value, type) = value isa type

@inline runtime_positional_match(args::Tuple, ::Tuple{}) = true

@inline function runtime_positional_match(args::Tuple, positional::Tuple)
    type = first(positional)
    runtime_type_match(first(args), type) &&
        runtime_positional_match(Base.tail(args), Base.tail(positional))
end

@inline runtime_keyword_match(args::NamedTuple, ::Tuple{}, ::Tuple{}) = true

@inline function runtime_keyword_match(args::NamedTuple, names::Tuple, types::Tuple)
    name, type = first(names), first(types)
    haskey(args, name) &&
        runtime_type_match(getproperty(args, name), type) &&
        runtime_keyword_match(args, Base.tail(names), Base.tail(types))
end

# Above the bound of `runtime_keyword_match`, fields are read by position and each name is
# looked up once: a dynamic lookup scans the field names.
function runtime_many_keywords_match(args::NamedTuple, keywords::NamedTuple)
    names = keys(keywords)
    for i in eachindex(names)
        field = Base.fieldindex(typeof(args), names[i], false)
        field == 0 && return false
        runtime_type_match(getfield(args, field), getfield(keywords, i)) || return false
    end
    true
end

"""Match typed argument information against resolved runtime types or `RUNTIME_WILDCARD`."""
@inline function runtime_args_match(
    info,
    positional::Tuple,
    rest::Bool,
    keywords::NamedTuple
)
    args = info.args
    count_ok =
        rest ? length(args) >= length(positional) : length(args) == length(positional)
    count_ok || return false
    # Bound specialization for long patterns; short tuples retain constant field indices.
    if args isa Tuple && length(positional) <= 16
        runtime_positional_match(args, positional) || return false
    else
        for (value, type) in zip(args, positional)
            runtime_type_match(value, type) || return false
        end
    end
    if info.kargs isa NamedTuple
        length(keywords) <= 16 &&
            return runtime_keyword_match(info.kargs, keys(keywords), values(keywords))
        return runtime_many_keywords_match(info.kargs, keywords)
    end
    for (name, type) in pairs(keywords)
        haskey(info.kargs, name) || return false
        runtime_type_match(getproperty(info.kargs, name), type) || return false
    end
    true
end

runtime_if(predicate, info) = predicate(info)::Bool

"""Whether the callee that a call frame resolved is the `RuntimeTarget` value."""
runtime_target(callee, target) = callee === target

# Names in runtime conditions are globals of the module evaluating the woven code;
# locals and arguments at the joinpoint never shadow them, also inside tuple type
# parameters (`Val{(N,)}`); quoted Symbols such as `:x` stay name values. `context` is
# the position the syntax was validated in (see `walk_runtime_syntax`).
module_global_name(x::Symbol) = Expr(
    :.,
    Expr(:macrocall, GlobalRef(Base, Symbol("@__MODULE__")), LineNumberNode(0)),
    QuoteNode(x)
)
module_global_expr(x, context::Symbol) = walk_runtime_syntax(module_global_name, x, context)

runtime_type_expr(type) =
    type === :_ ? GlobalRef(@__MODULE__, :RUNTIME_WILDCARD) :
    module_global_expr(type, :type)

"""Generated Bool expression for a guard from `dynamic_guard`.

`info` is the typed argument information and `target` the callee resolved by a call
frame (`call_frame_target`), or `nothing` where the joinpoint is not a framed call."""
function guard_expr(guard, aiset, info, target = nothing)
    if guard isa Tuple
        op = first(guard) == :and ? :&& : :||
        return foldl(
            (a, b) -> Expr(op, a, b),
            (guard_expr(g, aiset, info, target) for g in last(guard))
        )
    elseif guard isa ControlFlowCondition
        # The entry count at a position that is also an entry includes the current
        # joinpoint, which CFlowBelow excludes.
        threshold = guard isa CFlowBelow && has_cflow_entry(aiset, guard.id) ? 2 : 1
        reader = guard.propagate_tasks ? :cflow_scoped_depth : :cflow_depth
        depth = Expr(:call, GlobalRef(@__MODULE__, reader), guard.id)
        return Expr(:call, GlobalRef(Base, :>=), depth, threshold)
    elseif guard isa RuntimeArgs
        positional = Expr(:tuple, map(runtime_type_expr, guard.positional)...)
        keywords = Expr(
            :tuple,
            Expr(
                :parameters,
                [Expr(:kw, k, runtime_type_expr(v)) for (k, v) in guard.keywords]...
            )
        )
        return Expr(
            :call,
            GlobalRef(@__MODULE__, :runtime_args_match),
            info,
            positional,
            guard.rest,
            keywords
        )
    elseif guard isa RuntimeIf
        # A provider binding stays a GlobalRef, read from its module when entered.
        predicate =
            guard.name isa GlobalRef ? guard.name : module_global_expr(guard.name, :name)
        return Expr(:call, GlobalRef(@__MODULE__, :runtime_if), predicate, info)
    elseif guard isa RuntimeTarget
        # Selection rejects the condition at positions without a call frame.
        isnothing(target) &&
            throw(ArgumentError("RuntimeTarget applies only to call joinpoints"))
        return Expr(
            :call,
            GlobalRef(@__MODULE__, :runtime_target),
            target,
            module_global_expr(guard.name, :name)
        )
    end
    throw(ArgumentError("unsupported dynamic guard $(repr(guard))"))
end
