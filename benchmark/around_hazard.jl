# Weave cost of many Around Aspects on one large function execution:
#   julia --startup-file=no --project=. benchmark/around_hazard.jl [output.csv] [--count]
# Each case weaves A (1, 8, 32) unconditioned Around Aspects onto the execution of one
# function whose body has STATEMENTS statements, and reports weave time and allocations.
# With `--count`, the process instead counts how many times the execution body is
# walked by the Around hazard check (`runtime_execution_hazard` called on the body
# itself) per weave; counting replaces that method, so it runs in its own process and
# reports no timing.
using AspectWeaver

const SAMPLES = 7
const WARMUP = 2
const COUNTS = (1, 8, 32)
const STATEMENTS = 4000

function definition()
    body = Expr(:block)
    for i = 1:STATEMENTS
        push!(body.args, :(total += (x + $i) * $(i % 7)))
        i % 50 == 0 && push!(body.args, :(
            if total > $i
                total -= 1
            end
        ))
    end
    push!(body.args, :total)
    Expr(:function, :(big(x)), Expr(:block, :(total = 0), body))
end

aspects(count) = [
    Aspect(@PointcutExecutionFunction(:big), @AdviceAround(jp -> :(proceed -> proceed()))) for _ = 1:count
]

median(values) = sort(values)[cld(length(values), 2)]

const BODY_WALKS = Ref(0)

# Counting: the package calls this method only on an execution body, and the
# replacement recurses through its own copy, so each call of the method is one body walk.
function install_counter!()
    function walk(ex)
        ex isa Expr || return nothing
        ex.head == :inert && return nothing
        if ex.head == :quote
            hazard = nothing
            AspectWeaver.Weaving.foreach_quote_interpolation(ex) do arg
                isnothing(hazard) && (hazard = walk(arg))
            end
            return hazard
        elseif ex.head in (:symbolicgoto, :symboliclabel, :goto, :label, :new) ||
               (ex.head == :call && !isempty(ex.args) && ex.args[1] == :new)
            return "goto/label and constructor new are unsupported in Around execution"
        elseif ex.head == :macrocall && !isempty(ex.args)
            name = ex.args[1]
            if Meta.isexpr(name, :(.)) && length(name.args) == 2
                name = name.args[2] isa QuoteNode ? name.args[2].value : name.args[2]
            end
            if name in (Symbol("@goto"), Symbol("@label"))
                return "goto/label are unsupported in Around execution"
            end
        end
        for arg in ex.args
            hazard = walk(arg)
            isnothing(hazard) || return hazard
        end
        nothing
    end
    @eval AspectWeaver.Weaving function runtime_execution_hazard(ex)
        $(BODY_WALKS)[] += 1
        $walk(ex)
    end
end

function run_benchmark(path, counting)
    source = definition()
    open(path, "w") do io
        println(
            io,
            counting ? "aspects,statements,body_walks,julia" :
            "aspects,statements,min_seconds,median_seconds,min_allocations,min_bytes,samples,warmup,julia"
        )
        for count in COUNTS
            woven_aspects = aspects(count)
            run() = weave(copy(source), woven_aspects)
            if counting
                run()
                BODY_WALKS[] = 0
                run()
                println(io, join((count, STATEMENTS, BODY_WALKS[], VERSION), ","))
                continue
            end
            for _ = 1:WARMUP
                run()
            end
            times = Float64[]
            allocations = Int[]
            bytes = Int[]
            for _ = 1:SAMPLES
                GC.gc()
                measurement = @timed run()
                push!(times, measurement.time)
                push!(allocations, Base.gc_alloc_count(measurement.gcstats))
                push!(bytes, measurement.bytes)
            end
            println(
                io,
                join(
                    (
                        count,
                        STATEMENTS,
                        minimum(times),
                        median(times),
                        minimum(allocations),
                        minimum(bytes),
                        SAMPLES,
                        WARMUP,
                        VERSION
                    ),
                    ","
                )
            )
        end
    end
end

args = filter(!=("--count"), ARGS)
# Installed at top level so that the benchmark runs in the world that sees it.
"--count" in ARGS && install_counter!()
run_benchmark(isempty(args) ? "around_hazard.csv" : only(args), "--count" in ARGS)
