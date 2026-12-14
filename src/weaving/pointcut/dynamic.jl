export DynamicCondition, CFlow, CFlowBelow, RuntimeArgs, RuntimeIf, RuntimeTarget

"""A condition decided in generated code at run time, after static selection.

Static selection treats every dynamic condition as true; the selected position
then evaluates the remaining condition each time its advice layer is entered.
"""
abstract type DynamicCondition <: PointcutCondition end

"""Conditions on the dynamic call path through an entry joinpoint."""
abstract type ControlFlowCondition <: DynamicCondition end

"""Throw `ArgumentError(message)` when `pc` contains a dynamic condition."""
function require_static_pointcut(pc::Pointcut, message::String)
    contains_dynamic(pc) && throw(ArgumentError(message))
    pc
end

validate_cflow_entry(entry::Pointcut) = require_static_pointcut(
    entry,
    "cflow entry pointcuts must not contain dynamic conditions"
)

function validate_propagate_tasks(propagate_tasks::Bool)
    propagate_tasks &&
        !isdefined(Base, :ScopedValues) &&
        throw(
            ArgumentError(
                "propagate_tasks=true requires Julia 1.11 or later (Base.ScopedValues)"
            )
        )
    propagate_tasks
end

# OS entropy rather than the user's RNG: `Random.seed!` must neither repeat ids nor
# be advanced by building a condition. Random 128-bit ids also stay distinct from
# ids stored in precompiled or deserialized conditions from earlier sessions.
function new_cflow_id()
    id = Ref{UInt128}()
    Libc.getrandom!(id)
    id[]
end

# Constructor fields of a control-flow condition: the validated entry, fresh state
# and the validated Task setting, evaluated in that order.
cflow_fields(entry::Pointcut, propagate_tasks::Bool) =
    (validate_cflow_entry(entry), new_cflow_id(), validate_propagate_tasks(propagate_tasks))

"""
    CFlow(entry::Pointcut; propagate_tasks::Bool = false)

True while a woven `entry` joinpoint (call or execution) is executing in the
current Task, including the entry joinpoint itself. Each constructed value owns
its own state, shared by every weave that uses this value.

With `propagate_tasks=true` (Julia 1.11 or later), the state is a scoped value:
a Task created while the entry is executing also sees the entry as executing,
even after the entry returns.
"""
struct CFlow <: ControlFlowCondition
    entry::Pointcut
    id::UInt128
    propagate_tasks::Bool
    CFlow(entry::Pointcut; propagate_tasks::Bool = false) =
        new(cflow_fields(entry, propagate_tasks)...)
end

"""
    CFlowBelow(entry::Pointcut; propagate_tasks::Bool = false)

Like [`CFlow`](@ref), but excludes the entry joinpoint itself.
"""
struct CFlowBelow <: ControlFlowCondition
    entry::Pointcut
    id::UInt128
    propagate_tasks::Bool
    CFlowBelow(entry::Pointcut; propagate_tasks::Bool = false) =
        new(cflow_fields(entry, propagate_tasks)...)
end

# State identity is not part of equality: DSL round trips create new state. Built-in
# entries compare structurally.
Base.:(==)(a::T, b::T) where {T <: ControlFlowCondition} =
    a.entry == b.entry && a.propagate_tasks == b.propagate_tasks
Base.hash(c::ControlFlowCondition, h::UInt) =
    hash(c.entry, hash(c.propagate_tasks, hash(typeof(c), h)))

