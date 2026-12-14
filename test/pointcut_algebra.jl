isdefined(@__MODULE__, :GeneratedNames) ||
    include(joinpath(@__DIR__, "support", "generated_names.jl"))

"""`repr` of `ex` with only generated names renamed; `source` names are kept."""
algebra_normalized(ex, source = nothing) = repr(
    GeneratedNames.rename_generated(
        ex,
        GeneratedNames.Renamer(GeneratedNames.source_symbols(source))
    )
)

@testset "Algebra output normalizer renames only generated names" begin
    for (label, a, b, same) in GeneratedNames.comparison_cases()
        @testset "$label" begin
            @test (algebra_normalized(a) == algebra_normalized(b)) == same
        end
    end
end

struct AlgebraRelativePointcut <: Pointcut
    file::String
    line::Int
end
AspectWeaver.to_xpath(::AlgebraRelativePointcut) = "./joinpoint/call[@name='alpha']"

@testset "Pointcut occurrence algebra" begin
    AJ = AspectWeaver
    calls = PC(:call_function)
    a = PC(:call_function; pattern = :alpha, file = "algebra.jl", line = 17)
    b = PC(:call_function; pattern = :beta)
    source = :(
        begin
            beta(1)
            alpha(2)
            alpha(3)
            gamma(4)
        end
    )
    index = AJ.Weaving.structure_index(source)
    nodes(pc, idx = index, cache = Dict()) = AJ.Weaving.selected_nodes!(idx, pc, cache)
    ids(pc) = [n["_ajid"] for n in nodes(pc)]
    @test a | b isa UnionPointcut
    @test a & b isa IntersectionPointcut
    @test !ismutable(a | b) && !ismutable(a & b)
    @test ids(a | b) == ids(b | a)
    @test length(ids(a | a)) == 2
    @test ids(calls & a) == ids(a)
    @test isempty(ids(a & b))
    @test isempty(ids(calls & PC(:assignment)))
    @test ids((a | b) & NamePrefix("a")) == ids(a)
    @test ids((a | b) & calls) == ids(a | b)
    @test ids(a | b & a) == ids(a)
    @test ids((a | b) & a) == ids(a)
    @test (a | b).file == "algebra.jl" && (a & b).line == 17
    @test occursin("algebra.jl:17", AspectWeaver.Weaving.debug_marker_text(a | b))
    for pc in (a | b, a & b, a & NamePrefix("a"))
        @test propertynames(pc) == (fieldnames(typeof(pc))..., :file, :line)
        @test hasproperty(pc, :file) && hasproperty(pc, :line)
    end
    @test_throws MethodError NamePrefix("a") & (a | b)
    @test_throws ArgumentError (a | b) & ModulePath((:App,))
    for pc in (a | b, calls & a, (a | b) & NamePrefix("a"))
        @test ids(pc) == [
            n["_ajid"] for n in AJ.Weaving.selected_nodes!(index, AJ.to_xpath(pc), Dict())
        ]
    end
    relative = AJ.Weaving.PointcutXPath("./joinpoint/call[@name='alpha']", "relative.jl", 4)
    @test ids(relative & calls) == ids(a)
    @test ids(relative | b) == ids(a | b)
    @test_throws ArgumentError AJ.to_xpath(relative & calls)
    custom = AlgebraRelativePointcut("custom.jl", 3)
    @test ids(custom & calls) == ids(a)
    @test ids(calls & custom) == ids(a)
    @test_throws ArgumentError AJ.to_xpath(custom & calls)
    @test_throws ArgumentError AJ.to_xpath(calls & custom)
    @test_throws ArgumentError AJ.to_xpath(calls & (a | custom))
    @test AJ.to_xpath(custom) == "./joinpoint/call[@name='alpha']"
    @test_throws ArgumentError AJ.to_xpath(calls & Within(relative | b))
    nested = AJ.Weaving.structure_index(:(alpha(gamma(beta()))))
    within_custom = b & Within(custom)
    within_nested = b & Within(PC(:call_function; pattern = :gamma) & Within(custom))
    @test length(AJ.Weaving.selected_occurrences(nested, within_custom)) == 1
    @test length(AJ.Weaving.selected_occurrences(nested, within_nested)) == 1
    @test isempty(AJ.Weaving.selected_occurrences(nested, b & Within(b)))
    @test_throws ArgumentError AJ.to_xpath(within_custom)
    @test_throws ArgumentError AJ.to_xpath(within_nested)
    @test_throws ArgumentError AJ.to_xpath(b & Within(calls & custom))
    builtin = a & Within(b)
    @test AJ.to_xpath(builtin) ==
          "(//call[@name='alpha'])[ancestor::*[self::call[@name='beta']]]"
    @test AJ.to_xpath(a & b) ==
          "//*[(self::call[@name='alpha']) and (self::call[@name='beta'])]"
    # Each operand is written once, so the length grows linearly with nesting.
    deep_and, deep_within = a, b
    for _ = 1:16
        deep_and = calls & deep_and
        deep_within = b & Within(deep_within)
    end
    @test sizeof(AJ.to_xpath(deep_and)) < 1000
    @test sizeof(AJ.to_xpath(a & Within(deep_within))) < 1500
    gamma_in_alpha = PC(:call_function; pattern = :gamma) & Within(a)
    @test first.(AJ.Weaving.selected_occurrences(nested, gamma_in_alpha)) ==
          first.(AJ.Weaving.selected_occurrences(nested, AJ.to_xpath(gamma_in_alpha)))
    @test ids(relative | b) == [
        n["_ajid"] for
        n in AJ.Weaving.selected_nodes!(index, AJ.to_xpath(relative | b), Dict())
    ]
    cache = Dict{Any, Vector{AJ.Weaving.EzXML.Node}}()
    pc = (a | b) & calls
    firstnodes = nodes(pc, index, cache)
    count = length(cache)
    @test nodes(pc, index, cache) === firstnodes
    @test length(cache) == count
    @test isempty(nodes(pc, AJ.Weaving.structure_index(:(other())), Dict()))
    aliasindex = AJ.Weaving.structure_index(:(1 |> identity))
    pipe = AJ.Weaving.PointcutXPath("./joinpoint/call[@name='|>']", "", 0)
    identitycall = PC(:call_function; pattern = :identity)
    @test first.(AJ.Weaving.selected_occurrences(aliasindex, pipe)) ==
          first.(AJ.Weaving.selected_occurrences(aliasindex, identitycall))
    @test isempty(nodes(pipe & identitycall, aliasindex))
    @test length(nodes(pipe | identitycall, aliasindex)) == 2
    unicode =
        PC(:call_function; pattern = :読込) | PC(:call_function; pattern = Symbol("a'b\"c"))
    unicodeinput = Expr(:block, Expr(:call, :読込), Expr(:call, Symbol("a'b\"c")))
    @test length(nodes(unicode, AJ.Weaving.structure_index(unicodeinput))) == 2
