# Steady runtime comparison; no package installation or resolution.
using AspectWeaver
using AspectWeaver.Weaving
using InteractiveUtils
# A standard library found through the default LOAD_PATH, as `SHA` is for the other
# benchmarks: no package is added to the project.
using CRC32c

mutable struct RuntimeState
    trace::UInt64
    consumed::UInt64
    array::Vector{UInt64}
    value::UInt64
    error::ErrorException
end
RuntimeState() = RuntimeState(0, 0, zeros(UInt64, 4), 0, ErrorException("runtime sentinel"))
mark!(s, tag) = (s.trace = s.trace * UInt64(33) + UInt64(tag); nothing)
consume!(s, x) = (s.consumed += x; nothing)
function target(s, x, n)
    mark!(s, 2)
    for _ = 1:n
        x = (x ⊻ (x >> 13)) * UInt64(0x9e3779b97f4a7c15) + UInt64(17)
    end
    x
end
function target_throw(s, x, fail)
    mark!(s, 2)
    fail && throw(s.error)
    x + UInt64(1)
end

const RUNTIME_CASES = Any[]
const RUNTIME_ASTS = Dict{String, Any}()

function register_case(name, kind, mode, n = 1; typed = false)
    # The current report selects its bounded cases before weaving/evaluation.
    selected = get(ENV, "ASPECT_RUNTIME_CASES", "")
    isempty(selected) || name in split(selected, ',') || return
    woven_name, plain_name = Symbol("aop_", name), Symbol("plain_", name)
    body = if kind == :scalar
        :(
            begin
                y = x + UInt64(1)
                y
            end
        )
    elseif kind == :array
        :(
            begin
                a = s.array
                a[1] = x + UInt64(1)
                a[1]
            end
        )
    elseif kind == :field
        :(
            begin
                box = s
                box.value = x + UInt64(1)
                box.value
            end
        )
    elseif kind == :update
        :(
            begin
                a = s.array
                a[1] += x + UInt64(1)
                a[1]
            end
        )
    elseif kind == :destructure
        :(
            begin
                (y, z) = (x + UInt64(1), x)
                y
            end
        )
    elseif kind == :read_array
        :(
            begin
                a=s.array
                a[1]=x
                a[1]
            end
        )
    elseif kind == :read_field
        :(
            begin
                box=s
                box.value=x
                box.value
            end
        )
    elseif kind == :read_nested
        :(
            begin
                box=s
                box.array[1]=x
                box.array[1]
            end
        )
    elseif kind == :exception
        :(target_throw(s, x, $(n == 1)))
    else
        :(target(s, x, $n))
    end
    pc =
        kind == :execution ? @PointcutExecutionFunction(woven_name) :
        kind == :scalar ? @PointcutAssignment(:y) :
        kind == :array ? @PointcutAssignmentArray(:a) :
        kind == :field ? @PointcutAssignmentStruct(:box) :
        kind == :update ? @PointcutAssignmentArray(:a) :
        kind == :destructure ? @PointcutAssignment(:y) :
        kind == :read_array ? @PointcutXPath("//ref[@name='a' and not(parent::assign)]") :
        kind == :read_field ? @PointcutXPath("//ref[@name='box' and not(parent::assign)]") :
        kind == :read_nested ?
        @PointcutXPath(
            "//ref[@name='box' and not(ancestor::ref) and not(parent::assign)]"
        ) :
        kind == :exception ? @PointcutCallFunction(:target_throw) :
        @PointcutCallFunction(:target)
    before = @AdviceBefore(jp -> :(() -> mark!(s, 1)))
    running = @AdviceAfterReturning(jp -> :(v -> (consume!(s, v); mark!(s, 3))))
    after = @AdviceAfter(jp -> :(() -> mark!(s, 4)))
    advice = if mode == :noop
        @AdviceBefore(jp -> :(() -> nothing))
    elseif mode == :before
        before
    elseif mode == :running
        running
    elseif mode == :after
        after
    elseif mode == :around
        @AdviceRewrite((jp, ex) -> :(
            begin
                mark!(s, 1)
                $ex
            end
        ))
    elseif mode == :capture
        @AdviceBeforeWithArgs(:mutable, jp -> :((refs, info) -> mark!(s, 1)))
    elseif mode == :consume && kind == :execution
        @AdviceBeforeWithArgs(
            :mutable,
            jp -> :(info -> (consume!(s, info.args[2]); mark!(s, 1)))
        )
    elseif mode == :consume && kind in (:read_array, :read_field, :read_nested)
        @AdviceBeforeWithArgs(
            :mutable,
            jp -> :(
                refs -> (consume!(
                        s,
                        refs[1].type==:index ? UInt64(refs[1].value) : UInt64(1)
                    );
                    mark!(s, 1))
            )
        )
    elseif mode == :consume && kind in (:array, :field)
        @AdviceBeforeWithArgs(
            :mutable,
            jp -> :((refs, value) -> (consume!(s, value); mark!(s, 1)))
        )
    elseif mode == :consume && kind == :update
        @AdviceBeforeWithArgs(
            :mutable,
            jp -> :((refs, value, op) -> (consume!(s, value); mark!(s, 1)))
        )
    elseif mode == :consume && kind == :destructure
        @AdviceBeforeWithArgs(
            :mutable,
            jp -> :((refs, value) -> (consume!(s, value[1]); mark!(s, 1)))
        )
    elseif mode == :consume
        @AdviceBeforeWithArgs(
            :mutable,
            jp -> :((refs, info) -> (consume!(s, info.args[2]); mark!(s, 1)))
        )
    elseif mode == :afterconsume
        @AdviceAfterWithArgs(
            :mutable,
            jp -> :((refs, info) -> (consume!(s, info.args[2]); mark!(s, 4)))
        )
    elseif mode == :multiple
        before & running & after
    elseif mode == :exception
        @AdviceAfterThrowing(jp -> :(e -> (e === s.error || error("identity"); mark!(s, 5)))) & after
    else
        error("unknown mode")
    end
    if typed
        advice = AspectWeaver.Advices(;
            (
                field => (
                    value isa AspectWeaver.Weaving.AdviceWithArgs ?
                    AspectWeaver.Weaving.AdviceWithArgs(value.generator, :typed) :
                    value
                ) for field in fieldnames(AspectWeaver.Advices) for
                value in (getfield(advice, field),) if !isnothing(value)
            )...
        )
    end
    plainbody = if mode == :noop
        body
    elseif mode in (:before, :around, :capture)
        if kind == :scalar
            :(
                begin
                    mark!(s, 1)
                    $body
                end
            )
        else
            :(
                begin
                    mark!(s, 1)
                    $body
                end
            )
        end
    elseif mode == :running
        :(
            begin
                v = $body
                consume!(s, v)
                mark!(s, 3)
                v
            end
        )
    elseif mode == :after
        :(
            try
                $body
            finally
                mark!(s, 4)
            end
        )
    elseif mode == :consume && kind in (:array, :field)
        # RHS is resolved once, before assignment advice.
        kind == :array ? :(
            begin
                v=x+UInt64(1)
                consume!(s, v)
                mark!(s, 1)
                s.array[1]=v
                v
            end
        ) : :(
            begin
                v=x+UInt64(1)
                consume!(s, v)
                mark!(s, 1)
                s.value=v
                v
            end
        )
    elseif mode == :consume && kind in (:read_array, :read_field, :read_nested)
        kind == :read_field ? :(
            begin
                s.value=x
                consume!(s, UInt64(1))
                mark!(s, 1)
                s.value
            end
        ) : :(
            begin
                s.array[1]=x
                consume!(s, UInt64(1))
                mark!(s, 1)
                s.array[1]
            end
        )
    elseif mode == :consume
        if kind == :update
            :(
                begin
                    old=s.array[1]
                    v=x+UInt64(1)
                    consume!(s, v)
                    mark!(s, 1)
                    s.array[1]=old+v
                    s.array[1]
                end
            )
        elseif kind == :destructure
            :(
                begin
                    value=(x+UInt64(1), x)
                    consume!(s, value[1])
                    mark!(s, 1)
                    (y, z)=value
                    y
                end
            )
        else
            :(
                begin
                    consume!(s, x)
                    mark!(s, 1)
                    $body
                end
            )
        end
    elseif mode == :afterconsume
        :(
            try
                $body
            finally
                consume!(s, x);
                mark!(s, 4)
            end
        )
    elseif mode == :multiple
        :(
            try
                mark!(s, 1);
                v=$body;
                consume!(s, v);
                mark!(s, 3);
                v
            finally
                mark!(s, 4)
            end
        )
    else
        :(
            try
                $body
            catch e
                ;e === s.error || rethrow();
                mark!(s, 5);
                rethrow()
            finally
                mark!(s, 4)
            end
        )
    end
    input = :(function $woven_name(s::RuntimeState, x::UInt64)
        ;$body;
    end)
    original = deepcopy(input)
    diagnostics = WeaveDiagnostic[]
    # This full function is evaluated at module top level below.
    woven = weave(input, [Aspect(pc, advice)]; diagnostics, call_scope = :complete)
    @assert sum(d.selected_count for d in diagnostics) == 1
    @assert sum(d.applied_count for d in diagnostics) == 1
    @assert input == original
    aop_function = Core.eval(@__MODULE__, woven)
    plain_function =
        Core.eval(@__MODULE__, :(function $plain_name(s::RuntimeState, x::UInt64)
            ;$plainbody;
        end))
    RUNTIME_ASTS[name] = woven
    push!(
        RUNTIME_CASES,
        (
            name = name,
            kind = kind,
            mode = mode,
            work = n,
            plain = plain_function,
            aop = aop_function
        )
    )
