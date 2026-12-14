function weaver_hits(index, selected)
    hits = Vector{Tuple{Int, Tuple, ExprType}}(undef, length(selected))
    for i in eachindex(selected)
        x = selected[i]
        hits[i] = (occurrence_id(x), selected_occurrence_value(index, x)...)
    end
    hits
end

hit_location(location, index, ajid, position, type) =
    isnothing(location) ? occurrence_location(index, ajid, position, type) : location

"""
Report hit `layer` of `aiset`, whose generated Advice the capture audit rejected while
code was emitted without strict, as the weaver reports a rejected call frame: a located
`:unsupported` record for its Aspect, which no longer counts the hit as applied.
`tables` are the `emit_sites` tables of `weaver`.
"""
function rejected_hit!(context, tables, aspects, aiset, layer, err)
    site = generator_site(tables, aspects, aiset, layer)
    if isnothing(site) || isnothing(site.aspect_index)
        record_issue!(context, :unsupported, err)
        throw(err)
    end
    i = site.aspect_index
    record = get(tables.record_indices, i, nothing)
    # The Aspect's record lists its hit locations with their attributes.
    location = site.location
    if !isnothing(record)
        decrement_generated_applied!(context, (record,))
        maps = tables.record_locations[]
        if isnothing(maps)
            maps = Dict{Int, PositionTable{JoinPointLocation}}()
            tables.record_locations[] = maps
        end
        listed = get!(maps, record) do
            first_locations = PositionTable{JoinPointLocation}()
            for item in context.records[record].locations
                get!(first_locations, item.position, item)
            end
            first_locations
        end
        location = get(listed, location.position, location)
    end
    unsupported!(
        context,
        err,
        location;
        aspect_index = i,
        advices = advice_names(aspects[i].advices)
    )
end

"""Base macros whose expansion requires an argument of the given head. Advice wraps its
position in a block, so Advice on such an argument would make the expansion fail. The
comprehension forms of `@threads` (accepted from Julia 1.14) also need the generator
inside, or the `:flatten` and the generator inside that, so those are recorded too."""
const SHAPED_MACRO_ARGUMENTS = (
    (Base, Symbol("@view"), (:ref,)),
    (Base, Symbol("@simd"), (:for,)),
    (Base, Symbol("@kwdef"), (:struct,)),
    (Base.Threads, Symbol("@threads"), (:for, :comprehension, :typed_comprehension)),
    (Base, Symbol("@invoke"), (:call, :ref, :., :(=))),
    (Base, Symbol("@invokelatest"), (:call, :ref, :., :(=)))
)

shaped_macro_qualifier(q) =
    q === :Base ? Base :
    q === :Threads ? Base.Threads :
    Meta.isexpr(q, :., 2) && q.args[1] === :Base && q.args[2] == QuoteNode(:Threads) ?
    Base.Threads : nothing

"""The name and required argument head of the macro that `ex` calls, or `nothing`. An
unqualified name is taken as Base's, as an unqualified `@generated` is."""
function shaped_macro(ex::Expr)
    name = first(ex.args)
    for (_, macroname, head) in SHAPED_MACRO_ARGUMENTS
        name === macroname && return (macroname, head)
    end
    name isa Symbol && return nothing
    ref = macro_reference(name, Base, shaped_macro_qualifier)
    isnothing(ref) && return nothing
    mod, macroname = ref
    # A user module's binding may be newer than the caller's world.
    mod isa Module && Base.invokelatest(isdefined, mod, macroname) || return nothing
    binding = Base.invokelatest(getfield, mod, macroname)
    for (owner, shaped, head) in SHAPED_MACRO_ARGUMENTS
        shaped === macroname &&
            getfield(owner, shaped) === binding &&
            return (macroname, head)
    end
    nothing
end

"""Whether the top level of the lowered `ex` returns `collect(Flatten(Generator(...)))`
(`:collect`), `collect(T, Flatten(Generator(...)))` with `T` evaluated before the
generator (`:typed_collect`) or `Flatten(Generator(...))` (`:flatten`). The code is only
lowered, never evaluated."""
function lowers_multi_for_to(ex, shape::Symbol)
    lowered = Meta.lower(@__MODULE__, ex)
    Meta.isexpr(lowered, :thunk, 1) && lowered.args[1] isa Core.CodeInfo || return false
    code = lowered.args[1].code
    ret = isempty(code) ? nothing : code[end]
    ret isa Core.ReturnNode && isdefined(ret, :val) && ret.val isa Core.SSAValue ||
        return false
    statement(v) = v isa Core.SSAValue ? code[v.id] : v
    calls(v, name) =
        Meta.isexpr(statement(v), :call) && statement(v).args[1] == GlobalRef(Base, name)
    generator(v) =
        calls(v, :Flatten) &&
        length(statement(v).args) == 2 &&
        statement(v).args[2] isa Core.SSAValue &&
        calls(statement(v).args[2], :Generator) ? statement(v).args[2] : nothing
    shape === :flatten && return !isnothing(generator(ret.val))
    calls(ret.val, :collect) || return false
    args = statement(ret.val).args
    shape === :collect && return length(args) == 2 && !isnothing(generator(args[2]))
    shape === :typed_collect || return false
    length(args) == 3 || return false
    built = generator(args[3])
    !isnothing(built) && args[2] isa Core.SSAValue && args[2].id < built.id
