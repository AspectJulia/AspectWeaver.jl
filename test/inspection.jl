isdefined(@__MODULE__, :GeneratedNames) ||
    include(joinpath(@__DIR__, "support", "generated_names.jl"))

# Display of `x` with only the generated names (gensym, hygiene) renamed in
# first-appearance order; literals, quoted Symbols and the Symbols of `source` stay.
inspection_canon(x, source) = repr(
    GeneratedNames.rename_generated(
        x,
        GeneratedNames.Renamer(GeneratedNames.source_symbols(source))
    )
)

@testset "Inspection comparisons rename only generated names" begin
    pc = PC(:call_function; pattern = :identity)
    woven(source, text) = preview_weave(
        source,
        [
            Aspect(
                pc,
                @AdviceBeforeWithArgs(
                    jp -> :((refs, args) -> $(GlobalRef(Base, :identity))($text))
                )
            )
        ];
        sym_prefix = :canon,
        call_scope = :complete
    ).after
    one = :(identity(1))
    a, b, c = woven(one, "#1"), woven(one, "#2"), woven(one, "#1")
    @test repr(a) != repr(c)
    @test inspection_canon(a, one) == inspection_canon(c, one)
    @test inspection_canon(a, one) != inspection_canon(b, one)
    named(n) = (x = Symbol("##x#", n); Expr(:block, :($x = 1), :(identity($x))))
    x1, x2 = named(1), named(2)
    @test inspection_canon(woven(x1, "s"), x1) != inspection_canon(woven(x2, "s"), x2)
end

@testset "Original occurrence inspection and isolated inputs" begin
    AJ = AspectWeaver
    input =
        Meta.parseall("identity(identity(1))\nidentity(2)"; filename = "inspect-source.jl")
    saved = deepcopy(input)
    selector = PC(:call_function; pattern = :identity)
    result = select_joinpoints(input, selector | selector)
    @test input == saved
    @test length(result.occurrences) == 3
    @test length(unique(getproperty.(result.occurrences, :id))) == 3
    @test all(
        o -> o.kind == :call && o.expression_type <: AJ.Weaving.ExprType,
        result.occurrences
    )
    @test getproperty.(getproperty.(result.occurrences, :location), :line) == [1, 1, 2]
    @test all(o -> o.location.file == "inspect-source.jl", result.occurrences)
    @test isempty(result.diagnostics)
    @test length(select_joinpoints(:(identity(4)), selector).occurrences) == 1
    @test isempty(select_joinpoints(:(other(4)), selector).occurrences)
    pair = select_joinpoints(:(1 |> identity), @PointcutXPath("//call"))
    @test length(pair.occurrences) == 2
    @test pair.occurrences[1].location.position == pair.occurrences[2].location.position
    @test pair.occurrences[1].id != pair.occurrences[2].id
    @test_throws ArgumentError select_joinpoints(input, @PointcutXPath("//call/@name"))
    @test_throws AJ.Weaving.EzXML.XMLError select_joinpoints(input, @PointcutXPath("//*["))
    scoped = :(module App
    ;identity(1);
    end)
    relative = @PointcutXPath("./joinpoint/module[@name='App']")
    @test length(select_joinpoints(scoped, selector & Within(relative)).occurrences) == 1
    malformed = Expr(:block, Expr(:function, :unsupported, Expr(:block)), :(identity(1)))
    @test_throws ArgumentError select_joinpoints(malformed, selector)
    tolerant = select_joinpoints(malformed, selector; strict = false)
    @test length(tolerant.occurrences) == 1
    @test only(tolerant.diagnostics).kind == :unsupported
    empty!(result.selection_input.args)
    @test input == saved
end

@testset "One real preview, stored rendering and diagnostic accounting" begin
    generated = Ref(0)
    input = Meta.parseall("identity(1)"; filename = "preview-source.jl")
    saved = deepcopy(input)
    before = @AdviceBefore(jp -> begin
        generated[] += 1
        :(() -> error("body must not run"))
    end)
    aspect = Aspect(PC(:call_function; pattern = :identity), before)
    seed = WeaveDiagnostic(
        :no_match,
        nothing,
        99,
        98,
        Symbol[],
        JoinPointLocation[],
        "seed",
        nothing
    )
    external = [seed]
    preview = preview_weave(input, [aspect]; diagnostics = external, sym_prefix = :preview)
    @test generated[] == 1
    @test input == saved
    @test preview.rawinput == input
    @test preview.changed
    @test preview.summary.selected_count == preview.summary.applied_count == 1
    @test length(external) == 2 && first(external) === seed
    @test length(preview.diagnostics) == 1
    @test preview.summary.issue_count == 0
    @test preview.summary.kinds == Dict(:matched=>1)
    @test only(only(preview.selections).occurrences).location.file == "preview-source.jl"
    for view in (:comparison, :generated), lines in (false, true)
        rendered = render_preview(preview; view, linenumbers = lines)
        @test occursin("Generated (AST display)", rendered)
        @test occursin("body must not run", rendered)
        @test (occursin("Before introductions", rendered)) == (view == :comparison)
    end
    @test occursin("selected=1", sprint(show, MIME"text/plain"(), preview))
    @test_throws ArgumentError render_preview(preview; view = :unknown)
    @test generated[] == 1
    @test input == saved
    noaspect = preview_weave(input)
    nomatch = preview_weave(input, [Aspect(PC(:call_function; pattern = :missing), before)])
    @test !noaspect.changed && !nomatch.changed
    @test occursin("No change", render_preview(nomatch))
    @test nomatch.summary.selected_count == 0
    @test generated[] == 1
    @test isempty(noaspect.selections)
    @test isempty(summarize_diagnostics(WeaveDiagnostic[]).kinds)
    @test summarize_diagnostics([seed, seed]).selected_count == 198
    unicode = Expr(:call, Symbol("読み'a\"b"), gensym(:値), "引用\"と'文字")
    @test occursin("読み", render_preview(preview_weave(unicode)))
    @test occursin("値", render_preview(preview_weave(unicode); view = :generated))
    unknown =
        only(select_joinpoints(:(identity(1)), PC(:call_function)).occurrences).location
    @test unknown.file === nothing && unknown.line === nothing
end

struct InspectionShowFails end
Base.show(::IO, ::InspectionShowFails) = error("inspection show failed")

@testset "Previews render generated code that holds modules" begin
    calls = Ref(0)
    generator = _ -> begin
        calls[] += 1
        Expr(:->, Expr(:tuple), QuoteNode(Base))
    end
    input = Meta.parseall("identity(1)"; filename = "preview-module.jl")
    aspect = Aspect(PC(:call_function; pattern = :identity), @AdviceBefore(generator))
    preview = preview_weave(input, [aspect])
    @test calls[] == 1
    modules(x) =
        x isa Expr ? reduce(vcat, map(modules, x.args); init = Module[]) :
        x isa QuoteNode && x.value isa Module ? Module[x.value] : Module[]
    after, before = copy(preview.after), copy(preview.before)
    @test any(x -> x isa LineNumberNode, before.args)
    for view in (:comparison, :generated), lines in (false, true)
        rendered = render_preview(preview; view, linenumbers = lines)
        @test occursin("Base", rendered)
        @test occursin("#= preview-module.jl:1 =#", rendered) ==
              (lines && view === :comparison)
        @test preview.after == after && preview.before == before
        @test only(modules(preview.after)) === Base
    end
    @test calls[] == 1

    failing = Aspect(
        PC(:call_function; pattern = :identity),
        @AdviceBefore(_ -> Expr(:call, :identity, InspectionShowFails()))
    )
    shown = preview_weave(:(identity(1)), [failing])
    for view in (:comparison, :generated), lines in (false, true)
        @test_throws "inspection show failed" render_preview(
            shown;
            view,
            linenumbers = lines
        )
    end
end

@testset "Preview preserves strict errors, guards and partial diagnostics" begin
    input =
        Meta.parseall("identity.([1,2])\nidentity(3)"; filename = "preview-unsupported.jl")
    aspect = Aspect(
        PC(:call_function; pattern = :identity),
        @AdviceBeforeWithArgs(jp -> :((refs, args) -> $(nothing)))
    )
    external = WeaveDiagnostic[]
    @test_throws ArgumentError preview_weave(input, [aspect]; diagnostics = external)
    @test only(external).kind == :unsupported
    preview = preview_weave(input, [aspect]; strict = false, diagnostics = external)
    @test length(external) == 3
    @test preview.summary.selected_count == 2
    @test preview.summary.applied_count == 1
    @test preview.summary.issue_count == 1
    @test occursin("unsupported", render_preview(preview))
    @test occursin("issue at preview-unsupported.jl:1 position ", render_preview(preview))
    unbound = Aspect(
        PC(:call_function; pattern = :identity),
        @AdviceBeforeWithArgs(jp -> :((refs, args) -> nothing))
    )
    rejected = try
        preview_weave(:(identity(3)), [unbound])
        nothing
    catch err
        err
    end
    @test rejected isa ArgumentError
    @test occursin(
        "fragment Advice has an unbound generated name nothing that could capture unseen locals; use GlobalRef for external helpers and explicit local declarations for temporaries",
        rejected isa Exception ? sprint(showerror, rejected) : ""
    )
    original = ErrorException("preview generator failure")
    broken = Aspect(PC(:call_function), @AdviceBefore(jp -> throw(original)))
    records = WeaveDiagnostic[]
    caught = try
        preview_weave(:(identity(1)), [broken]; strict = false, diagnostics = records)
        nothing
    catch err
        err
    end
    @test caught === original
    @test last(records).exception === original
    @test last(records).kind == :internal_error
    invalid = Aspect(@PointcutXPath("//call/@name"), @AdviceNothing())
    @test_throws ArgumentError preview_weave(:(identity(1)), [invalid]; strict = false)
    composite = Aspect(
        PC(:call_function) | @PointcutXPath("//module"),
        @AdviceAfter(jp -> :(() -> nothing))
    )
    @test_throws ArgumentError preview_weave(:(module M end), [composite]; strict = false)
end

@testset "A failed preview returns its stage, exception and partial results" begin
    @test :PreviewFailure in names(AspectWeaver)
    @test :try_preview_weave in names(AspectWeaver)
    caught(f) =
        try
            f()
            nothing
        catch err
            err
        end
    same_error(a, b) =
        typeof(a) === typeof(b) && sprint(showerror, a) == sprint(showerror, b)
    record_text(records) = map(r -> (r.kind, r.aspect_index, r.message), records)
    traced = Aspect(
        PC(:call_function; pattern = :identity),
        @AdviceBefore(jp -> :(() -> nothing))
    )

    # A successful call returns the same preview as `preview_weave`.
    ok = try_preview_weave(:(identity(1)), [traced]; sym_prefix = :tp)
    @test ok isa WeavePreview
    @test render_preview(ok) ==
          render_preview(preview_weave(:(identity(1)), [traced]; sym_prefix = :tp))
    @test try_preview_weave(:(identity(1)), [traced]; detail = :summary).summary ==
          preview_weave(:(identity(1)), [traced]; detail = :summary).summary

    # Input checks: an invalid keyword value fails before preprocessing.
    bad_scope = try_preview_weave(:(identity(1)), [traced]; call_scope = :bogus)
    @test bad_scope isa PreviewFailure
    @test bad_scope.stage === :input
    @test same_error(
        bad_scope.exception,
        caught(() -> preview_weave(:(identity(1)), [traced]; call_scope = :bogus))
    )
    @test bad_scope.backtrace isa Vector
    @test bad_scope.rawinput == :(identity(1))
    @test isnothing(bad_scope.before) && isnothing(bad_scope.selection_input)
    @test isempty(bad_scope.selections) && isempty(bad_scope.plans)
    @test only(bad_scope.diagnostics).kind === :invalid_input
    # A failure before the weave starts keeps no AST and no records.
    bad_detail = try_preview_weave(:(identity(1)), [traced]; detail = :bogus)
    @test bad_detail.stage === :input && bad_detail.exception isa ArgumentError
    @test isnothing(bad_detail.rawinput) && isempty(bad_detail.diagnostics)
    @test isnothing(bad_detail.selections)
    typed = try_preview_weave(:(identity(1)), [traced]; diagnostics = 1)
    @test typed.stage === :input && typed.exception isa TypeError

    # Preprocessing: a missing include fails before the normalized AST exists.
    missing = Expr(:call, :include, "missing-preview-failure-file.jl")
    external = WeaveDiagnostic[]
    pre = try_preview_weave(missing; strict = false, diagnostics = external)
    @test pre.stage === :preprocess
    @test pre.exception isa SystemError
    @test same_error(pre.exception, caught(() -> preview_weave(missing; strict = false)))
    @test pre.rawinput == missing && isnothing(pre.before)
    @test record_text(external) == record_text(pre.diagnostics)

    # Introductions: the normalized AST exists, the selection input does not.
    intro_error = ErrorException("introduction failed")
    failing_intro = Introduction(PC(:struct; pattern = :Widget), _ -> throw(intro_error))
    widget = :(struct Widget
        value::Int
    end)
    intro = try_preview_weave(widget, [traced]; introductions = [failing_intro])
    @test intro.stage === :introduction
    @test intro.exception === intro_error
    @test Meta.isexpr(intro.before, :toplevel)
    @test occursin("Widget", sprint(show, intro.before))
    @test isnothing(intro.selection_input)
    @test isempty(intro.selections)

    # Selection: the first Aspect's selection is kept, the failing one is not.
    input = Meta.parseall("identity(1)\nidentity(2)"; filename = "preview-failure.jl")
    invalid = Aspect(@PointcutXPath("//call/@name"), @AdviceNothing())
    selection = try_preview_weave(input, [traced, invalid]; strict = false)
    @test selection.stage === :selection
    @test same_error(
        selection.exception,
        caught(() -> preview_weave(input, [traced, invalid]; strict = false))
    )
    @test Meta.isexpr(selection.selection_input, :toplevel)
    @test only(selection.selections).aspect_index == 1
    @test length(only(selection.selections).occurrences) == 2
    @test map(p -> p.status, selection.plans) == [:planned, :planned]
    @test last(selection.diagnostics).kind === :invalid_input
    @test last(selection.diagnostics).aspect_index == 2
    @test last(selection.diagnostics).exception === selection.exception

    # Weave: Advice generation fails after every selection was recorded.
    original = ErrorException("preview failure generator")
    broken = Aspect(
        PC(:call_function; pattern = :identity),
        @AdviceBefore(jp -> throw(original))
    )
    records = WeaveDiagnostic[]
    woven =
        try_preview_weave(input, [traced, broken]; strict = false, diagnostics = records)
    @test woven.stage === :weave
    @test woven.exception === original
    @test map(s -> s.aspect_index, woven.selections) == [1, 2]
    @test length(woven.plans) == 4
    @test record_text(records) == record_text(woven.diagnostics)
    @test last(woven.diagnostics).exception === original
    strict_input = Meta.parseall("identity.([1,2])"; filename = "preview-strict.jl")
    args = Aspect(
        PC(:call_function; pattern = :identity),
        @AdviceBeforeWithArgs(jp -> :((refs, args) -> $(nothing)))
    )
    unsupported = try_preview_weave(strict_input, [args])
    @test unsupported.stage === :weave
    @test unsupported.exception isa ArgumentError
    @test only(unsupported.diagnostics).kind === :unsupported

    # The stage follows the step that failed, not the number of Aspects it names.
    identity_pc = PC(:call_function; pattern = :identity)
    generator_calls = Ref(0)
    counted = @AdviceBefore(jp -> begin
        generator_calls[] += 1
        :(() -> nothing)
    end)
    named =
        [Aspect(identity_pc, counted; name = :a), Aspect(identity_pc, counted; name = :b)]
    returns = Aspect(identity_pc, @AdviceBefore(jp -> 42); name = :returns)
    takes_more = Aspect(identity_pc, @AdviceBefore((jp, extra) -> nothing); name = :takes)
    source = :(identity(1))
    for detail in (:full, :generated, :summary)
        generator_calls[] = 0
        for expect_matches in (Dict(:a => 0), Dict(:a => 0, :b => 0))
            failure = try_preview_weave(source, named; detail, expect_matches)
            @test failure.stage === :selection
            @test failure.exception isa ArgumentError
        end
        @test generator_calls[] == 0
        for aspect in (returns, takes_more)
            failure = try_preview_weave(source, [aspect]; detail)
            @test failure.stage === :weave
            @test failure.exception isa ArgumentError
            @test last(failure.diagnostics).kind === :invalid_input
            @test last(failure.diagnostics).aspect_index == 1
        end
        @test try_preview_weave(source, named; detail, max_output_nodes = 1).stage ===
              :weave
    end
    @test try_preview_weave(
        source,
        inspect_aspects(named);
        expect_matches = Dict(:a => 0, :b => 0)
    ).stage === :selection
    prepared_source =
        prepare_inspection_context(Meta.parseall("identity(1)"); strict = false)
    @test try_preview_weave(prepared_source, [returns]).stage === :weave
    @test try_preview_weave(source, inspect_aspects([returns])).stage === :weave

    # Other detail levels keep the stage, exception and records, and no ASTs.
    for detail in (:generated, :summary)
        light = try_preview_weave(input, [traced, broken]; strict = false, detail)
        @test light.stage === :weave && light.exception === original
        @test isnothing(light.rawinput) && isnothing(light.before)
        @test isnothing(light.selection_input) && isnothing(light.selections)
        @test isnothing(light.plans) && isnothing(light.cflow_entries)
        @test isnothing(light.introduction_constructors)
        @test record_text(light.diagnostics) == record_text(woven.diagnostics)
        @test try_preview_weave(missing; detail).stage === :preprocess
        @test try_preview_weave(widget; introductions = [failing_intro], detail).stage ===
              :introduction
        @test try_preview_weave(input, [traced, invalid]; detail).stage === :selection
    end

    # Snapshots, bundles and prepared contexts report the same stages.
    snapshot = inspect_aspects([traced, broken])
    bundle = AspectBundle(@__MODULE__; aspects = (traced = traced, broken = broken))
    context = prepare_inspection_context(input; strict = false)
    for failure in (
        try_preview_weave(input, snapshot; strict = false),
        try_preview_weave(input, bundle; strict = false),
        try_preview_weave(context, [traced, broken]),
        try_preview_weave(
            context,
            inspect_aspects([traced, broken]; config = AspConfig(strict = false))
        )
    )
        @test failure isa PreviewFailure
        @test failure.stage === :weave && failure.exception === original
        @test length(failure.selections) == 2
    end
    @test try_preview_weave(context, [traced, invalid]).stage === :selection
    @test try_preview_weave(context, [traced]; config = AspConfig(strict = true)).stage ===
          :input

    # The display names the stage and the error.
    shown = sprint(show, MIME"text/plain"(), woven)
    @test occursin("Preview failed at stage weave", shown)
    @test occursin("preview failure generator", shown)

    # `preview_weave` keeps throwing the original exception.
    @test caught(() -> preview_weave(input, [traced, broken]; strict = false)) === original