end

@testset "Composite lexical scopes and module proofs" begin
    AJ = AspectWeaver
    source = quote
        module App
        function outer()
            alpha()
            function inner()
                beta()
            end
            inner()
        end
        alpha()
        end
        module Other
        beta()
        end
    end
    index = AJ.Weaving.structure_index(source)
    hits(pc) = AJ.Weaving.selected_occurrences(index, pc)
    app = PC(:module; pattern = :App)
    other = PC(:module; pattern = :Other)
    calls = PC(:call_function) & NamePrefix("a") | PC(:call_function; pattern = :beta)
    @test length(hits(calls & Within(app | other))) == 4
    @test isempty(hits(app & Within(app | other)))
    @test length(
        hits(
            calls & Within(
                PC(:execution_function; pattern = :outer) |
                PC(:execution_function; pattern = :inner)
            )
        )
    ) == 2
    @test length(hits((app | other) & ModulePath((:App,)))) == 1
    nestedfinite =
        ((calls & Within(app | other)) & PC(:call_function)) & Within(
            PC(:execution_function; pattern = :outer) |
            PC(:execution_function; pattern = :inner)
        )
    @test hits(nestedfinite) ==
          AJ.Weaving.selected_occurrences(index, AJ.to_xpath(nestedfinite))
    @test length(
        hits((AJ.Weaving.PointcutXPath("//module", "", 0) & app) & ModulePath((:App,)))
    ) == 1
    @test_throws ArgumentError (app | PC(:struct)) & ModulePath((:App,))
    invalidscope = AJ.Weaving.PointcutXPath("//module/@name", "bad.jl", 3)
    @test_throws ArgumentError hits(
        PC(:call_function; pattern = :missing) & Within(app | invalidscope)
    )
    @test_throws ArgumentError hits(
        PC(:call_function; pattern = :missing) & Within(app & invalidscope)
    )
end

@testset "Composition weaves each overlap once and keeps diagnostics" begin
    AJ = AspectWeaver
    source = quote
        events=Symbol[]
        alpha(x) = x
        beta(x) = x
        alpha(1)
        beta(2)
        copy(events)
    end
    a = PC(:call_function; pattern = :alpha, file = "algebra.jl", line = 31)
    b = PC(:call_function; pattern = :beta)
    advice = @AdviceBefore(jp -> :(() -> push!(events, :hit)))
    for pc in (
        a | a | b,
        (a | b) & PC(:call_function),
        (a | b) & AJ.Weaving.PointcutXPath(".//call", "", 0)
    )
        diagnostics = WeaveDiagnostic[]
        saved = deepcopy(source)
        output = weave(source, [Aspect(pc, advice)]; diagnostics = diagnostics)
        @test Core.eval(Module(gensym(:Algebra)), output) == [:hit, :hit]
        @test only(diagnostics).selected_count == only(diagnostics).applied_count == 2
        @test length(only(diagnostics).locations) == 2
        @test source == saved
    end
    transform = AJ.Weaving.weaver([Aspect(a | b, @AdviceNothing())])
    @test transform(:(alpha(1))) != :(alpha(1))
    @test transform(:(gamma(1))) == :(gamma(1))
    @test transform(:(beta(1))) != :(beta(1))
    after = @AdviceAfter(jp -> :(() -> nothing))
    # Assignment occurrences accept exit advice, also inside compositions.
    @test Aspect(a | PC(:assignment), after) isa Aspect
    @test Aspect(a & PC(:assignment), after) isa Aspect
    @test_throws ArgumentError Aspect(a | PC(:module), after)
    # Restrictions of a selected occurrence apply even when the composition's
    # operands cannot prove them statically.
    xpathmodule = AJ.Weaving.PointcutXPath("//module", "module.jl", 9)
    broad = xpathmodule | AJ.Weaving.PointcutXPath("//call", "", 0)
    records = WeaveDiagnostic[]
    @test_throws ArgumentError weave(
        :(module M end),
        [Aspect(broad, after)];
        diagnostics = records
    )
    @test any(d -> d.kind == :invalid_input, records)
    @test_throws ArgumentError AJ.Weaving.emit(
        AJ.Weaving.weaver([Aspect(broad, after)])(:(module M end))
    )
    runtime = @AdviceAround(jp -> :(proceed -> proceed()))
    @test Aspect(a & AJ.Weaving.PointcutXPath(".//call", "", 0), runtime) isa Aspect
    @test Aspect(
        (
            AJ.Weaving.PointcutXPath(".//call", "", 0) |
            AJ.Weaving.PointcutXPath("//call", "", 0)
        ) & a,
        runtime
    ) isa Aspect
    @test_throws ArgumentError Aspect(a | AJ.Weaving.PointcutXPath(".//*", "", 0), runtime)
    @test_throws ArgumentError Aspect(a | PC(:for), runtime)
    runtimesource = :(
        begin
            alpha(x) = x+1
            alpha(3)
        end
    )
    @test Core.eval(
        Module(gensym(:AlgebraRuntime)),
        weave(
            runtimesource,
            [Aspect(a & AJ.Weaving.PointcutXPath(".//call", "", 0), runtime)]
        )
    ) == 4
    pipe = AJ.Weaving.PointcutXPath("//call[@name='|>']", "", 0)
    identitycall = PC(:call_function; pattern = :identity)
    for (pc, expected) in
        ((pipe | pipe, 1), (pipe | identitycall, 2), (pipe & identitycall, 0))
        records = WeaveDiagnostic[]
        output = weave(:(
            begin
                events=Symbol[]
                1 |> identity
                copy(events)
            end
        ), [Aspect(pc, advice)]; diagnostics = records)
        @test length(Core.eval(Module(gensym(:AlgebraAlias)), output)) == expected
        @test only(records).selected_count == only(records).applied_count == expected
    end
    withargs = @AdviceBeforeWithArgs(jp -> :((refs, args) -> nothing))
    broadcast =
        PC(:call_function; pattern = :identity) | PC(:call_function; pattern = :missing)
    records = WeaveDiagnostic[]
    @test_throws ArgumentError weave(
        :(identity.([1, 2])),
        [Aspect(broadcast, withargs)];
        diagnostics = records
    )
    @test any(d -> d.kind == :unsupported, records)
    empty!(records)
    output = weave(
        :(identity.([1, 2])),
        [Aspect(broadcast, withargs)];
        strict = false,
        diagnostics = records
    )
    @test Core.eval(Module(gensym(:AlgebraNonstrict)), output) == [1, 2]
    @test any(d -> d.kind == :unsupported, records)
    @test_throws ArgumentError AJ.Weaving.emit(
        AJ.Weaving.weaver([Aspect(broadcast, withargs)])(:(identity.([1, 2])))
    )
