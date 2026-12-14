export AspectSelection,
    OccurrencePlan,
    CFlowEntryPlan,
    IntroductionConstructorPlan,
    WeavePreview,
    PreviewFailure,
    preview_weave,
    try_preview_weave,
    summarize_diagnostics,
    render_preview,
    SelectionOverlapMember,
    SelectionOverlapRow,
    selection_overlap_report

using ..Weaving:
    aspect_vector,
    selected_occurrence_value,
    CFlowBelow,
    aspects_read_zero_index,
    aspects_select_operations,
    aspects_select_default_arguments,
    introduction_key_string,
    introduction_method_signature
import ..Weaving:
    observe_hit,
    observe_cflow_entry,
    observe_generated_rejection,
    observe_introduction_constructor

"""Occurrences selected statically for one aspect. `guarded` lists occurrence IDs
whose advice runs only when the aspect's dynamic conditions hold at run time."""
struct AspectSelection
    aspect_index::Int
    registration_index::Int
    occurrences::Vector{JoinPointOccurrence}
    guarded::Vector{Int}
end

"""What the weave does with one occurrence selected for one aspect. `status` is
`:planned` when the aspect's Advice is placed there; `:skipped_unsupported` when the
occurrence cannot take that Advice; `:skipped_inactive` when an aspect without Advice
leaves a position whose syntax a macro or generator requires; `:skipped_generated`
when Advice at that `@generated` function was rejected, so the function takes no
Advice. `diagnostic` is the index in `preview.diagnostics` of the record explaining a
skip, or `nothing`. Per aspect, the `:planned` entries number its `applied_count`."""
struct OccurrencePlan
    aspect_index::Int
    registration_index::Int
    occurrence_id::Int
    status::Symbol
    diagnostic::Union{Nothing, Int}
end

"""One entry instrumentation of a `CFlow` or `CFlowBelow` condition of an aspect.
`condition` is `:CFlow` or `:CFlowBelow`; `propagate_tasks` is the condition's
setting; `entry` is the entry occurrence with its location. `status` is `:applied`
or `:rejected`; `diagnostic` is the index in `preview.diagnostics` of the record
giving the rejection reason, or `nothing`."""
struct CFlowEntryPlan
    aspect_index::Int
    registration_index::Int
    condition::Symbol
    propagate_tasks::Bool
    entry::JoinPointOccurrence
    status::Symbol
    diagnostic::Union{Nothing, Int}
end

"""One constructor that the introductions of a weave place beside a selected struct,
after their checks passed. `target` is the module path and name of the struct.
`registration_index` is the position of the `Introduction` in `introductions`; for an
original-arity constructor it is the first registration that introduced a field.
`kind` is `:original_arity` for a constructor with the original field count that fills
the introduced defaults, or `:introduced` for a constructor a generator returned.
`signature` is the signature syntax, with source field types for an original-arity
constructor. `calls` is the constructor call an original-arity constructor makes with
every field, or `nothing`. `keys` are the syntactic keys compared for collisions, one
per created method. `guarded` is `true` when the emitted definition is evaluated after
the struct, with types read from it. `status` is `:planned`; `:planned_unchecked` when
the signature syntax has no key, so the constructor is emitted unchecked;
or `:omitted_source` when a source method with the same key had replaced the
automatic constructor, so it is not emitted."""
struct IntroductionConstructorPlan
    registration_index::Int
    target::Tuple{Vararg{Symbol}}
    kind::Symbol
    signature::Any
    calls::Union{Nothing, Expr}
    keys::Vector{String}
    guarded::Bool
    status::Symbol
end

"""Stored result of one real weave. `rawinput` is the caller's syntax; `before` is
normalized before introductions; `selection_input` is after introductions, before
advice. Generators run during preview, with their normal side effects; program
bodies are not evaluated. Includes are read and @attr expanded as in `weave`.
`changed` ignores line metadata. Counts sum per-aspect occurrences, not distinct sites.
`plans` lists an `OccurrencePlan` for each selected occurrence of each aspect, in
weave order; `cflow_entries` lists every `CFlowEntryPlan`;
`introduction_constructors` lists an `IntroductionConstructorPlan` for each
constructor the introductions plan, in the order they are placed.

`detail=:full` fills every field. `detail=:generated` stores only `after`,
`diagnostics` and `summary`; `detail=:summary` stores only `diagnostics` and a
`summary` that also lists per-aspect counts in `summary.aspects`. Fields a mode does
not store are `nothing` and are never computed. The type parameters record which
fields are stored, so field types stay concrete for each mode.
"""
struct WeavePreview{
    I <: Union{Nothing, Expr},
    O <: Union{Nothing, Expr},
    S <: Union{Nothing, Vector{AspectSelection}},
    C <: Union{Nothing, Bool}
}
    rawinput::I
    before::I
    selection_input::I
    after::O
    selections::S
    diagnostics::Vector{WeaveDiagnostic}
    summary::NamedTuple
    changed::C
    plans::Union{Nothing, Vector{OccurrencePlan}}
    cflow_entries::Union{Nothing, Vector{CFlowEntryPlan}}
    introduction_constructors::Union{Nothing, Vector{IntroductionConstructorPlan}}
end

const PREVIEW_DETAILS = (:full, :generated, :summary)