end

@testset "Preview throws the diagnostics keyword error of weave on every entry point" begin
    input = Meta.parseall("identity.([1,2])\nidentity(3)"; filename = "preview-keyword.jl")
    aspect = Aspect(
        PC(:call_function; pattern = :identity),
        @AdviceBeforeWithArgs(jp -> :((refs, args) -> $(nothing)))
    )
    snapshot = inspect_aspects([aspect])
    bundle = AspectBundle(@__MODULE__; aspects = (identity_args = aspect,))
    caught(f) =
        try
            f()
            nothing
        catch err
            err
        end
    record_text(records) = map(r -> (r.kind, r.aspect_index, r.message), records)
    for entry in (:plain, :snapshot, :bundle), detail in (:full, :generated, :summary)
        run_weave(; options...) =
            entry === :plain ? weave(input, [aspect]; sym_prefix = :kw, options...) :
            entry === :snapshot ? weave(input, snapshot; options...) :
            weave(input, bundle; sym_prefix = :kw, options...)
        run_preview(; options...) =
            entry === :plain ?
            preview_weave(input, [aspect]; sym_prefix = :kw, detail, options...) :
            entry === :snapshot ? preview_weave(input, snapshot; detail, options...) :
            preview_weave(input, bundle; sym_prefix = :kw, detail, options...)
        for invalid in (1, "records", Any[], Matrix{WeaveDiagnostic}(undef, 0, 0))
            expected = caught(() -> run_weave(; strict = false, diagnostics = invalid))
            actual = caught(() -> run_preview(; strict = false, diagnostics = invalid))
            @test expected isa TypeError
            @test typeof(actual) === typeof(expected)
            @test sprint(showerror, actual) == sprint(showerror, expected)
        end
        @test !isnothing(run_preview(; strict = false, diagnostics = nothing))
        @test caught(() -> run_weave(; diagnostics = nothing)) isa ArgumentError
        @test caught(() -> run_preview(; diagnostics = nothing)) isa ArgumentError
        prior = WeaveDiagnostic(
            :unsupported,
            nothing,
            0,
            0,
            Symbol[],
            JoinPointLocation[],
            "prior",
            nothing
        )
        woven_records = [prior]
        preview_records = [prior]
        run_weave(; strict = false, diagnostics = woven_records)
        preview = run_preview(; strict = false, diagnostics = preview_records)
        @test first(preview_records) === prior
        @test length(preview_records) > 1
        @test record_text(preview_records) == record_text(woven_records)
        @test preview_records[2:end] == preview.diagnostics
    end
end

@testset "Introduction selection input and generator execution" begin
    intro_calls = Ref(0)
    advice_calls = Ref(0)
    intro = Introduction(
        PC(:struct; pattern = :Widget),
        target -> begin
            intro_calls[] += 1
            :(payload(x::Widget) = identity(x.value))
        end
    )
    advice = Aspect(
        PC(:call_function; pattern = :identity),
        @AdviceBefore(jp -> begin
            advice_calls[] += 1
            :(() -> nothing)
        end)
    )
    input = :(struct Widget
        ;value::Int;
    end)
    saved = deepcopy(input)
    preview = preview_weave(input, [advice]; introductions = [intro])
    @test preview.changed
    @test intro_calls[] == advice_calls[] == 1
    @test !occursin("payload", sprint(show, preview.before))
    @test occursin("payload", sprint(show, preview.selection_input))
    occurrence = only(only(preview.selections).occurrences)
    node = preview.selection_input
    for index in occurrence.location.position
        node = AspectWeaver.Weaving.ex_args(node)[index]
    end
    @test node == :(identity(x.value))
    # Weave keeps one top-level slot per source statement, so the struct and its
    # introduced method share a block; reselection flattens that block (documented).
    @test Meta.isexpr(only(preview.selection_input.args), :block)
    @test occurrence.location.position == (1, 2, 2, 2)
    reselected =
        select_joinpoints(preview.selection_input, PC(:call_function; pattern = :identity))
    @test only(reselected.occurrences).location.position == (2, 2, 2)
    render_preview(preview)
    @test intro_calls[] == advice_calls[] == 1
    @test input == saved
    collision =
        Introduction(PC(:struct; pattern = :Widget), _ -> :(Widget(value) = nothing))
    @test_throws ArgumentError preview_weave(
        input;
        introductions = [collision],
        strict = false
    )
end

@testset "Configuration snapshots, functional edits and explicit application" begin
    a = Aspect(PC(:call_function; pattern = :identity), @AdviceNothing(); name = :a)
    b = Aspect(PC(:call_function; pattern = :missing), @AdviceNothing(); name = :b)
    aspects = [a, b]
    # Invert the registration order so precedence visibly changes the order.
    precedence = [:b=>:a]
    intros = Introduction[]
    config =
        AspConfig(toolsetname_header = :inspect_custom, preserve_linenumbernodes = true)
    snapshot = inspect_aspects(
        aspects;
        config,
        precedence,
        introductions = intros,
        sym_prefix = :stable
    )
    @test snapshot.aspects == aspects && snapshot.aspects !== aspects
    @test snapshot.precedence == precedence && snapshot.precedence !== precedence
    @test snapshot.introductions !== intros
    @test snapshot.order == [2, 1]
    @test snapshot.config === config
    @test snapshot.aspects[1] === a
    reversed = reorder_aspects(snapshot, [2, 1])
    @test reversed.aspects == [b, a]
    @test reversed.registration_indices == [2, 1]
    @test reversed.order == [1, 2]
    kept = filter_aspects(snapshot; precedence = Pair{Symbol, Symbol}[]) do aspect
        aspect.name == :a
    end
    @test kept.aspects == [a] && kept.registration_indices == [1]
    @test_throws ArgumentError filter_aspects(x -> x.name == :a, snapshot)
    @test filter_aspects(_ -> true, snapshot).aspects == aspects
    empty = filter_aspects(_ -> false, snapshot; precedence = Pair{Symbol, Symbol}[])
    @test isempty(empty.aspects) && isempty(reorder_aspects(empty, Int[]).order)
    @test reorder_aspects(snapshot, [1, 2]).aspects == aspects
    for permutation in ([1, 1], [0, 2], [1, 3], [1], Bool[true, false], [1.0, 2.0])
        @test_throws ArgumentError reorder_aspects(snapshot, permutation)
    end
    for permutation in (UInt[2, 1], BigInt[2, 1], Int8[2, 1], 2:-1:1)
        @test reorder_aspects(snapshot, permutation).aspects == [b, a]
    end
    for permutation in
        (UInt[typemax(UInt), 1], BigInt[big(2)^70, 1], [typemin(Int), 1], [2, 1, 3], [2, 2])
        @test_throws "each aspect index exactly once" reorder_aspects(snapshot, permutation)
    end
    @test_throws ArgumentError reorder_aspects(
        snapshot,
        [2, 1];
        precedence = [:missing=>:a]
    )
    @test_throws ArgumentError inspect_aspects(
        aspects;
        config = AspConfig(preserve_module = true)
    )
    @test_throws ArgumentError inspect_aspects([a, a])
    @test_throws ArgumentError inspect_aspects(Module(gensym(:Unregistered)))
    scope = Module(gensym(:InspectedRegistration))
    setupasp(snapshot; scope)
    @test isdefined(scope, :inspect_custom_code_nr)
    first = inspect_aspects(scope)
    @test first.aspects == aspects && first.sym_prefix == :stable
    empty!(first.aspects)
    @test length(inspect_aspects(scope).aspects) == 2
    empty!(snapshot.aspects)
    @test length(inspect_aspects(scope).aspects) == 2
    active = inspect_aspects(scope)
    preview = preview_weave(:(identity(1)), active)
    @test preview.after == weave(:(identity(1)), active)
    @test getproperty.(preview.selections, :aspect_index) == [2, 1]
    @test getproperty.(preview.selections, :registration_index) == [2, 1]
    preview2 = preview_weave(:(identity(1)), reversed)
    @test getproperty.(preview2.selections, :registration_index) == [2, 1]
    setupasp(kept; scope)
    @test inspect_aspects(scope).aspects == [a]
    live = [b]
    setupasp(live; scope, config = AspConfig(toolsetname_header = :latest))
    live[1] = a
    @test inspect_aspects(scope).aspects == [a]
    @test inspect_aspects(scope).config.toolsetname_header == :latest
    invalidscope = Module(gensym(:InvalidRegistration))
    Core.eval(invalidscope, :(const $(AspectWeaver.Weaving.registered_weaver_slot) = 1))
    @test_throws ArgumentError inspect_aspects(invalidscope)
    @test aspects == [a, b] && precedence == [:b=>:a] && isempty(intros)
end

@testset "Reconfiguring snapshots keeps registration indices" begin
    a = Aspect(PC(:call_function; pattern = :identity), @AdviceNothing(); name = :a)
    b = Aspect(PC(:call_function; pattern = :missing), @AdviceNothing(); name = :b)
    c = Aspect(PC(:call_function; pattern = :other), @AdviceNothing(); name = :c)
    config = AspConfig(toolsetname_header = :before_reconfigure)
    snapshot = inspect_aspects([a, b, c]; config, sym_prefix = :stable)
    edited = reorder_aspects(filter_aspects(x -> x.name != :b, snapshot), [2, 1])
    @test edited.registration_indices == [3, 1]
    intro = Introduction(PC(:struct; pattern = :Widget), _ -> :(payload(x::Widget) = x))
    newconfig = AspConfig(toolsetname_header = :after_reconfigure)
    changed = reconfigure(edited; config = newconfig, introductions = [intro])
    @test changed isa AspectConfiguration && changed !== edited
    @test changed.config === newconfig
    @test changed.introductions == [intro]
    @test changed.aspects == [c, a] && changed.aspects !== edited.aspects
    @test changed.registration_indices == [3, 1]
    @test changed.registration_indices !== edited.registration_indices
    @test changed.order == edited.order
    @test changed.sym_prefix == :stable && changed.precedence == edited.precedence
    @test edited.config === config && isempty(edited.introductions)
    @test snapshot.registration_indices == [1, 2, 3]
    same = reconfigure(edited)
    @test same.config === config && same.aspects == edited.aspects
    @test same.registration_indices == [3, 1]
    ordered = reconfigure(edited; precedence = [:a=>:c], sym_prefix = :renamed)
    @test ordered.order == [2, 1] && ordered.sym_prefix == :renamed
    @test ordered.registration_indices == [3, 1]
    @test_throws ArgumentError reconfigure(edited; precedence = [:b=>:a])
    @test_throws ArgumentError reconfigure(
        edited;
        config = AspConfig(preserve_module = true)
    )
    @test_throws ArgumentError reconfigure(edited; introductions = [1])
    @test_throws ArgumentError reconfigure(edited; aspects = [a])
    @test_throws ArgumentError reconfigure(edited; registration_indices = [1, 2])
    @test edited.config === config && edited.registration_indices == [3, 1]
    preview = preview_weave(:(identity(1)), changed)
    @test getproperty.(preview.selections, :registration_index) == [3, 1]
    scope = Module(gensym(:ReconfiguredRegistration))
    setupasp(changed; scope)
    active = inspect_aspects(scope)
    @test active.config.toolsetname_header == :after_reconfigure
    @test active.introductions == [intro] && active.aspects == [c, a]
    @test_throws ArgumentError setupasp(edited; scope, config = newconfig)
end

@testset "Preview distinguishes static candidates and runtime guards" begin
    input = quote
        target(x) = error("program bodies must not run")
        entry() = target(1)
        target(2)
    end
    target = PC(:call_function; pattern = :target)
    entry = PC(:execution_function; pattern = :entry)
    generated = Ref(0)
    before = @AdviceBefore(_ -> begin
        generated[] += 1
        :(() -> error("advice bodies must not run"))
    end)
    for condition in
        (CFlow(entry), CFlowBelow(entry), RuntimeArgs(:Int), RuntimeIf(:allowed))
        preview = preview_weave(
            input,
            [Aspect(target & condition, before), Aspect(target, before)];
            call_scope = :complete
        )
        count = generated[]
        text = render_preview(preview)
        @test occursin("selection_scope=static_candidates", text)
        @test occursin("runtime_validation=not_run", text)
        rows = filter(line -> startswith(line, "aspect "), split(text, '\n'))
        @test length(rows) == 4
        @test all(line -> occursin("runtime_guarded=true", line), rows[1:2])
        @test all(line -> occursin("runtime_guarded=false", line), rows[3:4])
        @test occursin("runtime_guarded=true", sprint(show, MIME"text/plain"(), preview))
        @test !occursin("selection_scope=", render_preview(preview; view = :generated))
        @test !occursin("runtime_guarded=", render_preview(preview; view = :generated))
        @test generated[] == count
    end
end

@testset "Preview detail levels store only their fields" begin
    input = Meta.parseall(
        "identity.([1,2])\nidentity(3)\nf(x) = identity(x)";
        filename = "preview-detail.jl"
    )
    saved = deepcopy(input)
    order = Any[]
    aspects = [
        Aspect(
            PC(:call_function; pattern = :identity),
            @AdviceBeforeWithArgs(jp -> (push!(order, :args); :((refs, args) -> nothing)))
        ),
        Aspect(
            PC(:execution_function; pattern = :f),
            @AdviceBefore(jp -> (push!(order, :exec); :(() -> nothing)))
        )
    ]
    call_scope = :complete
    # Gensym counters advance between weaves; compare displays with generated names renamed.
    canon(x) = inspection_canon(x, input)
    # The same preview with only the generated names of its output renamed.
    renamed(p) = WeavePreview(
        (
            name === :after ?
            GeneratedNames.rename_generated(
                p.after,
                GeneratedNames.Renamer(GeneratedNames.source_symbols(input))
            ) : getfield(p, name) for name in fieldnames(WeavePreview)
        )...
    )
    record_key(r) = canon((
        r.kind,
        r.aspect_index,
        r.selected_count,
        r.applied_count,
        r.locations,
        r.message
    ))
    function run(source, mode; kwargs...)
        empty!(order)
        external = WeaveDiagnostic[]
        preview = preview_weave(
            source,
            aspects;
            sym_prefix = :detail,
            diagnostics = external,
            detail = mode,
            kwargs...
        )
        @test record_key.(external) == record_key.(preview.diagnostics)
        preview, copy(order)
    end
    for source in (input, prepare_inspection_context(input; strict = false))
        options = source isa Expr ? (; strict = false, call_scope) : (; call_scope)
        default = preview_weave(source, aspects; sym_prefix = :detail, options...)
        full, full_order = run(source, :full; options...)
        generated, generated_order = run(source, :generated; options...)
        summary, summary_order = run(source, :summary; options...)
        @test full_order == generated_order == summary_order == [:args, :args, :exec]
        for name in fieldnames(WeavePreview)
            @test canon(getfield(full, name)) == canon(getfield(default, name))
        end
        @test typeof(full) ===
              typeof(default) ===
              WeavePreview{Expr, Expr, Vector{AspectSelection}, Bool}
        @test canon(generated.after) == canon(full.after)
        @test record_key.(generated.diagnostics) ==
              record_key.(summary.diagnostics) ==
              record_key.(full.diagnostics)
        @test generated.summary == full.summary
        for preview in (generated, summary)
            @test preview.rawinput ===
                  preview.before ===
                  preview.selection_input ===
                  nothing
            @test preview.selections === preview.changed === nothing
        end
        @test summary.after === nothing
        @test summary.summary.selected_count == full.summary.selected_count == 4
        @test summary.summary.applied_count == full.summary.applied_count == 3
        @test summary.summary.issue_count == full.summary.issue_count == 1
        @test summary.summary.kinds == full.summary.kinds
        @test summary.summary.aspects == [
            (;
                aspect_index = 1,
                registration_index = 1,
                selected_count = 3,
                applied_count = 2,
                issue_count = 1
            ),
            (;
                aspect_index = 2,
                registration_index = 2,
                selected_count = 1,
                applied_count = 1,
                issue_count = 0
            )
        ]
        @test render_preview(renamed(generated)) ==
              render_preview(renamed(full); view = :generated)
        @test sprint(show, MIME"text/plain"(), generated) == render_preview(generated)
        @test_throws ArgumentError render_preview(generated; view = :comparison)
        @test_throws ArgumentError render_preview(summary)
        @test_throws ArgumentError render_preview(summary; view = :generated)
        shown = sprint(show, MIME"text/plain"(), summary)
        @test occursin("selected=4, applied=3, issues=1", shown)
        @test occursin("aspect 1 (registration 1): selected=3, applied=2, issues=1", shown)
        empty!(order)
        external = WeaveDiagnostic[]
        @test_throws ArgumentError preview_weave(
            source,
            aspects;
            diagnostics = external,
            detail = :none,
            options...
        )
        @test isempty(order) && isempty(external)
    end
    @test input == saved
    @inferred preview_weave(input, aspects; strict = false, call_scope)
    # A constant mode infers its own concrete type.
    @test Base.return_types() do
        preview_weave(input, aspects; strict = false, call_scope, detail = :generated)
    end == [WeavePreview{Nothing, Expr, Nothing, Nothing}]
    @test Base.return_types() do
        preview_weave(input, aspects; strict = false, call_scope, detail = :summary)
    end == [WeavePreview{Nothing, Nothing, Nothing, Nothing}]

    context = prepare_inspection_context(input; strict = false)
    cached = deepcopy(getfield(context, :_input))
    first = preview_weave(context, aspects; sym_prefix = :detail, call_scope)
    for mode in (:generated, :summary, :generated)
        preview_weave(context, aspects; sym_prefix = :detail, call_scope, detail = mode)
    end
    again = preview_weave(context, aspects; sym_prefix = :detail, call_scope)
    @test getfield(context, :_input) == cached
    @test canon(again.after) == canon(first.after)
    @test again.selection_input == first.selection_input

    snapshot = inspect_aspects(reverse(aspects); sym_prefix = :detail)
    ordered = preview_weave(input, snapshot; strict = false, call_scope, detail = :summary)
    @test getproperty.(ordered.summary.aspects, :registration_index) == [1, 2]
    @test getproperty.(ordered.summary.aspects, :issue_count) == [0, 1]
    bundle = AspectBundle(@__MODULE__; aspects = (args = aspects[1], exec = aspects[2]))
    empty!(order)
    @test_throws ArgumentError preview_weave(input, bundle; detail = :none)
    @test isempty(order)
    bundled = preview_weave(input, bundle; strict = false, call_scope, detail = :generated)
    @test bundled.after isa Expr && bundled.before === nothing

    intro_calls = Ref(0)
    intro = Introduction(
        PC(:struct; pattern = :Widget),
        _ -> (intro_calls[] += 1; :(payload(x::Widget) = identity(x.value)))
    )
    plain = Aspect(
        PC(:call_function; pattern = :identity),
        @AdviceBefore(jp -> (push!(order, :plain); :(() -> nothing)))
    )
    widget = :(struct Widget
        ;value::Int;
    end)
    introduced = Dict(
        mode => begin
            empty!(order)
            intro_calls[] = 0
            preview = preview_weave(
                widget,
                [plain];
                introductions = [intro],
                sym_prefix = :detail,
                detail = mode
            )
            (intro_calls[], copy(order), canon(preview.after))
        end for mode in (:full, :generated, :summary)
    )
    @test introduced[:full][1:2] == introduced[:summary][1:2] == (1, [:plain])
    @test introduced[:generated] == introduced[:full]
