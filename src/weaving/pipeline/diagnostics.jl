export WeaveDiagnostic, JoinPointLocation, joinpoint_location

"""
    JoinPointLocation(position, file, line, attributes)

The location of a joinpoint in the input of `weave`. `position` is the tuple of child
indices in the preprocessed input AST, `file` and `line` come from the nearest line
information and are `nothing` when the input has none, and `attributes` lists the
attributes of the joinpoint's node type without duplicates, empty when the type has
none. It is the `location` of an occurrence returned by
`select_joinpoints`, an element of the `locations` of a [`WeaveDiagnostic`](@ref), and the
result of [`joinpoint_location`](@ref).
"""
struct JoinPointLocation
    position::Tuple
    file::Union{Nothing, String}
    line::Union{Nothing, Int}
    attributes::Vector{Symbol}
end

"""
One structured record of a weave. `backtrace` is the `catch_backtrace()` of a failed
Advice generator, taken where the generator call is caught, and `nothing` for other
records. `message_fallback` is `true` when `showerror` of the recorded exception threw,
so `message` (or its part naming that exception) is the fallback text naming its type.
The positional constructor of the first eight fields sets them to `nothing` and `false`.
"""
struct WeaveDiagnostic
    kind::Symbol
    aspect_index::Union{Nothing, Int}
    selected_count::Int
    applied_count::Int
    advices::Vector{Symbol}
    locations::Vector{JoinPointLocation}
    message::String
    exception::Any
    backtrace::Union{Nothing, Vector}
    message_fallback::Bool
end

WeaveDiagnostic(
    kind,
    aspect_index,
    selected_count,
    applied_count,
    advices,
    locations,
    message,
    exception
) = WeaveDiagnostic(
    kind,
    aspect_index,
    selected_count,
    applied_count,
    advices,
    locations,
    message,
    exception,
    nothing,
    false
)

"""
Diagnostics state of one weave. `last_error` is `nothing` until `record_issue!`
records an exception and then `Some(err)`, so a thrown `nothing` is distinguished
from no recorded exception.
"""
mutable struct DiagnosticContext
    records::Vector{WeaveDiagnostic}
    strict::Bool
    warn_skipped::Bool
    last_error::Union{Nothing, Some}
end

advice_names(advices) =
    Symbol[n for n in fieldnames(Advices) if !isnothing(getfield(advices, n))]

diagnostic_location(index, @nospecialize(position), type = nothing) =
    diagnostic_location_at(
        get(index.locations, position, (nothing, nothing)),
        position,
        type
    )

"""`diagnostic_location` for the selected occurrence `id`, read without a position search."""
occurrence_location(index, id::Int, @nospecialize(position), type) = diagnostic_location_at(
    occurrence_value(index.locations, id, position, (nothing, nothing)),
    position,
    type
)

function diagnostic_location_at(source, @nospecialize(position), type)
    file, line = source
    attrs =
        !isnothing(type) && hasproperty(type, :attributes) ? Symbol[type.attributes...] :
        Symbol[]
    JoinPointLocation(position, file, line, isempty(attrs) ? attrs : unique!(attrs))
end

"""
The `showerror` text of `err` for a diagnostic or result that keeps `err` itself. When
showing `err` throws, the text names its type instead, so the failure to show it does
not replace `err`. `InterruptException`, `OutOfMemoryError` and `StackOverflowError`
thrown while showing it propagate.
"""
diagnostic_message(err) = first(diagnostic_text(err))

"""`(diagnostic_message(err), fallback)`, where `fallback` tells whether `showerror` threw."""
function diagnostic_text(err)
    try
        (sprint(showerror, err), false)
    catch display_err
        is_fatal_exception(display_err) && rethrow()
        (
            "$(typeof(err)): the exception message could not be shown ($(typeof(display_err)) thrown by showerror)",
            true
        )
    end
end

