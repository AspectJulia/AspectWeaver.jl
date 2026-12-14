# WithArgs validation cost of reference and assignment joinpoints, and the validation of
# dynamic guards on them.
#
#   julia --startup-file=no --project=. benchmark/withargs_validation.jl out.csv [--count] [--only <regex>]
#
# Each case weaves P statements of one form with L Aspects whose Before Advice is
# WithArgs, all selecting every statement. A `_dynamic` case instead gives every Aspect
# a `RuntimeIf` guard and ordinary Before Advice. `--count` also counts the `preresolve`
# calls of reference, assignment and update joinpoints in one more weave per case, after
# all timing, by wrapping those methods; the wrappers stay for the rest of the process.
using AspectWeaver
using SHA

include(joinpath(@__DIR__, "..", "test", "support", "generated_names.jl"))

const FORMS = (
    reference = (:(a[i]), () -> @PointcutReference(:a)),
    field = (:(s.f), () -> @PointcutReference(:s)),
    assignment = (:(a[i] = v), () -> @PointcutAssignment(:a)),
    update = (:(a[i] += v), () -> @PointcutUpdateAssignment(:a))
)

const CASES = [
    (form = form, P = P, L = L, withargs = withargs, dynamic = false) for
    form in keys(FORMS) for (P, L) in ((10, 1), (10, 8), (1000, 1), (1000, 8)) for
    withargs in (true,)
]
# Ordinary Advice and few positions: validation must not cost them more.
append!(
    CASES,
    [
        (form = :reference, P = 10, L = 1, withargs = false, dynamic = false),
        (form = :assignment, P = 1000, L = 8, withargs = false, dynamic = false)
    ]
)
# Dynamic guards validate the resolution of each guarded position.
append!(
    CASES,
    [
        (form = form, P = P, L = L, withargs = false, dynamic = true) for
        form in (:reference, :assignment, :update) for (P, L) in ((10, 1), (1000, 8))
    ]
)

case_name(c) =
    "$(c.form)_P$(c.P)_L$(c.L)" * (c.dynamic ? "_dynamic" : c.withargs ? "" : "_plain")

function fixture(c)
    statement, pointcut = FORMS[c.form]
    input = Expr(:toplevel, (copy(statement) for _ = 1:c.P)...)
    advice =
        c.withargs ? @AdviceBeforeWithArgs(:mutable, jp -> :((args...) -> nothing)) :
        @AdviceBefore(jp -> :(() -> nothing))
    guarded() = c.dynamic ? pointcut() & RuntimeIf(:enabled) : pointcut()
    input, [Aspect(guarded(), advice) for _ = 1:c.L]
end

"""SHA-256 of `repr(x)` with only generated names renamed by their order of first use
(see test/support); names of `source` are kept."""
normalized_hash(x, source) = bytes2hex(
    sha256(
        repr(
            GeneratedNames.rename_generated(
                x,
                GeneratedNames.Renamer(GeneratedNames.source_symbols(source))
            )
        )
    )
)

median(values) = sort(values)[cld(length(values), 2)]

const PRERESOLVE_CALLS = Ref(0)
const WITHARGS_VALIDATION_CALLS = Ref(0)

"""Wrap the `preresolve` methods of reference, assignment and update joinpoints with a
call counter. Their definitions are evaluated again under another name from the
loaded sources."""
function install_counter!()
    weaving = AspectWeaver.Weaving
    root = joinpath(dirname(pathof(AspectWeaver)), "weaving", "joinpoint")
    for file in ("reference.jl", "assignment.jl", "refassign.jl")
        path = joinpath(root, file)
        parsed = Meta.parseall(read(path, String); filename = path)
        for ex in parsed.args
            Meta.isexpr(ex, :function) || continue
            call = ex.args[1]
            Meta.isexpr(call, :call) && call.args[1] === :preresolve || continue
            renamed = deepcopy(ex)
            renamed.args[1].args[1] = :__counted_preresolve
            Core.eval(weaving, renamed)
        end
    end
    for T in (
        weaving.JoinPointParamReference,
        weaving.JoinPointParamAssignment,
        weaving.JoinPointParamReferenceAssignment
    )
        Core.eval(
            weaving,
            :(
                function preresolve(
                    param::$T,
                    st::Expr,
                    withargs::Bool,
                    prefix::Symbol;
                    kwargs...
                )
                    $(PRERESOLVE_CALLS)[] += 1
                    __counted_preresolve(param, st, withargs, prefix; kwargs...)
                end
            )
        )
    end
    for file in ("reference.jl", "assignment.jl")
        path = joinpath(root, file)
        parsed = Meta.parseall(read(path, String); filename = path)
        for ex in parsed.args
            renamed = deepcopy(ex)
            rename_validation!(renamed)
            isequal(renamed, ex) && continue
            Core.eval(weaving, renamed)
        end
    end
    for T in (
        weaving.JoinPointParamReference,
        weaving.JoinPointParamAssignment,
        weaving.JoinPointParamReferenceAssignment
    )
        Core.eval(weaving, :(function validate_withargs(param::$T, st::Expr)
            $(WITHARGS_VALIDATION_CALLS)[] += 1
            __counted_validate_withargs(param, st)
        end))
    end