end

@testset "Preview change detection compares values the same way on every version" begin
    same(a, b) = AspectWeaver.Tools.isequal_without_lines(a, b)
    pc = PC(:call_function; pattern = :identity)
    rewrite(f) = Aspect(pc, @AdviceRewrite((jp, ex) -> f(ex)))
    nomatch = Aspect(PC(:call_function; pattern = :missing), @AdviceBefore(jp -> :nothing))
    for value in ([1, 2], Dict(:a => [1]), "text", 1, :x)
        input = Expr(:toplevel, Expr(:call, :identity, value))
        @test !preview_weave(input).changed
        @test !preview_weave(input, [nomatch]).changed
        @test !preview_weave(input, [rewrite(ex -> copy(ex))]).changed
    end
    parsed = Meta.parseall("identity(1)\n@show identity([1, 2])"; filename = "lines.jl")
    @test !preview_weave(parsed).changed
    @test !preview_weave(parsed, [nomatch]).changed
    for (old, new) in ((1, 1.0), (0.0, -0.0), ([1, 2], [1.0, 2.0]), ([1, 2], [1, 3]))
        input = Expr(:toplevel, Expr(:call, :identity, old))
        @test preview_weave(input, [rewrite(ex -> Expr(:call, :identity, new))]).changed
        @test !same(Expr(:call, :f, old), Expr(:call, :f, new))
    end
    renamed = rewrite(ex -> Expr(:call, :identity, gensym(:x)))
    @test preview_weave(Expr(:toplevel, :(identity(x))), [renamed]).changed
    @test same(Expr(:call, :f, [1, 2]), Expr(:call, :f, [1, 2]))
    @test same(Expr(:call, :f, QuoteNode([1])), Expr(:call, :f, QuoteNode([1])))
    @test !same(Expr(:call, :f, QuoteNode(1)), Expr(:call, :f, QuoteNode(1.0)))
    @test same(Expr(:call, :f, QuoteNode(:(g([1])))), Expr(:call, :f, QuoteNode(:(g([1])))))
    line(n) = LineNumberNode(n, :file)
    @test same(Expr(:block, line(1), :x), Expr(:block, line(2), :x))
    macro_at(n) = Expr(:call, :g, Expr(:macrocall, Symbol("@m"), line(n)))
    @test !same(macro_at(1), macro_at(2))
end

@testset "Preview plans each occurrence without changing counts or output" begin
    planned(p, i) =
        count(plan -> plan.aspect_index == i && plan.status === :planned, p.plans)
    function check_counts(p)
        for record in p.diagnostics
            record.kind in (:matched, :no_match) || continue
            @test planned(p, record.aspect_index) == record.applied_count
            @test count(plan -> plan.aspect_index == record.aspect_index, p.plans) ==
                  record.selected_count
        end
    end
    input = Meta.parseall("identity.([1,2])\nidentity(3)"; filename = "plan.jl")
    aspect = Aspect(
        PC(:call_function; pattern = :identity),
        @AdviceBeforeWithArgs(jp -> :((refs, args) -> $(nothing)))
    )
    preview = preview_weave(input, [aspect]; strict = false, sym_prefix = :plan)
    skipped, applied = preview.plans
    @test skipped isa OccurrencePlan
    @test (skipped.aspect_index, skipped.registration_index) == (1, 1)
    @test skipped.status === :skipped_unsupported
    @test preview.diagnostics[skipped.diagnostic].kind === :unsupported
    @test occursin("Broadcast", preview.diagnostics[skipped.diagnostic].message)
    @test applied.status === :planned && applied.diagnostic === nothing
    @test [plan.occurrence_id for plan in preview.plans] == [o.id for o in only(preview.selections).occurrences]
    @test preview.summary.selected_count == 2 && preview.summary.applied_count == 1
    @test isempty(preview.cflow_entries)
    check_counts(preview)
    canon(x) = inspection_canon(x, input)
    @test canon(preview.after) == canon(
        weave(
            input,
            [aspect];
            strict = false,
            sym_prefix = :plan,
            diagnostics = WeaveDiagnostic[]
        )
    )
    text = render_preview(preview)
    @test occursin("plan=skipped_unsupported (diagnostic $(skipped.diagnostic))", text)
    @test occursin("runtime_guarded=false; plan=planned", text)

    view = Meta.parseall("x = [1, 2]\n@view x[1]"; filename = "view.jl")
    inactive = preview_weave(view, [Aspect(PC(:reference), @AdviceNothing())])
    @test only(inactive.plans).status === :skipped_inactive
    @test only(inactive.plans).diagnostic === nothing
    check_counts(inactive)

    source = :(@generated function target(x::T) where {T}
        ;:x;
    end)
    pc = AspectWeaver.PointcutExecutionFunction(nothing)
    good = Aspect(pc, @AdviceBefore(jp -> :(() -> $(GlobalRef(Base, :identity))(1))))
    # Around is rejected while selecting; a capturing callback while emitting.
    for (rejecting, emitted) in (
        (Aspect(pc, @AdviceAround(jp -> :((proceed) -> proceed()))), false),
        (Aspect(pc, @AdviceBefore(jp -> :(() -> x))), true)
    )
        generated = preview_weave(source, [good, rejecting]; strict = false)
        first, second = generated.plans
        @test first.status === :skipped_generated
        reason = generated.diagnostics[first.diagnostic]
        @test reason.kind === :unsupported
        @test isnothing(reason.aspect_index) == emitted
        @test second.status === (emitted ? :skipped_generated : :skipped_unsupported)
        @test second.diagnostic == first.diagnostic
        @test generated.summary.applied_count == 0
        check_counts(generated)
    end

    # The capture audit rejects a typed call hit while emitting, after its plan.
    log = Any[]
    hit_pc = PC(:call_function; pattern = :target)
    typed(value) = @AdviceBeforeWithArgs(:typed, _ -> :((refs, info) -> push!(log, $value)))
    kept(value) =
        @AdviceBeforeWithArgs(:typed, _ -> :((refs, info) -> $(push!)($log, $value)))
    calls = Meta.parseall("(target(1), kept(2))"; filename = "emit.jl")
    emitted = preview_weave(
        calls,
        [
            Aspect(hit_pc, typed(1)),
            Aspect(hit_pc, kept(2)),
            Aspect(PC(:call_function; pattern = :kept), kept(3))
        ];
        strict = false
    )
    rejected, same_position, other = emitted.plans
    @test rejected.status === :skipped_unsupported
    reason = emitted.diagnostics[rejected.diagnostic]
    @test reason.kind === :unsupported && reason.aspect_index == 1
    @test same_position.occurrence_id == rejected.occurrence_id
    @test same_position.status === :planned && same_position.diagnostic === nothing
    @test other.status === :planned && other.diagnostic === nothing
    check_counts(emitted)

    for mode in (:generated, :summary)
        reduced = preview_weave(input, [aspect]; strict = false, detail = mode)
        @test reduced.plans === reduced.cflow_entries === nothing
    end
end

@testset "Preview lists control-flow entry instrumentations" begin
    input = Meta.parseall(
        "target(x) = x\nentry() = target(1)\nidentity.([1])\ntarget(2)";
        filename = "cflow-plan.jl"
    )
    target = PC(:call_function; pattern = :target)
    before = @AdviceBefore(_ -> :(() -> nothing))
    # Julia 1.10 has no propagate_tasks=true; the entry is rejected either way.
    propagate = isdefined(Base, :ScopedValues)
    aspects = [
        Aspect(target & CFlow(PC(:execution_function; pattern = :entry)), before),
        Aspect(
            target & CFlowBelow(
                PC(:call_function; pattern = :identity);
                propagate_tasks = propagate
            ),
            before
        )
    ]
    options = (; strict = false, call_scope = :complete, sym_prefix = :entries)
    preview = preview_weave(input, aspects; options...)
    applied, rejected = preview.cflow_entries
    @test applied isa CFlowEntryPlan
    @test (applied.aspect_index, applied.registration_index) == (1, 1)
    @test applied.condition === :CFlow && !applied.propagate_tasks
    @test applied.entry.kind === :function
    @test applied.entry.location.file == "cflow-plan.jl"
    @test applied.entry.location.line == 2
    @test applied.status === :applied && applied.diagnostic === nothing
    @test (rejected.aspect_index, rejected.registration_index) == (2, 2)
    @test rejected.condition === :CFlowBelow && rejected.propagate_tasks == propagate
    @test rejected.entry.location.line == 3
    @test rejected.status === :rejected
    reason = preview.diagnostics[rejected.diagnostic]
    @test reason.kind === :unsupported && reason.aspect_index == 2
    @test occursin("broadcast", reason.message)
    @test all(plan -> plan.status === :planned, preview.plans)
    @test preview.summary.selected_count == preview.summary.applied_count == 4
    canon(x) = inspection_canon(x, input)
    woven = weave(input, aspects; diagnostics = WeaveDiagnostic[], options...)
    @test canon(preview.after) == canon(woven)

    text = render_preview(preview)
    @test occursin(
        "cflow entry CFlow (aspect 1, registration 1), propagate_tasks=false, occurrence $(applied.entry.id) function at cflow-plan.jl:2 position ",
        text
    )
    @test occursin("; rejected (diagnostic $(rejected.diagnostic)): ", text)
    rows = filter(line -> startswith(line, "aspect "), split(text, '\n'))
    @test length(rows) == 4

    limited = render_preview(preview; limit = 1)
    @test count(line -> startswith(line, "aspect "), split(limited, '\n')) == 1
    @test count(line -> startswith(line, "cflow entry "), split(limited, '\n')) == 1
    @test occursin("... 3 more occurrence rows (limit=1)", limited)
    @test occursin("... 1 more control-flow entry rows (limit=1)", limited)
    @test occursin("Generated (AST display)", limited)
    none = render_preview(preview; limit = 0)
    @test occursin("... 1 more issue records (limit=0)", none)
    @test !occursin("unsupported: ", none)
    @test_throws ArgumentError render_preview(preview; limit = -1)
    @test render_preview(preview; view = :generated, limit = 0) ==
          render_preview(preview; view = :generated)

    context = prepare_inspection_context(input; strict = false)
    reused = preview_weave(context, aspects; call_scope = :complete)
    key(e) = (e.condition, e.status, e.entry.location.position, e.entry.location.line)
    @test key.(reused.cflow_entries) == key.(preview.cflow_entries)
    @test reused.diagnostics[reused.cflow_entries[2].diagnostic].kind === :unsupported
end

@testset "Preview lists the constructors that introductions plan" begin
    @test :IntroductionConstructorPlan in names(AspectWeaver)
    source = Meta.parseall(
        """
        module M
        struct S
            x::Int
        end
        struct T
            x
        end
        T(x) = T(x, 1)
        struct P{V}
            x::V
        end
        struct Q
            x::typeof(1)
        end
        end
        """;
        filename = "intro-plan.jl"
    )
    fields = Introduction(PC(:struct), target -> IntroducedField(:(y::Int = 0)))
    methods = Introduction(
        PC(:struct; pattern = :S),
        target -> [
            :(S(x::String; n::Int = 1) = S(parse(Int, x) * n)),
            :(payload(s::S) = s.x)
        ]
    )
    introductions = [fields, methods]
    preview = preview_weave(source; introductions)
    plans = preview.introduction_constructors
    @test all(plan -> plan isa IntroductionConstructorPlan, plans)
    row(p) = (p.registration_index, p.target, p.kind, string(p.signature), p.status)
    @test map(row, plans) == [
        (1, (:M, :S), :original_arity, "S(x)", :planned),
        (1, (:M, :S), :original_arity, "S(x::Int)", :planned),
        (2, (:M, :S), :introduced, "S(x::String; n::Int = 1)", :planned),
        (1, (:M, :T), :original_arity, "T(x)", :omitted_source),
        (1, (:M, :P), :original_arity, "P{V}(x) where V", :planned),
        (1, (:M, :P), :original_arity, "P(x::V) where V", :planned),
        (1, (:M, :Q), :original_arity, "Q(x)", :planned),
        (1, (:M, :Q), :original_arity, "Q(x::typeof(1))", :planned_unchecked)
    ]
    untyped, typed, introduced, omitted, curly, inferred, _, unchecked = plans
    @test untyped.calls == :(S(x, y)) && !untyped.guarded
    @test typed.calls == :(S(x, y)) && typed.guarded
    @test isnothing(introduced.calls) && !introduced.guarded
    @test length(introduced.keys) == length(untyped.keys) == 1
    @test all(key -> occursin("S", key), introduced.keys)
    @test omitted.calls == :(T(x, y))
    @test curly.calls == inferred.calls == :(P{V}(x, y))
    @test curly.guarded && inferred.guarded
    @test isempty(unchecked.keys)

    # Recording changes neither the generated code nor other preview results.
    canon(x) = inspection_canon(x, source)
    woven = weave(source; introductions, diagnostics = WeaveDiagnostic[])
    @test canon(preview.after) == canon(woven)
    @test isempty(preview.plans) && isempty(preview.cflow_entries)
    @test isempty(preview_weave(source).introduction_constructors)
    for mode in (:generated, :summary)
        reduced = preview_weave(source; introductions, detail = mode)
        @test reduced.introduction_constructors === nothing
    end
    context = prepare_inspection_context(source)
    @test map(row, preview_weave(context; introductions).introduction_constructors) ==
          map(row, plans)

    text = render_preview(preview)
    @test occursin(
        "introduction constructor (registration 1) for M.S: original_arity S(x::Int); calls S(x, y); planned; guarded=true\n",
        text
    )
    @test occursin(
        "introduction constructor (registration 2) for M.S: introduced S(x::String; n::Int = 1); planned; guarded=false\n",
        text
    )
    @test occursin("for M.T: original_arity T(x); calls T(x, y); omitted_source;", text)
    @test count(line -> startswith(line, "introduction constructor "), split(text, '\n')) ==
          8
    limited = render_preview(preview; limit = 2)
    @test count(
        line -> startswith(line, "introduction constructor "),
        split(limited, '\n')
    ) == 2
    @test occursin("... 6 more introduction constructor rows (limit=2)", limited)
    @test !occursin("introduction constructor", render_preview(preview_weave(source)))
end