"""
Record `err` as an issue of `kind`. `backtrace` is kept only by a failed generator's
record; `message_fallback` marks a message holding the fallback text of another
exception, as an unsupported record's located error does.
"""
function record_issue!(
    ctx,
    kind,
    err;
    aspect_index = nothing,
    advices = Symbol[],
    locations = JoinPointLocation[],
    backtrace = nothing,
    message_fallback = false
)
    message, fallback = diagnostic_text(err)
    push!(
        ctx.records,
        WeaveDiagnostic(
            kind,
            aspect_index,
            0,
            0,
            advices,
            locations,
            message,
            err,
            backtrace,
            fallback || message_fallback
        )
    )
    ctx.last_error = Some(err)
end

"""
Whether `err` is the exception that `record_issue!` recorded last. A weave records each
failure once: a step that records an exception throws that same object, and the handler
of `weave` records `:internal_error` only for an exception that no step recorded.
`formal/tla/WeavePipeline.tla` checks this protocol.
"""
function recorded_last(ctx::DiagnosticContext, err)
    recorded = ctx.last_error
    recorded isa Some && something(recorded) === err
end

"""
The layer number and Advice field of `aiset` whose Advice is `advice` with Pointcut `pc`
and parameter `param`, or `(nothing, nothing)`.
"""
function generator_layer(aiset, advice, pc, param)
    for (i, candidate) in enumerate(aiset.layers), field in ADVICE_KINDS

        ai = getfield(candidate, field)
        !isnothing(ai) &&
        ai.advice === advice &&
        ai.pointcut === pc &&
        ai.param === param || continue
        return i, field
    end
    nothing, nothing
end

# Task-local key under which `call_generator` keeps `(jp, locate)` while a generator of
# a weave runs; `locate()` computes the location on demand.
const GENERATOR_LOCATION_KEY = :AspectWeaver_generator_location

"""
    joinpoint_location(jp) -> Union{Nothing, JoinPointLocation}

The location of the site that the Advice generator currently running in `weave` is
generating for, as a [`JoinPointLocation`](@ref): `position` is the AST position of the
site in the AST that this `weave` selects on, that is, the AST after Introductions (the
`selection_input` of `preview_weave` with the same arguments), and `file` and `line` are
`nothing` when the input has no line information. It equals the `location` of
`select_joinpoints(input, pointcut).occurrences` on the original input only when no
Introduction changes the selection input; otherwise the two differ (see "Selection and
before-and-after comparison" in the debugging guide). Call it with the joinpoint `jp` the
generator received, from the generator itself (in the task that runs it); it is computed
only when called.

Returns `nothing` for a joinpoint built by hand, for a joinpoint that a generator kept
and uses after `weave` returned (the weave tables are not kept alive for it), when called
from another task, and for a generator run outside `weave`.
"""
function joinpoint_location(jp)
    entry = get(task_local_storage(), GENERATOR_LOCATION_KEY, nothing)
    isnothing(entry) && return nothing
    entry[1] === jp || return nothing
    entry[2]()
end

"""
Aspect and target of layer `layer` of `aiset` for a failed generator, read from the
`emit_sites` tables of `weaver`: `(; aspect_index, aspect_name, location)`, or
`nothing` when `aiset` is not in them. Layers and `position_aspects` are appended
together, so the layer number is the index into the position's Aspect numbers.
"""
function generator_site(tables, aspects, aiset, layer::Int)
    isnothing(tables) && return nothing
    positions = tables.reverse_positions[]
    if isnothing(positions)
        positions = IdDict{AdviceInfoSet, Tuple}()
        for (position, candidate) in tables.selected
            get!(positions, candidate, position)
        end
        tables.reverse_positions[] = positions
    end
    position = get(positions, aiset, nothing)
    isnothing(position) && return nothing
    indices = get(tables.position_aspects, position, Int[])
    aspect_index = layer <= length(indices) ? indices[layer] : nothing
    aspect_name =
        isnothing(aspect_index) || aspect_index > length(aspects) ? nothing :
        aspects[aspect_index].name
    location = diagnostic_location(tables.index, position)
    (; aspect_index, aspect_name, location)
