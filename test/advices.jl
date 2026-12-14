@testset "Around and append advice" begin
    fixture = semantic_fixture()
    pc = @PointcutExecutionFunction(:work)
    identity_around = @AdviceRewrite((jp, ex) -> ex)
    compare_fixture(
        fixture;
        transform = ex -> public_weave(ex, [Aspect(pc, identity_around)])
    )
    for (advice, events, value) in (
        (
            @AdviceAppendFront(jp -> :(
                begin
                    push!(events, :extra)
                    99
                end
            )),
            [:extra, :start, :finish],
            41
        ),
        (
            @AdviceAppendBack(jp -> :(
                begin
                    push!(events, :extra)
                    99
                end
            )),
            [:start, :finish, :extra],
            99
        ),
        (@AdviceRewrite((jp, ex) -> :($ex + 1)), [:start, :finish], 42)
    )
        result =
            run_fixture(fixture; transform = ex -> public_weave(ex, [Aspect(pc, advice)]))
        @test result.exception === nothing
        @test result.value == value
        @test result.observation == (state = 1, events = events)
    end
end

@testset "Advice generator failures propagate" begin
    pc = @PointcutExecutionFunction(:work)
    transform(advice) =
        public_weave(deepcopy(semantic_fixture().body), [Aspect(pc, advice)])
    @test_throws MethodError transform(@AdviceBefore(jp -> sin("invalid")))
    sentinel = ErrorException("sentinel generator error")
    caught = try
        transform(@AdviceRewrite((jp, ex) -> throw(sentinel)))
        nothing
    catch err
        err
    end
    @test caught === sentinel
    invalid = try
        transform(@AdviceBefore(jp -> 42))
        nothing
    catch err
        err
    end
    @test invalid isa ArgumentError
    @test occursin("must return Expr", sprint(showerror, invalid))
    @test occursin("PC(:execution_function; pattern=:work", sprint(showerror, invalid))
    @test occursin("advices.jl", sprint(showerror, invalid))
    @test_throws ArgumentError transform(@AdviceBefore(() -> :(() -> nothing)))
end

@testset "Advice generator failures name the Aspect and target" begin
    source = Meta.parseall(
        "x = 1\nidentity(x)\nfunction work(y)\n    y\nend\n";
        filename = "generator_target.jl"
    )
    unused = Aspect(@PointcutCallFunction(:never_called), @AdviceBefore(jp -> :(() -> 0)))
    call = @PointcutCallFunction(:identity)
    call_position = only(select_joinpoints(source, call).occurrences).location.position
    sentinel = ErrorException("sentinel generator error")
    failing = Aspect(call, @AdviceBefore(jp -> throw(sentinel)); name = :audit)
    records = WeaveDiagnostic[]
    site = "for Aspect 2 (:audit) on JoinPointCallFunction Expr(:call) at AST position $call_position in "
    logged = Regex(
        "Advice generator failed at .+ " *
        escape_string(site, "()") *
        ".*generator_target\\.jl:2\$"
    )
    caught = @test_logs (:error, logged) try
        weave(source, [unused, failing]; diagnostics = records)
        nothing
    catch err
        err
    end
    @test caught === sentinel
    issue = only(filter(r -> r.kind == :internal_error, records))
    @test issue.exception === sentinel
    @test issue.aspect_index == 2
    @test issue.advices == [:before]
    location = only(issue.locations)
    @test location.position == call_position
    @test endswith(location.file, "generator_target.jl")
    @test location.line == 2

    # A generator that throws `nothing` is recorded once by the generator path.
    records = WeaveDiagnostic[]
    thrown = Aspect(call, @AdviceBefore(jp -> throw(nothing)))
    caught = @test_logs (:error, r"Advice generator failed") try
        weave(source, [thrown]; diagnostics = records)
        :returned
    catch err
        err
    end
    @test caught === nothing
    @test only(filter(r -> r.kind == :internal_error, records)).exception === nothing

    # Contract violations keep ArgumentError and add the same fields.
    execution = @PointcutExecutionFunction(:work)
    execution_position =
        only(select_joinpoints(source, execution).occurrences).location.position
    for (advice, text, kind) in (
        (@AdviceBefore(jp -> 42), "must return Expr", :before),
        (@AdviceAfter(() -> :(() -> nothing)), "does not accept", :after)
    )
        records = WeaveDiagnostic[]
        err = try
            weave(source, [Aspect(execution, advice)]; diagnostics = records)
            nothing
        catch err
            err
        end
        @test err isa ArgumentError
        message = sprint(showerror, err)
        @test occursin(text, message)
        @test occursin(
            "for Aspect 1 on JoinPointExecutionFunction Expr(:block) at AST position $execution_position in ",
            message
        )
        @test occursin("generator_target.jl:3", message)
        issue = only(filter(r -> r.kind == :invalid_input, records))
        @test issue.aspect_index == 1
        @test issue.advices == [kind]
        @test only(issue.locations).position == execution_position
        @test only(issue.locations).line == 3
    end

    # A generated function is named by its macro call.
    generated = Meta.parseall(
        "@generated function g(x)\n    :(x)\nend\n";
        filename = "generated_target.jl"
    )
    named = Aspect(
        @PointcutExecutionFunction(:g),
        @AdviceBefore(jp -> throw(sentinel));
        name = :gen
    )
    logged =
        r"for Aspect 1 \(:gen\) on JoinPointExecutionFunction Expr\(:macrocall\) at AST position \([0-9, ]+\) in .*generated_target\.jl:1$"
    @test_logs (:error, logged) @test_throws ErrorException weave(generated, [named])

    # Without line numbers the source is unknown.
    err = try
        weave(:(x[1]), [Aspect(@PointcutReference(:x), @AdviceBefore(jp -> 1))])
        nothing
    catch err
        err
    end
    @test err isa ArgumentError
    @test occursin(
        r"for Aspect 1 on JoinPointReference Expr\(:ref\) at AST position \([0-9, ]+\) in unknown source:\?; got Int64$",
        sprint(showerror, err)
    )
