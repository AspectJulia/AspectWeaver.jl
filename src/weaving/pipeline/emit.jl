include("../advice/runtimearound.jl")
include("call_scope.jl")
include("cflow_state.jl")

source_location(file, line) = "$(something(file, "unknown source")):$(something(line, "?"))"

# Each AST position has few advice entries; a linear scan avoids building a hash set.
"""Distinct `f(ai)` values in first-occurrence order, matching `unique` (`isequal`)."""
function distinct_advice_values(f, groups, keep = Returns(true))
    values = Any[]
    for group in groups, ai in group
        keep(ai) || continue
        value = f(ai)
        any(v -> isequal(v, value), values) || push!(values, value)
    end
    values
end

"""
What one layer reads from the information resolved once at its AST position: its
joinpoint, the layouts its advice receives and whether its guard reads typed information.
"""
function layer_info_use(layer::AdviceLayer)
    param = nothing
    layouts = Any[]
    for ai in advice_groups(layer)
        isnothing(ai) && continue
        param = ai.param
        advice_has_context(ai.advice) &&
            !(ai.advice.layout in layouts) &&
            push!(layouts, ai.advice.layout)
    end
    (; param, layouts, guard = guard_needs_info(layer.guard))
end

"""
Whether `layer` reads the information resolved at its AST position: a WithArgs advice
or a guard that reads typed information. `info_param` returns its `fallback` for layers
without one, and their `layer_info_use` lists no layout.
"""
function layer_reads_info(layer::AdviceLayer)
    guard_needs_info(layer.guard) && return true
    for ai in advice_groups(layer)
        !isnothing(ai) && advice_has_context(ai.advice) && return true
    end
    false
end

"""
The joinpoint whose information is resolved at an AST position, or `fallback` when no
advice or guard reads it. Information is resolved once, so its readers must agree.
"""
function info_param(uses, fallback)
    # Each generator receives its own joinpoint (e.g. `x |> f` selects both `|>` and `f`).
    # Only agreement matters, so each reader is compared with the first one alone.
    has_args(u) = !isempty(u.layouts)
    agree(keep) =
        let i = findfirst(keep, uses)
            isnothing(i) || all(u -> !keep(u) || isequal(u.param, uses[i].param), uses)
        end
    agree(has_args) || throw(
        ArgumentError(
            "WithArgs advice for different joinpoints cannot share one AST position"
        )
    )
    reads(u) = has_args(u) || u.guard && !isnothing(u.param)
    agree(reads) || throw(
        ArgumentError(
            "Runtime argument information for different joinpoints cannot share one AST position"
        )
    )
    i = findfirst(reads, uses)
    isnothing(i) ? fallback : uses[i].param
end

"""Whether AST advice code may `return` from the function it is spliced into.

A `return` in a nested function, lambda or `do` block belongs to that function, and
quoted code is data except in `\$` interpolations back at the code level. A macro may
expand to a `return`, so a macro call is assumed to return.
"""
function ast_returns(ex; macros = true)
    ex isa Expr || return false
    ex.head in (:inert, :function, :->, :macro) && return false
    if ex.head === :quote
        found = false
        foreach_quote_interpolation(ex) do interpolation
            found |= ast_returns(interpolation; macros)
        end
        return found
    end
    (ex.head === :return || macros && ex.head === :macrocall) && return true
    # A short-form method definition is a nested function.
    Meta.isexpr(ex, :(=)) && has_function_head(ex.args[1]) && return false
    any(a -> ast_returns(a; macros), ex.args)
end

"""Whether AST advice code `ex` holds a `break` or `continue` that leaves `ex`.

A `break` in the header of a loop ends that loop, while a `continue` there reaches the
enclosing loop. Nested functions and quoted code are exempt, as for `ast_returns`.
"""
function ast_loop_jump(ex; breaks = true)
    ex isa Expr || return false
    ex.head in (:inert, :function, :->, :macro) && return false
    if ex.head === :quote
        found = false
        foreach_quote_interpolation(ex) do interpolation
            found |= ast_loop_jump(interpolation; breaks)
        end
        return found
    end
    ex.head === :break && return breaks
    ex.head === :continue && return true
    Meta.isexpr(ex, :(=)) && has_function_head(ex.args[1]) && return false
    ex.head in (:for, :while) && return ast_loop_jump(ex.args[1]; breaks = false)
    any(a -> ast_loop_jump(a; breaks), ex.args)
end

"""The `@goto` and `@label` names of `ex` in its own function frame, as `(gotos, labels)`.

Functions, generators, macros and modules have their own labels, and quoted code
contributes only the interpolations it evaluates, as in `goto_label_pairs`.
"""
function ast_goto_names(ex)
    gotos, labels = Symbol[], Set{Symbol}()
    function visit(node)
        node isa Expr || return
        node.head in (:inert, :function, :->, :macro, :module, :generator) && return
        Meta.isexpr(node, :(=)) && has_function_head(node.args[1]) && return
        node.head === :quote && return foreach_quote_interpolation(visit, node)
        jump = goto_label(node.head, node.args)
        if isnothing(jump)
            foreach(visit, node.args)
        else
            first(jump) === :goto ? push!(gotos, last(jump)) : push!(labels, last(jump))
        end
    end
    visit(ex)
    (gotos, labels)
end

"""Whether AST advice code `ex` holds a `@goto` whose `@label` is not in `ex`."""
function ast_outer_goto(ex)
    gotos, labels = ast_goto_names(ex)
    any(!in(labels), gotos)
end

"""
`ex` with the value it ends with stored in `result`, statements kept in place.

A definition cannot be moved into an assignment, so blocks and the monitor forms pass
their last value through (a `trycatch` handler rethrows), and a type definition at the
end stores its value `nothing` after it.
"""
function store_last_value(ex, result)
    if ex isa Expr && ex.head in (:block, :trycatch, :tryfinally)
        last = ex.head === :block ? findlast(a -> !(a isa LineNumberNode), ex.args) : 1
        isnothing(last) && return Expr(:block, ex.args..., Expr(:(=), result, nothing))
        args = copy(ex.args)
        args[last] = store_last_value(args[last], result)
        return Expr(ex.head, args...)
    end
    Meta.isexpr(ex, (:struct, :abstract, :primitive)) &&
        return Expr(:block, ex, Expr(:(=), result, nothing))
    capture_value(result, ex)
end

"""The value of inner code that a guarded Around or Rewrite layer is about to read: an
unconverted end of the original body converts as Julia converts it on return, then
counts as a normal end."""
function execution_settled(state, value, type)
    state[] === EXECUTION_RAW || return value
    state[] = EXECUTION_NORMAL
    value isa type ? value : convert(type, value)::type
end

const ADVICE_KIND_COUNT = length(ADVICE_KINDS)

advice_kind_slot(kind::Symbol) =
    kind === :before ? 1 :
    kind === :around ? 2 :
    kind === :after_returning ? 3 :
    kind === :after_throwing ? 4 :
    kind === :after ? 5 :
    kind === :after_completion ? 6 : throw(ArgumentError("unknown advice kind $kind"))

"""The property name Julia infers for a woven `obj.x` in a named tuple or keywords."""
function shorthand_name(x)
    Meta.isexpr(x, :aj) && ex_head(x) === :. || return nothing
    args = ex_args(x)
    length(args) == 2 && args[2] isa QuoteNode && args[2].value isa Symbol ? args[2].value :
    nothing
end

"""Give each woven `obj.x` in `(; obj.x)`, `(a = 1, obj.x)` or `f(; obj.x)` its
implicit name, as `x = <woven>`. Julia infers the key only from the field syntax, which
the woven code replaces. `x` is owned; plain tuples and other elements are kept."""
function name_property_shorthand!(x::Expr)
    head = ex_head(x)
    head in (:tuple, :call) || return x
    args = x.args
    first = x.head === :aj ? 3 : 1
    function name!(container, i, kind)
        name = shorthand_name(container[i])
        isnothing(name) || (container[i] = Expr(kind, name, container[i]))
    end
    named =
        head === :tuple &&
        any(i -> !(args[i] isa AJNodeType) && ex_head(args[i]) === :(=), first:length(args))
    for i = first:length(args)
        a = args[i]
        if Meta.isexpr(a, :parameters)
            for j in eachindex(a.args)
                name!(a.args, j, :kw)
            end
        elseif named
            name!(args, i, :(=))
        end
    end
    x
end

