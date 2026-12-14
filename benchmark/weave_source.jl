# Real-source and reuse weave benchmark; see benchmark/README.md for the protocol.
#   julia --startup-file=no --project=. benchmark/weave_source.jl output.csv \
#       [--weaving-src DIR] [--sample-root DIR] [--only REGEX]
#   julia --startup-file=no --project=. benchmark/weave_source.jl --summarize \
#       summary.csv run1.csv run2.csv run3.csv
using AspectWeaver, SHA
using Statistics: median

include(joinpath(@__DIR__, "..", "test", "support", "generated_names.jl"))

const BEFORE = @AdviceBefore(jp -> :(() -> nothing))
const SAMPLE_LIBRARIES = ("CSV.jl", "DataFrames.jl", "Optim.jl")
const PREVIEW_REPEATS = 5
const SAMPLES = 9
const WARMUP = 3

# Fixture: every .jl file under `dir`, sorted by relative path, with `include(...)`
# calls removed at every depth. File names in line nodes are relative paths, so the
# output hash does not depend on where the fixed source copy lives.
isinclude(x) = Meta.isexpr(x, :call) && !isempty(x.args) && x.args[1] === :include
function strip_includes(x)
    x isa Expr || return x
    args = Any[]
    for a in x.args
        if isinclude(a)
            x.head in (:toplevel, :block) || push!(args, nothing)
        else
            push!(args, strip_includes(a))
        end
    end
    Expr(x.head, args...)
end
function source_fixture(dir)
    files = String[]
    for (root, _, names) in walkdir(dir), name in names
        endswith(name, ".jl") && push!(files, joinpath(root, name))
    end
    rel = sort!([replace(relpath(f, dir), '\\' => '/') for f in files])
    statements = Any[]
    for file in rel
        parsed = Meta.parseall(read(joinpath(dir, file), String); filename = file)
        any(a -> Meta.isexpr(a, (:error, :incomplete)), parsed.args) &&
            error("parse error in $file")
        append!(statements, strip_includes(parsed).args)
    end
    Expr(:toplevel, statements...), length(rel)
end

function nested_fixture(width = 20, depth = 10)
    expressions = Any[]
    for i = 1:width
        ex = i
        for _ = 1:depth
            ex = Expr(:call, :identity, ex)
        end
        push!(expressions, ex)
    end
    Expr(:toplevel, expressions...)
end

# Small executable code holding a large quoted literal: the `src/weaving` fixture as the
# value of a constant. `extra` adds statements to the executable part.
quoted_data_fixture(source, extra...) = Expr(
    :toplevel,
    nested_fixture(20, 3).args...,
    extra...,
    Expr(:const, Expr(:(=), :QUOTED_DATA, Expr(:quote, Expr(:block, source.args...))))
)
quoted_generated() = :(@generated quoted_generated_marker(x) = :(x))

# A leaf with its own `extract`, so the index is built as XML.
struct QuotedDataToken end
AspectWeaver.extract(
    ::QuotedDataToken,
    parent = nothing,
    argindex = 1;
    do_callback = false
) = nothing

call_push() = [Aspect(@PointcutCallFunction(:push!), BEFORE)]
# A large input with few selections: `src/weaving` calls `pushfirst!` at two places.
call_few() = [Aspect(@PointcutCallFunction(:pushfirst!), BEFORE)]
call_identity() = [Aspect(@PointcutCallFunction(:identity), BEFORE)]
exec_all() = [Aspect(@PointcutExecutionFunction(nothing), BEFORE)]
# Every node kind that builds native copies: calls, function definitions, assignments,
# references, loops, generators, modules and structs. Calls use XPath because advice on
# an inner fused broadcast throws even with strict=false; dotted and parallel calls are
# the only calls left out.
const NONDOTTED_CALLS = "//call[not(@parallel='true') and not(starts-with(@name, '.'))]"
select_everything() = [
    Aspect(@PointcutXPath(NONDOTTED_CALLS), BEFORE),
    Aspect(@PointcutExecutionFunction(nothing), BEFORE),
    Aspect(@PointcutAssignment(nothing), BEFORE),
    Aspect(@PointcutReference(nothing), BEFORE),
    Aspect(@PointcutFor(), BEFORE),
    Aspect(@PointcutGenerator(), BEFORE),
    Aspect(@PointcutModule(nothing), BEFORE),
    Aspect(@PointcutStruct(nothing), BEFORE)
]