@testset "Inspection results list the files preprocessing read" begin
    @test :IncludedFile in names(AspectWeaver)
    @test :included_files in names(AspectWeaver)
    mktempdir() do dir
        mkpath(joinpath(dir, "lib"))
        write(joinpath(dir, "lib", "a.jl"), "a = 2\ninclude(\"b.jl\")\n")
        write(joinpath(dir, "lib", "b.jl"), "b = identity(3)\n")
        write(joinpath(dir, "c.jl"), "c = identity(4)\nc + 1\n")
        mainfile = joinpath(dir, "main.jl")
        source = """
        x = 1
        include("lib/a.jl")
        function load()
            include("lib/../c.jl")
        end
        quote
            include("quoted.jl")
        end
        """
        write(mainfile, source)
        input = Meta.parseall(source; filename = mainfile)
        original = deepcopy(input)
        a = normpath(joinpath(dir, "lib", "a.jl"))
        expected = [
            (a, mainfile, 2, :static),
            (normpath(joinpath(dir, "lib", "b.jl")), a, 2, :static),
            (normpath(joinpath(dir, "c.jl")), mainfile, 4, :runtime)
        ]
        fields(files) = [(f.path, f.from, f.line, f.mode) for f in files]
        pc = PC(:call_function; pattern = :identity)

        result = select_joinpoints(input, pc; dir)
        @test result.included_files isa Vector{IncludedFile}
        @test fields(result.included_files) == expected
        @test fields(included_files(result)) == expected
        @test length(result.occurrences) == 2
        @test input == original

        context = prepare_inspection_context(input; dir)
        @test fields(included_files(context)) == expected
        listed = included_files(context)
        empty!(listed)
        @test fields(included_files(context)) == expected
        reused = select_joinpoints(context, pc)
        @test fields(reused.included_files) == expected
        @test reused.selection_input == result.selection_input
        aspect = Aspect(pc, @AdviceBefore(jp -> :(() -> nothing)))
        preview = preview_weave(context, [aspect])
        @test preview.summary.applied_count == 2
        @test fields(included_files(context)) == expected

        report = inspect_support(input, [pc]; dir)
        @test report.preparation.status == :success
        @test fields(report.included_files) == expected
        @test fields(included_files(report)) == expected
        @test fields(report.selections[1].result.included_files) == expected

        # Files read before a failed include are still listed.
        failing = Meta.parseall(
            "include(\"lib/b.jl\")\ninclude(\"missing.jl\")\n";
            filename = mainfile
        )
        failed = inspect_support(failing, [pc]; dir)
        @test failed.preparation.status == :error
        @test fields(failed.included_files) ==
              [(normpath(joinpath(dir, "lib", "b.jl")), mainfile, 1, :static)]

        # Without line metadata the including position is unknown.
        bare = Expr(:block, Expr(:call, :include, "lib/b.jl"))
        files = select_joinpoints(bare, pc; dir).included_files
        @test fields(files) ==
              [(normpath(joinpath(dir, "lib", "b.jl")), nothing, nothing, :static)]
        @test isempty(select_joinpoints(:(identity(1)), pc).included_files)
        @test isempty(included_files(prepare_inspection_context(:(identity(1)))))
    end

    # The constructors without the record still work and list no files.
    selection = SelectionResult(:(f()), JoinPointOccurrence[], WeaveDiagnostic[], Int[])
    @test selection.included_files == IncludedFile[]
    stage = InspectionStage(:success, nothing)
    support =
        SupportInspection(stage, stage, nothing, WeaveDiagnostic[], SupportSelection[])
    @test support.included_files == IncludedFile[]
end

@testset "The inspection selection cache can be reported and cleared" begin
    @test :selection_cache_stats in names(AspectWeaver)
    @test :clear_selection_cache! in names(AspectWeaver)
    occurrence_fields(o) =
        (o.id, o.path, o.kind, o.location.position, o.location.line, o.location.attributes)
    fields(result) = (
        result.selection_input,
        occurrence_fields.(result.occurrences),
        result.guarded,
        [(f.path, f.mode) for f in result.included_files]
    )
    suggestion_fields(result) = (
        result.selection_input,
        occurrence_fields.(result.targets),
        [
            (c.dsl, occurrence_fields.(c.hits), occurrence_fields.(c.extra)) for
            c in result.candidates
        ]
    )
    zero = (entries = 0, result_slots = 0, hits = 0, misses = 0)
    mktempdir() do dir
        path = joinpath(dir, "child.jl")
        write(path, "@attr target identity(2)\nchild() = identity(3)\n")
        source = """
        include("child.jl")
        function outer()
            identity(4)
            sum([1])
        end
        @attr target identity(5)
        """
        input = Meta.parseall(source; filename = joinpath(dir, "main.jl"))
        plain = PC(:call_function; pattern = :identity)
        composite = plain | PC(:call_function; pattern = :sum)
        filtered = plain & Within(PC(:execution_function; pattern = :outer))
        selectors = (plain, composite, filtered)

        context = prepare_inspection_context(input; dir)
        @test selection_cache_stats(context) === zero
        first = select_joinpoints(context, plain)
        @test length(first.occurrences) == 4
        stats = selection_cache_stats(context)
        @test stats.entries == 1
        @test stats.result_slots == 4
        @test stats.hits == 0
        @test stats.misses == 1
        select_joinpoints(context, plain)
        @test selection_cache_stats(context) ==
              (entries = 1, result_slots = 4, hits = 1, misses = 1)

        before = Dict(pc => select_joinpoints(context, pc) for pc in selectors)
        saved = Dict(pc => fields(before[pc]) for pc in selectors)
        preview = render_preview(
            preview_weave(
                context,
                [Aspect(composite, @AdviceBefore(jp -> :(() -> nothing)))]
            );
            view = :generated
        )
        suggested = suggestion_fields(suggest_pointcuts(context))
        @test selection_cache_stats(context).entries > 1
        @test selection_cache_stats(context).hits > 1
        saved_input = context.selection_input

        # Clearing keeps the prepared input and index: the include is not reread.
        rm(path)
        @test clear_selection_cache!(context) === context
        @test selection_cache_stats(context) === zero
        @test context.selection_input == saved_input
        for pc in selectors
            again = select_joinpoints(context, pc)
            @test fields(again) == saved[pc]
            # Results returned before the clear are unchanged.
            @test fields(before[pc]) == saved[pc]
        end
        @test selection_cache_stats(context).misses > 0
        @test render_preview(
            preview_weave(
                context,
                [Aspect(composite, @AdviceBefore(jp -> :(() -> nothing)))]
            );
            view = :generated
        ) == preview
        @test suggestion_fields(suggest_pointcuts(context)) == suggested
        clear_selection_cache!(context)
        @test suggestion_fields(suggest_pointcuts(context)) == suggested

        # A capacity bounds the entries without changing any result.
        write(path, "@attr target identity(2)\nchild() = identity(3)\n")
        for capacity in (0, 1, 2)
            bounded =
                prepare_inspection_context(input; dir, query_cache_capacity = capacity)
            for _ = 1:2, pc in selectors
                @test fields(select_joinpoints(bounded, pc)) == saved[pc]
                @test selection_cache_stats(bounded).entries <= capacity
            end
            @test suggestion_fields(suggest_pointcuts(bounded)) == suggested
            @test selection_cache_stats(bounded).entries <= capacity
            capacity == 0 && @test selection_cache_stats(bounded).hits == 0
        end
        unbounded = prepare_inspection_context(input; dir, query_cache_capacity = nothing)
        @test fields(select_joinpoints(unbounded, composite)) == saved[composite]
        @test_throws ArgumentError prepare_inspection_context(
            input;
            dir,
            query_cache_capacity = -1
        )
    end
end

@testset "Contexts keep one opt-in index per combination of occurrence kinds" begin
    context_index = AspectWeaver.Tools.context_index
    indexes(context) = getfield(context, :_opt_in_indexes)
    fields(result) = [
        (
            o.id,
            o.path,
            o.kind,
            o.expression_type,
            o.location.position,
            o.location.attributes
        ) for o in result.occurrences
    ]
    source = quote
        function outer(x = 1; y = 2)
            r[]
            r[1]
            @attr hot r[]
            x > 0 && identity(x)
            0 < x < 2
            identity(y)
        end
    end
    plain = PC(:call_function; pattern = :identity)
    zero_read = PC(:reference_array; index_count = 0)
    operation = PC(:short_circuit)
    defaults = PC(:default_argument)
    combinations = [
        (zero_read, (true, false, false)),
        (operation, (false, true, false)),
        (defaults, (false, false, true)),
        (zero_read | operation, (true, true, false)),
        (zero_read | defaults, (true, false, true)),
        (operation | defaults, (false, true, true)),
        (zero_read | operation | defaults, (true, true, true))
    ]
    composites = [
        zero_read | plain,
        zero_read & Within(PC(:execution_function; pattern = :outer)),
        plain & Within(zero_read),
        Except(zero_read, plain)
    ]

    context = prepare_inspection_context(source)
    select_joinpoints(context, plain)
    @test isempty(indexes(context))

    index, queries = context_index(context, zero_read)
    again, again_queries = context_index(context, zero_read)
    @test again === index
    @test queries !== again_queries
    @test isempty(queries) && isempty(again_queries)
    @test only(keys(indexes(context))) == (true, false, false)

    for pc in composites[[1, 2, 4]]
        @test first(context_index(context, pc)) === index
    end
    @test first(context_index(context, composites[3])) === index
    @test length(indexes(context)) == 1
    @test first(context_index(context, plain)) === getfield(context, :_index)
    @test last(context_index(context, plain)) === getfield(context, :_queries)

    # Filling the indexes in either direction must give each selector the results of a
    # context that never saw the other combinations.
    for ordered in (combinations, reverse(combinations))
        shared = prepare_inspection_context(source)
        built = Dict()
        for (pc, key) in ordered
            @test fields(select_joinpoints(shared, pc)) ==
                  fields(select_joinpoints(prepare_inspection_context(source), pc))
            built[key] = first(context_index(shared, pc))
        end
        @test length(indexes(shared)) == length(combinations) == length(built)
        @test length(unique(objectid, values(built))) == length(combinations)
        for (pc, key) in ordered
            @test first(context_index(shared, pc)) === built[key]
        end
    end

    for pc in [first.(combinations); composites]
        repeated = prepare_inspection_context(source)
        expected = fields(select_joinpoints(prepare_inspection_context(source), pc))
        @test fields(select_joinpoints(repeated, pc)) == expected
        @test fields(select_joinpoints(repeated, pc)) == expected
    end

    # A previously discarded index is now shared, so nothing reachable from a result may
    # be part of it.
    independent = prepare_inspection_context(source)
    pc = zero_read | operation
    held = select_joinpoints(independent, pc)
    saved = deepcopy(fields(held))
    saved_input = deepcopy(held.selection_input)
    @test any(o -> o.location.attributes == [:hot], held.occurrences)
    second = select_joinpoints(independent, pc)
    @test second.occurrences !== held.occurrences
    @test second.selection_input !== held.selection_input
    for o in held.occurrences
        push!(o.location.attributes, :changed)
    end
    held.selection_input.args[1] = :changed
    empty!(held.selection_input.args)
    @test fields(second) == saved
    @test second.selection_input == saved_input
    after = select_joinpoints(independent, pc)
    @test fields(after) == saved
    @test after.selection_input == saved_input
    @test explain_selection(independent, pc).selected_count == length(saved)
    @test fields(select_joinpoints(independent, pc)) == saved

    # The indexes are not query results: neither the statistics, the clear nor a capacity
    # of zero apply to them.
    counted = prepare_inspection_context(source; query_cache_capacity = 0)
    zero_stats = (entries = 0, result_slots = 0, hits = 0, misses = 0)
    kept = first(context_index(counted, zero_read))
    expected = fields(select_joinpoints(counted, zero_read))
    @test selection_cache_stats(counted) == zero_stats
    @test clear_selection_cache!(counted) === counted
    @test first(context_index(counted, zero_read)) === kept
    @test fields(select_joinpoints(counted, zero_read)) == expected
    @test selection_cache_stats(counted) == zero_stats
end

@testset "Context previews retain Within ancestry and isolate generator edits" begin
    source = quote
        function outer(x)
            identity(identity(x))
        end
        identity(1)
    end
    selectors = (
        PC(:call_function; pattern = :identity) & Within(PC(:execution_function)),
        PC(:call_function) & Within(PC(:execution_function; pattern = :outer))
    )
    plain = @AdviceBefore(_ -> :(() -> nothing))
    mutating = @AdviceBefore(jp -> begin
        jp.original_full_expr.args[1] = :changed_by_generator
        :(() -> nothing)
    end)
    for capacity in (0, 8)
        context = prepare_inspection_context(source; query_cache_capacity = capacity)
        saved = deepcopy(context.selection_input)
        index = getfield(context, :_index)
        parents, order = copy(index.parents), copy(index.order)
        _, copied = AspectWeaver.Tools.copy_for_preview(context, true)
        @test copied.parents === index.parents
        @test copied.order === index.order
        for pc in selectors
            expected = preview_weave(source, [Aspect(pc, plain)]; sym_prefix = :ancestry)
            for _ = 1:2
                preview =
                    preview_weave(context, [Aspect(pc, plain)]; sym_prefix = :ancestry)
                @test report_data(preview).aspects == report_data(expected).aspects
                @test render_preview(preview; view = :generated) ==
                      render_preview(expected; view = :generated)
            end
            preview_weave(context, [Aspect(pc, mutating)])
            @test context.selection_input == saved
            @test index.parents == parents && index.order == order
            after = preview_weave(context, [Aspect(pc, plain)]; sym_prefix = :ancestry)
            @test render_preview(after; view = :generated) ==
                  render_preview(expected; view = :generated)
        end
    end
end

@testset "Compact support inspection keeps one prepared input" begin
    @test :CompactSupportInspection in names(AspectWeaver)
    @test :CompactSupportSelection in names(AspectWeaver)
    occurrence_fields(o) = (
        o.id,
        o.path,
        o.kind,
        o.expression_type,
        o.location.position,
        o.location.file,
        o.location.line,
        o.location.attributes
    )
    file_fields(files) = [(f.path, f.from, f.line, f.mode) for f in files]
    diagnostic_fields(records) = [(r.kind, r.message, r.selected_count) for r in records]
    same_result(a::SelectionResult, b::SelectionResult) =
        a.selection_input == b.selection_input &&
        occurrence_fields.(a.occurrences) == occurrence_fields.(b.occurrences) &&
        diagnostic_fields(a.diagnostics) == diagnostic_fields(b.diagnostics) &&
        a.guarded == b.guarded &&
        file_fields(a.included_files) == file_fields(b.included_files)
    same_failure(a, b) =
        a.stage == b.stage &&
        a.selector_index == b.selector_index &&
        a.exception_type == b.exception_type &&
        a.message == b.message
    same_stage(a, b) =
        a.status == b.status &&
        (a.failure === b.failure === nothing || same_failure(a.failure, b.failure))
    same_selection(x, y) =
        x.selector_index == y.selector_index &&
        same_stage(x.stage, y.stage) &&
        (x.result === y.result === nothing || same_result(x.result, y.result))
    same_support(a::SupportInspection, b::SupportInspection) =
        same_stage(a.preparation, b.preparation) &&
        same_stage(a.indexing, b.indexing) &&
        a.prepared_input == b.prepared_input &&
        diagnostic_fields(a.diagnostics) == diagnostic_fields(b.diagnostics) &&
        file_fields(a.included_files) == file_fields(b.included_files) &&
        length(a.selections) == length(b.selections) &&
        all(same_selection(x, y) for (x, y) in zip(a.selections, b.selections))

    mktempdir() do dir
        write(joinpath(dir, "part.jl"), "part = identity(3)\n")
        mainfile = joinpath(dir, "main.jl")
        source = """
        a = identity(1)
        include("part.jl")
        b = @attr hot identity(2)
        g(x) = x
        """
        write(mainfile, source)
        input = Meta.parseall(source; filename = mainfile)
        original = deepcopy(input)
        identitypc = PC(:call_function; pattern = :identity)
        guardedpc = identitypc & RuntimeIf(:allowed)
        bad = @PointcutXPath("//*[")
        selectors = [identitypc, bad, guardedpc, PC(:execution_function)]

        full = inspect_support(input, selectors; dir)
        @test same_support(full, inspect_support(input, selectors; dir, detail = :full))
        compact = inspect_support(input, selectors; dir, detail = :compact)
        @test compact isa CompactSupportInspection
        @test input == original
        @test compact.preparation.status == compact.indexing.status == :success
        @test compact.prepared_input == full.prepared_input
        @test file_fields(compact.included_files) == file_fields(full.included_files)
        @test length(compact.included_files) == 1
        @test file_fields(included_files(compact)) == file_fields(full.included_files)
        @test included_files(compact) !== compact.included_files
        @test diagnostic_fields(compact.diagnostics) == diagnostic_fields(full.diagnostics)
        @test compact.selections isa Vector{CompactSupportSelection}
        @test length(compact.selections) == length(selectors)
        for (i, (c, f)) in enumerate(zip(compact.selections, full.selections))
            @test c.selector_index == i
            @test same_stage(c.stage, f.stage)
            if f.result === nothing
                @test c.occurrences === nothing && c.guarded === nothing
            else
                @test occurrence_fields.(c.occurrences) ==
                      occurrence_fields.(f.result.occurrences)
                @test c.guarded == f.result.guarded
            end
        end
        @test length(compact.selections[1].occurrences) == 3
        @test isempty(compact.selections[1].guarded)
        @test compact.selections[2].stage.failure.stage == :selection
        @test !isempty(compact.selections[3].guarded)
        @test compact.selections[3].guarded ==
              [o.id for o in compact.selections[3].occurrences]
        hot = only(
            o for o in compact.selections[1].occurrences if !isempty(o.location.attributes)
        )
        @test hot.location.attributes == [:hot]
        # An occurrence selected by two selectors shares no mutable attributes.
        hot3 = only(o for o in compact.selections[3].occurrences if o.id == hot.id)
        @test hot3.location.attributes !== hot.location.attributes

        # Extraction builds independent results equal to the full ones.
        for i in (1, 3, 4)
            extracted = SelectionResult(compact, i)
            @test same_result(extracted, full.selections[i].result)
            @test extracted.selection_input !== compact.prepared_input
        end
        first_result = SelectionResult(compact, 1)
        second_result = SelectionResult(compact, 1)
        push!(first_result.selection_input.args, :changed)
        push!(first_result.occurrences[1].location.attributes, :changed)
        push!(first_result.occurrences[3].location.attributes, :changed)
        push!(
            first_result.diagnostics,
            WeaveDiagnostic(
                :unsupported,
                nothing,
                0,
                0,
                Symbol[],
                JoinPointLocation[],
                "x",
                nothing
            )
        )
        empty!(first_result.guarded)
        empty!(first_result.included_files)
        @test compact.prepared_input == full.prepared_input
        @test hot.location.attributes == [:hot]
        @test same_result(second_result, full.selections[1].result)
        @test same_result(SelectionResult(compact, 1), full.selections[1].result)
        @test_throws ArgumentError SelectionResult(compact, 2)
        @test_throws BoundsError SelectionResult(compact, 0)
        @test_throws BoundsError SelectionResult(compact, 5)

        converted = SupportInspection(compact)
        @test same_support(converted, full)
        @test converted.prepared_input !== compact.prepared_input
        @test converted.selections[1].result.selection_input !==
              converted.selections[3].result.selection_input
        @test report_data(compact) == report_data(full)
        @test report_json(compact) == report_json(full)
        @test report_data(converted) == report_data(full)

        # Preparation failures keep the files read before the failure.
        failing = Meta.parseall(
            "include(\"part.jl\")\ninclude(\"missing.jl\")\n";
            filename = mainfile
        )
        failed_full = inspect_support(failing, selectors; dir)
        failed = inspect_support(failing, selectors; dir, detail = :compact)
        @test failed.preparation.status == :error
        @test failed.indexing.status == :not_run
        @test failed.prepared_input === nothing
        @test file_fields(failed.included_files) == file_fields(failed_full.included_files)
        @test length(failed.included_files) == 1
        @test all(failed.selections) do s
            s.stage.status == :not_run && s.occurrences === nothing && s.guarded === nothing
        end
        @test same_support(SupportInspection(failed), failed_full)
        @test report_data(failed) == report_data(failed_full)
        @test_throws ArgumentError SelectionResult(failed, 1)
    end

    # Indexing failures keep the prepared input; strict=false keeps diagnostics.
    malformed = Expr(:block, Expr(:function, :unsupported, Expr(:block)), :(identity(1)))
    good = PC(:call_function; pattern = :identity)
    strict = inspect_support(malformed, [good]; strict = true, detail = :compact)
    strict_full = inspect_support(malformed, [good]; strict = true)
    @test strict.indexing.status == :error
    @test strict.prepared_input == strict_full.prepared_input
    @test only(strict.selections).stage.status == :not_run
    @test same_support(SupportInspection(strict), strict_full)
    tolerant = inspect_support(malformed, [good]; detail = :compact)
    @test only(tolerant.diagnostics).kind == :unsupported
    @test length(only(tolerant.selections).occurrences) == 1
    @test diagnostic_fields(SelectionResult(tolerant, 1).diagnostics) ==
          diagnostic_fields(tolerant.diagnostics)
    @test same_support(SupportInspection(tolerant), inspect_support(malformed, [good]))

    # Zero-index reads, empty selector lists and argument errors.
    zero_r = PC(:reference_array; index_count = 0)
    body = :(r[]; identity(r))
    zero_compact = inspect_support(body, [zero_r, good]; detail = :compact)
    @test same_support(
        SupportInspection(zero_compact),
        inspect_support(body, [zero_r, good])
    )
    @test length(zero_compact.selections[1].occurrences) == 1
    empty_compact = inspect_support(body, AspectWeaver.Pointcut[]; detail = :compact)
    @test isempty(empty_compact.selections)
    @test_throws ArgumentError inspect_support(body, [good]; detail = :summary)
    @test_throws ArgumentError inspect_support(body, [good, 1]; detail = :compact)

    # Constructed without the files list, the compact result lists none.
    stage = InspectionStage(:success, nothing)
    built = CompactSupportInspection(
        stage,
        stage,
        :(f()),
        WeaveDiagnostic[],
        CompactSupportSelection[]
    )
    @test built.included_files == IncludedFile[]