# Restricted runtime syntax depends on its position (`context`):
# - `:name`: a name or `A.B` (predicate names, `A` in `A.B`, `T` in `T{...}`);
# - `:type`: a type for `isa`: a name, `A.B` or `T{...}`;
# - `:parameter`: a type parameter: a value (see `:element`) or a bound `<:T` / `>:T`
#   whose operand `T` is a type;
# - `:element`: a type parameter value, also a tuple element: a type, an `Int`, `Bool`,
#   `Char`, `Float64`, `Float32` or `:symbol` literal, or a tuple of elements.
# The walk validates `x` and rebuilds it with `f` applied to each root name, so
# validation and resolution in the woven module share the accepted syntax; quoted
# Symbols stay name values.
function walk_runtime_syntax(f, x, context::Symbol)
    x isa Symbol && return f(x)
    if Meta.isexpr(x, :., 2) && x.args[2] isa QuoteNode && x.args[2].value isa Symbol
        return Expr(:., walk_runtime_syntax(f, x.args[1], :name), x.args[2])
    end
    if context === :parameter || context === :element
        x isa Union{Int, Bool, Char, Float64, Float32} && return x
        x isa QuoteNode && x.value isa Symbol && return x
        if Meta.isexpr(x, :tuple)
            return Expr(:tuple, (walk_runtime_syntax(f, a, :element) for a in x.args)...)
        end
    end
    if context === :parameter && (Meta.isexpr(x, :<:, 1) || Meta.isexpr(x, :>:, 1))
        return Expr(x.head, walk_runtime_syntax(f, x.args[1], :type))
    end
    if context !== :name && Meta.isexpr(x, :curly) && !isempty(x.args)
        head = walk_runtime_syntax(f, x.args[1], :name)
        parameters = (walk_runtime_syntax(f, a, :parameter) for a in x.args[2:end])
        return Expr(:curly, head, parameters...)
    end
    expected =
        context === :name ? "a name or A.B" :
        context === :type ?
        "a name, A.B or T{...} (literals and tuples are only type parameters)" :
        context === :parameter ?
        "a name, A.B, T{...}, <:T, >:T, tuple or literal parameter" :
        "a name, A.B, T{...}, tuple or literal tuple element"
    throw(ArgumentError("runtime condition syntax must be $expected; got $(repr(x))"))
end

"""Validate restricted runtime name syntax; `type_parameters` also accepts literals and `T{...}`."""
runtime_name_syntax(x; type_parameters = false) =
    walk_runtime_syntax(identity, x, type_parameters ? :parameter : :name)

function runtime_type_syntax(x)
    x === :_ && return x
    x isa Type && return type_syntax(x)
    walk_runtime_syntax(identity, x, :type)
end

"""
    RuntimeArgs(types...; keywords...)

True when the joinpoint's argument values have the given types (`isa`).
Each type is syntax: a name, `A.B`, or `T{...}` (quote parametric types, e.g.
`:(Vector{Int})`); a type parameter may also be a bound, e.g.
`:(AbstractVector{<:Real})`, or a tuple, e.g. `:(NamedTuple{(:x, :y)})`.
`:_` accepts any value; a final `:...` accepts any remaining positional values. Names resolve as globals of the module running the woven code.
Calls match their positional values after splatting; executions match one value
per declared positional binding.
"""
struct RuntimeArgs <: DynamicCondition
    positional::Vector{Any}
    rest::Bool
    keywords::Vector{Pair{Symbol, Any}}
    function RuntimeArgs(types...; keywords...)
        positional = Any[types...]
        rest = !isempty(positional) && positional[end] === :...
        rest && pop!(positional)
        positional = Any[runtime_type_syntax(t) for t in positional]
        # Iterate the NamedTuple by position: iterating `pairs(keywords)` of a
        # large NamedTuple is quadratic in the keyword count.
        nt = values(keywords)
        names = keys(nt)
        named = Vector{Pair{Symbol, Any}}(undef, length(names))
        for i in eachindex(names)
            named[i] = names[i] => runtime_type_syntax(nt[i])
        end
        sort!(named; by = first)
        new(positional, rest, named)
    end
end

# Julia releases differ in how Expr compares numeric literals of different types.
runtime_type_equal(a, b) = typeof(a) === typeof(b) && isequal(a, b)
runtime_type_equal(a::QuoteNode, b::QuoteNode) = runtime_type_equal(a.value, b.value)
runtime_type_equal(a::Expr, b::Expr) =
    a.head === b.head && runtime_type_equal(a.args, b.args)
