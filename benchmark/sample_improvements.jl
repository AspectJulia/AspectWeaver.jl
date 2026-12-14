# Fixed-input investigation. Never evaluates third-party program bodies.
# PID handshake precedes imports and substantive work.
function handshake(path)
    tmp = path * ".ready.tmp"
    write(tmp, string(getpid()))
    mv(tmp, path * ".ready")
    until = time() + 295
    while !isfile(path * ".release")
        time() < until || error("start handshake timeout")
        sleep(0.05)
    end
    # The release file is published by rename, so it is complete once it exists.
    strip(read(path * ".release", String)) == string(getpid()) ||
        error("start handshake PID mismatch")
end
handshake(ARGS[1])
using AspectWeaver, SHA, LinearAlgebra, TOML
BLAS.set_num_threads(1)
const AJ = AspectWeaver
const ROOT = normpath(joinpath(@__DIR__, ".."))
const MATCH = AJ.PointcutExecutionFunction(nothing)
const ABSENT = AJ.PointcutExecutionFunction(:__sample_improvements_absent__)
const BEFORE = @AdviceBefore(jp -> :(() -> nothing))
cell(x) = "\"" * replace(string(x), "\"" => "\"\"") * "\""
row(io, xs...) = (println(io, join(cell.(xs), ',')); flush(io))
errtext(e) = sprint(showerror, e)
digest(x) = bytes2hex(sha256(sprint(show, x)))
location_data(x) =
    isnothing(x) ? Dict("known"=>false) :
    Dict(
        "known"=>true,
        "position"=>string(x.position),
        "file"=>something(x.file, "unknown"),
        "line"=>something(x.line, "unknown"),
        "attributes"=>string.(x.attributes)
    )
diagnostic_data(x) = Dict(
    "kind"=>string(x.kind),
    "aspect_index"=>something(x.aspect_index, "unknown"),
    "selected_count"=>x.selected_count,
    "applied_count"=>x.applied_count,
    "advices"=>string.(x.advices),
    "locations"=>location_data.(x.locations),
    "message"=>x.message,
    "exception_type"=>isnothing(x.exception) ? "none" : string(typeof(x.exception))
)
function details(output, entries)
    open(output * ".details.toml", "w") do io
        TOML.print(io, Dict("entries"=>entries))
    end
end
failure_data(f) =
    isnothing(f) ? Dict("known"=>false) :
    Dict(
        "known"=>true,
        "stage"=>string(f.stage),
        "selector_index"=>something(f.selector_index, "unknown"),
        "exception_type"=>string(f.exception_type),
        "message"=>f.message,
        "location"=>location_data(f.location)
    )
function parsed(file)
    path = joinpath(ROOT, file)
    ex = Meta.parseall(read(path, String); filename = path)
    any(x -> Meta.isexpr(x, :error) || Meta.isexpr(x, :incomplete), ex.args) &&
        error("parse failure")
    ex, dirname(path)
end
function failrow(io, file, strict, api, stage, err)
    row(io, file, strict, api, stage, "error", "", "", typeof(err), errtext(err))
