# Independent, overlapping probes, NOT an additive decomposition of weave.
# julia --startup-file=no --project=<package-root> benchmark/weave_stages.jl out.csv
using AspectWeaver
using Profile
const AJ = AspectWeaver
const STAGE_CASES = [
    (name = "large", width = 1000, aspects = 1, matches = true),
    (name = "many_aspects", width = 100, aspects = 20, matches = true),
    (name = "no_match", width = 1000, aspects = 20, matches = false)
]

stage_nodes(x) = x isa Expr ? 1 + sum(stage_nodes, x.args; init = 0) : 1
function stage_fixture(c)
    input = Expr(:toplevel, [Expr(:call, :identity, i) for i = 1:c.width]...)
    aspects = [
        Aspect(
            @PointcutCallFunction(c.matches ? :identity : :missing),
            @AdviceBefore(jp -> :(() -> nothing))
        ) for _ = 1:c.aspects
    ]
    input, aspects
end
function prepare_stage(input)
    prepared = AJ.Weaving.pre_weave(pwd(), true)(deepcopy(input))
    Expr(:toplevel, AJ.Weaving.top_statements(prepared)...)
end
function query_stage(index, aspects)
    queries = Dict{String, Vector{Tuple{Tuple, AJ.Weaving.ExprType}}}()
    for a in aspects
        xpath = AJ.to_xpath(a.pointcut)
        get!(queries, xpath) do
            AJ.Weaving.selected_occurrences(index, xpath)
        end
    end
    queries
end
# The route weave takes for built-in pointcuts: one walk with predicates, no XML.
walk_index_stage(prepared, aspects) =
    AJ.Weaving.structure_index(prepared; plan = something(AJ.Weaving.walk_plan(aspects)))
function walk_query_stage(index, aspects)
    queries = Dict{Any, Vector{Int}}()
    Dict(
        a.pointcut => AJ.Weaving.selected_occurrences(index, a.pointcut, queries) for
        a in aspects
    )
end
# Deliberately only aggregation: excludes validation, diagnostics and insertion.
function aggregate_info(aspects, queries)
    selected = Dict{Tuple, AJ.Weaving.AdviceInfoSet}()
    for a in aspects
        for (position, kind) in queries[AJ.to_xpath(a.pointcut)]
            param = AJ.Weaving.to_joinpoint_param(kind)
            if haskey(selected, position)
                AJ.Weaving.appendadviceinfo!(
                    selected[position],
                    a.advices,
                    a.pointcut,
                    param
                )
            else
                selected[position] = AJ.Weaving.AdviceInfoSet(a.advices, a.pointcut, param)
            end
        end
    end
    selected
end
function stage_check(c)
    input, aspects = stage_fixture(c)
    original = deepcopy(input)
    diagnostics = WeaveDiagnostic[]
    output = weave(input, aspects; diagnostics, sym_prefix = :stage_probe)
    @assert input == original
    @assert sum(d.selected_count for d in diagnostics; init = 0) ==
            (c.matches ? c.width*c.aspects : 0)
    @assert Core.eval(@__MODULE__, output) == c.width
    prepared = prepare_stage(input)
    selected = AJ.Weaving.weaver(aspects)(prepared)
    emitted = selected === prepared ? prepared : AJ.Weaving.emit(selected, :stage_probe)
    cleaned = AJ.Weaving.post_weave()(emitted)
    @assert Core.eval(@__MODULE__, cleaned) == c.width
    input, aspects, prepared, selected
end

function profile_whole(path, input, aspects; calls = 12)
    # Fixed call count bounds the work. Samples include GC/runtime frames and
    # nested stages overlap; sample presence is attribution, not exclusive time.
    Profile.clear()
    Profile.@profile for _ = 1:calls
        weave(input, aspects)
    end
    data = Profile.fetch()
    flat = sprint(io -> Profile.print(io; format = :flat, sortedby = :count, C = true))
    open(path, "w") do io
        println(
            io,
            "unmodified weave; fixed calls=",
            calls,
            "; raw buffer entries=",
            length(data)
        )
        println(
            io,
            "Sampling attribution only; inclusive frames overlap; short stages may have no samples."
        )
        println(
            io,
            "prepare_ast=pre_weave; index_ast_xml=structure_index; xpath=selected_occurrences/findall or walk predicates (select.jl); info=AdviceInfoSet/appendadviceinfo!/to_joinpoint_param; emit=emit; weaver includes several stages."
        )
        print(io, flat)
        println(
            io,
            "\nFRAME CLASSIFICATION (inclusive count rows, overlapping; unresolved/other rows remain above):"
        )
        for (label, tokens) in [
            ("prepare_ast", ["preprocess.jl", "pre_weave"]),
            (
                "index_ast_xml_or_xpath",
                ["findpath.jl", "select.jl", "structure_index", "selected_occurrences"]
            ),
            ("info", ["adviceinfo.jl", "to_joinpoint_param"]),
            ("emit", ["emit.jl"]),
            ("selection_inclusive", ["weaver.jl"])
        ]
            rows = filter(
                line -> any(token -> occursin(token, line), tokens),
                split(flat, '\n')
            )
            println(
                io,
                label,
                ": ",
                isempty(rows) ? "NO RESOLVED SAMPLES (not evidence of zero cost)" :
                join(rows, "\n")
            )
        end
        println(io, "\nTREE (inclusive sample counts, no exclusive partition):")
        Profile.print(io; format = :tree, C = true)
    end
    # Preserve raw addresses together with Julia's symbolized report; addresses
    # alone are not portable to another process/runtime.
    open(path*".raw.txt", "w") do io
        foreach(x -> println(io, x), data)
    end