# Distinct exact names for the many-pointcut cases: the function names the fixture
# defines, sorted, then names that occur nowhere when the fixture has too few.
function defined_names!(names, x)
    x isa Expr || return names
    if x.head in (:function, :(=)) && !isempty(x.args)
        signature = x.args[1]
        while Meta.isexpr(signature, (:where, :(::))) && !isempty(signature.args)
            signature = signature.args[1]
        end
        Meta.isexpr(signature, :call) &&
            !isempty(signature.args) &&
            signature.args[1] isa Symbol &&
            push!(names, signature.args[1])
    end
    foreach(a -> defined_names!(names, a), x.args)
    names
end
function exact_names(source, count)
    names = sort!(collect(defined_names!(Set{Symbol}(), source)))
    absent = 0
    while length(names) < count
        push!(names, Symbol("absent_name_", absent += 1))
    end
    names[1:count]
end
const MANY_POINTCUTS = (
    call = name -> AspectWeaver.Weaving.PointcutCallFunction(name),
    call_argc = name -> AspectWeaver.Weaving.PointcutCallFunction(name, 1),
    exec = name -> AspectWeaver.PointcutExecutionFunction(name),
    exec_args = name -> AspectWeaver.PointcutExecutionFunction(name, [AAny()])
)
many_aspects(pointcut, names) = () -> [Aspect(pointcut(name), BEFORE) for name in names]

# Filtered calls on the XML index with K built-in conditions; each narrows the previous.
const XML_FILTERS = (
    Broadcasting(false),
    NamePrefix(""),
    NamePrefix("p"),
    NamePrefix("pu"),
    NamePrefix("pus"),
    NamePrefix("push")
)
xml_filtered(k) =
    () -> [Aspect(FilteredPointcut(@PointcutXPath("//call"), XML_FILTERS[1:k]), BEFORE)]

# M composite pointcuts on the XML index; the shared ones all use `//call` as `p`.
const XML_SHARED = (
    and = (p, q, _) -> p & q,
    or = (p, q, _) -> q | p,
    except = (p, q, _) -> Except(p, q),
    unshared = (_, q, name) -> q | AspectWeaver.PointcutExecutionFunction(name)
)
xml_composites(combine, names) =
    () -> [
        Aspect(
            combine(
                @PointcutXPath("//call"),
                AspectWeaver.Weaving.PointcutCallFunction(name),
                name
            ),
            BEFORE
        ) for name in names
    ]

# Function definitions nested `depth` deep, each holding `width` `identity` calls.
function within_fixture(depth = 300, width = 20)
    ex = nothing
    for d = depth:-1:1
        body = Any[Expr(:call, :identity, i) for i = 1:width]
        isnothing(ex) || push!(body, ex)
        ex = Expr(:function, Expr(:call, Symbol(:within_f, d), :x), Expr(:block, body...))
    end
    Expr(:toplevel, ex)
end
within_selector(scope) =
    () -> [
        Aspect(
            AspectWeaver.Weaving.PointcutCallFunction(:identity) &
            AspectWeaver.Within(scope),
            BEFORE
        )
    ]
# A scope selecting nothing, the outermost definition, and every definition inside it.
const WITHIN_SCOPES = (
    absent = AspectWeaver.PointcutExecutionFunction(:within_absent),
    outer = AspectWeaver.PointcutExecutionFunction(:within_f1),
    nested = AspectWeaver.PointcutExecutionFunction(nothing) &
             AspectWeaver.Within(AspectWeaver.PointcutExecutionFunction(:within_f1))
)

# `chains` call chains nested `depth` deep; each level also holds a leaf call, and the
# innermost call of each chain is `deep_target`. Positions of all calls total about
# `chains * depth^2` coordinates, though few calls are selected.
function deep_fixture(depth, chains)
    expressions = Any[]
    for c = 1:chains
        ex = Expr(:call, :deep_target, c)
        for d = 1:depth
            ex = Expr(:call, :deep_step, Expr(:call, :deep_leaf, d), ex)
        end
        push!(expressions, ex)
    end
    Expr(:toplevel, expressions...)