end

@testset "Advice composition" begin
    before = @AdviceBefore(jp -> :(() -> push!(events, :before)))
    after = @AdviceAfter(jp -> :(() -> push!(events, :after)))
    result = run_fixture(
        semantic_fixture();
        transform = ex -> public_weave(
            ex,
            [Aspect(@PointcutExecutionFunction(:work), before & after)]
        )
    )
    @test result.exception === nothing
    @test result.value == 41
    @test result.observation == (state = 1, events = [:before, :start, :finish, :after])
end
@testset "Insertion declaration families retain aliases, hygiene and source" begin
    families = (
        (:before, (:AdviceBefore, :ADBefore), (:AdviceBeforeWithArgs, :ADBeforeArgs)),
        (
            :after_returning,
            (:AdviceAfterReturning, :ADAfterReturning, :ADAfterReturn),
            (:AdviceAfterReturningWithArgs, :ADAfterReturningWithArgs, :ADAfterReturnArgs)
        ),
        (
            :after_throwing,
            (:AdviceAfterThrowing, :ADAfterThrowing, :ADAfterThrow),
            (:AdviceAfterThrowingWithArgs, :ADAfterThrowArgs)
        ),
        (:after, (:AdviceAfter, :ADAfter), (:AdviceAfterWithArgs, :ADAfterArgs))
    )
    function source_lines(ex)
        lines = LineNumberNode[]
        function visit(node)
            node isa LineNumberNode && push!(lines, node)
            node isa Expr && foreach(visit, node.args)
        end
        visit(ex)
        lines
    end
    for (field, ordinary, contextual) in families
        for (names, layout) in (
                (ordinary, nothing),
                (contextual, :default),
                (contextual, :typed),
                (contextual, :mutable)
            ),
            name in names

            macro_name = Symbol("@", name)
            @test macro_name in Base.names(AspectWeaver)
            caller = Module(gensym(:InsertionCaller))
            Core.eval(
                caller,
                quote
                    calls = Ref(0)
                    events = Symbol[]
                    Advices(args...; kwargs...) = error("caller Advices captured")
                    AdviceNoArg(args...) = error("caller AdviceNoArg captured")
                    AdviceWithArgs(args...) = error("caller AdviceWithArgs captured")
                    withargs_macro(args...) = error("caller helper captured")
                end
            )
            Core.eval(caller, :(using AspectWeaver))
            line = LineNumberNode(431, :insertion_caller_source)
            callback = :((args...) -> push!(events, $(QuoteNode(field))))
            generator =
                Expr(:block, line, :(calls[] += 1), Expr(:(->), :jp, QuoteNode(callback)))
            args =
                layout in (nothing, :default) ? Any[generator] :
                Any[QuoteNode(layout), generator]
            expanded = macroexpand(caller, Expr(:macrocall, macro_name, line, args...))
            @test Core.eval(caller, :(calls[])) == 0
            @test any(
                ln -> ln.line == 431 && ln.file == :insertion_caller_source,
                source_lines(expanded)
            )
            if isnothing(layout)
                # The expansion points at this family's own declaration line.
                declaration =
                    "@define_insertion_advice " * Dict(
                        :before => "AdviceBefore before",
                        :after => "AdviceAfter after",
                        :after_returning => "AdviceAfterReturning after_returning",
                        :after_throwing => "AdviceAfterThrowing after_throwing"
                    )[field]
                @test any(source_lines(expanded)) do ln
                    file = string(ln.file)
                    basename(file) == "advice.jl" && readlines(file)[ln.line] == declaration
                end
            end
            advice = Core.eval(caller, expanded)
            selected = getfield(advice, field)
            @test selected isa (
                isnothing(layout) ? AspectWeaver.Weaving.AdviceNoArg :
                AspectWeaver.Weaving.AdviceWithArgs
            )
            isnothing(layout) ||
                @test selected.layout == (layout == :default ? :typed : layout)
            @test Core.eval(caller, :(calls[])) == 1
            target = field == :after_throwing ? :error : :identity
            pc = @PointcutCallFunction(target)
            body = target == :error ? :(error("insertion body")) : :(identity(7))
            output = Base.invokelatest(
                weave,
                body,
                [Aspect(pc, advice)];
                config = AspConfig(preserve_linenumbernodes = true),
                call_scope = isnothing(layout) ? :fragment : :complete
            )
            marker = AspectWeaver.Weaving.debug_marker(pc)
            @test occursin("$(pc.file):$(pc.line)", marker.args[2])
            has_marker(x) = x == marker || x isa Expr && any(has_marker, x.args)
            @test has_marker(output)
            if target == :error
                @test_throws ErrorException Core.eval(caller, output)
            else
                @test Core.eval(caller, output) == 7
            end
            @test Core.eval(caller, :events) == [field]
            @test Core.eval(caller, :(calls[])) == 1
        end
        for name in contextual,
            args in (
                Any[],
                Any[QuoteNode(:unknown), :identity],
                Any[QuoteNode(:typed), :identity, :identity]
            )

            err = try
                macroexpand(
                    @__MODULE__,
                    Expr(:macrocall, Symbol("@", name), LineNumberNode(1), args...)
                )
                nothing
            catch caught
                caught isa LoadError ? caught.error : caught
            end
            @test err isa ArgumentError
            expected =
                length(args) in (1, 2) ? "WithArgs layout must be :mutable or :typed" :
                "WithArgs expects a generator, optionally preceded by :typed or :mutable"
            @test sprint(showerror, err) == "ArgumentError: $expected"
        end
    end