end

function run_stages(path; samples = 5, warmup = 2, smoke = false)
    println("Julia=", VERSION, " package=", pathof(AJ), " project=", Base.active_project())
    println(
        "threads=",
        Threads.nthreads(),
        " cpu=",
        Sys.CPU_NAME,
        " word_size=",
        Sys.WORD_SIZE,
        " bindir=",
        Sys.BINDIR
    )
    println(
        "Independent probes overlap. index_ast_xml combines AST classification/XML. aggregate_info excludes validation/diagnostics/insertion. Never sum/subtract rows."
    )
    println(
        "weave selects built-in pointcuts by index_ast_walk/select_walk_per_input; index_ast_xml/xpath_cached_per_input measure the XML route kept for XPath and extension pointcuts."
    )
    println(
        "emit_or_no_match_bypass follows weave's skip when selected===prepared; no-match row measures bypass, not emitter traversal."
    )
    # Semantic-only dimensions: empty aspect fast path and nested expressions.
    empty_input = :(identity(identity(7)))
    @assert Core.eval(@__MODULE__, weave(empty_input, Aspect[])) == 7
    nested = Aspect(@PointcutCallFunction(:identity), @AdviceBefore(jp -> :(() -> nothing)))
    @assert Core.eval(@__MODULE__, weave(empty_input, [nested])) == 7
    open(path, "w") do io
        println(
            io,
            "case,probe,sample,seconds,bytes,allocations,gctime,input_nodes,result_count,pid"
        )
        for c in STAGE_CASES
            input, aspects, prepared, selected = stage_check(c)
            index = AJ.Weaving.structure_index(prepared)
            queries = query_stage(index, aspects)
            walk_index = walk_index_stage(prepared, aspects)
            walk_queries = walk_query_stage(walk_index, aspects)
            @assert all(
                a ->
                    first.(walk_queries[a.pointcut]) ==
                    first.(queries[AJ.to_xpath(a.pointcut)]),
                aspects
            )
            walk_count = length(walk_index.occurrences)
            original = deepcopy(input)
            prepared_original = deepcopy(prepared)
            selected_repr = sprint(show, selected)
            index_count = length(index.occurrences)
            query_counts = Dict(k => length(v) for (k, v) in queries)
            probes = [
                ("end_to_end", () -> weave(input, aspects)),
                ("prepare_ast", () -> prepare_stage(input)),
                ("index_ast_xml", () -> AJ.Weaving.structure_index(prepared)),
                ("xpath_cached_per_input", () -> query_stage(index, aspects)),
                ("index_ast_walk", () -> walk_index_stage(prepared, aspects)),
                ("select_walk_per_input", () -> walk_query_stage(walk_index, aspects)),
                ("aggregate_info_only", () -> aggregate_info(aspects, queries)),
                ("selection_insert_inclusive", () -> AJ.Weaving.weaver(aspects)(prepared)),
                (
                    "emit_or_no_match_bypass",
                    () ->
                        selected === prepared ? prepared :
                        AJ.Weaving.emit(selected, :stage_probe)
                )
            ]
            for (name, probe) in probes
                for _ = 1:warmup
                    probe()
                end
                first_count = nothing
                for sample = 1:samples
                    GC.gc()
                    t = @timed probe()
                    result_count =
                        t.value isa Expr ? stage_nodes(t.value) :
                        t.value isa NamedTuple && hasproperty(t.value, :occurrences) ?
                        length(t.value.occurrences) : length(t.value)
                    isnothing(first_count) ? (first_count=result_count) :
                    (@assert result_count == first_count)
                    println(
                        io,
                        join(
                            (
                                c.name,
                                name,
                                sample,
                                t.time,
                                t.bytes,
                                Base.gc_alloc_count(t.gcstats),
                                t.gctime,
                                stage_nodes(input),
                                result_count,
                                getpid()
                            ),
                            ','
                        )
                    )
                end
                @assert input == original && prepared == prepared_original
                @assert sprint(show, selected) == selected_repr
                @assert length(index.occurrences) == index_count
                @assert length(walk_index.occurrences) == walk_count
                @assert Dict(k => length(v) for (k, v) in queries) == query_counts
            end
            flush(io)
            c.name == "many_aspects" &&
                !smoke &&
                profile_whole(path*".profile.txt", input, aspects)
        end
    end
    println("SEMANTICS PASS: 3 timed + empty/nested semantic-only fixtures")
end
if abspath(PROGRAM_FILE) == @__FILE__
    smoke = "--smoke" in ARGS
    paths = filter(x -> !startswith(x, "--"), ARGS)
    run_stages(
        isempty(paths) ? "weave_stages.csv" : paths[1];
        samples = smoke ? 1 : 5,
        warmup = smoke ? 1 : 2,
        smoke
    )
end