end
# Every call is extracted: by the XML index, or by an unnamed call pointcut on the walk.
const DEEP_SELECTORS = (
    xml_few = @PointcutXPath("//call[@name='deep_target']"),
    walk_few = FilteredPointcut(
        AspectWeaver.Weaving.PointcutCallFunction(nothing),
        (NamePrefix("deep_t"),)
    ),
    walk_all = AspectWeaver.Weaving.PointcutCallFunction(nothing)
)
deep_selector(pointcut) = () -> [Aspect(pointcut, BEFORE)]

# Explicit non-mutation check: every Expr object, head, argument count and leaf must
# be identical (`===`) to what it was before measurement.
snapshot(x) = x isa Expr ? (x, x.head, Any[snapshot(a) for a in x.args]) : (x,)
function unchanged(x, s)
    x === s[1] || return false
    x isa Expr || return true
    x.head === s[2] && length(x.args) == length(s[3]) || return false
    all(i -> unchanged(x.args[i], s[3][i]), eachindex(x.args))
end

# Semantic hash: generated names renamed in order of first appearance; literals and
# names of the original source (`originals`) are kept (see test/support).
semantic_hash(x, originals = Set{Symbol}()) = bytes2hex(
    sha256(repr(GeneratedNames.rename_generated(x, GeneratedNames.Renamer(originals))))
)
node_count(x) = x isa Expr ? 1 + sum(node_count, x.args; init = 0) : 1

function occurrence_text(selection)
    io = IOBuffer()
    for o in selection.occurrences
        println(io, o.id, ' ', o.path, ' ', o.kind, ' ', o.expression_type, ' ', o.location)
    end
    println(io, selection.guarded)
    String(take!(io))
end

# A case returns: input to protect, a function run once per sample that returns the
# value to hash, and a function that reports (selected, issues) outside measurement.
# `bare` measures `weave` without a diagnostics array; the census still collects one.
function weave_case(input, aspects; dir, strict, bare = false)
    run() =
        bare ? weave(input, aspects; dir, strict) :
        weave(input, aspects; dir, strict, diagnostics = WeaveDiagnostic[])
    function census()
        diagnostics = WeaveDiagnostic[]
        weave(input, aspects; dir, strict, diagnostics)
        selected = sum(d.selected_count for d in diagnostics; init = 0)
        issues = count(d -> !(d.kind in (:matched, :no_match)), diagnostics)
        selected, issues
    end
    (; input, run, census, ops = 1)
end

# `detail=:summary` stores no AST, so its hashed value is the summary.
function preview_case(input, aspects; dir, strict, detail = :full)
    context = prepare_inspection_context(input; dir, strict)
    function run()
        local preview
        for _ = 1:PREVIEW_REPEATS
            preview =
                preview_weave(context, aspects; diagnostics = WeaveDiagnostic[], detail)
        end
        detail === :summary ? preview.summary : preview.after
    end
    function census()
        preview = preview_weave(context, aspects; detail)
        selected =
            detail === :full ?
            sum(s -> length(s.occurrences), preview.selections; init = 0) :
            preview.summary.selected_count
        issues = count(d -> !(d.kind in (:matched, :no_match)), preview.diagnostics)
        selected, issues
    end
    (; input, run, census, ops = PREVIEW_REPEATS, context)
end

function select_case(input, selector; dir, strict)
    context = prepare_inspection_context(input; dir, strict)
    function run()
        local selection
        for _ = 1:PREVIEW_REPEATS
            selection = select_joinpoints(context, selector)
        end
        occurrence_text(selection)
    end
    census() = (length(select_joinpoints(context, selector).occurrences), 0)
    (; input, run, census, ops = PREVIEW_REPEATS, context)
end

# Selection on a prebuilt XML index with a fresh query cache per repetition.
function xml_select_case(input, pointcut)
    index = AspectWeaver.Weaving.structure_index(input)
    selected() = first.(AspectWeaver.Weaving.selected_occurrences(index, pointcut))
    function run()
        local positions
        for _ = 1:PREVIEW_REPEATS
            positions = selected()
        end
        positions
    end
    census() = (length(selected()), 0)
    (; input, run, census, ops = PREVIEW_REPEATS)
