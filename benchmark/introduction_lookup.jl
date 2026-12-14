# Looking up introduction registrations by the struct each selects.
#
#   julia --startup-file=no --project=. benchmark/introduction_lookup.jl out.csv [--smoke]
#
# N empty structs `S1` ... `SN` and N registrations, the i-th selecting only `Si`
# with the composite pointcut `PC(:struct; pattern = Symbol("S", i)) & NamePrefix("S")`
# and a generator that returns nothing to add (N = 32, 128, 512). Each case weaves
# twice to warm up, then records the minimum time and bytes of `weave` over the
# samples, the generator calls of one weave, and a SHA-256 of the woven source, so two
# revisions can be compared.
using AspectWeaver
using SHA

const COUNTS = (32, 128, 512)
const CALLS = Ref(0)

source(n) = [:(struct $(Symbol("S", i)) end) for i = 1:n]

registrations(n) = [
    Introduction(
        PC(:struct; pattern = Symbol("S", i)) & NamePrefix("S"),
        _ -> (CALLS[] += 1; Expr[])
    ) for i = 1:n
]

function measure(f, samples)
    seconds, bytes = Inf, typemax(Int)
    for _ = 1:samples
        GC.gc()
        stats = @timed f()
        seconds = min(seconds, stats.time)
        bytes = min(bytes, stats.bytes)
    end
    seconds, bytes
end

function main(path, smoke)
    samples = smoke ? 2 : 15
    open(path, "w") do io
        println(io, "n,min_seconds,bytes,generator_calls,result_sha256")
        for n in COUNTS
            original = source(n)
            introductions = registrations(n)
            run() = weave(Expr(:toplevel, original...), Aspect[]; introductions)
            CALLS[] = 0
            woven = run()
            calls = CALLS[]
            digest = bytes2hex(sha256(repr(woven)))
            run()
            seconds, bytes = measure(run, samples)
            println(io, n, ",", seconds, ",", bytes, ",", calls, ",", digest)
            flush(io)
        end
    end
end

main(ARGS[1], "--smoke" in ARGS)