end

@testset "Count support inspection reports counts and diagnostics" begin
    @test :CountSupportInspection in names(AspectWeaver)
    @test :CountSupportSelection in names(AspectWeaver)
    file_fields(files) = [(f.path, f.from, f.line, f.mode) for f in files]
    diagnostic_fields(records) = [
        (r.kind, r.message, r.selected_count, [l.position for l in r.locations]) for
        r in records
    ]
    failure_fields(f) =
        isnothing(f) ? nothing :
        (
            f.stage,
            f.selector_index,
            f.exception_type,
            f.message,
            isnothing(f.location) ? nothing :
            (f.location.position, f.location.file, f.location.line)
        )
    stage_fields(s) = (s.status, failure_fields(s.failure))
    # The counts that a full report gives, selection by selection.
    function same_counts(counts, full)
        @test counts isa CountSupportInspection
        @test stage_fields(counts.preparation) == stage_fields(full.preparation)
        @test stage_fields(counts.indexing) == stage_fields(full.indexing)
        @test diagnostic_fields(counts.diagnostics) == diagnostic_fields(full.diagnostics)
        @test file_fields(counts.included_files) == file_fields(full.included_files)
        @test counts.selections isa Vector{CountSupportSelection}
        @test length(counts.selections) == length(full.selections)
        for (i, (c, f)) in enumerate(zip(counts.selections, full.selections))
            @test c.selector_index == i
            @test stage_fields(c.stage) == stage_fields(f.stage)
            if f.result === nothing
                @test c.occurrence_count === nothing && c.guarded_count === nothing
            else
                @test c.occurrence_count == length(f.result.occurrences)
                @test c.guarded_count == length(f.result.guarded)
            end
        end
    end

    mktempdir() do dir
        write(joinpath(dir, "part.jl"), "part = identity(3)\n")
        mainfile = joinpath(dir, "main.jl")
        source = """
        a = identity(1)
        include("part.jl")
        b = @attr hot identity(2)
        g(x) = x
        """
        write(mainfile, source)
        input = Meta.parseall(source; filename = mainfile)
        original = deepcopy(input)
        identitypc = PC(:call_function; pattern = :identity)
        guardedpc = identitypc & RuntimeIf(:allowed)
        bad = @PointcutXPath("//*[")
        selectors = [identitypc, bad, guardedpc, PC(:execution_function), identitypc]

        full = inspect_support(input, selectors; dir)
        counts = inspect_support(input, selectors; dir, detail = :counts)
        @test input == original
        same_counts(counts, full)
        @test [s.occurrence_count for s in counts.selections] == [3, nothing, 3, 1, 3]
        @test [s.guarded_count for s in counts.selections] == [0, nothing, 3, 0, 0]
        @test counts.selections[2].stage.failure.stage == :selection
        @test length(counts.included_files) == 1
        @test file_fields(included_files(counts)) == file_fields(full.included_files)
        @test included_files(counts) !== counts.included_files
        # The counts form keeps no AST and no occurrences.
        @test !hasfield(CountSupportInspection, :prepared_input)
        @test !hasfield(CountSupportSelection, :occurrences)

        failing = Meta.parseall(
            "include(\"part.jl\")\ninclude(\"missing.jl\")\n";
            filename = mainfile
        )
        failed_full = inspect_support(failing, selectors; dir)
        failed = inspect_support(failing, selectors; dir, detail = :counts)
        same_counts(failed, failed_full)
        @test failed.preparation.status == :error
        @test failed.indexing.status == :not_run
        @test length(failed.included_files) == 1
    end

    # Indexing failures and diagnostics with their locations.
    malformed = Expr(:block, Expr(:function, :unsupported, Expr(:block)), :(identity(1)))
    good = PC(:call_function; pattern = :identity)
    bad = @PointcutXPath("//*[")
    strict = inspect_support(malformed, [good]; strict = true, detail = :counts)
    same_counts(strict, inspect_support(malformed, [good]; strict = true))
    @test strict.indexing.status == :error
    @test only(strict.selections).stage.status == :not_run
    tolerant = inspect_support(malformed, [good]; detail = :counts)
    same_counts(tolerant, inspect_support(malformed, [good]))
    @test only(tolerant.diagnostics).kind == :unsupported
    @test !isempty(only(tolerant.diagnostics).locations)
    @test only(tolerant.selections).occurrence_count == 1

    # Zero-index reads, operations, empty selector lists and argument errors.
    zero_r = PC(:reference_array; index_count = 0)
    body = :(r[]; identity(r); a && b)
    ops = PC(:short_circuit)
    selectors = [zero_r, good, ops]
    same_counts(
        inspect_support(body, selectors; detail = :counts),
        inspect_support(body, selectors)
    )
    @test isempty(
        inspect_support(body, AspectWeaver.Pointcut[]; detail = :counts).selections
    )
    @test_throws ArgumentError inspect_support(body, [good, 1]; detail = :counts)
    message = try
        inspect_support(body, [good]; detail = :summary)
    catch err
        sprint(showerror, err)
    end
    @test occursin(":counts", message)

    # Source strings take the same detail.
    source = "a = identity(1)\nb = identity(2)\nidentity(a + b)\n"
    report =
        inspect_support_source(source, [good, bad]; filename = "s.jl", detail = :counts)
    @test report isa SourceSupportInspection{CountSupportInspection}
    @test report.parsing.status == :success
    same_counts(
        report.support,
        inspect_support(Meta.parseall(source; filename = "s.jl"), [good, bad])
    )
    @test report.support.selections[1].occurrence_count == 3
    @test included_files(report) == IncludedFile[]
    unfinished = inspect_support_source("function f(", [good]; detail = :counts)
    @test unfinished isa SourceSupportInspection{CountSupportInspection}
    @test unfinished.incomplete
    @test unfinished.parsing.failure.stage == :parsing
    @test unfinished.support.preparation.status == :not_run
    @test unfinished.support.indexing.status == :not_run
    @test isempty(unfinished.support.diagnostics)
    @test only(unfinished.support.selections).stage.status == :not_run
    @test only(unfinished.support.selections).occurrence_count === nothing
    @test only(unfinished.support.selections).guarded_count === nothing
    @test_throws ArgumentError inspect_support_source("x", [good, 1]; detail = :counts)

    # Constructed without the files list, the counts result lists none.
    stage = InspectionStage(:success, nothing)
    built = CountSupportInspection(stage, stage, WeaveDiagnostic[], CountSupportSelection[])
    @test built.included_files == IncludedFile[]
end

@testset "Outer constraints of a @threads comprehension" begin
    accepted = try
        macroexpand(@__MODULE__, :(Threads.@threads [i for i = 1:2]))
        true
    catch
        false
    end
    if !accepted
        @test_skip accepted
    else
        before = @AdviceBefore(jp -> :(() -> nothing))
        for comp in (
            :([identity(i) for i = 1:4]),
            :(Int[identity(i) for i = 1:4]),
            :([identity(i) for i = 1:4 if isodd(i)]),
            :([identity(i + j) for i = 1:2 for j = 1:2])
        )
            input = Expr(:block, :(Threads.@threads :greedy $comp))
            result = select_joinpoints(input, PC(:generator))
            constraints = outer_constraints(result)
            # The generator inside the outer generator of a multi-for is the body.
            @test 1 <= length(constraints) <= length(result.occurrences)
            for c in constraints
                @test c.outer === Symbol("@threads")
                @test c.required in (:generator, :flatten)
                @test c.transformation === :wrap
                @test !c.supported
                @test c.remedy isa String && !isempty(c.remedy)
                err = try
                    weave(deepcopy(input), [Aspect(PC(:generator), before)])
                    nothing
                catch err
                    err
                end
                @test err isa ArgumentError && err.msg == c.message
            end
            # Expressions inside the body have no constraint.
            inner = select_joinpoints(input, @PointcutCallFunction(:identity))
            @test isempty(outer_constraints(inner))
        end
    end
end
@testset "Outer constraints in selection results" begin
    W = AspectWeaver.Weaving
    before = @AdviceBefore(jp -> :(() -> nothing))
    weave_error(body, aspects; kwargs...) =
        try
            weave(body, aspects; kwargs...)
            nothing
        catch err
            err
        end
    loop = :(Base.@simd for i in eachindex(A)
        A[i] = f(i)
    end)
    cases = (
        (Symbol("@view"), :ref, :(Base.@view A[1:2]), @PointcutReference(:A)),
        (Symbol("@simd"), :for, loop, @PointcutFor()),
        (Symbol("@threads"), :for, :(Threads.@threads :static for i = 1:3
            A[i] = i
        end), @PointcutFor()),
        (
            Symbol("@kwdef"),
            :struct,
            :(Base.@kwdef struct OuterConstraintKw
                a::Int = 1
            end),
            @PointcutStruct(:OuterConstraintKw)
        )
    )
    for (outer, head, body, pc) in cases
        input = Expr(:block, body)
        result = select_joinpoints(input, pc)
        constraints = outer_constraints(result)
        @test constraints isa Vector{OuterConstraint}
        @test length(constraints) == 1
        c = only(constraints)
        occurrence = only(result.occurrences)
        @test c.occurrence_id == occurrence.id
        @test c.position == occurrence.location.position
        @test c.outer === outer
        @test c.required === head
        @test c.transformation === :wrap
        @test !c.supported
        @test c.remedy isa String && !isempty(c.remedy)
        # weave and CFlow entries refuse the position with the same message.
        err = weave_error(input, [Aspect(pc, before)])
        @test err isa ArgumentError && err.msg == c.message
        err = weave_error(input, [Aspect(pc, before)]; strict = false)
        @test err isa ArgumentError && err.msg == c.message
        entry = Aspect(@PointcutCallFunction(:missing) & CFlow(pc), before)
        err = weave_error(input, [entry]; call_scope = :complete)
        @test err isa ArgumentError && err.msg == c.message
        # The same result from the two-argument form and a context.
        @test outer_constraints(result.selection_input, result.occurrences) == constraints
        context = prepare_inspection_context(input)
        @test outer_constraints(select_joinpoints(context, pc)) == constraints
        # preview: an aspect without Advice leaves the position in place.
        preview = preview_weave(input, [Aspect(pc, AspectWeaver.Advices())])
        selection = only(preview.selections)
        @test outer_constraints(preview.selection_input, selection.occurrences) ==
              constraints
        @test only(preview.plans).status === :skipped_inactive
    end

    # Selections inside the argument and outside any macro have no constraint.
    inner = select_joinpoints(Expr(:block, loop), @PointcutCallFunction(:f))
    @test length(inner.occurrences) == 1
    @test isempty(outer_constraints(inner))
    @test isempty(outer_constraints(select_joinpoints(:(identity(1)), PC(:call_function))))
    @test isempty(outer_constraints(:(f()), JoinPointOccurrence[]))
    # Only the constrained occurrences are listed, in occurrence order.
    two = Expr(:block, :(A[1]), :(Base.@view A[1:2]))
    refs = select_joinpoints(two, @PointcutReference(:A))
    @test length(refs.occurrences) == 2
    @test only(outer_constraints(refs)).occurrence_id == refs.occurrences[2].id

    # An unexpanded @. argument and an inner fused broadcast are refused as weave does.
    broadcast_cases = (
        (Symbol("@."), :call, :(@. y = f(x) + 1), @PointcutCallFunction(:f)),
        (Symbol("@."), :ref, :(@. y = A[1] + 1), @PointcutReference(:A)),
        (:broadcast, :., :(y .= f.(x) .+ 1), @PointcutCallFunction(:f)),
        (:broadcast, :., :(y = sin.(x) .+ 1), @PointcutCallFunction(:sin)),
        (:broadcast, :call, :(y = sin.(x .+ 1)), @PointcutCallFunction(:+))
    )
    for (outer, head, body, pc) in broadcast_cases
        input = Expr(:block, body)
        result = select_joinpoints(input, pc)
        c = only(outer_constraints(result))
        @test c.occurrence_id == only(result.occurrences).id
        @test c.position == only(result.occurrences).location.position
        @test c.outer === outer
        @test c.required === head
        @test c.transformation === :wrap
        @test !c.supported
        @test c.remedy isa String && !isempty(c.remedy)
        @test occursin(c.remedy, c.message)
        err = weave_error(input, [Aspect(pc, before)])
        @test err isa ArgumentError && err.msg == c.message
        err = weave_error(input, [Aspect(pc, before)]; strict = false)
        @test err isa ArgumentError && err.msg == c.message
        entry = Aspect(@PointcutCallFunction(:missing) & CFlow(pc), before)
        err = weave_error(input, [entry]; call_scope = :complete)
        @test err isa ArgumentError && err.msg == c.message
        preview = preview_weave(input, [Aspect(pc, AspectWeaver.Advices())])
        @test outer_constraints(
            preview.selection_input,
            only(preview.selections).occurrences
        ) == [c]
    end
    # The outermost broadcast and an expanded @. argument have no constraint.
    outermost = select_joinpoints(:(y = sin.(x) .+ 1), @PointcutCallFunction(:+))
    @test !isempty(outermost.occurrences)
    @test isempty(outer_constraints(outermost))
    expanded = select_joinpoints(
        Expr(:block, :(@. y = f(x) + 1)),
        @PointcutCallFunction(:+);
        expand_dot_macro = true
    )
    @test isempty(filter(c -> c.outer === Symbol("@."), outer_constraints(expanded)))
    # A supported shaped position inside an @. argument is refused as an @. argument.
    nested = Expr(:block, :(@. y = Int[i for i = 1:3] + 1))
    nested_result = select_joinpoints(nested, @PointcutGenerator())
    nested_constraint = only(outer_constraints(nested_result))
    @test nested_constraint.outer === Symbol("@.")
    err = weave_error(nested, [Aspect(@PointcutGenerator(), before)])
    @test err isa ArgumentError && err.msg == nested_constraint.message

    # The generator directly inside a multi-for generator.
    multi = :([i + j for i = 1:2 for j = 1:2])
    gens = select_joinpoints(multi, @PointcutGenerator())
    @test length(gens.occurrences) == 2
    flat = only(outer_constraints(gens))
    @test flat.outer === :flatten
    @test flat.required === :generator
    @test flat.supported == W.REWRITES_MULTI_FOR_GENERATORS
    gen_pc = @PointcutGenerator()
    err = weave_error(multi, [Aspect(gen_pc, before)])
    if flat.supported
        @test flat.transformation === :flatten_call
        @test flat.message === nothing && flat.remedy === nothing
        @test err === nothing
        preview = preview_weave(multi, [Aspect(gen_pc, before)])
        @test all(p -> p.status === :planned, preview.plans)
        @test outer_constraints(
            preview.selection_input,
            only(preview.selections).occurrences
        ) == [flat]
    else
        @test flat.transformation === :wrap
        @test err isa ArgumentError && err.msg == flat.message
    end

    # A typed comprehension's generator follows the running Julia's lowering order.
    typed = :(Int[i for i = 1:3])
    typed_gens = select_joinpoints(typed, @PointcutGenerator())
    order = W.TYPED_COMPREHENSION_ORDER[1]
    typed_constraints = outer_constraints(typed_gens)
    if order === :type_first
        @test isempty(typed_constraints)
    else
        t = only(typed_constraints)
        @test t.outer === :typed_comprehension && t.required === :generator
        @test t.supported == (order === :iterator_first)
        @test t.transformation === (t.supported ? :collect_typed : :wrap)
        err = weave_error(typed, [Aspect(@PointcutGenerator(), before)])
        @test t.supported ? err === nothing : err isa ArgumentError && err.msg == t.message
    end

    # Compact and full support inspections.
    view = Expr(:block, :(Base.@view A[1:2]))
    selectors = [@PointcutReference(:A), @PointcutXPath("//*["), PC(:call_function)]
    compact = inspect_support(view, selectors; detail = :compact)
    expected = outer_constraints(select_joinpoints(view, selectors[1]))
    @test outer_constraints(compact, 1) == expected
    @test outer_constraints(SelectionResult(compact, 1)) == expected
    @test outer_constraints(inspect_support(view, selectors).selections[1].result) ==
          expected
    @test_throws ArgumentError outer_constraints(compact, 2)
    @test_throws BoundsError outer_constraints(compact, 4)
    # Reading constraints does not change the result.
    saved = deepcopy(compact.prepared_input)
    outer_constraints(compact, 3)
    @test compact.prepared_input == saved
