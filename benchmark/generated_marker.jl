# When the input has a `@generated` marker, indexing asks for each function definition
# whether its body has one. This measures `structure_index` on definitions nested to
# depth D, without a marker, with one outside the definitions, and with one in the
# innermost body. Dependency-free:
#   julia --startup-file=no --project=<package copy> benchmark/generated_marker.jl output.csv
#   julia --startup-file=no --project=<package copy> benchmark/generated_marker.jl --dump out.txt
# Each case runs once to compile, then `samples` times with `GC.gc()` before each; the
# CSV has the minimum and median time, minimum bytes and allocation count, and the
# number of nodes the marker scans visit (`scanned_before`, as a scan per body, and
# `scanned_shared`, as a scan shared by nested bodies; both counted by this script's
# model of the scans, not by the package). `--dump` writes the indexes, selections,
# diagnostics and errors of every case and of edge inputs as text, for comparing two
# package copies.
using AspectWeaver

const W = AspectWeaver.Weaving

include(joinpath(@__DIR__, "..", "test", "support", "generated_names.jl"))
const DEPTHS = (1, 10, 100, 400)
const MARKERS = ("none", "outside", "inside")

"""Definitions nested to `depth`, each body with two calls, the next definition and a
return. `marker` adds `@generated g(x) = :(x)` after them ("outside") or an optionally
generated branch to the innermost body ("inside")."""
function nested_fixture(depth, marker; form = :function)
    inner = marker == "inside" ? Meta.parse("if @generated\n:(x)\nelse\nx\nend") : :x
    def = nothing
    for d = depth:-1:1
        body = Expr(
            :block,
            LineNumberNode(d, :bench),
            :(identity($d)),
            :(identity($(d + 1))),
            something(def, inner),
            :x
        )
        def =
            form == :function ? Expr(:function, :($(Symbol("f", d))(x)), body) :
            Expr(:(->), :x, body)
    end
    stmts = Any[def]
    marker == "outside" && push!(stmts, :(@generated g(x) = :(x)))
    Expr(:toplevel, stmts...)
end

"""`count` depth-1 definitions, the shallow input; with a marker outside them."""
flat_fixture(count) = Expr(
    :toplevel,
    (Expr(:function, :($(Symbol("f", i))(x)), :(identity($i); x)) for i = 1:count)...,
    :(@generated g(x) = :(x))
)

# Model of the scans: every definition body outside quoted code, when any marker exists.
model_marker(ex) =
    ex isa Expr && ex.head === :macrocall && ex.args[1] === Symbol("@generated")
function model_has_marker(ex)
    ex isa Expr || return false
    model_marker(ex) || any(model_has_marker, ex.args)
end
model_body(ex) =
    ex isa Expr &&
    (ex.head in (:function, :(->)) || ex.head === :(=) && ex_call(ex.args[1])) &&
    length(ex.args) == 2 ? ex.args[2] : nothing
ex_call(x) = x isa Expr && (x.head === :call || x.head === :where)
function model_bodies!(out, ex)
    ex isa Expr || return out
    ex.head in (:quote, :inert) && return out
    body = model_body(ex)
    body isa Expr && push!(out, body)
    foreach(a -> model_bodies!(out, a), ex.args)
    out
end
# Nodes one scan visits, stopping at the first marker.
function model_scan(ex, visited, memo)
    ex isa Expr || return false
    !isnothing(memo) && haskey(memo, ex) && return memo[ex]
    visited[] += 1
    ex.head in (:quote, :inert) && return false
    model_marker(ex) && return true
    body = model_body(ex)
    for a in ex.args
        found = model_scan(a, visited, memo)
        a === body && !isnothing(memo) && (memo[a] = found)
        found && return true
    end
    false
end
function model_counts(input)
    model_has_marker(input) || return (0, 0)
    bodies = model_bodies!(Expr[], input)
    before, shared = Ref(0), Ref(0)
    memo = IdDict{Expr, Bool}()
    for b in bodies
        model_scan(b, before, nothing)
        model_scan(b, shared, memo)
    end
    (before[], shared[])
end

function plan_for(kind)
    kind == "xml" && return nothing
    plan = W.WalkPlan()
    W.plan_pointcut!(plan, AspectWeaver.PointcutExecutionFunction(nothing))
    plan
end

function cases()
    out = Tuple{String, Expr}[]
    for marker in MARKERS, depth in DEPTHS
        push!(out, ("function_d$(depth)_$marker", nested_fixture(depth, marker)))
    end
    for marker in MARKERS
        push!(out, ("arrow_d100_$marker", nested_fixture(100, marker; form = :arrow)))
    end
    push!(out, ("flat_400_outside", flat_fixture(400)))
    out
end

