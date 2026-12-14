# Reuses runtime.jl's state, barrier, semantics, calibration,
# timing, allocation API and AST/IR output dumper. All definitions precede timing.
include(joinpath(@__DIR__, "runtime.jl"))
empty!(RUNTIME_CASES)
empty!(RUNTIME_ASTS)
keepclosure(f) = f
mix_capture(x, cap) =
    ((x ⊻ cap) ⊻ ((x ⊻ cap) >> 13)) * UInt64(0x9e3779b97f4a7c15) + UInt64(17)
named_before!(s, original) = (consume!(s, original[1] ⊻ original[2]); mark!(s, 1); nothing)

const SUPPLEMENT_FACTORIES = Any[]
function register_supplement(form, typed)
    name = string(form, "_", typed ? "typed" : "mutable")
    make_aop, make_plain = Symbol("make_aop_", name), Symbol("make_plain_", name)
    nested = Symbol("destructured_", name)
    body = :(
        begin
            mark!(s, 2)
            mix_capture(x, cap)
        end
    )
    before =
        form == :destructured ? :(named_before!(s, info.args[2])) :
        :(
            begin
                consume!(s, info.args[2])
                mark!(s, 1)
            end
        )
    plain_before =
        form == :destructured ? :(named_before!(s, (u, v))) : :(
            begin
                consume!(s, x)
                mark!(s, 1)
            end
        )
    function definition(manual)
        if form == :destructured
            # Keep the native destructured argument as an argument. The forwarding
            # closure creates its original Tuple once before entry on both sides.
            b = :(
                begin
                    $(manual ? plain_before : nothing)
                    mark!(s, 2)
                    mix_capture(u, v)
                end
            )
            return :(
                begin
                    function $nested(s::RuntimeState, (u, v)::Tuple{UInt64, UInt64})
                        $b
                    end
                    (s::RuntimeState, x::UInt64) -> $nested(s, (x, cap))
                end
            )
        end
        b = manual ? :(
            begin
                $plain_before
                $body
            end
        ) : body
        form == :arrow && return :((s::RuntimeState, x::UInt64) -> $b)
        form == :function && return :(function (s::RuntimeState, x::UInt64)
            ;$b;
        end)
        form == :do && return :(keepclosure() do s::RuntimeState, x::UInt64
            ;$b;
        end)
        error("unknown form")
    end
    input = :(function $make_aop(cap::UInt64)
        ;$(definition(false));
    end)
    original = deepcopy(input)
    pc =
        form == :arrow ? @PointcutExecutionArrow() :
        form == :function ? @PointcutExecutionAnonymousFunction() :
        form == :do ? @PointcutExecutionDoBlock() : @PointcutExecutionFunction(nested)
    gen = jp -> :(info -> $before)
    advice =
        typed ? @AdviceBeforeWithArgs(:typed, gen) : @AdviceBeforeWithArgs(:mutable, gen)
    diagnostics = WeaveDiagnostic[]
    woven = weave(input, [Aspect(pc, advice)]; diagnostics)
    @assert input == original
    @assert sum(d.selected_count for d in diagnostics) == 1
    @assert sum(d.applied_count for d in diagnostics) == 1
    afactory = Core.eval(@__MODULE__, woven)
    pfactory = Core.eval(@__MODULE__, :(function $make_plain(cap::UInt64)
        ;$(definition(true));
    end))
    # Runtime argument to each factory; LLVM must load capture from closure storage.
    cap = parse(UInt64, get(ENV, "ASPECT_BENCH_CAPTURE", "19"))
    aop = Base.invokelatest(afactory, cap)
    plain = Base.invokelatest(pfactory, cap)
    RUNTIME_ASTS[name] = woven
    push!(
        RUNTIME_CASES,
        (
            name = name,
            kind = :supplement,
            mode = :consume,
            work = 1,
            plain = plain,
            aop = aop
        )
    )
    push!(
        SUPPLEMENT_FACTORIES,
        (name = name, plain = pfactory, aop = afactory, original = input)
    )
end

for form in (:do, :arrow, :function, :destructured), typed in (false, true)
    register_supplement(form, typed)
end

