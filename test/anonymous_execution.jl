@testset "Anonymous execution selects bodies and preserves signatures" begin
    for definition in (
        :(g = x -> x+1),
        :(g = function (x)
            x+1
        end),
        :(g = () -> 4),
        :(g = function ()
            4
        end),
        :(g = (::Int) -> 4)
    )
        noarg = definition.args[2].args[1] == Expr(:tuple)
        fixture=(
            init = :(events=Any[]),
            body = Expr(:block, definition, noarg ? :(g()) : :(g(3))),
            observe = :(copy(events))
        )
        plain=run_fixture(fixture)
        count=Ref(0)
        before=@AdviceBefore(
            jp -> (count[]+=1; @test jp.name === nothing; :(() -> push!(events, :before)))
        )
        running=@AdviceAfterReturning(jp -> :(value -> push!(events, (:running, value))))
        result=run_fixture(
            fixture;
            transform = ex -> public_weave(
                ex,
                [Aspect(@PointcutXPath("//function[not(@name)]"), before & running)]
            )
        )
        @test result.exception === nothing
        @test result.value === plain.value
        @test result.observation == [:before, (:running, plain.value)]
        @test result.input_unchanged
        @test count[] == 1
    end
    fixture=(init = :(events=Any[]), body = :(map([2, 3]) do x
        ;x+1;
    end), observe = :(copy(events)))
    advice=@AdviceBeforeWithArgs(:mutable, jp -> :(info -> push!(events, info.args[1])))
    result=run_fixture(
        fixture;
        transform = ex ->
            public_weave(ex, [Aspect(@PointcutXPath("//function[not(@name)]"), advice)])
    )
    @test result.value == [3, 4]
    @test result.observation == [2, 3]
    @test result.exception === nothing
end

@testset "Single typed anonymous arguments and where signatures follow Julia" begin
    definitions=(
        :(g = (::Int) -> 4),
        :(g = (x::Int) -> x+1),
        :(g = function (::Int)
            4
        end),
        :(g = ((::T) where T) -> T),
        :(g = ((x::T) where T) -> (x, T)),
        :(g = ((::T,) where T) -> T),
        :(g = function (::T) where T
            ;T
        end),
        :(g = function (x::T) where T
            ;(x, T)
        end)
    )
    declarations=(:(::Int), :(x::Int), :(::Int), :(::T), :(x::T), :(::T), :(::T), :(x::T))
    for (index, definition) in enumerate(definitions),
        layout in (:noarg, :mutable, :typed, :mixed),
        input in (3, "text")

        fixture=(
            init = :(events=Any[]),
            body = Expr(:block, definition, :(g($input))),
            observe = :(copy(events))
        )
        plain=run_fixture(fixture)
        generated=Ref(0)
        metadata=Any[]
        pc=@PointcutXPath("//function[not(@name)]")
        aspects=Aspect[]
        if layout == :noarg
            before=@AdviceBefore(jp -> begin
                generated[]+=1
                push!(metadata, deepcopy(jp.original_arg_exprs))
                :(() -> push!(events, :before))
            end)
            push!(aspects, Aspect(pc, before))
        else
            for kind in (layout == :mixed ? (:mutable, :typed) : (layout,))
                before=AspectWeaver.Advices(
                    before = AspectWeaver.Weaving.AdviceWithArgs(
                        jp -> begin
                            generated[]+=1
                            push!(metadata, deepcopy(jp.original_arg_exprs))
                            :(
                                info -> push!(
                                    events,
                                    (
                                        $(QuoteNode(kind)),
                                        info.args[1],
                                        info.args isa Tuple,
                                        isempty(info.kargs)
                                    )
                                )
                            )
                        end,
                        kind
                    )
                )
                push!(aspects, Aspect(pc, before))
            end
        end
        result=run_fixture(fixture; transform = ex -> public_weave(ex, aspects))
        # Int declarations reject String; where-bound declarations accept both.
        if index <= 3 && input isa String
            @test plain.exception isa MethodError
        else
            @test plain.exception === nothing
        end
        @test result.exception_type === plain.exception_type
        @test result.value == plain.value
        expected=plain.exception !== nothing ? Any[] :
                 layout == :noarg ? [:before] :
                 [
            (kind, input, kind == :typed, true) for
            kind in (layout == :mixed ? (:mutable, :typed) : (layout,))
        ]
        @test result.observation == expected
        @test result.input_unchanged
        @test generated[] == (layout == :mixed ? 2 : 1)
        @test metadata == [[declarations[index]] for _ = 1:generated[]]
    end
end