end

@testset "Composite Introduction requires struct proof" begin
    AJ = AspectWeaver
    a = PC(:struct; pattern = :Widget)
    b = PC(:struct; pattern = :OtherWidget)
    source = quote
        struct Widget
            value::Int
        end
        struct OtherWidget
            value::Int
        end
        struct Unselected
            value::Int
        end
        (payload(Widget(2)), payload(OtherWidget(3)))
    end
    for pc in (
        a | a | b,
        (a | b) & AJ.Weaving.PointcutXPath("//struct", "", 0),
        (a | b) & NamePrefix("")
    )
        generated = Symbol[]
        intro = Introduction(pc, target -> begin
            push!(generated, target.name)
            :(payload(x::$(target.name)) = x.value)
        end)
        output = weave(source; introductions = [intro])
        @test generated == [:Widget, :OtherWidget]
        @test Core.eval(Module(gensym(:AlgebraIntroduction)), output) == (2, 3)
    end
    @test_throws ArgumentError Introduction(a | PC(:module), _ -> Expr[])
    @test_throws ArgumentError Introduction(
        AJ.Weaving.PointcutXPath("//struct", "", 0),
        _ -> Expr[]
    )
    @test Introduction(a & PC(:module), _ -> Expr[]) isa Introduction
end

@testset "Composition through caller and source weaving" begin
    caller = Module(gensym(:AlgebraCaller))
    Core.eval(caller, :(using AspectWeaver))
    Core.eval(
        caller,
        quote
            events = Symbol[]
            pc = PC(:call_function; pattern = :identity)
            aspects = [Aspect(pc | pc, @AdviceBefore(jp -> :(() -> push!(events, :hit))))]
            intros = [
                Introduction(
                    PC(:struct; pattern = :Widget) | PC(:struct; pattern = :Widget),
                    _ -> :(payload(x::Widget) = x.value)
                )
            ]
        end
    )
    @test Core.eval(caller, :(@weave aspects introductions=intros begin
        struct Widget
            value::Int
        end
        (identity(payload(Widget(5))), copy(events))
    end)) == (5, [:hit])
    mktempdir() do dir
        write(
            joinpath(dir, "composition.jl"),
            "struct Widget; value::Int; end\n(identity(payload(Widget(6))), copy(events))\n"
        )
        sourcecaller = Module(gensym(:AlgebraSource))
        Core.eval(sourcecaller, :(events = Symbol[]))
        setupasp(
            getfield(caller, :aspects);
            scope = sourcecaller,
            introductions = getfield(caller, :intros),
            config = AspConfig(debug_print_generated_syntax_tree = false)
        )
        @test Base.invokelatest(
            Base.invokelatest(getfield, sourcecaller, :asp_src),
            joinpath(dir, "composition.jl")
        ) == (6, [:hit])
    end
end