end

@testset "Advice composition preserves slots and first conflict" begin
    fields = fieldnames(AspectWeaver.Advices)
    calls = Ref(0)
    generator = args -> (calls[] += 1; nothing)
    entries = (
        @AdviceBefore(generator),
        @AdviceRewrite(generator),
        @AdviceAfterReturning(generator),
        @AdviceAfterThrowing(generator),
        @AdviceAfter(generator),
        @AdviceAfterCompletion(generator)
    )
    n = length(fields)
    @test n == length(entries)
    values = ntuple(i -> getfield(entries[i], fields[i]), n)
    function subset(mask)
        kwargs = NamedTuple{fields}(
            ntuple(i -> iszero(mask & (1 << (i-1))) ? nothing : values[i], n)
        )
        AspectWeaver.Advices(; kwargs...)
    end
    # Slots are independent: each slot alone on either side, disjoint mixes, and
    # overlaps whose lowest common slot must be the one reported.
    pairs = [
        (0, 0),
        (63, 0),
        (0, 63),
        (21, 42),
        (42, 21),
        (63, 63),
        (30, 28),
        (24, 17),
        (48, 33)
    ]
    for i = 0:(n-1)
        push!(pairs, (1 << i, 0), (0, 1 << i), (1 << i, 1 << i))
    end
    for (leftmask, rightmask) in pairs
        left, right = subset(leftmask), subset(rightmask)
        common = leftmask & rightmask
        if iszero(common)
            combined = left & right
            for i = 1:n
                expected =
                    iszero((leftmask | rightmask) & (1 << (i-1))) ? nothing : values[i]
                @test getfield(combined, fields[i]) === expected
            end
        else
            first_conflict = fields[trailing_zeros(common)+1]
            caught = try
                left & right
            catch err
                err
            end
            @test caught isa ArgumentError
            @test caught.msg == "Cannot combine multiple $first_conflict advices with &"
        end
    end
    @test calls[] == 0
end

@testset "The default output carries no pointcut markers" begin
    # Markers stand where line nodes stood; without `preserve_linenumbernodes` they
    # are stripped everywhere, at the top level too.
    input = Expr(:toplevel, :(identity(1)), :(function f(x)
        identity(x)
    end))
    aspects =
        [Aspect(@PointcutCallFunction(:identity), @AdviceBefore(jp -> :(() -> nothing)))]
    has_marker(x) =
        Meta.isexpr(x, :meta) && x.args[1] === :aop || x isa Expr && any(has_marker, x.args)
    @test !has_marker(weave(input, aspects))
    @test has_marker(
        weave(input, aspects; config = AspConfig(preserve_linenumbernodes = true))
    )
