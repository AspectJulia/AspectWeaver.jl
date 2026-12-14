xml_startup_snapshot(x) = x
xml_startup_snapshot(x::Expr) = Expr(x.head, xml_startup_snapshot.(x.args)...)
xml_startup_contains(x, payload) =
    x === payload || (x isa Expr && any(arg -> xml_startup_contains(arg, payload), x.args))

struct XMLStartupExtensionToken
    payload
end

struct XMLStartupExtensionKind <: AspectWeaver.Weaving.ExprType
    token::XMLStartupExtensionToken
    attributes::Vector{Symbol}
end

function AspectWeaver.extract(
    token::XMLStartupExtensionToken,
    parent = nothing,
    argindex = 1;
    do_callback = false
)
    XMLStartupExtensionKind(token, [:custom])
end

function AspectWeaver.to_xml(node::XMLStartupExtensionKind)
    xml = AspectWeaver.Weaving.EzXML.ElementNode("xml-startup-extension")
    xml["name"] = "extension"
    xml["attr"] = join(node.attributes, " ")
    xml
end

@testset "XML classification retains metadata identity" begin
    AJ = AspectWeaver
    payload = Ref(:original)
    body = Expr(:call, :identity, payload, AJ.Weaving.AttributeNode(:bodytag))
    range = Expr(:(=), :x, :xs)
    cases = (
        (Expr(:module, true, :Inner, body), AJ.Weaving.ModuleNode, 3),
        (Expr(:struct, false, :Box, body), AJ.Weaving.StructNode, 3),
        (Expr(:(=), Expr(:call, :work, :x), body), AJ.Weaving.IgnoreNode, 2),
        (Expr(:function, Expr(:call, :work, :x), body), AJ.Weaving.IgnoreNode, 2),
        (Expr(:function, Expr(:tuple, :x), body), AJ.Weaving.IgnoreNode, 2),
        (Expr(:macro, Expr(:call, :work, :x), body), AJ.Weaving.MacroDefinitionNode, 2),
        (Expr(:(->), :x, body), AJ.Weaving.IgnoreNode, 2),
        (Expr(:for, range, body), AJ.Weaving.StdForNode, 2),
        (Expr(:for, Expr(:block, range), body), AJ.Weaving.StdForNode, 2),
        (Expr(:generator, body, range), AJ.Weaving.GeneratorNode, 1)
    )
    for (plain, kind, childindex) in cases
        input = Expr(plain.head, plain.args..., AJ.Weaving.AttributeNode(:classified))
        original = xml_startup_snapshot(input)
        node = AJ.extract(input)
        @test node isa kind
        @test input == original
        @test payload[] === :original
        if hasproperty(node, :full_expr)
            @test node.full_expr !== input
            @test xml_startup_contains(node.full_expr, payload)
            @test node.attributes == [:classified]
        end
    end
    # Executable function bodies take the separate parent-aware classification path.
    parent =
        Expr(:function, Expr(:call, :work, :x), body, AJ.Weaving.AttributeNode(:definition))
    node = AJ.extract(body, parent, 2)
    @test node isa AJ.Weaving.FunctionDefinitionNode
    @test xml_startup_contains(node.body_expr, payload)
    @test node.attributes == [:definition]
end

@testset "Call arity parses all arguments before scanning positional fields" begin
    AJ = AspectWeaver
    callnode(args) =
        AJ.Weaving.FunctionCallNode(Expr(:call, :work, args...), :work, [], args, false, [])
    cases = (
        (Any[], 0),
        (Any[1, 2], 2),
        (Any[Expr(:parameters, Expr(:kw, :k, 2)), 1], 1),
        (Any[Expr(:parameters, Expr(:(...), :kwargs)), 1], 1),
        (Any[Expr(:kw, :k, 2)], 0),
        (Any[Expr(:(::), :x, :Int)], 1),
        (Any[Expr(:(...), :xs)], nothing),
        (Any[1, Expr(:(...), :xs), 2], nothing)
    )
    for (args, expected) in cases
        original = xml_startup_snapshot(Expr(:call, :work, args...))
        node = callnode(args)
        @test AJ.Weaving.static_argc(node) === expected
        xml = AJ.to_xml(node)
        if isnothing(expected)
            @test !haskey(xml, "argc")
        else
            @test xml["argc"] == string(expected)
        end
        @test Expr(:call, :work, args...) == original
    end
    # A positional splat must not hide a malformed later keyword; the first
    # malformed argument wins even when another malformed argument follows.
    for args in (
        Any[Expr(:(...), :xs), Expr(:kw), Expr(:(::))],
        Any[Expr(:kw), Expr(:(...), :xs), Expr(:(::))]
    )
        node = callnode(args)
        badindex = args[1].head == :kw ? 1 : 2
        err = try
            AJ.Weaving.static_argc(node)
            nothing
        catch caught
            caught
        end
        @test err isa BoundsError
        if err isa BoundsError
            @test err.a === node.arg_exprs[badindex].args
            @test isempty(err.a)
        end
    end
    # A malformed keyword inside a parameters block after a splat is also parsed.
    let node = callnode(Any[Expr(:parameters, Expr(:kw)), Expr(:(...), :xs)])
        @test_throws BoundsError AJ.Weaving.static_argc(node)
    end
    # Counting keeps no specs: it allocates less than collecting them would.
    wide = callnode(Any[Symbol(:a, i) for i = 1:64])
    count_allocations(node) = @allocations AJ.Weaving.static_argc(node)
    collect_allocations(node) =
        @allocations AJ.Weaving.parse_arguments(node.arg_exprs; context = :call)
    count_allocations(wide)
    collect_allocations(wide)
    @test AJ.Weaving.static_argc(wide) == 64
    @test count_allocations(wide) < collect_allocations(wide)
    # Keywords and a splat leave the argument vector untyped. Each argument is still
    # parsed, without boxing a spec or building the declaration's NamedTuple type, so
    # such a call allocates no more than the all-positional one.
    keywords = Expr(:parameters, (Expr(:kw, Symbol(:k, i), i) for i = 1:32)...)
    mixed = callnode(Any[keywords; Any[Symbol(:a, i) for i = 1:32]])
    splat = callnode(Any[Expr(:(...), :xs); Any[Symbol(:a, i) for i = 2:64]])
    count_allocations(mixed)
    count_allocations(splat)
    @test AJ.Weaving.static_argc(mixed) == 32
    @test AJ.Weaving.static_argc(splat) === nothing
    @test count_allocations(mixed) <= count_allocations(wide)
    @test count_allocations(splat) <= count_allocations(wide)