runtime_type_equal(a::Pair, b::Pair) =
    a.first === b.first && runtime_type_equal(a.second, b.second)
runtime_type_equal(a::Vector, b::Vector) =
    length(a) == length(b) && all(i -> runtime_type_equal(a[i], b[i]), eachindex(a))

runtime_type_hash(x, h::UInt) = hash(x, hash(typeof(x), h))
runtime_type_hash(x::QuoteNode, h::UInt) = runtime_type_hash(x.value, hash(QuoteNode, h))
runtime_type_hash(x::Expr, h::UInt) = runtime_type_hash(x.args, hash(x.head, hash(Expr, h)))
runtime_type_hash(x::Pair, h::UInt) =
    runtime_type_hash(x.second, hash(x.first, hash(Pair, h)))
function runtime_type_hash(xs::Vector, h::UInt)
    h = hash(length(xs), h)
    for x in xs
        h = runtime_type_hash(x, h)
    end
    h
end

Base.isequal(a::RuntimeArgs, b::RuntimeArgs) =
    a.rest == b.rest &&
    runtime_type_equal(a.positional, b.positional) &&
    runtime_type_equal(a.keywords, b.keywords)
Base.:(==)(a::RuntimeArgs, b::RuntimeArgs) = isequal(a, b)
function Base.hash(c::RuntimeArgs, h::UInt)
    h = hash(c.rest, hash(RuntimeArgs, h))
    h = runtime_type_hash(c.positional, h)
    runtime_type_hash(c.keywords, h)
end

"""
    RuntimeIf(name)

True when `name(info)` returns `true`; `info` is the typed `(args, kargs)` argument
information. `name` is a Symbol or a qualified `A.B` name resolved as a global of
the module running the woven code, or a `GlobalRef(provider, :pred)` read from the
`provider` module itself, whatever names the woven module has. Function values are
rejected: name the predicate.
"""
struct RuntimeIf <: DynamicCondition
    name::Union{Symbol, Expr, GlobalRef}
    function RuntimeIf(name)
        name isa Function && throw(
            ArgumentError(
                "RuntimeIf takes a predicate name such as :pred, :(Mod.pred) or GlobalRef(Mod, :pred), not a function value"
            )
        )
        # Only the predicate takes a binding; the shared name syntax stays names.
        new(name isa GlobalRef ? name : runtime_name_syntax(name))
    end
end

# A binding is its module object and name: same-named modules stay distinct under
# `==`. A module hashes by its name, so same-named ones may share a hash.
runtime_if_key(name) = name
runtime_if_key(name::GlobalRef) = (GlobalRef, name.mod, name.name)
function Base.:(==)(a::RuntimeIf, b::RuntimeIf)
    a.name isa GlobalRef || b.name isa GlobalRef || return a.name == b.name
    a.name isa GlobalRef &&
        b.name isa GlobalRef &&
        a.name.mod === b.name.mod &&
        a.name.name === b.name.name
end
Base.hash(c::RuntimeIf, h::UInt) = hash(runtime_if_key(c.name), hash(RuntimeIf, h))

"""
    RuntimeTarget(name)

True at a call joinpoint when the callee that the call frame resolved is `===` the
value of `name`. `name` is a Symbol or a qualified `A.B` name resolved as a global of
the module running the woven code. The callee is never evaluated again: `f(x)` compares
the `f` the frame read, `factory()(x)` the value of its single evaluation and
`handlers[i](x)` the element read once. An Around proceed replaces arguments, never the
callee. Applies to ordinary call and do-block joinpoints only; function values are
rejected: name the target.
"""
struct RuntimeTarget <: DynamicCondition
    name::Union{Symbol, Expr}
    function RuntimeTarget(name)
        name isa Function && throw(
            ArgumentError(
                "RuntimeTarget takes a target name such as :f or :(Base.sin), not a function value"
            )
        )
        new(runtime_name_syntax(name))
    end
end

Base.:(==)(a::RuntimeTarget, b::RuntimeTarget) = a.name == b.name
Base.hash(c::RuntimeTarget, h::UInt) = hash(c.name, hash(RuntimeTarget, h))

