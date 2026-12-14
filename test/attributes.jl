@testset "Attribute metadata" begin
    plain = :(f(1))
    tagged = :(@attr tracked f(1))
    multiple = :(@attr tracked @attr second @attr tracked f(1))
    other = :(@attr other f(1))
    fixture(ex) = (
        init = quote
            events = Any[]
            f(x) = (push!(events, :f); x+1)
        end,
        body = Expr(:block, ex),
        observe = :(copy(events))
    )
    before = @AdviceBefore(jp -> :(() -> push!(events, :before)))
    for expression in (plain, tagged, multiple, other)
        result = run_fixture(
            fixture(expression);
            transform = ex ->
                public_weave(ex, [Aspect(@PointcutCallFunction(:f, 1), before)])
        )
        @test result.exception === nothing
        @test result.value == 2
        @test result.observation == [:before, :f]
    end
    selector = "//call[contains(concat(' ', @attr, ' '), ' tracked ')]"
    for (expression, expected) in
        ((plain, false), (tagged, true), (multiple, true), (other, false))
        result = run_fixture(
            fixture(expression);
            transform = ex ->
                public_weave(ex, [Aspect(@PointcutXPath(selector), before)])
        )
        @test result.exception === nothing
        @test result.observation == (expected ? [:before, :f] : [:f])
    end
    withargs = @AdviceBeforeWithArgs(
        :mutable,
        jp -> :((refs, info) -> push!(events, copy(info.args)))
    )
    result = run_fixture(
        fixture(multiple);
        transform = ex -> public_weave(
            ex,
            [Aspect(@PointcutCallFunction(:f, 1), withargs)];
            call_scope = :complete
        )
    )
    @test result.exception === nothing
    @test result.observation == Any[[1], :f]

    prepared = AspectWeaver.Weaving.pre_weave(pwd(), true)(deepcopy(multiple))
    index = AspectWeaver.Weaving.structure_index(prepared)
    nodes = AspectWeaver.Weaving.EzXML.findall("//call", index.doc)
    @test length(nodes) == 1
    @test Set(split(nodes[1]["attr"])) == Set(["tracked", "second"])
    @test length(split(nodes[1]["attr"])) == 2
    @test nodes[1]["argc"] == "1"
    paths = AspectWeaver.Weaving.listepath(multiple)
    @test length(paths) == 1
    @test occursin("@attr='" * nodes[1]["attr"] * "'", paths[1])
    @test occursin("@argc='1'", paths[1])
end

@testset "Attribute nodes do not shift child positions" begin
    # Index positions and insertion use the same child numbering,
    # wherever attribute nodes appear among the arguments.
    tag = AspectWeaver.Weaving.AttributeNode(:tagged)
    init = quote
        events = Symbol[]
        f(x) = (push!(events, :f); x)
        g(x) = (push!(events, :g); x)
    end
    trace = @AdviceBefore(jp -> :(() -> push!(events, :before_g)))
    for call in (
        Expr(:call, :+, tag, Expr(:call, :f, 1), Expr(:call, :g, 2)),
        Expr(:call, :+, Expr(:call, :f, 1), tag, Expr(:call, :g, 2)),
        Expr(:call, :+, Expr(:call, :f, 1), Expr(:call, :g, 2), tag)
    )
        fixture = (init, body = Expr(:block, call), observe = :(copy(events)))
        result = run_fixture(
            fixture;
            transform = ex -> weave(ex, [Aspect(@PointcutCallFunction(:g), trace)])
        )
        @test result.exception === nothing
        @test result.value == 3
        @test result.observation == [:f, :before_g, :g]
        @test result.input_unchanged
        index = AspectWeaver.Weaving.structure_index(Expr(:block, call))
        @test length(
            AspectWeaver.Weaving.selected_occurrences(
                index,
                "//call[@name='+'][@attr='tagged']"
            )
        ) == 1
    end
    # Without attribute nodes the argument array is used directly.
    plain = :(f(1, 2))
    @test AspectWeaver.Weaving.ex_args(plain) === plain.args
end