end
function census(list, output)
    entries=Dict[]
    open(output, "w") do io
        row(
            io,
            "path",
            "strict",
            "api",
            "stage",
            "status",
            "selected",
            "diagnostics",
            "exception_type",
            "message"
        )
        for file in readlines(list), strict in (true, false)
            println("CENSUS ", file, " ", strict)
            flush(stdout)
            local ex, dir
            try
                ex, dir=parsed(file)
            catch e
                (e isa InterruptException || e isa OutOfMemoryError) && rethrow()
                failrow(io, file, strict, "both", "parse", e)
                continue
            end
            original=digest(ex)
            try
                result=select_joinpoints(ex, MATCH; dir, strict)
                push!(
                    entries,
                    Dict(
                        "path"=>file,
                        "strict"=>strict,
                        "api"=>"ordinary",
                        "diagnostics"=>diagnostic_data.(result.diagnostics)
                    )
                )
                row(
                    io,
                    file,
                    strict,
                    "ordinary",
                    "selection",
                    "success",
                    length(result.occurrences),
                    length(result.diagnostics),
                    "",
                    ""
                )
            catch e
                (e isa InterruptException || e isa OutOfMemoryError) && rethrow()
                push!(
                    entries,
                    Dict(
                        "path"=>file,
                        "strict"=>strict,
                        "api"=>"ordinary",
                        "exception_type"=>string(typeof(e)),
                        "message"=>errtext(e),
                        "location"=>Dict("known"=>false)
                    )
                )
                failrow(io, file, strict, "ordinary", "public_call", e)
            end
            support=inspect_support(ex, [MATCH]; dir, strict)
            push!(
                entries,
                Dict(
                    "path"=>file,
                    "strict"=>strict,
                    "api"=>"support",
                    "diagnostics"=>diagnostic_data.(support.diagnostics),
                    "preparation_failure"=>failure_data(support.preparation.failure),
                    "indexing_failure"=>failure_data(support.indexing.failure),
                    "selection_failures"=>[
                        failure_data(s.stage.failure) for s in support.selections
                    ]
                )
            )
            details(output, entries)
            println(
                "SUPPORT_DIAGNOSTICS ",
                file,
                " ",
                strict,
                " ",
                repr(support.diagnostics)
            )
            for (name, stage) in
                (("preparation", support.preparation), ("indexing", support.indexing))
                f=stage.failure
                isnothing(f) || println(
                    "SUPPORT_FAILURE_LOCATION ",
                    file,
                    " ",
                    name,
                    " ",
                    repr(f.location)
                )
                row(
                    io,
                    file,
                    strict,
                    "support",
                    name,
                    stage.status,
                    "",
                    length(support.diagnostics),
                    isnothing(f) ? "" : f.exception_type,
                    isnothing(f) ? "" : f.message
                )
            end
            @assert length(support.selections)==1
            for s in support.selections
                f=s.stage.failure
                isnothing(f) || println(
                    "SUPPORT_FAILURE_LOCATION ",
                    file,
                    " selection ",
                    repr(f.location)
                )
                row(
                    io,
                    file,
                    strict,
                    "support",
                    "selection",
                    s.stage.status,
                    isnothing(s.result) ? "" : length(s.result.occurrences),
                    length(support.diagnostics),
                    isnothing(f) ? "" : f.exception_type,
                    isnothing(f) ? "" : f.message
                )
            end
            @assert digest(ex)==original
        end
    end
    details(output, entries)
end
function representatives(list, output)
    entries=Dict[]
    open(output, "w") do io
        row(
            io,
            "path",
            "matrix",
            "status",
            "selected",
            "applied",
            "issues",
            "exception_type",
            "message"
        )
        for file in readlines(list)
            ex, dir=parsed(file)
            original=digest(ex)
            for (label, aspects) in (
                ("empty", Aspect[]),
                ("no_match", [Aspect(ABSENT, BEFORE)]),
                ("match", [Aspect(MATCH, BEFORE)]),
                ("match4", [Aspect(MATCH, BEFORE) for _ = 1:4])
            )
                records=WeaveDiagnostic[]
                try
                    weave(
                        ex,
                        aspects;
                        dir,
                        strict = false,
                        diagnostics = records,
                        sym_prefix = :sample_improvements
                    )
                    s=summarize_diagnostics(records)
                    row(
                        io,
                        file,
                        label,
                        "success",
                        s.selected_count,
                        s.applied_count,
                        s.issue_count,
                        "",
                        ""
                    )
                catch e
                    (e isa InterruptException || e isa OutOfMemoryError) && rethrow()
                    push!(
                        entries,
                        Dict(
                            "path"=>file,
                            "matrix"=>label,
                            "exception_type"=>string(typeof(e)),
                            "message"=>errtext(e),
                            "location"=>Dict("known"=>false)
                        )
                    )
                    row(
                        io,
                        file,
                        label,
                        "error",
                        "",
                        "",
                        length(records),
                        typeof(e),
                        errtext(e)
                    )
                end
                push!(
                    entries,
                    Dict(
                        "path"=>file,
                        "matrix"=>label,
                        "diagnostics"=>diagnostic_data.(records)
                    )
                )
                details(output, entries)
                println("WEAVE_DIAGNOSTICS ", file, " ", label, " ", repr(records))
                flush(stdout)
                @assert digest(ex)==original
            end
        end
    end
    details(output, entries)
