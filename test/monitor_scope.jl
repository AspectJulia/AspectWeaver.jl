@testset "Exit advice preserves caller scope" begin
    cases = [
        :(x=0; y=identity((x = 2; x)); (x, y)),
        :(function work()
            identity((x = 2; x))
            x
        end;
        work()),
        :(function work()
            x=0
            identity((x = 2; x))
            x
        end;
        work()),
        :(x=0;
        function work()
            identity((global x=2; x))
        end;
        work();
        x),
        :(function work()
            identity((local x=2; x))
            x
        end;
        work()),
        :(function work()
            x=0
            let x=1
                identity((x = 2; x))
            end
            x
        end;
        work()),
        :(function work()
            x=0
            for i = 1:2
                identity((x+=i; x))
            end
            x
        end;
        work()),
        :(function work()
            x=0
            inner=()->identity((x = 2; x))
            inner()
            x
        end;
        work()),
        :(function work()
            x=0
            identity((()->(local x=2; x))())
            x
        end;
        work()),
        :(function work()
            identity(let x=2
                x
            end)
            @isdefined(x)
        end;
        work()),
        :(function work()
            identity([x for x = 1:2])
            @isdefined(x)
        end;
        work()),
        :(x=0; identity(identity((x = 2; x))); x),
        :(x=0; a=[0]; a[1]=identity((x = 2; x)); (x, a[1])),
        :(x=0; a=[7]; y=a[identity((x = 1; x))]; (x, y)),
        :(function work()
            identity((x::Int = 2; x))
            x
        end;
        work())
    ]
    function qualify_identity!(ex)
        ex isa Expr || return ex
        ex.head == :call && ex.args[1] == :identity && (ex.args[1] = :(Base.identity))
        foreach(qualify_identity!, ex.args)
        ex
    end
    for withargs in (false, true), (case_index, body) in enumerate(cases)
        after =
            withargs ? @AdviceAfterWithArgs(jp -> :((args...) -> push!(events, :after))) :
            @AdviceAfter(jp -> :(() -> push!(events, :after)))
        throwing =
            withargs ?
            @AdviceAfterThrowingWithArgs(jp -> :((args...) -> push!(events, :throwing))) :
            @AdviceAfterThrowing(jp -> :(e -> push!(events, :throwing)))
        fixture = (
            init = :(events=Symbol[]),
            body = Expr(:block, body),
            observe = :(copy(events))
        )
        original = run_fixture(fixture)
        runtime_fixture = fixture
        qualified = withargs && case_index in (10, 11)
        if qualified
            # Retain the macro/comprehension rejection and its complete caller body.
            rejected = try
                weave(
                    fixture.body,
                    [Aspect(@PointcutCallFunction(:identity), throwing & after)];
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
            runtime_fixture =
                merge(fixture, (body = qualify_identity!(deepcopy(fixture.body)),))
            @test run_fixture(runtime_fixture).value == original.value
        end
        selector = @PointcutCallFunction(qualified ? :Base : :identity)
        woven = run_fixture(
            runtime_fixture;
            transform = ex -> weave(
                ex,
                [Aspect(selector, throwing & after)];
                call_scope = withargs ? :complete : :fragment
            )
        )
        @test original.exception === nothing
        @test woven.exception === nothing
        @test woven.value == original.value
        @test !isempty(woven.observation)
        @test all(==(:after), woven.observation)
        @test woven.input_unchanged
    end
end

@testset "Monitor failures preserve partial argument bindings" begin
    for withargs in (false, true), failure in (:callee, :argument, :target)
        throwing =
            withargs ?
            @AdviceAfterThrowingWithArgs(jp -> :((e, args...) -> push!(captured, e))) :
            @AdviceAfterThrowing(jp -> :(e -> push!(captured, e)))
        after =
            withargs ? @AdviceAfterWithArgs(jp -> :((args...) -> push!(events, :after))) :
            @AdviceAfter(jp -> :(() -> push!(events, :after)))
        call =
            failure == :callee ? :((x=1; throw(problem))()) :
            failure == :argument ? :(identity((x=2; throw(problem)))) :
            :(throw((x=3; problem)))
        # Restrict selection to the outer expression, keeping native nested throws.
        fixture = (
            init = :(events=Symbol[]; captured=Any[]; problem=ErrorException("scope"); x=0),
            body = call,
            observe = :((x, copy(events)))
        )
        original = run_fixture(fixture)
        result = run_fixture(
            fixture;
            transform = ex -> weave(
                ex,
                [Aspect(@PointcutXPath("(//call)[1]"), throwing & after)];
                call_scope = withargs ? :complete : :fragment
            )
        )
        @test result.exception === Core.eval(result.scope, :problem)
        @test result.observation == (original.observation[1], [:after])
        @test Core.eval(result.scope, :(only(captured))) === result.exception
        @test result.input_unchanged
    end
end

@testset "Exit advice emits only the handlers it needs" begin
    after = @AdviceAfter(jp -> :(() -> push!(events, :after)))
    throwing = @AdviceAfterThrowing(
        jp -> :(
            e -> (push!(events, (:throwing, e === problem)); failing && error("advice"))
        )
    )
    entered(ex) = count(x -> Meta.isexpr(x, :enter) || nameof(typeof(x)) === :EnterNode, ex)
    for (advice, regions) in ((after, 1), (throwing, 1), (throwing & after, 2)),
        layers in (1, 3)

        aspects = [Aspect(@PointcutCallFunction(:target), advice) for _ = 1:layers]
        fixture = (
            init = quote
                events = Any[]
                problem = ErrorException("problem")
                failing = false
                target(x) = x < 0 ? throw(problem) : x
            end,
            body = quote
                function run(n)
                    for i = 1:3
                        target(i == n ? break : i)
                    end
                    target(n == 0 ? (return :early) : n)
                end
                (run(2), run(0), run(5), try
                    run(-1)
                catch err
                    err === problem
                end)
            end,
            observe = :(copy(events))
        )
        woven = run_fixture(
            fixture;
            transform = ex -> weave(ex, aspects; call_scope = :complete)
        )
        @test woven.exception === nothing
        @test woven.value == (2, :early, 5, true)
        kinds =
            advice === after ? (:after,) :
            advice === throwing ? (:throwing,) : (:throwing, :after)
        @test all(
            e -> (e === :after && :after in kinds) || (e isa Tuple && :throwing in kinds),
            woven.observation
        )
        @test count(==(:after), woven.observation) == (:after in kinds ? layers * 15 : 0)
        @test count(==((:throwing, true)), woven.observation) ==
              (:throwing in kinds ? layers : 0)
        code = only(code_lowered(Core.eval(woven.scope, :run), (Int,))).code
        @test entered(code) == regions * layers * 2
        if :throwing in kinds
            # AfterThrowing failures replace the exception; After still runs.
            Core.eval(woven.scope, :(empty!(events); failing = true))
            err = try
                Core.eval(woven.scope, :(run(-1)))
            catch caught
                caught
            end
            @test err isa ErrorException && err.msg == "advice"
            @test count(==(:after), Core.eval(woven.scope, :events)) ==
                  (:after in kinds ? layers * 4 : 0)
        end
    end
end