end

"""
The `expect_matches` contract of `weave` checked against `aspects`: a vector of
`(aspect_index, name, range, shown)` in registration order, or `nothing` without a
contract. `expect` is a `Dict`, vector or tuple of `name => count` pairs; a count is a
nonnegative integer or a nonempty range of them. Unknown or repeated names and other
values throw an `ArgumentError`.
"""
expected_matches(::Nothing, aspects) = nothing

function expected_matches(expect, aspects)
    expect isa Union{AbstractDict, AbstractVector, Tuple} || throw(
        ArgumentError(
            "expect_matches requires a Dict, vector or tuple of Aspect name => count pairs, got $(repr(expect))"
        )
    )
    names = aspect_names(aspects)
    expectations = Tuple{Int, Symbol, UnitRange{Int}, String}[]
    for entry in expect
        entry isa Pair && entry.first isa Symbol || throw(
            ArgumentError(
                "expect_matches entries must be Aspect name => count pairs with a Symbol name, got $(repr(entry))"
            )
        )
        name, count = entry
        index = get(names, name, nothing)
        isnothing(index) && throw(ArgumentError(unknown_expected_name(name, names)))
        any(e -> e[2] === name, expectations) &&
            throw(ArgumentError("expect_matches names Aspect :$name twice"))
        valid =
            count isa Integer && !(count isa Bool) && count >= 0 ||
            count isa AbstractUnitRange{<:Integer} &&
            !(eltype(count) <: Bool) &&
            !isempty(count) &&
            first(count) >= 0
        valid || throw(
            ArgumentError(
                "expect_matches count for Aspect :$name must be a nonnegative integer or a nonempty range of them, got $(repr(count))"
            )
        )
        # A count beyond `typemax(Int)` cannot be reached by any selection.
        bound(x) = x > typemax(Int) ? typemax(Int) : Int(x)
        range =
            count isa Integer ? (bound(count):bound(count)) :
            bound(first(count)):bound(last(count))
        push!(expectations, (index, name, range, repr(count)))
    end
    sort!(expectations; by = first)
end

"""The message for an `expect_matches` name that no Aspect has. A bundle names its
Aspects `Owner.key` (or `Owner[instance].key`), so names ending in `.name` are
suggested."""
function unknown_expected_name(name::Symbol, names)
    message = "expect_matches names unknown Aspect name $(repr(name))"
    suffix = string(".", name)
    qualified = sort!([known for known in keys(names) if endswith(string(known), suffix)])
    isempty(qualified) && return message
    string(
        message,
        "; Aspects from an AspectBundle have qualified names, use ",
        join(map(repr, qualified), " or ")
    )
end

"""
Throw an `ArgumentError` naming each Aspect of `expectations` whose static selection
count in `counts` (by registration index) is outside its range, after recording it in
`context` as `:invalid_input`; the record names the Aspect when only one is outside.
"""
function check_expected_matches(context, expectations, counts::Vector{Int})
    violations = [e for e in expectations if !(counts[e[1]] in e[3])]
    isempty(violations) && return nothing
    message = join(
        (
            "Aspect :$name selected $(counts[i]) occurrences, expected $shown" for
            (i, name, _, shown) in violations
        ),
        "; "
    )
    err = ArgumentError("expect_matches not met: $message")
    isnothing(context) || record_issue!(
        context,
        :invalid_input,
        err;
        aspect_index = length(violations) == 1 ? first(only(violations)) : nothing
    )
    throw(err)
end