@testset "Metadata collection preserves order, types and owned storage" begin
    collect_tags = AspectWeaver.Weaving.ex_meta
    for count in (0, 1, 16, 17, 1024)
        names = [Symbol(:tag_, i) for i = 1:count]
        markers = AspectWeaver.Weaving.AttributeNode.(names)
        input = Expr(:call, :target, markers..., :payload, reverse(markers)...)
        original = copy(input.args)
        first = collect_tags(input)
        second = collect_tags(input)
        @test first == names
        @test typeof(first) === (count == 0 ? Vector{Any} : Vector{Symbol})
        @test first !== second
        push!(first, :output_only)
        @test second == names
        @test input.args == original
    end
    for value in (7, :symbol, QuoteNode(:(target())), Expr(:call, :target))
        tags = collect_tags(value)
        @test tags == Any[]
        @test typeof(tags) === Vector{Any}
        @test tags !== collect_tags(value)
    end
    marker = AspectWeaver.Weaving.AttributeNode
    annotated = Expr(
        :aj,
        marker(:prefix_is_not_a_tag),
        :call,
        :target,
        marker(:second),
        marker(:first),
        marker(:second)
    )
    @test collect_tags(annotated) == [:second, :first]
    @test collect_tags(Expr(:call, :target, marker(:first), marker(:second))) ==
          [:first, :second]
end

@testset "Qualified attribute macros expand as the bare macro" begin
    tracked = PC(:call_function; pattern = :identity) & Tagged(:tracked)
    before = @AdviceBefore(jp -> :(() -> push!(events, :before)))
    importer = Module(:AttrImporter)
    Core.eval(importer, :(using AspectWeaver))
    attr = Symbol("@attr")
    line = LineNumberNode(1, :qualified_attr)
    for name in (
        attr,
        Expr(:., :AspectWeaver, QuoteNode(attr)),
        Expr(:., Expr(:., :AspectWeaver, QuoteNode(:Weaving)), QuoteNode(attr)),
        GlobalRef(AspectWeaver, attr),
        GlobalRef(AspectWeaver.Weaving, attr),
        GlobalRef(importer, attr)
    )
        ex = Expr(:macrocall, name, line, :tracked, :(identity(1)))
        original = deepcopy(ex)
        @test length(select_joinpoints(ex, tracked).occurrences) == 1
        scope = Module()
        Core.eval(scope, :(using AspectWeaver))
        @test Core.eval(scope, weave(ex, Aspect[])) == 1
        Core.eval(scope, :(events = Symbol[]))
        @test Core.eval(scope, weave(ex, [Aspect(tracked, before)])) == 1
        @test Core.eval(scope, :events) == [:before]
        @test ex == original
    end

    # A macro of the same name in another module is user code, not metadata.
    scope = Module()
    Core.eval(scope, :(module OtherAttr
    macro attr(tag, ex)
        esc(ex)
    end
    end))
    for name in (Expr(:., :OtherAttr, QuoteNode(attr)), GlobalRef(scope.OtherAttr, attr))
        ex = Expr(:macrocall, name, line, :tracked, :(identity(1)))
        @test isempty(select_joinpoints(ex, tracked).occurrences)
        woven = weave(ex, Aspect[])
        @test woven.args[end] == ex
        @test Core.eval(scope, woven) == 1
    end
end

@testset "An attribute macro bound in the weaving call is found at the latest world" begin
    tracked = PC(:call_function; pattern = :identity) & Tagged(:tracked)
    attr = Symbol("@attr")
    # Binding the macro and selecting in one call keeps the caller's world older
    # than the binding, as in a function that defines and weaves.
    function occurrences_after(setup)
        importer = Module(:AttrImporter)
        Core.eval(importer, setup)
        name = GlobalRef(importer, attr)
        ex = Expr(:macrocall, name, LineNumberNode(1), :tracked, :(identity(1)))
        length(select_joinpoints(ex, tracked).occurrences)
    end
    @test occurrences_after(:(using AspectWeaver)) == 1
    @test occurrences_after(:(const $attr = $(getfield(AspectWeaver, attr)))) == 1
end

@testset "Quoted attribute macros stay quoted data" begin
    data = :(@attr tracked identity(1))
    source = :(module M
    const data = $(Expr(:quote, data))
    end)
    preview = preview_weave(source, Aspect[])
    @test preview.changed == false
    unlined(ex) = Base.remove_linenums!(deepcopy(ex))
    @test unlined(preview.before) == unlined(preview.after)
    quoted = unlined(preview.before).args[1].args[3].args[1].args[1].args[2].args[1]
    @test quoted.args[1] === Symbol("@attr")
    @test quoted.args[3:end] == data.args[3:end]
    malformed = preview_weave(:(data = :(@attr)), Aspect[])
    @test malformed.changed == false
    config = AspConfig(preserve_module = true, newname_suffix = :W)
    scope = Module()
    Core.eval(scope, weave(source, Aspect[]; config))
    @test Meta.isexpr(scope.M.data, :macrocall)
    @test scope.M.data.args[1] === Symbol("@attr")
    @test scope.M.data.args[3:end] == data.args[3:end]
    @test scope.M.data == scope.MW.data
