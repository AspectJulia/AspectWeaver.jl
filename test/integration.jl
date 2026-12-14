@testset "Public pointcut and advice matrix" begin
    advices = [
        (:before, @AdviceBefore(jp -> :(() -> push!(events, :advice)))),
        (:before_args, @AdviceBeforeWithArgs(jp -> :((args...) -> push!(events, :advice)))),
        (:running, @AdviceAfterReturning(jp -> :((args...) -> push!(events, :advice)))),
        (
            :running_args,
            @AdviceAfterReturningWithArgs(jp -> :((args...) -> push!(events, :advice)))
        ),
        (:throwing, @AdviceAfterThrowing(jp -> :((args...) -> push!(events, :advice)))),
        (
            :throwing_args,
            @AdviceAfterThrowingWithArgs(jp -> :((args...) -> push!(events, :advice)))
        ),
        (:after, @AdviceAfter(jp -> :(() -> push!(events, :advice)))),
        (:after_args, @AdviceAfterWithArgs(jp -> :((args...) -> push!(events, :advice)))),
        (:around, @AdviceRewrite((jp, ex) -> :(
            begin
                push!(events, :advice)
                $ex
            end
        ))),
        (:front, @AdviceAppendFront(jp -> :(push!(events, :advice)))),
        (:back, @AdviceAppendBack(jp -> :(
            begin
                push!(events, :advice)
                99
            end
        ))),
        (:nothing, @AdviceNothing())
    ]
    init = quote
        events=Symbol[]
        target(x) = x
        a=[0]
        mutable struct Box
            value::Int
        end
        box=Box(0)
    end
    cases = [
        (:call, @PointcutCallFunction(:target), :(target(7))),
        (:execution, @PointcutExecutionFunction(:work), :(work(x) = x; work(7))),
        (:assignment, @PointcutAssignment(:x), :(x=7)),
        (:array, @PointcutAssignmentArray(:a), :(a[1]=7)),
        (:field, @PointcutAssignmentStruct(:box), :(box.value=7)),
        (:xpath, @PointcutXPath("//call[@name='target']"), :(target(7)))
    ]
    for (kind, pc, body) in cases, (name, advice) in advices
        fixture=(; init, body = Expr(:block, body), observe = :(copy(events)))
        result=run_fixture(
            fixture;
            transform = ex -> weave(ex, [Aspect(pc, advice)]; call_scope = :complete)
        )
        @test result.exception === nothing
        @test result.value == (name == :back ? 99 : 7)
        @test result.observation ==
              (name in (:throwing, :throwing_args, :nothing) ? [] : [:advice])
        @test result.input_unchanged
    end
    for (pc, body) in (
            (@PointcutModule(:M), Expr(:module, true, :M, Expr(:block))),
            (@PointcutModule(:M, false), Expr(:module, false, :M, Expr(:block))),
            (@PointcutStruct(:S), Expr(:struct, false, :S, Expr(:block))),
            (@PointcutStruct(:S, true), Expr(:struct, true, :S, Expr(:block)))
        ),
        (name, advice) in advices

        # Definitions have no argument information. A module must stay at top
        # level, so it accepts only Before among insertion advice.
        insertion = name in (:before, :running, :throwing, :after)
        allowed =
            name in (:around, :front, :back, :nothing) ||
            insertion && (pc.pctype == :struct || name == :before)
        if !allowed
            @test_throws ArgumentError Aspect(pc, advice)
            continue
        end
        result=run_fixture(
            (init = :(events=Symbol[]), body = body, observe = :(copy(events)));
            transform = ex -> weave(ex, [Aspect(pc, advice)])
        )
        @test result.exception === nothing
        @test result.observation == (name in (:nothing, :throwing) ? [] : [:advice])
        @test result.input_unchanged
    end
end

@testset "Attributes, nested calls and typed execution combined" begin
    fixture=(
        init = :(events=Any[]; target(x) = x+1; targets=(; target)),
        body = quote
            function work(x::T)::Float64 where T
                return @attr tracked target(@attr tracked target((y = x; y)))
            end
            work(2)
        end,
        observe = :(copy(events))
    )
    before=@AdviceBeforeWithArgs(
        jp -> :((refs, info) -> push!(events, (:before, only(info.args))))
    )
    running=@AdviceAfterReturningWithArgs(
        jp -> :((value, args...) -> push!(events, (:running, value)))
    )
    after=@AdviceAfterWithArgs(jp -> :((args...) -> push!(events, :after)))
    execution=@AdviceAfterReturning(
        jp -> :(value -> push!(events, (:execution, value, typeof(value))))
    )
    # The original typed/where syntax remains an explicit unsupported call case.
    rejected = try
        weave(
            fixture.body,
            [Aspect(@PointcutCallFunction(:target), before)];
            call_scope = :complete
        )
        nothing
    catch err
        err
    end
    @test rejected isa ArgumentError
    @test occursin(
        "unsupported binding or expansion construct in enclosing scope",
        rejected isa Exception ? sprint(showerror, rejected) : ""
    )
    function qualify_target!(ex)
        ex isa Expr || return ex
        ex.head == :call && ex.args[1] == :target && (ex.args[1] = :(targets.target))
        foreach(qualify_target!, ex.args)
        ex
    end
    runtime_fixture = merge(fixture, (body = qualify_target!(deepcopy(fixture.body)),))
    @test run_fixture(runtime_fixture).value === run_fixture(fixture).value
    records=WeaveDiagnostic[]
    result=run_fixture(
        runtime_fixture;
        transform = ex -> weave(
            ex,
            [
                Aspect(@PointcutXPath("//call[@attr='tracked']"), before),
                Aspect(@PointcutCallFunction(:targets), running & after),
                Aspect(@PointcutExecutionFunction(:work), execution)
            ];
            diagnostics = records,
            call_scope = :complete
        )
    )
    @test result.exception === nothing
    @test result.value === 4.0
    @test result.observation == [
        (:before, 2),
        (:running, 3),
        :after,
        (:before, 3),
        (:running, 4),
        :after,
        (:execution, 4.0, Float64)
    ]
    @test [r.selected_count for r in records] == [2, 2, 1]
    @test result.input_unchanged