@testset "Except selects base minus exclude" begin
    AJ = AspectWeaver
    W = AspectWeaver.Weaving
    prepared = W.pre_weave(pwd(), true)(quote
        module App
        function outer(x)
            @attr hot alpha(beta(x))
            y = gamma(x)
            z = beta(1) |> alpha
            function inner()
                @attr hot gamma(alpha(y))
            end
            y
        end
        @attr hot beta(2)
        struct Widget
            value::Int
        end
        end
        alpha(3)
        w = gamma(beta(4))
    end)
    source = Expr(:toplevel, W.top_statements(prepared)...)
    calls = PC(:call_function)
    alpha = PC(:call_function; pattern = :alpha)
    beta = PC(:call_function; pattern = :beta)
    gamma = PC(:call_function; pattern = :gamma)
    outer = PC(:execution_function; pattern = :outer)
    inner = PC(:execution_function; pattern = :inner)
    app = PC(:module; pattern = :App)
    static = Pointcut[
        calls,
        alpha,
        beta,
        alpha|beta,
        calls&beta,
        calls&Tagged(:hot),
        calls&Within(outer),
        calls&Within(app),
        gamma&Within(inner),
        PC(:assignment),
        PC(:execution_function),
        PC(:struct)|PC(:module),
        Except(calls, alpha),
        Except(calls, beta)&Within(Except(PC(:execution_function), outer)),
        calls&Within(Except(PC(:execution_function), inner)),
        PC(:xpath; xpath = "//call[@name='gamma']")
    ]
    dynamic = Pointcut[calls&RuntimeIf(:enabled), (alpha&RuntimeArgs(:Int))|gamma]
    xml = W.structure_index(source)
    plan = W.WalkPlan()
    walkable = Set(filter(pc -> W.plan_pointcut!(plan, pc), vcat(static, dynamic)))
    walk = W.structure_index(source; plan)
    @test isnothing(walk.doc) && walk.lookup isa W.SelectionLookup
    # Shared caches, as in one weave; each key names its selection.
    caches = IdDict{Any, Dict}(
        xml => Dict{Any, Vector{W.EzXML.Node}}(),
        walk => Dict{Any, Vector{Int}}()
    )
    cache(index) = get!(() -> Dict{Any, Vector}(), caches, index)
    ids(index, pc) =
        [W.occurrence_id(x) for x in W.select_occurrences!(index, pc, cache(index))]
    positions(index, pc) = first.(W.selected_occurrences(index, pc, cache(index)))
    checked = 0
    for base in vcat(static, dynamic), exclude in static
        pc = Except(base, exclude)
        @test pc isa ExceptPointcut
        excluded = Set(ids(xml, exclude))
        expected = [id for id in sort(unique(ids(xml, base))) if !(id in excluded)]
        @test ids(xml, pc) == expected
        @test positions(xml, pc) == [xml.occurrences[string(id)][1] for id in expected]
        if base in walkable && exclude in walkable
            @test W.plan_pointcut!(W.WalkPlan(), pc)
            @test positions(walk, pc) == positions(xml, pc)
            walk_ids = W.selected_ids!(walk, pc, cache(walk))
            @test [W.dynamic_guard(walk, pc, cache(walk), id) for id in walk_ids] == [
                W.dynamic_guard(xml, pc, cache(xml), W.occurrence_id(node)) for
                node in W.selected_nodes!(xml, pc, cache(xml))
            ]
        else
            @test !W.plan_pointcut!(W.WalkPlan(), pc)
        end
        if W.xpath_context_safe(pc) && !W.contains_dynamic(pc)
            @test sort(ids(xml, AJ.to_xpath(pc))) == expected
        else
            @test_throws ArgumentError AJ.to_xpath(pc)
        end
        checked += 1
    end
    @test checked == length(static) * (length(static) + length(dynamic))
    # The selection is cached by its key and shared by nested uses.
    queries = Dict{Any, Vector{W.EzXML.Node}}()
    W.selected_nodes!(xml, Except(calls, beta) | Except(calls, beta), queries)
    @test haskey(queries, W.selection_key(Except(calls, beta)))
    @test W.selection_key(Except(calls, beta)) != W.selection_key(Except(beta, calls))
    @test isempty(ids(xml, Except(calls, calls)))
    @test ids(xml, Except(calls, PC(:assignment))) == sort(ids(xml, calls))

    # Order is occurrence number order, as for `&`, not the walk order of `base`.
    pipe = W.structure_index(:(f(1) |> g))
    h = PC(:call_function; pattern = :h)
    @test positions(pipe, Except(calls, h)) == positions(pipe, calls | h)
    @test positions(pipe, Except(calls, h)) != positions(pipe, calls)

    # Metadata and display follow the base.
    located = Except(PC(:call_function; file = "except.jl", line = 9), beta)
    @test located.file == "except.jl" && located.line == 9
    @test AJ.pointcut_source(located) == ("except.jl", 9)
    @test propertynames(located) == (:base, :exclude, :file, :line)
    @test hasproperty(located, :file) && hasproperty(located, :line)
    @test occursin("except.jl:9", AspectWeaver.Weaving.debug_marker_text(located))
    @test !ismutable(located)
    @test Except === ExceptPointcut
    @test :Except in names(AspectWeaver) && :ExceptPointcut in names(AspectWeaver)
    @test AJ.to_xpath(Except(alpha, beta)) ==
          "//*[(self::call[@name='alpha']) and not(self::call[@name='beta'])]"
    relative = AJ.Weaving.PointcutXPath("./joinpoint/call[@name='alpha']", "", 0)
    # The relative XPath selects only the top-level `alpha(3)`.
    @test length(ids(xml, relative)) == 1
    @test ids(xml, Except(calls, relative)) ==
          filter(!in(ids(xml, relative)), sort(ids(xml, calls)))
    @test_throws ArgumentError AJ.to_xpath(Except(calls, relative))
    @test_throws ArgumentError AJ.to_xpath(Except(relative, calls))
    @test_throws ArgumentError AJ.to_xpath(calls & Within(Except(PC(:module), relative)))
    invalid = AJ.Weaving.PointcutXPath("//call/@name", "", 0)
    @test_throws ArgumentError ids(
        xml,
        Except(PC(:call_function; pattern = :none), invalid)
    )
    @test_throws MethodError Except(calls, Tagged(:hot))
    @test_throws MethodError Except(calls)

    # Exclusions are static; the base may be decided at run time.
    for exclude in (
        beta & RuntimeIf(:enabled),
        beta & RuntimeArgs(:Int),
        beta & CFlow(outer),
        beta & CFlowBelow(outer),
        gamma | (beta & RuntimeIf(:enabled)),
        gamma & (beta & RuntimeArgs(:Int)),
        Except(beta & RuntimeIf(:enabled), gamma),
        gamma & Within(app) & CFlow(outer)
    )
        err = try
            Except(calls, exclude)
        catch caught
            caught
        end
        @test err isa ArgumentError && occursin("dynamic", err.msg)
    end
    guarded = Except(calls & CFlow(outer), beta)
    @test W.contains_dynamic(guarded)
    @test W.dynamic_conditions(guarded) == W.dynamic_conditions(calls & CFlow(outer))
    @test_throws ArgumentError Within(guarded)
    @test_throws ArgumentError CFlow(guarded)
    @test CFlow(Except(outer, inner)) isa CFlow