end

for (name, kind, mode, work) in [
    ("exec_before_tiny", :execution, :before, 1),
    ("exec_before_work", :execution, :before, 64),
    ("exec_running_tiny", :execution, :running, 1),
    ("exec_running_work", :execution, :running, 64),
    ("exec_after", :execution, :after, 1),
    ("exec_around", :execution, :around, 1),
    ("call_before_tiny", :call, :before, 1),
    ("call_before_work", :call, :before, 64),
    ("call_args_capture", :call, :capture, 1),
    ("call_args_consume", :call, :consume, 1),
    ("exec_args_consume", :execution, :consume, 1),
    ("call_after_args", :call, :afterconsume, 1),
    ("assign_scalar", :scalar, :before, 1),
    ("assign_array_args", :array, :consume, 1),
    ("assign_field_args", :field, :consume, 1),
    ("call_multiple", :call, :multiple, 1),
    ("exception_success", :exception, :exception, 0),
    ("exception_failure", :exception, :exception, 1)
]
    register_case(name, kind, mode, work)
end

# Bounded, opt-in layouts use exactly the same body, state and plain effects as
# their mutable counterparts above.
for (name, kind, mode) in [
    ("typed_call_args_capture", :call, :capture),
    ("typed_call_args_consume", :call, :consume),
    ("typed_exec_args_consume", :execution, :consume),
    ("typed_call_after_args", :call, :afterconsume)
]
    register_case(name, kind, mode; typed = true)
