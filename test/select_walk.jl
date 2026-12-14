module SelectWalkTests

using AspectWeaver
using Test

const W = AspectWeaver.Weaving

struct FeatureQueryProbe <: Pointcut
    name::Symbol
    value::Bool
    trace::Vector{Symbol}
end

function feature_probe(pc::FeatureQueryProbe)
    push!(pc.trace, pc.name)
    pc.value
end
W.reads_zero_index(pc::FeatureQueryProbe) = feature_probe(pc)
W.selects_operations(pc::FeatureQueryProbe) = feature_probe(pc)
W.selects_default_arguments(pc::FeatureQueryProbe) = feature_probe(pc)

@testset "Feature queries preserve operand order and short circuiting" begin
    for query in (W.reads_zero_index, W.selects_operations, W.selects_default_arguments)
        trace = Symbol[]
        yes = FeatureQueryProbe(:yes, true, trace)
        no = FeatureQueryProbe(:no, false, trace)
        for pc in (yes | no, yes & no, Except(yes, no), yes & Within(no), yes & CFlow(no))
            empty!(trace)
            @test query(pc)
            @test trace == [:yes]
        end
        for pc in (no | yes, no & yes, Except(no, yes), no & Within(yes), no & CFlow(yes))
            empty!(trace)
            @test query(pc)
            @test trace == [:no, :yes]
        end
        empty!(trace)
        @test !query(no & RuntimeIf(:ready) & Within(no) & CFlow(no))
        @test trace == [:no, :no, :no]
    end
end

include(joinpath(@__DIR__, "support", "generated_names.jl"))

walk_include(x) = Meta.isexpr(x, :call) && length(x.args) == 2 && x.args[1] === :include

"""A source file as indexed by weave, with its own includes left out."""
function walk_source(file)
    function strip(x)
        x isa Expr || return x
        x.head in (:quote, :inert) && return x
        Expr(x.head, (strip(a) for a in x.args if !walk_include(a))...)
    end
    parsed = strip(Meta.parseall(read(file, String); filename = file))
    prepared = W.pre_weave(dirname(file), true; copy = true)(parsed)
    Expr(:toplevel, W.top_statements(prepared)...)
end

const WALK_SYNTAX = quote
    module Outer
    module Inner
    using Base: push!
    @attr hot f(x) = push!(xs, @attr(cold, g(x)))
    @attr hot y = a.b[1] + c[2, 3]
    function work(a, b::Int = 2; k...)
        a .+= b
        s.f = a |> h |> length
        t, u = a
        (p, q.r) = (1, 2)
        z::Int = 3
        x = get(d, s.t, 0)
        w[1] = map(xs) do v
            v * 2
        end
        for i = 1:3, j in a
            k += i
        end
        m = [g(i) for i in a if i > 0]
        n = (x -> x + 1)(2)
        o = function (v)
            v
        end
        v = Vector{Int}(undef, 2)
        F{T}(x)
        x .= f.(a) .+ 1
        @. r = a + b
        e2 = a .&& (b .|| f.(c))
        c2 = a .< f.(b) .<= c
        d2 = a < b .> c
        e = factory().field + factory()[end] + (a, a)[1] + f().a.b[g(1)]
        factory().x = (p, q)[2].y
        factory()[1] += 2
        Vector{UInt8}[1, 2] .+ F{T}.x
        (h, k)[1](x)
        return a
    end
    struct S{T} <: A
        x::T
        S(x) = new{typeof(x)}(x)
    end
    mutable struct M
        y
    end
    @generated function gen(x)
        :(x + 1)
    end
    # A macro's do block passes its callback as the macro's first argument.
    @m(a) do v
        push!(xs, v)
        @generated gm(y) = :(y)
    end
    @m(v -> push!(xs, v), a)
    end
    baremodule Bare
    q() = 1
    end
    end
    let a = f(1), b
        g(a)
    end
    struct Bad{}
        x
    end
    keyed(x; kwargs::Any = 1, k = push!(xs, x)) = x
    (; k = 1) -> g(k)
    bounded(x::T, y::S) where {S <: Vector{T}} where {Int <: T <: Real} = push!(xs, y)
    unbounded(x::(Vector{T} where {T <: Real})) where {U >: Int} = x
    ((x::T) where {T <: Real}) -> g(x)
    function Base.show54(io, x = 1, ::Int = 2; k = x)::Nothing
        nothing
    end
    @generated gen54(x = 1) = :(x)