end

@testset "Include, module preservation and execution combined" begin
    mktempdir() do dir
        write(
            joinpath(dir, "body.jl"),
            "events=Any[]\n(f(x::T)::Float64) where T = identity(x)\nvalue=f(2)\n"
        )
        native=Module(gensym(:NativeInclude))
        Base.include(native, joinpath(dir, "body.jl"))
        @test Core.eval(native, :value) === 2.0
        input=:(const seed=2;
        module M
        include("body.jl")
        end)
        saved=deepcopy(input)
        before=@AdviceBeforeWithArgs(jp -> :((args...) -> push!(events, :before)))
        running=@AdviceAfterReturning(jp -> :(v -> push!(events, (:running, v))))
        # Qualification keeps the typed/where execution and include/module syntax.
        rejected = try
            weave(
                input,
                [Aspect(@PointcutCallFunction(:identity), before)];
                dir,
                call_scope = :complete
            )
            nothing
        catch err
            err
        end
        @test rejected isa ArgumentError
        @test occursin(
            "unsupported binding or expansion construct in enclosing scope",
            rejected isa Exception ? sprint(showerror, rejected) : ""
        )
        @test Core.eval(native, :identity) === Base.identity
        write(
            joinpath(dir, "body.jl"),
            "events=Any[]\n(f(x::T)::Float64) where T = Base.identity(x)\nvalue=f(2)\n"
        )
        output=weave(
            input,
            [
                Aspect(@PointcutCallFunction(:Base), before),
                Aspect(@PointcutExecutionFunction(:f), running)
            ];
            dir,
            config = AspConfig(preserve_module = true, newname_prefix = :Woven),
            call_scope = :complete
        )
        scope=Module(gensym(:CombinedInclude))
        Core.eval(scope, output)
        @test Core.eval(scope, :(M.value)) === 2.0
        @test Core.eval(scope, :(WovenM.value)) === 2.0
        @test isempty(Core.eval(scope, :(M.events)))
        @test Core.eval(scope, :(WovenM.events)) == [:before, (:running, 2.0)]
        @test isequal(input, saved)
    end
end

@testset "Combined selection, evaluation and diagnostic behaviors" begin
    # The corrected selection, evaluation and diagnostic behaviors interact in one program.
    init = quote
        mutable struct ComboBox
            b
        end
        events = Any[]
        t(tag, v) = (push!(events, tag); v)
        h() = t(:h, 10)
    end
    body = quote
        function declared end
        declared(x) = x
        g = (a, b = h()) -> begin
            x, y = a, b
            x + y
        end
        k = function (a; scale = 2)
            arr = [ComboBox(0)]
            arr[t(:idx, 1)].b = t(:rhs, a * scale)
            arr[1].b
        end
        function combo()
            total = let x = 4.0
                x |> sqrt
            end
            for i = 1:2
                total += declared(i)
            end
            tagged = t(:left, 1) + t(:right, 2)
            (g(1), g(1, 5), k(3), total, tagged, [i for i = 1:2 if i > 1], (n = 1, m = 2).m)
        end
        combo()
    end
    fixture = (init, body, observe = :(copy(events)))
    seen = Any[]
    note(tag) = @AdviceBefore(jp -> (push!(seen, (tag, jp.name)); :(() -> nothing)))
    noop_args = @AdviceBeforeWithArgs(jp -> :((refs, value) -> nothing))
    aspects = [
        Aspect(@PointcutAssignment(:b), note(:b)),           # only the lambda default would match (excluded)
        Aspect(@PointcutAssignment(:y), noop_args),          # destructuring with WithArgs
        Aspect(@PointcutAssignment("arr"), noop_args),       # field target on a computed object
        Aspect(@PointcutAssignment(:x), note(:x)),           # let binding (excluded) and destructuring
        Aspect(@PointcutAssignment(:i), note(:i)),           # loop and comprehension variables (excluded)
        Aspect(@PointcutCallFunction(:sqrt), note(:sqrt)),
        Aspect(@PointcutCallFunction(:|>), note(:pipe)),
        Aspect(@PointcutCallFunction(:declared), note(:declared)),
        Aspect(@PointcutCallFunction("t'"), note(:quoted)),  # quote in a substring pattern
        Aspect(@PointcutXPath("//call[@name='t'][@argc='2']"), note(:t))
    ]
    result = compare_fixture(fixture; transform = ex -> public_weave(ex, aspects))
    @test result.transformed.exception === nothing
    @test result.transformed.input_unchanged
    @test result.original.exception === nothing
    @test result.original.value == (11, 6, 6, 5.0, 3, [2], 2)
    names = sort(unique(seen))
    @test (:sqrt, :sqrt) in names && (:pipe, :|>) in names
    @test (:declared, :declared) in names
    @test (:x, :x) in names                                  # the destructuring `x, y = a, b`
    @test !any(s -> s[1] in (:b, :i, :quoted), names)
end