condition_predicate(::DynamicCondition) = throw(
    ArgumentError(
        "XPath string conversion does not support dynamic pointcut conditions; they are decided at run time"
    )
)
# Static selection ignores dynamic conditions, so they never change the cache key.
condition_selection_key(::DynamicCondition) = (:dynamic,)

contains_dynamic(::Pointcut) = false
function contains_dynamic(pc::CompositePointcut)
    pending = Pointcut[pc]
    while !isempty(pending)
        current = pop!(pending)
        if current isa CompositePointcut
            push!(pending, current.right, current.left)
        elseif contains_dynamic(current)
            return true
        end
    end
    false
end
contains_dynamic(pc::ExceptPointcut) = contains_dynamic(pc.base)
contains_dynamic(pc::FilteredPointcut) =
    contains_dynamic(pc.base) || any(c -> c isa DynamicCondition, pc.conditions)

"""Every dynamic condition in `pc`, in written order."""
dynamic_conditions(pc::Pointcut, found = DynamicCondition[]) = found
function dynamic_conditions(pc::CompositePointcut, found = DynamicCondition[])
    dynamic_conditions(pc.left, found)
    dynamic_conditions(pc.right, found)
end
dynamic_conditions(pc::ExceptPointcut, found = DynamicCondition[]) =
    dynamic_conditions(pc.base, found)
function dynamic_conditions(pc::FilteredPointcut, found = DynamicCondition[])
    dynamic_conditions(pc.base, found)
    append!(found, (c for c in pc.conditions if c isa DynamicCondition))
    found
end

# A guard is `true`, `false`, a DynamicCondition, or `(:and | :or, terms)`. Operands of
# one operator are flattened into its terms.

"""Whether a guard is statically false, statically true, or decided at run time."""
@enum GuardState GuardFalse GuardTrue GuardRuntime

guard_state(guard) =
    guard === true ? GuardTrue : guard === false ? GuardFalse : GuardRuntime

# The operand state that decides an `op` combination, and the one that `op` drops.
guard_deciding(op) = op == :and ? GuardFalse : GuardTrue
guard_neutral(op) = op == :and ? GuardTrue : GuardFalse

# Combines `state` into the state `acc` of `op` operands; `nothing` when `state`
# decides the result.
function guard_combine_state(op, acc::GuardState, state::GuardState)
    state === guard_deciding(op) && return nothing
    state === guard_neutral(op) ? acc : GuardRuntime
end

# Adds `term` to the operands `kept` of `op` and returns them; `nothing` when `term` decides
# the result. Each guard is built for one caller, so operands of the first term with this
# operator are reused: copying them at every enclosing node is quadratic in the depth.
function guard_keep(kept, op, term)
    state = guard_state(term)
    state === guard_deciding(op) && return nothing
    state === guard_neutral(op) && return kept
    if term isa Tuple && first(term) == op
        isempty(kept) && return last(term)::Vector{Any}
        append!(kept, last(term))
    else
        push!(kept, term)
    end
    kept
end
guard_kept(op, kept) =
    isempty(kept) ? op == :and : length(kept) == 1 ? only(kept) : (op, kept)

abstract type GuardNode end

# A static selection read by a guard plan, resolved when a guard first reads it. `key` is
# its selection key once known. A filtered selection passes the parts of its key to the
# selections in the plan of its base (`below`), so a plan builds the key of each subtree
# once instead of once for every filtered node above it.
mutable struct GuardSelection
    pointcut::Pointcut
    below::Union{Nothing, GuardNode}
    key::Any
    selected::Union{Nothing, Vector}
    ids::Union{Nothing, Set{Int}}
end
GuardSelection(@nospecialize(pc::Pointcut), below = nothing) =
    GuardSelection(pc, below, nothing, nothing, nothing)
struct GuardLeaf <: GuardNode
    selection::GuardSelection
end
struct GuardFiltered <: GuardNode
    selection::GuardSelection
    base::GuardNode
    dynamic::Vector{DynamicCondition}