end
const GENERATED_NAME = r"^##sample_improvements#([0-9]+)#(execution|returntype)$"
function source_symbols(x, found = Set{Symbol}())
    if x isa Symbol
        push!(found, x)
    elseif x isa Expr
        push!(found, x.head)
        for arg in x.args
            source_symbols(arg, found)
        end
    elseif x isa QuoteNode
        source_symbols(x.value, found)
    end
    found
end
function alpha_ast(x, originals::Set{Symbol})
    mapping=Dict{String, Int}()
    protected_prefixes=Set{String}()
    for symbol in originals
        matched=match(GENERATED_NAME, string(symbol))
        isnothing(matched) || push!(protected_prefixes, matched.captures[1])
    end
    function visit(value)
        if value isa Symbol && !(value in originals)
            matched=match(GENERATED_NAME, string(value))
            if !isnothing(matched) && !(matched.captures[1] in protected_prefixes)
                id=get!(mapping, matched.captures[1], length(mapping)+1)
                return Symbol("##sample_improvements#alpha", id, "#", matched.captures[2])
            end
        elseif value isa Expr
            return Expr(value.head, map(visit, value.args)...)
        end
        value # literal QuoteNodes, strings, metadata and other values stay exact
    end
    visit(x)
end
function semantic(x::SelectionResult, originals = Set{Symbol}())
    (
        digest(x.selection_input),
        [
            (o.id, o.path, o.kind, o.expression_type, sprint(show, o.location)) for
            o in x.occurrences
        ],
        sprint(show, x.diagnostics)
    )
end
semantic(x::WeavePreview, originals = Set{Symbol}()) = (
    digest(x.before),
    digest(x.selection_input),
    digest(alpha_ast(x.after, originals)),
    sprint(show, x.selections),
    sprint(show, x.diagnostics),
    x.summary,
    x.changed
)
function measured(f, n)
    @timed begin
        result=nothing
        for _ = 1:n
            result=f()
        end
        result
    end
end
function measured_first(contextual, create, n)
    contexts=[create() for _ = 1:n] # context creation excluded from first-use timing
    @timed begin
        result=nothing
        for context in contexts
            result=contextual(context)
        end
        result
    end
end
function measurement_order(trial, process_index)
    groups=[[1], [2], [3, 4], [5, 6], [7, 8], [9, 10]]
    order=Int[]
    for group_index in circshift(collect(eachindex(groups)), trial+process_index-2)
        group=groups[group_index]
        append!(
            order,
            length(group)==2 && isodd(trial+process_index) ? reverse(group) : group
        )
    end
    order
end
function pair_counts!(counts)
    @assert length(counts)==10
    for i = 3:2:9
        counts[i]=counts[i+1]=max(counts[i], counts[i+1])
    end
    counts