end

"""Whether `emit` rewrites a multi-`for` generator whose outer generator has Advice into
the Base calls Julia lowers it to. The running Julia's lowering of sample generators
decides; where it differs, such Advice is refused."""
const REWRITES_MULTI_FOR_GENERATORS = try
    lowers_multi_for_to(:([i + j for i = 1:2 for j = 1:2]), :collect) &&
        lowers_multi_for_to(:(Int[i for i = 1:2 for j = 1:2]), :typed_collect) &&
        lowers_multi_for_to(:((i for i = 1:2 for j = 1:2)), :flatten)
catch err
    err isa InterruptException && rethrow()
    false
end

"""The order in which the lowered `ex`, a typed comprehension `ty()[... items() ...]`,
evaluates its type and its iterator: `:iterator_first` when `items` is evaluated before
`ty` without building a generator, `:type_first` when `ty` is evaluated first and passed
to `collect`, and `:unknown` otherwise. The code is only lowered, never evaluated."""
function typed_comprehension_order(ex)
    lowered = Meta.lower(@__MODULE__, ex)
    Meta.isexpr(lowered, :thunk, 1) && lowered.args[1] isa Core.CodeInfo || return :unknown
    code = lowered.args[1].code
    # Julia 1.10 and 1.11 keep the names as symbols.
    names(st, name) = st === name || st == GlobalRef(@__MODULE__, name)
    refers(st, name) =
        names(st, name) ||
        Meta.isexpr(st, :call) && !isempty(st.args) && names(st.args[1], name)
    calls(name) =
        any(st -> Meta.isexpr(st, :call) && st.args[1] == GlobalRef(Base, name), code)
    type = findfirst(st -> refers(st, :ty), code)
    iterator = findfirst(st -> refers(st, :items), code)
    (isnothing(type) || isnothing(iterator)) && return :unknown
    trait = findfirst(
        st -> Meta.isexpr(st, :call) && st.args[1] == GlobalRef(Base, :IteratorSize),
        code
    )
    !isnothing(trait) &&
        iterator < trait < type &&
        !calls(:Generator) &&
        !calls(:collect) &&
        return :iterator_first
    type < iterator && calls(:collect) && return :type_first
    :unknown
end

"""How the running Julia orders a typed comprehension whose argument is a generator,
without and with a filter. Where the iterator comes first, `emit` keeps that order
for a generator with Advice; where the order is unknown, such Advice is refused."""
const TYPED_COMPREHENSION_ORDER = try
    (
        typed_comprehension_order(:(ty()[i for i in items()])),
        typed_comprehension_order(:(ty()[i for i in items() if c(i)]))
    )
catch err
    err isa InterruptException && rethrow()
    (:unknown, :unknown)
end

"""The order of the typed comprehension whose argument is the generator `ex`."""
typed_generator_order(ex) =
    TYPED_COMPREHENSION_ORDER[any(a -> ex_isexpr(a, :filter), ex_args(ex)) ? 2 : 1]

"""Records the generator of the comprehension `comprehension`, an argument of the macro
`macroname` at `stack`, and for a multi-`for` generator the `:flatten` and the generator
inside it. The macro lowers these by their heads."""
function shape_comprehension_generator!(shaped, stack, macroname, comprehension)
    children = ex_args(comprehension)
    isempty(children) && return
    i = ex_isexpr(comprehension, :typed_comprehension) ? length(children) : 1
    child = children[i]
    child isa Expr || return
    push!(stack, i)
    if ex_isexpr(child, :generator)
        shaped[Tuple(stack)] = (macroname, :generator)
    elseif ex_isexpr(child, :flatten)
        shaped[Tuple(stack)] = (macroname, :flatten)
        inner = ex_args(child)
        if !isempty(inner) && ex_isexpr(inner[1], :generator)
            push!(stack, 1)
            shaped[Tuple(stack)] = (macroname, :generator)
            pop!(stack)
        end
    end
    pop!(stack)
    return
end

