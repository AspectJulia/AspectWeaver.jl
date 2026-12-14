# Building an execution pointcut from a typed `Vector{ArgumentSpec}` and writing it as DSL.
#
#   julia --startup-file=no --project=. benchmark/argument_conditions.jl out.csv [--smoke]
#
# K conditions alternate positional `AAny` and keyword `KAAny` with names in reverse
# order, so keywords are reordered. `construct_K` calls `PC(:execution_function; ...)`;
# `write_K` writes the built pointcut with the strict DSL writer, which rebuilds it
# through the factory. Each case warms up twice, then records the minimum time and bytes
# per call over the samples, and a SHA-256 of the result so two revisions can be compared.
using AspectWeaver
using SHA

const W = AspectWeaver.Weaving
const COUNTS = (2, 16, 256)

conditions(k) = ArgumentSpec[
    isodd(i) ? AAny(Symbol("x", i)) : KAAny(Symbol("k", lpad(k - i, 4, '0'))) for i = 1:k
]

function cases(k)
    args = conditions(k)
    pc = PC(:execution_function; pattern = :f, args)
    construct = () -> PC(:execution_function; pattern = :f, args)
    write = () -> W._dsl_write(pc)
    check_construct() = (
        built = construct();
        built.args !== args || error("arguments not copied");
        repr(built.args) * W._dsl_write(built)
    )
    [("construct", construct, check_construct), ("write", write, () -> write())]
end

function measure(f, samples, inner)
    seconds, bytes = Inf, typemax(Int)
    for _ = 1:samples
        GC.gc()
        stats = @timed for _ = 1:inner
            f()
        end
        seconds = min(seconds, stats.time / inner)
        bytes = min(bytes, stats.bytes ÷ inner)
    end
    seconds, bytes
end

function main(path, smoke)
    samples, inner = smoke ? (2, 2) : (15, 200)
    open(path, "w") do io
        println(io, "case,k,min_seconds,bytes,result_sha256")
        for k in COUNTS, (name, f, check) in cases(k)
            digest = bytes2hex(sha256(check()))
            f()
            f()
            seconds, bytes = measure(f, samples, k > 16 ? max(1, inner ÷ 10) : inner)
            println(io, name, ",", k, ",", seconds, ",", bytes, ",", digest)
            flush(io)
        end
    end
end

main(ARGS[1], "--smoke" in ARGS)