end
struct GuardExcept <: GuardNode
    exclude::GuardSelection
    base::GuardNode
end
# A flattened chain of one operator, so that a long chain is not re-flattened by
# every enclosing node.
struct GuardChain <: GuardNode
    op::Symbol
    terms::Vector{GuardNode}
end

"""
Per-pointcut plan for `dynamic_guard`: the static selections each node reads and its
dynamic conditions. Build it after any selection observer; selections are read lazily.
"""
struct GuardPlan
    # Untyped: read only when a selection is first resolved, and one compiled plan
    # serves walk and XML indexes.
    index::Any
    queries::Any
    memberships::Union{Nothing, IdDict{Vector, Set{Int}}}
    root::GuardNode
end

GuardPlan(
    @nospecialize(index),
    @nospecialize(pc::Pointcut),
    @nospecialize(queries),
    memberships = nothing
) = GuardPlan(index, queries, memberships, guard_node(pc))

# Pointcut trees nest concrete types; one compiled method serves every node, and
# `getfield` avoids compiling `getproperty` for each of them.
guard_node(@nospecialize(pc::Pointcut)) = GuardLeaf(GuardSelection(pc))
guard_node(@nospecialize(pc::ExceptPointcut)) =
    GuardExcept(GuardSelection(pc.exclude), guard_node(pc.base))
function guard_node(@nospecialize(pc::FilteredPointcut))
    base = guard_node(getfield(pc, :base))
    GuardFiltered(
        GuardSelection(pc, base),
        base,
        DynamicCondition[c for c in getfield(pc, :conditions) if c isa DynamicCondition]
    )
end
guard_node(@nospecialize(pc::UnionPointcut)) =
    GuardChain(:or, chain_terms!(GuardNode[], pc, UnionPointcut))
guard_node(@nospecialize(pc::IntersectionPointcut)) =
    GuardChain(:and, chain_terms!(GuardNode[], pc, IntersectionPointcut))

function chain_terms!(terms, @nospecialize(pc::Pointcut), chain::Type)
    for side in (getfield(pc, :left), getfield(pc, :right))
        side isa chain ? chain_terms!(terms, side, chain) : push!(terms, guard_node(side))
    end
    terms
end

# Gives `s` its key and the selections below it their parts of the key. A selection that
# has a key already gave them theirs.
function guard_key!(s::GuardSelection, @nospecialize(key))
    isnothing(s.key) || return nothing
    s.key = key
    # A filtered key is `(:filtered, base key, condition keys)`.
    isnothing(s.below) || guard_keys!(s.below, getfield(s.pointcut, :base), key[2])
    nothing
end
# Passes the parts of `key`, the key of `pc`, to the selections of `node`, the plan of `pc`.
guard_keys!(::GuardLeaf, @nospecialize(pc), @nospecialize(key)) = nothing
guard_keys!(node::GuardFiltered, @nospecialize(pc), @nospecialize(key)) =
    guard_key!(node.selection, key)
function guard_keys!(node::GuardExcept, @nospecialize(pc), @nospecialize(key))
    guard_key!(node.exclude, key.right)
    guard_keys!(node.base, getfield(pc, :base), key.left)
end
function guard_keys!(node::GuardChain, @nospecialize(pc), @nospecialize(key))
    chain = node.op === :or ? UnionPointcut : IntersectionPointcut
    chain_keys!(node.terms, 1, pc, key, chain)
    nothing
end
# The terms of a chain in the order of `chain_terms!`; returns the next term's place.
function chain_keys!(terms, i, @nospecialize(pc), @nospecialize(key), chain::Type)
    for (side, part) in ((getfield(pc, :left), key.left), (getfield(pc, :right), key.right))
        if side isa chain
            i = chain_keys!(terms, i, side, part, chain)
        else
            guard_keys!(terms[i], side, part)
            i += 1
        end
    end
    i
end