"""Positions of macro arguments that must keep their head, with the macro name and head.
The generator directly inside a multi-`for` generator (`:flatten`) is lowered by its
structure as well, so it is recorded with the `:flatten` name. So is the generator of a
typed comprehension that Julia does not lower to `collect(T, gen)`, with the
`:typed_comprehension` name and its order."""
function shaped_macro_arguments(st)
    shaped = PositionTable{Tuple{Symbol, Symbol}}()
    stack = Int[]
    function visit(ex)
        ex isa Expr || return
        args = ex_args(ex)
        required = ex_isexpr(ex, :macrocall) ? shaped_macro(ex) : nothing
        for i in executable_child_indices(ex, args)
            args[i] isa Expr || continue
            push!(stack, i)
            if haskey(shaped, Tuple(stack))
                # Recorded with its comprehension argument of a macro.
            elseif !isnothing(required) && ex_head(args[i]) in required[2]
                shaped[Tuple(stack)] = (required[1], ex_head(args[i]))
                ex_head(args[i]) in (:comprehension, :typed_comprehension) &&
                    shape_comprehension_generator!(shaped, stack, required[1], args[i])
            elseif i == 1 && ex_isexpr(ex, :flatten) && ex_isexpr(args[i], :generator)
                shaped[Tuple(stack)] = (:flatten, :generator)
            elseif i == length(args) &&
                   ex_isexpr(ex, :typed_comprehension) &&
                   ex_isexpr(args[i], :generator)
                order = typed_generator_order(args[i])
                order === :type_first ||
                    (shaped[Tuple(stack)] = (:typed_comprehension, order))
            end
            visit(args[i])
            pop!(stack)
        end
    end
    visit(st)
    shaped
end

"""What Advice does at a position recorded by `shaped_macro_arguments` as `required`:
the head the position requires, the `transformation` the weave applies there (`:wrap`
in a block, `:flatten_call` for the Base calls of a multi-`for` generator, or
`:collect_typed` for a typed comprehension evaluated iterator first), and for an
unsupported position the `reason` and a `remedy`, which are `nothing` otherwise.
`placement_error` and the inspection tools read this one decision."""
function shaped_placement(required::Tuple{Symbol, Symbol})
    outer, shape = required
    if outer === :flatten
        REWRITES_MULTI_FOR_GENERATORS && return (;
            required = :generator,
            transformation = :flatten_call,
            reason = nothing,
            remedy = nothing,
            suffix = nothing
        )
        return (;
            required = :generator,
            transformation = :wrap,
            reason = "Advice on the outer generator of a multi-for generator is unsupported; Julia lowering requires the generator there",
            remedy = "select the innermost generator or an expression inside it",
            suffix = "select its innermost generator or an expression inside it"
        )
    elseif outer === :typed_comprehension
        shape === :unknown || return (;
            required = :generator,
            transformation = :collect_typed,
            reason = nothing,
            remedy = nothing,
            suffix = nothing
        )
        return (;
            required = :generator,
            transformation = :wrap,
            reason = "Advice on the generator of a typed comprehension is unsupported; this Julia version's lowering orders its type and iterator in a way the weaver does not reproduce",
            remedy = "select an expression inside the generator",
            suffix = "select an expression inside the generator"
        )
    end
    (;
        required = shape,
        transformation = :wrap,
        reason = "Advice on the argument of $outer is unsupported; the macro requires a `$shape` expression there",
        remedy = "select an expression inside the `$shape` argument of $outer",
        suffix = "select an expression inside it"
    )
end

"""The weave's message for Advice at a position whose `shaped_placement` is unsupported,
without the position."""
shaped_message(placement) = placement.reason * ", so " * placement.suffix

"""The head of the expression at `position` of `st`, or the type name of a leaf there."""
function position_head(st, position)
    node = st
    for i in position
        node = ex_args(node)[i]
    end
    head = ex_head(node)
    isnothing(head) ? nameof(typeof(node)) : head
end

"""What Advice does at `position` (or its `key`) of `st`, given `shaped`, the
`shaped_macro_arguments` of `st`, and `guards`, its `broadcast_selection_guards`:
`nothing` where no outer macro or syntax constrains the position, and otherwise the
`outer` name, the `required` head, the weave's `transformation`, and for a refused
position the weave's `message` without the position and a `remedy`, which are `nothing`
for an accepted one. An unsupported shaped position comes first, then an unexpanded `@.`
argument (`Symbol("@.")`) and an inner fused broadcast (`:broadcast`), which keep the
expression there as it is. `placement_error` and `outer_constraints` read this decision."""
function outer_placement(st, shaped, guards, key, position)
    required = get(shaped, key, nothing)
    placement = isnothing(required) ? nothing : shaped_placement(required)
    if !isnothing(placement) && !isnothing(placement.reason)
        return (;
            outer = required[1],
            required = placement.required,
            transformation = placement.transformation,
            message = shaped_message(placement),
            remedy = placement.remedy
        )
    end
    # Two separate tests, not a loop over a tuple of the two guards: Julia 1.13 compiles
    # that loop with a heap box whose fields it leaves unset across a later allocation,
    # where a collection marks the garbage and crashes.
    key in guards.raw_dot_arguments && return kept_placement(
        st,
        position,
        Symbol("@."),
        "Advice inside an unexpanded @. argument is unsupported",
        "supply explicit dotted syntax or an explicitly expanded AST"
    )
    key in guards.fused && return kept_placement(
        st,
        position,
        :broadcast,
        "Advice on an inner fused broadcast is unsupported",
        "select the outermost broadcast operation to preserve fusion"
    )
    isnothing(placement) && return nothing
    (;
        outer = required[1],
        required = placement.required,
        transformation = placement.transformation,
        message = nothing,
        remedy = nothing
    )
