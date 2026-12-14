struct XMLInferenceToken
    payload
end

struct XMLInferenceKind <: AspectWeaver.Weaving.ExprType
    token::XMLInferenceToken
    label::Symbol
end

function AspectWeaver.extract(
    token::XMLInferenceToken,
    parent = nothing,
    argindex = 1;
    do_callback = false
)
    AspectWeaver.Weaving.ExprType[
        XMLInferenceKind(token, :first),
        XMLInferenceKind(token, :second)
    ]
end

function AspectWeaver.to_xml(node::XMLInferenceKind)
    xml = AspectWeaver.Weaving.EzXML.ElementNode("xml-inference-extension")
    xml["name"] = string(node.label)
    xml
end

@testset "Recursive index preserves nested occurrence identity and locations" begin
    AJ = AspectWeaver
    payload = Ref(:retained)
    attribute = AJ.Weaving.AttributeNode(:kept)
    shared = Expr(:call, :identity, payload, attribute)
    input = Expr(
        :block,
        LineNumberNode(10, :first),
        Expr(:block, shared),
        LineNumberNode(20, :second),
        shared
    )
    index = AJ.Weaving.structure_index(input)
    calls = AJ.Weaving.selected_occurrences(
        index,
        "//call[@name='identity'][@attr='kept'][@argc='1']"
    )
    @test first.(calls) == [(2, 1), (4,)]
    @test index.occurrences["1"][1] == (2, 1)
    @test index.occurrences["2"][1] == (4,)
    @test index.locations[(2, 1)] == ("first", 10)
    @test index.locations[(4,)] == ("second", 20)
    @test all(node.full_expr.args[2] === payload for (_, node) in calls)
    @test input.args[2].args[1] === input.args[4] === shared
    @test shared.args[2] === payload
    @test shared.args[3] === attribute
    @test payload[] === :retained
end

@testset "Multiple classifications retain XML parent and extension order" begin
    AJ = AspectWeaver
    payload = Ref(:retained)
    piped = Expr(:call, :|>, Expr(:call, :inner, payload), :outer)
    index = AJ.Weaving.structure_index(piped)
    @test [
        (node.name, node["name"], node["_ajid"]) for
        node in AJ.Weaving.EzXML.findall("/*/*", index.doc)
    ] == [("call", "|>", "1"), ("call", "outer", "2")]
    @test first.(
        AJ.Weaving.selected_occurrences(index, "/*/call[@name='|>']/call[@name='inner']")
    ) == [(2,)]
    @test isempty(AJ.Weaving.selected_occurrences(index, "/*/call[@name='outer']/call"))
    @test [index.occurrences[string(i)][1] for i = 1:3] == [(), (), (2,)]
    @test index.occurrences["3"][2].full_expr.args[2] === payload

    token = XMLInferenceToken(payload)
    extended = Expr(:call, :container, token)
    custom = AJ.Weaving.structure_index(extended)
    nodes = AJ.Weaving.EzXML.findall(
        "/*/call[@name='container']/xml-inference-extension",
        custom.doc
    )
    @test [(node["name"], node["_ajid"]) for node in nodes] == [("first", "2"), ("second", "3")]
    @test [custom.occurrences[string(i)][1] for i = 1:3] == [(), (2,), (2,)]
    @test custom.occurrences["2"][2].token === token
    @test custom.occurrences["3"][2].token === token
    @test custom.occurrences["2"][2].token.payload === payload
    @test extended.args[2] === token
end

@testset "Binding and quoted code preserve unsupported callback boundaries" begin
    AJ = AspectWeaver
    bad = Expr(:function, :unsupported, Expr(:block))
    body = Expr(:block, Expr(:quote, bad), Expr(:inert, bad), bad)
    binding = Expr(:(=), :bound, Expr(:call, :init))
    input = Expr(
        :block,
        LineNumberNode(10, :first),
        Expr(:let, binding, body),
        LineNumberNode(20, :second),
        bad
    )
    skipped = Any[]
    index = AJ.Weaving.structure_index(
        input;
        on_unsupported = (err, loc) -> push!(skipped, (err, loc))
    )
    @test first.(AJ.Weaving.selected_occurrences(index, "//call[@name='init']")) ==
          [(2, 1, 2)]
    @test isempty(AJ.Weaving.selected_occurrences(index, "//assign"))
    @test [loc.position for (_, loc) in skipped] == [(2, 2, 3), (4,)]
    @test [(loc.file, loc.line) for (_, loc) in skipped] == [("first", 10), ("second", 20)]
    @test all(err isa ArgumentError for (err, _) in skipped)
    @test [err.msg for (err, _) in skipped] == fill("Unsupported function signature: unsupported", 2)
    @test_throws ArgumentError AJ.Weaving.structure_index(input)
    # XML construction errors must propagate; the classification callback only
    # handles Unsupported ArgumentErrors from extract.
    @test_throws BoundsError AJ.Weaving.structure_index(
        Expr(:call, :work, Expr(:kw));
        on_unsupported = (err, loc) -> push!(skipped, (err, loc))
    )
    @test length(skipped) == 2
    @test input.args[2].args[1] === binding
    @test input.args[2].args[2] === body
    @test body.args[1].args[1] ===
          body.args[2].args[1] ===
          body.args[3] ===
          input.args[4] ===
          bad
end