"""What `try_preview_weave` returns when the preview it runs throws. `stage` is the
step that failed: `:input` while the arguments are checked, `:preprocess` while the
input is normalized and includes are read, `:introduction` while introductions run,
`:selection` when the selection of an aspect's Pointcut fails, and `:weave` for other
failures after the selection input exists, while Advice is placed and generated and
code is emitted. `exception` is the exception `preview_weave` throws, and `backtrace`
its `catch_backtrace()`.

`diagnostics` holds the records the preview made until the failure, as
`WeavePreview.diagnostics` does. For `detail=:full`, `rawinput` is the
caller's syntax; `before` the normalized AST, or `nothing` when preprocessing did not
finish; `selection_input` the AST after introductions, or `nothing` when introductions
did not finish. `selections`, `plans`, `cflow_entries` and `introduction_constructors`
are what was recorded when the failure occurred, as in `WeavePreview`, without the
withdrawals a finished weave applies afterwards. For a failure before the preview
starts weaving, such as an unknown `detail` or keyword, every field after
`backtrace` is `nothing` and `diagnostics` is empty. Other detail levels store only `stage`, `exception`, `backtrace` and
`diagnostics`; their other fields are `nothing`.
"""
struct PreviewFailure
    stage::Symbol
    exception::Any
    backtrace::Vector
    rawinput::Union{Nothing, Expr}
    before::Union{Nothing, Expr}
    selection_input::Union{Nothing, Expr}
    selections::Union{Nothing, Vector{AspectSelection}}
    plans::Union{Nothing, Vector{OccurrencePlan}}
    cflow_entries::Union{Nothing, Vector{CFlowEntryPlan}}
    introduction_constructors::Union{Nothing, Vector{IntroductionConstructorPlan}}
    diagnostics::Vector{WeaveDiagnostic}
end

"""What a preview run by `try_preview_weave` reached before it failed; filled only
when the weave throws. `stage` is the last step it reached."""
mutable struct PreviewProgress
    stage::Symbol
    records::Vector{WeaveDiagnostic}
    rawinput::Union{Nothing, Expr}
    before::Union{Nothing, Expr}
    selection_input::Union{Nothing, Expr}
    observer::Any
end

PreviewProgress() =
    PreviewProgress(:input, WeaveDiagnostic[], nothing, nothing, nothing, nothing)

"""
The stages a preview reaches, in order: `:input` (arguments checked before the weave),
`:preprocess` (the weave started), `:introduction` (after the observer's `before`),
`:selection` (after `input`) and `:weave` (after `emit`). A stage only moves forward,
through `advance_stage`; `failure_stage` refines the stage of a failure by the record of
the failure itself. `formal/tla/WeavePipeline.tla` checks this protocol.
"""
const PREVIEW_STAGES = (:input, :preprocess, :introduction, :selection, :weave)

function advance_stage(stage::Symbol, next::Symbol)
    findfirst(==(next), PREVIEW_STAGES) > findfirst(==(stage), PREVIEW_STAGES) ||
        throw(ArgumentError("preview stage cannot move from $stage to $next"))
    next
end

# Before emit, the record of the failure itself distinguishes a failed input check from
# a failed preprocessing step, and a selection or match count that the input fails from
# Advice that cannot be placed. Whatever fails from emit on is at `:weave` already.
function failure_stage(progress::PreviewProgress, err)
    record = findlast(r -> r.exception === err, progress.records)
    invalid = !isnothing(record) && progress.records[record].kind === :invalid_input
    if progress.stage === :preprocess
        invalid ? :input : :preprocess
    elseif progress.stage === :selection
        invalid ? :selection : :weave
    else
        progress.stage
    end
end

function PreviewFailure(progress::PreviewProgress, err, backtrace)
    observer = progress.observer
    pick(f) = isnothing(observer) ? nothing : f(observer)
    PreviewFailure(
        failure_stage(progress, err),
        err,
        backtrace,
        progress.rawinput,
        progress.before,
        progress.selection_input,
        pick(o -> o.selections),
        pick(o -> o.plans),
        pick(o -> o.entries),
        pick(o -> o.constructors),
        progress.records
    )
end

"""
    try_preview_weave(args...; kwargs...)

Run `preview_weave(args...; kwargs...)` and return its `WeavePreview`. When that
preview throws, return a `PreviewFailure` with the failed stage, the exception and
what was recorded until then instead of throwing. An `InterruptException` is still
thrown. Every `preview_weave` method and keyword is accepted, with the same effects,
the `diagnostics` keyword vector included.
"""
function try_preview_weave(args...; kwargs...)
    progress = PreviewProgress()
    try
        preview_weave(args...; kwargs..., _progress = progress)
    catch err
        err isa InterruptException && rethrow()
        PreviewFailure(progress, err, catch_backtrace())
    end
end

function Base.show(io::IO, ::MIME"text/plain", failure::PreviewFailure)
    println(io, "Preview failed at stage ", failure.stage, ": ", typeof(failure.exception))
    println(io, diagnostic_message(failure.exception))
    issues = count(r -> !(r.kind in (:matched, :no_match)), failure.diagnostics)
    print(io, "diagnostics=", length(failure.diagnostics), ", issues=", issues)
    isnothing(failure.selections) || print(io, ", selections=", length(failure.selections))
    println(io)
end

check_detail(detail) =
    detail in PREVIEW_DETAILS ||
    throw(ArgumentError("detail must be :full, :generated or :summary"))

preview_detail(::WeavePreview{Expr}) = :full
preview_detail(::WeavePreview{Nothing, Expr}) = :generated
preview_detail(::WeavePreview{Nothing, Nothing}) = :summary

const EMPTY_DIAGNOSTIC_COUNTS = (selected_count = 0, applied_count = 0, issue_count = 0)

diagnostic_counts(record) =
    record.kind in (:matched, :no_match) ?
    (; record.selected_count, record.applied_count, issue_count = 0) :
    (selected_count = 0, applied_count = 0, issue_count = 1)

add_diagnostic_counts(a, b) = (
    selected_count = a.selected_count + b.selected_count,
    applied_count = a.applied_count + b.applied_count,
    issue_count = a.issue_count + b.issue_count
)

function diagnostic_aspect_counts(records)
    counts = Dict{Int, typeof(EMPTY_DIAGNOSTIC_COUNTS)}()
    for record in records
        i = record.aspect_index
        isnothing(i) && continue
        counts[i] = add_diagnostic_counts(
            get(counts, i, EMPTY_DIAGNOSTIC_COUNTS),
            diagnostic_counts(record)
        )
    end
    counts
end

"""Summarize only matched/no-match records as selected/applied totals. Issue records
are counted separately and never add their locations to occurrence totals.
"""
function summarize_diagnostics(records::AbstractVector{WeaveDiagnostic})
    kinds = Dict{Symbol, Int}()
    counts = EMPTY_DIAGNOSTIC_COUNTS
    for record in records
        kinds[record.kind] = get(kinds, record.kind, 0) + 1
        counts = add_diagnostic_counts(counts, diagnostic_counts(record))
    end
    (; counts..., kinds)