end

# Occurrence numbers selected on a prebuilt walk or XML index with a fresh query cache
# per repetition. Numbers instead of positions keep deep positions out of the time.
function id_select_case(input, pointcut, walk)
    W = AspectWeaver.Weaving
    plan = walk ? W.WalkPlan() : nothing
    walk && (W.plan_pointcut!(plan, pointcut) || error("not walkable"))
    index = W.structure_index(input; plan)
    queries() = walk ? Dict{Any, Vector{Int}}() : Dict{Any, Vector{W.EzXML.Node}}()
    selected() = map(W.occurrence_id, W.select_occurrences!(index, pointcut, queries()))
    function run()
        local ids
        for _ = 1:PREVIEW_REPEATS
            ids = selected()
        end
        ids
    end
    census() = (length(selected()), 0)
    (; input, run, census, ops = PREVIEW_REPEATS)
end

# Selection of every aspect's pointcut on a prebuilt XML index with one query cache
# shared by the aspects, fresh per repetition.
function xml_select_many_case(input, aspects)
    index = AspectWeaver.Weaving.structure_index(input)
    function selected()
        queries = Dict{Any, Vector{AspectWeaver.Weaving.EzXML.Node}}()
        [
            first.(AspectWeaver.Weaving.selected_occurrences(index, a.pointcut, queries))
            for a in aspects
        ]
    end
    function run()
        local positions
        for _ = 1:PREVIEW_REPEATS
            positions = selected()
        end
        positions
    end
    census() = (sum(length, selected()), 0)
    (; input, run, census, ops = PREVIEW_REPEATS)
end

# `structure_index` alone, as XML or as the walk an unnamed call pointcut plans.
function index_case(input, walk)
    W = AspectWeaver.Weaving
    plan = walk ? W.WalkPlan() : nothing
    walk && W.plan_pointcut!(plan, AspectWeaver.Weaving.PointcutCallFunction(nothing))
    function run()
        local count
        for _ = 1:PREVIEW_REPEATS
            count = length(W.structure_index(input; plan).occurrences)
        end
        count
    end
    census() = (0, 0)
    (; input, run, census, ops = PREVIEW_REPEATS)
end

function parse_arguments(args)
    output = nothing
    weaving = joinpath(@__DIR__, "..", "src", "weaving")
    samples = joinpath(@__DIR__, "..", ".sample")
    pattern = r""
    i = 1
    while i <= length(args)
        if args[i] == "--weaving-src"
            weaving = args[i+1]
            i += 2
        elseif args[i] == "--sample-root"
            samples = args[i+1]
            i += 2
        elseif args[i] == "--only"
            pattern = Regex(args[i+1])
            i += 2
        else
            output = args[i]
            i += 1
        end
    end
    something(output, joinpath(@__DIR__, "weave_source.csv")),
    abspath(weaving),
    abspath(samples),
    pattern
end

spec(name, fixture, dir, files, kind, input, aspects, strict) =
    (; name, fixture, dir, files, kind, input, aspects, strict)