function assert_capture_semantics()
    for c in SUPPLEMENT_FACTORIES
        checksums = UInt64[]
        for cap in UInt64[19, 83]
            p, a = c.plain(cap), c.aop(cap)
            @assert typeof(p) === typeof(c.plain(UInt64(101)))
            @assert typeof(a) === typeof(c.aop(UInt64(101)))
            for x in UInt64[0, 1, 17, typemax(UInt64)]
                ps, as = RuntimeState(), RuntimeState()
                @assert p(ps, x) == a(as, x) == mix_capture(x, cap)
                expected_consumed = startswith(c.name, "destructured") ? x ⊻ cap : x
                @assert ps.trace == as.trace == UInt64(35) # before(1), body(2)
                @assert ps.consumed == as.consumed == expected_consumed
            end
            ps, as = RuntimeState(), RuntimeState()
            pv, av = batch(p, ps, 257), batch(a, as, 257)
            @assert pv == av
            @assert (ps.trace, ps.consumed) == (as.trace, as.consumed)
            push!(checksums, pv)
        end
        @assert checksums[1] != checksums[2]
        println(
            "CAPTURE PASS ",
            c.name,
            " same closure type, captures=19/83 checksums=",
            checksums
        )
    end
end

extended_target(s, x, cap; offset = UInt64(1)) = (mark!(s, 2); mix_capture(x, cap+offset))
extended_callee(s) = (mark!(s, 6); extended_target)
const EXTENDED_SAVED = Dict{String, Base.RefValue{Any}}()
function retain_extended!(slot, info, s)
    slot[] = info
    consume!(s, info.args[2])
    mark!(s, 1)
    nothing
end

function register_extended(kind, typed)
    name = string(kind, "_", typed ? "typed" : "mutable")
    af, pf, nested =
        Symbol("make_aop_", name), Symbol("make_plain_", name), Symbol("nested_", name)
    aslot, pslot = Symbol("saved_aop_", name), Symbol("saved_plain_", name)
    for slot in (aslot, pslot)
        EXTENDED_SAVED[string(slot)] =
            Core.eval(@__MODULE__, :(const $slot = Ref{Any}(nothing)))
    end
    before =
        kind == :escape ? :(retain_extended!($aslot, info, s)) :
        kind == :computed ? :(
            begin
                consume!(s, info.args[2] ⊻ info.kargs[:offset])
                mark!(s, 1)
            end
        ) : :(
            begin
                consume!(s, info.args[2] ⊻ cap)
                mark!(s, 1)
            end
        )
    function definition(manual)
        if kind == :computed
            if manual
                return :((s::RuntimeState, x::UInt64) -> begin
                    f = extended_callee(s)
                    args = (s, x, cap)
                    offset = cap
                    consume!(s, args[2] ⊻ offset)
                    mark!(s, 1)
                    f(args...; offset = offset)
                end)
            end
            return :(
                (s::RuntimeState, x::UInt64) ->
                    extended_callee(s)(s, (x, cap)...; offset = cap)
            )
        elseif kind == :reentry
            effect = manual ? :(
                begin
                    consume!(s, x ⊻ cap)
                    mark!(s, 1)
                end
            ) : nothing
            return :(
                begin
                    function $nested(s::RuntimeState, x::UInt64, depth::Int)
                        $effect
                        mark!(s, 2)
                        depth == 0 ? mix_capture(x, cap) :
                        $nested(s, mix_capture(x, cap), depth-1)
                    end
                    (s::RuntimeState, x::UInt64) -> $nested(s, x, 1)
                end
            )
        end
        effect = if !manual
            nothing
        elseif kind == :escape
            info =
                typed ? :((args = (s, x), kargs = NamedTuple())) :
                :((args = Any[s, x], kargs = Base.ImmutableDict{Any, Any}()))
            :(retain_extended!($pslot, $info, s))
        else
            :(
                begin
                    consume!(s, x ⊻ cap)
                    mark!(s, 1)
                end
            )
        end
        body = kind == :exception ? :(
            begin
                mark!(s, 2)
                throw(s.error)
            end
        ) : :(
            begin
                mark!(s, 2)
                mix_capture(x, cap)
            end
        )
        :((s::RuntimeState, x::UInt64) -> begin
            $effect
            $body
        end)
    end
    input = :(function $af(cap::UInt64)
        ;$(definition(false));
    end)
    original = deepcopy(input)
    pc =
        kind == :computed ? @PointcutXPath("//call[not(@name)]") :
        kind == :reentry ? @PointcutExecutionFunction(nested) : @PointcutExecutionArrow()
    gen =
        kind == :computed ? (jp -> :((refs, info) -> $before)) : (jp -> :(info -> $before))
    advice =
        typed ? @AdviceBeforeWithArgs(:typed, gen) : @AdviceBeforeWithArgs(:mutable, gen)
    diagnostics = WeaveDiagnostic[]
    # The complete factory includes cap and the returned closure; eval adds no capture.
    woven = weave(input, [Aspect(pc, advice)]; diagnostics, call_scope = :complete)
    @assert input == original
    @assert sum(d.selected_count for d in diagnostics) == 1
    @assert sum(d.applied_count for d in diagnostics) == 1
    afactory = Core.eval(@__MODULE__, woven)
    pfactory = Core.eval(@__MODULE__, :(function $pf(cap::UInt64)
        ;$(definition(true));
    end))
    cap = parse(UInt64, get(ENV, "ASPECT_BENCH_CAPTURE", "19"))
    aop, plain = Base.invokelatest(afactory, cap), Base.invokelatest(pfactory, cap)
    if kind == :exception
        aop, plain = CatchFailure(aop), CatchFailure(plain)
    end
    RUNTIME_ASTS[name] = woven
    push!(
        RUNTIME_CASES,
        (
            name = name,
            kind = kind,
            mode = :consume,
            work = kind==:reentry ? 2 : 1,
            plain = plain,
            aop = aop
        )
    )
    push!(
        EXTENDED_FACTORIES,
        (
            name = name,
            kind = kind,
            typed = typed,
            plain = pfactory,
            aop = afactory,
            original = input
        )
    )