end

# Records without an aspect index count only toward the overall totals.
function aspect_summary(records, registrations)
    counts = diagnostic_aspect_counts(records)
    aspects = [
        (;
            aspect_index = i,
            registration_index = registrations[i],
            get(counts, i, EMPTY_DIAGNOSTIC_COUNTS)...
        ) for i in eachindex(registrations)
    ]
    (; summarize_diagnostics(records)..., aspects)
end

# Display copy only: `copy(::Expr)` duplicates the nested Expr nodes and keeps every other
# value, such as a Module a generator inserted, so line removal edits only the copy.
# Without `linenumbers`, line numbers are removed, and the top-level ones too.
function copy_for_display(ex, linenumbers::Bool = false)
    shown = copy(ex)
    linenumbers && return shown
    Base.remove_linenums!(shown)
    filter!(arg -> !(arg isa LineNumberNode), shown.args)
    shown
end

# Values other than Expr and QuoteNode are equal when they have the same type and are
# isequal, on every Julia version: 1 and 1.0 differ, and a copied array equals its source.
# Expressions inside a QuoteNode are compared with all their line metadata.
function inspection_arg_equal(x, y)
    if x isa Expr && y isa Expr
        x.head === y.head && length(x.args) == length(y.args) || return false
        return all(i -> inspection_arg_equal(x.args[i], y.args[i]), eachindex(x.args))
    end
    x isa QuoteNode && y isa QuoteNode && return inspection_arg_equal(x.value, y.value)
    typeof(x) === typeof(y) && isequal(x, y)
end

"""Compare `copy_for_display(a)` and `(b)` without copying; values use `inspection_arg_equal`."""
function isequal_without_lines(a::Expr, b::Expr; top = true)
    a.head === b.head || return false
    block = a.head === :block || a.head === :quote
    # Base.remove_linenums! filters block/quote metadata; preview also drops top lines.
    skip(x) = x isa LineNumberNode && (block || top) || block && Meta.isexpr(x, :line)
    i = j = 1
    while true
        while i <= length(a.args) && skip(a.args[i])
            i += 1
        end
        while j <= length(b.args) && skip(b.args[j])
            j += 1
        end
        (i > length(a.args) || j > length(b.args)) &&
            return i > length(a.args) && j > length(b.args)
        x, y = a.args[i], b.args[j]
        same =
            x isa Expr && y isa Expr ? isequal_without_lines(x, y; top = false) :
            inspection_arg_equal(x, y)
        same || return false
        i += 1
        j += 1
    end
end

# Constant propagation of `detail` lets a constant mode, the default :full included,
# infer one concrete WeavePreview type.
Base.@constprop :aggressive function preview_weave(
    ex::Expr,
    aspects::AbstractVector{Aspect} = Aspect[];
    config::AspConfig = AspConfig(),
    dir::AbstractString = pwd(),
    sym_prefix::Symbol = gensym(:aspect),
    strict::Bool = config.strict,
    diagnostics::Union{Nothing, Vector{WeaveDiagnostic}} = nothing,
    precedence = Pair{Symbol, Symbol}[],
    introductions = Introduction[],
    preserve_source::Bool = false,
    call_scope::Symbol = :fragment,
    expect_matches = nothing,
    max_output_nodes = nothing,
    detail::Symbol = :full,
    _progress::Union{Nothing, PreviewProgress} = nothing
)
    check_detail(detail)
    preview_weave_impl(
        ex,
        aspect_vector(aspects),
        collect(1:length(aspects)),
        Val(detail);
        config,
        dir,
        sym_prefix,
        strict,
        diagnostics,
        precedence,
        introductions,
        preserve_source,
        call_scope,
        expect_matches,
        max_output_nodes,
        _progress
    )
end

"""Records the selections, occurrence outcomes, control-flow entries and introduction
constructors of one weave.
Positions of plans and entries, and of planned `@generated` functions, are kept to
find what a rejected `@generated` function withdraws."""
struct PreviewObserver
    registrations::Vector{Int}
    selections::Vector{AspectSelection}
    plans::Vector{OccurrencePlan}
    plans_at::Dict{Tuple, Vector{Int}}
    entries::Vector{CFlowEntryPlan}
    entries_at::Dict{Tuple, Vector{Int}}
    generated::Set{Tuple}
    constructors::Vector{IntroductionConstructorPlan}
    occurrences::SharedOccurrences
end

PreviewObserver(registrations) = PreviewObserver(
    registrations,
    AspectSelection[],
    OccurrencePlan[],
    Dict{Tuple, Vector{Int}}(),
    CFlowEntryPlan[],
    Dict{Tuple, Vector{Int}}(),
    Set{Tuple}(),
    IntroductionConstructorPlan[],
    SharedOccurrences()
)

function (o::PreviewObserver)(index, i, nodes, guarded)
    # A single Aspect has no repeated selection; CFlow entries can still use the cache.
    occurrences =
        length(o.registrations) > 1 ? inspection_occurrences(index, nodes, o.occurrences) :
        inspection_occurrences(index, nodes)
    push!(o.selections, AspectSelection(i, o.registrations[i], occurrences, guarded))
end

function observe_hit(o::PreviewObserver, i, ajid, position, type, status, record)
    push!(o.plans, OccurrencePlan(i, o.registrations[i], ajid, status, record))
    push!(get!(Vector{Int}, o.plans_at, position), length(o.plans))
    status === :planned &&
        type isa FunctionDefinitionNode &&
        !isnothing(type.generated) &&
        push!(o.generated, position)
    nothing
end

function observe_cflow_entry(o::PreviewObserver, index, i, condition, entry, record)
    position, _ = selected_occurrence_value(index, entry)
    plan = CFlowEntryPlan(
        i,
        o.registrations[i],
        condition isa CFlowBelow ? :CFlowBelow : :CFlow,
        condition.propagate_tasks,
        only(inspection_occurrences(index, [entry], o.occurrences)),
        isnothing(record) ? :applied : :rejected,
        record
    )
    push!(o.entries, plan)
    push!(get!(Vector{Int}, o.entries_at, position), length(o.entries))
    nothing