"""Edge inputs: markers in quoted and inert code, wrapped and nested generated
definitions, malformed macro calls and a non-Base `@generated`."""
function edge_inputs()
    p(s) = Meta.parse(s)
    malformed = Expr(:function, :(h(x)), Expr(:block, Expr(:macrocall), :x))
    malformed_inner = Expr(
        :function,
        :(h(x)),
        Expr(:block, Expr(:function, :(k(y)), Expr(:block, Expr(:macrocall), :y)), :x)
    )
    Any[
        (
            "quoted",
            p(
                "function f(x)\n q = :(@generated g(y) = y)\n function h(z)\n z\n end\n x\nend"
            )
        ),
        (
            "inert",
            Expr(
                :toplevel,
                Expr(
                    :function,
                    :(f(x)),
                    Expr(:block, Expr(:inert, :(@generated g(y) = y)), :x)
                ),
                :(@generated g(x) = :(x))
            )
        ),
        (
            "nested_generated",
            p(
                "function f(x)\n @generated g(y) = :(y)\n function h(z)\n @inline @generated k(w) = :(w)\n z\n end\n x\nend"
            )
        ),
        (
            "doc_generated",
            Expr(
                :function,
                :(f(x)),
                Expr(
                    :block,
                    Expr(
                        :macrocall,
                        GlobalRef(Core, Symbol("@doc")),
                        LineNumberNode(1, :bench),
                        "doc",
                        :(@generated g(y) = :(y))
                    ),
                    :x
                )
            )
        ),
        (
            "optional_middle",
            p(
                "function f(x)\n function g(y)\n if @generated\n :(y)\n else\n y\n end\n end\n function h(z)\n z\n end\n x\nend"
            )
        ),
        (
            "qualified",
            p(
                "function f(x)\n function g(y)\n Base.@generated k(w) = :(w)\n y\n end\n x\nend"
            )
        ),
        (
            "other_macro",
            p(
                "function f(x)\n function g(y)\n Foo.@generated k(w) = :(w)\n y\n end\n @generated m(v) = :(v)\n x\nend"
            )
        ),
        ("malformed", Expr(:toplevel, malformed, :(@generated g(x) = :(x)))),
        ("malformed_inner", Expr(:toplevel, malformed_inner, :(@generated g(x) = :(x)))),
        ("malformed_nomarker", Expr(:toplevel, malformed)),
        (
            "malformed_assign",
            Expr(
                :toplevel,
                Expr(:function, :(h(x)), Expr(:block, Expr(:(=)), :(k(y) = y), :x)),
                :(@generated g(x) = :(x))
            )
        ),
        (
            "shared_body",
            let b = p(
                    "begin\n function k(y)\n if @generated\n :(y)\n else\n y\n end\n end\n 1\nend"
                )
                Expr(:toplevel, Expr(:function, :(f(x)), b), Expr(:function, :(g(x)), b))
            end
        ),
        (
            "short_and_arrow",
            p(
                "begin\n f(x) = begin\n g = y -> begin\n h(z) = (@generated; z)\n y\n end\n x\n end\nend"
            )
        )
    ]
end

function dump_index(io, input, kind)
    index = try
        W.structure_index(input; plan = plan_for(kind))
    catch err
        println(io, "  error ", typeof(err), ": ", sprint(showerror, err))
        return
    end
    println(
        io,
        "  n=",
        length(index.occurrences),
        " parents=",
        index.parents,
        " order=",
        index.order
    )
    for (id, (pos, type)) in index.occurrences
        generated = type isa W.FunctionDefinitionNode ? repr(type.generated) : ""
        println(io, "  ", id, " ", pos, " ", nameof(typeof(type)), " ", generated)
    end
end

function dump_weave(io, input, strict)
    pc = AspectWeaver.PointcutExecutionFunction(nothing)
    aspects = [Aspect(pc, @AdviceBefore(jp -> :(() -> nothing)))]
    diagnostics = WeaveDiagnostic[]
    out = try
        weave(input, aspects; strict, diagnostics)
    catch err
        println(
            io,
            "  weave strict=",
            strict,
            " error ",
            typeof(err),
            ": ",
            sprint(showerror, err)
        )
        return
    end
    # Only generated names are renamed, in first-appearance order (see test/support).
    names = GeneratedNames.Renamer(GeneratedNames.source_symbols(input))
    text = repr(GeneratedNames.rename_generated(out, names))
    println(io, "  weave strict=", strict, " length=", length(text), " hash=", hash(text))
    for d in diagnostics
        println(io, "  diagnostic ", GeneratedNames.rename_text(names, repr(d)))
    end
end

function dump_all(path)
    open(path, "w") do io
        for (name, input) in vcat(cases(), edge_inputs())
            println(io, name)
            for kind in ("xml", "walk")
                println(io, " ", kind)
                dump_index(io, input, kind)
            end
            dump_weave(io, input, true)
            dump_weave(io, input, false)
        end
    end
end

function measure(path; samples = 9)
    open(path, "w") do io
        println(
            io,
            "case,index,seconds_min,seconds_median,bytes,allocs,scanned_before,scanned_shared"
        )
        for (name, input) in cases(), kind in ("xml", "walk")
            plan = plan_for(kind)
            W.structure_index(input; plan)
            times, bytes, allocs = Float64[], typemax(Int), typemax(Int)
            for _ = 1:samples
                GC.gc()
                stats = @timed W.structure_index(input; plan)
                push!(times, stats.time)
                bytes = min(bytes, stats.bytes)
                allocs = min(allocs, Base.gc_alloc_count(stats.gcstats))
            end
            sort!(times)
            before, shared = model_counts(input)
            println(
                io,
                join(
                    (name, kind, times[1], times[(end+1)÷2], bytes, allocs, before, shared),
                    ","
                )
            )
            flush(io)
        end
    end
end

if length(ARGS) == 2 && ARGS[1] == "--dump"
    dump_all(ARGS[2])
elseif length(ARGS) == 1
    measure(ARGS[1])
else
    throw(ArgumentError("usage: generated_marker.jl output.csv | --dump out.txt"))
end