end

@testset "joinpoint_location reports the site a generator is for" begin
    seen = Any[]
    function located(input, pc; kw...)
        empty!(seen)
        advice = @AdviceBefore(jp -> begin
            push!(seen, joinpoint_location(jp))
            :(() -> nothing)
        end)
        weave(input, [Aspect(pc, advice)]; kw...)
        key(l) = (l.position, l.file, l.line)
        got = sort!(map(key, seen); by = string)
        selected = select_joinpoints(input, pc; kw...).occurrences
        got, sort!([key(o.location) for o in selected]; by = string)
    end
    source = Meta.parseall(
        "f(x) = x\ny = 1\nf(1); f(1)\nz = 2 |> f\nfunction h(a)\n    a\nend\nh(y)\n";
        filename = "located.jl"
    )
    for (pc, count) in (
        (@PointcutCallFunction(:f), 3),
        (@PointcutExecutionFunction(:h), 1),
        (@PointcutAssignment(""), 2)
    )
        got, selected = located(source, pc)
        @test length(got) == count
        @test got == selected
        @test all(t -> t[2] == "located.jl", got)
    end
    # Two identical calls on one line are told apart by position.
    got, _ = located(source, @PointcutCallFunction(:f))
    @test length(unique(first.(got))) == 3
    @test length(unique(t[3] for t in got)) == 2

    # A reference kind, without line information.
    got, selected = located(:(x[1]), @PointcutReference(:x))
    @test got == selected == [((1,), nothing, nothing)]
    @test seen[1] isa JoinPointLocation

    # Two Aspects at one position, ordered by precedence.
    pc = @PointcutCallFunction(:f)
    order = Symbol[]
    mk(name) = Aspect(pc, @AdviceBefore(jp -> begin
        push!(order, name)
        push!(seen, joinpoint_location(jp))
        :(() -> nothing)
    end); name)
    empty!(seen)
    weave(:(f(1)), [mk(:a), mk(:b)]; precedence = [:b => :a])
    @test length(seen) == 2
    @test seen[1].position ==
          seen[2].position ==
          only(select_joinpoints(:(f(1)), pc).occurrences).location.position

    # An included file is named by `file`.
    mktempdir() do dir
        write(joinpath(dir, "inc.jl"), "g(1)\n\ng(2)\n")
        input = :(include("inc.jl"))
        got, selected = located(input, @PointcutCallFunction(:g); dir)
        @test length(got) == 2
        @test got == selected
        @test all(t -> endswith(t[2], "inc.jl"), got)
        @test sort!([t[3] for t in got]) == [1, 3]
    end

    # Introductions and rewrites see the same answer through (jp, ex).
    empty!(seen)
    weave(
        Meta.parseall("f(1)\n"; filename = "rw.jl"),
        [
            Aspect(
                @PointcutCallFunction(:f),
                @AdviceRewrite((jp, ex) -> begin
                    push!(seen, joinpoint_location(jp))
                    ex
                end)
            )
        ]
    )
    @test only(seen).line == 1

    # Outside a weave, and after one returned.
    @test joinpoint_location(1) === nothing
    kept = Any[]
    weave(
        :(f(1)),
        [Aspect(@PointcutCallFunction(:f), @AdviceBefore(jp -> begin
            push!(kept, jp)
            :(() -> nothing)
        end))]
    )
    @test joinpoint_location(only(kept)) === nothing
    @test joinpoint_location(JoinPointDefault(pc, :(f(1)))) === nothing

    # A generator that does not ask leaves the woven code alone.
    plain = Aspect(pc, @AdviceBefore(jp -> :(() -> nothing)))
    @test weave(:(f(1)), [plain]) isa Expr
end

@testset "joinpoint_location is in the coordinates of the AST after Introductions" begin
    src = :(struct Widget
        value::Int
    end)
    intro = Introduction(
        PC(:struct; pattern = :Widget),
        _ -> :(payload(x::Widget) = identity(x.value))
    )
    pc = PC(:call_function; pattern = :identity)
    seen = Any[]
    aspect = Aspect(pc, @AdviceBefore(jp -> begin
        push!(seen, joinpoint_location(jp).position)
        :(() -> nothing)
    end))
    p = preview_weave(src, [aspect]; introductions = [intro])
    shown = only(only(p.selections).occurrences).location.position
    again = only(select_joinpoints(p.selection_input, pc).occurrences).location.position
    @test isempty(select_joinpoints(src, pc).occurrences)
    @test only(seen) == shown
    @test shown != again

    # `weave` with the same arguments reports the same position.
    empty!(seen)
    weave(src, [aspect]; introductions = [intro])
    @test only(seen) == shown
end
