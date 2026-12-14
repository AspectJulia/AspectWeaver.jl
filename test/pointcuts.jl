@testset "Pointcut dispatch" begin
    @test AspectWeaver.to_xpath(@PointcutExecutionFunction(:f)) == "//function[@name='f']"
end

@testset "XPath literals split on the less frequent quote" begin
    W = AspectWeaver.Weaving
    @test W.xpath_literal("") == "''"
    @test W.xpath_literal("a\"b") == "'a\"b'"
    @test W.xpath_literal("a'b") == "\"a'b\""
    # A tie keeps the `'` split.
    @test W.xpath_literal("a'b\"c") == "concat('a',\"'\",'b\"c')"
    @test W.xpath_literal("'\"\"") == "concat('',\"'\",'\"\"')"
    @test W.xpath_literal("a''b\"c") == "concat(\"a''b\",'\"',\"c\")"
    heavy = repeat("a'", 1000) * "b\"c"
    @test W.xpath_literal(heavy) == "concat(\"" * repeat("a'", 1000) * "b\",'\"',\"c\")"
    @test W.xpath_literal(SubString(heavy, 1)) == W.xpath_literal(heavy)
    # Selection on the XML index matches the walk for names with both quote kinds,
    # including one that `concat` with one argument per `'` cannot express.
    names = [heavy, "x'\"y", "x\"\"'y", "plain"]
    input = Expr(:block, (Expr(:call, Symbol("f", n, "g"), 1) for n in names)...)
    for pattern in (heavy, "'\"", "\"\"'", "x'")
        pc = W.PointcutCallFunction(pattern)
        xml = W.selected_occurrences(W.structure_index(input), pc)
        plan = W.WalkPlan()
        @test W.plan_pointcut!(plan, pc)
        walk = W.selected_occurrences(W.structure_index(input; plan), pc)
        @test first.(xml) == first.(walk)
        @test !isempty(xml)
    end
end

@testset "XPath literals nest concat beyond the libxml2 argument limit" begin
    W = AspectWeaver.Weaving
    E = AspectWeaver.Weaving.EzXML
    # Values whose flat `concat` stays within the limit keep the flat form.
    within = repeat("'\"", 400) * "x"
    @test W.xpath_literal(within) ==
          "concat(" * join(("'" * p * "'" for p in split(within, '\'')), ",\"'\",") * ")"
    # 993 flat arguments are the most the XML index evaluates; one more quote nests.
    edge = repeat("'\"", 496)
    @test W.xpath_literal(edge) ==
          "concat(" * join(("'" * p * "'" for p in split(edge, '\'')), ",\"'\",") * ")"
    @test startswith(W.xpath_literal(edge * "'\""), "concat(concat('',\"'\",'\"',")
    # 2k+1 flat arguments for k of each quote; libxml2 rejects about 996.
    for value in (
        repeat("'\"", 600) * "x",
        "y" * repeat("\"'", 700),
        repeat("'\"a", 5000),
        repeat("\"'", 20000)
    )
        literal = W.xpath_literal(value)
        doc = E.XMLDocument()
        root = E.ElementNode("r")
        E.setroot!(doc, root)
        root["v"] = value
        @test length(E.findall("/r[@v=$literal]", doc)) == 1
        root["v"] = value * "-"
        @test isempty(E.findall("/r[@v=$literal]", doc))
    end
    # Selection on the XML index matches the walk for such names.
    names = [repeat("'\"", 600), repeat("'\"", 600) * "z", "plain'\""]
    input = Expr(:block, (Expr(:call, Symbol("f", n, "g"), 1) for n in names)...)
    for pattern in (repeat("'\"", 600), repeat("'\"", 600) * "z", "'\"")
        pc = W.PointcutCallFunction(pattern)
        xml = W.selected_occurrences(W.structure_index(input), pc)
        plan = W.WalkPlan()
        @test W.plan_pointcut!(plan, pc)
        walk = W.selected_occurrences(W.structure_index(input; plan), pc)
        @test first.(xml) == first.(walk)
        @test !isempty(xml)
    end
end
