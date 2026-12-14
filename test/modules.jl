module ModuleSplitConsumer
using AspectWeaver.Weaving: Aspect, PC, @AdviceBefore, @PCCallFunc, @weave, @setupasp
using AspectWeaver.Tools: select_joinpoints, preview_weave

const events = Symbol[]
const pointcut = PC(:call_function; pattern = :identity)
const aspect = Aspect(pointcut, @AdviceBefore(_ -> :(() -> push!(events, :before))))
const woven_value = @weave [aspect] identity(7)
@setupasp [aspect]
const registered_value = @asp identity(8)
end

module ModuleSplitExtensions
import AspectWeaver.Weaving: Pointcut, ExprType, extract, to_xml, to_xpath, EzXML

struct CallsIdentity <: Pointcut end
to_xpath(::CallsIdentity) = "//call[@name='identity']"

struct Token end
struct TokenKind <: ExprType end
extract(::Token, parent = nothing, argindex = 1; do_callback = false) = TokenKind()
to_xml(::TokenKind) = EzXML.ElementNode("module-split-token")
end

@testset "Module ownership and documented root bindings" begin
    W = AspectWeaver.Weaving
    T = AspectWeaver.Tools
    for name in (
        :Aspect,
        :Pointcut,
        :PC,
        :AspConfig,
        :AspectConfiguration,
        :AspectBundle,
        :Introduction,
        :WeaveDiagnostic,
        :JoinPointLocation,
        :weave,
        :setupasp,
        :inspect_aspects,
        :to_xpath,
        :pointcut_source,
        :extract,
        :to_xml,
        :AType,
        :JoinPointCallFunction,
        Symbol("@AdviceBefore"),
        Symbol("@ADBefore"),
        Symbol("@PCCallFunc"),
        Symbol("@weave"),
        Symbol("@setupasp"),
        Symbol("@attr")
    )
        @test getfield(AspectWeaver, name) === getfield(W, name)
    end
    for name in (
        :JoinPointOccurrence,
        :InspectionContext,
        :SelectionResult,
        :WeavePreview,
        :PreviewFailure,
        :PointcutSuggestion,
        :select_joinpoints,
        :preview_weave,
        :try_preview_weave,
        :suggest_pointcuts
    )
        @test getfield(AspectWeaver, name) === getfield(T, name)
    end
    @test parentmodule(W.Aspect) === W
    @test parentmodule(W.AspectConfiguration) === W
    @test parentmodule(T.WeavePreview) === T
    @test !isdefined(W, :Tools)
    @test !isdefined(W, :WeavePreview)
    @test !isdefined(W, :select_joinpoints)

    @test ModuleSplitConsumer.woven_value == 7
    @test ModuleSplitConsumer.registered_value == 8
    @test ModuleSplitConsumer.events == [:before, :before]
    expanded = macroexpand(ModuleSplitConsumer, :(@PCCallFunc(:identity)))
    @test Core.eval(ModuleSplitConsumer, expanded) isa W.Pointcut

    custom = ModuleSplitExtensions.CallsIdentity()
    selection = T.select_joinpoints(:(identity(3)), custom)
    @test length(selection.occurrences) == 1
    @test only(selection.occurrences).kind == :call
    @test isempty(T.select_joinpoints(:(other(3)), custom).occurrences)
    @test W.pointcut_source(custom) === nothing
    @test W.pointcut_source(W.PC(:call_function; pattern = :f, file = "a.jl", line = 3)) ==
          ("a.jl", 3)

    # Pointcuts without source fields weave like built-in ones.
    events = Symbol[]
    before = AspectWeaver.@AdviceBefore(_ -> :(() -> push!($events, :before)))
    composite = custom | W.PC(:call_function; pattern = :f)
    for (pc, advices, expected) in (
        (custom, before, [:before]),
        (custom, AspectWeaver.@AdviceNothing(), Symbol[]),
        (composite, before, [:before])
    )
        empty!(events)
        woven = W.weave(:(identity(1)), [W.Aspect(pc, advices)])
        @test eval(woven) == 1
        @test events == expected
        preview = T.preview_weave(:(identity(1)), [W.Aspect(pc, advices)])
        selected = T.select_joinpoints(:(identity(1)), pc).occurrences
        @test length(selected) == 1
        @test repr(only(preview.selections).occurrences) == repr(selected)
    end
    failing = W.Aspect(custom, AspectWeaver.@AdviceBefore(_ -> error("generator failed")))
    @test_logs (:error, r"Advice generator failed at unknown source") @test_throws(
        ErrorException("generator failed"),
        W.weave(:(identity(1)), [failing])
    )
    not_expr = W.Aspect(custom, AspectWeaver.@AdviceBefore(_ -> 1))
    @test_throws r"must return Expr at unknown source \(" W.weave(
        :(identity(1)),
        [not_expr]
    )
    token = ModuleSplitExtensions.Token()
    @test W.extract(token) isa ModuleSplitExtensions.TokenKind
    index = W.structure_index(Expr(:call, :identity, token))
    @test length(W.EzXML.findall("//module-split-token", index.doc)) == 1

    tagged = W.pre_weave(pwd(), true)(:(@attr target identity(3)))
    @test W.ex_meta(tagged) == [:target]
    @test W.post_weave()(tagged) == :(identity(3))
    @test T.suggest_pointcuts(:(@attr target identity(3))).status == :ok

    # Snapshot/bundle dispatch shares core types; Tools owns only preview results.
    bundle =
        W.AspectBundle(ModuleSplitConsumer; aspects = (trace = ModuleSplitConsumer.aspect,))
    snapshot = W.inspect_aspects(bundle)
    @test snapshot isa W.AspectConfiguration
    empty!(ModuleSplitConsumer.events)
    @test Core.eval(ModuleSplitConsumer, W.weave(:(identity(9)), snapshot)) == 9
    preview = T.preview_weave(:(identity(10)), bundle)
    @test preview isa T.WeavePreview
    @test Core.eval(ModuleSplitConsumer, preview.after) == 10
    @test ModuleSplitConsumer.events == [:before, :before]
