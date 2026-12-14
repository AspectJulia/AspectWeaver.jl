# First-use experiments. The reconstructed pipeline is a reference
# experiment, not instrumentation of weave; its timers are never added to or
# subtracted from whole-weave timings. Warm probes below also overlap.
const STARTUP_START_NS = time_ns()
const PACKAGE_LOAD = @timed @eval using AspectWeaver
const AJ = AspectWeaver

function row(io, mode, phase, sample, t; count = 0, checksum = "na")
    compile = hasproperty(t, :compile_time) ? t.compile_time : "NA"
    recompile = hasproperty(t, :recompile_time) ? t.recompile_time : "NA"
    println(
        io,
        join(
            (
                mode,
                phase,
                sample,
                t.time,
                t.bytes,
                Base.gc_alloc_count(t.gcstats),
                t.gctime,
                compile,
                recompile,
                count,
                checksum,
                getpid()
            ),
            ','
        )
    )
    flush(io)
end

mutable struct TelemetryState
    calls::UInt64
    captured::UInt64
end
capture!(s, x) = (s.calls += 1; s.captured += x; nothing)
function telemetry_kernel(s, x)
    for _ = 1:64
        x = (x ⊻ (x >> 13))*UInt64(0x9e3779b97f4a7c15) + UInt64(17)
    end
    x
end
function telemetry_fixture(variant)
    name = Symbol("startup_telemetry_", variant)
    input = :(function $name(s::TelemetryState, data::Vector{UInt64}, seed::UInt64)
        checksum = seed
        for x in data
            checksum = telemetry_kernel(s, x ⊻ checksum)
        end
        checksum
    end)
    if variant == "plain"
        input = :(function $name(s::TelemetryState, data::Vector{UInt64}, seed::UInt64)
            checksum = seed
            for x in data
                argument = x ⊻ checksum
                capture!(s, argument)
                checksum = telemetry_kernel(s, argument)
            end
            checksum
        end)
        return input, Aspect[]
    end
    advice =
        @AdviceBeforeWithArgs(:mutable, jp -> :((refs, info) -> capture!(s, info.args[2])))
    if variant == "typed"
        advice =
            AJ.Advices(before = AJ.Weaving.AdviceWithArgs(advice.before.generator, :typed))
    end
    input, [Aspect(@PointcutCallFunction(:telemetry_kernel), advice)]
end
function telemetry_batch(f::F, data, n) where F
    state = TelemetryState(0, 0)
    checksum = UInt64(7)
    for _ = 1:n
        checksum = f(state, data, checksum)
    end
    (checksum, state.calls, state.captured)
end
function reference_batch(data, n)
    state = TelemetryState(0, 0)
    checksum = UInt64(7)
    for _ = 1:n, x in data
        argument = x ⊻ checksum
        capture!(state, argument)
        checksum = telemetry_kernel(state, argument)
    end
    (checksum, state.calls, state.captured)
end

function startup(io, variant, samples, warmup)
    input, aspects = telemetry_fixture(variant)
    original = deepcopy(input)
    diagnostics = WeaveDiagnostic[]
    woven = @timed isempty(aspects) ? input :
           weave(
        input,
        aspects;
        diagnostics,
        sym_prefix = :startup_probe,
        call_scope = :complete
    )
    row(io, variant, "first_weave", 1, woven)
    @assert input == original
    @assert sum(d.selected_count for d in diagnostics; init = 0) ==
            (variant == "plain" ? 0 : 1)
    evaluated = @timed Core.eval(@__MODULE__, woven.value)
    row(io, variant, "eval", 1, evaluated)
    f = evaluated.value
    data = UInt64.(1:256)
    # The generated function has not been called before this boundary.
    firstcall = @timed Base.invokelatest(telemetry_batch, f, data, 1)
    @assert firstcall.value == reference_batch(data, 1)
    row(
        io,
        variant,
        "first_generated_call",
        1,
        firstcall;
        count = 256,
        checksum = join(string.(firstcall.value), ':')
    )
    expected = reference_batch(data, 32)
    for _ = 1:warmup
        Base.invokelatest(telemetry_batch, f, data, 32)
    end
    for sample = 1:samples
        GC.gc()
        t = @timed Base.invokelatest(telemetry_batch, f, data, 32)
        @assert t.value == expected
        row(
            io,
            variant,
            "steady_generated_batch",
            sample,
            t;
            count = 8192,
            checksum = join(string.(t.value), ':')
        )
    end