"""
The `max_output_nodes` limit of `weave` as an `Int`, or `nothing` without a limit. Any
positive integer other than a `Bool` is accepted; other values throw.
"""
function checked_max_output_nodes(limit)
    isnothing(limit) && return nothing
    limit isa Integer && !(limit isa Bool) && limit >= 1 || throw(
        ArgumentError(
            "max_output_nodes must be nothing or a positive integer, got $(repr(limit))"
        )
    )
    # A limit beyond `typemax(Int)` cannot be reached by any tree.
    limit > typemax(Int) ? typemax(Int) : Int(limit)
end

"""
The number of `Expr` occurrences in `ex`, or the first count above `limit`, where
counting stops. Each position counts, so an object at two positions counts twice.
Counting enters `Expr` arguments and `QuoteNode` values and skips `:line` metadata, which
a weave may remove. With `root_blocks = false`, the `:block` and `:toplevel` nodes at the
root of `ex` are not counted either, since a top-level statement is flattened through
them.
"""
function bounded_expr_count(ex, limit::Int; root_blocks::Bool = true)
    root_blocks || return root_args_count(ex, 0, limit)
    add_expr_count(ex, 0, limit)
end

# `n` plus the count of `x`, stopping above `limit`.
function add_expr_count(@nospecialize(x), n::Int, limit::Int)
    while x isa QuoteNode
        x = x.value
    end
    x isa Expr || return n
    x.head === :line && return n
    n += 1
    for a in x.args
        n > limit && return n
        a isa Union{Expr, QuoteNode} && (n = add_expr_count(a, n, limit))
    end
    n
end

# As `add_expr_count`, without the root `:block` and `:toplevel` nodes of `x`.
function root_args_count(@nospecialize(x), n::Int, limit::Int)
    Meta.isexpr(x, (:block, :toplevel)) || return add_expr_count(x, n, limit)
    for a in x.args
        n > limit && return n
        n = root_args_count(a, n, limit)
    end
    n
end

"""
Throw the `ArgumentError` of a code over `max_output_nodes`, after recording it in
`context` as `:output_limit` with `fields` (`aspect_index`, `advices`, `locations`).
`what` names the code and `counted` is the count where counting stopped.
"""
function output_limit!(context, limit::Int, counted::Int, what::AbstractString; fields...)
    err = ArgumentError(
        "max_output_nodes = $limit exceeded: $what has at least $counted Expr occurrences"
    )
    isnothing(context) || context(:output_limit, err; fields...)
    throw(err)
end

"""Check the whole woven `output` against `limit` (`nothing` without a limit)."""
function check_output_size(context, output, limit)
    isnothing(limit) && return nothing
    counted = bounded_expr_count(output, limit)
    counted > limit || return nothing
    output_limit!(
        (kind, err; fields...) -> record_issue!(context, kind, err; fields...),
        limit,
        counted,
        "the woven output"
    )
end

"""Index callback that records unsupported syntax in a weave's diagnostic context."""
struct ReportUnsupported
    context::DiagnosticContext
end

(report::ReportUnsupported)(err, location) = unsupported!(report.context, err, location)

function unsupported!(ctx, err, location; aspect_index = nothing, advices = Symbol[])
    source = isnothing(location.file) ? "unknown source" : location.file
    line = isnothing(location.line) ? "?" : string(location.line)
    text, message_fallback = diagnostic_text(err)
    located = ArgumentError(
        "Unsupported syntax at $source:$line, AST position $(location.position): $text"
    )
    record_issue!(
        ctx,
        :unsupported,
        located;
        aspect_index,
        advices,
        locations = [location],
        message_fallback
    )
    ctx.strict && throw(located)
    ctx.warn_skipped && @warn located.msg
    nothing
end

"""
Throw what `preresolve(param, original, true, prefix)` throws, without keeping its code.
Built-in reference and assignment joinpoints check the same forms without building
temporaries or code; emit resolves them again, so code is never carried over. Other
joinpoints, extensions included, run their `preresolve`.
"""
validate_withargs(param, original) =
    (preresolve(param, original, true, gensym(:validate)); nothing)