function case_specs(weaving, samples)
    specs = Any[]
    source, files = source_fixture(weaving)
    weaving_spec(name, kind, aspects, strict) =
        spec(name, "src/weaving", weaving, files, kind, source, aspects, strict)
    push!(specs, weaving_spec("weaving_call_push", :weave, call_push, true))
    push!(specs, weaving_spec("weaving_call_few", :weave, call_few, true))
    push!(specs, weaving_spec("weaving_exec_all", :weave, exec_all, true))
    for library in SAMPLE_LIBRARIES
        dir = joinpath(samples, library, "src")
        name = replace(library, ".jl" => "")
        fixture = "$library/src"
        if isdir(dir)
            sample, count = source_fixture(dir)
        else
            sample, count = nothing, 0
        end
        kind = isdir(dir) ? :weave : :not_run
        for (suffix, aspects) in (("call_push", call_push), ("exec_all", exec_all))
            push!(
                specs,
                spec("$(name)_$suffix", fixture, dir, count, kind, sample, aspects, false)
            )
        end
    end
    nested = nested_fixture()
    push!(
        specs,
        spec("nested_20x10", "synthetic", pwd(), 0, :weave, nested, call_identity, true)
    )
    push!(specs, weaving_spec("worst_select_all", :weave, select_everything, false))
    quoted(name, aspects, extra...) = push!(
        specs,
        spec(
            name,
            "synthetic+src/weaving",
            weaving,
            files,
            :weave,
            quoted_data_fixture(source, extra...),
            aspects,
            false
        )
    )
    quoted("quoted_data_small_code", call_identity)
    quoted("quoted_data_small_code_exec", exec_all)
    quoted("quoted_data_generated", exec_all, quoted_generated())
    quoted(
        "quoted_data_extension",
        call_identity,
        Expr(:call, :identity, QuotedDataToken())
    )
    push!(specs, weaving_spec("weaving_exec_all_bare", :weave_bare, exec_all, true))
    push!(
        specs,
        weaving_spec("worst_select_all_bare", :weave_bare, select_everything, false)
    )
    push!(specs, weaving_spec("tools_preview_reuse", :preview, exec_all, true))
    push!(
        specs,
        weaving_spec("tools_preview_reuse_generated", :preview_generated, exec_all, true)
    )
    push!(
        specs,
        weaving_spec("tools_preview_reuse_summary", :preview_summary, exec_all, true)
    )
    push!(specs, weaving_spec("tools_select_reuse", :select, exec_all, true))
    for count in (10, 100, 1000), (suffix, pointcut) in pairs(MANY_POINTCUTS)
        aspects = many_aspects(pointcut, exact_names(source, count))
        push!(specs, weaving_spec("many_$(suffix)_$count", :weave, aspects, false))
    end
    for k in (1, 3, 6)
        push!(
            specs,
            weaving_spec("xml_filter_select_k$k", :select_xml, xml_filtered(k), false)
        )
    end
    push!(specs, weaving_spec("xml_filter_weave_k6", :weave, xml_filtered(6), false))
    for count in (10, 100), (suffix, combine) in pairs(XML_SHARED)
        aspects = xml_composites(combine, exact_names(source, count))
        push!(
            specs,
            weaving_spec(
                "xml_composite_$(suffix)_$count",
                :select_xml_many,
                aspects,
                false
            )
        )
    end
    within = within_fixture()
    for (suffix, scope) in pairs(WITHIN_SCOPES),
        (prefix, kind) in (
            ("within_deep", :weave),
            ("within_walk", :select_walk_ids),
            ("within_xml", :select_xml_ids)
        )

        push!(
            specs,
            spec(
                "$(prefix)_$suffix",
                "synthetic",
                pwd(),
                0,
                kind,
                within,
                within_selector(scope),
                false
            )
        )
    end
    # The same number of calls at two depths, and the real source on the XML index.
    for (depth, chains) in ((400, 4), (25, 64))
        deep = deep_fixture(depth, chains)
        deep_spec(name, kind, aspects) =
            spec(name, "synthetic", pwd(), 0, kind, deep, aspects, false)
        for (suffix, pointcut) in pairs(DEEP_SELECTORS)
            push!(
                specs,
                deep_spec("depth$(depth)_$suffix", :weave, deep_selector(pointcut))
            )
        end
        push!(specs, deep_spec("depth$(depth)_index_xml", :index_xml, nothing))
        push!(specs, deep_spec("depth$(depth)_index_walk", :index_walk, nothing))
    end
    push!(
        specs,
        weaving_spec(
            "weaving_xml_few",
            :weave,
            deep_selector(@PointcutXPath("//call[@name='pushfirst!']")),
            false
        )
    )
    specs
end

const PREVIEW_KINDS =
    Dict(:preview => :full, :preview_generated => :generated, :preview_summary => :summary)
const HEADER = "case,fixture,files,kind,strict,status,input_nodes,selected_count,issue_count,ops_per_sample,median_seconds,median_allocations,median_bytes,median_gc_seconds,min_seconds,output_hash,samples,warmup,julia,os,error,ms_per_operation,bytes_per_operation"
csvcell(x) = "\"" * replace(string(x), "\"" => "\"\"") * "\""
csvrow(io, xs...) = (println(io, join(csvcell.(xs), ',')); flush(io))

