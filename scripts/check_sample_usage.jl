# Run from the repository project with an existing resolved sample environment.
# This script does not install packages or modify the original package modules.
using AspectWeaver
using SHA, TOML

const ROOT = normpath(joinpath(@__DIR__, ".."))
length(ARGS) == 1 ||
    error("usage: julia --project=. scripts/check_sample_usage.jl EXISTING_SAMPLE_ENV")
const SAMPLE_ENV = abspath(ARGS[1])
for file in ("Project.toml", "Manifest.toml")
    isfile(joinpath(SAMPLE_ENV, file)) ||
        error("missing existing environment file: " * file)
    println("ENV|", file, "|", bytes2hex(sha256(read(joinpath(SAMPLE_ENV, file)))))
end
@assert realpath(pathof(AspectWeaver)) == realpath(joinpath(ROOT, "src", "AspectWeaver.jl"))
# AspectWeaver has already been imported from the root project.
push!(LOAD_PATH, SAMPLE_ENV)
using CSV, DataFrames, Optim

const CASES = [
    (
        CSV,
        "CSV.jl",
        "tables.jl",
        :_unescapedlength,
        (collect(codeunits("a\"\"bc")), 1, 5, UInt8('"'), UInt8('"'))
    ),
    (DataFrames, "DataFrames.jl", "other/utils.jl", :split_indices, (64, 8)),
    (
        Optim,
        "Optim.jl",
        "utilities/assess_convergence.jl",
        :Linfdist,
        ([1.0, 3.0], [2.0, 1.0])
    )
]

function parsed(path)
    ex = Meta.parseall(read(path, String); filename = path)
    any(x -> Meta.isexpr(x, :error) || Meta.isexpr(x, :incomplete), ex.args) &&
        error("parse failed: " * path)
    ex
end

function inspect_file(relative)
    path = joinpath(ROOT, ".sample", relative)
    input = parsed(path)
    saved = deepcopy(input)
    report = inspect_support(
        input,
        [AspectWeaver.PointcutExecutionFunction(nothing)];
        dir = dirname(path),
        strict = false
    )
    println("SOURCE|", relative, "|", bytes2hex(sha256(read(path))))
    println(
        "SUPPORT|",
        relative,
        "|",
        report.preparation.status,
        "|",
        report.indexing.status,
        "|",
        only(report.selections).stage.status,
        "|diagnostics=",
        length(report.diagnostics)
    )
    for stage in (report.preparation, report.indexing, only(report.selections).stage)
        isnothing(stage.failure) || println(
            "FAILURE|",
            relative,
            "|",
            stage.failure.stage,
            "|",
            stage.failure.exception_type,
            "|",
            stage.failure.message
        )
    end
    @assert input == saved
    # An unsupported full file does not prevent the independent extracted examples.
end

function check_function(package, library, relative, name, args)
    path = joinpath(ROOT, ".sample", library, "src", relative)
    text = read(path, String)
    start = findfirst("function " * string(name) * "(", text)
    isnothing(start) && error("declaration missing: " * string(name))
    input, next = Meta.parse(text, first(start); greedy = true)
    @assert Meta.isexpr(input, :function)
    excerpt = text[first(start):prevind(text, next)]
    firstline = count(==('\n'), text[1:prevind(text, first(start))]) + 1
    lastline = firstline + count(==('\n'), rstrip(excerpt, '\n'))
    println(
        "EXCERPT|",
        library,
        "|",
        relative,
        "|",
        name,
        "|",
        firstline,
        "-",
        lastline,
        "|",
        bytes2hex(sha256(excerpt))
    )

    pc = AspectWeaver.PointcutExecutionFunction(name)
    report = inspect_support(input, [pc]; dir = dirname(path), strict = false)
    @assert report.indexing.status == :success
    @assert only(report.selections).stage.status == :success
    @assert length(only(report.selections).result.occurrences) == 1
    @assert isempty(report.diagnostics)
    advice = @AdviceBefore(jp -> :(() -> (sample_count[] += 1)))
    aspects = [Aspect(pc, advice)]
    saved = deepcopy(input)
    preview = preview_weave(input, aspects; dir = dirname(path), strict = false)
    @assert preview.summary.selected_count == 1
    @assert preview.summary.applied_count == 1
    @assert preview.summary.issue_count == 0
    diagnostics = WeaveDiagnostic[]
    output = weave(
        input,
        aspects;
        dir = dirname(path),
        strict = false,
        diagnostics = diagnostics
    )
    summary = summarize_diagnostics(diagnostics)
    @assert summary.selected_count == summary.applied_count == 1
    @assert summary.issue_count == 0
    @assert input == saved

    baseline = Module(gensym(:SampleBaseline))
    woven = Module(gensym(:SampleWoven))
    for mod in (baseline, woven)
        Core.eval(mod, :(const sample_count = Ref(0)))
        package === Optim && Core.eval(mod, :(const Broadcast = Base.Broadcast))
        package === DataFrames &&
            Core.eval(mod, :(const split_to_chunks = $(DataFrames.split_to_chunks)))
    end
    Core.eval(baseline, input)
    Core.eval(woven, output)
    normalize(value) = package === DataFrames ? collect(value) : value
    expected = normalize(Base.invokelatest(getfield(package, name), deepcopy(args)...))
    before = normalize(
        Base.invokelatest(Base.invokelatest(getfield, baseline, name), deepcopy(args)...)
    )
    after = normalize(
        Base.invokelatest(Base.invokelatest(getfield, woven, name), deepcopy(args)...)
    )
    @assert expected == before == after
    @assert Base.invokelatest(getfield, baseline, :sample_count)[] == 0
    @assert Base.invokelatest(getfield, woven, :sample_count)[] == 1
    println(
        "EXAMPLE|",
        library,
        "|",
        name,
        "|PASS|selected=1|applied=1|counter=1|value=",
        repr(after)
    )
end

println("RUNTIME|", VERSION, "|", pathof(AspectWeaver))
for (package, library, relative, name, args) in CASES
    entry = joinpath(ROOT, ".sample", library, "src", string(nameof(package)) * ".jl")
    @assert realpath(pathof(package)) == realpath(entry)
    version = TOML.parsefile(joinpath(ROOT, ".sample", library, "Project.toml"))["version"]
    println("PACKAGE|", library, "|", version, "|", pathof(package))
    inspect_file(joinpath(library, "src", relative))
end
inspect_file(joinpath("CSV.jl", "src", "core.jl"))
for case in CASES
    check_function(case...)
end
println("SAMPLE_USAGE_PASS")