end

const EXTENDED_FACTORIES = Any[]
for kind in (:computed, :exception, :reentry, :escape), typed in (false, true)
    register_extended(kind, typed)
end

function reset_extended_storage!()
    for slot in values(EXTENDED_SAVED)
        slot[] = nothing
    end
end

function assert_extended_semantics()
    assert_capture_semantics()
    for c in EXTENDED_FACTORIES
        checksums = UInt64[]
        for cap in UInt64[19, 83]
            p, a = c.plain(cap), c.aop(cap)
            @assert typeof(p) === typeof(c.plain(UInt64(101)))
            @assert typeof(a) === typeof(c.aop(UInt64(101)))
            for x in UInt64[0, 1, 17, typemax(UInt64)]
                ps, as = RuntimeState(), RuntimeState()
                if c.kind == :exception
                    for (f, s) in ((p, ps), (a, as))
                        caught = try
                            f(s, x)
                            nothing
                        catch e
                            e
                        end
                        @assert caught === s.error
                    end
                    @assert ps.trace == as.trace == UInt64(35)
                    @assert ps.consumed == as.consumed == x ⊻ cap
                else
                    pv, av = p(ps, x), a(as, x)
                    @assert pv == av
                    expected =
                        c.kind == :reentry ? mix_capture(mix_capture(x, cap), cap) :
                        c.kind == :computed ? mix_capture(x, cap+cap) : mix_capture(x, cap)
                    @assert av == expected
                    @assert (ps.trace, ps.consumed) == (as.trace, as.consumed)
                    @assert ps.trace == (
                        c.kind == :computed ? UInt64(6569) :
                        c.kind == :reentry ? UInt64(38150) : UInt64(35)
                    )
                end
                if c.kind == :escape
                    pi, ai = EXTENDED_SAVED["saved_plain_"*c.name][],
                    EXTENDED_SAVED["saved_aop_"*c.name][]
                    @assert pi.args[1] === ps && ai.args[1] === as
                    @assert pi.args[2] === ai.args[2] === x
                    @assert typeof(pi.args) === typeof(ai.args)
                    @assert typeof(pi.kargs) === typeof(ai.kargs)
                    @assert isempty(pi.kargs) && isempty(ai.kargs)
                end
            end
            if c.kind == :exception
                p, a = CatchFailure(p), CatchFailure(a)
            end
            ps, as = RuntimeState(), RuntimeState()
            pv, av = batch(p, ps, 257), batch(a, as, 257)
            @assert pv == av
            @assert (ps.trace, ps.consumed) == (as.trace, as.consumed)
            push!(checksums, pv)
        end
        @assert checksums[1] != checksums[2]
        println("EXTENDED PASS ", c.name, " captures=19/83 checksums=", checksums)
    end
    # Storage has exactly one retained frame per variant; no per-call growth.
    reset_extended_storage!()