"""A private copy of `ex` for `owned_postwalk!`: each `Expr` has a node and argument
array of its own, and leaves are kept. Before its children are copied, the copy of a
`:function`, `=` or `->` node is passed to `prepare!`, which may replace its arguments;
after them, `name_property_shorthand!` names its woven `obj.x` elements."""
function copy_for_emit(prepare!, ex::Expr)
    owned = Expr(ex.head)
    append!(owned.args, ex.args)
    args = owned.args
    ex.head in (:function, :(=), :(->)) && prepare!(owned)
    for i in eachindex(args)
        a = args[i]
        a isa Expr && (args[i] = copy_for_emit(prepare!, a))
    end
    name_property_shorthand!(owned)
end

"""The number of `:aj` joinpoint nodes in `ex`, for the debug log of emit."""
function count_joinpoints(ex)
    ex isa Expr || return 0
    n = Meta.isexpr(ex, :aj) ? 1 : 0
    for a in ex.args
        n += count_joinpoints(a)
    end
    n
end

"""Whether any advice or the control-flow entry at a position selects an execution."""
function selects_execution(aiset::AdviceInfoSet)
    aiset.entry_param isa JoinPointParamExecutionFunction && return true
    for group in advice_groups(aiset), ai in group

        ai.param isa JoinPointParamExecutionFunction && return true
    end
    false
end

"""Collect with the iterator-size trait obtained before evaluating the element type."""
collect_typed(gen, size, T) = Base._collect(T, gen, size)

# Dedicated comprehension lowering queries the iterator, without Generator dispatch.
typed_iterator_size(gen::Base.Generator) = Base.IteratorSize(getfield(gen, :iter))
typed_iterator_size(gen) = Base.IteratorSize(gen)

"""Move each iterator of the generators in the woven code `x` into a local assigned right
before its generator, keeping its place after the Before Advice. Julia lets the iterator
of a typed comprehension `return` from the enclosing method, but rejects that inside a
generator expression. Syntax that requires a literal generator is left alone."""
function hoist_generator_iterators!(x)
    x isa Expr || return x
    x.head in (
        :quote,
        :inert,
        :->,
        :function,
        :macro,
        :macrocall,
        :comprehension,
        :typed_comprehension,
        :flatten
    ) && return x
    if x.head === :generator
        setup = Any[]
        ranges = map(x.args[2:end]) do range
            Meta.isexpr(range, :(=)) || return range
            iterator = gensym(:iterator)
            push!(setup, Expr(:local, Expr(:(=), iterator, range.args[2])))
            Expr(:(=), range.args[1], iterator)
        end
        return Expr(:block, setup..., Expr(:generator, x.args[1], ranges...))
    end
    for i in eachindex(x.args)
        x.args[i] = hoist_generator_iterators!(x.args[i])
    end
    x
end

"""`owned_postwalk!(f, x)`, where each multi-`for` generator whose outer generator `f`
weaves becomes the Base calls Julia lowers it to: `[...]` becomes
`collect(Flatten(gen))`, `T[...]` becomes `collect(T, Flatten(gen))` and a lazy
generator becomes `Flatten(gen)`. `:flatten` requires a generator expression, while a
call takes the woven code as an ordinary argument. A typed comprehension whose
generator `f` weaves, where Julia evaluates the iterator before the type, becomes
`collect_typed(gen, size, T)` after obtaining the original iterator's size trait, preserving the
iterator/trait/type evaluation order. Inner generators, filters and bodies
keep their syntax; nothing else is rewritten."""
function lowering_multi_for_postwalk!(f, x)
    # Each woven generator with whether its typed comprehension evaluates it first.
    woven = IdDict{Any, Bool}()
    calls = IdDict{Expr, Nothing}()
    owned_postwalk!(x) do ex
        if Meta.isexpr(ex, :aj) && ex.args[2] === :generator
            out = f(ex)
            woven[out] = typed_generator_order(ex) === :iterator_first
            return out
        elseif ex.head === :flatten && length(ex.args) == 1 && haskey(woven, ex.args[1])
            call = Expr(:call, GlobalRef(Base, :Flatten), ex.args[1])
            calls[call] = nothing
            return call
        elseif ex.head in (:comprehension, :typed_comprehension) &&
               !isempty(ex.args) &&
               ex.args[end] isa Expr &&
               haskey(calls, ex.args[end])
            return Expr(:call, GlobalRef(Base, :collect), ex.args...)
        elseif ex.head === :typed_comprehension &&
               length(ex.args) == 2 &&
               get(woven, ex.args[2], false)
            gen, size = gensym(:generator), gensym(:iterator_size)
            # Julia evaluates both operands in a scope of its own, which also ends the
            # lifetime of these temporaries at the top level.
            return Expr(
                :let,
                Expr(:block),
                Expr(
                    :block,
                    Expr(:(=), gen, hoist_generator_iterators!(ex.args[2])),
                    Expr(
                        :(=),
                        size,
                        Expr(:call, GlobalRef(@__MODULE__, :typed_iterator_size), gen)
                    ),
                    Expr(
                        :call,
                        GlobalRef(@__MODULE__, :collect_typed),
                        gen,
                        size,
                        ex.args[1]
                    )
                )
            )
        end
        f(ex)
    end
end

"""Return `call_scope` if it is a permitted input scope declaration, otherwise throw."""
function checked_call_scope(call_scope)
    call_scope in (:fragment, :complete) ||
        throw(ArgumentError("call_scope must be :fragment or :complete"))
    call_scope
end

"""A rejection by the capture audit of generated Advice, reported for its hit."""
struct AuditRejection <: Exception
    err::ArgumentError
end

"""The reduced `:aj` node and the prefix already used at its position."""
struct EmitAgain
    node::Expr
    prefix::Symbol
end

"""Replace intact framed calls in cached generated code at their original positions."""
function unframe_cached_calls(code, framed, native)
    code isa Expr || return code
    isequal(code, framed) && return copy(native)
    Expr(code.head, (unframe_cached_calls(a, framed, native) for a in code.args)...)
end

"""Whether cached generated code evaluates any of its old call-frame bindings."""
function cached_call_uses_frame(code, names)
    code isa Symbol && return code in names
    code isa Expr || return false
    code.head === :inert && return false
    if code.head === :quote
        found = false
        foreach_quote_interpolation(code) do interpolation
            found |= cached_call_uses_frame(interpolation, names)
        end
        return found
    end
    any(a -> cached_call_uses_frame(a, names), code.args)
end

function audit_generated_layers(aiset, layers, generate_layer, on_rejected_hit, hit_of)
    rejected = nothing
    for (index, layer) in enumerate(layers)
        if isnothing(on_rejected_hit)
            generate_layer(index, layer)
            continue
        end
        # A rejected hit generates no more of its Advice; later hits still run.
        try
            generate_layer(index, layer)
        catch err
            err isa AuditRejection || rethrow()
            on_rejected_hit(err.err, hit_of(aiset, index)...)
            rejected = push!(something(rejected, Int[]), index)
        end
    end
    rejected
end

"""`aiset` with only its layers `kept`, in order, and their advice and debug lines."""
function without_layers(aiset::AdviceInfoSet, kept)
    out = AdviceInfoSet(aiset.entry_pointcut, aiset.entry_param)
    layers = aiset.layers[kept]
    out.layers = layers
    # Each layer appended its pointcut after those the set started with.
    start = length(aiset.debuginfo_pointcuts) - length(aiset.layers)
    out.debuginfo_pointcuts =
        [aiset.debuginfo_pointcuts[1:start]; aiset.debuginfo_pointcuts[start .+ kept]]
    # Kind vectors hold the layers' advice in layer order.
    for kind in ADVICE_KINDS
        infos =
            AdviceInfo[getfield(l, kind) for l in layers if !isnothing(getfield(l, kind))]
        setfield!(out, kind, isempty(infos) ? NO_ADVICE_INFOS : infos)
    end
    out.cflow_entries = aiset.cflow_entries
    out.cflow_propagated = aiset.cflow_propagated
    out.cflow_lookup = aiset.cflow_lookup
    out
end

# States of the AfterCompletion monitor that `emit` generates around a layer. The monitor
# starts in `COMPLETION_TRANSFERRED` and leaves it once: to `COMPLETION_RETURNED` after
# the body's value, or to `COMPLETION_THREW` in its catch, which notifies `Threw`. A
# finally block that still finds `COMPLETION_TRANSFERRED` notifies `Transferred`: the body
# left by `return`, `break`, `continue` or `@goto`. `Returned` is notified after both
# handlers. Each outcome is therefore notified once, and an exception thrown by a
# notification is not observed again by the same monitor (`formal/tla/CompletionMonitor.tla`).
const COMPLETION_TRANSFERRED = 0
const COMPLETION_RETURNED = 1
const COMPLETION_THREW = 2

