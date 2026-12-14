# Dependency-free benchmark of long reference chains:
#   julia --startup-file=no --project=<root> benchmark/reference_chain.jl output.csv [WEAVING_SRC]
# Run it with the candidate root and with a fixed copy of the base root, in
# alternating fresh processes, and compare the per-call columns. `WEAVING_SRC`
# (default: this root's `src/weaving`) adds the reference selection of that source.
using AspectWeaver

const DEPTHS = (16, 64, 256)
const SAMPLES = 9
const WARMUP = 2
# Each sample repeats the call until roughly this much time has run.
const TARGET_SECONDS = 0.05

field_chain(d) = foldl((ex, k) -> Expr(:., ex, QuoteNode(Symbol(:f, k))), 1:d; init = :root)
mixed_chain(d) = foldl(
    (ex, k) ->
        isodd(k) ? Expr(:ref, ex, Symbol(:i, k)) : Expr(:., ex, QuoteNode(Symbol(:f, k))),
    1:d;
    init = :root
)
in_function(chain) = Expr(:function, :(work(root)), Expr(:block, Expr(:(=), :y, chain)))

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
        append!(statements, strip_includes(parsed).args)
    end
    Expr(:toplevel, statements...)
end

const WALK = PC(:reference)
const XML = @PointcutXPath("//ref")

parse_case(name, ex) = (name = name, run = () -> length(AspectWeaver.Weaving.parse_ref(ex)))
select_case(name, ex, pc) =
    (name = name, run = () -> length(select_joinpoints(ex, pc).occurrences))

function cases(weaving_src)
    list = []
    for d in DEPTHS, (kind, build) in (("field", field_chain), ("mixed", mixed_chain))
        chain = build(d)
        push!(list, parse_case("parse_$(kind)_$d", chain))
        push!(list, select_case("walk_$(kind)_$d", in_function(chain), WALK))
        push!(list, select_case("xml_$(kind)_$d", in_function(chain), XML))
    end
    fixture = source_fixture(weaving_src)
    push!(list, select_case("walk_weaving_src", fixture, WALK))
    push!(list, select_case("xml_weaving_src", fixture, XML))
    list
end

median(values) = sort(values)[cld(length(values), 2)]

function measure(run)
    result = run()
    start = time_ns()
    run()
    once = max(time_ns() - start, 1)
    reps = max(1, round(Int, TARGET_SECONDS * 1e9 / once))
    times = Float64[]
    for sample = 1:(WARMUP+SAMPLES)
        start = time_ns()
        for _ = 1:reps
            run()
        end
        elapsed = (time_ns() - start) / reps
        sample > WARMUP && push!(times, elapsed)
    end
    allocated = @allocated run()
    (result, minimum(times), median(times), allocated)
end

function run_benchmark(path, weaving_src)
    open(path, "w") do io
        println(io, "case,result,min_ns,median_ns,allocated_bytes")
        for case in cases(weaving_src)
            result, low, mid, allocated = measure(case.run)
            println(
                io,
                join((case.name, result, round(Int, low), round(Int, mid), allocated), ",")
            )
            flush(io)
        end
    end
end

run_benchmark(
    ARGS[1],
    length(ARGS) >= 2 ? ARGS[2] : joinpath(dirname(@__DIR__), "src", "weaving")
)