end

@testset "Except weaves like its explicit selection" begin
    AJ = AspectWeaver
    source = quote
        events = Any[]
        enabled(info) = info.args[1] > 1
        alpha(x) = x
        beta(x) = x
        gamma(x) = x
        alpha(1)
        beta(2)
        gamma(beta(3))
        alpha(gamma(4))
        copy(events)
    end
    normalized(ex) = algebra_normalized(ex, source)
    run(output) = Core.eval(Module(gensym(:Except)), output)
    woven(args...; kwargs...) = weave(args...; call_scope = :complete, kwargs...)
    calls = PC(:call_function)
    alpha = PC(:call_function; pattern = :alpha)
    beta = PC(:call_function; pattern = :beta)
    gamma = PC(:call_function; pattern = :gamma)
    mark = @AdviceBeforeWithArgs(jp -> :((refs, info) -> push!(events, info.args[1])))
    # An observer makes weave select from the XML index.
    xml_route = (;
        before = _ -> nothing,
        input = _ -> nothing,
        selection = (_...) -> nothing,
        emit = () -> nothing
    )
    for pc in (
        Except(alpha | beta | gamma, beta),
        Except(alpha | gamma, PC(:call_function; argc = 2)),
        Except(alpha | beta, alpha & Within(PC(:module))),
        Except(alpha | gamma, gamma & Within(alpha)),
        Except(
            calls,
            beta | PC(:call_function; pattern = :copy) | PC(:call_function; pattern = :>)
        ),
        Except(calls & Tagged(:none), alpha)
    )
        # The explicit selection: an XPath of the same occurrences.
        explicit = PC(:xpath; xpath = AJ.to_xpath(pc))
        records = WeaveDiagnostic[]
        explicit_records = WeaveDiagnostic[]
        saved = deepcopy(source)
        output = woven(source, [Aspect(pc, mark)]; diagnostics = records)
        @test source == saved
        explicit_output =
            woven(source, [Aspect(explicit, mark)]; diagnostics = explicit_records)
        @test normalized(output) == normalized(explicit_output)
        @test run(output) == run(explicit_output)
        @test only(records).selected_count ==
              only(records).applied_count ==
              only(explicit_records).selected_count
        @test [l.position for l in only(records).locations] == [l.position for l in only(explicit_records).locations]
        xml_output = woven(source, [Aspect(pc, mark)]; _inspection = xml_route)
        @test normalized(xml_output) == normalized(output)
    end
    @test run(woven(source, [Aspect(Except(alpha | beta | gamma, beta), mark)])) ==
          run(woven(source, [Aspect(alpha | gamma, mark)]))

    # A runtime base keeps its guard; excluded positions get no advice.
    dynamic = Except((alpha | beta) & RuntimeIf(:enabled), beta)
    @test run(woven(source, [Aspect(dynamic, mark)])) == [4]
    @test run(woven(source, [Aspect(dynamic, mark)]; _inspection = xml_route)) == [4]
    @test run(woven(source, [Aspect((alpha | beta) & RuntimeIf(:enabled), mark)])) ==
          [2, 3, 4]

    # Advice restrictions come from the base, computed as for other compositions.
    after = @AdviceAfter(jp -> :(() -> nothing))
    around = @AdviceAround(jp -> :(proceed -> proceed()))
    @test Aspect(Except(alpha, PC(:module)), around) isa Aspect
    @test Aspect(Except(alpha, PC(:module)), after) isa Aspect
    @test_throws ArgumentError Aspect(Except(PC(:module), alpha), after)
    @test_throws ArgumentError Aspect(Except(alpha | PC(:module), PC(:module)), after)
    @test_throws ArgumentError Aspect(Except(alpha | PC(:for), PC(:for)), around)
    @test_throws ArgumentError Aspect(Except(PC(:xpath; xpath = "//call"), beta), around)
    @test Aspect(Except(PC(:xpath; xpath = "//call"), beta), mark) isa Aspect
    @test run(
        woven(
            :(
                begin
                    f(x) = x + 1
                    g(x) = x
                    g(f(1))
                end
            ),
            [Aspect(Except(calls, PC(:call_function; pattern = :g)), around)]
        )
    ) == 2
    @test Except(PC(:module), alpha) & ModulePath((:App,)) isa AJ.FilteredPointcut
    @test_throws ArgumentError Except(alpha | PC(:module), alpha) & ModulePath((:App,))

    structs = quote
        struct Widget
            value::Int
        end
        struct Other
            value::Int
        end
        (payload(Other(3)), hasmethod(payload, Tuple{Widget}))
    end
    generated = Symbol[]
    intro = Introduction(
        Except(PC(:struct), PC(:struct; pattern = :Widget)),
        target -> begin
            push!(generated, target.name)
            :(payload(x::$(target.name)) = x.value)
        end
    )
    @test run(woven(structs; introductions = [intro])) == (3, false)
    @test generated == [:Other]
    @test_throws ArgumentError Introduction(
        Except(PC(:struct) | PC(:module), PC(:module)),
        _ -> Expr[]
    )
    @test Introduction(Except(PC(:struct), PC(:module)), _ -> Expr[]) isa Introduction