end

@testset "Support inspection of source strings reports a parsing stage" begin
    @test :SourceSupportInspection in names(AspectWeaver)
    @test :inspect_support_source in names(AspectWeaver)
    good = PC(:call_function; pattern = :identity)
    bad = @PointcutXPath("//*[")
    not_run(stage) = stage.status == :not_run && stage.failure === nothing
    function parse_failed(report, n)
        @test report.parsing.status == :error
        @test report.parsing.failure.stage == :parsing
        @test report.parsing.failure.selector_index === nothing
        @test report.parsing.failure.exception_type <: Exception
        @test !isempty(report.parsing.failure.message)
        @test not_run(report.support.preparation)
        @test not_run(report.support.indexing)
        @test report.support.prepared_input === nothing
        @test isempty(report.support.diagnostics)
        @test isempty(included_files(report))
        @test length(report.support.selections) == n
        @test all(s -> not_run(s.stage), report.support.selections)
    end

    # Several valid expressions: the stages and results of `inspect_support`.
    source = "a = identity(1)\nb = identity(2)\nidentity(a + b)\n"
    report = inspect_support_source(source, [good, bad]; filename = "several.jl")
    @test report isa SourceSupportInspection{SupportInspection}
    @test report.parsing == InspectionStage(:success, nothing)
    @test !report.incomplete
    direct = inspect_support(Meta.parseall(source; filename = "several.jl"), [good, bad])
    @test report.support.prepared_input == direct.prepared_input
    @test report.support.preparation.status == :success
    @test report.support.indexing.status == :success
    first_result = report.support.selections[1].result
    @test length(first_result.occurrences) == 3
    @test getproperty.(getproperty.(first_result.occurrences, :location), :line) ==
          [1, 2, 3]
    @test all(o -> o.location.file == "several.jl", first_result.occurrences)
    @test report.support.selections[2].stage.status == :error
    @test report.support.selections[2].result === nothing

    compact = inspect_support_source(source, [good]; detail = :compact)
    @test compact isa SourceSupportInspection{CompactSupportInspection}
    @test compact.parsing.status == :success
    @test length(only(compact.support.selections).occurrences) == 3
    @test all(o -> o.location.file == "none", only(compact.support.selections).occurrences)

    # An unfinished buffer is a parse failure that is marked incomplete.
    unfinished = inspect_support_source("function f(", [good, bad]; filename = "buffer.jl")
    parse_failed(unfinished, 2)
    @test unfinished.incomplete
    @test all(s -> s.result === nothing, unfinished.support.selections)
    @test unfinished.parsing.failure.location.file == "buffer.jl"
    @test unfinished.parsing.failure.location.line == 1
    compact_unfinished = inspect_support_source("function f(", [good]; detail = :compact)
    @test compact_unfinished isa SourceSupportInspection{CompactSupportInspection}
    parse_failed(compact_unfinished, 1)
    @test compact_unfinished.incomplete
    @test only(compact_unfinished.support.selections).occurrences === nothing
    @test only(compact_unfinished.support.selections).guarded === nothing

    # A syntax error after a valid leading expression fails the whole source.
    broken = inspect_support_source("identity(1)\ny = )\n", [good]; filename = "broken.jl")
    parse_failed(broken, 1)
    @test !broken.incomplete
    @test only(broken.support.selections).result === nothing
    @test broken.parsing.failure.location.file == "broken.jl"
    @test broken.parsing.failure.location.line == 2
    @test inspect_support_source("x = 1\n\"abc", [good]).incomplete

    # Empty and target-free sources are successful inspections with zero occurrences.
    for text in ("", "x = 1\n")
        empty = inspect_support_source(text, [good])
        @test empty.parsing.status == :success && !empty.incomplete
        @test empty.support.indexing.status == :success
        @test isempty(only(empty.support.selections).result.occurrences)
    end
    @test isempty(inspect_support_source("", AspectWeaver.Pointcut[]).support.selections)

    # Unicode in the source and in the file name keeps file and line positions.
    unicode = inspect_support_source(
        "α = \"é\"\n# コメント\nidentity(α)\n",
        [good];
        filename = "ソース/変換.jl"
    )
    @test unicode.parsing.status == :success
    occurrence = only(only(unicode.support.selections).result.occurrences)
    @test occurrence.location.file == "ソース/変換.jl"
    @test occurrence.location.line == 3
    unicode_error = inspect_support_source("α = 1\nβ = )", [good]; filename = "誤り.jl")
    @test unicode_error.parsing.failure.location.file == "誤り.jl"
    @test unicode_error.parsing.failure.location.line == 2

    # Parsing succeeds; later stages report as `inspect_support` does.
    unsupported_source = "macro m end\nidentity(1)\n"
    tolerant = inspect_support_source(unsupported_source, [good])
    @test tolerant.parsing.status == :success
    @test tolerant.support.indexing.status == :success
    @test any(d -> d.kind == :unsupported, tolerant.support.diagnostics)
    @test length(only(tolerant.support.selections).result.occurrences) == 1
    strict = inspect_support_source(unsupported_source, [good]; strict = true)
    @test strict.parsing.status == :success
    @test strict.support.indexing.status == :error
    mktempdir() do dir
        write(joinpath(dir, "part.jl"), "identity(2)\n")
        included = inspect_support_source("include(\"part.jl\")\n", [good]; dir)
        @test included.parsing.status == :success
        @test length(included_files(included)) == 1
        @test length(only(included.support.selections).result.occurrences) == 1
        missing = inspect_support_source("include(\"missing.jl\")\n", [good]; dir)
        @test missing.parsing.status == :success
        @test missing.support.preparation.status == :error
        @test not_run(missing.support.indexing)
    end
    dotted = inspect_support_source("@. y = identity(x)\n", [good]; expand_dot_macro = true)
    @test dotted.parsing.status == :success
    @test dotted.support.preparation.status == :success

    # Malformed arguments are rejected before parsing, also for unparsable source.
    @test_throws ArgumentError inspect_support_source("identity(1)", [good, 1])
    @test_throws ArgumentError inspect_support_source("function f(", [good, 1])
    @test_throws ArgumentError inspect_support_source("identity(1)", [good]; detail = :all)
    @test_throws ArgumentError inspect_support_source("function f(", [good]; detail = :all)

    # `inspect_support` on an Expr is unchanged.
    @test inspect_support(:(identity(1)), [good]) isa SupportInspection
end

@testset "Preview of an InspectionContext with an AspectBundle" begin
    input = Meta.parseall("identity(1)\nidentity(2)"; filename = "context-bundle.jl")
    order = Symbol[]
    first = Aspect(
        PC(:call_function; pattern = :identity),
        @AdviceBefore(jp -> (push!(order, :first); :(() -> nothing)))
    )
    second = Aspect(
        PC(:call_function; pattern = :identity),
        @AdviceAfter(jp -> (push!(order, :second); :(() -> nothing)))
    )
    bundle = AspectBundle(@__MODULE__; aspects = (first = first, second = second))
    names = [bundle.aspects.first.name, bundle.aspects.second.name]
    context = prepare_inspection_context(input; strict = false)
    cached = deepcopy(getfield(context, :_input))
    snapshot(; kwargs...) = inspect_aspects(
        bundle;
        config = AspConfig(strict = false),
        sym_prefix = :ctxbundle,
        kwargs...
    )

    # The result equals the context preview of the bundle's snapshot and the
    # Expr preview of the bundle, generators running in the same order.
    empty!(order)
    bundled = preview_weave(context, bundle; sym_prefix = :ctxbundle)
    bundled_order = copy(order)
    empty!(order)
    expected = preview_weave(context, snapshot())
    @test order == bundled_order
    empty!(order)
    direct = preview_weave(input, bundle; sym_prefix = :ctxbundle, strict = false)
    @test order == bundled_order
    @test bundled isa WeavePreview
    @test inspection_canon(bundled.after, input) == inspection_canon(expected.after, input)
    @test inspection_canon(bundled.after, input) == inspection_canon(direct.after, input)
    @test bundled.summary == expected.summary
    @test getproperty.(bundled.selections, :registration_index) == [1, 2]
    @test getfield(context, :_input) == cached

    # Precedence orders the bundle's aspects as in its snapshot.
    precedence = [names[2] => names[1]]
    ordered = preview_weave(context, bundle; sym_prefix = :ctxbundle, precedence)
    @test inspection_canon(ordered.after, input) ==
          inspection_canon(preview_weave(context, snapshot(; precedence)).after, input)
    @test inspection_canon(ordered.after, input) != inspection_canon(bundled.after, input)

    # Detail levels, diagnostics and call_scope pass through.
    for detail in (:generated, :summary)
        light = preview_weave(context, bundle; sym_prefix = :ctxbundle, detail)
        @test light.summary.applied_count == bundled.summary.applied_count
        @test isnothing(light.before)
    end
    records = WeaveDiagnostic[]
    preview_weave(context, bundle; diagnostics = records, call_scope = :complete)
    @test !isempty(records)
    empty!(order)
    @test_throws ArgumentError preview_weave(context, bundle; detail = :none)
    @test isempty(order)

    # The configuration must agree with the context.
    @test_throws ArgumentError preview_weave(
        context,
        bundle;
        config = AspConfig(strict = true)
    )
    @test try_preview_weave(context, bundle; config = AspConfig(strict = true)).stage ===
          :input
    @test_throws MethodError preview_weave(context, bundle; dir = pwd())

    # Bundle introductions apply by default; an explicit keyword replaces them.
    intro_calls = Ref(0)
    intro = Introduction(
        PC(:struct; pattern = :Widget),
        _ -> (intro_calls[] += 1; :(payload(x::Widget) = identity(x.value)))
    )
    widget = Meta.parseall("struct Widget\n    value::Int\nend\nidentity(3)")
    introduced =
        AspectBundle(@__MODULE__; aspects = (first = first,), introductions = [intro])
    widget_context = prepare_inspection_context(widget)
    with_intro = preview_weave(widget_context, introduced; sym_prefix = :ctxbundle)
    @test intro_calls[] == 1
    @test length(with_intro.introduction_constructors) == length(
        preview_weave(widget, introduced; sym_prefix = :ctxbundle).introduction_constructors
    )
    @test intro_calls[] == 2
    without = preview_weave(
        widget_context,
        introduced;
        sym_prefix = :ctxbundle,
        introductions = Introduction[]
    )
    @test intro_calls[] == 2
    @test isempty(without.introduction_constructors)
    @test without.summary.applied_count == 1

    # Failures report the same stage as the snapshot entry point.
    broken = Aspect(
        PC(:call_function; pattern = :identity),
        @AdviceBefore(jp -> error("context bundle failure"))
    )
    failing = AspectBundle(@__MODULE__; aspects = (broken = broken,))
    failure = try_preview_weave(context, failing)
    @test failure isa PreviewFailure
    @test failure.stage === try_preview_weave(
        context,
        inspect_aspects(failing; config = AspConfig(strict = false))
    ).stage
end

@testset "Relative include directories agree with inspection contexts" begin
    mktempdir() do dir
        child = joinpath(dir, "child.jl")
        write(child, "identity(1)\n")
        cd(dir) do
            source = :(include("child.jl"))
            for condition in (InSourceFile(child), AtSource(child; first_line = 1))
                pc = PC(:call_function; pattern = :identity) & condition
                @test length(select_joinpoints(source, pc; dir = ".").occurrences) == 1
                context = prepare_inspection_context(source; dir = ".")
                @test length(select_joinpoints(context, pc).occurrences) == 1
                advice = Aspect(pc, @AdviceRewrite((_, _) -> Expr(:block, 42)))
                @test Core.eval(Module(), weave(source, [advice]; dir = ".")) == 42
            end
        end
    end
end

@testset "Named XML batches preserve selection order and error isolation" begin
    W = AspectWeaver.Weaving
    names = [:alpha, :beta, Symbol("a'b\"c"), Symbol("")]
    source = Expr(
        :toplevel,
        [Expr(:call, name, i) for (i, name) in enumerate(names)]...,
        :(alpha(2) |> beta)
    )
    selectors = Pointcut[PC(:call_function; pattern = name) for name in names]
    append!(
        selectors,
        [
            selectors[1] | selectors[2],
            Except(selectors[1], selectors[2]),
            selectors[1] & Within(PC(:execution_function; pattern = :missing))
        ]
    )
    index = W.structure_index(source)
    queries = Dict{Any, Vector{W.EzXML.Node}}()
    W.share_named_selections!(index, queries, selectors)
    for pc in selectors
        ordinary = W.selected_nodes!(index, pc, Dict{Any, Vector{W.EzXML.Node}}())
        @test getproperty.(W.selected_nodes!(index, pc, queries), :ptr) ==
              getproperty.(ordinary, :ptr)
    end
    bad = PC(:call_function; pattern = Symbol(Char(1)))
    mixed = Pointcut[
        selectors[1],
        bad,
        PC(:xpath; xpath = "//call["),
        selectors[2],
        selectors[1]
    ]
    for detail in (:full, :compact, :counts)
        together = inspect_support(source, mixed; detail)
        @test getproperty.(getproperty.(together.selections, :stage), :status) ==
              [:success, :error, :error, :success, :success]
        for i in (1, 4, 5)
            single = inspect_support(source, [mixed[i]]; detail)
            if detail === :counts
                @test together.selections[i].occurrence_count ==
                      single.selections[1].occurrence_count
            else
                combined =
                    detail === :full ? together.selections[i].result :
                    SelectionResult(together, i)
                onlyone =
                    detail === :full ? single.selections[1].result :
                    SelectionResult(single, 1)
                @test getproperty.(combined.occurrences, :path) ==
                      getproperty.(onlyone.occurrences, :path)
            end
        end
    end
end

@testset "Full preview shares occurrence construction without sharing mutable attributes" begin
    input = Meta.parseall(
        "target(x) = x\n@attr hot function entry()\n @attr hot target(1)\nend\n@attr hot target(2)\ntarget(3)\nentry()\n";
        filename = "shared-preview.jl"
    )
    pc = PC(:call_function; pattern = :target)
    entry = PC(:execution_function; pattern = :entry)
    before = @AdviceBefore(_ -> :(() -> nothing))
    aspects = [
        Aspect(pc, before),
        Aspect(pc & Tagged(:hot), before),
        Aspect(pc, before),
        Aspect(pc & CFlow(entry), before),
        Aspect(pc & CFlowBelow(entry), before),
        Aspect(entry, before)
    ]
    context = prepare_inspection_context(input)
    options = (; sym_prefix = :shared_preview, call_scope = :complete)
    preview = preview_weave(context, aspects; options...)
    key(o) = (
        o.id,
        o.path,
        o.kind,
        o.expression_type,
        o.location.position,
        o.location.file,
        o.location.line,
        copy(o.location.attributes)
    )
    for selection in preview.selections
        expected =
            select_joinpoints(context, aspects[selection.registration_index].pointcut)
        @test key.(selection.occurrences) == key.(expected.occurrences)
        @test selection.guarded == expected.guarded
    end
    @test length(preview.cflow_entries) == 2
    @test key(preview.cflow_entries[1].entry) == key(preview.cflow_entries[2].entry)
    all_occurrences(p) = [
        [o for selection in p.selections for o in selection.occurrences];
        [entry.entry for entry in p.cflow_entries]
    ]
    occurrences = all_occurrences(preview)
    saved = key.(occurrences)
    @test length(unique(getproperty.(occurrences, :id))) < length(occurrences)
    for i in eachindex(occurrences)
        push!(occurrences[i].location.attributes, :mutated)
        @test all(j -> j == i || key(occurrences[j]) == saved[j], eachindex(occurrences))
        pop!(occurrences[i].location.attributes)
    end
    push!(occurrences[1].location.attributes, :changed_after_preview)
    repeated = preview_weave(context, aspects; options...)
    @test key.(all_occurrences(repeated)) == saved
    @test inspection_canon(preview.after, input) == inspection_canon(repeated.after, input)
    for detail in (:generated, :summary)
        light = preview_weave(context, aspects; detail, options...)
        @test light.selections === nothing
        @test light.cflow_entries === nothing
    end
    other = preview_weave(:(target(9)), [Aspect(pc, before)]; options...)
    @test length(only(other.selections).occurrences) == 1
    @test isempty(only(only(other.selections).occurrences).location.attributes)
