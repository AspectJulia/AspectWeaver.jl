# Exact supplied-library benchmark; see sample_performance.md for boundaries.
using AspectWeaver, CSV, DataFrames, Optim, LinearAlgebra, SHA
const AJ = AspectWeaver
const ROOT = normpath(joinpath(@__DIR__, ".."))
const MATCH = AJ.PointcutExecutionFunction(nothing)
const NOMATCH = AJ.PointcutExecutionFunction(:__sample_performance_absent__)
const BEFORE = @AdviceBefore(jp -> :(() -> nothing))
const MATRIX = [
    ("empty", Aspect[]),
    ("no_match", [Aspect(NOMATCH, BEFORE)]),
    ("match", [Aspect(MATCH, BEFORE)]),
    ("match4", [Aspect(MATCH, BEFORE) for _ = 1:4])
]
nodes(x) = x isa Expr ? 1 + sum(nodes, x.args; init = 0) : 1
function countheads(x, head)
    x isa Expr || return 0
    (x.head == head) + sum(a -> countheads(a, head), x.args; init = 0)
end
csvcell(x) = "\"" * replace(string(x), "\"" => "\"\"") * "\""
row(io, xs...) = (println(io, join(csvcell.(xs), ',')); flush(io))
function prepare(ex, dir)
    Expr(
        :toplevel,
        AJ.Weaving.top_statements(AJ.Weaving.pre_weave(dir, true)(deepcopy(ex)))...
    )
end
function census(list, output)
    open(output, "w") do io
        row(
            io,
            "path",
            "strict",
            "status",
            "raw_nodes",
            "expanded_nodes",
            "raw_macrocalls",
            "expanded_macrocalls",
            "selected",
            "issues",
            "error"
        )
        for file in readlines(list)
            path = joinpath(ROOT, file)
            text = read(path, String)
            for strict in (true, false)
                raw = expanded = nothing
                try
                    raw = Meta.parseall(text; filename = path)
                    any(
                        x -> Meta.isexpr(x, :error) || Meta.isexpr(x, :incomplete),
                        raw.args
                    ) && error("parse_error")
                    expanded = prepare(raw, dirname(path))
                    selected = select_joinpoints(raw, MATCH; dir = dirname(path), strict)
                    row(
                        io,
                        file,
                        strict,
                        "PASS",
                        nodes(raw),
                        nodes(expanded),
                        countheads(raw, :macrocall),
                        countheads(expanded, :macrocall),
                        length(selected.occurrences),
                        length(selected.diagnostics),
                        ""
                    )
                catch err
                    row(
                        io,
                        file,
                        strict,
                        "FAIL",
                        isnothing(raw) ? "" : nodes(raw),
                        isnothing(expanded) ? "" : nodes(expanded),
                        isnothing(raw) ? "" : countheads(raw, :macrocall),
                        isnothing(expanded) ? "" : countheads(expanded, :macrocall),
                        "",
                        "",
                        sprint(showerror, err)
                    )
                end
            end
        end
    end
end

function measure(f::F, n) where F
    @timed begin
        value = nothing
        for _ = 1:n
            value = f()
        end
        value
    end