"""Whether `ex` is the pair call `a => b`."""
pair_call_syntax(ex) =
    ex_isexpr(ex, :call) && !isempty(ex_args(ex)) && ex_args(ex)[1] == :(=>)

"""
The first rejection of `advices` at the selected occurrence `id` (`type`, `param`, at
`position` with key `key`) that the selection and the Advice alone decide, and the
occurrence's dynamic guard: `(rejection, guard)`. `rejection` is an `ArgumentError` or
`nothing`; checks run in the weaver's order: broadcast operations with WithArgs or
Around, constructor `new` in a call frame, dynamic guards, then gotos crossing an exit
monitor. `guard_plan` is the Pointcut's `GuardPlan`, or `nothing` without dynamic
conditions; the guard is `true` for a broadcast rejection, which is decided first.
`news()` returns the `syntax_rejections` (keyword pairs, keyword-call field callees and
constructor `new` calls) and `jumps()` the `goto_label_pairs` of the input; each is
called only when a check needs it. The weaver runs `validate_selected`
afterwards; checks of generated code or of `call_scope` stay in the weaver and emit.
"""
function selection_rejection(
    type,
    param,
    key,
    position,
    advices,
    guard_plan,
    id,
    news,
    jumps
)
    if !isnothing(broadcast_kind(param.original_full_expr))
        contextual = advices_have_context(advices)
        if contextual || advices.around isa AdviceAround
            return (
                ArgumentError(
                    "Broadcast operations do not support WithArgs or Around; use ordinary Advice on the whole operation"
                ),
                true
            )
        end
    end
    guard = isnothing(guard_plan) ? true : dynamic_guard(guard_plan, id)
    # A keyword pair `:a => v` is syntax inside call parameters; wrapped, it is no
    # longer a keyword. The field callee of a keyword call is read after the
    # arguments; a wrapper would read it first.
    param isa JoinPointParamCallFunction &&
        pair_call_syntax(param.original_full_expr) &&
        key in news().keyword_pairs &&
        return (
            ArgumentError(
                "Advice on a keyword pair `=>` inside call parameters is unsupported; write the keyword as name=value (AST position $position)"
            ),
            guard
        )
    type isa ReferenceNode &&
        key in news().keyword_callees &&
        return (
            ArgumentError(
                "Advice on the field callee of a keyword call is unsupported: Julia reads the callee after the arguments; select the call instead (AST position $position)"
            ),
            guard
        )
    call_frame_advices(advices, guard !== true) &&
        param isa JoinPointParamCallFunction &&
        new_call_syntax(param.original_full_expr) &&
        key in news().news &&
        return (constructor_new_error(position), guard)
    param isa JoinPointParamExecutionFunction &&
        advices.around isa AdviceAround &&
        key in news().new_ancestors &&
        return (
            ArgumentError(
                "constructor new is unsupported in Around execution at AST position $position"
            ),
            guard
        )
    if guard !== true
        unsupported = dynamic_unsupported(type, param, advices, guard)
        isnothing(unsupported) || return (unsupported, guard)
    end
    (monitor_goto_crossing(jumps, position, advices), guard)
end