end

@testset "Display paths keep one prefix for deep siblings" begin
    W = AspectWeaver.Weaving
    E = AspectWeaver.Weaving.EzXML
    function source(depth)
        ex = :(pair(target(1), target(2)))
        for _ = 1:depth
            ex = Expr(:call, :wrap, ex)
        end
        Expr(:toplevel, ex)
    end
    held(depth) = begin
        index = W.structure_index(source(depth))
        nodes = E.findall("//call[@name='target']", index.doc)
        cache = W.DisplayPaths(2)
        paths = [W.xml_display_path(node, cache) for node in nodes]
        @test paths == [W.xml_display_path(node) for node in nodes]
        @test paths == [W.xml_display_path(node, cache) for node in nodes]
        sum(ncodeunits, paths), sum(ncodeunits, values(cache.paths)), length(cache.paths)
    end
    for depth in (16, 128, 512)
        returned, retained, count = held(depth)
        @test count == 3
        @test retained <= 2returned
    end

    # Requesting a node, then its ancestor, then a sibling gives every path in full.
    tree = W.structure_index(:(a(b(c(1), d(2)), e(f(3)))))
    node(name) = only(E.findall("//call[@name='$name']", tree.doc))
    cache = W.DisplayPaths()
    for name in ("c", "b", "d", "f", "e", "a", "c")
        @test W.xml_display_path(node(name), cache) == W.xml_display_path(node(name))
    end
end

# Deliberately unprintable values prove validation never formats caller payloads.
struct CaseSuiteOpaque end
Base.show(::IO, ::CaseSuiteOpaque) = error("case payload show must not run")
Base.showerror(::IO, ::CaseSuiteOpaque) = error("case payload showerror must not run")
struct CaseSuiteFatalDSL <: AbstractString end
Base.String(::CaseSuiteFatalDSL) = throw(InterruptException())
const CaseSuiteExecuted = Ref(0)
case_suite_execute() = (CaseSuiteExecuted[] += 1; nothing)

@testset "Pointcut case suites: counts, order and safe results" begin
    dsl = "PC(:call_function; pattern=:identity)"
    case(name, source, count) = (; name, source, expected_count = count)
    cases = [
        case("same", "identity(1)", 1),
        case("same", "other(1)", 0),
        case("too many", "identity(1); identity(2)", 1),
        case("missing", "other(2)", 1)
    ]
    before = deepcopy(cases)
    report = check_pointcut_cases(dsl, cases)
    @test cases == before
    @test keys(report) ==
          (:passed, :completed, :pointcut_status, :status, :static_only, :cases)
    @test !report.passed && report.completed && report.static_only
    @test report.pointcut_status == "success" && report.status == "case_failure"
    @test getproperty.(report.cases, :case_index) == 1:4
    @test getproperty.(report.cases, :name) == getproperty.(cases, :name)
    @test getproperty.(report.cases, :actual_count) == [1, 0, 2, 0]
    @test getproperty.(report.cases, :passed) == [true, true, false, false]
    @test getproperty.(report.cases, :status) ==
          ["success", "success", "count_mismatch", "count_mismatch"]
    for row in report.cases
        @test keys(row) == (
            :case_index,
            :name,
            :filename,
            :expected_count,
            :actual_count,
            :guarded_count,
            :passed,
            :static_only,
            :status,
            :stages,
            :diagnostics_count
        )
        @test row.filename == "none" && row.guarded_count == 0 && row.static_only
        @test row.stages == (
            parsing = "success",
            preparation = "success",
            indexing = "success",
            selection = "success"
        )
        @test row.diagnostics_count == 0
    end
    safe(x) =
        x === nothing ||
        x isa Union{Bool, Int, String} ||
        (x isa NamedTuple && all(safe, values(x))) ||
        (x isa Vector && all(safe, x))
    @test safe(report)
    empty = check_pointcut_cases(dsl, [])
    @test empty.passed &&
          empty.completed &&
          empty.status == "success" &&
          isempty(empty.cases)
    for bad in (
        "case_suite_execute()",
        "begin case_suite_execute(); PC(:call_function) end",
        "Tagged(:hot)",
        "PC("
    )
        invalid = check_pointcut_cases(bad, cases)
        @test invalid == (
            passed = false,
            completed = false,
            pointcut_status = "error",
            status = "pointcut_parse_error",
            static_only = true,
            cases = NamedTuple[]
        )
        @test check_pointcut_cases(bad, []).status == "pointcut_parse_error"
        @test safe(invalid)
    end
    @test CaseSuiteExecuted[] == 0
    @test_throws InterruptException check_pointcut_cases(CaseSuiteFatalDSL(), [])
    unicode = check_pointcut_cases(
        SubString("_" * dsl, 2),
        [(
            name = SubString("_雪", 2),
            source = SubString("_identity(1)", 2),
            filename = SubString("_雪.jl", 2),
            expected_count = big(1)
        )]
    )
    @test unicode.passed
    @test only(unicode.cases).name === "雪"
    @test only(unicode.cases).filename === "雪.jl"
    @test only(unicode.cases).expected_count isa Int
end

@testset "Pointcut case suites: validate entire suite before preprocessing" begin
    dsl = "PC(:call_function)"
    valid =
        (name = "read", source = "include(\"missing-case-input.jl\")", expected_count = 0)
    opaque = CaseSuiteOpaque()
    error_text(f) =
        try
            f()
            nothing
        catch err
            @test err isa ArgumentError
            err.msg
        end
    for value in (
        -1,
        true,
        false,
        1.0,
        1//1,
        "1",
        nothing,
        opaque,
        big(typemax(Int))+1,
        typemax(UInt)
    )
        msg = error_text(
            () -> check_pointcut_cases(
                dsl,
                [valid, (name = "bad", source = "", expected_count = value)]
            )
        )
        @test msg ==
              "case expected_count must be a nonnegative Int-range integer other than Bool"
    end
    for bad in (
        opaque,
        (name = "x", source = ""),
        (source = "", expected_count = 0),
        (name = "x", expected_count = 0),
        (name = "x", source = "", expected_count = 0, extra = opaque)
    )
        @test_throws ArgumentError check_pointcut_cases("bad DSL", [valid, bad])
    end
    for bad in ("", opaque, nothing, :name)
        @test error_text(
            () ->
                check_pointcut_cases(dsl, [(name = bad, source = "", expected_count = 0)])
        ) == "case name must be a nonempty AbstractString"
    end
    for field in (:source, :filename)
        entry = merge(
            (name = "x", source = "", expected_count = 0),
            NamedTuple{(field,)}((opaque,))
        )
        @test error_text(() -> check_pointcut_cases(dsl, [entry])) ==
              "case $field must be an AbstractString"
    end
    for (kwargs, expected) in (
        ((; dir = opaque), "dir must be an AbstractString"),
        ((; strict = opaque), "strict must be a Bool"),
        ((; strict = 1), "strict must be a Bool"),
        ((; expand_dot_macro = opaque), "expand_dot_macro must be a Bool")
    )
        @test error_text(() -> check_pointcut_cases(dsl, [valid]; kwargs...)) == expected
    end
end

@testset "Pointcut case suites: stages, preprocessing and static guards" begin
    dsl = "PC(:call_function; pattern=:identity)"
    case(source, count = 0) = (name = "case", source = source, expected_count = count)
    mixed = check_pointcut_cases(
        dsl,
        [
            case("function f("),
            case("x = )"),
            case("include(\"missing-case-suite.jl\")"),
            case("macro m end; identity(1)"),
            case("identity(1)", 1),
            case("", 0)
        ]
    )
    @test mixed.completed && !mixed.passed
    @test getproperty.(mixed.cases, :case_index) == 1:6
    @test [r.stages.parsing for r in mixed.cases] == ["error", "error", "success", "success", "success", "success"]
    @test mixed.cases[1].diagnostics_count === nothing
    @test mixed.cases[2].stages.preparation == "not_run"
    @test mixed.cases[3].stages == (
        parsing = "success",
        preparation = "error",
        indexing = "not_run",
        selection = "not_run"
    )
    @test mixed.cases[4].stages.indexing == "error"
    @test mixed.cases[4].stages.selection == "not_run"
    for row in mixed.cases[1:4]
        @test row.actual_count === nothing && row.guarded_count === nothing
        @test !row.passed && row.status == "stage_error"
    end
    @test all(r -> r.passed, mixed.cases[5:6])
    bad_selection =
        check_pointcut_cases("PC(:xpath; xpath=\"//call[\")", [case("identity(1)")])
    row = only(bad_selection.cases)
    @test row.stages.selection == "error"
    @test row.actual_count === nothing && row.guarded_count === nothing
    @test row.status == "stage_error" && row.diagnostics_count == 0
    tolerant =
        check_pointcut_cases(dsl, [case("macro m end; identity(1)", 1)]; strict = false)
    @test tolerant.passed && only(tolerant.cases).diagnostics_count > 0
    for pc in (
        PC(:call_function; pattern = :identity),
        Except(PC(:call_function), PC(:call_function; pattern = :other)),
        PC(:call_function; pattern = :identity) | PC(:call_function; pattern = :other),
        PC(:call_function; pattern = :identity) & RuntimeIf(:enabled),
        PC(:call_function; pattern = :identity) & Tagged(:hot)
    )
        source = "@attr hot identity(1); other(2)"
        manual = inspect_support_source(source, [pc]; strict = true, detail = :counts)
        expected = only(manual.support.selections)
        result = check_pointcut_cases(repr(pc), [case(source, expected.occurrence_count)])
        @test result.passed
        @test only(result.cases).actual_count == expected.occurrence_count
        @test only(result.cases).guarded_count == expected.guarded_count
    end
    guarded = only(
        check_pointcut_cases(dsl * " & RuntimeIf(:enabled)", [case("identity(1)", 1)]).cases
    )
    @test guarded.actual_count == guarded.guarded_count == 1
    for expand in (false, true)
        source = "@. y = identity(x)"
        manual = inspect_support_source(
            source,
            [parse_pointcut(dsl)];
            strict = true,
            expand_dot_macro = expand,
            detail = :counts
        )
        count = only(manual.support.selections).occurrence_count
        result = check_pointcut_cases(
            dsl,
            [case(source, something(count, 0))];
            expand_dot_macro = expand
        )
        @test only(result.cases).actual_count === count
        @test only(result.cases).stages.indexing == String(manual.support.indexing.status)
    end
    mktempdir() do dir
        write(joinpath(dir, "nested.jl"), "identity(1); case_suite_execute()")
        write(joinpath(dir, "child.jl"), "include(\"nested.jl\")")
        source = "include(\"child.jl\"); load() = include(\"child.jl\")"
        result = check_pointcut_cases(dsl, [case(source, 2)]; dir)
        @test result.passed
        # A parent component is permitted: dir resolves paths, rather than containing them.
        mkdir(joinpath(dir, "sub"))
        @test check_pointcut_cases(
            dsl,
            [case("include(\"../nested.jl\")", 1)];
            dir = joinpath(dir, "sub")
        ).passed
        @test !check_pointcut_cases(dsl, [case("include(\"absent.jl\")")]; dir).passed
    end
    # Defining macros, executing a body, and consuming a generator would touch the sentinel.
    body = "case_suite_execute(); f() = case_suite_execute(); (case_suite_execute() for x in 1:2); @unknown case_suite_execute()"
    @test check_pointcut_cases(
        "PC(:call_function; pattern=:case_suite_execute)",
        [case(body, 4)];
        strict = false
    ).completed
    @test CaseSuiteExecuted[] == 0
    @test :check_pointcut_cases in names(AspectWeaver)
    # Default source reports and their existing serialization contract stay independent.
    old = inspect_support_source("identity(1)", [parse_pointcut(dsl)])
    @test report_data(old) == report_data(
        inspect_support_source("identity(1)", [parse_pointcut(dsl)]; detail = :full)
    )
    @test parse_pointcut(dsl) == PC(:call_function; pattern = :identity)
end

@testset "Pointcut case suites: expected positions" begin
    save_dsl = "PC(:call_function; pattern=:save)"
    unsafe_dsl = "PC(:call_function; pattern=:unsafe)"
    source = "save(1); unsafe(2)"
    positions(src, dsl; kwargs...) = begin
        report = inspect_support_source(
            src,
            [parse_pointcut(dsl)];
            detail = :compact,
            kwargs...
        )
        sel = only(report.support.selections)
        sort!([Tuple{Vararg{Int}}(o.location.position) for o in sel.occurrences])
    end
    save_pos = positions(source, save_dsl)
    unsafe_pos = positions(source, unsafe_dsl)
    @test length(save_pos) == 1 && length(unsafe_pos) == 1 && save_pos != unsafe_pos
    case(; kwargs...) =
        (name = "p", source, expected_count = 1, expected_positions = save_pos, kwargs...)
    ok = only(check_pointcut_cases(save_dsl, [case()]).cases)
    @test ok.passed && ok.status == "success" && ok.actual_positions == save_pos
    @test ok.missing_positions == [] && ok.unexpected_positions == []
    @test keys(ok) == (
        :case_index,
        :name,
        :filename,
        :expected_count,
        :actual_count,
        :guarded_count,
        :passed,
        :static_only,
        :status,
        :stages,
        :diagnostics_count,
        :expected_positions,
        :actual_positions,
        :missing_positions,
        :unexpected_positions
    )
    # Count equal, position different: fails although the count is 1.
    bad_report = check_pointcut_cases(unsafe_dsl, [case()])
    bad = only(bad_report.cases)
    @test !bad_report.passed && bad_report.status == "case_failure"
    @test bad.actual_count == 1 && !bad.passed && bad.status == "position_mismatch"
    @test bad.actual_positions == unsafe_pos
    @test bad.missing_positions == save_pos && bad.unexpected_positions == unsafe_pos
    # Order independence.
    both = positions(source, "PC(:call_function)")
    @test length(both) >= 2
    for order in (both, reverse(both))
        r = only(
            check_pointcut_cases(
                "PC(:call_function)",
                [(
                    name = "o",
                    source,
                    expected_count = length(both),
                    expected_positions = order
                )]
            ).cases
        )
        @test r.passed
    end
    # Count mismatch with positions.
    r = only(check_pointcut_cases("PC(:call_function)", [case()]).cases)
    @test !r.passed && r.status == "count_mismatch" && r.actual_count == length(both)
    # Count-only cases keep their row fields.
    plain = only(
        check_pointcut_cases(save_dsl, [(name = "c", source, expected_count = 1)]).cases
    )
    @test !haskey(plain, :expected_positions) && length(keys(plain)) == 11
    # Validation before preprocessing, without show of caller values.
    opaque = CaseSuiteOpaque()
    missing_file = "include(\"missing-position-input.jl\")"
    entry(pos, count = 1) = (
        name = "v",
        source = missing_file,
        expected_count = count,
        expected_positions = pos
    )
    shape = "case expected_positions must be a vector of integer tuples"
    msg(pos, count = 1) =
        try
            check_pointcut_cases(save_dsl, [entry(pos, count)])
            nothing
        catch err
            @test err isa ArgumentError
            err.msg
        end
    for pos in (
        opaque,
        nothing,
        (1,),
        "x",
        [opaque],
        [[1]],
        [(true,)],
        [(1.0,)],
        [(opaque,)],
        [(big(typemax(Int))+1,)],
        [(1, "2")]
    )
        @test msg(pos) == shape
    end
    @test msg([(1,), (1,)], 2) == "case expected_positions must not contain duplicates"
    @test msg([(1,)], 2) == "case expected_positions length must equal expected_count"
    @test msg(Tuple{Int}[], 1) == "case expected_positions length must equal expected_count"
    @test_throws ArgumentError check_pointcut_cases("bad DSL", [entry([(1,), (1,)], 2)])
    # Failures in one case are not zero selections; other cases proceed.
    mixed = check_pointcut_cases(
        save_dsl,
        [
            (
                name = "syntax",
                source = "save(",
                expected_count = 0,
                expected_positions = Tuple[]
            ),
            (
                name = "include",
                source = missing_file,
                expected_count = 0,
                expected_positions = Tuple[]
            ),
            case(),
            (
                name = "empty",
                source = "other(1)",
                expected_count = 0,
                expected_positions = Tuple[]
            )
        ]
    )
    @test [r.status for r in mixed.cases] == ["stage_error", "stage_error", "success", "success"]
    for r in mixed.cases[1:2]
        @test !r.passed && r.actual_count === nothing && r.actual_positions === nothing
        @test r.missing_positions === nothing && r.unexpected_positions === nothing
    end
    sel_err = only(check_pointcut_cases("PC(:xpath; xpath=\"//call[\")", [case()]).cases)
    @test sel_err.status == "stage_error" && sel_err.actual_positions === nothing
    # Guards are static candidates, distinct from positions.
    guarded =
        only(check_pointcut_cases(save_dsl * " & RuntimeIf(:enabled)", [case()]).cases)
    @test guarded.passed &&
          guarded.guarded_count == 1 &&
          guarded.actual_positions == save_pos
    # Include, @attr and dot-expanded fixtures take positions from the compact report.
    mktempdir() do dir
        write(joinpath(dir, "inc.jl"), "save(3)")
        inc = "include(\"inc.jl\"); unsafe(1)"
        pos = positions(inc, save_dsl; dir)
        @test only(
            check_pointcut_cases(
                save_dsl,
                [(name = "i", source = inc, expected_count = 1, expected_positions = pos)];
                dir
            ).cases
        ).passed
        @test !only(
            check_pointcut_cases(
                unsafe_dsl,
                [(name = "i", source = inc, expected_count = 1, expected_positions = pos)];
                dir
            ).cases
        ).passed
    end
    attr = "@attr hot save(1); unsafe(2)"
    pos = positions(attr, save_dsl)
    @test only(
        check_pointcut_cases(
            save_dsl,
            [(name = "a", source = attr, expected_count = 1, expected_positions = pos)]
        ).cases
    ).passed
    @test !only(
        check_pointcut_cases(
            unsafe_dsl,
            [(name = "a", source = attr, expected_count = 1, expected_positions = pos)]
        ).cases
    ).passed
    for expand in (false, true)
        dot = "@. y = save(x)"
        pos = positions(dot, save_dsl; expand_dot_macro = expand)
        res = check_pointcut_cases(
            save_dsl,
            [(
                name = "d",
                source = dot,
                expected_count = length(pos),
                expected_positions = pos
            )];
            expand_dot_macro = expand
        )
        @test only(res.cases).passed
    end