end
function source_measure(list, output, process_index)
    open(output, "w") do io
        row(
            io,
            "path",
            "matrix",
            "probe",
            "trial",
            "status",
            "iterations",
            "seconds",
            "bytes",
            "allocations",
            "gctime",
            "selected",
            "applied",
            "issues",
            "error"
        )
        for file in readlines(list)
            path=joinpath(ROOT, file)
            text=read(path, String)
            ex=Meta.parseall(text; filename = path)
            dir=dirname(path)
            println("SOURCE_BEGIN ", file)
            flush(stdout)
            original=sprint(show, ex)
            jobs=[]
            # Independent probes are registered even when all weave cells fail.
            unavailable=(selected_count = "", applied_count = "", issue_count = "")
            for (probe, f) in [
                ("parse_preloaded_string", ()->Meta.parseall(text; filename = path)),
                ("prepare_copy_includes_attr", ()->prepare(ex, dir)),
                ("select_inclusive", ()->select_joinpoints(ex, MATCH; dir, strict = false))
            ]
                try
                    first=f()
                    f()
                    summary=probe=="select_inclusive" ?
                            (
                        selected_count = length(first.occurrences),
                        applied_count = "",
                        issue_count = length(first.diagnostics)
                    ) : unavailable
                    trial=measure(f, 1)
                    n=clamp(ceil(Int, 0.020/max(trial.time, 1e-9)), 1, 64)
                    push!(jobs, ("independent", probe, f, n, summary))
                catch err
                    row(
                        io,
                        file,
                        "independent",
                        probe,
                        0,
                        "FAIL",
                        0,
                        0,
                        0,
                        0,
                        0,
                        "",
                        "",
                        "",
                        sprint(showerror, err)
                    )
                end
            end
            for (label, aspects) in MATRIX
                diagnostics=WeaveDiagnostic[]
                try
                    weave(
                        ex,
                        aspects;
                        dir,
                        strict = false,
                        diagnostics,
                        sym_prefix = :sample_probe
                    )
                catch err
                    row(
                        io,
                        file,
                        label,
                        "diagnostics",
                        0,
                        "FAIL",
                        0,
                        0,
                        0,
                        0,
                        0,
                        "",
                        "",
                        "",
                        sprint(showerror, err)
                    )
                    continue
                end
                summary=summarize_diagnostics(diagnostics)
                probes=[
                    (
                        "weave_inclusive",
                        ()->weave(
                            ex,
                            aspects;
                            dir,
                            strict = false,
                            sym_prefix = :sample_probe
                        )
                    ),
                    (
                        "preview_inclusive",
                        ()->preview_weave(
                            ex,
                            aspects;
                            dir,
                            strict = false,
                            sym_prefix = :sample_probe
                        )
                    )
                ]
                for (probe, f) in probes
                    try
                        f()
                        f() # excluded warmups
                        trial=measure(f, 1)
                        n=clamp(ceil(Int, 0.020/max(trial.time, 1e-9)), 1, 64)
                        push!(jobs, (label, probe, f, n, summary))
                    catch err
                        row(
                            io,
                            file,
                            label,
                            probe,
                            0,
                            "FAIL",
                            0,
                            0,
                            0,
                            0,
                            0,
                            summary.selected_count,
                            summary.applied_count,
                            summary.issue_count,
                            sprint(showerror, err)
                        )
                    end
                end
                @assert sprint(show, ex)==original
            end
            for t = 1:7
                order=circshift(collect(eachindex(jobs)), t-1+process_index-1)
                for i in order
                    label, probe, f, n, summary=jobs[i]
                    GC.gc()
                    m=measure(f, n)
                    row(
                        io,
                        file,
                        label,
                        probe,
                        t,
                        "PASS",
                        n,
                        m.time,
                        m.bytes,
                        Base.gc_alloc_count(m.gcstats),
                        m.gctime,
                        summary.selected_count,
                        summary.applied_count,
                        summary.issue_count,
                        ""
                    )
                end
            end
            @assert sprint(show, ex)==original
        end
    end
end

mutable struct Counter
    count::UInt64
end
const PAYLOAD = "a,b\n" * join(("$i,$(2i)\n" for i = 1:64))
function csv_read(x)
    table=CSV.read(IOBuffer(PAYLOAD), DataFrame; ntasks = 1)
    @assert size(table)==(64, 2)
    UInt64(sum(table.a)+sum(table.b)) ⊻ x
end
function csv_write(x)
    io=IOBuffer()
    CSV.write(io, (a = collect(1:64), b = collect(2:2:128)))
    UInt64(sum(take!(io))) ⊻ x
end
function df_group(x)
    df=DataFrame(g = repeat(1:8, 8), v = collect(1:64))
    out=combine(groupby(df, :g), :v=>sum=>:total; threads = false)
    @assert sum(out.total)==2080 && nrow(out)==8
    UInt64(sum(out.total)) ⊻ x
end
function df_transform(x)
    df=DataFrame(a = collect(1:64), b = collect(2:2:128))
    out=transform(df, [:a, :b]=>ByRow(+)=>:total; threads = false)
    @assert sum(out.total)==6240
    UInt64(sum(out.total)) ⊻ x
end
function optim_solve(x)
    target=Float64(x % UInt64(7))/8
    objective(v) = sum(y->(y-target)^2, v)
    result=Optim.optimize(
        objective,
        [2.0, -1.0],
        Optim.NelderMead(),
        Optim.Options(iterations = 40, show_trace = false, store_trace = false)
    )
    @assert isfinite(Optim.minimum(result)) && Optim.minimum(result) < 0.01
    UInt64(round(Int, 1e8*Optim.minimum(result))) ⊻ UInt64(Optim.iterations(result)) ⊻ x
end