function validate_selected(
    type,
    param,
    advices,
    withargs_validations = nothing,
    position = nothing;
    hazards = nothing,
    generated_checks = nothing
)
    generated = validate_generated_selected(type, advices; construction = generated_checks)
    isnothing(generated) || return generated
    completion = validate_completion_selected(param, advices)
    isnothing(completion) || return completion
    if advices.around isa AdviceAround
        unsupported = validate_runtime_around(param; hazards)
        isnothing(unsupported) || return unsupported
    end
    if param isa JoinPointParamExecutionFunction
        unsupported = execution_return_type_unsupported(
            param;
            around = advices.around isa AdviceAround
        )
        isnothing(unsupported) || return unsupported
    end
    if param isa JoinPointParamObject
        validate_object_advices(param.jptype, advices)
    elseif param isa JoinPointParamOperation
        try
            validate_operation_advices(advices)
        catch err
            err isa ArgumentError || rethrow()
            return err
        end
    elseif param isa JoinPointParamDefaultArgument
        try
            validate_default_argument_advices(advices)
        catch err
            err isa ArgumentError || rethrow()
            return err
        end
    end
    # Around passes the arguments to the body's frame, so it needs their names as
    # WithArgs does.
    withargs = advices.around isa AdviceAround || advices_have_context(advices)
    if withargs
        original =
            param isa JoinPointParamExecutionFunction ? param.original_body_expr :
            param.original_full_expr
        original = original isa Expr ? original : Expr(:block, original)
        try
            # Built-in call/execution frames can reject only their call form or argument
            # names; emit builds the frame code.
            if param isa JoinPointParamCallFunction
                call_parts(original)
            elseif param isa JoinPointParamExecutionFunction
                execution_withargs_arguments(
                    name_execution_argument.(param.original_arg_exprs)
                )
            else
                if isnothing(withargs_validations) || !cacheable_withargs(param)
                    validate_withargs(param, original)
                else
                    cache_key = (PositionKey(position), typeof(param))
                    if !(cache_key in withargs_validations)
                        validate_withargs(param, original)
                        push!(withargs_validations, cache_key)
                    end
                end
            end
        catch err
            err isa ArgumentError || rethrow()
            return err
        end
    end
    nothing
end

"""
Why AfterCompletion cannot apply at a joinpoint `param`, or `nothing`: it reports the
state of ordinary call and execution layers only, and receives no argument information.
"""
function validate_completion_selected(param, advices)
    completion = advices.after_completion
    isnothing(completion) && return nothing
    completion isa AdviceNoArg ||
        return ArgumentError("AfterCompletion does not take argument information")
    ordinary =
        param isa JoinPointParamExecutionFunction ||
        param isa JoinPointParamCallFunction &&
        isnothing(broadcast_kind(param.original_full_expr))
    ordinary ||
        return ArgumentError("AfterCompletion supports only call and execution joinpoints")
    nothing
end

"""The `(:goto | :label, name)` that `ex` (`@goto`, `@label` or their expanded form) is."""
function goto_label(head, args)
    head in (:symbolicgoto, :symboliclabel) &&
        length(args) == 1 &&
        args[1] isa Symbol &&
        return (head == :symbolicgoto ? :goto : :label, args[1])
    (head == :macrocall && length(args) == 3 && args[3] isa Symbol) || return nothing
    name = args[1]
    if Meta.isexpr(name, :(.)) && length(name.args) == 2
        name = name.args[2] isa QuoteNode ? name.args[2].value : name.args[2]
    elseif name isa GlobalRef
        name = name.name
    end
    name === Symbol("@goto") ? (:goto, args[3]) :
    name === Symbol("@label") ? (:label, args[3]) : nothing
end