end

"""Unsupported syntax; walk indexing must report what XML indexing reports."""
const WALK_UNSUPPORTED = [
    Expr(:block, Expr(:(=), Expr(:curly, :T, :X), 1), :(push!(xs, 1))),
    Expr(:block, Expr(:function, Expr(:vect, :x), :x), :(push!(xs, 1))),
    Expr(:block, Expr(:for, :x, :(f(x))), :(g(1))),
    Expr(:block, Expr(:(+=), :(f(x)), 1), :(g(1))),
    Expr(:block, Expr(:macro, :m, :(1)), :(g(1)))
]

const WALK_POINTCUTS = let
    call = @PointcutCallFunction(:push!)
    get = @PointcutCallFunction("get")
    exec = @PointcutExecutionFunction(nothing)
    [
        call,
        get,
        @PointcutCallFunction(nothing),
        @PointcutCallFunction(""),
        @PointcutCallFunction(:+),
        @PointcutCallFunction(:f, 1),
        @PointcutCallFunction(:|>),
        @PointcutCallFunction(:h),
        @PointcutCallFunction(:map, 2),
        @PointcutCallFunction(:&&),
        @PointcutCallFunction(:<, 3),
        @PointcutCallFunction(:||) & Broadcasting(),
        exec,
        @PointcutExecutionFunction(:work),
        @PointcutExecutionFunction("e"),
        @PointcutExecutionFunction(""),
        @PointcutExecutionFunction(
            :work,
            [AAny(:a), AType(:Int, :b; hasdefault = true), KVAAny(:k)]
        ),
        @PointcutExecutionDoBlock(),
        @PointcutExecutionArrow(),
        @PointcutExecutionAnonymousFunction([AAny()]),
        @PointcutAssignment(nothing),
        @PointcutAssignment(:z),
        @PointcutAssignment(nothing, Int),
        @PointcutAssignmentArray(nothing),
        @PointcutAssignmentStruct(nothing),
        @PointcutReference(nothing),
        @PointcutReference(:a),
        @PointcutReference(""),
        @PointcutReferenceStruct(nothing),
        Pointcut(:reference; pattern = NamePrefix("")),
        @PointcutReference(nothing) & Within(@PointcutCallFunction(:+)),
        @PointcutCallFunction(nothing) & Within(@PointcutReference(nothing)),
        @PointcutReferenceArray(nothing),
        @PointcutReferenceStruct("s"),
        @PointcutUpdateAssignment(nothing),
        @PointcutUpdateAssignment(:k, :+),
        @PointcutFor(),
        @PointcutFor(2),
        @PointcutGenerator(),
        @PointcutModule(nothing),
        @PointcutModule(nothing, false),
        @PointcutStruct(nothing),
        @PointcutStruct(:M, true),
        call | get,
        get | call,
        call & get,
        (call | get) & Within(exec),
        @PointcutCallFunction(nothing) & Within(@PointcutFor()) & Within(exec),
        Pointcut(:call_function; pattern = NamePrefix("pu")),
        Pointcut(:assignment; pattern = NamePrefix("")),
        @PointcutCallFunction(nothing) & Tagged(:cold),
        @PointcutCallFunction(nothing) & Broadcasting(),
        @PointcutCallFunction(nothing) & Broadcasting(false),
        @PointcutAssignment(nothing) & Broadcasting(),
        @PointcutUpdateAssignment(nothing) & Broadcasting(false),
        exec & Tagged(:hot),
        @PointcutAssignment(nothing) & Tagged(:hot),
        @PointcutModule(:Inner) & ModulePath((:Outer, :Inner)),
        @PointcutModule(nothing) & ModulePath((:Inner,)),
        @PointcutCallFunction(nothing) & WithinModule((:Outer, :Inner)),
        @PointcutCallFunction(nothing) & WithinModule((:AspectWeaver,)),
        call & RuntimeArgs(:Int),
        (call & RuntimeArgs(:Int)) | (get & RuntimeIf(:pred)),
        exec & Within(@PointcutStruct(nothing)),
        (exec | @PointcutCallFunction(nothing)) & Within(exec),
        @PointcutCallFunction(nothing) & InSourceFile((@__FILE__)),
        @PointcutReference(nothing) &
        AtSource((@__FILE__); first_line = 30, last_line = 45),
        exec & AtSource((@__FILE__); first_line = 28),
        @PointcutCallFunction(nothing) &
        Within(exec & AtSource((@__FILE__); first_line = 28, last_line = 60)),
        @PointcutCallFunction(nothing) & InSourceFile(
            joinpath(pkgdir(AspectWeaver), "src", "weaving", "epath", "select.jl")
        ),
        @PointcutAssignment(nothing) & AtSource(
            joinpath(pkgdir(AspectWeaver), "src", "weaving", "epath", "select.jl");
            first_line = 1,
            last_line = 300
        ),
        exec & HasKeyword(:k),
        exec & HasKeyword(:k; variadic = true, hasdefault = false),
        exec & HasKeyword(:k; variadic = false),
        exec & HasKeyword(:b),
        exec & HasKeyword(:kwargs),
        exec & HasKeyword(:kwargs; type = :Any),
        @PointcutExecutionArrow() & HasKeyword(:k),
        @PointcutCallFunction(nothing) & HasKeyword(:k),
        @PointcutCallFunction(nothing) & Within(exec & HasKeyword(:k)),
        Except(exec, exec & HasKeyword(:k; hasdefault = false)),
        @PointcutReference(nothing) & ReferenceKind(:index),
        @PointcutReference(nothing) & ReferenceKind(:field),
        @PointcutReferenceArray(nothing) & ReferenceKind(:field),
        @PointcutReferenceStruct(nothing) & ReferenceKind(:index),
        @PointcutReference(:a) & ReferenceKind(:field) & Tagged(:hot),
        @PointcutAssignment(nothing) & ReferenceKind(:field),
        @PointcutCallFunction(nothing) &
        Within(@PointcutReference(nothing) & ReferenceKind(:index)),
        Except(
            @PointcutReference(nothing),
            @PointcutReference(nothing) & ReferenceKind(:field)
        ),
        exec & HasWhereUpperBound(:Real),
        exec & HasWhereUpperBound(:Real; parameter = :T),
        exec & HasWhereUpperBound(:(Vector{T}); parameter = :S),
        exec & HasWhereUpperBound(:Int),
        exec & HasWhereUpperBound(:Pointcut),
        @PointcutExecutionArrow() & HasWhereUpperBound(:Real),
        @PointcutCallFunction(:push!) & Within(exec & HasWhereUpperBound(:Real)),
        Except(exec, exec & HasWhereUpperBound(:Real)),
        PC(:default_argument),
        PC(:default_argument; owner = :work),
        PC(:default_argument; owner = "show", parameter = "k", keyword = true),
        PC(:default_argument; keyword = false, position = 2),
        PC(:default_argument; parameter = ""),
        PC(:default_argument; parameter = :x),
        PC(:default_argument) & Within(exec),
        PC(:default_argument) & Within(@PointcutModule(:Inner)),
        PC(:default_argument) & Tagged(:hot),
        PC(:default_argument) | call,
        Except(PC(:default_argument), PC(:default_argument; keyword = true)),
        @PointcutCallFunction(nothing) & Within(PC(:default_argument))
    ]