end

@testset "Pointcut case suites: DSL read limits" begin
    dsl = "PC(:call_function; pattern=:identity)"
    cases = [(name = "c", source = "identity(1)", expected_count = 1)]
    lim(; kwargs...) = PointcutDSLLimits(; kwargs...)
    make(field, v) = PointcutDSLLimits(; NamedTuple{(field,)}((v,))...)
    rejected(report) =
        report == (
            passed = false,
            completed = false,
            pointcut_status = "error",
            status = "pointcut_parse_error",
            static_only = true,
            cases = NamedTuple[]
        )
    readable(text, limits) =
        try
            parse_pointcut(text; limits)
            true
        catch err
            err isa ArgumentError || rethrow()
            false
        end
    limits_error(f) =
        try
            f()
            nothing
        catch err
            @test err isa ArgumentError
            err.msg
        end

    # Omitting limits, or passing the default, keeps the result unchanged.
    plain = check_pointcut_cases(dsl, cases)
    @test plain.passed && plain.status == "success"
    @test check_pointcut_cases(dsl, cases; limits = PointcutDSLLimits()) == plain

    # Byte boundary: n bytes reads as the default, n - 1 is rejected.
    canonical = repr(parse_pointcut(dsl))
    n = ncodeunits(canonical)
    @test n == 68
    @test check_pointcut_cases(dsl, cases; limits = lim(max_bytes = n)) == plain
    @test rejected(check_pointcut_cases(dsl, cases; limits = lim(max_bytes = n - 1)))
    # Non-ASCII DSL: the boundary counts UTF-8 bytes, not characters.
    unicode_dsl = repr(PC(:call_function; pattern = :雪))
    m = ncodeunits(unicode_dsl)
    @test m > length(unicode_dsl)
    @test check_pointcut_cases(unicode_dsl, cases; limits = lim(max_bytes = m)).pointcut_status ==
          "success"
    @test rejected(
        check_pointcut_cases(unicode_dsl, cases; limits = lim(max_bytes = m - 1))
    )

    # Node, depth and parse depth: the report agrees with parse_pointcut at every
    # value near the threshold.
    for field in (:max_nodes, :max_depth, :max_parse_depth)
        k = something(findfirst(v -> readable(dsl, make(field, v)), 1:128), 0)
        @test 1 < k <= 128
        for v in unique(clamp.((k-2):(k+2), 1, 128))
            limits = make(field, v)
            @test rejected(check_pointcut_cases(dsl, cases; limits)) ==
                  !readable(dsl, limits)
        end
    end

    # A DSL over a limit is rejected before any case source is preprocessed.
    unreadable = [
        (
            name = "include",
            source = "include(\"missing-limit-input.jl\")",
            expected_count = 0
        ),
        (name = "syntax", source = "save(", expected_count = 0)
    ]
    @test [c.status for c in check_pointcut_cases(dsl, unreadable).cases] == ["stage_error", "stage_error"]
    tight = lim(max_bytes = n - 1)
    for _ = 1:2
        # Alternating tight and default calls does not change either result.
        @test rejected(check_pointcut_cases(dsl, unreadable; limits = tight))
        @test check_pointcut_cases(dsl, cases) == plain
    end

    # Wrong limits type is an ArgumentError, checked before the DSL and the cases.
    message = "limits must be a PointcutDSLLimits"
    for bad in (nothing, "1", (max_bytes = 10,), lim)
        @test limits_error(() -> check_pointcut_cases(dsl, cases; limits = bad)) == message
    end
    @test limits_error(
        () -> check_pointcut_cases(
            dsl,
            [(name = "", source = 1, expected_count = 0)];
            limits = nothing
        )
    ) == message
    @test limits_error(() -> check_pointcut_cases("bad DSL", cases; limits = nothing)) ==
          message
    # A fatal exception from the DSL still propagates under limits.
    @test_throws InterruptException check_pointcut_cases(
        CaseSuiteFatalDSL(),
        [];
        limits = lim(max_bytes = 10)
    )
end

@testset "Selection overlap report lists occurrences planned by several active Aspects" begin
    generated = Ref(0)
    advice = @AdviceBefore(jp -> (generated[] += 1; :(() -> $(nothing))))
    save = PC(:call_function; pattern = :save)
    active(pc = save) = Aspect(pc, advice)
    silent(pc = save) = Aspect(pc, @AdviceNothing())
    parse(text) = Meta.parseall(text; filename = "overlap.jl")
    preview_of(aspects, text = "save(1)"; kwargs...) =
        preview_weave(parse(text), aspects; kwargs...)
    report(aspects, text = "save(1)"; kwargs...) =
        selection_overlap_report(preview_of(aspects, text; kwargs...))
    # Rebuild a full preview with some stored fields replaced.
    function altered(
        p;
        selections = p.selections,
        plans = p.plans,
        diagnostics = p.diagnostics
    )
        WeavePreview(
            p.rawinput,
            p.before,
            p.selection_input,
            p.after,
            selections,
            diagnostics,
            p.summary,
            p.changed,
            plans,
            p.cflow_entries,
            p.introduction_constructors
        )
    end
    # Caller-side oracle: group the final planned plans of Aspects whose matched record
    # lists Advice, by occurrence ID, without the report's code.
    function oracle(p)
        has_advice = Dict{Int, Bool}()
        for r in p.diagnostics
            r.kind === :matched && (has_advice[r.aspect_index] = !isempty(r.advices))
        end
        groups = Dict{Int, Vector{Int}}()
        for plan in p.plans
            plan.status === :planned && has_advice[plan.aspect_index] || continue
            members = get!(Vector{Int}, groups, plan.occurrence_id)
            plan.aspect_index in members || push!(members, plan.aspect_index)
        end
        sort!([(id, m) for (id, m) in groups if length(m) >= 2]; by = first)
    end
    summarized(rows) = sort!(
        [(r.occurrence_id, [m.aspect_index for m in r.members]) for r in rows];
        by = first
    )

    two = preview_of([active(), active()])
    rows = selection_overlap_report(two)
    @test rows isa Vector{SelectionOverlapRow}
    row = only(rows)
    occurrence = only(two.selections[1].occurrences)
    @test row.occurrence_id == occurrence.id
    @test (row.kind, row.expression_type) == (occurrence.kind, occurrence.expression_type)
    @test (row.file, row.line, row.position) ==
          ("overlap.jl", 1, occurrence.location.position)
    @test row.members isa Vector{SelectionOverlapMember}
    @test [(m.aspect_index, m.registration_index) for m in row.members] == [(1, 1), (2, 2)]
    @test [m.plan_index for m in row.members] == [1, 2]
    @test all(m -> !m.runtime_guarded, row.members)
    @test summarized(rows) == oracle(two)
    three = preview_of([active(), active(), active()])
    row = only(selection_overlap_report(three))
    @test [m.aspect_index for m in row.members] == [1, 2, 3]
    @test summarized(selection_overlap_report(three)) == oracle(three)

    # No false overlap: one Aspect, noAdvice, no match, distinct sites.
    @test selection_overlap_report(preview_of([active()])) isa Vector{SelectionOverlapRow}
    @test isempty(report([active()]))
    @test isempty(report(Aspect[]))
    silent_preview = preview_of([silent(), active()])
    @test any(
        plan -> plan.aspect_index == 1 && plan.status === :planned,
        silent_preview.plans
    )
    @test isempty(selection_overlap_report(silent_preview))
    @test isempty(report([silent(), silent()]))
    @test isempty(report([active(PC(:call_function; pattern = :other)), active()]))
    @test isempty(report([active(), active()], "other(1)"))
    @test isempty(
        report(
            [
                active(PC(:call_function; pattern = :save)),
                active(PC(:call_function; pattern = :other))
            ],
            "save(1); other(2)"
        )
    )
    mixed = preview_of([silent(), active(), active()])
    row = only(selection_overlap_report(mixed))
    @test [m.aspect_index for m in row.members] == [2, 3]
    @test summarized(selection_overlap_report(mixed)) == oracle(mixed)

    # Skip-only plans and a final generated withdrawal.
    withargs() = Aspect(
        PC(:call_function; pattern = :identity),
        @AdviceBeforeWithArgs(jp -> :((refs, args) -> nothing))
    )
    skipped = preview_of([withargs(), withargs()], "identity.([1, 2])"; strict = false)
    @test all(plan -> plan.status === :skipped_unsupported, skipped.plans)
    @test isempty(selection_overlap_report(skipped))
    source = :(@generated function target(x::T) where {T}
        ;:x;
    end)
    pc = AspectWeaver.PointcutExecutionFunction(nothing)
    good() = Aspect(pc, @AdviceBefore(jp -> :(() -> $(GlobalRef(Base, :identity))(1))))
    both = preview_weave(source, [good(), good()]; strict = false)
    @test length(only(selection_overlap_report(both)).members) == 2
    capturing = Aspect(pc, @AdviceBefore(jp -> :(() -> x)))
    withdrawn = preview_weave(source, [good(), capturing]; strict = false)
    @test all(plan -> plan.status === :skipped_generated, withdrawn.plans)
    @test isempty(selection_overlap_report(withdrawn))

    # Two XML IDs at one source position stay two occurrences.
    xpath = Aspect(@PointcutXPath("//call"), @AdviceBefore(jp -> :(() -> $(nothing))))
    piped = preview_weave(parse("1 |> identity"), [xpath, xpath])
    piped_rows = selection_overlap_report(piped)
    @test length(piped_rows) == 2
    @test piped_rows[1].occurrence_id != piped_rows[2].occurrence_id
    @test piped_rows[1].position == piped_rows[2].position
    @test summarized(piped_rows) == oracle(piped)

    # Guards are per member.
    guarded = preview_of([active(save & RuntimeIf(:flag)), active()])
    @test [m.runtime_guarded for m in only(selection_overlap_report(guarded)).members] == [true, false]
    reverse = preview_of([active(), active(save & RuntimeIf(:flag))])
    @test [m.runtime_guarded for m in only(selection_overlap_report(reverse)).members] == [false, true]

    # A repeated plan of one Aspect is one member and never an overlap alone.
    first_plan = two.plans[1]
    doubled = altered(two; plans = [first_plan; first_plan; two.plans])
    row = only(selection_overlap_report(doubled))
    @test [(m.aspect_index, m.plan_index) for m in row.members] == [(1, 1), (2, 4)]
    single = preview_of([active()])
    @test isempty(
        selection_overlap_report(altered(single; plans = [single.plans; single.plans]))
    )

    # Reduced detail and inconsistent evidence fail explicitly.
    for detail in (:summary, :generated)
        @test_throws ArgumentError selection_overlap_report(
            preview_of([active(), active()]; detail)
        )
    end
    base = two
    matched = filter(r -> r.kind === :matched, base.diagnostics)
    other_records = filter(r -> r.kind !== :matched, base.diagnostics)
    first_record = matched[1]
    flipped = WeaveDiagnostic(
        :matched,
        first_record.aspect_index,
        first_record.selected_count,
        first_record.applied_count,
        Symbol[],
        first_record.locations,
        "",
        nothing
    )
    wrong_occurrence = JoinPointOccurrence(
        occurrence.id,
        occurrence.path,
        :other_kind,
        occurrence.expression_type,
        occurrence.location
    )
    p1 = base.plans[1]
    broken = [
        altered(base; diagnostics = other_records),
        altered(base; diagnostics = [matched; flipped]),
        altered(base; selections = base.selections[1:1]),
        altered(base; selections = [base.selections; base.selections[1]]),
        altered(
            base;
            selections = [
                base.selections[1],
                AspectSelection(2, 2, JoinPointOccurrence[], Int[])
            ]
        ),
        altered(
            base;
            selections = [
                base.selections[1],
                AspectSelection(2, 2, [wrong_occurrence], Int[])
            ]
        ),
        altered(
            base;
            selections = [
                base.selections[1],
                AspectSelection(2, 5, base.selections[2].occurrences, Int[])
            ]
        ),
        altered(base; plans = [OccurrencePlan(9, 9, p1.occurrence_id, :planned, nothing)]),
        WeavePreview(
            base.rawinput,
            base.before,
            base.selection_input,
            base.after,
            nothing,
            base.diagnostics,
            base.summary,
            base.changed,
            base.plans,
            base.cflow_entries,
            base.introduction_constructors
        )
    ]
    for p in broken
        @test_throws ArgumentError selection_overlap_report(p)
    end

    # Rows follow the first :planned plan of an Aspect with Advice at the occurrence. The
    # plans sit on occurrences 1, 2, 2, 1, 1, and the first plan is the @AdviceNothing()
    # one, so sorting by occurrence_id or by first appearance in preview.plans gives [1, 2].
    other_pc = PC(:call_function; pattern = :other)
    ordered = preview_of(
        [silent(), active(other_pc), active(other_pc), active(), active()],
        "save(1); other(2)"
    )
    @test [plan.occurrence_id for plan in ordered.plans] == [1, 2, 2, 1, 1]
    ordered_rows = selection_overlap_report(ordered)
    @test [r.occurrence_id for r in ordered_rows] == [2, 1]
    @test [[m.aspect_index for m in r.members] for r in ordered_rows] == [[2, 3], [4, 5]]
    @test [[m.plan_index for m in r.members] for r in ordered_rows] == [[2, 3], [4, 5]]

    # Each consistency check of the occurrences has its own failure.
    function fails_with(p, fragment)
        try
            selection_overlap_report(p)
        catch err
            return err isa ArgumentError && occursin(fragment, err.msg)
        end
        false
    end
    second = base.selections[2]
    twin = only(second.occurrences)
    function with_second(o)
        altered(base; selections = [base.selections[1], AspectSelection(2, 2, [o], Int[])])
    end
    function changed_occurrence(;
        expression_type = twin.expression_type,
        file = twin.location.file,
        line = twin.location.line,
        position = twin.location.position
    )
        JoinPointOccurrence(
            twin.id,
            twin.path,
            twin.kind,
            expression_type,
            JoinPointLocation(position, file, line, twin.location.attributes)
        )
    end
    twice = altered(
        base;
        selections = [
            AspectSelection(1, 1, [occurrence, occurrence], Int[]),
            base.selections[2]
        ]
    )
    @test fails_with(twice, "aspect 1 selects occurrence $(occurrence.id) twice")
    # Control: the same occurrence rebuilt unchanged is consistent.
    @test length(selection_overlap_report(with_second(changed_occurrence()))) == 1
    @testset "conflict in $name" for (name, o) in (
        :expression_type => changed_occurrence(expression_type = Nothing),
        :file => changed_occurrence(file = "elsewhere.jl"),
        :line => changed_occurrence(line = 7),
        :position => changed_occurrence(position = (9, 9))
    )
        @test_throws ArgumentError selection_overlap_report(with_second(o))
        @test fails_with(
            with_second(o),
            "occurrence $(occurrence.id) differs between aspects"
        )
    end

    # No generator runs, and nothing in the preview changes or can be changed.
    count = generated[]
    flat(selections) = [
        (
            s.aspect_index,
            s.registration_index,
            copy(s.guarded),
            [
                (
                    o.id,
                    o.path,
                    o.kind,
                    o.expression_type,
                    o.location.position,
                    o.location.file,
                    o.location.line,
                    copy(o.location.attributes)
                ) for o in s.occurrences
            ]
        ) for s in selections
    ]
    snapshot = (
        copy(two.plans),
        flat(two.selections),
        copy(two.diagnostics),
        copy(two.summary.kinds)
    )
    for _ = 1:3
        selection_overlap_report(two)
    end
    @test generated[] == count
    rows = selection_overlap_report(two)
    push!(only(rows).members, SelectionOverlapMember(9, 9, 9, true))
    empty!(rows)
    again = selection_overlap_report(two)
    @test length(only(again).members) == 2 && again !== rows
    @test two.plans == snapshot[1]
    @test flat(two.selections) == snapshot[2]
    @test length(two.diagnostics) == length(snapshot[3])
    @test all(i -> two.diagnostics[i] === snapshot[3][i], eachindex(snapshot[3]))
    @test two.summary.kinds == snapshot[4]
    @test summarized(again) == oracle(two)

    # Exports are the Tools bindings, as for every other Tools name.
    for name in (:selection_overlap_report, :SelectionOverlapRow, :SelectionOverlapMember)
        @test name in names(AspectWeaver) && name in names(AspectWeaver.Tools)
        @test getfield(AspectWeaver, name) === getfield(AspectWeaver.Tools, name)
    end
    @test all(
        name -> getfield(AspectWeaver, name) === getfield(AspectWeaver.Tools, name),
        filter(
            n -> n !== :Tools && isdefined(AspectWeaver.Tools, n),
            names(AspectWeaver.Tools)
        )
    )
end