"""
The AST positions of each `@goto` and the `@label` it reaches in the same function
body, as `(goto, label, name)`. Functions, generators, macros and modules have their own
labels; quoted code contributes only the interpolations it evaluates.
"""
function goto_label_pairs(st)
    pairs = Tuple{Tuple, Tuple, Symbol}[]
    new_frame() = (Dict{Symbol, Tuple}(), Tuple{Symbol, Tuple}[])
    function visit_children(args, position, frame)
        for (i, arg) in enumerate(args)
            visit(arg, (position..., i), frame)
        end
    end
    function visit_quoted(ex, position, frame, depth)
        ex isa Expr || return
        head, args = ex_parse(ex)
        head == :inert && return
        level = head == :quote ? depth + 1 : head == :$ ? depth - 1 : depth
        for (i, arg) in enumerate(args)
            at = (position..., i)
            level == 0 ? visit(arg, at, frame) : visit_quoted(arg, at, frame, level)
        end
    end
    function visit_iterator(ex, position, frame)
        if ex_head(ex) === :filter
            args = ex_args(ex)
            predicate = new_frame()
            visit(args[1], (position..., 1), predicate)
            resolve(predicate)
            for i = 2:length(args)
                visit_iterator(args[i], (position..., i), frame)
            end
        elseif ex_head(ex) === :(=)
            visit(ex_args(ex)[2], (position..., 2), frame)
        else
            visit(ex, position, frame)
        end
    end
    function visit_signature(ex, position, defaults, body)
        head = ex_head(ex)
        if head === :where || (head === :(::) && length(ex_args(ex)) == 2)
            args = ex_args(ex)
            visit_signature(args[1], (position..., 1), defaults, body)
            for i = 2:length(args)
                visit(args[i], (position..., i), head === :where ? defaults : body)
            end
        else
            visit(ex, position, defaults)
        end
    end
    function visit(ex, position, frame)
        ex isa Expr || return
        head, args = ex_parse(ex)
        head == :inert && return
        head == :quote && return visit_quoted(ex, position, frame, 0)
        jump = goto_label(head, args)
        if !isnothing(jump)
            kind, name = jump
            kind == :goto ? push!(frame[2], (name, position)) :
            get!(frame[1], name, position)
            return
        end
        if head === :generator
            inner = new_frame()
            visit(args[1], (position..., 1), inner)
            resolve(inner)
            for i = 2:length(args)
                visit_iterator(args[i], (position..., i), frame)
            end
        elseif head in (:function, :(->)) ||
               (head == :(=) && !isempty(args) && has_function_head(args[1]))
            # Julia evaluates default values in the wrapper methods it lowers from the
            # signature, and the body and return type in the method holding the body.
            inner, defaults = new_frame(), new_frame()
            visit_signature(args[1], (position..., 1), defaults, inner)
            for i = 2:length(args)
                visit(args[i], (position..., i), inner)
            end
            resolve(inner)
            resolve(defaults)
        elseif head in (:macro, :module)
            inner = new_frame()
            visit_children(args, position, inner)
            resolve(inner)
        else
            visit_children(args, position, frame)
        end
    end
    function resolve(frame)
        labels, gotos = frame
        for (name, at) in gotos
            haskey(labels, name) && push!(pairs, (at, labels[name], name))
        end
    end
    root = new_frame()
    visit(st, (), root)
    resolve(root)
    pairs
end

position_within(region, position) =
    length(position) >= length(region) &&
    all(i -> position[i] == region[i], eachindex(region))

"""
Why a goto crosses the monitor that exit advice adds at `region`, or `nothing`. `pairs()`
returns the `goto_label_pairs` of the woven input; it is called only for exit advice.

After and AfterCompletion run in a `finally` that a goto out of the joinpoint skips, and
a goto into the joinpoint would enter the handler of After, AfterThrowing or
AfterCompletion, which lowering rejects. A goto out of an AfterThrowing catch leaves it
as native code does.
"""
function monitor_goto_crossing(pairs, region, advices)
    completion = !isnothing(advices.after_completion)
    after = !isnothing(advices.after) || completion
    after || !isnothing(advices.after_throwing) || return nothing
    for (goto, label, name) in pairs()
        leaving, into = position_within(region, goto), position_within(region, label)
        leaving == into && continue
        into || after || continue
        direction = into ? "into" : "out of"
        monitor =
            !isnothing(advices.after) ? "After" :
            completion ? "AfterCompletion" : "AfterThrowing"
        return ArgumentError(
            "@goto $name at AST position $goto jumps $direction the $monitor monitor of this joinpoint " *
            "to @label $name at AST position $label; keep the goto and its label both inside or both outside the joinpoint"
        )
    end
    nothing
end

cacheable_withargs(param) =
    param isa Union{
        JoinPointParamReference,
        JoinPointParamAssignment,
        JoinPointParamReferenceAssignment
    }