end

"""Real sources walked file by file. Together with `WALK_SYNTAX` they reach every XML
element, element nesting, attribute shape and pointcut outcome that walking every
`src` and `test` file reached on 2026-11-03 (323 distinct features against 240 from
the samples alone), in about a fifth of the time. Replace a file that is removed."""
const WALK_FILES = [
    "src/AspectWeaver.jl",
    "src/tools/Tools.jl",
    "src/tools/inspection.jl",
    "src/weaving/advice/advicearound.jl",
    "src/weaving/advice/runtimearound.jl",
    "src/weaving/aspect.jl",
    "src/weaving/epath/extract.jl",
    "src/weaving/epath/select.jl",
    "src/weaving/joinpoint/joinpoint.jl",
    "src/weaving/pipeline/emit.jl",
    "src/weaving/pointcut/callfunction.jl",
    "test/aspect_bundles.jl",
    "test/fixtures/registration_lifetime.jl",
    "test/copy_isolation_contract.jl",
    "test/performance_optimizations.jl",
    "test/post_weave_allocation.jl",
    "test/sample_improvements.jl",
    "test/select_walk.jl",
    "test/useasp.jl",
    "test/withargs_execution_destructuring.jl",
    "test/withargs_extended.jl",
    "test/withargs_reference_layouts.jl",
    "test/xml_inference_optimizations.jl"
]