"""The selection of `pc` under its key `key`: occurrence numbers in a walk index, XML
elements otherwise, as `select_occurrences!(index, pc, queries)` selects them."""
Base.@nospecializeinfer select_occurrences!(
    index,
    @nospecialize(pc),
    queries,
    @nospecialize(key)
) =
    isnothing(index.doc) ? selected_ids!(index, pc, queries, key) :
    selected_nodes!(index, pc, queries, key)

function selected_occurrence(plan::GuardPlan, s::GuardSelection, id::Int)
    if isnothing(s.selected)
        pc = s.pointcut
        s.selected = if pc isa KeyedPointcut
            isnothing(s.key) && guard_key!(s, selection_key(pc))
            select_occurrences!(plan.index, pc, plan.queries, s.key)
        else
            select_occurrences!(plan.index, pc, plan.queries)
        end
    end
    selected = s.selected
    isnothing(plan.memberships) && return any(x -> occurrence_id(x) == id, selected)
    if isnothing(s.ids)
        s.ids = get!(plan.memberships, selected) do
            Set{Int}(occurrence_id(x) for x in selected)
        end
    end
    id in s.ids
end

"""Runtime guard for occurrence `id` under the plan; `false` when not statically selected."""
dynamic_guard(plan::GuardPlan, id::Int) = dynamic_guard(plan, plan.root, id)
dynamic_guard(plan::GuardPlan, node::GuardLeaf, id::Int) =
    selected_occurrence(plan, node.selection, id)
function dynamic_guard(plan::GuardPlan, node::GuardChain, id::Int)
    op = node.op
    kept = Any[]
    for term in node.terms
        kept = guard_keep(kept, op, dynamic_guard(plan, term, id))
        isnothing(kept) && return op != :and
    end
    guard_kept(op, kept)
end
function dynamic_guard(plan::GuardPlan, node::GuardExcept, id::Int)
    selected_occurrence(plan, node.exclude, id) && return false
    dynamic_guard(plan, node.base, id)
end
function dynamic_guard(plan::GuardPlan, node::GuardFiltered, id::Int)
    selected_occurrence(plan, node.selection, id) || return false
    kept = guard_keep(Any[], :and, dynamic_guard(plan, node.base, id))
    isnothing(kept) && return false
    for condition in node.dynamic
        push!(kept, condition)
    end
    guard_kept(:and, kept)
end

"""State of the guard for occurrence `id` under the plan, without building the guard.

Reads the same selections in the same order as `dynamic_guard`."""
guard_state(plan::GuardPlan, id::Int) = guard_state(plan, plan.root, id)
guard_state(plan::GuardPlan, node::GuardLeaf, id::Int) =
    selected_occurrence(plan, node.selection, id) ? GuardTrue : GuardFalse
function guard_state(plan::GuardPlan, node::GuardChain, id::Int)
    op = node.op
    acc = guard_neutral(op)
    for term in node.terms
        acc = guard_combine_state(op, acc, guard_state(plan, term, id))
        isnothing(acc) && return guard_deciding(op)
    end
    acc
end
function guard_state(plan::GuardPlan, node::GuardExcept, id::Int)
    selected_occurrence(plan, node.exclude, id) && return GuardFalse
    guard_state(plan, node.base, id)
end
function guard_state(plan::GuardPlan, node::GuardFiltered, id::Int)
    selected_occurrence(plan, node.selection, id) || return GuardFalse
    state = guard_state(plan, node.base, id)
    state === GuardFalse && return GuardFalse
    isempty(node.dynamic) ? state : GuardRuntime
end

# The package workload weaves no dynamic condition; cache the plan's code instead.
for P in (Pointcut, ExceptPointcut, FilteredPointcut, UnionPointcut, IntersectionPointcut)
    precompile(guard_node, (P,))
end
for M in (Nothing, IdDict{Vector, Set{Int}})
    precompile(GuardPlan, (Any, Pointcut, Any, M))
end
for N in (GuardLeaf, GuardChain, GuardExcept, GuardFiltered)
    precompile(dynamic_guard, (GuardPlan, N, Int))
    precompile(guard_state, (GuardPlan, N, Int))
    precompile(guard_keys!, (N, Pointcut, Any))