end

"""The `outer_placement` of a position inside an `outer` syntax that keeps the expression
there as it is."""
kept_placement(st, position, outer, reason, remedy) = (;
    outer,
    required = position_head(st, position),
    transformation = :wrap,
    message = reason * "; " * remedy,
    remedy
)

function runtime_new_call(ex)
    ex isa Expr || return false
    ex.head === :inert && return false
    if ex.head === :quote
        found = false
        foreach_quote_interpolation(ex) do interpolation
            found |= runtime_new_call(interpolation)
        end
        return found
    end
    new_call_syntax(ex) || any(runtime_new_call, ex_args(ex))
end

"""Whether `ex` is a field read `base.name`."""
field_reference_syntax(ex) =
    ex_isexpr(ex, :.) && length(ex_args(ex)) == 2 && ex_args(ex)[2] isa QuoteNode

"""Whether call `ex` passes keywords, as `f(x; k = 1)`, `f(x, k = 1)` or the broadcast
`f.(x; k = 1)`, whose arguments are the tuple after the callee."""
function keyword_call_syntax(ex)
    passes(args) = any(
        a -> ex_isexpr(a, :kw) || ex_isexpr(a, :parameters) && !isempty(ex_args(a)),
        args
    )
    ex_head(ex) == :call && return passes(ex_args(ex))
    ex_head(ex) == :. &&
        length(ex_args(ex)) == 2 &&
        ex_isexpr(ex_args(ex)[2], :tuple) &&
        return passes(ex_args(ex_args(ex)[2]))
    false
end

"""Positions whose syntax rejects Advice: `news`; `new_ancestors`, including active quote interpolations;
`keyword_pairs`, the `=>` calls written as keywords inside
call parameters, which a wrapper turns into invalid syntax; and `keyword_callees`, the
field callees of keyword calls, which Julia reads after the arguments and a wrapper
would read first. The walk visits what the indexer walks with its struct context."""
function syntax_rejections(st)
    news, keyword_pairs, keyword_callees = PositionSet(), PositionSet(), PositionSet()
    new_ancestors = PositionSet()
    stack = Int[]
    function visit(ex, in_struct)
        ex isa Expr || return
        if in_struct &&
           (new_call_syntax(ex) || ex_head(ex) === :quote && runtime_new_call(ex))
            position = Tuple(stack)
            new_call_syntax(ex) && push!(news, position)
            for n = 0:(length(position)-1)
                push!(new_ancestors, position[1:n])
            end
        end
        inner = in_struct || ex_head(ex) == :struct
        args = ex_args(ex)
        head = ex_head(ex)
        keyword_call = keyword_call_syntax(ex)
        for i in executable_child_indices(ex, args)
            push!(stack, i)
            child = args[i]
            head == :parameters &&
                ex_isexpr(child, :call) &&
                !isempty(ex_args(child)) &&
                ex_args(child)[1] == :(=>) &&
                push!(keyword_pairs, Tuple(stack))
            keyword_call &&
                i == 1 &&
                field_reference_syntax(child) &&
                push!(keyword_callees, Tuple(stack))
            visit(child, inner)
            pop!(stack)
        end
    end
    visit(st, false)
    (; news, new_ancestors, keyword_pairs, keyword_callees)
end

# `emit` keys its call-scope analysis by Expr identity and builds it only for these
# positions, as its call frames read it.
function call_scope_site(aiset::AdviceInfoSet)
    need_preresolveargs(aiset) || return false
    entries = false
    for group in advice_groups(aiset), ai in group

        entries = true
        ai.param isa JoinPointParamCallFunction && return true
    end
    !entries && aiset.entry_param isa JoinPointParamCallFunction
end

# A selection observer may also receive the outcome of each selected occurrence and
# control-flow entry; `record` is the index of the diagnostic explaining a skip.
observe_hit(observer, aspect_index, ajid, position, type, status, record) = nothing
observe_cflow_entry(observer, index, aspect_index, condition, entry, record) = nothing
observe_generated_rejection(observer, position) = nothing