function measure(spec)
    (; input, dir, strict) = spec
    case = if spec.kind in (:weave, :weave_bare)
        weave_case(input, spec.aspects(); dir, strict, bare = spec.kind === :weave_bare)
    elseif spec.kind === :select_xml
        xml_select_case(input, only(spec.aspects()).pointcut)
    elseif spec.kind in (:select_walk_ids, :select_xml_ids)
        id_select_case(input, only(spec.aspects()).pointcut, spec.kind === :select_walk_ids)
    elseif spec.kind in (:index_xml, :index_walk)
        index_case(input, spec.kind === :index_walk)
    elseif spec.kind === :select_xml_many
        xml_select_many_case(input, spec.aspects())
    elseif spec.kind in keys(PREVIEW_KINDS)
        preview_case(input, spec.aspects(); dir, strict, detail = PREVIEW_KINDS[spec.kind])
    else
        select_case(input, only(spec.aspects()).pointcut; dir, strict)
    end
    original = snapshot(input)
    originals = GeneratedNames.source_symbols(input)
    output_hash(x) = semantic_hash(x, originals)
    reused = hasproperty(case, :context) ? output_hash(case.context.selection_input) : ""
    selected, issues = case.census()
    expected = output_hash(case.run())
    for _ = 1:WARMUP
        output_hash(case.run()) == expected || error("warm-up output differs")
    end
    rows = Any[]
    for sample = 1:SAMPLES
        GC.gc()
        m = @timed case.run()
        h = output_hash(m.value)
        h == expected || error("sample $sample output differs")
        push!(rows, (sample, m.time, Base.gc_alloc_count(m.gcstats), m.bytes, m.gctime, h))
    end
    unchanged(input, original) || error("input was mutated")
    hasproperty(case, :context) &&
        output_hash(case.context.selection_input) != reused &&
        error("context selection input changed")
    (; nodes = node_count(input), selected, issues, ops = case.ops, rows, expected)
end

function run_benchmark(path, weaving, samples, pattern)
    open(path, "w") do io
        open(path * ".samples.csv", "w") do raw
            println(io, HEADER)
            println(raw, "case,sample,seconds,allocations,bytes,gc_seconds,output_hash")
            for spec in case_specs(weaving, samples)
                (; name, fixture, files, kind, strict) = spec
                occursin(pattern, name) || continue
                common = (SAMPLES, WARMUP, VERSION, Sys.KERNEL)
                blank = ntuple(_ -> "", 10)
                if kind === :not_run
                    message = "missing directory $(spec.dir)"
                    csvrow(
                        io,
                        name,
                        fixture,
                        files,
                        kind,
                        strict,
                        "NOT_RUN",
                        blank...,
                        common...,
                        message,
                        "",
                        ""
                    )
                    println(name, " | NOT_RUN ", message)
                    continue
                end
                result = try
                    measure(spec)
                catch err
                    message = sprint(showerror, err)
                    csvrow(
                        io,
                        name,
                        fixture,
                        files,
                        kind,
                        strict,
                        "ERROR",
                        blank...,
                        common...,
                        message,
                        "",
                        ""
                    )
                    println(name, " | ERROR ", first(message, 300))
                    nothing
                end
                isnothing(result) && continue
                for r in result.rows
                    println(raw, join((name, r...), ','))
                end
                flush(raw)
                column(i) = [r[i] for r in result.rows]
                csvrow(
                    io,
                    name,
                    fixture,
                    files,
                    kind,
                    strict,
                    "PASS",
                    result.nodes,
                    result.selected,
                    result.issues,
                    result.ops,
                    median(column(2)),
                    median(column(3)),
                    median(column(4)),
                    median(column(5)),
                    minimum(column(2)),
                    result.expected,
                    common...,
                    "",
                    1000 * median(column(2)) / result.ops,
                    median(column(4)) / result.ops
                )
                println(
                    name,
                    " | median ms=",
                    round(1000 * median(column(2)); digits = 2),
                    " | MB=",
                    round(median(column(4)) / 2^20; digits = 2),
                    " | allocations=",
                    median(column(3)),
                    " | selected=",
                    result.selected,
                    " | issues=",
                    result.issues
                )
            end
        end
    end