end

function rename_validation!(ex)
    if Meta.isexpr(ex, :function)
        call = ex.args[1]
        if Meta.isexpr(call, :call) && call.args[1] === :validate_withargs
            call.args[1] = :__counted_validate_withargs
            return ex
        end
    end
    ex isa Expr && foreach(rename_validation!, ex.args)
    ex
end

function main(args)
    output = args[1]
    count = "--count" in args
    only = let i = findfirst(==("--only"), args)
        isnothing(i) ? nothing : Regex(args[i+1])
    end
    cases = filter(c -> isnothing(only) || occursin(only, case_name(c)), CASES)
    samples, warmup = 9, 3
    rows = []
    open(output * ".samples.csv", "w") do raw
        println(raw, "case,sample,seconds,bytes,allocations,gc_seconds,hash")
        for c in cases
            name = case_name(c)
            input, aspects = fixture(c)
            original = deepcopy(input)
            diagnostics = WeaveDiagnostic[]
            reference = normalized_hash(weave(input, aspects; diagnostics), input)
            selected = sum(d.selected_count for d in diagnostics; init = 0)
            issues = count_issues(diagnostics)
            for _ = 1:warmup
                normalized_hash(
                    weave(input, aspects; diagnostics = WeaveDiagnostic[]),
                    input
                ) == reference || error("$name: unstable output")
            end
            times, bytes, allocations, gcs = Float64[], Int[], Int[], Float64[]
            for sample = 1:samples
                GC.gc()
                fresh = WeaveDiagnostic[]
                m = @timed weave(input, aspects; diagnostics = fresh)
                hash = normalized_hash(m.value, input)
                hash == reference || error("$name: unstable output")
                push!(times, m.time)
                push!(bytes, m.bytes)
                push!(allocations, Base.gc_alloc_count(m.gcstats))
                push!(gcs, m.gctime)
                println(
                    raw,
                    join(
                        (name, sample, m.time, m.bytes, allocations[end], m.gctime, hash),
                        ","
                    )
                )
            end
            input == original || error("$name: input changed")
            push!(
                rows,
                (;
                    name,
                    c.P,
                    c.L,
                    selected,
                    issues,
                    median_seconds = median(times),
                    min_seconds = minimum(times),
                    median_bytes = median(bytes),
                    median_allocations = median(allocations),
                    median_gc_seconds = median(gcs),
                    hash = reference
                )
            )
        end
    end
    calls = Dict{String, Int}()
    validations = Dict{String, Int}()
    if count
        install_counter!()
        for c in cases
            input, aspects = fixture(c)
            PRERESOLVE_CALLS[] = 0
            WITHARGS_VALIDATION_CALLS[] = 0
            # The wrappers are newer than this call's world.
            woven =
                Base.invokelatest(weave, input, aspects; diagnostics = WeaveDiagnostic[])
            hash = normalized_hash(woven, input)
            hash == only_hash(rows, case_name(c)) ||
                error("$(case_name(c)): counted output differs")
            calls[case_name(c)] = PRERESOLVE_CALLS[]
            validations[case_name(c)] = WITHARGS_VALIDATION_CALLS[]
        end
    end
    open(output, "w") do io
        println(
            io,
            "case,P,L,selected,issues,median_seconds,min_seconds,median_bytes,median_allocations,median_gc_seconds,preresolve_calls,withargs_validation_calls,hash,julia,os"
        )
        for r in rows
            println(
                io,
                join(
                    (
                        r.name,
                        r.P,
                        r.L,
                        r.selected,
                        r.issues,
                        r.median_seconds,
                        r.min_seconds,
                        r.median_bytes,
                        r.median_allocations,
                        r.median_gc_seconds,
                        get(calls, r.name, "NOT_RUN"),
                        get(validations, r.name, "NOT_RUN"),
                        r.hash,
                        VERSION,
                        Sys.KERNEL
                    ),
                    ","
                )
            )
        end
    end
end

count_issues(diagnostics) = count(d -> !(d.kind in (:matched, :no_match)), diagnostics)
only_hash(rows, name) = first(r.hash for r in rows if r.name == name)

main(ARGS)