end
precompile(guard_key!, (GuardSelection, Any))
precompile(dynamic_guard, (GuardPlan, Int))
precompile(guard_state, (GuardPlan, Int))
precompile(guard_keep, (Vector{Any}, Symbol, Any))

"""Runtime guard for occurrence `id` under `pc`; `false` when not statically selected."""
dynamic_guard(index, pc::Pointcut, queries, id::Int, memberships = nothing) =
    dynamic_guard(GuardPlan(index, pc, queries, memberships), id)

"""Occurrence IDs among `nodes` whose advice is decided by a runtime guard."""
function guarded_occurrences(index, pc::Pointcut, nodes, queries)
    contains_dynamic(pc) || return Int[]
    memberships = length(nodes) > 8 ? IdDict{Vector, Set{Int}}() : nothing
    plan = GuardPlan(index, pc, queries, memberships)
    ids = Int[occurrence_id(node) for node in nodes]
    [id for id in ids if guard_state(plan, id) !== GuardTrue]
end

"""Whether evaluating a guard needs resolved argument information."""
guard_needs_info(guard) =
    guard isa Union{RuntimeArgs, RuntimeIf} ||
    guard isa Tuple && any(guard_needs_info, last(guard))

"""Whether a guard from `dynamic_guard` still contains a `RuntimeTarget`."""
guard_reads_target(guard) =
    guard isa RuntimeTarget || guard isa Tuple && any(guard_reads_target, last(guard))

"""Why a dynamic guard cannot be woven at this selected position, or `nothing`.

`guard` is the guard left at this position; a `RuntimeTarget` in it needs a call."""
function dynamic_unsupported(type, param, advices, guard = nothing)
    guard_reads_target(guard) &&
        !(param isa JoinPointParamCallFunction) &&
        return ArgumentError(
            "RuntimeTarget applies only to call joinpoints; selected $(typeof(param))"
        )
    if param isa Union{
        JoinPointParamAssignment,
        JoinPointParamReferenceAssignment,
        JoinPointParamReference
    }
        isnothing(broadcast_kind(param.original_full_expr)) || return ArgumentError(
            "Dynamic pointcut conditions do not support broadcast assignments"
        )
        # The guard reads the target and value resolved once before the layers; emit
        # resolves them, so only the errors of that resolution are needed here.
        try
            validate_withargs(param, param.original_full_expr)
        catch err
            err isa ArgumentError || rethrow()
            return ArgumentError(
                "Dynamic pointcut conditions need the target resolved once: $(err.msg)"
            )
        end
        return nothing
    end
    param isa Union{JoinPointParamCallFunction, JoinPointParamExecutionFunction} ||
        return ArgumentError(
            "Dynamic pointcut conditions apply only to call, execution, assignment and reference joinpoints; selected $(typeof(param))"
        )
    cflow_entry_unsupported(type, param)
end

"""Why a control-flow entry or guarded target cannot be framed here, or `nothing`."""
function cflow_entry_unsupported(type, param)
    if param isa JoinPointParamCallFunction
        isnothing(broadcast_kind(param.original_full_expr)) || return ArgumentError(
            "Control-flow entries and dynamic guards do not support broadcast calls"
        )
        try
            callee, _ = call_parts(param.original_full_expr)
            callee == :(|>) && return ArgumentError(
                "Control-flow entries and dynamic guards do not support pipe calls"
            )
        catch err
            err isa ArgumentError || rethrow()
            return ArgumentError(
                "Control-flow entries and dynamic guards support ordinary calls only: $(err.msg)"
            )
        end
    elseif param isa JoinPointParamExecutionFunction
        type isa FunctionDefinitionNode &&
            !isnothing(type.generated) &&
            return ArgumentError(
                "Control-flow entries and dynamic guards do not support generated functions"
            )
        return execution_return_type_unsupported(param)
    else
        return ArgumentError(
            "Control-flow entries must select call or execution joinpoints; selected $(typeof(param))"
        )
    end
    nothing
end