walk_report(records) =
    (err, location) -> push!(
        records,
        (
            sprint(showerror, err),
            location.position,
            location.file,
            location.line,
            location.attributes
        )
    )

function walk_index(st, plan; default_arguments = false)
    records = []
    index = try
        W.structure_index(st; on_unsupported = walk_report(records), plan, default_arguments)
    catch err
        err
    end
    (index, records)
end

"""The syntax of an occurrence; a default value keeps only its right-hand side."""
walk_expr(type) = type isa W.DefaultArgumentNode ? type.expr : type.full_expr

"""Selections by XPath and by predicates over one input, for every pointcut, with a
plan for that pointcut alone and, if `combined`, with one plan for all of them. The XML
and walk indexes have default values exactly when the plan selects them, as the weaver
builds them."""
function compare_selections(st, pointcuts = WALK_POINTCUTS; combined = true)
    xml_indexes = Dict(
        defaults => walk_index(st, nothing; default_arguments = defaults) for
        defaults in unique(W.selects_default_arguments.(pointcuts))
    )
    all_pointcuts = W.WalkPlan()
    @test all(pc -> W.plan_pointcut!(all_pointcuts, pc), pointcuts)
    all_defaults = any(W.selects_default_arguments, pointcuts)
    for plan in (combined ? (all_pointcuts, nothing) : (nothing,))
        for pc in pointcuts
            single = something(plan, W.WalkPlan())
            isnothing(plan) && @test W.plan_pointcut!(single, pc)
            defaults = isnothing(plan) ? W.selects_default_arguments(pc) : all_defaults
            xml, xml_records = get!(
                () -> walk_index(st, nothing; default_arguments = defaults),
                xml_indexes,
                defaults
            )
            walk, walk_records = walk_index(st, single; default_arguments = defaults)
            @test walk_records == xml_records
            if xml isa Exception
                @test typeof(walk) == typeof(xml)
                continue
            end
            @test isnothing(walk.doc)
            xml_queries = Dict{Any, Vector{W.EzXML.Node}}()
            walk_queries = Dict{Any, Vector{Int}}()
            expected = W.selected_occurrences(xml, pc, xml_queries)
            actual = W.selected_occurrences(walk, pc, walk_queries)
            @test first.(actual) == first.(expected)
            @test typeof.(last.(actual)) == typeof.(last.(expected))
            @test all(
                ((a, e),) -> walk_expr(a[2]) == walk_expr(e[2]),
                zip(actual, expected)
            )
            xml_nodes = W.selected_nodes!(xml, pc, xml_queries)
            walk_ids = W.selected_ids!(walk, pc, walk_queries)
            @test [W.dynamic_guard(walk, pc, walk_queries, id) for id in walk_ids] == [
                W.dynamic_guard(xml, pc, xml_queries, W.occurrence_id(node)) for
                node in xml_nodes
            ]
        end
    end
end

@testset "Walk selection equals XPath selection" begin
    compare_selections(
        Expr(:toplevel, W.top_statements(W.pre_weave(pwd(), true)(WALK_SYNTAX))...)
    )
    for ex in WALK_UNSUPPORTED
        compare_selections(Expr(:toplevel, ex))
    end
    # Expanding `@.` before indexing yields plain dotted syntax, selected alike.
    expanded = W.pre_weave(pwd(), true; expand_dot = true)(quote
        @. y = f(x) && g(x) < h(x) < 1
        Base.@. z += a || push!(xs, b)
    end)
    @test !occursin("@__dot__", string(expanded))
    expanded = Expr(:toplevel, W.top_statements(expanded)...)
    compare_selections(expanded)
    for (pc, count) in (
        @PointcutCallFunction(:&&) => 1,
        @PointcutCallFunction(:<, 3) => 1,
        @PointcutCallFunction(:||) & Broadcasting() => 1,
        @PointcutCallFunction(:push!) & Broadcasting() => 1
    )
        plan = W.WalkPlan()
        @test W.plan_pointcut!(plan, pc)
        @test length(W.selected_occurrences(first(walk_index(expanded, plan)), pc)) == count
    end
    for file in WALK_FILES
        source = walk_source(joinpath(pkgdir(AspectWeaver), file))
        compare_selections(source; combined = false)
    end
end