end

function observe_introduction_constructor(
    o::PreviewObserver,
    registration,
    modulepath,
    name,
    kind,
    method,
    keys,
    calls,
    guarded,
    status
)
    push!(
        o.constructors,
        IntroductionConstructorPlan(
            registration,
            (modulepath..., name),
            kind,
            introduction_method_signature(method),
            isnothing(calls) ? nothing : copy(calls),
            String[introduction_key_string(key) for key in keys],
            guarded,
            status
        )
    )
    nothing
end

with_outcome(p::OccurrencePlan, status, record) =
    OccurrencePlan(p.aspect_index, p.registration_index, p.occurrence_id, status, record)
with_outcome(p::CFlowEntryPlan, status, record) = CFlowEntryPlan(
    p.aspect_index,
    p.registration_index,
    p.condition,
    p.propagate_tasks,
    p.entry,
    status,
    record
)

# The weave drops all Advice and entries at a rejected generated function; the
# rejection's own record explains them.
function observe_generated_rejection(o::PreviewObserver, position)
    record = nothing
    for i in get(o.plans_at, position, ())
        o.plans[i].status === :skipped_unsupported || continue
        record = o.plans[i].diagnostic
        break
    end
    withdraw!(o, position, record)
end

"""
Status changes of observed plans, as `(status, event) => status`. An `OccurrencePlan` is
observed `:planned`, `:skipped_inactive` or `:skipped_unsupported`, and a `CFlowEntryPlan`
`:applied` or `:rejected`. Event `:generated` is the drop of a rejected `@generated`
function; event `:unsupported` is the rejection of one Aspect's hit while code is emitted.
A status without a change for an event stays, so every status except `:planned` and
`:applied` is final.
"""
const PLAN_TRANSITIONS = (
    (:planned, :generated) => :skipped_generated,
    (:planned, :unsupported) => :skipped_unsupported,
    (:applied, :generated) => :rejected
)

"""The status that `event` gives a plan in `status`, or `nothing` when it stays."""
function plan_transition(status::Symbol, event::Symbol)
    for ((from, on), to) in PLAN_TRANSITIONS
        from === status && on === event && return to
    end
    nothing
end

function withdraw!(o::PreviewObserver, position, record)
    for i in get(o.plans_at, position, ())
        next = plan_transition(o.plans[i].status, :generated)
        isnothing(next) || (o.plans[i] = with_outcome(o.plans[i], next, record))
    end
    for i in get(o.entries_at, position, ())
        next = plan_transition(o.entries[i].status, :generated)
        isnothing(next) || (o.entries[i] = with_outcome(o.entries[i], next, record))
    end
    nothing
end

# Generated Advice is rejected again while code is emitted, after the weaver has
# recorded every aspect. A record without an aspect locates a planned `@generated`
# function; a record with one locates a hit of that aspect, which only it rejects.
function withdraw_emitted!(o::PreviewObserver, records)
    last = findlast(record -> record.kind in (:matched, :no_match), records)
    isnothing(last) && return
    for j = (last+1):lastindex(records)
        record = records[j]
        record.kind === :unsupported && length(record.locations) == 1 || continue
        position = only(record.locations).position
        i = record.aspect_index
        if isnothing(i)
            position in o.generated && withdraw!(o, position, j)
        else
            reject_planned!(o, i, position, j)
        end
    end
end

function reject_planned!(o::PreviewObserver, aspect_index, position, record)
    for i in get(o.plans_at, position, ())
        plan = o.plans[i]
        plan.aspect_index == aspect_index || continue
        next = plan_transition(plan.status, :unsupported)
        isnothing(next) || (o.plans[i] = with_outcome(plan, next, record))
    end
    nothing
end

function preview_weave_impl(
    ex,
    aspects,
    registrations,
    ::Val{:full};
    # Typed as in `weave`, which receives only the private records, so a wrong value
    # throws the same keyword error before the weave.
    diagnostics::Union{Nothing, Vector{WeaveDiagnostic}} = nothing,
    _initial_records = WeaveDiagnostic[],
    _progress::Union{Nothing, PreviewProgress} = nothing,
    kwargs...
)
    rawinput = copy_for_result(ex)
    before = Ref{Expr}()
    input = Ref{Expr}()
    records = deepcopy(_initial_records)
    selection = PreviewObserver(registrations)
    # Each step is reached once its copy is kept.
    stage = Ref(:preprocess)
    observer = (
        before = original -> begin
            before[] = sanitized_copy(Expr(:toplevel, original...))
            stage[] = advance_stage(stage[], :introduction)
        end,
        input = ast -> begin
            input[] = copy_for_result(ast)
            stage[] = advance_stage(stage[], :selection)
        end,
        selection,
        emit = () -> (stage[] = advance_stage(stage[], :weave))
    )
    after = try
        weave(ex, aspects; diagnostics = records, _inspection = observer, kwargs...)
    catch
        if !isnothing(_progress)
            _progress.stage = stage[]
            _progress.records = records
            _progress.rawinput = rawinput
            _progress.before = isassigned(before) ? before[] : nothing
            _progress.selection_input = isassigned(input) ? input[] : nothing
            _progress.observer = selection
        end
        rethrow()
    finally
        isnothing(diagnostics) || append!(diagnostics, records)
    end
    withdraw_emitted!(selection, records)
    WeavePreview(
        rawinput,
        before[],
        input[],
        after,
        selection.selections,
        records,
        summarize_diagnostics(records),
        !isequal_without_lines(before[], after),
        selection.plans,
        selection.entries,
        selection.constructors
    )
end