function weaver(
    aspects::AbstractVector{Aspect};
    context = nothing,
    order = aspect_order(aspects, Pair{Symbol, Symbol}[]),
    selection_observer = nothing,
    selection_index = nothing,
    selection_queries = nothing,
    success_records::Bool = true,
    reuse_input::Bool = false,
    emit_sites::Union{Nothing, Base.RefValue{Any}} = nothing,
    call_scope::Symbol = :fragment,
    expect_matches = nothing
)
    # Without success records, locations are built only for issue records.
    details = success_records && !isnothing(context)
    st -> begin
        isempty(aspects) && return st
        # Built-in pointcuts select during the indexing walk; observers and given
        # indexes read the XML index.
        plan =
            isnothing(selection_index) && isnothing(selection_observer) ?
            walk_plan(aspects) : nothing
        index =
            isnothing(selection_index) ?
            structure_index(
                st;
                on_unsupported = isnothing(context) ? nothing : ReportUnsupported(context),
                plan,
                zero_index_reads = isnothing(plan) && aspects_read_zero_index(aspects),
                operations = isnothing(plan) && aspects_select_operations(aspects),
                default_arguments = aspects_select_default_arguments(aspects)
            ) : selection_index
        selected = PositionTable{AdviceInfoSet}()
        generated_nodes = PositionTable{FunctionDefinitionNode}()
        rejected_generated = PositionSet()
        position_aspects = PositionTable{Vector{Int}}()
        record_indices = Dict{Int, Int}()
        # Broadcast guards matter only for hits; build them on the first hit.
        guard_cache = Ref{Union{Nothing, BroadcastGuards}}(nothing)
        guards() =
            isnothing(guard_cache[]) ?
            (guard_cache[] = broadcast_selection_guards(st)) : guard_cache[]
        shaped_cache = Ref{Any}(nothing)
        shaped() =
            isnothing(shaped_cache[]) ? (shaped_cache[] = shaped_macro_arguments(st)) :
            shaped_cache[]
        # Gotos matter only beside exit advice; collect them on the first such hit.
        jumps_cache = Ref{Any}(nothing)
        jumps() =
            isnothing(jumps_cache[]) ? (jumps_cache[] = goto_label_pairs(st)) :
            jumps_cache[]
        # Rejecting syntax (`syntax_rejections`) matters only at a hit of such syntax;
        # walk on the first.
        news_cache = Ref{Any}(nothing)
        news() =
            isnothing(news_cache[]) ? (news_cache[] = syntax_rejections(st)) : news_cache[]
        constructor_new(param, key) =
            param isa JoinPointParamCallFunction &&
            new_call_syntax(param.original_full_expr) &&
            key in news().news
        # Without strict, emit's call evaluation timing check runs here first so that a
        # rejected call frame is skipped as unsupported; strict weaves leave it to emit.
        relaxed = !isnothing(context) && !context.strict
        timing_cache = Ref{Union{Nothing, IdDict{Expr, CallLexicalScope}}}(nothing)
        timing_scopes() =
            isnothing(timing_cache[]) ? (timing_cache[] = call_scope_analysis(st)) :
            timing_cache[]
        timing_errors = Dict{PositionKey, Any}()
        timing_arguments = IdDict{Expr, Vector{Any}}()
        withargs_validations = nothing
        function timing_rejection(param, key, position)
            get!(timing_errors, key) do
                function scope()
                    node = st
                    for i in position
                        args = get!(() -> ex_args(node), timing_arguments, node)
                        node = args[i]
                    end
                    timing_scopes()[node]
                end
                try
                    call_frame_timing(param, scope, call_scope)
                    nothing
                catch err
                    is_fatal_exception(err) && rethrow()
                    err
                end
            end
        end
        framed_timing_rejection(param, key, position, framed) =
            relaxed && framed && param isa JoinPointParamCallFunction ?
            timing_rejection(param, key, position) : nothing
        # Ordinary Advice and control-flow entries share this insertion check.
        function placement_error(key, position)
            placement = outer_placement(st, shaped(), guards(), key, position)
            isnothing(placement) || isnothing(placement.message) ? nothing :
            ArgumentError(placement.message * " at AST position $position")
        end
        # A query cache belongs to this input only; occurrences are never shared
        # across ASTs or successive invocations of the returned transformation.
        queries =
            !isnothing(selection_queries) ? selection_queries :
            isnothing(index.doc) ? Dict{Any, Vector{Int}}() :
            Dict{Any, Vector{EzXML.Node}}()
        hits_cache = nothing
        # Around execution body hazards, shared by the Aspects of this selection when
        # more than one could select a body. An observer runs between Aspects, so
        # observed selections walk each time.
        share_hazards =
            isnothing(selection_observer) &&
            count(aspect -> aspect.advices.around isa AdviceAround, aspects) > 1
        hazard_cache = nothing
        # The signature and construction AST stay fixed until emit; observers can mutate them.
        share_generated = isnothing(selection_observer) && length(aspects) > 1
        generated_cache = nothing
        # Static selection counts by registration index, kept only for a contract.
        counts = isnothing(expect_matches) ? nothing : zeros(Int, length(aspects))
        for aspect_index in order
            aspect = aspects[aspect_index]
            hits = try
                nodes = select_occurrences!(index, aspect.pointcut, queries)
                isnothing(selection_observer) || selection_observer(
                    index,
                    aspect_index,
                    nodes,
                    guarded_occurrences(index, aspect.pointcut, nodes, queries)
                )
                # Observers can change the node vector; preserve their per-aspect view.
                if isempty(nodes)
                    ()
                elseif isnothing(selection_observer)
                    if isnothing(hits_cache)
                        hits_cache = IdDict{Vector, Vector{Tuple{Int, Tuple, ExprType}}}()
                    end
                    get!(hits_cache, nodes) do
                        weaver_hits(index, nodes)
                    end
                else
                    weaver_hits(index, nodes)
                end
            catch err
                isnothing(context) ||
                    record_issue!(context, :invalid_input, err; aspect_index)
                rethrow()
            end
            isnothing(counts) || (counts[aspect_index] = length(hits))
            applied = 0
            locations = JoinPointLocation[]
            dynamic = contains_dynamic(aspect.pointcut)
            # Rebuild after each observer: cached node vectors can change between aspects.
            guard_plan =
                dynamic ?
                GuardPlan(
                    index,
                    aspect.pointcut,
                    queries,
                    length(hits) > 8 ? IdDict{Vector, Set{Int}}() : nothing
                ) : nothing
            composite = contains_composite(aspect.pointcut)
            active = any(
                name -> !isnothing(getfield(aspect.advices, name)),
                fieldnames(Advices)
            )
            for (ajid, position, type) in hits
                key = PositionKey(position)
                if type isa FunctionDefinitionNode && !isnothing(type.generated)
                    generated_nodes[key] = type
                end
                location =
                    details ? occurrence_location(index, ajid, position, type) : nothing
                details && push!(locations, location)
                err = placement_error(key, position)
                # Nothing advice must leave shaped positions and fused ASTs intact.
                if !active && (!isnothing(err) || haskey(shaped(), key))
                    observe_hit(
                        selection_observer,
                        aspect_index,
                        ajid,
                        position,
                        type,
                        :skipped_inactive,
                        nothing
                    )
                    continue
                end
                if !isnothing(err)
                    isnothing(context) || record_issue!(
                        context,
                        :unsupported,
                        err;
                        aspect_index,
                        advices = advice_names(aspect.advices),
                        locations = [hit_location(location, index, ajid, position, type)]
                    )
                    throw(err)
                end
                param = to_joinpoint_param(type)
                # The rejections that the selection and the Advice alone decide are
                # shared with `suggest_pointcuts`.
                unsupported, guard = selection_rejection(
                    type,
                    param,
                    key,
                    position,
                    aspect.advices,
                    guard_plan,
                    ajid,
                    news,
                    jumps
                )
                if isnothing(unsupported) &&
                   (!isnothing(context) || composite || generated_boundary(type))
                    shared =
                        share_hazards &&
                        aspect.advices.around isa AdviceAround &&
                        param isa JoinPointParamExecutionFunction
                    if shared && isnothing(hazard_cache)
                        hazard_cache = IdDict{Expr, Union{Nothing, String}}()
                    end
                    if share_generated &&
                       active &&
                       type isa FunctionDefinitionNode &&
                       !isnothing(type.generated) &&
                       isnothing(generated_cache)
                        generated_cache = IdDict{Expr, Union{Nothing, String}}()
                    end
                    if isnothing(withargs_validations) &&
                       isnothing(selection_observer) &&
                       length(aspects) > 1 &&
                       cacheable_withargs(param) &&
                       advices_have_context(aspect.advices)
                        withargs_validations = Set{Tuple{PositionKey, DataType}}()
                    end
                    unsupported = try
                        validate_selected(
                            type,
                            param,
                            aspect.advices,
                            withargs_validations,
                            position;
                            hazards = shared ?
                                      hazard_cache::IdDict{Expr, Union{Nothing, String}} : nothing,
                            generated_checks = generated_cache
                        )
                    catch err
                        isnothing(context) || record_issue!(
                            context,
                            err isa ArgumentError ? :invalid_input : :internal_error,
                            err;
                            aspect_index,
                            advices = advice_names(aspect.advices),
                            locations = [
                                hit_location(location, index, ajid, position, type)
                            ]
                        )
                        rethrow()
                    end
                    if !isnothing(unsupported)
                        generated_boundary(type) && push!(rejected_generated, key)
                    end
                end
                if !isnothing(unsupported)
                    isnothing(context) && throw(unsupported)
                    unsupported!(
                        context,
                        unsupported,
                        hit_location(location, index, ajid, position, type);
                        aspect_index,
                        advices = advice_names(aspect.advices)
                    )
                    observe_hit(
                        selection_observer,
                        aspect_index,
                        ajid,
                        position,
                        type,
                        :skipped_unsupported,
                        length(context.records)
                    )
                    continue
                end
                timing = framed_timing_rejection(
                    param,
                    key,
                    position,
                    call_frame_advices(aspect.advices, guard !== true)
                )
                if !isnothing(timing)
                    unsupported!(
                        context,
                        timing,
                        hit_location(location, index, ajid, position, type);
                        aspect_index,
                        advices = advice_names(aspect.advices)
                    )
                    observe_hit(
                        selection_observer,
                        aspect_index,
                        ajid,
                        position,
                        type,
                        :skipped_unsupported,
                        length(context.records)
                    )
                    continue
                end
                if haskey(selected, key)
                    previous = selected[key]
                    if !compatible_param_type(previous, param)
                        err = ArgumentError(
                            "Multiple joinpoint types selected at AST position $position"
                        )
                        isnothing(context) || record_issue!(
                            context,
                            :invalid_input,
                            err;
                            aspect_index,
                            locations = [
                                hit_location(location, index, ajid, position, type)
                            ]
                        )
                        throw(err)
                    end
                    appendadviceinfo!(
                        selected[key],
                        aspect.advices,
                        aspect.pointcut,
                        param;
                        guard
                    )
                else
                    selected[key] =
                        AdviceInfoSet(aspect.advices, aspect.pointcut, param; guard)
                end
                push!(get!(position_aspects, key) do
                    Int[]
                end, aspect_index)
                applied += 1
                observe_hit(
                    selection_observer,
                    aspect_index,
                    ajid,
                    position,
                    type,
                    :planned,
                    nothing
                )
            end
            details && push!(
                context.records,
                WeaveDiagnostic(
                    isempty(hits) ? :no_match : :matched,
                    aspect_index,
                    length(hits),
                    applied,
                    advice_names(aspect.advices),
                    locations,
                    "",
                    nothing
                )
            )
            details && (record_indices[aspect_index] = length(context.records))
        end
        # Every control-flow entry of the configuration is woven, whether or not this
        # input contains the guarded targets. A state whose entries were all registered
        # is not registered again for later Aspects sharing it; one with an unsupported
        # entry is, so that each Aspect reports it.
        registered = nothing
        for aspect_index in order
            aspect = aspects[aspect_index]
            for condition in dynamic_conditions(aspect.pointcut)
                condition isa ControlFlowCondition || continue
                !isnothing(registered) && condition.id in registered && continue
                complete = true
                entries = try
                    select_occurrences!(index, condition.entry, queries)
                catch err
                    isnothing(context) ||
                        record_issue!(context, :invalid_input, err; aspect_index)
                    rethrow()
                end
                for entry in entries
                    ajid = occurrence_id(entry)
                    position, type = selected_occurrence_value(index, entry)
                    # An entry is inserted even without Advice at its position.
                    err = placement_error(PositionKey(position), position)
                    if !isnothing(err)
                        isnothing(context) || record_issue!(
                            context,
                            :unsupported,
                            err;
                            aspect_index,
                            locations = [occurrence_location(index, ajid, position, type)]
                        )
                        throw(err)
                    end
                    param = to_joinpoint_param(type)
                    unsupported =
                        constructor_new(param, PositionKey(position)) ?
                        constructor_new_error(position) :
                        cflow_entry_unsupported(type, param)
                    # A call entry is counted inside the call frame.
                    if isnothing(unsupported)
                        unsupported = framed_timing_rejection(
                            param,
                            PositionKey(position),
                            position,
                            true
                        )
                    end
                    if !isnothing(unsupported)
                        isnothing(context) && throw(unsupported)
                        location = occurrence_location(index, ajid, position, type)
                        unsupported!(context, unsupported, location; aspect_index)
                        complete = false
                        observe_cflow_entry(
                            selection_observer,
                            index,
                            aspect_index,
                            condition,
                            entry,
                            length(context.records)
                        )
                        continue
                    end
                    aiset = get!(selected, position) do
                        AdviceInfoSet(condition.entry, param)
                    end
                    if !compatible_param_type(aiset, param)
                        err = ArgumentError(
                            "Multiple joinpoint types selected at AST position $position"
                        )
                        isnothing(context) || record_issue!(
                            context,
                            :invalid_input,
                            err;
                            aspect_index,
                            locations = [occurrence_location(index, ajid, position, type)]
                        )
                        throw(err)
                    end
                    add_cflow_entry!(aiset, condition)
                    observe_cflow_entry(
                        selection_observer,
                        index,
                        aspect_index,
                        condition,
                        entry,
                        nothing
                    )
                end
                if complete
                    registered =
                        isnothing(registered) ? Set((condition.id,)) :
                        push!(registered, condition.id)
                end
            end
        end
        # Every selection is decided; Advice generators run only after this check.
        isnothing(counts) || check_expected_matches(context, expect_matches, counts)
        for position in rejected_generated
            if haskey(selected, position)
                records =
                    details ? [record_indices[i] for i in position_aspects[position]] :
                    Int[]
                decrement_generated_applied!(context, records)
                delete!(selected, position)
                observe_generated_rejection(selection_observer, position)
            end
        end
        generated_macros = PositionTable{Any}()
        for (position, node) in generated_nodes
            haskey(selected, position) || continue
            if has_noadvice(selected[position])
                delete!(selected, position) # A no-op leaves the native generator untouched.
                continue
            end
            metadata = (;
                context,
                location = diagnostic_location(index, position, node),
                records = details ?
                          [record_indices[i] for i in position_aspects[position]] :
                          Int[]
            )
            generated_macros[node.generated.macro_position] = (; position, metadata)
        end
        # Read by `generator_site` and `rejected_hit!` only when a generator fails or
        # its code is rejected during emit.
        isnothing(emit_sites) || (
            emit_sites[] = (;
                index,
                selected,
                position_aspects,
                record_indices,
                reverse_positions = Ref{Union{Nothing, IdDict{AdviceInfoSet, Tuple}}}(
                    nothing
                ),
                record_locations = Ref{
                    Union{Nothing, Dict{Int, PositionTable{JoinPointLocation}}}
                }(
                    nothing
                )
            )
        )
        isempty(selected) && return st
        # The selected and generated positions as a prefix trie: the walk follows it
        # by argument index and needs no position of its own where nothing is selected.
        trie = PositionTrie()
        for (position, aiset) in selected
            trie_node!(trie, position).selected = aiset
        end
        for (position, site) in generated_macros
            trie_node!(trie, position).generated = site
        end
        # With `reuse_input`, the caller owns `st` and hands the result only to `emit`,
        # which copies every node before writing. Subtrees without a selected position
        # are then kept as they are. Kept subtrees may share a node between places when
        # `st` does, so positions whose call frames read the call-scope analysis keep
        # every node fresh.
        reuse = reuse_input && !any(call_scope_site, values(selected.table))
        # Leaves of every literal type share one compiled method.
        function insert_leaf(@nospecialize(ex), node::Union{Nothing, PositionTrie})
            isnothing(node) && return ex
            site = node.generated
            if !isnothing(site)
                return Expr(:aj_generated, selected[site.position], ex, site.metadata)
            end
            isnothing(node.selected) ? ex : Expr(:aj, node.selected, :block, ex)
        end
        function insert(ex, node::Union{Nothing, PositionTrie})
            site = isnothing(node) ? nothing : node.generated
            if !isnothing(site)
                return Expr(:aj_generated, selected[site.position], ex, site.metadata)
            end
            ex isa Expr || return insert_leaf(ex, node)
            reuse && isnothing(node) && return ex
            here = isnothing(node) ? nothing : node.selected
            # Positions count arguments as ex_args does, skipping attribute nodes, which
            # are kept as the same objects.
            out = isnothing(here) ? Expr(ex.head) : Expr(:aj, here, ex.head)
            sizehint!(out.args, length(out.args) + length(ex.args))
            count = 0
            first_slot = first_raw = 0
            for raw in ex.args
                if raw isa AJNodeType
                    push!(out.args, raw)
                else
                    count += 1
                    child = trie_child(node, count)
                    push!(
                        out.args,
                        raw isa Expr ? insert(raw, child) : insert_leaf(raw, child)
                    )
                    count == 1 && (first_slot = length(out.args); first_raw = raw)
                end
            end
            # The execution frame performs the original conversion before exit advice.
            if ex.head in (:function, :(=)) &&
               count >= 2 &&
               !isnothing(trie_selected(trie_child(node, 2))) &&
               !has_noadvice(trie_selected(trie_child(node, 2))) &&
               has_function_head(first_raw)
                out.args[first_slot] = without_return_type(out.args[first_slot])
            end
            out
        end
        insert(st, trie)
    end
end

