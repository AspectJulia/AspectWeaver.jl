# `include_weaved` on generated files of about 1k, 10k and 50k lines, with and
# without the `@useasp` marker, next to its parts: reading the text, parsing it,
# the source index, and native `Base.include` of the file without the marker.
#   julia --startup-file=no --project=. benchmark/include_weaved.jl output.csv \
#       [--weaving-src DIR] [--samples N] [--only REGEX]
# Each generated file wraps every source file in its own module, so evaluation
# defines the same functions and types repeatedly in fresh modules. The aspect
# matches nothing: the woven run measures the pipeline, not advice.
using AspectWeaver
using Statistics: median

const SIZES = (1_000, 10_000, 50_000)

function option(args, name, default)
    i = findfirst(==(name), args)
    isnothing(i) ? default : args[i+1]
end

function source_files(dir)
    files = String[]
    for (root, _, names) in walkdir(dir), name in names
        endswith(name, ".jl") && push!(files, joinpath(root, name))
    end
    sort!(files)
end

wrap(name, body) = "module $name\nimport EzXML, Logging\n$body\nend\n"

# A source file with its literal includes removed, kept when it evaluates on its own
# in a module (files that use the package's internal macros do not).
function standalone_body(file)
    body = join(filter(l -> !occursin(r"^\s*include\(", l), readlines(file)), "\n")
    try
        include_string(Module(), wrap(:Probe, body), file)
        body
    catch
        nothing
    end
end

function generate(dir, sources, lines, marker)
    isempty(sources) && error("cannot generate $lines lines without source bodies")
    header = """
    using AspectWeaver
    setupasp(
        [Aspect(@PointcutCallFunction(:no_such_function), @AdviceBefore(jp -> :(() -> nothing)))];
        scope = @__MODULE__
    )
    """
    marker && (header *= "@useasp\n")
    io = IOBuffer()
    print(io, header)
    count = countlines(IOBuffer(header))
    copy = 0
    while count < lines
        copy += 1
        for (i, body) in enumerate(sources)
            count >= lines && break
            text = "module Copy$(copy)_$i\nimport EzXML, Logging\n$body\nend\n"
            print(io, text)
            count += countlines(IOBuffer(text))
        end
    end
    path = joinpath(dir, "generated_$(lines)_$(marker ? "marker" : "plain").jl")
    write(path, take!(io))
    path, count
end

function fresh_scope()
    scope = Module(gensym(:IncludeWeavedBench))
    Core.eval(scope, :(using AspectWeaver))
    scope
end

const PHASES = (
    read = path -> read(path, String),
    parse = path -> Meta.parseall(read(path, String); filename = path),
    source_index = path -> AspectWeaver.Weaving.useasp_source_index(path),
    native_include = path -> Base.include(fresh_scope(), path),
    include_weaved = path -> include_weaved(fresh_scope(), path)
)

function measure(f, path, samples)
    samples >= 1 || error("--samples must be a positive integer, got $samples")
    f(path)
    GC.gc()
    times = Float64[]
    bytes = Int[]
    for _ = 1:samples
        stats = @timed f(path)
        push!(times, stats.time)
        push!(bytes, stats.bytes)
        GC.gc()
    end
    (minimum(times), median(times), minimum(bytes))
end

function main(args)
    output = args[1]
    weaving_src = option(args, "--weaving-src", joinpath(@__DIR__, "..", "src", "weaving"))
    samples = parse(Int, option(args, "--samples", "5"))
    only = Regex(option(args, "--only", ""))
    candidates = [f for f in source_files(weaving_src) if !endswith(f, "Weaving.jl")]
    sources = filter(!isnothing, [standalone_body(f) for f in candidates])
    println("# source files kept: $(length(sources))")
    isempty(sources) && error(
        "no usable source files under $(weaving_src): " *
        "$(length(candidates)) candidate .jl files other than Weaving.jl, " *
        "none evaluates standalone in a module"
    )
    rows = String["size,lines,marker,phase,min_s,median_s,alloc_bytes"]
    mktempdir() do dir
        for size in SIZES, marker in (false, true)
            path, lines = generate(dir, sources, size, marker)
            for (phase, f) in pairs(PHASES)
                label = "$(size),$(marker),$(phase)"
                occursin(only, label) || continue
                # Native include rejects the marker.
                marker && phase === :native_include && continue
                tmin, tmed, bytes = measure(f, path, samples)
                row = "$(size),$(lines),$(marker),$(phase),$(tmin),$(tmed),$(bytes)"
                println(row)
                push!(rows, row)
            end
        end
    end
    push!(rows, "# maxrss_bytes=$(Sys.maxrss())")
    write(output, join(rows, "\n") * "\n")
end

if abspath(PROGRAM_FILE) == @__FILE__
    main(ARGS)
end