function wrapper(name, body, variant)
    # Entry execution advice: one event per wrapper operation, not library internals.
    ex=:(function $name(s::Counter, x::UInt64)
        ;$body;
    end)
    aspects =
        variant == :noop ?
        [
            Aspect(
                AJ.PointcutExecutionFunction(name),
                @AdviceBefore(jp -> :(() -> nothing))
            )
        ] :
        variant == :woven ?
        [
            Aspect(
                AJ.PointcutExecutionFunction(name),
                @AdviceBefore(jp -> :(() -> (s.count += UInt64(1))))
            )
        ] : Aspect[]
    if variant == :manual
        insert!(ex.args[2].args, 1, :(s.count += UInt64(1)))
    end
    diagnostics=WeaveDiagnostic[]
    code=isempty(aspects) ? ex : weave(ex, aspects; diagnostics, sym_prefix = name)
    if !isempty(aspects)
        totals=summarize_diagnostics(diagnostics)
        @assert totals.selected_count==1 && totals.applied_count==1 && totals.issue_count==0
    end
    Core.eval(@__MODULE__, code)
    getfield(@__MODULE__, name)
end
function batch(f::F, s, n) where F
    x=UInt64(17)
    for i = 1:n
        x=f(s, (x ⊻ (x >> 11))+UInt64(i))
    end
    (x, s.count)
end
batch_timed(f::F, s, n) where F = @timed batch(f, s, n)

function runtime_measure(output; check_only = false)
    cases=[
        ("csv_read", :csv_read),
        ("csv_write", :csv_write),
        ("df_group", :df_group),
        ("df_transform", :df_transform),
        ("optim_solve", :optim_solve)
    ]
    open(output, "w") do io
        row(
            io,
            "case",
            "category",
            "variant",
            "trial",
            "order",
            "iterations",
            "seconds",
            "bytes",
            "allocations",
            "gctime",
            "checksum",
            "counter",
            "target_achieved"
        )
        for (label, operation) in cases
            variants=[:baseline, :manual, :noop, :woven]
            functions=[
                wrapper(Symbol(label, "_", v), :($operation(x)), v) for v in variants
            ]
            for input in UInt64[0, 1, 17, typemax(UInt64)]
                values=[Base.invokelatest(f, Counter(0), input) for f in functions]
                @assert all(==(first(values)), values) (label, input, values)
            end
            checks=[Base.invokelatest(batch, f, Counter(0), 17) for f in functions]
            @assert checks[1][1]==checks[2][1]==checks[3][1]==checks[4][1]
            @assert last.(checks)==[0, 17, 0, 17]
            if check_only
                println("SEMANTIC_PASS ", label)
                flush(stdout)
                continue
            end
            for f in functions
                Base.invokelatest(batch_timed, f, Counter(0), 2)
                Base.invokelatest(batch_timed, f, Counter(0), 2)
            end
            n=1
            while n < 65536
                calibration=Base.invokelatest(batch_timed, functions[1], Counter(0), n)
                calibration.time >= 0.020 && break
                n*=2
            end
            for trial = 1:9
                order=circshift(collect(1:4), (trial-1)%4)
                for (position, i) in enumerate(order)
                    state=Counter(0)
                    GC.gc()
                    # invokelatest is outside the timed specialized barrier.
                    m=Base.invokelatest(batch_timed, functions[i], state, n)
                    @assert state.count==(i in (2, 4) ? n : 0)
                    row(
                        io,
                        label,
                        "library_boundary",
                        variants[i],
                        trial,
                        position,
                        n,
                        m.time,
                        m.bytes,
                        Base.gc_alloc_count(m.gcstats),
                        m.gctime,
                        m.value[1],
                        m.value[2],
                        m.time>=0.020
                    )
                end
            end
            println("RUNTIME_PASS ", label, " repetitions=", n)
            flush(stdout)
        end
    end
end

