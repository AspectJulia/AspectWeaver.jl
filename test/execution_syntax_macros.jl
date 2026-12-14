@testset "Syntax execution exports and argument conditions" begin
    selectors = (
        (
            args -> @PointcutExecutionDoBlock(args),
            :PointcutExecutionDoBlock,
            :PCExecDoBlock,
            "do"
        ),
        (
            args -> @PointcutExecutionArrow(args),
            :PointcutExecutionArrow,
            :PCExecArrow,
            "arrow"
        ),
        (
            args -> @PointcutExecutionAnonymousFunction(args),
            :PointcutExecutionAnonymousFunction,
            :PCExecAnonFunc,
            "anonymous-function"
        )
    )
    aliases = (@PCExecDoBlock(), @PCExecArrow(), @PCExecAnonFunc())
    omitted = (
        @PointcutExecutionDoBlock(),
        @PointcutExecutionArrow(),
        @PointcutExecutionAnonymousFunction()
    )
    cases = (
        (nothing, "", true),
        (nothing, "x,y", true),
        ([], "", true),
        ([], "x", false),
        ([AAny(:x)], "x", true),
        ([AAny(:x)], "y", false),
        ([AAny()], "x::Int", true),
        ([AAny()], "x,y", false),
        ([AType(:Int)], "x::Int", true),
        ([AType(:Int)], "x::Float64", false),
        ([AType(:(Vector{Int}))], "x :: Vector{ Int }", true),
        ([AType(:(Vector{Int}))], "x::Vector{Float64}", false),
        ([AAny(hasdefault = true)], "x=1", true),
        ([AAny()], "x=1", false),
        ([AAny(:x), VAAny(:xs)], "x,xs...", true),
        ([AAny(:x), VAAny(:xs)], "x,xs", false),
        ([AAny(:x), VAType(:Int)], "x,xs::Int...", true),
        ([KAAny(:key)], "; key", true),
        ([KAAny(:key)], "key", false),
        ([KAType(:Int, :key; hasdefault = true)], "; key::Int=1", true),
        ([KAType(:Int, :key; hasdefault = true)], "; key::Int", false),
        ([KVAAny(:kwargs)], "; kwargs...", true),
        ([KVAAny(:kwargs)], "; kwargs", false),
        ([KAAny(:a), KAAny(:b)], "; b,a", true),
        ([AAny], "x", true)
    )
    generated_names = Symbol[]
    for (i, (make, fullname, alias, syntax)) in enumerate(selectors)
        append!(generated_names, [Symbol("@", fullname), Symbol("@", alias)])
        @test all(n -> n in names(AspectWeaver), generated_names)
        @test AspectWeaver.to_xpath(make(nothing)) == "//function[@syntax='$syntax']"
        @test AspectWeaver.to_xpath(aliases[i]) ==
              AspectWeaver.to_xpath(omitted[i]) ==
              AspectWeaver.to_xpath(make(nothing))
        @test !isempty(sprint(show, make([])))
        kind = Dict(
            "do" => "execution_do_block",
            "arrow" => "execution_arrow",
            "anonymous-function" => "execution_anonymous_function"
        )[syntax]
        @test occursin(
            "PC(:$kind; args=nothing",
            AspectWeaver.Weaving.debug_marker_text(make(nothing))
        )
        for (conditions, declaration, expected) in cases
            tuple_declaration = isempty(declaration) ? "" : declaration * ","
            arrow = Meta.parse("(" * tuple_declaration * ") -> 1")
            definition =
                syntax == "anonymous-function" ?
                Meta.parse("function (" * tuple_declaration * ")\n1\nend") :
                syntax == "do" ? Expr(:do, :(consume()), arrow) : arrow
            input = Expr(:block, :(named(x) = x), definition)
            original = deepcopy(input)
            condition_original = sprint(show, conditions)
            pc = make(conditions)
            index = AspectWeaver.Weaving.structure_index(input)
            @test length(
                AspectWeaver.Weaving.selected_occurrences(index, AspectWeaver.to_xpath(pc))
            ) == Int(expected)
            generated = Ref(0)
            advice = @AdviceBefore(
                jp -> (generated[] += 1; @test jp.name === nothing; :(() -> nothing))
            )
            public_weave(input, [Aspect(pc, advice)])
            @test generated[] == Int(expected)
            @test input == original
            @test sprint(show, conditions) == condition_original
        end
        for invalid in ([:x], [1], 1, :name, [() -> :invalid])
            failure(f) =
                try
                    f()
                    nothing
                catch err
                    typeof(err)
                end
            @test failure(() -> make(invalid)) !== nothing
            @test failure(() -> make(invalid)) ==
                  failure(() -> @PointcutExecutionFunction(:f, invalid))
        end
    end
    @test length(unique(generated_names)) == 6
    @test_throws ArgumentError AAny("x")
    # Dedicated APIs have one optional argument and cannot accept a name/args pair.
    for fullname in (
        :PointcutExecutionDoBlock,
        :PointcutExecutionArrow,
        :PointcutExecutionAnonymousFunction
    )
        invocation =
            Expr(:macrocall, Symbol("@", fullname), LineNumberNode(1), QuoteNode(:name), [])
        failure = try
            macroexpand(@__MODULE__, invocation)
            nothing
        catch err
            err
        end
        @test failure isa MethodError
    end