@testset "Default argument selections plan a walk" begin
    before = @AdviceBefore(jp -> :(() -> nothing))
    defaults = PC(:default_argument)
    for pc in (defaults, defaults & Within(@PointcutExecutionFunction(nothing)))
        plan = W.walk_plan([Aspect(pc, before)])
        @test !isnothing(plan) && plan.default_arguments
    end
    @test !W.WalkPlan().default_arguments
    st = Expr(:toplevel, W.top_statements(W.pre_weave(pwd(), true)(WALK_SYNTAX))...)
    kinds(index) = count(t -> t isa W.DefaultArgumentNode, index.occurrences.types)
    # A plan that selects default values extracts their definitions; others extract
    # none, and an index not built for them has none.
    plan = W.WalkPlan()
    @test W.plan_pointcut!(plan, defaults)
    @test kinds(first(walk_index(st, plan; default_arguments = true))) ==
          kinds(first(walk_index(st, nothing; default_arguments = true))) ==
          6
    for pc in (@PointcutExecutionFunction(nothing), @PointcutCallFunction(nothing))
        plan = W.WalkPlan()
        @test W.plan_pointcut!(plan, pc)
        @test kinds(first(walk_index(st, plan))) == 0
    end
end

"""The generated-execution reasons of an input, by XPath and by walking."""
function walk_generated_reasons(ex)
    st = Expr(:toplevel, W.top_statements(W.pre_weave(pwd(), true)(ex))...)
    plan = W.WalkPlan()
    @test W.plan_pointcut!(plan, @PointcutExecutionFunction(nothing))
    map((nothing, plan)) do p
        index = first(walk_index(st, p))
        [
            t.generated.reason for
            t in index.occurrences.types if t isa W.FunctionDefinitionNode &&
                !isnothing(t.generated) &&
                !isnothing(t.generated.macro_position)
        ]
    end
end

@testset "A macro's do callback is inside the macro" begin
    generated = :(@generated g(y) = :(y))
    # The do form, its arrow form, and the same callbacks under a plain call.
    forms = (
        :(@m(a) do x
            $generated
        end),
        :(@m(x -> $generated, a)),
        :(@m() do x
            @n() do z
                $generated
            end
        end),
        :(@m(x -> @n(z -> $generated))),
        :(map(a) do x
            $generated
        end),
        :(map(x -> $generated, a))
    )
    reasons = map(walk_generated_reasons, forms)
    macro_reason =
        ["Generated execution inside an unexpanded enclosing macro is unsupported"]
    nested_reason = ["Nested generated definitions are unsupported"]
    @test reasons[1] == reasons[2] == (macro_reason, macro_reason)
    @test reasons[3] == reasons[4] == (macro_reason, macro_reason)
    @test reasons[5] == reasons[6] == (nested_reason, nested_reason)
    # The macro arguments around the callback keep the macro depth.
    @test walk_generated_reasons(:(@m($generated) do x
        x
    end)) == (macro_reason, macro_reason)
end

"""Normalized woven source: generated names renamed; `originals` and literals kept."""
walk_normalized(ex, originals = Set{Symbol}()) =
    repr(GeneratedNames.rename_generated(ex, GeneratedNames.Renamer(originals)))

@testset "Shared generated-name rule" begin
    G = GeneratedNames
    for (label, a, b, same) in G.comparison_cases()
        @testset "$label" begin
            @test (G.rename_generated(a) == G.rename_generated(b)) == same
        end
    end
    # A generated-looking name of the original source is kept, as are its numbers.
    source(n) = Expr(:call, :f, Symbol("##src#", n), Symbol("##walk#", n))
    keep(x) = G.rename_generated(x, G.Renamer(G.source_symbols(x)))
    @test keep(source(1)) != keep(source(2))
    @test keep(source(1)) == source(1)
    # Derived names keep their shared prefix; literals keep their exact values.
    out = G.rename_generated(
        Expr(:call, Symbol("##w#7"), Symbol("##w#7#callee"), Symbol("###w#7#9"), "##w#7")
    )
    @test out == Expr(
        :call,
        Symbol("##w#g1"),
        Symbol("##w#g1#callee"),
        Symbol("###w#g1#g2"),
        "##w#7"
    )
    @test G.rename(G.Renamer(), Symbol("#AspectWeaver#registered_weaver")) ===
          Symbol("#AspectWeaver#registered_weaver")
end

# An observer makes weave select from the XML index.
const XML_ROUTE = (;
    before = _ -> nothing,
    input = _ -> nothing,
    selection = (_...) -> nothing,
    emit = () -> nothing
)