end

# Reference reproduction of selection/insertion, with an already-built index.
# Kept outside src: the production end-to-end experiment always calls weave.
function reference_select(st, aspects, index, context, order, io)
    selected = Dict{Tuple, AJ.Weaving.AdviceInfoSet}()
    queries = Dict{String, Vector{Tuple{Tuple, AJ.Weaving.ExprType}}}()
    for aspect_index in order
        aspect = aspects[aspect_index]
        query = @timed begin
            xpath = AJ.to_xpath(aspect.pointcut)
            get!(queries, xpath) do
                AJ.Weaving.selected_occurrences(index, xpath)
            end
        end
        row(
            io,
            "pipeline",
            "query_aspect",
            aspect_index,
            query;
            count = length(query.value)
        )
        hits = query.value
        applied = 0
        locations = JoinPointLocation[]
        for (position, type) in hits
            location = AJ.Weaving.diagnostic_location(index, position, type)
            push!(locations, location)
            param = AJ.Weaving.to_joinpoint_param(type)
            unsupported = AJ.Weaving.validate_selected(type, param, aspect.advices)
            if !isnothing(unsupported)
                AJ.Weaving.unsupported!(
                    context,
                    unsupported,
                    location;
                    aspect_index,
                    advices = AJ.Weaving.advice_names(aspect.advices)
                )
                continue
            end
            if haskey(selected, position)
                AJ.Weaving.compatible_param_type(selected[position], param) ||
                    error("incompatible fixture joinpoints")
                AJ.Weaving.appendadviceinfo!(
                    selected[position],
                    aspect.advices,
                    aspect.pointcut,
                    param
                )
            else
                selected[position] =
                    AJ.Weaving.AdviceInfoSet(aspect.advices, aspect.pointcut, param)
            end
            applied += 1
        end
        push!(
            context.records,
            WeaveDiagnostic(
                isempty(hits) ? :no_match : :matched,
                aspect_index,
                length(hits),
                applied,
                AJ.Weaving.advice_names(aspect.advices),
                locations,
                "",
                nothing
            )
        )
    end
    isempty(selected) && return st
    function insert(ex, position)
        ex isa Expr ||
            return haskey(selected, position) ? Expr(:aj, selected[position], :block, ex) :
                   ex
        args = copy(ex.args)
        real = findall(a -> !(a isa AJ.Weaving.AJNodeType), ex.args)
        for (i, raw) in enumerate(real)
            args[raw] = insert(ex.args[raw], (position..., i))
        end
        if ex.head in (:function, :(=)) &&
           length(real) >= 2 &&
           haskey(selected, (position..., 2)) &&
           !AJ.Weaving.has_noadvice(selected[(position..., 2)]) &&
           !isnothing(AJ.Weaving.get_function_head(ex.args[real[1]]))
            args[real[1]] = AJ.Weaving.without_return_type(args[real[1]])
        end
        haskey(selected, position) ? Expr(:aj, selected[position], ex.head, args...) :
        Expr(ex.head, args...)
    end
    insert(st, ())
end

function pipeline(io)
    input, aspects = telemetry_fixture("typed")
    original = deepcopy(input)
    context = AJ.Weaving.DiagnosticContext(WeaveDiagnostic[], false, false, nothing)
    order = AJ.Weaving.aspect_order(aspects, Pair{Symbol, Symbol}[])
    preparation = @timed begin
        prepared = AJ.Weaving.pre_weave(pwd(), true)(deepcopy(input))
        Expr(:toplevel, AJ.Weaving.top_statements(prepared)...)
    end
    row(io, "pipeline", "prepare_ast", 1, preparation)
    prepared = preparation.value
    indexing = @timed AJ.Weaving.structure_index(
        prepared;
        on_unsupported = (err, location) ->
            AJ.Weaving.unsupported!(context, err, location)
    )
    row(
        io,
        "pipeline",
        "index_ast_xml",
        1,
        indexing;
        count = length(indexing.value.occurrences)
    )
    # Inclusive selection contains the nested query timer and row output.
    # Therefore these rows MUST NOT be summed; instrumentation is explicit.
    selection =
        @timed reference_select(prepared, aspects, indexing.value, context, order, io)
    row(io, "pipeline", "selection_query_insert_inclusive", 1, selection)
    selected = selection.value
    emission = @timed selected === prepared ? prepared :
           AJ.Weaving.emit(
        selected,
        :pipeline_probe;
        call_scope = :complete,
        on_error = (kind, err) -> AJ.Weaving.record_issue!(context, kind, err)
    )
    row(io, "pipeline", "emit", 1, emission)
    post = @timed AJ.Weaving.post_weave()(emission.value)
    row(io, "pipeline", "postprocess_cleanup", 1, post)
    evaluated = @timed Core.eval(@__MODULE__, post.value)
    row(io, "pipeline", "eval", 1, evaluated)
    data = UInt64.(1:256)
    firstcall = @timed Base.invokelatest(telemetry_batch, evaluated.value, data, 1)
    @assert firstcall.value == reference_batch(data, 1)
    row(
        io,
        "pipeline",
        "first_generated_call",
        1,
        firstcall;
        count = 256,
        checksum = join(string.(firstcall.value), ':')
    )
    @assert input == original && only(context.records).selected_count == 1