@testset "Anonymous native-invalid return annotations remain invalid" begin
    # Older Julia rejects this syntax during parsing; construct its AST so both
    # versions can compare the native rejection with the woven rejection.
    for arg in (:x, Expr(:tuple, :x, :y)),
        wrap in (false, true),
        layout in (:mutable, :typed)

        signature=Expr(:(::), Expr(:tuple, arg), :Int)
        wrap && (signature=Expr(:where, signature, :T))
        definition=Expr(:(=), :g, Expr(:function, signature, Expr(:block, 1)))
        fixture=(init = :(events=Any[]), body = definition, observe = :(copy(events)))
        plain=run_fixture(fixture)
        before=AspectWeaver.Advices(
            before = AspectWeaver.Weaving.AdviceWithArgs(
                jp -> :(info -> push!(events, :before)),
                layout
            )
        )
        result=run_fixture(
            fixture;
            transform = ex -> public_weave(
                ex,
                [Aspect(@PointcutXPath("//function[not(@name)]"), before)]
            )
        )
        @test plain.exception isa ErrorException
        @test result.exception_type === plain.exception_type
        @test result.observation == []
        @test result.input_unchanged
    end
end

@testset "Anonymous execution WithArgs layouts, defaults and tuple bindings" begin
    for layout in (:mutable, :typed), form in (:arrow, :function, :do)
        signature=Expr(
            :tuple,
            :((x, y)::Vector{Int}),
            :(::Int),
            Expr(:kw, :z, 7),
            Expr(:parameters, Expr(:kw, :k, 8))
        )
        body=quote
            x+=1
            captured=() -> (x, y)
            (x+y+z+k, captured())
        end
        # Parameter nodes precede positional declarations in native tuple signatures.
        signature=Expr(:tuple, signature.args[end], signature.args[1:(end-1)]...)
        definition=Expr(form == :function ? :function : :(->), signature, body)
        if form == :do
            definition=:(map([input]) do (x, y)
                ;x+y;
            end)
            code=definition
        else
            code=Expr(
                :block,
                Expr(:(=), :g, definition),
                :(g(input, 3)),
                :(g(input, 3, 9; k = 10))
            )
        end
        fixture=(
            init = :(events=Any[]; input=[2, 3]),
            body = code,
            observe = :(copy(events))
        )
        plain=run_fixture(fixture)
        @test plain.exception === nothing
        selected=@PointcutXPath("//function[not(@name)][@argcount>='1']")
        before=AspectWeaver.Advices(
            before = AspectWeaver.Weaving.AdviceWithArgs(
                jp -> :(info -> push!(events, (info.args[1] === input, info))),
                layout
            )
        )
        result=run_fixture(
            fixture;
            transform = ex -> public_weave(ex, [Aspect(selected, before)])
        )
        @test result.exception === nothing
        @test result.value == plain.value
        @test result.input_unchanged
        @test all(first, result.observation)
        @test length(result.observation) == (form == :do ? 1 : 2)
        @test all(
            e -> layout == :typed ? e[2].args isa Tuple : e[2].args isa Vector,
            result.observation
        )
    end
end

@testset "Anonymous execution return conversion, finally and exception priority" begin
    for layout in (:mutable, :typed), failure in (:none, :body, :finally, :conversion)
        fixture=(
            init = quote
                events=Any[]
                problem=ErrorException("body")
                finalproblem=ErrorException("finally")
            end,
            body = quote
                g=function ((x, y),)
                    try
                        $(failure == :body) && throw(problem)
                        return convert(Int, $(failure == :conversion ? 1.5 : 5))
                    finally
                        push!(events, :finally)
                        $(failure == :finally) && throw(finalproblem)
                    end
                end
                g((2, 3))
            end,
            observe = :(copy(events))
        )
        plain=run_fixture(fixture)
        counts=Dict{Symbol, Int}()
        gen(kind, code) = jp -> (counts[kind] = get(counts, kind, 0)+1; code)
        before=AspectWeaver.Advices(
            before = AspectWeaver.Weaving.AdviceWithArgs(
                gen(:before, :(info -> push!(events, :before))),
                layout
            )
        )
        running=@AdviceAfterReturning(
            gen(:running, :(value -> push!(events, (:running, value))))
        )
        throwing=AspectWeaver.Advices(
            after_throwing = AspectWeaver.Weaving.AdviceWithArgs(
                gen(:throwing, :((err, info) -> push!(events, (:throwing, typeof(err))))),
                layout
            )
        )
        after=@AdviceAfter(gen(:after, :(() -> push!(events, :after))))
        result=run_fixture(
            fixture;
            transform = ex -> public_weave(
                ex,
                [
                    Aspect(
                        @PointcutXPath("//function[not(@name)]"),
                        before & running & throwing & after
                    )
                ]
            )
        )
        @test result.exception_type === plain.exception_type
        @test result.value === plain.value
        @test result.observation == [
            :before,
            :finally,
            failure == :none ? (:running, 5) : (:throwing, plain.exception_type),
            :after
        ]
        @test counts == Dict(:before=>1, :running=>1, :throwing=>1, :after=>1)
        @test result.input_unchanged
    end
end

@testset "Anonymous argument shadowing and nested mutable capture" begin
    fixture=(
        init = :(events=Any[]),
        body = quote
            function outer(x)
                g=((x, y),) -> begin
                    bump=() -> (x+=1)
                    bump()
                    (x, y)
                end
                (g([2, 3]), x)
            end
            outer(80)
        end,
        observe = :(copy(events))
    )
    for layout in (:mutable, :typed)
        advice=AspectWeaver.Advices(
            before = AspectWeaver.Weaving.AdviceWithArgs(jp -> :(info -> nothing), layout)
        )
        result=compare_fixture(
            fixture;
            transform = ex -> public_weave(
                ex,
                [Aspect(@PointcutXPath("//function[not(@name)]"), advice)]
            )
        )
        @test result.transformed.value == ((3, 3), 80)
        @test result.transformed.input_unchanged
    end