end

@testset "Index fields, XML, occurrence paths and extension dispatch" begin
    AJ = AspectWeaver
    payload = Ref(:identity)
    shared = Expr(:call, :identity, AJ.Weaving.AttributeNode(:hot), payload)
    token = XMLStartupExtensionToken(payload)
    input = Expr(
        :block,
        LineNumberNode(10, :first),
        shared,
        LineNumberNode(20, :second),
        shared,
        token
    )
    original = xml_startup_snapshot(input)
    index = AJ.Weaving.structure_index(input)
    @test Set(keys(index.occurrences)) == Set(["1", "2", "3"])
    @test first.(
        AJ.Weaving.selected_occurrences(
            index,
            "//call[@name='identity'][@attr='hot'][@argc='1']"
        )
    ) == [(2,), (4,)]
    @test AJ.Weaving.findpath(input, "(//call)[2]") == [(4,)]
    expected_locations = Dict(
        () => ("first", 10),
        (1,) => ("first", 10),
        (2,) => ("first", 10),
        (2, 1) => ("first", 10),
        (2, 2) => ("first", 10),
        (3,) => ("second", 20),
        (4,) => ("second", 20),
        (4, 1) => ("second", 20),
        (4, 2) => ("second", 20),
        (5,) => ("second", 20)
    )
    @test index.locations == expected_locations
    xml = AJ.Weaving.EzXML.findall("/*/*", index.doc)
    @test [(node.name, node["_ajid"]) for node in xml] == [("call", "1"), ("call", "2"), ("xml-startup-extension", "3")]
    for id in ("1", "2")
        @test index.occurrences[id][2].full_expr.args[2] === payload
    end
    extension = only(
        AJ.Weaving.selected_occurrences(
            index,
            "//xml-startup-extension[@name='extension'][@attr='custom']"
        )
    )
    @test extension[1] == (5,)
    @test extension[2].token === token
    @test extension[2].token.payload === payload
    @test input == original
    @test input.args[2] === input.args[4]
    @test payload[] === :identity
end

@testset "Unsupported classification and reusable transforms preserve order" begin
    AJ = AspectWeaver
    malformed = Expr(
        :block,
        LineNumberNode(12, :xml_source),
        Expr(:function, :unsupported, Expr(:block)),
        :(identity(2))
    )
    skipped = Any[]
    index = AJ.Weaving.structure_index(
        malformed;
        on_unsupported = (err, location) -> push!(skipped, (err, location))
    )
    @test length(skipped) == 1
    @test skipped[1][1] isa ArgumentError
    @test skipped[1][2].position == (2,)
    @test (skipped[1][2].file, skipped[1][2].line) == ("xml_source", 12)
    @test AJ.Weaving.findpath(:(identity(2)), "//call") == [()]
    @test first.(AJ.Weaving.selected_occurrences(index, "//call")) == [(3,)]
    @test_throws ArgumentError AJ.Weaving.structure_index(malformed)
    noop = @AdviceBefore(jp -> :(() -> nothing))
    aspect = Aspect(@PointcutCallFunction(:identity), noop)
    records = WeaveDiagnostic[]
    @test_throws ArgumentError weave(
        malformed,
        [aspect];
        strict = true,
        diagnostics = records
    )
    @test only(records).kind == :unsupported
    empty!(records)
    @test weave(malformed, [aspect]; strict = false, diagnostics = records) isa Expr
    @test getproperty.(records, :kind) == [:unsupported, :matched]

    seen = Any[]
    before = @AdviceBefore(jp -> begin
        push!(seen, (jp.name, copy(jp.original_arg_exprs)))
        :(() -> nothing)
    end)
    transform = AJ.Weaving.weaver([Aspect(@PointcutXPath("//call"), before)])
    first_input = :(outer(inner(1)))
    second_input = :(later(2))
    first_original = xml_startup_snapshot(first_input)
    second_original = xml_startup_snapshot(second_input)
    AJ.Weaving.emit(transform(first_input), :xml_first)
    AJ.Weaving.emit(transform(second_input), :xml_second)
    @test first.(seen) == [:inner, :outer, :later]
    @test seen[1][2] == [1]
    @test seen[2][2] == [:(inner(1))]
    @test seen[3][2] == [2]
    @test first_input == first_original
    @test second_input == second_original
end