end

@testset "Dedicated syntax selectors equal XPath on mixed nested bodies" begin
    fixture = (
        init = :(events=Any[]),
        body = quote
            named(x) = x + 100
            arrow = x -> x + 1
            anonymous = function (x)
                x * 2
            end
            a = arrow(2)
            b = anonymous(3)
            c = map([4]) do x
                inner = function (y)
                    y + 1
                end
                map([x]) do y
                    (z -> inner(z))(y)
                end
            end
            (a, b, c, named(1))
        end,
        observe = :(copy(events))
    )
    original = deepcopy(fixture.body)
    plain = run_fixture(fixture)
    @test plain.exception === nothing
    index = AspectWeaver.Weaving.structure_index(fixture.body)
    for (pc, syntax, count) in (
        (@PointcutExecutionDoBlock(), "do", 2),
        (@PointcutExecutionArrow(), "arrow", 2),
        (@PointcutExecutionAnonymousFunction(), "anonymous-function", 2)
    )
        xpath = "//function[@syntax='$syntax']"
        selected =
            AspectWeaver.Weaving.selected_occurrences(index, AspectWeaver.to_xpath(pc))
        @test first.(selected) == AspectWeaver.Weaving.findpath(fixture.body, xpath)
        @test length(selected) == count
        @test all(item -> last(item).name === nothing, selected)
        for layout in (:mutable, :typed)
            all_metadata = Any[]
            results = map((pc, @PointcutXPath(xpath))) do selector
                metadata = Any[]
                generator =
                    jp -> begin
                        push!(
                            metadata,
                            (
                                jp.name,
                                deepcopy(jp.original_full_expr),
                                deepcopy(jp.original_arg_exprs),
                                deepcopy(jp.original_body_expr)
                            )
                        )
                        :(
                            info -> push!(
                                events,
                                (info.args[1], info.args isa Tuple, isempty(info.kargs))
                            )
                        )
                    end
                advice =
                    layout == :typed ? @AdviceBeforeWithArgs(:typed, generator) :
                    @AdviceBeforeWithArgs(:mutable, generator)
                records = WeaveDiagnostic[]
                result = run_fixture(
                    fixture;
                    transform = ex -> weave(
                        ex,
                        [Aspect(selector, advice)];
                        diagnostics = records
                    )
                )
                @test result.exception === nothing
                @test result.value == plain.value
                @test result.input_unchanged
                @test length(metadata) == count
                @test only(records).kind == :matched
                @test only(records).selected_count == only(records).applied_count == count
                @test getproperty.(only(records).locations, :position) == first.(selected)
                push!(all_metadata, metadata)
                result.observation
            end
            @test results[1] == results[2]
            @test all_metadata[1] == all_metadata[2]
            @test all(item -> item[2] == (layout == :typed) && item[3], results[1])
        end
    end
    @test fixture.body == original
end