@testset "Walk weaving equals XML weaving" begin
    before = @AdviceBefore(jp -> :(() -> nothing))
    for aspects in (
        [Aspect(@PointcutCallFunction(:push!), before)],
        [Aspect(@PointcutExecutionFunction(nothing), before)],
        [Aspect(PC(:default_argument), before)],
        [
            Aspect(PC(:default_argument; keyword = false), before),
            Aspect(@PointcutCallFunction(:push!), before)
        ],
        [
            Aspect(
                @PointcutCallFunction("get") & Within(@PointcutExecutionFunction(nothing)),
                before
            ),
            Aspect(@PointcutAssignment(nothing), before),
            Aspect(@PointcutExecutionFunction(:work) & RuntimeIf(:pred), before)
        ]
    )
        for ex in (
            WALK_SYNTAX,
            walk_source(
                joinpath(pkgdir(AspectWeaver), "src", "weaving", "pipeline", "weaver.jl")
            )
        )
            run(route) =
                try
                    records = WeaveDiagnostic[]
                    out = weave(
                        ex,
                        aspects;
                        sym_prefix = :walk,
                        strict = false,
                        diagnostics = records,
                        _inspection = route
                    )
                    (
                        walk_normalized(out, GeneratedNames.source_symbols(ex)),
                        [
                            (
                                r.kind,
                                r.selected_count,
                                r.applied_count,
                                r.message,
                                getproperty.(r.locations, :position)
                            ) for r in records
                        ]
                    )
                catch err
                    typeof(err)
                end
            @test run(nothing) == run(XML_ROUTE)
        end
    end
end


struct WalkExtensionToken end
struct WalkExtensionKind <: AspectWeaver.Weaving.ExprType
    attributes::Vector{Symbol}
end
AspectWeaver.Weaving.extract(
    ::WalkExtensionToken,
    parent = nothing,
    argindex = 1;
    do_callback = false
) = WalkExtensionKind([:t])
# An extension kind may write a built-in element name, which only XPath selects.
function AspectWeaver.Weaving.to_xml(::WalkExtensionKind)
    node = W.EzXML.ElementNode("call")
    node["name"] = "foo"
    node["attr"] = "t"
    node
end

@testset "Extension kinds keep the XML index" begin
    st = Expr(:toplevel, Expr(:block, WalkExtensionToken(), :(foo(1))))
    for pc in (@PointcutCallFunction(:foo), @PointcutCallFunction(nothing) & Tagged(:t))
        plan = W.WalkPlan()
        @test W.plan_pointcut!(plan, pc)
        walk, _ = walk_index(st, plan)
        xml, _ = walk_index(st, nothing)
        @test !isnothing(walk.doc)
        @test first.(W.selected_occurrences(walk, pc)) ==
              first.(W.selected_occurrences(xml, pc))
    end
    @test first.(
        W.selected_occurrences(first(walk_index(st, nothing)), @PointcutCallFunction(:foo))
    ) == [(1, 1), (1, 2)]
end

struct WalkParentExtensionToken end
AspectWeaver.Weaving.extract(
    ::WalkParentExtensionToken,
    parent::Expr,
    argindex::Int;
    do_callback = false
) = WalkExtensionKind([:t])

struct WalkRootExtensionToken end
AspectWeaver.Weaving.extract(
    ::WalkRootExtensionToken,
    parent::Nothing,
    argindex::Int;
    do_callback = false
) = WalkExtensionKind([:t])

@testset "Extension kinds typed on their parent" begin
    pc = @PointcutCallFunction(:foo)
    st = Expr(:toplevel, Expr(:block, WalkParentExtensionToken(), :(foo(1))))
    plan = W.WalkPlan()
    @test W.plan_pointcut!(plan, pc)
    walk, _ = walk_index(st, plan)
    xml, _ = walk_index(st, nothing)
    @test !isnothing(walk.doc)
    @test first.(W.selected_occurrences(xml, pc)) == [(1, 1), (1, 2)]
    @test first.(W.selected_occurrences(walk, pc)) ==
          first.(W.selected_occurrences(xml, pc))

    # A method for a root leaf never applies to a leaf inside an expression.
    st = Expr(:toplevel, Expr(:block, WalkRootExtensionToken(), :(foo(1))))
    plan = W.WalkPlan()
    @test W.plan_pointcut!(plan, pc)
    walk, _ = walk_index(st, plan)
    xml, _ = walk_index(st, nothing)
    @test isnothing(walk.doc)
    @test first.(W.selected_occurrences(xml, pc)) == [(1, 2)]
    @test first.(W.selected_occurrences(walk, pc)) ==
          first.(W.selected_occurrences(xml, pc))
