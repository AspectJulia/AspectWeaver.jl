# Weave cost of AST Rewrite layers on a large body.
# Dependency-free:
#   julia --startup-file=no --project=<package copy> benchmark/rewrite_layers.jl output.csv
# Each case weaves one function whose body has `size` statements under 1 or 4 Rewrite
# Aspects, unconditional or guarded by `RuntimeIf`. It runs once to compile, then
# `samples` times; minimum time and bytes per weave.
using AspectWeaver

const SIZES = (200, 2000)
const LAYERS = (1, 4)
const GUARDS = Dict("unconditional" => pc -> pc, "guarded" => pc -> pc & RuntimeIf(:ready))

definition(size) = Expr(
    :function,
    :(work(x)),
    Expr(
        :block,
        (Expr(:(=), Symbol("v", i), :(f($i, (g($i) + h($i)) * x))) for i = 1:size)...,
        :v1
    )
)

samples = 7
open(ARGS[1], "w") do io
    println(io, "guard,size,layers,seconds,bytes")
    for guard in sort!(collect(keys(GUARDS))), size in SIZES, n in LAYERS
        pc = GUARDS[guard](@PointcutExecutionFunction(:work))
        aspects = [Aspect(pc, @AdviceRewrite((jp, ex) -> :(
            begin
                hits[] += 1
                $ex
            end
        ))) for _ = 1:n]
        source = definition(size)
        weave(source, aspects; call_scope = :complete)
        seconds, bytes = Inf, typemax(Int)
        for _ = 1:samples
            stats = @timed weave(source, aspects; call_scope = :complete)
            seconds = min(seconds, stats.time)
            bytes = min(bytes, stats.bytes)
        end
        println(io, guard, ",", size, ",", n, ",", seconds, ",", bytes)
        flush(io)
    end
end
