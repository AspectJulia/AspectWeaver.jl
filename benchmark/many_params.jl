# Many joinpoints at one AST position: one destructuring assignment `(a1, ..., aN) = rhs`
# selected once per name. `*_layers` cases instead put N aspects on one joinpoint (`a1 = 1`
# or `identity(1)`). Measures `emit` alone (selection prepared once) and whole `weave`.
# julia --startup-file=no --project=<package-root> benchmark/many_params.jl out.csv [--smoke]
using AspectWeaver
const AJ = AspectWeaver

const NS = (1, 4, 16, 64, 256)
const ADVICE = (
    before = () -> @AdviceBefore(jp -> :(() -> nothing)),
    withargs = () -> @AdviceBeforeWithArgs(jp -> :((refs, args) -> nothing)),
    around = () -> @AdviceAround(jp -> :((proceed, args...) -> proceed()))
)

const CASES = (
    (name = "before", advice = :before, layers = false),
    (name = "withargs", advice = :withargs, layers = false),
    (name = "around", advice = :around, layers = false),
    (name = "before_layers", advice = :before, layers = true),
    (name = "around_layers", advice = :around, layers = true)
)

function fixture(n, c)
    if c.layers
        statement = c.advice === :around ? :(identity(1)) : :(a1 = 1)
        pointcut =
            c.advice === :around ? @PointcutCallFunction(:identity) :
            @PointcutAssignment(nothing)
        return Expr(:toplevel, statement),
        [Aspect(pointcut, ADVICE[c.advice]()) for _ = 1:n]
    end
    names = [Symbol(:a, i) for i = 1:n]
    input = Expr(:toplevel, Expr(:(=), Expr(:tuple, names...), Expr(:tuple, 1:n...)))
    input, [Aspect(@PointcutAssignment(nothing), ADVICE[c.advice]())]
end

function select_stage(input, aspects)
    prepared = AJ.Weaving.pre_weave(pwd(), true)(deepcopy(input))
    AJ.Weaving.weaver(aspects)(Expr(:toplevel, AJ.Weaving.top_statements(prepared)...))
end

# `emit` either returns code or throws; both outcomes are measured.
emit_once(selected) =
    try
        AJ.Weaving.emit(selected, :many_params_probe; call_scope = :complete)
    catch err
        err isa ArgumentError || rethrow()
        err
    end
weave_once(input, aspects) =
    try
        weave(input, aspects; sym_prefix = :many_params_probe, call_scope = :complete)
    catch err
        err isa ArgumentError || rethrow()
        err
    end

include("inner_samples.jl")

function run_many_params(path; smoke = false)
    samples, warmup = smoke ? (2, 1) : (7, 2)
    open(path, "w") do io
        println(
            io,
            "case,n,stage,outcome,median_seconds,min_seconds,median_allocations,median_bytes,samples,julia"
        )
        for c in CASES, n in NS
            input, aspects = fixture(n, c)
            selected = select_stage(input, aspects)
            outcome = emit_once(selected) isa Exception ? "error" : "code"
            # About 2 ms or more per sample at the largest size.
            inner = smoke ? 1 : max(1, 2048 ÷ n)
            for (stage, f) in (
                ("emit", () -> emit_once(selected)),
                ("weave", () -> weave_once(input, aspects))
            )
                stats = measure_inner_samples(f, inner, samples, warmup)
                println(
                    io,
                    join((c.name, n, stage, outcome, stats..., samples, VERSION), ',')
                )
                flush(io)
            end
        end
    end
end

if abspath(PROGRAM_FILE) == @__FILE__
    isempty(ARGS) && error("usage: benchmark/many_params.jl out.csv [--smoke]")
    run_many_params(ARGS[1]; smoke = "--smoke" in ARGS)
end