end

# Records of a CSV text. Quoted fields may contain commas, doubled quotes and line
# breaks; records end at LF or CRLF.
function csv_records(text, source = "CSV")
    records = Vector{String}[]
    record = String[]
    field = IOBuffer()
    quoted = false
    dirty = false
    chars = collect(text)
    i = 1
    while i <= length(chars)
        c = chars[i]
        if quoted
            if c == '"'
                if i < length(chars) && chars[i+1] == '"'
                    write(field, '"')
                    i += 1
                else
                    quoted = false
                end
            else
                write(field, c)
            end
        elseif c == '"'
            quoted = dirty = true
        elseif c == ','
            push!(record, String(take!(field)))
            dirty = true
        elseif c == '\n' || c == '\r'
            c == '\r' && i < length(chars) && chars[i+1] == '\n' && (i += 1)
            if dirty
                push!(record, String(take!(field)))
                push!(records, record)
                record = String[]
                dirty = false
            end
        else
            write(field, c)
            dirty = true
        end
        i += 1
    end
    quoted && error("$source: unterminated quoted field")
    if dirty
        push!(record, String(take!(field)))
        push!(records, record)
    end
    records
end

# One result file as (header, case names in file order, case => row). Every record
# must have one field per header column and every case must appear once.
function read_run(path)
    records = csv_records(read(path, String), path)
    isempty(records) && error("$path: no header")
    header = records[1]
    case = findfirst(==("case"), header)
    isnothing(case) && error("$path: no case column")
    names = String[]
    rows = Dict{String, Vector{String}}()
    for (n, record) in enumerate(records[2:end])
        length(record) == length(header) || error(
            "$path: record $(n + 1) has $(length(record)) fields, expected $(length(header))"
        )
        name = record[case]
        haskey(rows, name) && error("$path: duplicate case $name")
        rows[name] = record
        push!(names, name)
    end
    header, names, rows
end

# Summary over processes: per case, the median of process medians, the range of the
# process medians and the minimum over all samples. Output hashes must agree. Nothing
# is written unless every input is read and agrees on header and cases.
function summarize(output, inputs)
    isempty(inputs) && error("no input files")
    runs = [read_run(f) for f in inputs]
    header, names = runs[1][1], runs[1][2]
    for (f, run) in zip(inputs, runs)
        run[1] == header && Set(run[2]) == Set(names) ||
            error("$f: header or cases differ from $(first(inputs))")
    end
    function col(name)
        i = findfirst(==(name), header)
        isnothing(i) && error("missing column $name in $(first(inputs))")
        i
    end
    io = IOBuffer()
    println(
        io,
        "case,status,processes,median_of_medians_ms,median_range_ms_low,median_range_ms_high,min_sample_ms,median_bytes,median_allocations,median_gc_ms,output_hash_agree,output_hash"
    )
    for name in names
        rows = [run[3][name] for run in runs]
        status = unique(r[col("status")] for r in rows)
        if status != ["PASS"]
            println(io, join((name, join(status, '/'), length(rows)), ','), ",,,,,,,,,")
            continue
        end
        num(r, c) = parse(Float64, r[col(c)])
        meds = sort([num(r, "median_seconds") for r in rows])
        mins = [num(r, "min_seconds") for r in rows]
        hashes = unique(r[col("output_hash")] for r in rows)
        println(
            io,
            join(
                (
                    name,
                    "PASS",
                    length(rows),
                    1000 * median(meds),
                    1000 * first(meds),
                    1000 * last(meds),
                    1000 * minimum(mins),
                    median([num(r, "median_bytes") for r in rows]),
                    median([num(r, "median_allocations") for r in rows]),
                    1000 * median([num(r, "median_gc_seconds") for r in rows]),
                    length(hashes) == 1,
                    join(hashes, '/')
                ),
                ','
            )
        )
    end
    write(output, take!(io))
end

if abspath(PROGRAM_FILE) == @__FILE__
    if !isempty(ARGS) && ARGS[1] == "--summarize"
        summarize(ARGS[2], ARGS[3:end])
    else
        run_benchmark(parse_arguments(ARGS)...)
    end
end