@testset "Dedicated selector locations, generator failures and mutable identity" begin
    for (pc, expression, fullname) in (
        (@PointcutExecutionDoBlock(), :(map([input]) do x
            ;x;
        end), "PC(:execution_do_block;"),
        (@PointcutExecutionArrow(), :(g=x -> x; g(input)), "PC(:execution_arrow;"),
        (
            @PointcutExecutionAnonymousFunction(),
            :(g=function (x)
                x
            end;
            g(input)),
            "PC(:execution_anonymous_function;"
        )
    )
        input = Expr(
            :toplevel,
            LineNumberNode(17, Symbol("syntax-source.jl")),
            Base.remove_linenums!(deepcopy(expression))
        )
        records = WeaveDiagnostic[]
        weave(input, [Aspect(pc, @AdviceNothing())]; diagnostics = records)
        @test only(only(records).locations).file == "syntax-source.jl"
        @test only(only(records).locations).line == 17
        @test pc.file == @__FILE__
        @test pc.line > 0
        @test occursin(
            "execution_syntax_macros.jl:$(pc.line)",
            AspectWeaver.Weaving.debug_marker_text(pc)
        )
        invalid = try
            weave(input, [Aspect(pc, @AdviceBefore(jp -> 42))])
            nothing
        catch err
            err
        end
        @test invalid isa ArgumentError
        @test occursin(fullname, sprint(showerror, invalid))
        @test occursin("execution_syntax_macros.jl", sprint(showerror, invalid))
        sentinel = ErrorException("syntax generator sentinel")
        caught = try
            weave(input, [Aspect(pc, @AdviceBefore(jp -> throw(sentinel)))])
            nothing
        catch err
            err
        end
        @test caught === sentinel
        for layout in (:mutable, :typed)
            fixture = (
                init = :(events=Any[]; input=[2, 3]),
                body = expression,
                observe = :(copy(events))
            )
            generator = jp -> :(info -> begin
                push!(events, info.args[1] === input)
                info.args[1][1] = 9
            end)
            advice =
                layout == :typed ? @AdviceBeforeWithArgs(:typed, generator) :
                @AdviceBeforeWithArgs(:mutable, generator)
            result = run_fixture(
                fixture;
                transform = ex -> public_weave(ex, [Aspect(pc, advice)])
            )
            @test result.exception === nothing
            @test result.observation == [true]
            @test result.input_unchanged
            @test Core.eval(result.scope, :input) == [9, 3]
        end
    end
end

@testset "Eight existing pointcut APIs retain selectors and aliases" begin
    input = quote
        f(x) = x
        f(2)
        x = 1
        a[1] = 2
        obj.value = 3
        module M end
        struct S end
    end
    original = deepcopy(input)
    for (pc, alias, xpath) in (
        (
            @PointcutExecutionFunction(:f, [AAny(:x)]),
            @PCExecFunc(:f, [AAny(:x)]),
            "//function[@name='f'][@argcount='1'][@arg1_kind='normal'][@arg1_variadic='false'][@arg1_default='false'][@arg1_name='x']"
        ),
        (@PointcutCallFunction(:f, 1), @PCCallFunc(:f, 1), "//call[@name='f'][@argc='1']"),
        (@PointcutAssignment(:x), @PCAssign(:x), "//assign[@name='x']"),
        (@PointcutAssignmentArray(:a), @PCAssignArr(:a), "//assign[@name='a'][@ref='%[]']"),
        (
            @PointcutAssignmentStruct(:obj),
            @PCAssignStruct(:obj),
            "//assign[@name='obj'][contains(@ref, '%.')]"
        ),
        (@PointcutModule(:M), @PCModule(:M), "//module[@name='M'][not(@bare)]"),
        (@PointcutStruct(:S), @PCStruct(:S), "//struct[@name='S'][not(@mutable)]")
    )
        @test AspectWeaver.to_xpath(pc) == AspectWeaver.to_xpath(alias) == xpath
        for selector in (pc, alias)
            records = WeaveDiagnostic[]
            weave(input, [Aspect(selector, @AdviceNothing())]; diagnostics = records)
            @test only(records).selected_count == only(records).applied_count == 1
            @test only(records).kind == :matched
            @test input == original
        end
    end
    # Retain the historical empty-String match for anonymous functions.
    anonymous = Expr(:block, :(x -> x), :(function (x)
        ;x;
    end))
    @test length(
        AspectWeaver.Weaving.findpath(
            anonymous,
            AspectWeaver.to_xpath(@PointcutExecutionFunction(""))
        )
    ) == 2
end