end

@testset "Attribute tags leave inner macros to the evaluating module" begin
    tracked = PC(:call_function; pattern = :identity) & Tagged(:tracked)
    before = @AdviceBefore(jp -> :(() -> push!(events, :before)))
    scope = Module()
    Core.eval(scope, :(using AspectWeaver))
    Core.eval(scope, quote
        expansions = Ref(0)
        macro user(x)
            expansions[] += 1
            esc(:($x + 1))
        end
        A = [10]
    end)
    cases = (
        (:(@attr tracked Base.@inbounds A[1]), :(Base.@inbounds A[1])),
        (:(@attr tracked identity(@user 1)), :(identity(@user 1))),
        (:(@attr tracked @attr second identity(@user 1)), :(identity(@user 1))),
        (:(@attr tracked @user 1), :(@user 1)),
        (:(identity(@attr tracked @user 1)), :(identity(@user 1)))
    )
    for (tagged, plain) in cases
        expected = Core.eval(scope, plain)
        count = scope.expansions[]
        woven = weave(tagged, Aspect[])
        @test scope.expansions[] == count
        @test Core.eval(scope, woven) == expected
        tagged == cases[1][1] || @test scope.expansions[] == count + 1
        Core.eval(scope, :(events = Symbol[]))
        woven = weave(tagged, [Aspect(tracked, before)])
        @test Core.eval(scope, woven) == expected
        selected = !isempty(select_joinpoints(tagged, tracked).occurrences)
        @test Core.eval(scope, :events) == (selected ? [:before] : Symbol[])
    end
    @test !isempty(select_joinpoints(cases[2][1], tracked).occurrences)

    # A macro that is not defined fails where the output is evaluated.
    woven = weave(:(@attr tracked @undefined_user_macro 1), Aspect[])
    err = try
        Core.eval(scope, woven)
        nothing
    catch caught
        caught
    end
    while err isa LoadError
        err = err.error
    end
    @test err isa UndefVarError

    # Malformed calls still fail while weaving.
    @test_throws ArgumentError weave(:(@attr "tag" f()), Aspect[])
    unsupported = (
        :(@attr tracked x),
        :(@attr tracked 1),
        :(@attr tracked),
        :(@attr),
        :(@attr tracked second f(1)),
        :(@attr target @attr other p),
        :(identity(@attr tracked x))
    )
    for ex in unsupported
        @test_throws "@attr tag ex" weave(ex, Aspect[])
        @test_throws ArgumentError weave(ex, Aspect[])
        @test_throws ArgumentError preview_weave(ex, Aspect[])
        err = try
            Core.eval(scope, ex)
            nothing
        catch caught
            caught
        end
        while err isa LoadError
            err = err.error
        end
        @test err isa ArgumentError
    end
end

@testset "Tagged kwdef structs behave as untagged" begin
    struct_of(tag) =
        tag ? :(@attr marked Base.@kwdef struct S9
            x::Int = 1
        end) : :(Base.@kwdef struct S9
            x::Int = 1
        end)
    probes = (
        nothing => :((S9().x, S9(x = 4).x, S9(4).x)),
        [IntroducedField(:(extra::Int = 3))] =>
            :((S9(4).x, S9(4).extra, S9(4, 5).extra))
    )
    for (output, probe) in probes
        introductions =
            isnothing(output) ? Introduction[] :
            [Introduction(PC(:struct; pattern = :S9), _ -> output)]
        run(tag) = Core.eval(
            Module(gensym(:TaggedKwdef)),
            weave(Expr(:block, struct_of(tag), probe), Aspect[]; introductions)
        )
        @test run(true) == run(false)
    end
end

