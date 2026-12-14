# Generated execution wraps a generator's returned code in each advice layer.
# Dependency-free:
#   julia --startup-file=no --project=<package copy> benchmark/generated_layers.jl output.csv
# Each case runs once to compile, then `samples` times; minimum time and bytes per run.
using AspectWeaver

const W = AspectWeaver.Weaving
const LAYERS = (1, 4, 16, 64)
# Returned code with one call, or with thousands of statements to scan.
const SIZES = Dict(
    "small" => () -> :(x + 1),
    "large" =>
        () -> Expr(
            :block,
            (
                Expr(:(=), Symbol("v", i), :(f($i, (g($i) + h($i)) * k($i)))) for
                i = 1:2000
            )...,
            :v1
        )
)
# Each layer has AfterReturning only, or all four exit and entry callbacks.
const KINDS = Dict(
    "after_returning" => i -> (nothing, Symbol("ar", i), nothing, nothing),
    "all" => i -> (Symbol("b", i), Symbol("ar", i), Symbol("at", i), Symbol("a", i))
)

samples = 7
open(ARGS[1], "w") do io
    println(io, "kind,size,layers,seconds,bytes")
    for kind in sort!(collect(keys(KINDS))),
        size in sort!(collect(keys(SIZES))),
        n in LAYERS

        code = SIZES[size]()
        layers = Tuple(KINDS[kind](i) for i = 1:n)
        W.generated_runtime_code(code, layers)
        seconds, bytes = Inf, typemax(Int)
        for _ = 1:samples
            stats = @timed W.generated_runtime_code(code, layers)
            seconds = min(seconds, stats.time)
            bytes = min(bytes, stats.bytes)
        end
        println(io, kind, ",", size, ",", n, ",", seconds, ",", bytes)
        flush(io)
    end
end