end

register_case("assign_update_args", :update, :consume)
register_case("assign_destructure_args", :destructure, :consume)
for (name, kind) in [
    ("typed_assign_array_args", :array),
    ("typed_assign_field_args", :field),
    ("typed_assign_update_args", :update),
    ("typed_assign_destructure_args", :destructure)
]
    register_case(name, kind, :consume; typed = true)
end

for kind in (:read_array, :read_field, :read_nested), typed in (false, true)
    register_case((typed ? "typed_" : "")*string(kind)*"_args", kind, :consume; typed)
end

function invoke_checked(f, s, x)
    try
        f(s, x)
    catch e
        e === s.error || rethrow()
        x ⊻ UInt64(0x1234)
    end
end

struct CatchFailure{F}
    f::F
end
(c::CatchFailure)(s, x) = invoke_checked(c.f, s, x)
timed_callable(c, f) = c.name == "exception_failure" ? CatchFailure(f) : f

# Specialize both variants through the same barrier. Each input depends on the
# previous result, and state mutations and the final checksum remain observable.
function batch(f::F, s, iterations, seed = UInt64(7)) where F
    x = seed
    for i = 1:iterations
        x = f(s, (x ⊻ (x >> 11)) + UInt64(i))
    end
    x ⊻ s.trace ⊻ s.consumed ⊻ s.array[1] ⊻ s.value
end

function assert_semantics()
    for c in RUNTIME_CASES
        for x in UInt64[0, 1, 17, typemax(UInt64)]
            a, b = RuntimeState(), RuntimeState()
            va, vb = invoke_checked(c.plain, a, x), invoke_checked(c.aop, b, x)
            @assert va === vb (c.name, x, va, vb)
            @assert (a.trace, a.consumed, a.array, a.value) ==
                    (b.trace, b.consumed, b.array, b.value) c.name
            if c.name == "exception_failure"
                for (f, s) in ((c.plain, a), (c.aop, b))
                    caught = try
                        f(s, x)
                        nothing
                    catch e
                        e
                    end
                    @assert caught === s.error
                end
            end
        end
        a, b = RuntimeState(), RuntimeState()
        @assert batch(timed_callable(c, c.plain), a, 257) ==
                batch(timed_callable(c, c.aop), b, 257) c.name
        @assert (a.trace, a.consumed, a.array, a.value) ==
                (b.trace, b.consumed, b.array, b.value) c.name
    end
    println(
        "SEMANTICS PASS: ",
        length(RUNTIME_CASES),
        " pairs; 4 inputs + 257 evolving operations; mutation/order/exception identity"
    )
end

median_runtime(v) = sort(v)[cld(length(v), 2)]
sample_batch(f::F, s, n) where F = @timed batch(f, s, n)
# One random UUID version 4 per Julia process; runtime_summary.py uses it to
# tell independent processes from copies of one CSV.
function new_run_uuid()
    bits = rand(UInt128)
    bits = (bits & ~(UInt128(0xf) << 76)) | (UInt128(0x4) << 76)
    bits = (bits & ~(UInt128(0x3) << 62)) | (UInt128(0x2) << 62)
    string(Base.UUID(bits))