# Without an observer, weave selects exactly as it does for `weave` itself; the copies
# and occurrence records that only `:full` stores are never made.
function preview_weave_impl(
    ex,
    aspects,
    registrations,
    ::Val{detail};
    diagnostics::Union{Nothing, Vector{WeaveDiagnostic}} = nothing,
    _initial_records = WeaveDiagnostic[],
    _progress::Union{Nothing, PreviewProgress} = nothing,
    kwargs...
) where {detail}
    records = deepcopy(_initial_records)
    after = try
        if isnothing(_progress)
            weave(ex, aspects; diagnostics = records, kwargs...)
        else
            # Only the steps reached are noted: no copies, and no selection observer,
            # so selection runs as without one.
            stage = Ref(:preprocess)
            steps = (
                before = _ -> (stage[] = advance_stage(stage[], :introduction)),
                input = _ -> (stage[] = advance_stage(stage[], :selection)),
                selection = nothing,
                emit = () -> (stage[] = advance_stage(stage[], :weave))
            )
            try
                weave(ex, aspects; diagnostics = records, _inspection = steps, kwargs...)
            catch
                _progress.stage = stage[]
                _progress.records = records
                rethrow()
            end
        end
    finally
        isnothing(diagnostics) || append!(diagnostics, records)
    end
    if detail === :generated
        WeavePreview(
            nothing,
            nothing,
            nothing,
            after,
            nothing,
            records,
            summarize_diagnostics(records),
            nothing,
            nothing,
            nothing,
            nothing
        )
    else
        WeavePreview(
            nothing,
            nothing,
            nothing,
            nothing,
            nothing,
            records,
            aspect_summary(records, registrations),
            nothing,
            nothing,
            nothing,
            nothing
        )
    end
end

# Public snapshots may have mutated vectors; only private snapshots reuse their order.
for (name, order) in ((:preview_weave, :nothing), (:preview_owned, :(snapshot.order)))
    @eval begin
        Base.@constprop :aggressive function $name(
            ex::Expr,
            snapshot::AspectConfiguration;
            dir::AbstractString = pwd(),
            strict::Bool = snapshot.config.strict,
            diagnostics = nothing,
            preserve_source::Bool = false,
            call_scope::Symbol = :fragment,
            expect_matches = nothing,
            max_output_nodes = nothing,
            detail::Symbol = :full,
            _progress::Union{Nothing, PreviewProgress} = nothing
        )
            check_detail(detail)
            preview_snapshot(
                ex,
                snapshot,
                $order,
                Val(detail),
                dir,
                strict,
                diagnostics,
                preserve_source,
                call_scope,
                expect_matches,
                max_output_nodes,
                _progress
            )
        end
    end
end

@doc """
    preview_weave(ex::Expr, snapshot::AspectConfiguration; dir, strict, diagnostics,
                  preserve_source, call_scope, expect_matches, max_output_nodes, detail)

Preview `ex` as `preview_weave(ex, snapshot.aspects; ...)` with the snapshot's
`config`, `sym_prefix`, `precedence` and `introductions`. The snapshot is validated
again, and `strict` defaults to `snapshot.config.strict`. `detail` is `:full`,
`:generated` or `:summary`.

`expect_matches` and `max_output_nodes` check the same contracts as
`weave(ex, ::AspectConfiguration)`: the static selection counts of the snapshot's named
Aspects, checked before any Advice generator runs, and the limit on the `Expr`
occurrences of the woven code. Outside them, the preview throws an `ArgumentError`.
""" preview_weave(::Expr, ::AspectConfiguration)

# The keywords of `weave(ex, ::AspectConfiguration)`, which this preview also takes.
using ..Weaving: SNAPSHOT_WEAVE_KEYWORDS

@doc """Preview with a snapshot the caller built in this call and never exposed, reusing
its validated `order`. Keywords match `preview_weave(ex, ::AspectConfiguration)`.""" preview_owned(
    ::Expr,
    ::AspectConfiguration
)

function preview_snapshot(
    ex,
    snapshot::AspectConfiguration,
    order,
    detail::Val,
    dir,
    strict,
    diagnostics,
    preserve_source,
    call_scope,
    expect_matches = nothing,
    max_output_nodes = nothing,
    progress = nothing
)
    preview_weave_impl(
        ex,
        snapshot.aspects,
        snapshot.registration_indices,
        detail;
        config = snapshot.config,
        sym_prefix = snapshot.sym_prefix,
        precedence = snapshot.precedence,
        introductions = snapshot.introductions,
        dir,
        strict,
        diagnostics,
        preserve_source,
        call_scope,
        expect_matches,
        max_output_nodes,
        _order = order,
        _progress = progress
    )
end

"""Cached occurrences, each deep-copied on first access through the table that copied
the input. A joint `deepcopy` of the input and every occurrence gives the same objects
and identities: the cache is never mutated, and one table maps each cached object to
one copy. Only `getindex`, `get` and `haskey` are used by selection and weaving."""
struct CopiedOccurrences{K, V} <: AbstractDict{K, V}
    source::AbstractDict{K, V}
    stackdict::IdDict{Any, Any}
    copies::Dict{K, V}
end

CopiedOccurrences(source::AbstractDict{K, V}, stackdict) where {K, V} =
    CopiedOccurrences{K, V}(source, stackdict, Dict{K, V}())

Base.haskey(o::CopiedOccurrences, key) = haskey(o.source, key)
Base.length(o::CopiedOccurrences) = length(o.source)
Base.getindex(o::CopiedOccurrences, key) = get!(o.copies, key) do
    syntax_deepcopy_internal(o.source[key], o.stackdict)
end
Base.get(o::CopiedOccurrences, key, default) = haskey(o, key) ? o[key] : default
function Base.iterate(o::CopiedOccurrences, state...)
    next = iterate(keys(o.source), state...)
    isnothing(next) && return nothing
    (next[1] => o[next[1]], next[2])
end

"""The private input that a context preview weaves, and the index it reuses (`nothing`
when the weave indexes the input again). With `reuse`, the AST and each occurrence, on
first access, are copied as one graph through one table. Generators may mutate their
joinpoint syntax; neither those mutations nor public results reach the cache.
Introductions re-index the input, so only the AST is copied for them."""
function copy_for_preview(context, reuse::Bool)
    reuse || return (copy_input(getfield(context, :_input)), nothing)
    cached = getfield(context, :_index)
    stackdict = IdDict{Any, Any}()
    input = expr_deepcopy(getfield(context, :_input), stackdict)
    occurrences = CopiedOccurrences(cached.occurrences, stackdict)
    input,
    (;
        doc = cached.doc,
        occurrences,
        locations = cached.locations,
        parents = cached.parents,
        order = cached.order
    )