end

# Same timing/barrier/allocation protocol as runtime.jl. Retention fixtures need
# an explicit untimed reset before EVERY warmup, calibration and sample; neither
# variant starts with a competing retained frame. Each timed call overwrites one
# slot, preserving one original-argument frame with its public layout.
function measure_extended_runtime(path; samples = 9, target_seconds = 0.02)
    assert_semantics()
    println(
        "Julia=",
        VERSION,
        " project=",
        Base.active_project(),
        " package=",
        pathof(AspectWeaver)
    )
    versioninfo()
    open(path, "w") do io
        println(
            io,
            "case,sample,variant,iterations,seconds,bytes,allocations,gctime,checksum,order"
        )
        for c in RUNTIME_CASES
            plain, aop = timed_callable(c, c.plain), timed_callable(c, c.aop)
            for f in (plain, aop)
                reset_extended_storage!()
                batch(f, RuntimeState(), 1024)
                reset_extended_storage!()
                sample_batch(f, RuntimeState(), 1024)
            end
            iterations = 1024
            while true
                reset_extended_storage!()
                t = sample_batch(plain, RuntimeState(), iterations)
                t.time >= target_seconds && break
                iterations *= 2
                iterations >= 2^24 && break
            end
            reset_extended_storage!()
            slow = sample_batch(aop, RuntimeState(), iterations).time
            slow > 0.1 && (iterations=max(1024, round(Int, iterations*0.1/slow)))
            for sample = 1:samples
                variants =
                    isodd(sample) ? ((:plain, plain), (:aop, aop)) :
                    ((:aop, aop), (:plain, plain))
                for (order, (variant, f)) in enumerate(variants)
                    reset_extended_storage!()
                    s = RuntimeState()
                    GC.gc()
                    t = sample_batch(f, s, iterations)
                    println(
                        io,
                        join(
                            (
                                c.name,
                                sample,
                                variant,
                                iterations,
                                t.time,
                                t.bytes,
                                Base.gc_alloc_count(t.gcstats),
                                t.gctime,
                                t.value,
                                order
                            ),
                            ','
                        )
                    )
                end
            end
            flush(io)
            println("MEASURED ", c.name, " iterations=", iterations)
        end
    end
    reset_extended_storage!()
end

function dump_extended_outputs(dir)
    dump_runtime_outputs(dir)
    # The three-argument batch method may only be a default-seed forwarding
    # wrapper. Dump the four-argument specialization containing the actual loop.
    for c in RUNTIME_CASES, (label, f) in (("plain", c.plain), ("aop", c.aop))
        callable = timed_callable(c, f)
        open(joinpath(dir, c.name*"."*label*".batch.core.llvm.txt"), "w") do io
            code_llvm(
                io,
                batch,
                Tuple{typeof(callable), RuntimeState, Int, UInt64};
                debuginfo = :none
            )
        end
    end
end

if abspath(PROGRAM_FILE) == @__FILE__
    assert_extended_semantics()
    if isempty(ARGS) || ARGS[1] == "--check"
        assert_semantics()
    else
        samples = parse(Int, get(ENV, "ASPECT_EXTENDED_SAMPLES", "9"))
        seconds = parse(Float64, get(ENV, "ASPECT_EXTENDED_TARGET_SECONDS", "0.02"))
        samples > 0 && seconds > 0 || error("positive measurement controls required")
        measure_extended_runtime(ARGS[1]; samples = samples, target_seconds = seconds)
    end
    if length(ARGS)>1
        dump_extended_outputs(ARGS[2])
        for c in vcat(SUPPLEMENT_FACTORIES, EXTENDED_FACTORIES)
            open(joinpath(ARGS[2], c.name*".input.txt"), "w") do io
                show(io, MIME("text/plain"), c.original)
            end
        end
    end
end