# AfterCompletion receives what the layer sends outward after its own exit
# advice: its normal value, its exception, or a control transfer that leaves it
# without a value. The monitor records which and notifies outside its handlers,
# so an exception from the callback is not observed again by this layer. With
# `entered`, only an outcome before the layers are entered is notified.
function completion_monitor(
    callback,
    prefix,
    body,
    index,
    layer;
    condition = nothing,
    entered = nothing
)
    phase = QuoteNode(isnothing(entered) ? :layer : :setup)
    state, value, caught = gensym(prefix()), gensym(prefix()), gensym(prefix())
    outside = isnothing(entered) ? nothing : Expr(:call, GlobalRef(Base, :!), entered)
    gate =
        isnothing(condition) ? outside :
        isnothing(outside) ? condition : Expr(:&&, condition, outside)
    function notify(type, args...)
        event = Expr(:call, GlobalRef(@__MODULE__, type), args..., phase)
        code = callback(index, :after_completion, layer.after_completion, [event])
        isnothing(gate) ? code : Any[Expr(:if, gate, Expr(:block, code...))]
    end
    attempt = Expr(
        :block,
        capture_value(value, Expr(:block, body)),
        Expr(:(=), state, COMPLETION_RETURNED)
    )
    catchbody = Expr(
        :block,
        Expr(:(=), state, COMPLETION_THREW),
        Expr(:(=), caught, Expr(:the_exception)),
        notify(:Threw, caught)...,
        Expr(:call, GlobalRef(Base, :rethrow))
    )
    transfer = Expr(
        :if,
        Expr(:call, GlobalRef(Core, :(===)), state, COMPLETION_TRANSFERRED),
        Expr(:block, notify(:Transferred)...)
    )
    Expr(
        :block,
        Expr(:local, state, value, caught),
        Expr(:(=), state, COMPLETION_TRANSFERRED),
        Expr(:tryfinally, Expr(:trycatch, attempt, catchbody), transfer),
        (isnothing(entered) ? notify(:Returned, value) : Any[])...,
        value
    )
end

function emit_with_retries(emit_node, x, capture)
    out = emit_node(x, capture)
    # The position is emitted again without the hits the capture audit rejected.
    while out isa EmitAgain
        out = emit_node(out.node, capture, out.prefix)
    end
    out
end