end

function context_preview(
    context,
    aspects,
    registrations,
    mode::Val;
    config::AspConfig = AspConfig(
        strict = context.strict,
        expand_dot_macro = context.expand_dot_macro
    ),
    sym_prefix::Symbol = gensym(:aspect),
    diagnostics::Union{Nothing, Vector{WeaveDiagnostic}} = nothing,
    precedence = Pair{Symbol, Symbol}[],
    introductions = Introduction[],
    preserve_source::Bool = false,
    call_scope::Symbol = :fragment,
    _progress::Union{Nothing, PreviewProgress} = nothing
)
    config.strict == context.strict ||
        throw(ArgumentError("config.strict conflicts with InspectionContext.strict"))
    config.expand_dot_macro == context.expand_dot_macro || throw(
        ArgumentError(
            "config.expand_dot_macro conflicts with InspectionContext.expand_dot_macro"
        )
    )
    validate_introductions(introductions)
    # Reads without an index, short-circuit and chained comparison expressions and
    # default values are occurrences only of an index built for them, so a selection of
    # them indexes the input again, as introductions do.
    reuse =
        isempty(introductions) &&
        !aspects_read_zero_index(aspects) &&
        !aspects_select_operations(aspects) &&
        !aspects_select_default_arguments(aspects)
    input, index = copy_for_preview(context, reuse)
    preview_weave_impl(
        getfield(context, :_rawinput),
        aspects,
        registrations,
        mode;
        config,
        dir = context.dir,
        sym_prefix,
        strict = context.strict,
        diagnostics,
        precedence,
        introductions,
        preserve_source,
        call_scope,
        _prepared = input,
        _selection_index = index,
        _selection_queries = reuse ? getfield(context, :_queries) : nothing,
        _initial_records = reuse && !isempty(aspects) ? getfield(context, :_records) :
                           WeaveDiagnostic[],
        _progress
    )
end

"""Preview from a prepared snapshot. Normalization, XML and query results are
reused when introductions are empty. Introductions run once per call and require
a fresh index of their changed AST. Generators have their usual side effects;
program bodies are not evaluated. All returned syntax/diagnostics are private.
`dir` and `strict` cannot be overridden; config.strict and config.expand_dot_macro
must match the context.
"""
Base.@constprop :aggressive function preview_weave(
    context::InspectionContext,
    aspects::AbstractVector{Aspect} = Aspect[];
    config::AspConfig = AspConfig(
        strict = context.strict,
        expand_dot_macro = context.expand_dot_macro
    ),
    sym_prefix::Symbol = gensym(:aspect),
    diagnostics::Union{Nothing, Vector{WeaveDiagnostic}} = nothing,
    precedence = Pair{Symbol, Symbol}[],
    introductions = Introduction[],
    preserve_source::Bool = false,
    call_scope::Symbol = :fragment,
    detail::Symbol = :full,
    _progress::Union{Nothing, PreviewProgress} = nothing
)
    check_detail(detail)
    context_preview(
        context,
        aspect_vector(aspects),
        collect(1:length(aspects)),
        Val(detail);
        config,
        sym_prefix,
        diagnostics,
        precedence,
        introductions,
        preserve_source,
        call_scope,
        _progress
    )
end

Base.@constprop :aggressive function preview_weave(
    context::InspectionContext,
    snapshot::AspectConfiguration;
    diagnostics::Union{Nothing, Vector{WeaveDiagnostic}} = nothing,
    preserve_source::Bool = false,
    call_scope::Symbol = :fragment,
    detail::Symbol = :full,
    _progress::Union{Nothing, PreviewProgress} = nothing
)
    check_detail(detail)
    context_preview(
        context,
        snapshot.aspects,
        snapshot.registration_indices,
        Val(detail);
        config = snapshot.config,
        sym_prefix = snapshot.sym_prefix,
        precedence = snapshot.precedence,
        introductions = snapshot.introductions,
        diagnostics,
        preserve_source,
        call_scope,
        _progress
    )
end



print_location(io::IO, location::JoinPointLocation) = print(
    io,
    something(location.file, "unknown source"),
    ":",
    something(location.line, "?"),
    " position ",
    location.position
)

print_plan(io::IO, ::Nothing) = nothing
function print_plan(io::IO, plan::OccurrencePlan)
    print(io, "; plan=", plan.status)
    isnothing(plan.diagnostic) || print(io, " (diagnostic ", plan.diagnostic, ")")
end

function print_cflow_entry(io::IO, entry::CFlowEntryPlan, diagnostics)
    print(
        io,
        "cflow entry ",
        entry.condition,
        " (aspect ",
        entry.aspect_index,
        ", registration ",
        entry.registration_index,
        "), propagate_tasks=",
        entry.propagate_tasks,
        ", occurrence ",
        entry.entry.id,
        " ",
        entry.entry.kind,
        " at "
    )
    print_location(io, entry.entry.location)
    print(io, "; ", entry.status)
    if !isnothing(entry.diagnostic)
        print(io, " (diagnostic ", entry.diagnostic, "): ")
        print(io, diagnostics[entry.diagnostic].message)
    end
    println(io)
end

function print_introduction_constructor(io::IO, plan::IntroductionConstructorPlan)
    print(
        io,
        "introduction constructor (registration ",
        plan.registration_index,
        ") for ",
        join(plan.target, '.'),
        ": ",
        plan.kind,
        " "
    )
    Base.show_unquoted(io, plan.signature)
    if !isnothing(plan.calls)
        print(io, "; calls ")
        Base.show_unquoted(io, plan.calls)
    end
    println(io, "; ", plan.status, "; guarded=", plan.guarded)
end