function internal_feasibility(output)
    candidates=[
        (
            "CSV",
            "CSV.jl/src/tables.jl",
            "_unescapedlength",
            (collect(codeunits("a\"\"bc")), 1, 5, UInt8('"'), UInt8('"'))
        ),
        ("DataFrames", "DataFrames.jl/src/other/utils.jl", "split_indices", (64, 8)),
        (
            "Optim",
            "Optim.jl/src/utilities/assess_convergence.jl",
            "Linfdist",
            ([1.0, 3.0], [2.0, 1.0])
        )
    ]
    open(output, "w") do io
        row(
            io,
            "library",
            "path",
            "start_line",
            "end_line",
            "excerpt_sha256",
            "status",
            "selected",
            "applied",
            "baseline_value",
            "woven_value",
            "counter",
            "bindings",
            "error"
        )
        for (lib, relative, name, args) in candidates
            path=joinpath(ROOT, ".sample", relative)
            text=read(path, String)
            start=findfirst("function "*name*"(", text)
            try
                isnothing(start) && error("candidate declaration absent")
                ex, next=Meta.parse(text, first(start); greedy = true)
                excerpt=text[first(start):prevind(text, next)]
                startline=count(==('\n'), text[1:prevind(text, first(start))])+1
                endline=startline+count(==('\n'), excerpt)
                baseline=Module(gensym(:InternalBaseline))
                woven=Module(gensym(:InternalWoven))
                for mod in (baseline, woven)
                    Core.eval(mod, :(const Broadcast=Base.Broadcast))
                    Core.eval(mod, :(const split_to_chunks=$(DataFrames.split_to_chunks)))
                    Core.eval(mod, :(const internal_count=Ref(0)))
                end
                advice=@AdviceBefore(jp -> :(() -> (internal_count[] += 1)))
                diagnostics=WeaveDiagnostic[]
                transformed=weave(
                    ex,
                    [Aspect(AJ.PointcutExecutionFunction(Symbol(name)), advice)];
                    diagnostics,
                    sym_prefix = :internal_probe
                )
                totals=summarize_diagnostics(diagnostics)
                @assert totals.selected_count==1 &&
                        totals.applied_count==1 &&
                        totals.issue_count==0
                Core.eval(baseline, ex)
                Core.eval(woven, transformed)
                a=Base.invokelatest(getfield(baseline, Symbol(name)), args...)
                b=Base.invokelatest(getfield(woven, Symbol(name)), args...)
                lib=="DataFrames" && ((a, b)=(collect(a), collect(b)))
                original=Base.invokelatest(
                    getfield(
                        lib=="CSV" ? CSV : lib=="DataFrames" ? DataFrames : Optim,
                        Symbol(name)
                    ),
                    args...
                )
                lib=="DataFrames" && (original=collect(original))
                @assert a==b==original
                @assert getfield(woven, :internal_count)[]==1
                row(
                    io,
                    lib,
                    relative,
                    startline,
                    endline,
                    bytes2hex(sha256(excerpt)),
                    "PASS",
                    totals.selected_count,
                    totals.applied_count,
                    repr(a),
                    repr(b),
                    1,
                    "Base.Broadcast; DataFrames.split_to_chunks; internal_count Ref; original declaration name; fresh modules",
                    ""
                )
            catch err
                row(
                    io,
                    lib,
                    relative,
                    "",
                    "",
                    "",
                    "FAIL",
                    "",
                    "",
                    "",
                    "",
                    "",
                    "",
                    sprint(showerror, err)
                )
            end
        end
    end
end

function internal_callable(lib, f::F) where F
    if lib=="CSV"
        (s, x)->begin
            buf=collect(codeunits(isodd(x) ? "a\"\"bc" : "ab\"\"c"))
            UInt64(f(buf, 1, length(buf), UInt8('"'), UInt8('"'))) ⊻ x
        end
    elseif lib=="DataFrames"
        (s, x)->UInt64(sum(length, f(64+Int(x%UInt64(17)), 8))) ⊻ x
    else
        (s, x)->UInt64(round(Int, 16*f([Float64(x%UInt64(7)), 3.0], [2.0, 1.0]))) ⊻ x
    end
end