# With `on_rejected_hit(err, aiset, layer)`, a hit (a layer of `aiset`) whose generated
# Advice the capture audit rejects is reported there and left out; the other hits are
# woven. Without it, the rejection throws.
function emit(
    st,
    sym_prefix::Symbol = gensym();
    on_error = nothing,
    call_scope = :fragment,
    generator_site = nothing,
    on_rejected_hit = nothing,
    max_nodes::Union{Nothing, Int} = nothing
)
    checked_call_scope(call_scope)
    # Only call frames whose syntax leaves the timing open and generated Advice with
    # free names read the lexical analysis; build it on first use.
    scope_cache =
        Ref{Union{Nothing, Tuple{IdDict{Expr, CallLexicalScope}, CallUnframedReads}}}(
            nothing
        )
    # Rendering a pointcut's debug marker formats it as text; each pointcut is rendered
    # once, and each insertion gets its own node.
    debug_texts = IdDict{Pointcut, String}()
    debug_line(pc) = Expr(:meta, :aop, get!(() -> debug_marker_text(pc), debug_texts, pc))
    function call_scopes()
        if isnothing(scope_cache[])
            owners = call_scope_analysis(st)
            scope_cache[] = (owners, call_source_unframed(st, owners))
        end
        scope_cache[]
    end
    # The names unframed calls may read, which most generated code does not mention;
    # the audit analyzes only code that does. Built on first use.
    callee_cache = Ref{Union{Nothing, Set{Symbol}}}(nothing)
    function unframed_callees()
        isnothing(callee_cache[]) && (callee_cache[] = call_unframed_callee_names(st))
        callee_cache[]
    end
    frame_timings = IdDict{AdviceInfoSet, Symbol}()
    # The `:aj` position of each audited call, resolved to its scope on demand.
    call_param_owners = IdDict{JoinPointParam, Expr}()
    update_timings = IdDict{AdviceInfoSet, Symbol}()
    function prepare_call_timing(ex)
        ex isa Expr || return
        if Meta.isexpr(ex, :aj) && need_preresolveargs(ex.args[1])
            aiset = ex.args[1]
            entries = [ai for group in advice_groups(aiset) for ai in group]
            sites = [(ai.param, ai.pointcut) for ai in entries]
            # A position that is only a control-flow entry still needs its call frame.
            isempty(sites) && push!(sites, (aiset.entry_param, aiset.entry_pointcut))
            # The timing depends only on the call expression, this position's scope and
            # `call_scope`. Advice of the same call reuse the last successful result;
            # a failure is not kept, so it is raised at its own pointcut.
            shared_call = nothing
            shared_timing = :early
            for (param, pointcut) in sites
                # Only Julia 1.10 reads a captured update operator at another time.
                # Fragment input cannot show a capture; it keeps the default read.
                if param isa JoinPointParamReferenceAssignment &&
                   call_scope == :complete &&
                   call_timing_profile() === :late_uncaptured
                    update_timings[aiset] =
                        update_operator_timing(param.op, call_scopes()[1][ex])
                end
                param isa JoinPointParamCallFunction || continue
                call_param_owners[param] = ex
                call = param.original_full_expr
                if call === shared_call
                    frame_timings[aiset] = shared_timing
                    continue
                end
                try
                    timing =
                        call_frame_timing(param, () -> call_scopes()[1][ex], call_scope)
                    frame_timings[aiset] = timing
                    shared_call, shared_timing = call, timing
                catch err
                    is_fatal_exception(err) && rethrow()
                    located = ArgumentError(
                        "$(pointcut_location(pointcut)) ($pointcut): $(diagnostic_message(err))"
                    )
                    isnothing(on_error) || on_error(:unsupported, located)
                    throw(located)
                end
            end
        elseif Meta.isexpr(ex, :aj) && call_scope == :complete
            # Argument-free Before and exit advice have no frame but their generated
            # closures can still box a callee read by another unframed call. AST advice
            # is spliced in as the program's own code and stays unaudited. Fragment
            # input is left unaudited: its unbound-name rule would reject helpers such
            # as `push!`.
            aiset = ex.args[1]
            unframed = (
                aiset.before,
                aiset.after_returning,
                aiset.after_throwing,
                aiset.after,
                aiset.after_completion
            )
            for group in unframed, ai in group
                ai.param isa JoinPointParamCallFunction || continue
                call_param_owners[ai.param] = ex
            end
        end
        if Meta.isexpr(ex, :aj)
            # Closures that generated Advice adds at any other joinpoint can box a
            # callee that an unframed call reads, under either `call_scope`; their
            # audit refuses only such a capture.
            aiset = ex.args[1]
            groups = advice_groups(aiset)
            for group in groups, ai in group
                ai.param isa JoinPointParamCallFunction && continue
                call_param_owners[ai.param] = ex
            end
        end
        # Only Expr children matter; the :aj metadata and attribute nodes are skipped
        # there, so the arguments are walked without building the filtered copy.
        for child in ex.args
            child isa Expr && prepare_call_timing(child)
        end
    end
    prepare_call_timing(st)
    # A position emitted again without its rejected hits has a set of its own. Its
    # original set and layer numbers name the hits, and its kept generated code is
    # reused, so each generator runs once.
    origins = IdDict{AdviceInfoSet, Tuple{AdviceInfoSet, Vector{Int}}}()
    seeded = IdDict{AdviceInfoSet, Vector{Any}}()
    hit_of(aiset, layer) =
        haskey(origins, aiset) ? (origins[aiset][1], origins[aiset][2][layer]) :
        (aiset, layer)
    # Throw an `:output_limit` error naming the layer `index` of `aiset` when its code
    # `core` has more than `max_nodes` Expr occurrences. The root blocks a top-level
    # statement flattens are left out, so a layer within the limit of the output passes.
    function check_layer_size(core, aiset, index)
        counted = bounded_expr_count(core, max_nodes; root_blocks = false)
        counted > max_nodes || return
        root, layer = hit_of(aiset, index)
        site = isnothing(generator_site) ? nothing : generator_site(root, layer)
        ai = root.layers[layer]
        advices = Symbol[kind for kind in ADVICE_KINDS if !isnothing(getfield(ai, kind))]
        what = "the code of layer $layer of $(length(root.layers))"
        isnothing(site) && return output_limit!(on_error, max_nodes, counted, what; advices)
        if !isnothing(site.aspect_index)
            what *= " (Aspect $(site.aspect_index)"
            isnothing(site.aspect_name) || (what *= " $(repr(site.aspect_name))")
            what *= ")"
        end
        (; position, file, line) = site.location
        what *= " at AST position $position in $(source_location(file, line))"
        output_limit!(
            on_error,
            max_nodes,
            counted,
            what;
            aspect_index = site.aspect_index,
            advices,
            locations = [site.location]
        )
    end
    # The `:aj` node whose Advice generators run, named when one of them fails.
    generating = Ref{Any}(nothing)
    function generator_failure(advice, pc, param)
        node = generating[]
        isnothing(node) && return (; text = "", fields = (;))
        aiset = node.args[1]
        target = if Meta.isexpr(node, :aj_generated)
            node.args[2]
        else
            args = ex_args(node)
            # A selected leaf is wrapped in a block of its own.
            ex_head(node) === :block && length(args) == 1 && !(args[1] isa Expr) ?
            args[1] : node
        end
        # The joinpoint names the target when its node is a body, as for execution.
        kind =
            replace(string(nameof(typeof(param))), "JoinPointParam" => "JoinPoint") *
            " " *
            (target isa Expr ? "Expr($(repr(ex_head(target))))" : string(typeof(target)))
        layer, advice_kind = generator_layer(aiset, advice, pc, param)
        site =
            isnothing(generator_site) || isnothing(layer) ? nothing :
            generator_site(hit_of(aiset, layer)...)
        isnothing(site) && return (; text = " on $kind", fields = (;))
        aspect =
            isnothing(site.aspect_index) ? "" :
            " for Aspect $(site.aspect_index)" *
            (isnothing(site.aspect_name) ? "" : " ($(repr(site.aspect_name)))")
        (; position, file, line) = site.location
        source = source_location(file, line)
        text = "$aspect on $kind at AST position $position in $source"
        fields = (;
            aspect_index = site.aspect_index,
            advices = Symbol[advice_kind],
            locations = [site.location]
        )
        (; text, fields)
    end
    # Each user generator has its own closure type; one compiled method serves all,
    # since a generator runs once per joinpoint.
    function call_generator(
        @nospecialize(advice::Advice),
        @nospecialize(pc::Pointcut),
        @nospecialize(param::JoinPointParam),
        @nospecialize(otherargs...)
    )
        jp = create_joinpoint(pc, param)
        generator = getfield(advice, :generator)
        # Rendered only for messages, with the Aspect and target when they are known.
        location(failure) = "$(pointcut_location(pc)) ($pc)$(failure.text)"
        if !applicable(generator, jp, otherargs...)
            failure = generator_failure(advice, pc, param)
            hint =
                advice isa AdviceAround && applicable(generator, jp, :(nothing)) ?
                "; a (jp, ex) generator rewrites the AST and belongs to @AdviceRewrite" : ""
            err = ArgumentError(
                "Advice generator does not accept the required arguments at $(location(failure))$hint"
            )
            isnothing(on_error) || on_error(:invalid_input, err; failure.fields...)
            throw(err)
        end
        generated = try
            if isnothing(generator_site)
                generator(jp, otherargs...)
            else
                # Located only when the generator calls `joinpoint_location`.
                node = generating[]
                locate() = begin
                    isnothing(node) && return nothing
                    layer, _ = generator_layer(node.args[1], advice, pc, param)
                    isnothing(layer) && return nothing
                    site = generator_site(hit_of(node.args[1], layer)...)
                    isnothing(site) ? nothing : site.location
                end
                # Saved and restored inline: a function-typed argument would compile
                # one more method per generator type.
                saved = task_local_save(GENERATOR_LOCATION_KEY)
                saved.storage[GENERATOR_LOCATION_KEY] = (jp, locate)
                try
                    generator(jp, otherargs...)
                finally
                    task_local_restore!(saved)
                end
            end
        catch err
            # Taken here, before any other code runs, and only when it is recorded.
            backtrace = isnothing(on_error) ? nothing : catch_backtrace()
            failure = generator_failure(advice, pc, param)
            isnothing(on_error) ||
                on_error(:internal_error, err; failure.fields..., backtrace)
            @error "Advice generator failed at $(location(failure))"
            rethrow()
        end
        if !(generated isa Expr)
            failure = generator_failure(advice, pc, param)
            err = ArgumentError(
                "Advice generator must return Expr at $(location(failure)); got $(typeof(generated))"
            )
            isnothing(on_error) || on_error(:invalid_input, err; failure.fields...)
            throw(err)
        end
        if param isa JoinPointParamCallFunction &&
           advice isa Union{AdviceAppendFront, AdviceAppendBack, AdviceRewrite} &&
           haskey(call_param_owners, param) &&
           need_preresolveargs(call_param_owners[param].args[1]) &&
           (
               ast_returns(generated; macros = false) ||
               ast_loop_jump(generated) ||
               ast_outer_goto(generated)
           )
            err = ArgumentError(
                "AST Advice with an outer return, break, continue or goto is unsupported at a framed call: " *
                "WithArgs, Around or a dynamic condition would change its return target or its jump target"
            )
            isnothing(on_rejected_hit) || throw(AuditRejection(err))
            isnothing(on_error) || on_error(:unsupported, err)
            throw(err)
        end
        # AST advice is spliced in as the program's own code, so only closure advice
        # at an audited call is audited, even beside AST advice at the same call.
        if haskey(call_param_owners, param) &&
           !(advice isa Union{AdviceAppendFront, AdviceAppendBack, AdviceRewrite})
            try
                call = param isa JoinPointParamCallFunction
                # Most generated code names nothing an unframed call reads; its audit
                # would accept it without the scope analysis.
                if audit_may_refuse(generated, call_scope, unframed_callees; call)
                    position = call_param_owners[param]
                    audit_call_generated(
                        generated,
                        param,
                        call_scope,
                        function ()
                            owners, unframed = call_scopes()
                            call && return (owners[position], unframed)
                            # Another joinpoint outside the analyzed source has no scope.
                            scope = get(owners, position, nothing)
                            # Execution Advice runs outside the frame that receives the
                            # body, so only the enclosing scopes' bindings are shared.
                            param isa JoinPointParamExecutionFunction &&
                                !isnothing(scope) &&
                                (scope = scope.parent)
                            isnothing(scope) ? nothing : (scope, unframed)
                        end;
                        call
                    )
                end
            catch err
                !isnothing(on_rejected_hit) &&
                    err isa ArgumentError &&
                    throw(AuditRejection(err))
                isnothing(on_error) || on_error(:unsupported, err)
                rethrow()
            end
        end
        generated
    end

    st isa Expr || return st
    @debug "Number of JoinPoint: $(count_joinpoints(st))"

    execution_setups = IdDict{AdviceInfoSet, ExecutionSetup}()
    function first_param(aiset)
        groups = advice_groups(aiset)
        for group in groups, ai in group
            return ai.param
        end
        # A control-flow entry may have no advice at this position.
        aiset.entry_param
    end
    # Keep generated names private: generators still receive the original params.
    # `owned` is the private copy of a `:function`, `=` or `->` node whose children are
    # not copied yet; no input Expr or metadata is mutated.
    function prepare_execution!(owned)
        args = owned.args
        signature_slot = findfirst(a -> !(a isa AJNodeType), args)
        isnothing(signature_slot) && return
        body_slot = findnext(a -> !(a isa AJNodeType), args, signature_slot + 1)
        isnothing(body_slot) && return
        body = args[body_slot]
        Meta.isexpr(body, :aj) || return
        aiset = body.args[1]
        # Without an execution joinpoint the signature is kept as written, and a single
        # layer agrees with itself, so `info_param` would reject nothing here.
        length(aiset.layers) > 1 || selects_execution(aiset) || return
        param =
            any(layer_reads_info, aiset.layers) ?
            info_param(map(layer_info_use, aiset.layers), first_param(aiset)) :
            first_param(aiset)
        # The signature is normalized only when advice reads argument information or
        # destructuring must follow the return type.
        param isa JoinPointParamExecutionFunction &&
        (need_preresolveargs(aiset) || execution_destructures_after_type(param)) &&
        (
            has_function_head(args[signature_slot]) ||
            owned.head == :(->) ||
            !isnothing(anonymous_signature(args[signature_slot]))
        ) || return
        destructuring = Any[]
        signature = name_execution_signature(
            args[signature_slot],
            destructuring;
            arrow = owned.head == :(->)
        )
        args[signature_slot] = signature
        named = get_function_head(signature)
        arguments =
            isnothing(named) ?
            lambda_arguments(
                owned.head == :(->) ? signature : anonymous_signature(signature)
            ) : named[2]
        setup = execution_setup(
            param,
            arguments,
            destructuring;
            around = any(ai -> ai.advice isa AdviceAround, aiset.around)
        )
        execution_setups[aiset] = setup
        # Julia lowers argument destructuring before entering the function body. Keep
        # it outside execution advice/monitors, in declaration order, and retain the
        # whole original argument for every metadata layout. The body's first line
        # node stays ahead of it: it is the method's own source location.
        if !isempty(setup.preamble)
            original = ex_unwrap(body)
            line =
                Meta.isexpr(original, :block) &&
                !isempty(original.args) &&
                original.args[1] isa LineNumberNode ? Any[original.args[1]] : Any[]
            args[body_slot] = Expr(:block, line..., setup.preamble..., body)
        end
        return
    end
    prepared = copy_for_emit(prepare_execution!, st)
    # Child Advice replaces a callee reference with a block. Save the indices at
    # that reference's own evaluation point, before its syntax is replaced.
    reference_captures = IdDict{Expr, Any}()
    capture_roots = IdDict{Expr, Any}()
    captured_callees = IdDict{Expr, CapturedCallee}()
    function capture_callee!(callee)
        nodes = Expr[]
        ex = callee
        while chain_step(ex) || ex_head(ex) == :(::)
            push!(nodes, ex)
            ex = ex_args(ex)[1]
        end
        any(n -> Meta.isexpr(n, :aj), nodes) || return
        any(n -> ex_head(n) == :ref, nodes) || return
        refs, slots = Any[], Symbol[]
        for node in reverse(nodes)
            slot = nothing
            if ex_head(node) == :ref
                slot = gensym(:callee_index)
                push!(slots, slot)
                push!(refs, slot)
            elseif is_dot_field(node)
                push!(refs, referer_info(:field, ex_args(node)[2]))
            else
                continue
            end
            reference_captures[node] = (refs = copy(refs), slot = slot)
        end
        capture_roots[callee] = (refs = refs, slots = slots)
    end
    function find_callee_captures!(ex)
        ex isa Expr || return
        if Meta.isexpr(ex, :aj) && ex_head(ex) == :call && need_preresolveargs(ex.args[1])
            capture_callee!(first(call_parts(ex)))
            pipe = pipe_operands(ex)
            isnothing(pipe) || capture_callee!(pipe[2])
        end
        foreach(find_callee_captures!, ex.args)
    end
    find_callee_captures!(prepared)
    function capture_reference(ex, capture)
        isnothing(capture) && return ex
        isnothing(capture.slot) && return ex
        args = ex_args(ex)
        packed = gensym(:callee_reference)
        framed = indexed_callee_frame(
            args[1],
            [IndexReferer(args[2:end])],
            sym_prefix;
            tuple_refs = true
        )
        Expr(
            :block,
            Expr(:(=), packed, framed),
            Expr(:(=), capture.slot, Expr(:ref, Expr(:ref, packed, 2), 1)),
            Expr(:ref, packed, 1)
        )
    end
    # `prepared` is a private tree without shared nodes, so the post-order walk replaces
    # children in place instead of rebuilding every node.
    function emit_node(x, capture, retry_prefix = nothing)
        if Meta.isexpr(x, :aj_generated)
            generating[] = x
            return emit_generated_execution(x.args[1], x.args[2], x.args[3], call_generator)
        end
        Meta.isexpr(x, :aj) || return capture_reference(x, capture)
        aiset = x.args[1]
        generating[] = x
        if has_noadvice(aiset)
            return Expr(
                :block,
                [debug_line(pc) for pc in aiset.debuginfo_pointcuts]...,
                capture_reference(ex_unwrap(x), capture)
            )
        end

        # Created on first use: advice without arguments never names a temporary.
        prefix_symbol = Ref{Symbol}()
        # A cached Rewrite can embed the inner call and refer to its bindings.
        isnothing(retry_prefix) || (prefix_symbol[] = retry_prefix)
        prefix() =
            isassigned(prefix_symbol) ? prefix_symbol[] :
            (prefix_symbol[] = gensym(sym_prefix))
        groups = advice_groups(aiset)
        # Many joinpoints can share a position (one per name of a destructuring), so
        # each param is compared with the first; distinct values are listed only for
        # an Around that is rejected unless all agree.
        param = aiset.entry_param
        found = false
        one_param = true
        for group in groups, ai in group
            if !found
                param = ai.param
                found = true
            else
                typeof(ai.param) === typeof(param) || throw(
                    ArgumentError("Multiple joinpoint types selected at one AST position")
                )
                one_param = one_param && isequal(ai.param, param)
            end
        end
        runtime_around = any(ai -> ai.advice isa AdviceAround, aiset.around)
        if runtime_around
            runtime_info = first(ai for ai in aiset.around if ai.advice isa AdviceAround)
            params = one_param ? Any[param] : distinct_advice_values(ai -> ai.param, groups)
            for p in params
                unsupported = validate_runtime_around(p)
                isnothing(unsupported) || throw(
                    ArgumentError(
                        "Unsupported Around at $(pointcut_location(runtime_info.pointcut)): $(unsupported.msg)"
                    )
                )
            end
            length(params) == 1 || throw(
                ArgumentError("Around requires one unambiguous joinpoint per AST position")
            )
        end
        # A guard or WithArgs advice reads the information of its own joinpoint.
        # Without such a reader, the first joinpoint is kept and no layout is read.
        reads = any(layer_reads_info, aiset.layers)
        uses = reads ? map(layer_info_use, aiset.layers) : nothing
        reads && (param = info_param(uses, param))
        withargs = need_preresolveargs(aiset)
        if !withargs && param isa JoinPointParamCallFunction && haskey(seeded, aiset)
            # Intact calls were restored to native syntax on retry. A Rewrite that
            # extracted individual frame bindings still needs those bindings.
            names = (call_frame_symbols(prefix())..., literal_power_symbol(prefix()))
            codes = seeded[aiset]
            withargs = any(
                i -> isassigned(codes, i) && cached_call_uses_frame(codes[i], names),
                eachindex(codes)
            )
        end
        layouts =
            reads ? distinct_advice_values(identity, (u.layouts for u in uses)) : Any[]
        # Runtime argument conditions read typed information.
        guard_info = reads && any(u -> u.guard, uses)
        guard_info && !(:typed in layouts) && push!(layouts, :typed)
        if :typed in layouts && !(
            param isa Union{
                JoinPointParamCallFunction,
                JoinPointParamExecutionFunction,
                JoinPointParamAssignment,
                JoinPointParamReferenceAssignment,
                JoinPointParamReference
            }
        )
            throw(
                ArgumentError(
                    "Typed WithArgs supports only call, execution, assignment and reference joinpoints"
                )
            )
        end
        # Typed-only call/execution frames need no mutable metadata expression.
        typed_only =
            :typed in layouts &&
            !(:mutable in layouts) &&
            param isa Union{JoinPointParamCallFunction, JoinPointParamExecutionFunction}
        # preresolve names temporaries only for WithArgs advice.
        resolve_prefix = withargs ? prefix() : sym_prefix
        # A signature kept as written has its setup built here.
        execution =
            param isa JoinPointParamExecutionFunction ?
            get(() -> execution_setup(param), execution_setups, aiset) : nothing
        plan =
            param isa JoinPointParamCallFunction && withargs ?
            call_plan(param, x; captures = captured_callees) : nothing
        function resolve(typed)
            if !isnothing(execution)
                preresolve(param, x, withargs, resolve_prefix; setup = execution, typed)
            elseif !isnothing(plan)
                # Only a typed-only frame builds its references as a Tuple.
                preresolve(
                    param,
                    x,
                    withargs,
                    resolve_prefix;
                    plan,
                    typed,
                    tuple_refs = typed_only
                )
            elseif haskey(update_timings, aiset)
                preresolve(
                    param,
                    x,
                    withargs,
                    resolve_prefix;
                    timing = update_timings[aiset]
                )
            elseif typed
                preresolve(param, x, withargs, resolve_prefix; typed = true)
            else
                preresolve(param, x, withargs, resolve_prefix)
            end
        end
        # Every preresolve returns four parts; asserting it keeps the destructuring static.
        init, precall, base, info = resolve(typed_only)::NTuple{4, Any}
        if !isnothing(capture)
            if withargs && param isa JoinPointParamReference
                isnothing(capture.slot) ||
                    push!(precall, Expr(:(=), capture.slot, last(info[1].args)))
                info[1] = captured_reference_info(capture.refs)
            else
                base = capture_reference(base, capture)
            end
        end
        typed_info = if :typed in layouts
            if typed_only
                info
            elseif !isnothing(capture) && param isa JoinPointParamReference
                [captured_reference_info(capture.refs; tuple_refs = true)]
            elseif param isa Union{
                JoinPointParamAssignment,
                JoinPointParamReferenceAssignment,
                JoinPointParamReference
            }
                # Reuse the resolved reference and target/RHS bindings. Resolving again would create
                # different temporaries and could repeat observable user evaluation.
                [Expr(:tuple, info[1].args...), info[2:end]...]
            else
                resolve(true)[4]
            end
        else
            Any[]
        end
        layout_info(layout) = layout == :typed ? typed_info : info
        # A generator may mutate its input, so keep the pristine call for structural
        # replacement if rejection later removes the last frame reader.
        framed_base =
            !isnothing(on_rejected_hit) &&
            !isnothing(plan) &&
            any(ai -> ai.advice isa AdviceRewrite, aiset.around) ? copy(base) : nothing
        layers = aiset.layers
        # A monitor can emit resolved and unresolved branches for the same advice.
        # Generate lazily in emission order, once for each layer and advice kind.
        generated_code =
            haskey(seeded, aiset) ? pop!(seeded, aiset) :
            Vector{Any}(undef, ADVICE_KIND_COUNT * length(layers))
        function generate(index, kind, ai, rest...)
            slot = ADVICE_KIND_COUNT * (index - 1) + advice_kind_slot(kind)
            isassigned(generated_code, slot) && return generated_code[slot]
            code = call_generator(ai.advice, ai.pointcut, ai.param, rest...)
            kind === :around &&
                ai.advice isa Union{AdviceAppendFront, AdviceAppendBack, AdviceRewrite} &&
                check_generated_goto(index, code)
            generated_code[slot] = code
        end
        # A `@goto` in AST Advice code that leaves the code and the joinpoint skips every
        # After or AfterCompletion monitor around that code; the source check cannot
        # see generated gotos. A goto out of an AfterThrowing catch leaves it as native
        # code does.
        function check_generated_goto(index, code)
            gotos, labels = ast_goto_names(code)
            all(in(labels), gotos) && return
            monitors(l) = !isnothing(l.after) || !isnothing(l.after_completion)
            i = findfirst(monitors, view(layers, 1:index))
            isnothing(i) && return
            inside = last(ast_goto_names(ex_unwrap(x)))
            j = findfirst(name -> !(name in labels) && !(name in inside), gotos)
            isnothing(j) && return
            monitor = isnothing(layers[i].after) ? "AfterCompletion" : "After"
            err = ArgumentError(
                "@goto $(gotos[j]) in AST Advice jumps out of the $monitor monitor of this joinpoint; " *
                "keep the goto and its label both inside or both outside the joinpoint"
            )
            isnothing(on_rejected_hit) || throw(AuditRejection(err))
            isnothing(on_error) || on_error(:unsupported, err)
            throw(err)
        end
        function callback(
            index,
            kind,
            ai,
            leading = Any[];
            capture = nothing,
            unresolved = false
        )
            args = if ai.advice isa AdviceWithArgs
                raw = layout_info(ai.advice.layout)
                unresolved ? [nothing for _ in raw] :
                isnothing(capture) ? raw :
                [Expr(:ref, capture[ai.advice.layout], i) for i in eachindex(raw)]
            else
                Any[]
            end
            code = inline_advice(generate(index, kind, ai))
            call = Expr(:call, code, leading..., args...)
            Any[debug_line(ai.pointcut), call]
        end
        has_exit(layer) = !isnothing(layer.after_throwing) || !isnothing(layer.after)
        function monitored(
            body,
            index,
            layer;
            capture = nothing,
            unresolved = false,
            condition = nothing
        )
            # Julia's surface `try` inserts a scope-block around its body. These
            # lowering forms preserve the original caller scope while retaining the
            # native exception stack and finally behavior (including return/break).
            # Only the handlers this layer's exit advice needs are emitted.
            if !isnothing(layer.after_throwing)
                # Independent bindings prevent a nested monitor from capturing a mutable
                # exception slot in its caller's closure environment.
                caught = gensym(prefix())
                throwing = callback(
                    index,
                    :after_throwing,
                    layer.after_throwing,
                    [caught];
                    capture,
                    unresolved
                )
                # Exit advice runs only when `condition` holds at exit.
                isnothing(condition) ||
                    (throwing = Any[Expr(:if, condition, Expr(:block, throwing...))])
                catchbody = Expr(
                    :block,
                    Expr(:local, Expr(:(=), caught, Expr(:the_exception))),
                    throwing...,
                    Expr(:call, GlobalRef(Base, :rethrow))
                )
                body = Expr(:trycatch, body, catchbody)
            end
            isnothing(layer.after) && return body
            final =
                Expr(:block, callback(index, :after, layer.after; capture, unresolved)...)
            isnothing(condition) || (final = Expr(:if, condition, final))
            # A finally around the catch still runs After when AfterThrowing throws.
            Expr(:tryfinally, body, final)
        end
        has_completion(layer) = !isnothing(layer.after_completion)
        # The value at the end of the body is replaced, not converted, when an
        # AppendBack is the first layer outside it that uses the value. A guarded layer
        # may skip its advice, so the search continues outward past it; `consumer` is
        # the outermost AppendBack that can receive the value this way.
        consumer = nothing
        for index in reverse(eachindex(aiset.layers))
            l = aiset.layers[index]
            (isnothing(l.around) || l.around.advice isa AdviceAppendFront) && continue
            l.around.advice isa AdviceAppendBack && (consumer = index)
            l.guard === true && break
        end
        replaced = !isnothing(consumer)
        # The frame is the function boundary of the original body: returns, finally
        # blocks and return conversion. Every proceed enters a fresh frame.
        # AppendBack code follows the original body only when the body ends by its last
        # statement, not by a `return`: the frame records how it ended in a state
        # (`execution_exit_state`). A replaced typed value also needs this state so
        # AppendFront layers can pass it outward without converting it.
        fallthrough =
            !isnothing(execution) &&
            any(
                l -> !isnothing(l.around) && l.around.advice isa AdviceAppendBack,
                aiset.layers
            ) &&
            (ast_returns(base) || replaced && !isnothing(execution.return_type)) ?
            Symbol(prefix(), "#fallthrough") : nothing
        frame =
            isnothing(execution) ? nothing :
            execution_frame(execution, base, prefix(); fallthrough, raw = replaced)
        # The body's first line node moves into the frame; a copy ahead of the method
        # body keeps the method's own source location, as `methods` reports it.
        lines = Any[]
        if !isnothing(frame) && Meta.isexpr(base, :block)
            i = findfirst(a -> a isa LineNumberNode, base.args)
            isnothing(i) || push!(lines, base.args[i])
        end
        set_state(value) = Expr(:call, GlobalRef(Base, :setindex!), fallthrough, value)
        proceeds =
            isnothing(fallthrough) ? nothing :
            Expr(
                :call,
                GlobalRef(Base, :(!==)),
                Expr(:call, GlobalRef(Base, :getindex), fallthrough),
                EXECUTION_RETURNED
            )
        declarations = isnothing(frame) ? Any[] : frame.declarations
        # Execution entry work (static parameters, the return type and deferred
        # destructuring) precedes the joinpoint, as Julia's function entry does, so no
        # execution advice observes its failures.
        entry = isnothing(frame) ? Any[] : frame.entry
        if !isnothing(frame)
            base = frame.call
            if !isnothing(frame.definition)
                # A guarded rewrite copies its inner code; one frame method serves both copies.
                if any(l -> l.guard !== true && rewrite_layer(l), aiset.layers)
                    push!(entry, frame.definition)
                else
                    base = Expr(:block, frame.definition, base)
                end
            end
        end

        # Guards on assignments and references read `(args, kargs)` like calls, plus
        # the typed reference information: `args` is the assigned value, if any.
        function guard_info_expr()
            guard_info || return nothing
            param isa Union{JoinPointParamCallFunction, JoinPointParamExecutionFunction} &&
                return last(typed_info)
            fields =
                [Expr(:(=), name, x) for (name, x) in zip((:refs, :value, :op), typed_info)]
            Expr(
                :tuple,
                Expr(:(=), :args, Expr(:tuple, typed_info[2:min(2, end)]...)),
                Expr(:(=), :kargs, Expr(:call, GlobalRef(Core, :NamedTuple))),
                fields...
            )
        end
        # A guarded layer runs its advice only when the guard holds; otherwise control
        # passes straight to the inner layers. Only runtime Around needs a shared
        # continuation for proceed and the skipped branch. Other layers use a local
        # flag, preserving the caller's bounds-check context without an extra frame.
        function layer_expr(index, layer, inner)
            layer.guard === true && return layer_body(index, layer, inner)
            condition = guard_expr(
                layer.guard,
                aiset,
                guard_info_expr(),
                isnothing(plan) ? nothing : call_frame_target(plan, resolve_prefix)
            )
            if !(
                   param isa
                   Union{JoinPointParamCallFunction, JoinPointParamExecutionFunction}
               ) ||
               ast_layer(layer) ||
               isnothing(layer.around)
                flag = gensym(prefix())
                return Expr(
                    :block,
                    Expr(:local, Expr(:(=), flag, condition)),
                    layer_body(index, layer, inner; flag)
                )
            end
            next = gensym(prefix())
            # The bindings an Around proceed may replace are passed to the inner code:
            # its own proceed calls `next` with the replaced values, the other branch
            # with the current ones.
            bindings =
                !isnothing(layer.around) && layer.around.advice isa AdviceAround ?
                runtime_around_bindings(param, prefix(); analysis = execution) : Any[]
            call_next = Expr(:call, next, bindings...)
            # Force only the skipped call inline: proceed is a bounds-check boundary,
            # and forcing both branches duplicates the remaining chain exponentially.
            continuation = Expr(:block, Expr(:meta, :propagate_inbounds), inner)
            skipped = gensym(prefix())
            skip_call = Expr(
                :block,
                Expr(:inline, true),
                Expr(:local, Expr(:(=), skipped, call_next)),
                Expr(:inline, false),
                skipped
            )
            Expr(
                :block,
                Expr(
                    :local,
                    Expr(:(=), next, Expr(:->, Expr(:tuple, bindings...), continuation))
                ),
                Expr(:if, condition, layer_body(index, layer, call_next), skip_call)
            )
        end
        when(flag, code) =
            isnothing(flag) ? code : Any[Expr(:if, flag, Expr(:block, code...))]
        function layer_body(index, layer, inner; flag = nothing)
            body = exit_layer_body(index, layer, inner; flag)
            has_completion(layer) || return body
            completion_monitor(callback, prefix, body, index, layer; condition = flag)
        end
        # A guarded Around or Rewrite inside the AppendBack that may replace the value
        # reads it when it runs, so it is converted there, as a return would convert it.
        function settled(index, code)
            (!replaced || index <= consumer || isnothing(frame)) && return code
            isnothing(frame.return_type) && return code
            Expr(
                :call,
                GlobalRef(@__MODULE__, :execution_settled),
                fallthrough,
                code,
                frame.return_type
            )
        end
        function exit_layer_body(index, layer, inner; flag = nothing)
            target = inner
            ai = layer.around
            if !isnothing(ai)
                generated = if ai.advice isa AdviceRewrite
                    # Operands were resolved before the layers, so the copied inner code
                    # evaluates nothing twice. Only a guarded layer keeps the original for
                    # its false branch; copy it first, as a generator may mutate `inner`.
                    if isnothing(flag)
                        generate(index, :around, ai, inner)
                    else
                        original = inner isa Expr ? copy(inner) : inner
                        rewritten = generate(index, :around, ai, settled(index, inner))
                        Expr(:if, flag, rewritten, original)
                    end
                elseif ai.advice isa AdviceAppendFront
                    Expr(:block, when(flag, Any[generate(index, :around, ai)])..., inner)
                elseif ai.advice isa AdviceAppendBack &&
                       !(isnothing(flag) && isnothing(proceeds))
                    result = gensym(prefix())
                    condition =
                        isnothing(flag) ? proceeds :
                        isnothing(proceeds) ? flag : Expr(:&&, flag, proceeds)
                    added = generate(index, :around, ai)
                    isnothing(fallthrough) ||
                        (added = Expr(:block, set_state(EXECUTION_NORMAL), added))
                    Expr(
                        :block,
                        Expr(:local, capture_value(result, inner)),
                        Expr(:if, condition, added, result)
                    )
                elseif ai.advice isa AdviceAppendBack
                    Expr(:block, inner, generate(index, :around, ai))
                elseif ai.advice isa AdviceAround
                    context =
                        isnothing(ai.advice.layout) ? Any[] : layout_info(ai.advice.layout)
                    runtime_around_target(
                        param,
                        settled(index, inner),
                        generate(index, :around, ai),
                        context,
                        prefix();
                        analysis = execution
                    )
                else
                    throw(ArgumentError("Unsupported Around advice type $(typeof(ai.advice))"))
                end
                # A `return` in this layer's code ends it normally, whatever an earlier
                # proceed left in the state.
                isnothing(fallthrough) ||
                    (generated = Expr(:block, set_state(EXECUTION_NORMAL), generated))
                if !isnothing(frame) && ast_layer(layer) && ast_returns(generated)
                    generated = execution_return_boundary(generated)
                end
                if !isnothing(fallthrough) &&
                   ai.advice isa Union{AdviceAround, AdviceRewrite}
                    # Around and Rewrite code ends normally, as a call to it would, so
                    # AppendBack code outside it runs.
                    value = gensym(prefix())
                    set = set_state(EXECUTION_NORMAL)
                    generated = Expr(
                        :block,
                        capture_value(value, generated),
                        isnothing(flag) ? set : Expr(:&&, flag, set),
                        value
                    )
                end
                target = Expr(:block, debug_line(ai.pointcut), generated)
                # Each layer result is converted before its own exit advice. Only a
                # layer inside that AppendBack may pass the value on unconverted.
                unconverted = replaced && index > consumer
                isnothing(frame) || (
                    target = execution_layer_result(
                        frame,
                        target,
                        prefix();
                        state = unconverted ? fallthrough : nothing
                    )
                )
            end
            body = Expr(:block)
            returning_capture = nothing
            ar = layer.after_returning
            if !isnothing(frame) && !isnothing(ar) && ar.advice isa AdviceWithArgs
                # Before advice may reassign the argument variables, so AfterReturning
                # reads the values captured on entry, in containers separate from those
                # of the other exit advice.
                returning_layout = ar.advice.layout
                returning_capture = Dict(returning_layout => gensym(prefix()))
                values = Expr(:tuple, layout_info(returning_layout)...)
                append!(
                    body.args,
                    when(
                        flag,
                        Any[Expr(:(=), returning_capture[returning_layout], values)]
                    )
                )
            end
            isnothing(layer.before) ||
                append!(body.args, when(flag, callback(index, :before, layer.before)))
            if isnothing(layer.after_returning)
                push!(body.args, target)
            elseif param isa JoinPointParamObject
                # A struct definition cannot be assigned. AfterReturning receives its
                # value `nothing`; the whole keeps the value the layer code ends with,
                # such as that of AppendBack or Rewrite code.
                result = gensym(prefix())
                push!(body.args, Expr(:local, result), store_last_value(target, result))
                append!(
                    body.args,
                    callback(index, :after_returning, layer.after_returning, [nothing])
                )
                push!(body.args, result)
            else
                result = gensym(prefix())
                push!(body.args, Expr(:local, result), capture_value(result, target))
                append!(
                    body.args,
                    when(
                        flag,
                        callback(
                            index,
                            :after_returning,
                            layer.after_returning,
                            [result];
                            capture = returning_capture
                        )
                    )
                )
                push!(body.args, result)
            end
            has_exit(layer) || return body
            exit_layouts = distinct_advice_values(
                ai -> ai.advice.layout,
                ([x for x in (layer.after_throwing, layer.after) if !isnothing(x)],),
                ai -> ai.advice isa AdviceWithArgs
            )
            capture = Dict(layout => gensym(prefix()) for layout in exit_layouts)
            capture_setup = Any[]
            for layout in exit_layouts
                values = Expr(:tuple, layout_info(layout)...)
                if layout == :mutable
                    # Building mutable metadata can fail; this layer's exit advice then
                    # observes the failure without argument information.
                    empty = Expr(:tuple, [nothing for _ in layout_info(layout)]...)
                    push!(capture_setup, Expr(:(=), capture[layout], empty))
                    pushfirst!(
                        body.args,
                        when(flag, Any[Expr(:(=), capture[layout], values)])...
                    )
                else
                    # A typed tuple of resolved values cannot fail and stays concrete.
                    push!(capture_setup, Expr(:(=), capture[layout], values))
                end
            end
            Expr(
                :block,
                (isempty(capture) ? Any[] : Any[Expr(:local, Base.values(capture)...)])...,
                capture_setup...,
                monitored(body, index, layer; capture, condition = flag)
            )
        end

        # Generators run in precedence order, matching generated-function Before.
        # Rewrite generators need the inner expression and run while layers are built.
        # Named field reads keep each advice typed; getfield with a loop Symbol was
        # inferred as Any because the layer also has an untyped guard field.
        generate_unless_rewrite(index, kind, ai) =
            isnothing(ai) || ai.advice isa AdviceRewrite || generate(index, kind, ai)
        function generate_layer(index, layer)
            generate_unless_rewrite(index, :before, layer.before)
            generate_unless_rewrite(index, :around, layer.around)
            generate_unless_rewrite(index, :after_returning, layer.after_returning)
            generate_unless_rewrite(index, :after_throwing, layer.after_throwing)
            generate_unless_rewrite(index, :after, layer.after)
            generate_unless_rewrite(index, :after_completion, layer.after_completion)
        end
        rejected =
            audit_generated_layers(aiset, layers, generate_layer, on_rejected_hit, hit_of)
        function retry_without_layers(rejected)
            kept = sizehint!(Int[], length(layers) - length(rejected))
            next_rejected = 1
            # The generation pass appends each rejected index once, in order.
            for i in eachindex(layers)
                if next_rejected <= length(rejected) && i == rejected[next_rejected]
                    next_rejected += 1
                else
                    push!(kept, i)
                end
            end
            # A position left without Advice keeps its original code as it is.
            isempty(kept) &&
                isempty(aiset.cflow_entries) &&
                return capture_reference(ex_unwrap(x), capture)
            reduced = without_layers(aiset, kept)
            root, numbers = get(origins, aiset, (aiset, collect(eachindex(layers))))
            origins[reduced] = (root, numbers[kept])
            seeds = Vector{Any}(undef, ADVICE_KIND_COUNT * length(kept))
            for (j, i) in enumerate(kept), k = 1:ADVICE_KIND_COUNT
                slot = ADVICE_KIND_COUNT * (i - 1) + k
                isassigned(generated_code, slot) &&
                    (seeds[ADVICE_KIND_COUNT*(j-1)+k] = generated_code[slot])
            end
            if !isnothing(framed_base) && !need_preresolveargs(reduced)
                # Native calls stay where Rewrite put them: Before/AST advice and
                # discarded or duplicated calls retain the surviving layers' semantics.
                native = ex_unwrap(x)
                native_seeds = similar(seeds)
                names = (call_frame_symbols(prefix())..., literal_power_symbol(prefix()))
                uses_frame = false
                for i in eachindex(seeds)
                    isassigned(seeds, i) || continue
                    native_seeds[i] = unframe_cached_calls(seeds[i], framed_base, native)
                    uses_frame |= cached_call_uses_frame(native_seeds[i], names)
                end
                # Mixed intact calls and extracted fragments must share one operand
                # evaluation. Keep the entire old frame when any fragment still needs it.
                uses_frame || (seeds = native_seeds)
            end
            seeded[reduced] = seeds
            haskey(frame_timings, aiset) && (frame_timings[reduced] = frame_timings[aiset])
            haskey(update_timings, aiset) &&
                (update_timings[reduced] = update_timings[aiset])
            haskey(execution_setups, aiset) &&
                (execution_setups[reduced] = execution_setups[aiset])
            return EmitAgain(Expr(:aj, reduced, x.args[2:end]...), prefix())
        end
        isnothing(rejected) || return retry_without_layers(rejected)
        core = base
        for index in reverse(eachindex(layers))
            core = try
                layer_expr(index, layers[index], core)
            catch err
                err isa AuditRejection || rethrow()
                on_rejected_hit(err.err, hit_of(aiset, index)...)
                return retry_without_layers([index])
            end
            # With a limit, each layer's code, both branches of a guarded Rewrite and
            # what it adds, is counted before the next layer runs its Rewrite generator.
            isnothing(max_nodes) || check_layer_size(core, aiset, index)
        end
        # Failures before the outermost layer is entered (call operands, precall
        # setup) reach every exit advice, inner layers first, without argument
        # information.
        function unresolved_monitors(body, entered)
            condition = Expr(:call, GlobalRef(Base, :!), entered)
            for index in reverse(eachindex(layers))
                layer = layers[index]
                # A guarded layer was never entered, so it does not observe these failures.
                layer.guard === true || continue
                has_exit(layer) &&
                    (body = monitored(body, index, layer; unresolved = true, condition))
                # Its AfterCompletion sees what this layer's exit advice leaves.
                has_completion(layer) && (
                    body = completion_monitor(
                        callback,
                        prefix,
                        body,
                        index,
                        layer;
                        entered
                    )
                )
            end
            body
        end
        scoped = aiset.cflow_propagated
        entries =
            isempty(scoped) ? aiset.cflow_entries : setdiff(aiset.cflow_entries, scoped)
        if !isempty(entries)
            # Entry state covers every layer at this position and is restored on any exit.
            # Keep this Task's table until finally, including across yields and recursion.
            counts = gensym(prefix())
            core = Expr(
                :block,
                Expr(
                    :local,
                    Expr(:(=), counts, Expr(:call, GlobalRef(@__MODULE__, :cflow_counts)))
                ),
                [
                    Expr(:call, GlobalRef(@__MODULE__, :cflow_enter!), counts, id) for
                    id in entries
                ]...,
                Expr(
                    :tryfinally,
                    core,
                    Expr(
                        :block,
                        [
                            Expr(:call, GlobalRef(@__MODULE__, :cflow_exit!), counts, id) for id in reverse(entries)
                        ]...
                    )
                )
            )
        end
        isempty(scoped) || (core = cflow_scoped_frame(core, scoped))
        exits = any(
            layer -> (has_exit(layer) || has_completion(layer)) && layer.guard === true,
            layers
        )
        if param isa JoinPointParamCallFunction && withargs
            # Native argument evaluation stays outside the closure, in caller scope.
            # The outer monitors handle only failures/control transfers before entry;
            # each layer keeps concretely typed exit information in the frame.
            if exits
                # Interned only where used.
                entered = Symbol(prefix(), "#entered")
                push!(init, Expr(:local, Expr(:(=), entered, false)))
                main = unresolved_monitors(
                    wrap_call_frame(
                        plan,
                        core,
                        prefix();
                        timing = frame_timings[aiset],
                        entered,
                        tuple_refs = typed_only
                    ),
                    entered
                )
            else
                main = wrap_call_frame(
                    plan,
                    core,
                    prefix();
                    timing = frame_timings[aiset],
                    tuple_refs = typed_only
                )
            end
            main = Expr(:block, precall..., main)
        elseif exits && !isempty(precall)
            entered = Symbol(prefix(), "#entered")
            push!(init, Expr(:local, Expr(:(=), entered, false)))
            main = unresolved_monitors(
                Expr(:block, precall..., Expr(:(=), entered, true), core),
                entered
            )
        else
            main = Expr(:block, precall..., core)
        end
        # Method declarations must precede advice and monitors in the method body.
        Expr(:block, lines..., declarations..., init..., entry..., main)
    end
    lowering_multi_for_postwalk!(prepared) do x
        capture = get(reference_captures, x, nothing)
        out = emit_with_retries(emit_node, x, capture)
        if haskey(capture_roots, x)
            root = capture_roots[x]
            out = Expr(:block, [Expr(:(=), slot, nothing) for slot in root.slots]..., out)
            captured_callees[out] = CapturedCallee(out, root.refs)
        end
        out
    end
end