end

@testset "Quoted code hides extension kinds and generated markers" begin
    pc = @PointcutCallFunction(:foo)
    quoted(x) = (Expr(:quote, Expr(:block, x, :(foo(2)))), Expr(:inert, x))
    marker = :(@generated g(y) = :(y))
    planned() = (plan = W.WalkPlan(); W.plan_pointcut!(plan, pc); plan)
    scan(st) = (g = Ref(false); W.ast_scan(st, g, Dict{Tuple{Type, Type}, Bool}()); g[])
    for token in (WalkExtensionToken(), WalkParentExtensionToken())
        # Only quoted: extract never reads the token, so the walk plan stays.
        only = Expr(
            :toplevel,
            LineNumberNode(1, :before),
            :(foo(1)),
            quoted(token)...,
            LineNumberNode(9, :after),
            :(foo(3))
        )
        walk, _ = walk_index(only, planned())
        xml, _ = walk_index(only, nothing)
        @test isnothing(walk.doc)
        @test first.(W.selected_occurrences(xml, pc)) == [(2,), (6,)]
        @test first.(W.selected_occurrences(walk, pc)) ==
              first.(W.selected_occurrences(xml, pc))
        @test [walk.locations[at] for at in ((2,), (6,))] == [("before", 1), ("after", 9)]
        @test [xml.locations[at] for at in ((2,), (6,))] == [("before", 1), ("after", 9)]
        compare_selections(only, [pc, @PointcutCallFunction(nothing) & Tagged(:t)])
        # Also outside quoted code: the extension still selects the XML index.
        both = Expr(:toplevel, quoted(token)..., Expr(:block, token, :(foo(1))))
        walk, _ = walk_index(both, planned())
        xml, _ = walk_index(both, nothing)
        @test !isnothing(walk.doc)
        @test first.(W.selected_occurrences(walk, pc)) ==
              first.(W.selected_occurrences(xml, pc)) ==
              [(3, 1), (3, 2)]
    end
    # A large quote is neither indexed nor scanned for extensions.
    big = Expr(:quote, Expr(:block, (Expr(:call, :foo, i) for i = 1:10_000)...))
    big.args[1].args[1] = WalkExtensionToken()
    st = Expr(:toplevel, big, :(foo(0)))
    walk, _ = walk_index(st, planned())
    @test isnothing(walk.doc)
    @test first.(W.selected_occurrences(walk, pc)) == [(2,)]
    compare_selections(st, [pc])
    # A marker only in quoted code is not one, as `contains_generated_marker` reads it.
    @test !scan(Expr(:toplevel, Expr(:quote, marker), Expr(:inert, marker)))
    @test !scan(Expr(:toplevel, Expr(:quote, Expr(:macrocall))))
    @test scan(Expr(:toplevel, Expr(:quote, marker), marker))
    @test !W.contains_generated_marker(Expr(:block, Expr(:quote, marker)))
    @test walk_generated_reasons(:(f(x) = $(Expr(:quote, marker)))) == ([], [])
end

"""Selected generator occurrences, by XPath and by walking, for `iterc` 1 to 3."""
function generator_counts(st)
    pcs = [@PointcutGenerator(), (@PointcutGenerator(n) for n = 1:3)...]
    compare_selections(st, pcs)
    xml, _ = walk_index(st, nothing)
    map(pc -> length(W.selected_occurrences(xml, pc)), pcs)
end

@testset "Generator ranges under a filter" begin
    ranges = (:(i = 1:2), :(j = 1:3), :(k = 1:2))
    for n = 1:3, filtered in (false, true)
        iterators = ranges[1:n]
        iteration = filtered ? (Expr(:filter, :(isodd(i)), iterators...),) : iterators
        source = Expr(:generator, :(i + 1), iteration...)
        expected = [1, (Int(n == m) for m = 1:3)...]
        @test generator_counts(Expr(:toplevel, source)) == expected
        @test generator_counts(Expr(:toplevel, Expr(:comprehension, source))) == expected
    end
    @test generator_counts(
        Expr(:toplevel, :((i + j for i = 1:2, j = 1:3 if isodd(i + j))))
    ) == [1, 0, 1, 0]
    @test generator_counts(Expr(:toplevel, :([i for i = 1:2, j = 1:3 if isodd(i)]))) == [1, 0, 1, 0]
    # Nested generators stay separate occurrences of one range each.
    for nested in (
        :((x for xs in groups for x in xs)),
        :((x for xs in groups if !isempty(xs) for x in xs if x > 0)),
        :([x for xs in groups for x in xs])
    )
        @test generator_counts(Expr(:toplevel, nested)) == [2, 2, 0, 0]
    end