# Rows beyond `limit` are counted, not printed.
function print_omitted(io::IO, total, limit, rows)
    total > limit &&
        println(io, "... ", total - limit, " more ", rows, " (limit=", limit, ")")
end

"""Render stored ASTs without evaluating code or rerunning generators. `view` is
:comparison or :generated. AST display is not guaranteed reconstructable source;
unsupported display errors propagate. Line metadata is hidden by default.
A `detail=:generated` preview renders only `view=:generated`, its default; a
`detail=:summary` preview stores no AST and cannot be rendered.
The comparison prints at most `limit` rows each of occurrences, control-flow entries,
introduction constructors and issue records, then the number omitted; ASTs are always
printed in full.
"""
function render_preview(
    io::IO,
    preview::WeavePreview;
    view::Symbol = preview_detail(preview) === :full ? :comparison : :generated,
    linenumbers::Bool = false,
    limit::Integer = typemax(Int)
)
    view in (:comparison, :generated) ||
        throw(ArgumentError("view must be :comparison or :generated"))
    limit >= 0 || throw(ArgumentError("limit must be nonnegative"))
    detail = preview_detail(preview)
    detail === :summary && throw(
        ArgumentError("a detail=:summary preview stores no AST; read preview.summary")
    )
    detail === :generated &&
        view === :comparison &&
        throw(ArgumentError("view=:comparison requires a detail=:full preview"))
    function ast(label, ex)
        println(io, label, " (AST display):")
        Base.show_unquoted(io, copy_for_display(ex, linenumbers))
        println(io)
    end
    if view == :comparison
        println(
            io,
            preview.changed ? "Changed" : "No change",
            "; generators ran during preview; program bodies were not evaluated."
        )
        println(io, "selection_scope=static_candidates; runtime_validation=not_run")
        println(
            io,
            "Per-aspect occurrences: selected=",
            preview.summary.selected_count,
            ", applied=",
            preview.summary.applied_count,
            ", issues=",
            preview.summary.issue_count
        )
        plans =
            Dict((plan.aspect_index, plan.occurrence_id) => plan for plan in preview.plans)
        rows = 0
        for selection in preview.selections, occurrence in selection.occurrences
            (rows += 1) > limit && continue
            print(
                io,
                "aspect ",
                selection.aspect_index,
                " (registration ",
                selection.registration_index,
                "), occurrence ",
                occurrence.id,
                " ",
                occurrence.kind,
                " ",
                occurrence.path,
                " at "
            )
            print_location(io, occurrence.location)
            print(io, "; runtime_guarded=", occurrence.id in selection.guarded)
            print_plan(io, get(plans, (selection.aspect_index, occurrence.id), nothing))
            println(io)
        end
        print_omitted(io, rows, limit, "occurrence rows")
        for entry in Iterators.take(preview.cflow_entries, limit)
            print_cflow_entry(io, entry, preview.diagnostics)
        end
        print_omitted(io, length(preview.cflow_entries), limit, "control-flow entry rows")
        constructors = preview.introduction_constructors
        for plan in Iterators.take(constructors, limit)
            print_introduction_constructor(io, plan)
        end
        print_omitted(io, length(constructors), limit, "introduction constructor rows")
        rows = 0
        for record in preview.diagnostics
            record.kind in (:matched, :no_match) && continue
            (rows += 1) > limit && continue
            println(io, record.kind, ": ", record.message)
            for location in record.locations
                print(io, "  issue at ")
                print_location(io, location)
                println(io)
            end
        end
        print_omitted(io, rows, limit, "issue records")
        ast("Before introductions", preview.before)
    end
    ast("Generated", preview.after)
    nothing
end

function render_preview(preview::WeavePreview; kwargs...)
    io = IOBuffer()
    render_preview(io, preview; kwargs...)
    String(take!(io))
end

function Base.show(io::IO, ::MIME"text/plain", preview::WeavePreview)
    preview_detail(preview) === :summary || return render_preview(io, preview)
    summary = preview.summary
    println(
        io,
        "Per-aspect occurrences: selected=",
        summary.selected_count,
        ", applied=",
        summary.applied_count,
        ", issues=",
        summary.issue_count
    )
    for counts in summary.aspects
        println(
            io,
            "aspect ",
            counts.aspect_index,
            " (registration ",
            counts.registration_index,
            "): selected=",
            counts.selected_count,
            ", applied=",
            counts.applied_count,
            ", issues=",
            counts.issue_count
        )
    end
end

"""
    preview_weave(ex::Expr, bundle::AspectBundle; config, sym_prefix, precedence,
                  introductions, detail, kwargs...)

Preview `ex` with the snapshot `inspect_aspects(bundle; config, sym_prefix, precedence,
introductions)`. `introductions` defaults to the bundle's declarations. The other
keywords are those of `preview_weave(ex, ::AspectConfiguration)`, including
`expect_matches` and `max_output_nodes`. In `expect_matches`, the bundle's Aspects have
qualified names, `Owner.key` or `Owner[instance].key`, such as
`Symbol("Provider.audit")`; the entry key alone is an unknown name.
"""
function preview_weave(
    ex::Expr,
    bundle::AspectBundle;
    config::AspConfig = AspConfig(),
    sym_prefix::Symbol = gensym(:aspect),
    precedence = Pair{Symbol, Symbol}[],
    introductions = collect(Introduction, bundle.introductions),
    detail::Symbol = :full,
    _progress::Union{Nothing, PreviewProgress} = nothing,
    kwargs...
)
    check_detail(detail)
    snapshot = inspect_aspects(bundle; config, sym_prefix, precedence, introductions)
    # The snapshot is owned by this call, so its validated order is reused.
    keys(kwargs) ⊆ SNAPSHOT_WEAVE_KEYWORDS ||
        return preview_weave(ex, snapshot; detail, _progress, kwargs...)
    preview_owned(ex, snapshot; detail, _progress, kwargs...)
end