end

@testset "Union XPath is one flat list of clauses" begin
    AJ = AspectWeaver
    call(name) = PC(:call_function; pattern = name)
    a, b, c = call(:alpha), call(:beta), call(:gamma)
    text(pc) = AJ.to_xpath(pc)
    A, B, C = text(a), text(b), text(c)
    flat = "($A) | ($B) | ($C)"

    @test text(a | b) == "($A) | ($B)"
    @test text((a | b) | c) == flat
    @test text(a | (b | c)) == flat
    @test text((a | b) | (a | c)) == flat

    # Only union operands flatten; a clause of another kind keeps its own parentheses.
    calls = PC(:call_function)
    both = a & calls
    without = Except(calls, b)
    filtered = (a | b) & NamePrefix("a")
    @test text((both | b) | c) == "($(text(both))) | ($B) | ($C)"
    @test text((without | b) | c) == "($(text(without))) | ($B) | ($C)"
    @test text((filtered | b) | c) == "($(text(filtered))) | ($B) | ($C)"
    @test startswith(text(filtered), "(($A) | ($B))[")

    source = :(
        begin
            beta(1)
            alpha(2)
            alpha(3)
            gamma(beta(4))
            other(5)
        end
    )
    index = AJ.Weaving.structure_index(source)
    direct(pc) = first.(AJ.Weaving.selected_occurrences(index, pc))
    converted(pc) = first.(AJ.Weaving.selected_occurrences(index, text(pc)))
    for pc in (
        a | b,
        (a | b) | c,
        a | (b | c),
        (a | b) | (a | c),
        b | a,
        (both | b) | c,
        (without | a) | c,
        (filtered | b) | c,
        ((a | b) & calls) | c,
        Except(a | b | c, b) | c
    )
        @test direct(pc) == converted(pc)
    end
    @test length(direct((a | b) | c)) == 5

    # A relative clause must stay evaluable from the document node.
    relative = AJ.Weaving.PointcutXPath("./joinpoint/call[@name='alpha']", "relative.jl", 4)
    ids(selected) = [n["_ajid"] for n in selected]
    for pc in ((relative | b) | c, relative | (b | c))
        @test text(pc) == "(./joinpoint/call[@name='alpha']) | ($B) | ($C)"
        @test ids(AJ.Weaving.selected_nodes!(index, pc, Dict())) ==
              ids(AJ.Weaving.selected_nodes!(index, text(pc), Dict()))
    end

    quoted = call(Symbol("a'b\"c"))
    quotedindex =
        AJ.Weaving.structure_index(Expr(:block, Expr(:call, Symbol("a'b\"c")), :(beta())))
    for pc in ((quoted | b) | a, quoted | (b | a))
        @test first.(AJ.Weaving.selected_occurrences(quotedindex, pc)) ==
              first.(AJ.Weaving.selected_occurrences(quotedindex, text(pc)))
    end

    # Repeated and shared operands select once and add no clause.
    shared = a | b
    doubled = shared
    for _ = 1:12
        doubled = doubled | doubled
    end
    @test text(doubled) == "($A) | ($B)"
    @test text(a | a) == "($A)"
    @test direct(a | a) == converted(a | a) == direct(a)
    smalldag = shared
    for _ = 1:4
        smalldag = smalldag | smalldag
    end
    @test direct(smalldag) == converted(smalldag) == direct(shared)

    # Distinct names keep every clause in the text, so the parser sees the full length.
    twocalls = AJ.Weaving.structure_index(:(
        begin
            f1()
            f2()
        end
    ))
    for n in (128, 256, 512, 768)
        leaves = [call(Symbol("f", i)) for i = 1:n]
        distinct = foldl(|, leaves)
        @test count(" | ", text(distinct)) == n - 1
        expected = first.(AJ.Weaving.selected_occurrences(twocalls, distinct))
        @test length(expected) == 2
        @test first.(AJ.Weaving.selected_occurrences(twocalls, text(distinct))) == expected

        rightnested = foldr(|, leaves)
        @test text(rightnested) == text(distinct)
        @test first.(AJ.Weaving.selected_occurrences(twocalls, text(rightnested))) ==
              expected

        repeated = foldl(|, [call(:f1); fill(call(:f2), n - 1)])
        @test first.(AJ.Weaving.selected_occurrences(twocalls, text(repeated))) ==
              first.(AJ.Weaving.selected_occurrences(twocalls, repeated))
    end

    # Depth is limited by neither recursion in the conversion nor a copied left side.
    longchain = foldl(|, [call(Symbol("g", i % 7)) for i = 1:100_000])
    @test count(" | ", text(longchain)) == 6
end