end

struct WalkRaisingName
    err::Exception
end
Base.:(==)(x::WalkRaisingName, ::Symbol) = throw(x.err)

@testset "fatal exceptions in the generated marker check" begin
    @test_throws InterruptException W.generated_marker_or_malformed(
        Expr(:macrocall, WalkRaisingName(InterruptException()))
    )
    # Ordinary failures still count as a malformed marker.
    @test W.generated_marker_or_malformed(
        Expr(:macrocall, WalkRaisingName(ErrorException("compare")))
    )
    @test W.generated_marker_or_malformed(Expr(:macrocall))
end

@testset "Composite ID selection preserves sets and cached operands" begin
    left_pc = W.PointcutCallFunction(:left)
    right_pc = W.PointcutCallFunction(:right)
    left_key, right_key = W.selection_key(left_pc), W.selection_key(right_pc)
    inputs = [Int[], [1], [1, 2, 3], [2, 4, 6], [3, 1, 3, 2, 1], [7, 7], [1, typemax(Int)]]
    for left in inputs, right in inputs
        for (pc, expected) in (
            (left_pc | right_pc, sort(union(left, right))),
            (left_pc & right_pc, sort(intersect(left, right))),
            (Except(left_pc, right_pc), sort(setdiff(left, right)))
        )
            queries =
                Dict{Any, Vector{Int}}(left_key => copy(left), right_key => copy(right))
            selected = W.selected_ids!(nothing, pc, queries)
            @test selected == expected
            @test queries[left_key] == left && queries[right_key] == right
            @test selected !== queries[left_key] && selected !== queries[right_key]
            @test W.selected_ids!(nothing, pc, queries) === selected
        end
    end
end

@testset "Default arguments report the location of their right-hand side" begin
    file = abspath("default-location-input.jl")
    other = abspath("default-location-other.jl")
    line(n, name = file) = LineNumberNode(n, Symbol(name))
    selected(context, pc) = select_joinpoints(context, pc).occurrences
    source = Expr(
        :toplevel,
        line(10),
        Expr(
            :function,
            Expr(
                :call,
                :work,
                Expr(:parameters, Expr(:kw, :k, Expr(:block, line(40, other), 3))),
                Expr(:kw, :x, Expr(:block, line(20), 1)),
                Expr(:kw, :y, Expr(:block, line(25), 2)),
                Expr(:kw, :z, 9)
            ),
            Expr(:block, line(30), Expr(:call, :+, :x, :y, :k))
        )
    )
    @test Core.eval(
        Module(gensym(:DefaultLocation)),
        Expr(:block, deepcopy(source), :(work()))
    ) == 6
    context = prepare_inspection_context(source)
    locations = Dict(
        name => only(
            selected(context, PC(:default_argument; owner = :work, parameter = name))
        ).location for name in (:k, :x, :y, :z)
    )
    @test locations[:x].line == 20
    @test locations[:x].file == file
    @test locations[:y].line == 25
    @test locations[:k].line == 40
    @test locations[:k].file == other
    # Without a line node of its own, a default inherits the definition's location.
    @test locations[:z].line == 10
    @test locations[:z].file == file
    pc = PC(:default_argument; owner = :work, parameter = :x)
    at(first_line, last_line = first_line) = AtSource(file; first_line, last_line)
    @test length(selected(context, pc & at(20))) == 1
    @test isempty(selected(context, pc & at(10)))
    @test isempty(selected(context, PC(:call_function) & at(20)))
    @test only(selected(context, PC(:call_function; pattern = :+))).location.line == 30
    woven =
        weave(source, [Aspect(pc & at(20), @AdviceBefore(_ -> :(() -> push!(hits, :x))))])
    scope = Module(gensym(:DefaultLocationWoven))
    Core.eval(scope, :(hits = Symbol[]))
    Core.eval(scope, woven)
    @test Base.invokelatest(Core.eval, scope, :(work())) == 6
    @test Base.invokelatest(getfield, scope, :hits) == [:x]
end

end