"""Preview a prepared context with the aspects of a bundle, as
`preview_weave(context, inspect_aspects(bundle; config, sym_prefix, precedence,
introductions); kwargs...)`. `config` defaults to the context's strict and
expand_dot_macro settings; the other keywords are those of the context and snapshot
preview."""
Base.@constprop :aggressive function preview_weave(
    context::InspectionContext,
    bundle::AspectBundle;
    config::AspConfig = AspConfig(
        strict = context.strict,
        expand_dot_macro = context.expand_dot_macro
    ),
    sym_prefix::Symbol = gensym(:aspect),
    precedence = Pair{Symbol, Symbol}[],
    introductions = collect(Introduction, bundle.introductions),
    detail::Symbol = :full,
    kwargs...
)
    check_detail(detail)
    snapshot = inspect_aspects(bundle; config, sym_prefix, precedence, introductions)
    preview_weave(context, snapshot; detail, kwargs...)
end

"""One Aspect that places Advice at an occurrence of a `SelectionOverlapRow`.
`aspect_index` and `registration_index` are those of the preview's selection and plans,
`plan_index` is the index in `preview.plans` of the first plan that places this Aspect's
Advice at the occurrence, and `runtime_guarded` is `true` when that Aspect's own
selection lists the occurrence in `guarded`."""
struct SelectionOverlapMember
    aspect_index::Int
    registration_index::Int
    plan_index::Int
    runtime_guarded::Bool
end

"""One occurrence at which at least two different Aspects that have Advice place it, in
a `detail=:full` preview. `occurrence_id` is local to that preview; `kind`,
`expression_type`, `file`, `line` and `position` are copied from its occurrence record.
`members` follow the order of the first plan of each Aspect, which is the resolved
precedence order, highest first; their `registration_index` values keep the original
registration labels."""
struct SelectionOverlapRow
    occurrence_id::Int
    kind::Symbol
    expression_type::DataType
    file::Union{Nothing, String}
    line::Union{Nothing, Int}
    position::Tuple
    members::Vector{SelectionOverlapMember}
end

"""
    selection_overlap_report(preview::WeavePreview) -> Vector{SelectionOverlapRow}

List the occurrences at which two or more different Aspects with Advice are planned by
one `preview_weave(...; detail = :full)` result. This is a static review hint: it does
not tell that the Advice runs together, in which order the Advice phases run, or
whether it interferes at run time, and a `runtime_guarded` member may never apply.

The report only reads the stored `selections`, `plans` and `diagnostics`; it does not
weave, select, evaluate or run a generator, and it leaves `preview` unchanged. Creating
the preview is what runs generators. Only plans whose final status is `:planned` count,
so skipped plans and plans withdrawn from a rejected `@generated` function are left
out, and an Aspect counts only when its saved `:matched` diagnostic lists Advice, so
`@AdviceNothing()` never makes an overlap. An Aspect that is planned twice at one
occurrence is one member. Rows follow the first `:planned` plan, in `preview.plans`, of an
Aspect with Advice at their occurrence, not the first appearance of the occurrence there
and not `occurrence_id`; the result is empty when nothing overlaps.

Throws an `ArgumentError` for a `detail=:generated` or `detail=:summary` preview, and for
a preview whose stored plans, selections and diagnostics contradict each other.
"""
function selection_overlap_report(preview::WeavePreview)
    preview_detail(preview) === :full ||
        throw(ArgumentError("selection_overlap_report requires a detail=:full preview"))
    selections, plans = preview.selections, preview.plans
    (isnothing(selections) || isnothing(plans)) &&
        throw(ArgumentError("preview is inconsistent: selections or plans are not stored"))
    bad(message) = throw(ArgumentError("preview is inconsistent: " * message))
    by_aspect = Dict{Int, AspectSelection}()
    for selection in selections
        haskey(by_aspect, selection.aspect_index) &&
            bad("aspect $(selection.aspect_index) has two selections")
        by_aspect[selection.aspect_index] = selection
    end
    active = Dict{Int, Bool}()
    for record in preview.diagnostics
        i = record.aspect_index
        (record.kind === :matched && !isnothing(i)) || continue
        has_advice = !isempty(record.advices)
        get!(active, i, has_advice) == has_advice ||
            bad("aspect $i has conflicting matched records")
    end
    lookup = Dict{Int, Dict{Int, JoinPointOccurrence}}()
    rows = SelectionOverlapRow[]
    row_of = Dict{Int, Int}()
    for (p, plan) in enumerate(plans)
        plan.status === :planned || continue
        i = plan.aspect_index
        selection = get(by_aspect, i, nothing)
        isnothing(selection) && bad("plan $p names aspect $i without a selection")
        plan.registration_index == selection.registration_index ||
            bad("plan $p and the selection of aspect $i differ in registration index")
        haskey(active, i) || bad("planned aspect $i has no matched record")
        active[i] || continue
        occurrences = get!(lookup, i) do
            table = Dict{Int, JoinPointOccurrence}()
            for occurrence in selection.occurrences
                haskey(table, occurrence.id) &&
                    bad("aspect $i selects occurrence $(occurrence.id) twice")
                table[occurrence.id] = occurrence
            end
            table
        end
        occurrence = get(occurrences, plan.occurrence_id, nothing)
        isnothing(occurrence) && bad(
            "plan $p names occurrence $(plan.occurrence_id) that aspect $i did not select"
        )
        location = occurrence.location
        member = SelectionOverlapMember(
            i,
            selection.registration_index,
            p,
            occurrence.id in selection.guarded
        )
        r = get(row_of, occurrence.id, 0)
        if r == 0
            push!(
                rows,
                SelectionOverlapRow(
                    occurrence.id,
                    occurrence.kind,
                    occurrence.expression_type,
                    location.file,
                    location.line,
                    Tuple(location.position),
                    [member]
                )
            )
            row_of[occurrence.id] = length(rows)
            continue
        end
        row = rows[r]
        (
            row.kind === occurrence.kind &&
            row.expression_type === occurrence.expression_type &&
            row.file == location.file &&
            row.line == location.line &&
            row.position == location.position
        ) || bad("occurrence $(occurrence.id) differs between aspects")
        any(m -> m.aspect_index == i, row.members) || push!(row.members, member)
    end
    filter!(row -> length(row.members) >= 2, rows)
    rows
end