@testset "Union predicates are one flat list of clauses" begin
    AJ = AspectWeaver
    W = AspectWeaver.Weaving
    call(name) = PC(:call_function; pattern = name)
    calls = PC(:call_function)
    a, b, c = call(:alpha), call(:beta), call(:gamma)
    text(pc) = AJ.to_xpath(pc)
    predicate(pc) = W.xpath_predicate(pc)
    A, B, C = predicate(a), predicate(b), predicate(c)
    flat = "($A) or ($B) or ($C)"

    @test predicate(a | b) == "($A) or ($B)"
    @test predicate((a | b) | c) == flat
    @test predicate(a | (b | c)) == flat
    @test predicate((a | b) | (a | c)) == flat
    @test predicate(a | a) == "($A)"
    @test text(((a | b) | c) & calls) == "//*[($flat) and ($(predicate(calls)))]"

    # Only union operands flatten; a clause of another kind keeps its own parentheses,
    # which is what holds `and` inside one clause of the `or`.
    both = a & calls
    without = Except(calls, b)
    filtered = (a | b) & NamePrefix("a")
    @test predicate((both | b) | c) == "($(predicate(both))) or ($B) or ($C)"
    @test predicate((without | b) | c) == "($(predicate(without))) or ($B) or ($C)"
    @test predicate((filtered | b) | c) == "($(predicate(filtered))) or ($B) or ($C)"

    # An operand without a predicate leaves the whole union without one.
    relative = AJ.Weaving.PointcutXPath("./joinpoint/call[@name='alpha']", "relative.jl", 4)
    @test isnothing(predicate((a | relative) | b))
    @test_throws ArgumentError text(((a | relative) | b) & calls)

    source = :(
        begin
            beta(1)
            alpha(2)
            alpha(3)
            gamma(beta(4))
            other(5)
        end
    )
    index = AJ.Weaving.structure_index(source)
    direct(pc, idx = index) = first.(AJ.Weaving.selected_occurrences(idx, pc))
    converted(pc, idx = index) = first.(AJ.Weaving.selected_occurrences(idx, text(pc)))
    for pc in (
        ((a | b) | c) & calls,
        (a | (b | c)) & b,
        Except((a | b) | c, b),
        Except(a | (b | c), (a | b) | a),
        Except(calls, (a | b) | c),
        b & Within((a | b) | c),
        b & Within(c | (a | c)),
        ((both | b) | c) & calls,
        ((without | a) | c) & b,
        ((filtered | b) | c) & calls,
        Except(((a & Within(c)) | b) | c, c)
    )
        @test direct(pc) == converted(pc)
    end
    @test !isempty(direct(b & Within((a | b) | c)))

    quoted = call(Symbol("a'b\"c"))
    quotedindex =
        AJ.Weaving.structure_index(Expr(:block, Expr(:call, Symbol("a'b\"c")), :(beta())))
    for pc in (((quoted | b) | a) & calls, Except(quoted | (b | a), b))
        @test !isempty(direct(pc, quotedindex))
        @test direct(pc, quotedindex) == converted(pc, quotedindex)
    end

    # Every name is distinct so that no clause merges and the parser sees the full length;
    # the fixture selects a few of them so that each form has a non-empty result.
    selective = AJ.Weaving.structure_index(:(
        begin
            f1()
            f2(f3())
            inner()
            f4(inner())
        end
    ))
    inner = call(:inner)
    for n in (128, 256, 512, 768)
        leaves = [call(Symbol("f", i)) for i = 1:n]
        for pc in (foldl(|, leaves), foldr(|, leaves))
            @test count(" or ", predicate(pc)) == n - 1
            for (form, size) in (
                (pc & call(:f2), 1),
                (Except(pc, call(:f1)), 3),
                (inner & Within(pc), 1),
                (Except(calls, pc), 2),
                (pc & NamePrefix("f"), 4)
            )
                @test length(direct(form, selective)) == size
                @test direct(form, selective) == converted(form, selective)
            end
        end

        mixed = foldl(
            |,
            [
                i % 4 == 0 ? call(Symbol("f", i)) :
                i % 4 == 1 ? call(Symbol("f", i)) & calls :
                i % 4 == 2 ? Except(call(Symbol("f", i)), inner) :
                call(Symbol("f", i)) & NamePrefix("f") for i = 1:n
            ]
        )
        for form in (mixed & call(:f2), Except(mixed, call(:f1)), inner & Within(mixed))
            @test !isempty(direct(form, selective))
            @test direct(form, selective) == converted(form, selective)
        end
    end

    # Depth is limited by neither recursion in the conversion nor a copied left side.
    longchain = foldl(|, [call(Symbol("g", i % 7)) for i = 1:100_000])
    @test count(" or ", predicate(longchain)) == 6
    @test count(" or ", text(Except(longchain, a))) == 6
    @test count(" or ", text(longchain & b)) == 6
end