end

@testset "Qualified core source marker" begin
    mktempdir() do dir
        path = joinpath(dir, "qualified-marker.jl")
        write(
            path,
            "using AspectWeaver\n" *
            "events = Symbol[]\n" *
            "setupasp([Aspect(PC(:call_function; pattern=:identity), " *
            "@AdviceBefore(_ -> :(() -> push!(events, :before))))]; scope=@__MODULE__)\n" *
            "AspectWeaver.Weaving.@useasp\n" *
            "value = identity(11)\n(value, events)\n"
        )
        scope = Module(gensym(:QualifiedMarker))
        @test AspectWeaver.include_weaved(scope, path) == (11, [:before])
    end
    @test_throws ArgumentError AspectWeaver.Weaving.reject_nested_useasp(
        :(
            begin
                AspectWeaver.Weaving.@useasp
            end
        )
    )
    @test AspectWeaver.Weaving.reject_nested_useasp(:(
        quote
            AspectWeaver.Weaving.@useasp
        end
    )) === nothing
end

@testset "Documented module preservation and renaming" begin
    W = AspectWeaver.Weaving
    source = Meta.parseall(
        "first = 1\n\"Doc A\"\nmodule A\nvalue = 1\nend\nmodule B\nvalue = 2\nend\n" *
        "\"Doc C\"\nmodule C\nvalue = 3\nend\nlast = 4\n"
    )
    names(ex) = [
        Meta.isexpr(s, :macrocall) ? (:doc, s.args[4].args[2]) :
        Meta.isexpr(s, :module) ? s.args[2] : s.args[1] for s in ex.args
    ]
    binding(scope, name) = Base.invokelatest(getfield, scope, name)
    # A module's docstring is stored in that module, keyed by its binding.
    function docstring(scope, name)
        docs = get(Docs.meta(binding(scope, name)), Docs.Binding(scope, name), nothing)
        isnothing(docs) ? nothing : [only(d.text) for d in values(docs.docs)]
    end
    native = Module(gensym(:NativeDocumented))
    Core.eval(native, source)
    for (config, expected) in (
        (
            AspConfig(preserve_module = true, newname_prefix = :Woven),
            Any[
                :first,
                (:doc, :A),
                (:doc, :WovenA),
                :B,
                :WovenB,
                (:doc, :C),
                (:doc, :WovenC),
                :last
            ]
        ),
        (
            AspConfig(newname_prefix = :Woven),
            Any[:first, (:doc, :WovenA), :WovenB, (:doc, :WovenC), :last]
        )
    )
        woven = W.weave(source, Aspect[]; config)
        @test names(woven) == expected
        scope = Module(gensym(:WovenDocumented))
        @test Core.eval(scope, woven) == 4
        for (original, value) in ((:A, 1), (:B, 2), (:C, 3))
            renamed = Symbol(:Woven, original)
            @test binding(binding(scope, renamed), :value) == value
            @test docstring(scope, renamed) == docstring(native, original)
            if config.preserve_module
                @test binding(binding(scope, original), :value) == value
                @test docstring(scope, original) == docstring(native, original)
            else
                @test !Base.invokelatest(isdefined, scope, original)
            end
        end
        @test docstring(scope, :WovenA) == ["Doc A"]
        @test isnothing(docstring(scope, :WovenB))
    end
end

@testset "Attribute tags on a documented module keep preservation and renaming" begin
    documented(ex) = Expr(
        :macrocall,
        GlobalRef(Core, Symbol("@doc")),
        LineNumberNode(1, :tagged_module),
        "Documented.",
        ex
    )
    tagged(ex) = Expr(
        :macrocall,
        GlobalRef(AspectWeaver, Symbol("@attr")),
        LineNumberNode(1, :tagged_module),
        :tracked,
        ex
    )
    module_source = :(module M
    value = 1
    end)
    config = AspConfig(preserve_module = true, newname_prefix = :Woven)
    binding(scope, name) = Base.invokelatest(getfield, scope, name)
    docstring(scope, name) =
        only(values(Docs.meta(binding(scope, name))[Docs.Binding(scope, name)].docs)).text
    for source in (documented(module_source), tagged(documented(module_source)))
        scope = Module(gensym(:TaggedDocumented))
        Core.eval(scope, weave(deepcopy(source), Aspect[]; config))
        @test Base.invokelatest(isdefined, scope, :M)
        @test Base.invokelatest(isdefined, scope, :WovenM)
        @test only(docstring(scope, :M)) == "Documented."
        @test only(docstring(scope, :WovenM)) == "Documented."
        collision = Expr(:block, deepcopy(source), :(module WovenM end))
        @test_throws ArgumentError weave(collision, Aspect[]; config)
    end
    # Attribute selection inside the tagged declaration keeps working.
    with_call = tagged(documented(:(module M
    @attr inner identity(1)
    end)))
    prepared = AspectWeaver.Weaving.pre_weave(pwd(), true)(deepcopy(with_call))
    index = AspectWeaver.Weaving.structure_index(Expr(:block, prepared))
    @test length(
        AspectWeaver.Weaving.selected_occurrences(index, "//call[@attr='inner']")
    ) == 1
end
