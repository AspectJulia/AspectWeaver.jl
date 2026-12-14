# Execution frames over B argument names: `plain` declares B arguments `f(a1, ..., aB)`,
# `destructured` one tuple argument `f((a1, ..., aB))`, and `typed_destructured` the same
# with a return type, which defers destructuring (`execution_bindings` runs twice).
# Measures whole `weave` and the frame bindings of the declarations alone (`bindings`),
# and writes a fingerprint of the generated code (or error) with gensym counters
# removed, so two checkouts can be compared.
# julia --startup-file=no --project=<package-root> benchmark/execution_bindings.jl out.csv [--smoke] [--fingerprint path]
using AspectWeaver
const AJ = AspectWeaver.Weaving

const NS = (1, 2, 4, 16, 64, 256)
const ADVICE = (
    before = () -> @AdviceBefore(jp -> :(() -> nothing)),
    around = () -> @AdviceAround(jp -> :(proceed -> proceed()))
)
const CASES = (
    (name = "plain", advice = :before),
    (name = "plain", advice = :around),
    (name = "destructured", advice = :before),
    (name = "typed_destructured", advice = :before)
)

function fixture(n, c)
    names = [Symbol(:a, i) for i = 1:n]
    signature =
        c.name == "plain" ? Expr(:call, :f, names...) :
        Expr(:call, :f, Expr(:tuple, names...))
    c.name == "typed_destructured" && (signature = Expr(:(::), signature, :Int))
    input = Expr(:toplevel, Expr(:function, signature, Expr(:block, names[end])))
    input, [Aspect(PC(:execution_function), ADVICE[c.advice]())]
end

weave_once(input, aspects) =
    try
        weave(input, aspects; sym_prefix = :execution_bindings_probe)
    catch err
        err isa ArgumentError || rethrow()
        err
    end

# Checkouts before `execution_bindings_of` collect the names one declaration at a time.
frame_bindings(args) =
    if isdefined(AJ, :execution_bindings_of)
        AJ.execution_bindings_of(args, Any[])
    else
        names = Any[]
        foreach(a -> AJ.execution_bindings(a, names), args)
        names
    end

function declarations(input)
    signature = input.args[1].args[1]
    Meta.isexpr(signature, :(::)) && (signature = signature.args[1])
    signature.args[2:end]
end

# Repeated and write-only names on both sides of the pairwise-scan size, for the fingerprint.
const REPEATS = (
    Any[:x, :_, :(y::Int), :((x, z)), :(__ = 1), :(k...), Expr(:parameters, :y, :w)],
    Any[Expr(:tuple, (Symbol(:r, i % 7) for i = 1:40)...), :_, :r3, :q],
    Any[Expr(:tuple, (Symbol(:s, i) for i = 1:20)...), Expr(:tuple, :s5, :t, :s20, :___)],
    Any[Expr(:tuple, (Symbol(:u, i % 150) for i = 1:300)...), :_, :u7, :v],
    Any[Expr(:tuple, (Symbol(:w, i) for i = 1:140)...), Expr(:tuple, :w3, :x, :w140)]
)

normalized(text) = replace(text, r"#\d+" => "#N")

include("inner_samples.jl")

function run_execution_bindings(path; smoke = false, fingerprint = nothing)
    samples, warmup = smoke ? (2, 1) : (9, 2)
    prints = String[]
    open(path, "w") do io
        println(
            io,
            "case,advice,n,stage,outcome,median_seconds,min_seconds,median_allocations,median_bytes,samples,julia"
        )
        for c in CASES, n in NS
            input, aspects = fixture(n, c)
            result = weave_once(input, aspects)
            outcome = result isa Exception ? "error" : "code"
            args = declarations(input)
            push!(
                prints,
                string(
                    c.name,
                    ',',
                    c.advice,
                    ',',
                    n,
                    ',',
                    repr(frame_bindings(args)),
                    ',',
                    normalized(repr(result))
                )
            )
            for (stage, f, scale) in (
                ("weave", () -> weave_once(input, aspects), 1024),
                ("bindings", () -> frame_bindings(args), 65536)
            )
                inner = smoke ? 1 : max(1, scale ÷ n)
                stats = measure_inner_samples(f, inner, samples, warmup)
                println(
                    io,
                    join(
                        (c.name, c.advice, n, stage, outcome, stats..., samples, VERSION),
                        ','
                    )
                )
                flush(io)
            end
        end
    end
    append!(prints, (string("repeats,", repr(frame_bindings(a))) for a in REPEATS))
    isnothing(fingerprint) || write(fingerprint, join(prints, '\n'), '\n')
end

if abspath(PROGRAM_FILE) == @__FILE__
    isempty(ARGS) && error(
        "usage: benchmark/execution_bindings.jl out.csv [--smoke] [--fingerprint path]"
    )
    i = findfirst(==("--fingerprint"), ARGS)
    run_execution_bindings(
        ARGS[1];
        smoke = "--smoke" in ARGS,
        fingerprint = isnothing(i) ? nothing : ARGS[i+1]
    )
end