@testset "Tagged blocks stay one top-level statement" begin
    # A tagged block carries its tag nodes among its arguments; the top-level
    # statement list keeps the block whole instead of flattening the tag nodes.
    init = quote
        events = Any[]
        f(x) = (push!(events, (:f, x)); x)
    end
    body = quote
        @attr tracked begin
            f(1)
            f(2)
        end
        @attr tracked (f(3); f(4))
    end
    before = @AdviceBefore(jp -> :(() -> push!(events, :before)))
    for (aspects, expected) in (
        (Aspect[], [(:f, 1), (:f, 2), (:f, 3), (:f, 4)]),
        (
            [Aspect(@PointcutCallFunction(:f), before)],
            [:before, (:f, 1), :before, (:f, 2), :before, (:f, 3), :before, (:f, 4)]
        )
    )
        result = run_fixture(
            (; init, body, observe = :(copy(events)));
            transform = ex -> public_weave(ex, aspects)
        )
        @test result.exception === nothing
        @test result.value == 4
        @test result.observation == expected
    end
end

@testset "The attr macro expanded by Julia is transparent" begin
    # Weaving reads the tag before expansion; expanded by Julia, the tag is metadata
    # only and the expression runs unchanged.
    @test macroexpand(@__MODULE__, :(@attr tracked f(1))) == :(f(1))
    @test (@attr tracked (1, 2)) == (1, 2)
    @test (@attr tracked @attr second (1, 2)) == (1, 2)
    err = try
        macroexpand(@__MODULE__, :(@attr "tag" f(1)))
    catch caught
        caught isa LoadError ? caught.error : caught
    end
    @test err isa ArgumentError
end

@testset "The compatibility package qualifies the attr macro" begin
    # `AspectJulia.@attr` names the same macro and is read before expansion.
    names_own = AspectWeaver.Weaving.names_own_macro
    macros = AspectWeaver.Weaving.aj_macros_to_expand
    for qualifier in (:AspectWeaver, :AspectJulia)
        @test names_own(Expr(:., qualifier, QuoteNode(Symbol("@attr"))), macros)
        @test names_own(
            Expr(:., Expr(:., qualifier, QuoteNode(:Weaving)), QuoteNode(Symbol("@attr"))),
            macros
        )
    end
    @test !names_own(Expr(:., :Other, QuoteNode(Symbol("@attr"))), macros)
    tagged = Expr(
        :macrocall,
        Expr(:., :AspectJulia, QuoteNode(Symbol("@attr"))),
        LineNumberNode(1),
        :hot,
        :(identity(1))
    )
    result = run_fixture(
        (;
            init = :(events = Any[]),
            body = Expr(:block, tagged),
            observe = :(copy(events))
        );
        transform = ex -> public_weave(
            ex,
            [
                Aspect(
                    @PointcutCallFunction(:identity) & Tagged(:hot),
                    @AdviceBefore(jp -> :(() -> push!(events, :hit)))
                )
            ]
        )
    )
    @test result.exception === nothing
    @test result.value == 1
    @test result.observation == [:hit]
end

@testset "Stacked attributes preserve metadata boundaries and include origins" begin
    W = AspectWeaver.Weaving
    function stack(tags, target; file = :stacked)
        for (i, tag) in enumerate(tags)
            target = Expr(:macrocall, Symbol("@attr"), LineNumberNode(i, file), tag, target)
        end
        target
    end
    for tags in (
        (:a, :b),
        (:a, :b, :a),
        (QuoteNode(:a), :b, QuoteNode(:a)),
        Tuple(Symbol(:tag_, i) for i = 1:128)
    )
        original = W.appendmeta(:existing, :(identity(7)))
        source = stack(tags, original)
        saved = deepcopy(source)
        prepared = W.prepare_source(source, pwd(), W.aj_macros_to_expand)
        @test W.ex_meta(prepared) ==
              unique([:existing; [t isa QuoteNode ? t.value : t for t in tags]])
        @test W.ex_args(prepared) == original.args[1:2]
        @test source == saved
        @test length(
            select_joinpoints(source, PC(:call_function) & Tagged(:a)).occurrences
        ) == (:a in W.ex_meta(prepared))
    end
    quoted = stack((:a, :b), Expr(:quote, stack((:inside, :data), :(identity(7)))))
    prepared = W.prepare_source(quoted, pwd(), W.aj_macros_to_expand)
    @test W.ex_meta(prepared) == [:a, :b]
    @test prepared.args[1] == quoted.args[4].args[4].args[1]
    opaque = stack(
        (:a, :b),
        Expr(
            :macrocall,
            Symbol("@opaque"),
            LineNumberNode(3),
            stack((:inner, :tag), :(identity(7)))
        )
    )
    prepared = W.prepare_source(opaque, pwd(), W.aj_macros_to_expand)
    @test W.ex_meta(prepared) == [:a, :b]
    @test W.ex_meta(prepared.args[3]) == [:inner, :tag]
    invalid = stack((Symbol("bad tag"), 1, :outer), :(identity(7)))
    message = try
        W.prepare_source(invalid, pwd(), W.aj_macros_to_expand)
        ""
    catch err
        sprint(showerror, err)
    end
    @test occursin("whitespace", message)
    mktempdir() do dir
        child = joinpath(dir, "child.jl")
        write(child, "identity(7)\n")
        parent = joinpath(dir, "parent.jl")
        source = stack((:inner, :outer), :(include("child.jl")); file = Symbol(parent))
        for statement in (true, false)
            included = W.IncludeRecord[]
            W.prepare_source(
                source,
                dir,
                W.aj_macros_to_expand;
                toplevel = statement,
                included,
                source = parent
            )
            @test length(included) == 1
            @test only(included).path == child
            @test only(included).from == parent
            @test only(included).line == 1
            @test only(included).mode == (statement ? :static : :runtime)
        end
    end