end

# Identifies this fixture (source and case list) so runs can be compared.
function runtime_fixture_id()
    names = join((c.name for c in RUNTIME_CASES), ';')
    # `crc32c` is the public API of the same CRC-32C as `Base._crc32c`, so `fixture_id`
    # keeps its form and changes only with this file or the case list.
    crc = crc32c(vcat(read(@__FILE__), codeunits(names)))
    string(
        "runtime.jl:crc32c=",
        string(crc; base = 16, pad = 8),
        ":cases=",
        length(RUNTIME_CASES)
    )
end

function measure_runtime(path; samples = 9, target_seconds = 0.02)
    run_id =
        (new_run_uuid(), string(VERSION), runtime_fixture_id(), round(Int, time()*1000))
    assert_semantics()
    println(
        "Julia=",
        VERSION,
        " project=",
        Base.active_project(),
        " package=",
        pathof(AspectWeaver)
    )
    println(
        "run_uuid=",
        run_id[1],
        " fixture_id=",
        run_id[3],
        " started_unix_ms=",
        run_id[4]
    )
    versioninfo()
    open(path, "w") do io
        println(
            io,
            "case,sample,variant,iterations,seconds,bytes,allocations,gctime,checksum,order,",
            "run_uuid,julia_version,fixture_id,started_unix_ms"
        )
        for c in RUNTIME_CASES
            plain, aop = timed_callable(c, c.plain), timed_callable(c, c.aop)
            # Warm every concrete method and measurement barrier before calibration.
            for f in (plain, aop)
                batch(f, RuntimeState(), 1024)
                sample_batch(f, RuntimeState(), 1024)
            end
            iterations = 1024
            while true
                s = RuntimeState()
                t = sample_batch(plain, s, iterations)
                t.time >= target_seconds && break
                iterations *= 2
                iterations >= 2^24 && break
            end
            # Cap the slow side as well; the same count applies to each pair.
            slow = sample_batch(aop, RuntimeState(), iterations).time
            slow > 0.1 && (iterations = max(1024, round(Int, iterations*0.1/slow)))
            for sample = 1:samples
                variants =
                    isodd(sample) ? ((:plain, plain), (:aop, aop)) :
                    ((:aop, aop), (:plain, plain))
                for (order, (variant, f)) in enumerate(variants)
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
                                order,
                                run_id...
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
end

function dump_runtime_outputs(dir)
    mkpath(dir)
    for c in RUNTIME_CASES
        open(joinpath(dir, c.name*".ast.txt"), "w") do io
            show(io, MIME("text/plain"), RUNTIME_ASTS[c.name])
        end
        for (label, f) in (("plain", c.plain), ("aop", c.aop))
            open(joinpath(dir, c.name*"."*label*".typed.txt"), "w") do io
                show(
                    io,
                    MIME("text/plain"),
                    code_typed(f, Tuple{RuntimeState, UInt64}; optimize = true)
                )
            end
            open(joinpath(dir, c.name*"."*label*".llvm.txt"), "w") do io
                code_llvm(io, f, Tuple{RuntimeState, UInt64}; debuginfo = :none)
            end
            open(joinpath(dir, c.name*"."*label*".batch.llvm.txt"), "w") do io
                callable = timed_callable(c, f)
                code_llvm(
                    io,
                    batch,
                    Tuple{typeof(callable), RuntimeState, Int};
                    debuginfo = :none
                )
            end
        end
    end
    open(joinpath(dir, "allocation-api.txt"), "w") do io
        println(
            io,
            "Base.gc_alloc_count method: ",
            which(Base.gc_alloc_count, Tuple{Base.GC_Diff})
        )
        source = joinpath(Sys.BINDIR, "..", "share", "julia", "base", "timing.jl")
        println(io, "source=", abspath(source))
        for (i, line) in enumerate(readlines(source))
            if occursin("gc_alloc_count", line) ||
               occursin("poolalloc", line) ||
               occursin("gcstats", line) ||
               occursin("allocd", line)
                println(io, i, ": ", line)
            end
        end
        t = @timed [Ref(i) for i = 1:100]
        @assert t.bytes > 0 && Base.gc_alloc_count(t.gcstats) >= 100
        println(
            io,
            "API check PASS bytes=",
            t.bytes,
            " count=",
            Base.gc_alloc_count(t.gcstats)
        )
    end
end

if abspath(PROGRAM_FILE) == @__FILE__
    if isempty(ARGS) || ARGS[1] == "--check"
        assert_semantics()
        length(ARGS)>1 && dump_runtime_outputs(ARGS[2])
    else
        measure_runtime(ARGS[1])
        length(ARGS)>1 && dump_runtime_outputs(ARGS[2])
    end
end