end

function whole_and_stages(io, path, samples, warmup, profile)
    input, aspects = telemetry_fixture("typed")
    original = deepcopy(input)
    cold = @timed weave(input, aspects; sym_prefix = :whole_probe, call_scope = :complete)
    row(io, "whole", "first_weave", 1, cold)
    @assert input == original
    evaluated = @timed Core.eval(@__MODULE__, cold.value)
    row(io, "whole", "eval", 1, evaluated)
    data = UInt64.(1:256)
    firstcall = @timed Base.invokelatest(telemetry_batch, evaluated.value, data, 1)
    @assert firstcall.value == reference_batch(data, 1)
    row(
        io,
        "whole",
        "first_generated_call",
        1,
        firstcall;
        count = 256,
        checksum = join(string.(firstcall.value), ':')
    )
    # Direct elapsed boundary includes load, definitions and caller compilation.
    # It ends before warm stages/Profile and excludes OS process startup.
    println(
        io,
        join(
            (
                "whole",
                "startup_elapsed_load_through_first_generated_call",
                1,
                (time_ns() - STARTUP_START_NS) / 1e9,
                "NA",
                "NA",
                "NA",
                "NA",
                "NA",
                256,
                join(string.(firstcall.value), ':'),
                getpid()
            ),
            ','
        )
    )
    flush(io)
    # Load existing probe definitions only after cold measurements. Their
    # sampling profile is disabled: this driver owns the one bounded profile.
    include(joinpath(@__DIR__, "weave_stages.jl"))
    Base.invokelatest(run_stages, path*".stages.csv"; samples, warmup, smoke = true)
    if profile
        c = STAGE_CASES[2]
        staged_input, staged_aspects = Base.invokelatest(stage_fixture, c)
        Base.invokelatest(
            profile_whole,
            path*".profile.txt",
            staged_input,
            staged_aspects;
            calls = 12
        )
    end
end

function main()
    length(ARGS) == 6 ||
        error("output.csv mode samples warmup profile expected-package-root")
    path, mode = ARGS[1:2]
    samples, warmup = parse.(Int, ARGS[3:4])
    @assert realpath(dirname(dirname(pathof(AJ)))) == realpath(ARGS[6])
    println(
        "VERSION=",
        VERSION,
        " PACKAGE=",
        pathof(AJ),
        " PROJECT=",
        Base.active_project()
    )
    println("CPU=", Sys.CPU_NAME, " THREADS=", Threads.nthreads(), " BINDIR=", Sys.BINDIR)
    println(
        "@timed compile/recompile seconds; absent fields NA. Independent cold experiments and overlapping probes are never additive."
    )
    open(path, "w") do io
        println(
            io,
            "mode,phase,sample,seconds,bytes,allocations,gctime,compile_seconds,recompile_seconds,count,checksum,pid"
        )
        row(io, mode, "package_load", 1, PACKAGE_LOAD)
        if mode in ("plain", "mutable", "typed")
            startup(io, mode, samples, warmup)
        elseif mode == "whole"
            whole_and_stages(io, path, samples, warmup, ARGS[5] == "yes")
        elseif mode == "pipeline"
            pipeline(io)
        else
            error("unknown mode $mode")
        end
    end
    println("SEMANTICS PASS ", mode)
end
if abspath(PROGRAM_FILE) == @__FILE__
    main()
end