@testset "Composite selections are keyed by their structure" begin
    W = AspectWeaver.Weaving
    call(i) = PC(:call_function; pattern = Symbol("k", i))
    leaves(n) = [call(i) for i = 1:n]
    halves(v) =
        length(v) == 1 ? v[1] : (m = length(v) >>> 1; halves(v[1:m]) | halves(v[(m+1):end]))
    source = quote
        function g(x)
            k1()
            k2(k3())
            k1()
        end
        function h(y::T) where {T <: AbstractVector{Int}}
            k3()
        end
        k4()
        k1()
        k9(k8())
    end
    deep = foldl(|, leaves(40))
    balanced = halves(leaves(40))

    # One key type for every depth; equal structures have equal keys and hashes.
    key = W.selection_key(deep)
    @test key isa W.SelectionKey && key.kind === :union
    @test key.right == W.selection_key(call(40))
    @test key.left isa W.SelectionKey && key.left == W.selection_key(foldl(|, leaves(39)))
    again = W.selection_key(foldl(|, leaves(40)))
    @test again !== key && again == key && isequal(again, key) && hash(again) == hash(key)
    @test W.selection_key(balanced) != key
    @test W.selection_key(foldl(&, leaves(40))) != key
    @test W.selection_key(Except(deep, call(1))) != W.selection_key(Except(call(1), deep))
    @test W.selection_key(call(1) | call(2)) != W.selection_key(call(2) | call(1))

    xml = W.structure_index(source)
    plan = W.WalkPlan()
    @test W.plan_pointcut!(plan, deep) && W.plan_pointcut!(plan, call(8) & Within(deep))
    walk = W.structure_index(source; plan)
    ids(index, pc, queries = Dict{Any, Vector}()) =
        [W.occurrence_id(x) for x in W.select_occurrences!(index, pc, queries)]
    # The indexes number occurrences differently; positions are the same.
    positions(index, pc) = first.(W.selected_occurrences(index, pc))
    expected = sort(unique(reduce(vcat, (ids(xml, pc) for pc in leaves(40)))))
    @test length(expected) == 9
    for pc in (deep, balanced)
        @test ids(xml, pc) == expected
        @test positions(walk, pc) == positions(xml, pc)
    end
    # An empty result, and occurrences that more than one operand selects.
    @test isempty(ids(xml, call(99) | call(98)))
    @test isempty(ids(walk, call(99) | call(98)))
    repeated = call(1) | call(1) | (call(1) & call(1))
    @test ids(xml, repeated) == sort(ids(xml, call(1)))
    @test positions(walk, repeated) == positions(xml, repeated) == positions(xml, call(1))
    @test length(ids(xml, call(1))) == 3

    # The first selection fills every operand's entry; a later one, of a tree built
    # again, finds the root.
    queries = Dict{Any, Vector{W.EzXML.Node}}()
    first_nodes = W.selected_nodes!(xml, deep, queries)
    @test haskey(queries, W.selection_key(foldl(|, leaves(20))))
    stored = length(queries)
    @test W.selected_nodes!(xml, foldl(|, leaves(40)), queries) === first_nodes
    @test length(queries) == stored
    context = prepare_inspection_context(source)
    select_joinpoints(context, deep)
    before = selection_cache_stats(context)
    @test before.hits == 0
    rebuilt = select_joinpoints(context, foldl(|, leaves(40)))
    after = selection_cache_stats(context)
    @test after.hits == before.hits + 1 && after.misses == before.misses
    @test [o.id for o in rebuilt.occurrences] == expected
    # Operands' entries are shared with other trees in the same context.
    select_joinpoints(context, balanced)
    @test selection_cache_stats(context).hits > after.hits

    # A condition whose syntax changes in place is keyed by its current syntax.
    bound = HasWhereUpperBound(:(AbstractVector{Int}))
    defs = (PC(:execution_function; pattern = nothing) & bound) | call(4)
    selected(pc) = [o.id for o in select_joinpoints(context, pc).occurrences]
    with_int = selected(defs)
    bound.bound.args[2] = :Float64
    with_float = selected(defs)
    @test length(with_float) == length(with_int) - 1
    @test with_float == selected(call(4))
    bound.bound.args[2] = :Int
    @test selected(defs) == with_int

    # Equal static selections keep the runtime guards of their own conditions.
    one = (call(1) & RuntimeIf(:ready)) | call(4)
    other = (call(1) & RuntimeIf(:other)) | call(4)
    first_result = select_joinpoints(context, one)
    second_result = select_joinpoints(context, other)
    @test [o.id for o in first_result.occurrences] == [o.id for o in second_result.occurrences]
    @test first_result.guarded == second_result.guarded == sort(ids(xml, call(1)))
    shared = Dict{Any, Vector{W.EzXML.Node}}()
    for id in first_result.guarded
        @test W.dynamic_guard(xml, one, shared, id) == RuntimeIf(:ready)
        @test W.dynamic_guard(xml, other, shared, id) == RuntimeIf(:other)
    end
    walk_shared = Dict{Any, Vector{Int}}()
    @test [W.dynamic_guard(walk, other, walk_shared, id) for id in ids(walk, call(1))] == fill(RuntimeIf(:other), 3)
    @test all(
        id -> W.dynamic_guard(walk, one, walk_shared, id) === true,
        ids(walk, call(4))
    )

    # A scope that is a composite is keyed as the same composite elsewhere.
    scoped = call(8) & Within(deep)
    walk_queries = Dict{Any, Vector{Int}}()
    @test positions(walk, scoped) == positions(xml, scoped) == positions(xml, call(8))
    ids(walk, scoped, walk_queries)
    @test haskey(walk_queries, key)
end

@testset "Numeric walk operands are cached without changing occurrence order" begin
    W = AspectWeaver.Weaving
    a = PC(:call_function; pattern = :a)
    b = PC(:call_function; pattern = :b)
    for pc in (a | b, a & b, Except(a, b))
        @test W.selection_key(pc).hash isa UInt
        @test hash(W.selection_key(pc)) == hash(W.selection_key(pc))
        @test select_joinpoints(:(a(1)), pc) isa SelectionResult
    end
    values = [Int[], [1], [1, 1], [3, 1, 3, 2], collect(1:64), collect(64:-1:1)]
    for left in values,
        right in values,
        flags in ((true, true, true), (false, false, true), (true, false, false))

        saved = (copy(left), copy(right))
        expected = sort!(
            collect(
                flags[2] ? union(left, right) :
                flags[1] ? setdiff(left, right) : intersect(left, right)
            )
        )
        @test W.merge_selection_ids(left, right, flags...) == expected
        @test (left, right) == saved
    end
    calls = PC(:call_function)
    source = :(a(1) |> b)
    plan = W.WalkPlan()
    @test W.plan_pointcut!(plan, calls & a)
    index = W.structure_index(source; plan)
    cache = Dict{Any, Vector{Int}}()
    original = W.selected_ids!(index, calls, cache)
    before = copy(original)
    numeric = W.sorted_selected_ids!(index, calls, cache, W.selection_key(calls))
    @test numeric == sort(before)
    @test original == before
    @test numeric === W.sorted_selected_ids!(index, calls, cache, W.selection_key(calls))
    @test W.selected_ids!(index, calls & a, cache) ==
          sort(intersect(before, W.selected_ids!(index, a, cache)))
    @test W.selected_ids!(index, Except(calls, a), cache) ==
          sort(setdiff(before, W.selected_ids!(index, a, cache)))
end