end
function timing(list, output, process_index)
    open(output, "w") do io
        row(
            io,
            "path",
            "api",
            "scope",
            "repeats",
            "variant",
            "trial",
            "status",
            "iterations",
            "seconds",
            "bytes",
            "allocations",
            "gctime",
            "under_target",
            "at_cap",
            "error"
        )
        for file in readlines(list)
            ex, dir=parsed(file)
            original=digest(ex)
            originals=source_symbols(ex)
            create=()->prepare_inspection_context(ex; dir, strict = false)
            aspects=[Aspect(MATCH, BEFORE)]
            for api in ("select", "preview")
                ordinary=api=="select" ?
                         ()->select_joinpoints(ex, MATCH; dir, strict = false) :
                         ()->preview_weave(
                    ex,
                    aspects;
                    dir,
                    strict = false,
                    sym_prefix = :sample_improvements
                )
                contextual=api=="select" ? ctx->select_joinpoints(ctx, MATCH) :
                           ctx->preview_weave(
                    ctx,
                    aspects;
                    sym_prefix = :sample_improvements
                )
                jobs=[]
                phase="meaning"
                try
                    expected=semantic(ordinary(), originals)
                    ctx=create()
                    @assert semantic(contextual(ctx), originals)==expected
                    @assert semantic(contextual(ctx), originals)==expected
                    # A caller may mutate returned syntax without poisoning cached state.
                    exposed=contextual(ctx)
                    ast=api=="select" ? exposed.selection_input : exposed.after
                    empty!(ast.args)
                    @assert semantic(contextual(ctx), originals)==expected
                    push!(jobs, ("creation", 0, "context", create))
                    push!(jobs, ("first_use", 1, "context", ()->contextual(create())))
                    push!(jobs, ("warm_operation", 1, "ordinary", ordinary))
                    push!(jobs, ("warm_operation", 1, "context", ()->contextual(ctx)))
                    for repeats in (1, 5, 20)
                        let repeats=repeats
                            push!(
                                jobs,
                                (
                                    "lifecycle",
                                    repeats,
                                    "ordinary",
                                    ()->begin
                                        result=nothing
                                        for _ = 1:repeats
                                            result=ordinary()
                                        end
                                        result
                                    end
                                )
                            )
                            push!(
                                jobs,
                                (
                                    "lifecycle",
                                    repeats,
                                    "context",
                                    ()->begin
                                        fresh=create()
                                        result=nothing
                                        for _ = 1:repeats
                                            result=contextual(fresh)
                                        end
                                        result
                                    end
                                )
                            )
                        end
                    end
                    # Retain any warmup/calibration failure rather than dropping a job.
                    counts=Int[]
                    for (scope, _, _, f) in jobs
                        phase="warmup:" * scope
                        f()
                        f()
                        phase="calibration:" * scope
                        n=1
                        while true
                            m=scope=="first_use" ? measured_first(contextual, create, n) :
                              measured(f, n)
                            scope=="creation" ||
                                @assert semantic(m.value, originals)==expected
                            (m.time>=0.050 || n==64) && break
                            n=min(64, 2n)
                        end
                        push!(counts, n)
                    end
                    # Pair common counts; unpaired creation/first use remain independent.
                    pair_counts!(counts)
                    for trial = 1:7
                        for i in measurement_order(trial, process_index)
                            scope, repeats, variant, f=jobs[i]
                            n=counts[i]
                            phase="measurement:" *
                                  scope *
                                  ":" *
                                  variant *
                                  ":" *
                                  string(trial)
                            GC.gc()
                            m=scope=="first_use" ? measured_first(contextual, create, n) :
                              measured(f, n)
                            # Consume/validate each measured result outside the timed section.
                            scope=="creation" ||
                                @assert semantic(m.value, originals)==expected
                            println(
                                "TIMED_RESULT ",
                                file,
                                " ",
                                api,
                                " ",
                                scope,
                                " ",
                                repeats,
                                " ",
                                variant,
                                " ",
                                trial,
                                " ",
                                scope=="creation" ? "context_created" :
                                bytes2hex(sha256(repr(semantic(m.value, originals))))
                            )
                            scope=="creation" || println(
                                "TIMED_RAW_AST ",
                                file,
                                " ",
                                api,
                                " ",
                                scope,
                                " ",
                                repeats,
                                " ",
                                variant,
                                " ",
                                trial,
                                " ",
                                api=="preview" ? digest(m.value.after) :
                                digest(m.value.selection_input)
                            )
                            row(
                                io,
                                file,
                                api,
                                scope,
                                repeats,
                                variant,
                                trial,
                                "success",
                                n,
                                m.time,
                                m.bytes,
                                Base.gc_alloc_count(m.gcstats),
                                m.gctime,
                                m.time<0.050,
                                n==64,
                                ""
                            )
                        end
                    end
                catch e
                    row(
                        io,
                        file,
                        api,
                        phase,
                        0,
                        "",
                        0,
                        "error",
                        0,
                        "",
                        "",
                        "",
                        "",
                        "",
                        "",
                        string(typeof(e), ": ", errtext(e))
                    )
                    rethrow()
                end
                @assert digest(ex)==original
            end
        end
    end
end
function main()
    stage=ARGS[2]
    println(
        "JULIA|",
        VERSION,
        "|",
        Sys.CPU_NAME,
        "|",
        Threads.nthreads(),
        "|",
        BLAS.get_num_threads(),
        "|",
        Sys.KERNEL,
        "|",
        pathof(AJ)
    )
    if stage=="census"
        census(ARGS[3], ARGS[4])
    elseif stage=="representatives"
        representatives(ARGS[3], ARGS[4])
    elseif stage=="timing"
        timing(ARGS[3], ARGS[4], parse(Int, ARGS[5]))
    elseif stage=="checks"
        using_test_script=ARGS[3]
        include(using_test_script)
    else
        error("unknown stage: " * stage)
    end
end
main()