end

@testset "Attribute tags keep execution arguments and annotations" begin
    tag(ex, name = :tracked) = Expr(
        :macrocall,
        GlobalRef(AspectWeaver, Symbol("@attr")),
        LineNumberNode(1, :tagged_argument),
        name,
        ex
    )
    annotated(macroname, inner) = Expr(
        :macrocall,
        GlobalRef(Base, macroname),
        LineNumberNode(1, :tagged_argument),
        inner
    )
    capture = Aspect(
        PC(:execution_function; pattern = :work),
        @AdviceBeforeWithArgs(:typed, _ -> :(info -> push!(observed, info.args)))
    )
    run_definition(definition, call, aspects) = begin
        program =
            Expr(:toplevel, :(const observed = Any[]), definition, :(($call, observed)))
        Core.eval(Module(gensym(:TaggedArgument)), weave(program, aspects))
    end
    forms = (
        (:x, :(work(7)), 7, (7,)),
        (:(x::Int), :(work(7)), 7, (7,)),
        (Expr(:(=), :x, 5), :(work()), 5, (5,)),
        (Expr(:..., :x), :(work(7)), (7,), ((7,),)),
        (Expr(:(=), :(x::Int), 5), :(work()), 5, (5,)),
        (Expr(:..., :(x::Int)), :(work(7)), (7,), ((7,),))
    )
    for macroname in (Symbol("@nospecialize"), Symbol("@specialize")),
        (inner, call, value, args) in forms

        source(wrap) = Expr(:(=), Expr(:call, :work, wrap(annotated(macroname, inner))), :x)
        for wrap in (identity, tag, ex -> tag(tag(ex, :second)))
            @test run_definition(source(wrap), call, Aspect[]) == (value, Any[])
            result = run_definition(source(wrap), call, [capture])
            @test result == (value, [args])
        end
    end
    tagged_annotation = Expr(
        :function,
        Expr(:call, :work, tag(annotated(Symbol("@nospecialize"), :(x::Int)))),
        Expr(:block, :x)
    )
    specialization = Module(gensym(:TaggedSpecialization))
    Core.eval(specialization, weave(deepcopy(tagged_annotation), [capture]))
    Core.eval(specialization, :(const observed = Any[]))
    method = only(methods(Base.invokelatest(getfield, specialization, :work)))
    @test method.nospecialize == 1
    anonymous(wrap) =
        Expr(:function, Expr(:call, :work, wrap(Expr(:(::), :Int))), Expr(:block, 1))
    for wrap in (identity, tag, ex -> tag(tag(ex, :second)))
        @test run_definition(anonymous(wrap), :(work(7)), Aspect[]) == (1, Any[])
        @test run_definition(anonymous(wrap), :(work(7)), [capture]) == (1, [(7,)])
    end
    W = AspectWeaver.Weaving
    tagged_anonymous = W.pre_weave(pwd(), true)(tag(Expr(:(::), :Int)))
    named = W.name_execution_argument(tagged_anonymous)
    @test W.ex_args(named)[2] === :Int
    @test W.ex_args(named)[1] isa Symbol
    @test W.ex_meta(named) == [:tracked]
end