end

@testset "Anonymous entry evaluation, defaults and varargs follow Julia" begin
    for form in (:function, :(->)), layout in (:mutable, :typed), bad in (false, true)
        init=quote
            events=Any[]
            input=[2, 3]
            x=19
            struct Input end
            function Base.iterate(::Input, state = 1)
                push!(events, (:iterate, state))
                $(bad) && state == 2 && error("entry")
                (state, state+1)
            end
        end
        signature=Expr(:tuple, Expr(:tuple, :x, :y), Expr(:kw, :z, :x), Expr(:..., :rest))
        body=:(push!(events, :body); (x, y, z, rest))
        fixture=(
            init = init,
            body = Expr(:block, Expr(:(=), :g, Expr(form, signature, body)), :(g(Input()))),
            observe = :(copy(events))
        )
        plain=run_fixture(fixture)
        before=AspectWeaver.Advices(
            before = AspectWeaver.Weaving.AdviceWithArgs(
                jp -> :(info -> push!(events, :before)),
                layout
            )
        )
        after=@AdviceAfter(jp -> :(() -> push!(events, :after)))
        result=run_fixture(
            fixture;
            transform = ex -> public_weave(
                ex,
                [Aspect(@PointcutXPath("//function[not(@name)]"), before & after)]
            )
        )
        @test result.exception_type === plain.exception_type
        @test result.value == plain.value
        expected=copy(plain.observation)
        if !bad
            insert!(expected, length(expected), :before)
            push!(expected, :after)
            @test result.value == (1, 2, 19, ())
        end
        @test result.observation == expected
        @test result.input_unchanged
    end
end

@testset "Anonymous mixed metadata and exit failures retain priority" begin
    fixture=(
        init = :(events=Any[];
        bodyerror=ErrorException("body");
        exiterror=ErrorException("exit")),
        body = quote
            g=x -> throw(bodyerror)
            g(2)
        end,
        observe = :(copy(events))
    )
    mutable=@AdviceBeforeWithArgs(
        :mutable,
        jp -> :(info -> push!(events, info.args isa Vector))
    )
    typed=@AdviceBeforeWithArgs(:typed, jp -> :(info -> push!(events, info.args isa Tuple)))
    throwing=@AdviceAfterThrowingWithArgs(
        :typed,
        jp -> :((err, info) -> begin
            push!(events, err === bodyerror)
            throw(exiterror)
        end)
    )
    after=@AdviceAfter(jp -> :(() -> push!(events, :after)))
    pc=@PointcutXPath("//function[not(@name)]")
    result=run_fixture(
        fixture;
        transform = ex ->
            public_weave(ex, [Aspect(pc, mutable & throwing & after), Aspect(pc, typed)])
    )
    @test result.exception === Core.eval(result.scope, :exiterror)
    @test result.observation == [true, true, true, :after]
    @test result.input_unchanged
end

@testset "A lone typed destructured arrow argument is one declaration" begin
    init = quote
        events = Any[]
        seen = Any[]
        struct Traced end
        function Base.iterate(::Traced, state = 1)
            push!(events, (:iterate, state))
            state <= 2 ? (state, state + 1) : nothing
        end
        traced = Traced()
        named = (a = 1, b = 2)
    end
    definitions = (
        (:(g = ((x, y)::Traced) -> (x, y)), :traced),
        (:(g = (((x, y)::T) where {T <: Traced}) -> (x, y, T === Traced)), :traced),
        (:(g = ((; a, b)::NamedTuple) -> a + b), :named),
        (:(g = ((x,)::Tuple{Int}) -> x), :((5,)))
    )
    pc = @PointcutXPath("//function[not(@name)]")
    for (definition, input) in definitions,
        layout in (:typed, :mutable, :around, :around_with_args)

        record = :(push!(seen, isequal(whole, $input)))
        advice = if layout == :around
            @AdviceAround(_ -> :(proceed -> (push!(seen, true); proceed())))
        elseif layout == :around_with_args
            @AdviceAroundWithArgs(_ -> :((proceed, info) -> begin
                whole = info.args[1]
                $record
                proceed()
            end))
        else
            AspectWeaver.Advices(
                before = AspectWeaver.Weaving.AdviceWithArgs(
                    _ -> :(info -> begin
                        whole = info.args[1]
                        $record
                    end),
                    layout
                )
            )
        end
        for (call, entered) in ((:(g($input)), true), (:(g(:mismatch)), false))
            fixture =
                (; init, body = Expr(:block, definition, call), observe = :(copy(events)))
            result = compare_fixture(
                fixture;
                transform = ex -> public_weave(ex, [Aspect(pc, advice)])
            )
            @test result.transformed.input_unchanged
            @test result.original.threw == !entered
            @test Core.eval(result.transformed.scope, :seen) == (entered ? [true] : [])
        end
    end
end