function internal_runtime(output; check_only = false)
    candidates=[
        ("CSV", "CSV.jl/src/tables.jl", "_unescapedlength"),
        ("DataFrames", "DataFrames.jl/src/other/utils.jl", "split_indices"),
        ("Optim", "Optim.jl/src/utilities/assess_convergence.jl", "Linfdist")
    ]
    open(output, "a") do io
        for (lib, relative, name) in candidates
            text=read(joinpath(ROOT, ".sample", relative), String)
            start=findfirst("function "*name*"(", text)
            original, _=Meta.parse(text, first(start); greedy = true)
            functions=[]
            counters=[]
            variants=[:baseline, :manual, :noop, :woven]
            for variant in variants
                mod=Module(gensym(:InternalRuntime))
                counter=Ref(0)
                Core.eval(mod, :(const internal_count=$counter))
                Core.eval(mod, :(const Broadcast=Base.Broadcast))
                Core.eval(mod, :(const split_to_chunks=$(DataFrames.split_to_chunks)))
                ex=deepcopy(original)
                if variant==:manual
                    insert!(ex.args[2].args, 1, :(internal_count[] += 1))
                elseif variant in (:noop, :woven)
                    advice=variant==:noop ? (@AdviceBefore(jp -> :(() -> nothing))) :
                           (@AdviceBefore(jp -> :(() -> (internal_count[] += 1))))
                    diagnostics=WeaveDiagnostic[]
                    ex=weave(
                        ex,
                        [Aspect(AJ.PointcutExecutionFunction(Symbol(name)), advice)];
                        diagnostics,
                        sym_prefix = :internal_runtime
                    )
                    totals=summarize_diagnostics(diagnostics)
                    @assert totals.selected_count==1 &&
                            totals.applied_count==1 &&
                            totals.issue_count==0
                end
                Core.eval(mod, ex)
                push!(functions, internal_callable(lib, getfield(mod, Symbol(name))))
                push!(counters, counter)
            end
            source_module=lib=="CSV" ? CSV : lib=="DataFrames" ? DataFrames : Optim
            source_callable=internal_callable(lib, getfield(source_module, Symbol(name)))
            for input in UInt64[0, 1, 17, typemax(UInt64)]
                expected=Base.invokelatest(source_callable, Counter(0), input)
                for i = 1:4
                    counters[i][]=0
                    @assert Base.invokelatest(functions[i], Counter(0), input)==expected
                    @assert counters[i][]==(i in (2, 4) ? 1 : 0)
                end
            end
            checks=[]
            for i = 1:4
                counters[i][]=0
                push!(checks, Base.invokelatest(batch, functions[i], Counter(0), 17)[1])
                @assert counters[i][]==(i in (2, 4) ? 17 : 0)
                for _ = 1:2
                    Base.invokelatest(batch_timed, functions[i], Counter(0), 17)
                end
            end
            @assert all(==(checks[1]), checks)
            if check_only
                println("INTERNAL_SEMANTIC_PASS ", lib)
                flush(stdout)
                continue
            end
            n=1
            while n<65536
                counters[1][]=0
                calibration=Base.invokelatest(batch_timed, functions[1], Counter(0), n)
                calibration.time>=0.020 && break
                n*=2
            end
            for trial = 1:9
                for (position, i) in enumerate(circshift(collect(1:4), (trial-1)%4))
                    counters[i][]=0
                    state=Counter(0)
                    GC.gc()
                    m=Base.invokelatest(batch_timed, functions[i], state, n)
                    @assert counters[i][]==(i in (2, 4) ? n : 0)
                    row(
                        io,
                        "internal_"*lowercase(lib),
                        "extracted_helper",
                        variants[i],
                        trial,
                        position,
                        n,
                        m.time,
                        m.bytes,
                        Base.gc_alloc_count(m.gcstats),
                        m.gctime,
                        m.value[1],
                        counters[i][],
                        m.time>=0.020
                    )
                end
            end
            println("INTERNAL_RUNTIME_PASS ", lib, " repetitions=", n)
            flush(stdout)
        end
    end
end

function main()
    VERSION == v"1.13.1" || error("Julia 1.13.1 is required, found $(VERSION)")
    BLAS.set_num_threads(1)
    println(
        "ENV|",
        VERSION,
        "|",
        Sys.KERNEL,
        "|",
        Sys.CPU_NAME,
        "|threads=",
        Threads.nthreads(),
        "|blas=",
        BLAS.get_num_threads(),
        "|pid=",
        getpid()
    )
    for m in (AJ, CSV, DataFrames, Optim)
        println("PACKAGE|", nameof(m), "|", pkgversion(m), "|", pathof(m))
    end
    println("POINTCUT|", repr(MATCH), "|sha256=", bytes2hex(sha256(repr(MATCH))))
    println(
        "NO_MATCH_POINTCUT|",
        repr(NOMATCH),
        "|sha256=",
        bytes2hex(sha256(repr(NOMATCH)))
    )
    println("ADVICE_SOURCE|", repr(:(@AdviceBefore(jp -> :(() -> nothing)))))
    println(
        "GC enabled; full GC before measured batches; GC time retained; normal JIT; warmups excluded"
    )
    mode=ARGS[1]
    if mode=="census"
        census(ARGS[2], ARGS[3])
    elseif mode=="source"
        source_measure(ARGS[2], ARGS[3], length(ARGS)>=4 ? parse(Int, ARGS[4]) : 1)
    elseif mode=="runtime"
        runtime_measure(ARGS[2])
        internal_runtime(ARGS[2])
    elseif mode=="internal"
        internal_feasibility(ARGS[2])
    elseif mode=="check"
        runtime_measure(ARGS[2]; check_only = true)
        internal_runtime(ARGS[2]; check_only = true)
    elseif mode=="measure"
        source_measure(ARGS[2], ARGS[3]*".source.csv", parse(Int, ARGS[4]))
        runtime_measure(ARGS[3]*".runtime.csv")
        internal_runtime(ARGS[3]*".runtime.csv")
    else
        error("unknown mode")
    end
end
if abspath(PROGRAM_FILE)==@__FILE__
    main()
end
