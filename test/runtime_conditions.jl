runtime_condition_weave(ex, aspects; kwargs...) =
    public_weave(ex, aspects; call_scope = :complete, kwargs...)

function runtime_condition_run(body, aspects; init = :(nothing))
    run_fixture(
        (init = Expr(:block, :(events = Any[]), init), body, observe = :(copy(events)));
        transform = ex -> runtime_condition_weave(ex, aspects)
    )
end

runtime_mark(label) = @AdviceBeforeWithArgs(
    jp ->
        :((context...) -> push!(events, ($(QuoteNode(label)), last(context).args...)))
)

@testset "RuntimeArgs and RuntimeIf guard each layer" begin
    target = @PointcutCallFunction(:target)
    body = quote
        target(x; k = 0) = x
        target(1)
        target(-1)
        target("s")
        target(2; k = "kw")
        target(1, 2)
    end
    init = quote
        target(x, y) = x
        positive(info) = info.args[1] isa Int && info.args[1] > 0
    end
    run(conditions...) = runtime_condition_run(
        body,
        [Aspect(foldl(&, conditions; init = target), runtime_mark(:hit))];
        init
    ).observation
    @test run(RuntimeArgs(:Int)) == [(:hit, 1), (:hit, -1), (:hit, 2)]
    @test run(RuntimeArgs(:Int, :...)) == [(:hit, 1), (:hit, -1), (:hit, 2), (:hit, 1, 2)]
    @test run(RuntimeArgs(:_; k = :String)) == [(:hit, 2)]
    @test run(RuntimeArgs(:(Union{Int, String}))) ==
          [(:hit, 1), (:hit, -1), (:hit, "s"), (:hit, 2)]
    @test run(RuntimeIf(:positive)) == [(:hit, 1), (:hit, 2), (:hit, 1, 2)]
    @test run(RuntimeArgs(:Int), RuntimeIf(:positive)) == [(:hit, 1), (:hit, 2)]
    # Execution matches one value per declared binding (varargs as one Tuple).
    exec = @PointcutExecutionFunction(:work)
    result = runtime_condition_run(
        quote
            work(xs...) = sum(xs)
            work(1, 2)
            work()
        end,
        [Aspect(exec & RuntimeArgs(:(Tuple{Int, Int})), runtime_mark(:exec))]
    )
    @test result.observation == [(:exec, (1, 2))]
end

@testset "Runtime guards evaluate once per entry, after replacement" begin
    target = @PointcutCallFunction(:target)
    init = quote
        target(x) = x
        checked(info) = (push!(events, (:check, info.args[1])); info.args[1] > 0)
    end
    replace = @AdviceAroundWithArgs(
        jp -> :((p, refs, info) -> (p(); p((info.args[1]+10,), NamedTuple())))
    )
    result = runtime_condition_run(
        :(target(-5)),
        [Aspect(target, replace), Aspect(target & RuntimeIf(:checked), runtime_mark(:in))];
        init
    )
    @test result.observation == [(:check, -5), (:check, 5), (:in, 5)]
    # Operands are evaluated once even when guards read them.
    count = runtime_condition_run(
        :(target((push!(events, :operand); 3))),
        [Aspect(target & RuntimeArgs(:Int) & RuntimeIf(:checked), runtime_mark(:in))];
        init
    )
    @test count.observation == [:operand, (:check, 3), (:in, 3)]
end

@testset "A false guard skips only its layer" begin
    target = @PointcutCallFunction(:target)
    init = :(target(x) = x)
    layer(label) =
        @AdviceBefore(jp -> :(() -> push!(events, $(QuoteNode(Symbol(label, :_before)))))) &
        @AdviceAfter(jp -> :(() -> push!(events, $(QuoteNode(Symbol(label, :_after))))))
    result = runtime_condition_run(
        :(target(1)),
        [
            Aspect(target, layer(:a)),
            Aspect(target & RuntimeArgs(:String), layer(:b)),
            Aspect(target, layer(:c))
        ];
        init
    )
    @test result.value == 1
    @test result.observation == [:a_before, :c_before, :c_after, :a_after]
end

@testset "Guard failures belong to the enclosing layers" begin
    target = @PointcutCallFunction(:target)
    init = quote
        target(x) = x
        broken(info) = throw(DomainError(info.args[1]))
        notbool(info) = 1
    end
    outer =
        @AdviceAfterThrowing(jp -> :(e -> push!(events, (:outer_throwing, typeof(e))))) &
        @AdviceAfter(jp -> :(() -> push!(events, :outer_after)))
    inner = @AdviceAfter(jp -> :(() -> push!(events, :inner_after)))
    result = runtime_condition_run(
        :(target(1)),
        [Aspect(target, outer), Aspect(target & RuntimeIf(:broken), inner)];
        init
    )
    @test result.exception isa DomainError
    @test result.observation == [(:outer_throwing, DomainError), :outer_after]
    result = runtime_condition_run(
        :(target(1)),
        [Aspect(target & RuntimeIf(:notbool), inner)];
        init
    )
    @test result.exception isa TypeError
    # Names resolve as module globals; a local of the same name does not shadow them.
    result = runtime_condition_run(
        quote
            function caller()
                positive = info -> error("local captured")
                target(1)
            end
            caller()
        end,
        [Aspect(target & RuntimeIf(:positive), runtime_mark(:in))];
        init = :(target(x) = x; positive(info) = true)
    )
    @test result.exception === nothing
    @test result.observation == [(:in, 1)]
end

@testset "Dynamic conditions on destructuring with an indexed target" begin
    # The index is resolved after the RHS, so the guard sees it as `nothing`.
    seen = Any[]
    keep(info) = (push!(seen, info.refs); true)
    body = quote
        a = [0, 0]
        i = 1
        i, a[i] = (2, 7)
        (a, i)
    end
    aspects = [
        Aspect(
            @PointcutAssignment(:a) & RuntimeIf(:keep),
            @AdviceBefore(jp -> :(() -> nothing))
        )
    ]
    woven = weave(body, aspects)
    scope = Module(gensym(:IndexedDestructuring))
    Core.eval(scope, :(keep = $keep))
    @test Core.eval(scope, woven) == Core.eval(Module(gensym(:Native)), body)
    @test ((type = :index, value = nothing), (type = :tuple, value = 2)) in seen
end

@testset "Dynamic conditions reject unsupported joinpoints" begin
    before = @AdviceBefore(jp -> :(() -> nothing))
    for (body, pc) in (
        (:(
            for i = 1:2
                i
            end
        ), @PointcutFor()),
        (:(x .= y), @PointcutAssignment(:x) & Broadcasting(true))
    )
        aspects = [Aspect(pc & RuntimeIf(:ok), before)]
        @test_throws ArgumentError runtime_condition_weave(body, aspects)
        diagnostics = WeaveDiagnostic[]
        weave(body, aspects; strict = false, diagnostics)
        @test any(d -> d.kind == :unsupported, diagnostics)
    end
    # Without dynamic conditions the generated code has no guard or state calls.
    plain = runtime_condition_weave(
        :(target(1)),
        [Aspect(@PointcutCallFunction(:target), before)]
    )
    text = string(plain)
    @test !occursin("cflow_", text) && !occursin("runtime_args_match", text)
end

@testset "Dynamic conditions report a target they cannot resolve once" begin
    before = @AdviceBefore(jp -> :(() -> nothing))
    aspects = [Aspect(@PointcutUpdateAssignment(nothing) & RuntimeIf(:ok), before)]
    message =
        "Dynamic pointcut conditions need the target resolved once: " *
        "WithArgs supports destructuring update of plain variables only"
    body = :((a.x, b) += v)
    err = try
        weave(body, aspects)
        nothing
    catch e
        e
    end
    @test err isa ArgumentError && occursin(message, err.msg)
    diagnostics = WeaveDiagnostic[]
    woven = weave(body, aspects; strict = false, diagnostics)
    @test !occursin("runtime_if", string(woven))
    unsupported = [d for d in diagnostics if d.kind == :unsupported]
    @test !isempty(unsupported) && all(d -> occursin(message, d.message), unsupported)
end

@testset "Dynamic conditions guard assignments and references" begin
    init = quote
        mutable struct Cell
            v::Any
        end
        note(x) = (push!(events, x); x)
        always(info) = true
    end
    body = quote
        arr = [10, 20]
        cell = Cell(0)
        x = note(1)
        arr[note(2)] = note(5)
        cell.v = note(7)
        x += note(3)
        arr[note(1)] += note(4)
        y = arr[note(1)]
        z = cell.v
        (x, copy(arr), cell.v, y, z)
    end
    pcs = (
        @PointcutAssignment(:x),
        @PointcutAssignment(:y),
        @PointcutAssignmentArray(:arr),
        @PointcutAssignmentStruct(:cell),
        PC(:update_assignment),
        @PointcutReferenceArray(:arr),
        @PointcutReferenceStruct(:cell)
    )
    quiet = @AdviceBefore(jp -> :(() -> nothing)) & @AdviceAfter(jp -> :(() -> nothing))
    # Each operand is evaluated once and in native order, whether the guard holds.
    for condition in (RuntimeIf(:always), RuntimeArgs(:String), RuntimeArgs(:_, :...))
        aspects = [Aspect(pc & condition, quiet) for pc in pcs]
        result = compare_fixture(
            (init = Expr(:block, :(events = Any[]), init), body, observe = :(copy(events)));
            transform = ex -> runtime_condition_weave(ex, aspects)
        )
        @test result.transformed.exception === nothing
    end
    # Guards read `(args, kargs)` plus the typed reference information.
    record = @AdviceBefore(jp -> :(() -> push!(events, :advice)))
    seen = runtime_condition_run(
        body,
        [Aspect(pc & RuntimeIf(:inspect), record) for pc in pcs];
        init = Expr(
            :block,
            init,
            :(inspect(info) = (push!(events, (; info...)); info.args == (5,)))
        )
    )
    @test seen.exception === nothing
    @test seen.value == (4, [14, 5], 7, 14, 7)
    checks = filter(e -> e isa NamedTuple, seen.observation)
    # Update assignments are selected by two pointcuts, so two layers check them.
    @test checks == [
        (args = (1,), kargs = (;), refs = (), value = 1),
        (args = (5,), kargs = (;), refs = ((type = :index, value = 2),), value = 5),
        (args = (7,), kargs = (;), refs = ((type = :field, value = :v),), value = 7),
        fill((args = (3,), kargs = (;), refs = (), value = 3, op = :+), 2)...,
        fill(
            (
                args = (4,),
                kargs = (;),
                refs = ((type = :index, value = 1),),
                value = 4,
                op = :+
            ),
            2
        )...,
        (args = (), kargs = (;), refs = ((type = :index, value = 1),)),
        (args = (14,), kargs = (;), refs = (), value = 14),
        fill((args = (), kargs = (;), refs = ((type = :field, value = :v),)), 2)...
    ]
    # Only the indexed assignment whose value is 5 runs its advice, after its guard.
    @test count(==(:advice), seen.observation) == 1
    @test seen.observation[findfirst(==(:advice), seen.observation)-1] == checks[2]
    # RuntimeArgs reads the assigned value; a reference has no positional values.
    typed = runtime_condition_run(
        body,
        [Aspect(pc & RuntimeArgs(:Int), record) for pc in pcs];
        init
    )
    @test count(==(:advice), typed.observation) == 8
end

@testset "Dynamic assignment guards combine with CFlow" begin
    body = quote
        function work(v)
            x = (push!(events, :rhs); v)
            x
        end
        entry() = work(2)
        work(1)
        entry()
    end
    mark = @AdviceBeforeWithArgs(jp -> :((refs, value) -> push!(events, (:x, value))))
    entry = @PointcutExecutionFunction(:entry)
    x = @PointcutAssignment(:x)
    for (pc, expected) in (
        (x & CFlow(entry), [:rhs, :rhs, (:x, 2)]),
        (x & CFlowBelow(entry), [:rhs, :rhs, (:x, 2)]),
        (x & CFlow(entry) & RuntimeIf(:even), [:rhs, :rhs, (:check, 2), (:x, 2)])
    )
        result = runtime_condition_run(
            body,
            [Aspect(pc, mark)];
            init = :(
                even(info) = (push!(events, (:check, info.value)); iseven(info.value))
            )
        )
        @test result.exception === nothing
        @test result.observation == expected
    end
end

@testset "Dynamic conditions guard AST advice" begin
    init = quote
        target(x) = (push!(events, (:target, x)); x)
        big(info) = info.args[1] > 10
    end
    body = quote
        g(v)::Float64 = (push!(events, (:g, v)); v)
        function work(v)
            x = (push!(events, :rhs); v)
            r = target((push!(events, :arg); v))
            (x, r)
        end
        entry() = (work(20), g(3))
        (work(1), work(20), g(1), entry())
    end
    double = @AdviceRewrite((jp, ex) -> :(2 * $ex))
    front = @AdviceAppendFront(jp -> :(push!(events, :front)))
    back = @AdviceAppendBack(jp -> :(push!(events, :back); 99))
    entry = @PointcutExecutionFunction(:entry)
    result = runtime_condition_run(
        body,
        [
            Aspect(@PointcutAssignment(:x) & RuntimeIf(:big), front),
            Aspect(
                @PointcutCallFunction(:target) & RuntimeArgs(:Int) & CFlow(entry),
                double
            ),
            Aspect(@PointcutExecutionFunction(:g) & CFlow(entry), double),
            Aspect(@PointcutCallFunction(:target) & RuntimeIf(:big), back)
        ];
        init
    )
    @test result.exception === nothing
    # Outside the entry the rewrite keeps the original code; inside it doubles the
    # inner layers, whose AppendBack value replaces the call result.
    @test result.value == ((1, 1), (20, 99), 1.0, ((20, 198), 6.0))
    @test result.observation == [
        :rhs,
        :arg,
        (:target, 1),
        :rhs,
        :front,
        :arg,
        (:target, 20),
        :back,
        (:g, 1),
        :rhs,
        :front,
        :arg,
        (:target, 20),
        :back,
        (:g, 3)
    ]
    # Guarded rewrites of assignments and references evaluate each operand once.
    marked = @AdviceRewrite((jp, ex) -> :((push!(events, :rewritten); $ex)))
    body = quote
        arr = [1, 2]
        arr[(push!(events, :i); 1)] = (push!(events, :v); 5)
        y = arr[(push!(events, :j); 2)]
        (copy(arr), y)
    end
    pcs = (@PointcutAssignmentArray(:arr), @PointcutReferenceArray(:arr))
    for (condition, rewritten) in ((RuntimeIf(:yes), 2), (RuntimeIf(:no), 0))
        result = runtime_condition_run(
            body,
            [Aspect(pc & condition, marked) for pc in pcs];
            init = :(yes(info) = true; no(info) = false)
        )
        @test result.value == ([5, 2], 2)
        @test filter(!=(:rewritten), result.observation) == [:v, :i, :j]
        @test count(==(:rewritten), result.observation) == rewritten
    end
    # A guarded execution rewrite keeps exit advice, inner Around and return conversion.
    exits =
        @AdviceAfter(jp -> :(() -> push!(events, :after))) &
        @AdviceAfterThrowing(jp -> :(e -> push!(events, :throwing)))
    around = @AdviceAround(jp -> :(p -> (push!(events, :around); p())))
    result = runtime_condition_run(
        quote
            function g(a, b = 2; k = 1)::Float64
                push!(events, (:g, a, b, k))
                a > 100 && throw(DomainError(a))
                a + b + k
            end
            out = (g(1), g(1.5), g(10; k = 2))
            try
                g(200)
            catch err
                push!(events, typeof(err))
            end
            out
        end,
        [
            Aspect(
                @PointcutExecutionFunction(:g) & RuntimeArgs(:Int, :Int),
                double & exits
            ),
            Aspect(@PointcutExecutionFunction(:g), around)
        ]
    )
    @test result.value === (8.0, 4.5, 28.0)
    @test result.observation == [
        :around,
        (:g, 1, 2, 1),
        :after,
        :around,
        (:g, 1.5, 2, 1),
        :around,
        (:g, 10, 2, 2),
        :after,
        :around,
        (:g, 200, 2, 1),
        :throwing,
        :after,
        DomainError
    ]
end

@testset "RuntimeArgs mixed patterns and specialization boundary" begin
    matches = AspectWeaver.Weaving.runtime_args_match
    any = AspectWeaver.Weaving.RUNTIME_WILDCARD
    for count in (0, 1, 16, 17, 64)
        args = ntuple(i -> isodd(i) ? i : string(i), count)
        types = ntuple(i -> isodd(i) ? Int : String, count)
        info = (args = args, kargs = (;))
        @test matches(info, types, false, (;))
        @test matches(info, types, true, (;))
        @test matches(info, ntuple(_ -> any, count), false, (;))
        if count > 0
            # A type name evaluating to `nothing` is a value, not a wildcard.
            @test_throws TypeError matches(info, ntuple(_ -> nothing, count), false, (;))
            @test_throws TypeError matches(info, (nothing,), true, (;))
        end
        @test !matches(info, (types..., Int), false, (;))
        if count > 0
            @test !matches(info, (Float64, Base.tail(types)...), false, (;))
            @test !matches(info, (), false, (;))
            @test matches(info, (), true, (;))
            @test matches(info, (Union{Int, String},), true, (;))
        end
        names = ntuple(i -> Symbol(:k, i), count)
        keywords = NamedTuple{names}(types)
        named = NamedTuple{names}(args)
        @test matches((args = (), kargs = named), (), false, keywords)
        @test matches(
            (args = (), kargs = named),
            (),
            false,
            NamedTuple{names}(ntuple(_ -> any, count))
        )
        if count > 0
            @test_throws TypeError matches(
                (args = (), kargs = named),
                (),
                false,
                NamedTuple{names}(ntuple(_ -> nothing, count))
            )
            wrong = NamedTuple{names}((Float64, Base.tail(types)...))
            @test !matches((args = (), kargs = named), (), false, wrong)
            @test !matches((args = (), kargs = (;)), (), false, keywords)
        end
    end
    @test matches(
        (args = (nothing, [1]), kargs = (k = 1,)),
        (Nothing, Vector),
        false,
        (k = Integer,)
    )
    @test !matches((args = (), kargs = (;)), (1,), false, (;))
    @test !matches((args = (), kargs = (;)), (), false, (missing = 1,))
    @test_throws TypeError matches((args = (1,), kargs = (;)), (1,), false, (;))
    @test_throws TypeError matches((args = (), kargs = (k = 1,)), (), false, (k = 1,))
    # Above the specialized bound the keywords are still found by name.
    count = 64
    names = ntuple(i -> Symbol(:k, i), count)
    fields = ntuple(identity, count)
    types = ntuple(_ -> Int, count)
    keywords = NamedTuple{names}(types)
    info(n, v) = (args = (), kargs = NamedTuple{n}(v))
    @test matches(info(reverse(names), fields), (), false, keywords)
    @test matches(info((:extra, names...), (0, fields...)), (), false, keywords)
    @test !matches(info(Base.front(names), Base.front(fields)), (), false, keywords)
    @test !matches(info(names, fields), (), false, (keywords..., absent = Int))
    last_wrong = NamedTuple{names}((Base.front(types)..., String))
    @test !matches(info(reverse(names), fields), (), false, last_wrong)
    # Conditions apply in order, so an earlier bad type raises before a missing name.
    @test_throws TypeError matches(
        info(Base.front(names), Base.front(fields)),
        (),
        false,
        NamedTuple{names}((nothing, Base.tail(types)...))
    )
    @test !matches(
        info(Base.tail(names), Base.tail(fields)),
        (),
        false,
        NamedTuple{names}((Int, nothing, Base.tail(Base.tail(types))...))
    )
    # Mixed value types expose keyword name and value position mismatches.
    for count in (16, 17, 64)
        names = ntuple(i -> Symbol(:typed_keyword_, i), count)
        values = ntuple(i -> i == 1 ? "value" : i, count)
        types = ntuple(i -> i == 1 ? String : Int, count)
        pattern = NamedTuple{names}(types)

        @test matches(info(reverse(names), reverse(values)), (), false, pattern)
        @test !matches(info(reverse(names), values), (), false, pattern)
        @test matches(
            info((:extra, reverse(names)...), (nothing, reverse(values)...)),
            (),
            false,
            pattern
        )
    end
end

@testset "RuntimeArgs matches mixed public keyword calls" begin
    names = ntuple(i -> Symbol(:public_keyword_, i), 17)
    values = ntuple(i -> i == 1 ? "value" : i, 17)
    types = ntuple(i -> i == 1 ? String : Int, 17)
    condition = RuntimeArgs(; NamedTuple{names}(types)...)
    actual = NamedTuple{reverse(names)}(reverse(values))
    keyword_call = Expr(
        :call,
        :target,
        Expr(:parameters, (Expr(:kw, name, value) for (name, value) in pairs(actual))...)
    )
    body = Expr(
        :block,
        :(target(; kwargs...) =
                (push!(events, (; kwargs...)); kwargs[:public_keyword_1])),
        keyword_call
    )
    target = @PointcutCallFunction(:target)

    result =
        runtime_condition_run(body, [Aspect(target & condition, runtime_mark(:matched))])

    @test result.exception === nothing
    @test result.value == "value"
    @test result.observation == [(:matched,), actual]
end

@testset "Guards of alternating unions and conditions build in linear space" begin
    w = AspectWeaver.Weaving
    ready = RuntimeIf(:ready)
    function plan(n)
        pc = @PointcutCallFunction(:f1) & ready
        for i = 2:n
            pc = (pc | PC(:call_function; pattern = Symbol(:f, i))) & ready
        end
        index = w.structure_index(:(f1(1)))
        queries = Dict{Any, Any}()
        id = w.occurrence_id(only(w.select_occurrences!(index, pc, queries)))
        w.GuardPlan(index, pc, queries), id
    end
    # Equal predicates stay separate terms: each may have its own effects.
    built = w.dynamic_guard(plan(64)...)
    @test built[1] === :and && length(built[2]) == 64 && all(==(ready), built[2])
    function allocated(n)
        p, id = plan(n)
        w.dynamic_guard(p, id)
        @allocated w.dynamic_guard(p, id)
    end
    allocated(16)
    # Four times the depth costs about four times the bytes; a copy per level would be 16.
    @test allocated(1024) < 8 * allocated(256)
    a, b, x = RuntimeIf(:a), RuntimeIf(:b), RuntimeIf(:x)
    f, g = @PointcutCallFunction(:f), @PointcutCallFunction(:g)
    index = w.structure_index(:(f(1)))
    id = w.occurrence_id(only(w.select_occurrences!(index, f, Dict{Any, Any}())))
    guard(pc) = w.dynamic_guard(index, pc, Dict{Any, Any}(), id)
    @test guard(((f & a) | g) & b) == (:and, Any[a, b])
    @test guard(((f & a) | (f & b)) & x) == (:and, Any[(:or, Any[a, b]), x])
    @test guard((f & a) & (f & b)) == (:and, Any[a, b])
    @test guard(((g & a) | (g & b)) & x) === false
    @test guard((f | g) & x) == x
    @test guard(g & a) === false
end

@testset "RuntimeArgs preserves global lookup and guard short circuit" begin
    target = @PointcutCallFunction(:target)
    result = runtime_condition_run(
        quote
            target(1)
            global Alias = String
            target(1)
            target("s")
        end,
        [Aspect(target & RuntimeArgs(:Alias), runtime_mark(:hit))];
        init = :(target(x) = x; Alias = Int)
    )
    @test result.exception === nothing
    @test result.observation == [(:hit, 1), (:hit, "s")]
    missing = runtime_condition_run(
        :(target(1, 2)),
        [Aspect(target & RuntimeArgs(:MissingType), runtime_mark(:hit))];
        init = :(target(xs...) = xs)
    )
    @test missing.exception isa UndefVarError
    skipped = runtime_condition_run(
        :(target(1)),
        [
            Aspect(
                target & RuntimeIf(:disabled) & RuntimeArgs(:MissingType),
                runtime_mark(:hit)
            )
        ];
        init = :(target(x) = x; disabled(info) = false)
    )
    @test skipped.exception === nothing
    @test isempty(skipped.observation)
    for (alias, exception) in ((:nothing, TypeError), (1, TypeError), (:Nothing, nothing))
        for (call, condition, hit) in (
            (:(target(nothing)), RuntimeArgs(:Alias), (:hit, nothing)),
            (:(target(1; k = nothing)), RuntimeArgs(:_; k = :Alias), (:hit, 1)),
            (:(target(nothing, 2)), RuntimeArgs(:Alias, :...), (:hit, nothing, 2))
        )
            result = runtime_condition_run(
                call,
                [Aspect(target & condition, runtime_mark(:hit))];
                init = :(target(xs...; k = 0) = xs; Alias = $alias)
            )
            @test result.exception isa something(exception, Nothing)
            @test result.observation == (isnothing(exception) ? [hit] : [])
        end
    end
end

@testset "Cached dynamic membership preserves guard algebra and occurrences" begin
    w = AspectWeaver.Weaving
    shared = :(f(1))
    input = Expr(:block, shared, :(g(2)), shared, :(h(3)))
    index = w.structure_index(input)
    queries = Dict{Any, Any}()
    fpc, gpc, hpc =
        @PointcutCallFunction(:f), @PointcutCallFunction(:g), @PointcutCallFunction(:h)
    arg, predicate = RuntimeArgs(:Int), RuntimeIf(:checked)
    allnodes = w.selected_nodes!(index, fpc | gpc | hpc, queries)
    fids = Set(w.occurrence_id(node) for node in w.selected_nodes!(index, fpc, queries))
    gids = Set(w.occurrence_id(node) for node in w.selected_nodes!(index, gpc, queries))
    @test length(fids) == 2
    cases = (
        (
            (fpc & arg) | (gpc & predicate),
            id -> id in fids ? arg : id in gids ? predicate : false
        ),
        (fpc | (gpc & predicate), id -> id in fids ? true : id in gids ? predicate : false),
        (
            ((fpc | gpc) & arg) & ((gpc | hpc) & predicate),
            id -> id in gids ? (:and, Any[arg, predicate]) : false
        )
    )
    for (pc, expected) in cases
        memberships = IdDict{Vector, Set{Int}}()
        for node in allnodes
            id = w.occurrence_id(node)
            @test w.dynamic_guard(index, pc, queries, id, memberships) == expected(id)
            @test w.dynamic_guard(index, pc, queries, id) == expected(id)
        end
        nodes = w.selected_nodes!(index, pc, queries)
        @test w.guarded_occurrences(index, pc, nodes, queries) == [
            w.occurrence_id(node) for
            node in nodes if expected(w.occurrence_id(node)) !== true
        ]
    end
end

@testset "Guard states agree with built guards" begin
    w = AspectWeaver.Weaving
    input = Expr(:block, :(f(1)), :(g(2)), :(f(3)), :(h(4)), :(k(5)))
    index = w.structure_index(input)
    queries = Dict{Any, Any}()
    fpc, gpc, hpc =
        @PointcutCallFunction(:f), @PointcutCallFunction(:g), @PointcutCallFunction(:h)
    arg, predicate, target = RuntimeArgs(:Int), RuntimeIf(:checked), RuntimeTarget(:g)
    cases = Pointcut[
        fpc|gpc,
        (fpc&arg)|(gpc&predicate),
        fpc|(gpc&predicate),
        (gpc&predicate)|fpc|(fpc&arg),
        ((fpc|gpc)&arg)&((gpc|hpc)&predicate),
        (fpc|gpc)&(gpc|hpc),
        Except(fpc | (gpc & target), gpc),
        Except((fpc&arg)|gpc, hpc)|(hpc&predicate),
        (fpc&arg&predicate)|(fpc&predicate),
        foldl(|, [fpc & RuntimeIf(Symbol(:p, i)) for i = 1:6]),
        foldl(|, [fpc&RuntimeIf(Symbol(:p, i)) for i = 1:6])|fpc
    ]
    all_ids = [
        w.occurrence_id(node) for node in w.selected_nodes!(index, fpc | gpc | hpc, queries)
    ]
    for pc in cases, memberships in (nothing, IdDict{Vector, Set{Int}}())
        plan = w.GuardPlan(index, pc, queries, memberships)
        for id in all_ids
            guard = w.dynamic_guard(index, pc, queries, id)
            @test w.guard_state(plan, id) === w.guard_state(guard)
            @test (w.guard_state(plan, id) !== w.GuardTrue) == (guard !== true)
        end
        nodes = w.selected_nodes!(index, pc, queries)
        @test w.guarded_occurrences(index, pc, nodes, queries) == [
            w.occurrence_id(node) for node in nodes if
            w.dynamic_guard(index, pc, queries, w.occurrence_id(node)) !== true
        ]
    end
end

@testset "Dynamic memberships rebuild after selection observers" begin
    w = AspectWeaver.Weaving
    pc = @PointcutCallFunction(:target)
    guarded = pc & RuntimeArgs(:Int)
    aspects =
        [Aspect(guarded, runtime_mark(:first)), Aspect(guarded, runtime_mark(:second))]
    queries = Dict{Any, Any}()
    observer(index, aspect, nodes, guards) = begin
        aspect == 2 && empty!(w.selected_nodes!(index, pc, queries))
        nothing
    end
    input = Expr(:block, [:(target($i)) for i = 1:16]...)
    original = deepcopy(input)
    selected =
        w.weaver(aspects; selection_queries = queries, selection_observer = observer)(input)
    guards = Any[]
    function visit(ex)
        ex isa Expr || return
        ex.head == :aj && push!(guards, [layer.guard for layer in ex.args[1].layers])
        foreach(visit, ex.args)
    end
    visit(selected)
    @test input == original
    @test guards == [Any[RuntimeArgs(:Int), false] for _ = 1:16]
end

@testset "Guarded Around passes replaced arguments to inner layers" begin
    init = :(replaced(info) = info.args[1] === 2)
    observe = @AdviceAroundWithArgs(
        jp -> :((p, context...) -> (push!(events, (:info, last(context).args)); p()))
    )
    replace = @AdviceAround(jp -> :(p -> (p(), p((2,), (k = 3,)))))
    for pc in (PC(:call_function; pattern = :f), PC(:execution_function; pattern = :f))
        simple = runtime_condition_run(
            quote
                f(x) = x
                f(1)
            end,
            [Aspect(pc & RuntimeArgs(:Int), @AdviceAround(jp -> :(p -> p((2,), (;)))))]
        )
        @test simple.exception === nothing
        @test simple.value === 2
        result = runtime_condition_run(
            quote
                f(x; k = 0) = (push!(events, (:body, x, k)); x)
                (f(1), f("s"; k = 1))
            end,
            [
                Aspect(pc & RuntimeArgs(:Int), replace),
                Aspect(pc & RuntimeIf(:replaced), runtime_mark(:inner)),
                Aspect(pc & RuntimeArgs(:Int), observe)
            ];
            init
        )
        @test result.exception === nothing
        @test result.value == ((1, 2), "s")
        @test result.observation == [
            (:info, (1,)),
            (:body, 1, 0),
            (:inner, 2),
            (:info, (2,)),
            (:body, 2, 3),
            (:body, "s", 1)
        ]
    end
end

@testset "RuntimeTarget selects calls by their resolved callee" begin
    calls = PC(:call_function; pattern = :f)
    body = quote
        apply29(f, x) = f(x)
        (apply29(sin, 0.5), apply29(cos, 0.5))
    end
    for name in (:sin, :(Base.sin))
        result = runtime_condition_run(
            body,
            [Aspect(calls & RuntimeTarget(name), runtime_mark(:sin))]
        )
        @test result.exception === nothing
        @test result.value == (sin(0.5), cos(0.5))
        @test result.observation == [(:sin, 0.5)]
    end
    # The name resolves as a global of the consumer module; locals never shadow it.
    shadowed = runtime_condition_run(
        quote
            apply29(f, x) = (sin = cos; f(x))
            (apply29(sin, 0.5), apply29(cos, 0.5))
        end,
        [Aspect(calls & RuntimeTarget(:sin), runtime_mark(:sin))]
    )
    @test shadowed.observation == [(:sin, 0.5)]
    # Composes with other dynamic conditions on the same layer.
    both = runtime_condition_run(
        quote
            apply29(f, x) = f(x)
            (apply29(sin, 0.5), apply29(sin, 1), apply29(cos, 1))
        end,
        [Aspect(calls & RuntimeTarget(:sin) & RuntimeArgs(:Int), runtime_mark(:hit))]
    )
    @test both.observation == [(:hit, 1)]
    either = runtime_condition_run(
        quote
            apply29(f, x) = f(x)
            (apply29(sin, 0.5), apply29(cos, 1), apply29(tan, 0.5))
        end,
        [
            Aspect(
                (calls & RuntimeTarget(:sin)) | (calls & RuntimeTarget(:cos)),
                runtime_mark(:hit)
            )
        ]
    )
    @test either.observation == [(:hit, 0.5), (:hit, 1)]
end

@testset "RuntimeTarget reads the callee the frame resolved once" begin
    # A computed callee is evaluated once, before the guard.
    factory = runtime_condition_run(
        quote
            make(g) = (push!(events, :factory); g)
            (make(sin)(0.5), make(cos)(0.5))
        end,
        [Aspect(PC(:call_function; argc = 1) & RuntimeTarget(:sin), runtime_mark(:sin))]
    )
    @test factory.exception === nothing
    @test factory.value == (sin(0.5), cos(0.5))
    @test factory.observation == [:factory, (:sin, 0.5), :factory]
    # An indexed callee reads its index and element once.
    indexed = runtime_condition_run(
        quote
            handlers = Any[sin, cos]
            at(i) = (push!(events, (:index, i)); i)
            (handlers[at(1)](0.5), handlers[at(2)](0.5))
        end,
        [
            Aspect(
                PC(:call_function; pattern = :handlers) & RuntimeTarget(:cos),
                runtime_mark(:cos)
            )
        ]
    )
    @test indexed.exception === nothing
    @test indexed.value == (sin(0.5), cos(0.5))
    @test indexed.observation == [(:index, 1), (:index, 2), (:cos, 0.5)]
    # A callee rebound inside its own arguments is the target Julia calls.
    native = (f -> f((f = cos; 0.5)))(sin)
    rebound = runtime_condition_run(
        quote
            rebind(f) = f((f = cos; 0.5))
            rebind(sin)
        end,
        [
            Aspect(
                PC(:call_function; pattern = :f) & RuntimeTarget(:sin),
                runtime_mark(:sin)
            )
        ]
    )
    @test rebound.exception === nothing
    @test rebound.value == native
    @test rebound.observation == (native == sin(0.5) ? [(:sin, 0.5)] : [])
    # A do block call compares its callee, not the do callback.
    block = runtime_condition_run(
        quote
            twice(g, x) = g(g(x))
            once(g, x) = g(x)
            run_with(f) = f(1) do y
                y + 1
            end
            (run_with(twice), run_with(once))
        end,
        [
            Aspect(
                PC(:call_function; pattern = :f) & RuntimeTarget(:twice),
                runtime_mark(:do)
            )
        ]
    )
    @test block.exception === nothing
    @test block.value == (3, 2)
    @test length(block.observation) == 1 && first(only(block.observation)) == :do
end

@testset "RuntimeTarget keeps the saved callee after Around replaces arguments" begin
    calls = PC(:call_function; pattern = :f)
    replace = @AdviceAround(jp -> :(p -> p((1,), (;))))
    result = runtime_condition_run(
        quote
            apply29(f, x) = f(x)
            (apply29(sin, 0.5), apply29(cos, 0.5))
        end,
        [
            Aspect(calls, replace),
            Aspect(calls & RuntimeTarget(:sin), runtime_mark(:sin)),
            Aspect(calls & RuntimeArgs(:Int), runtime_mark(:int))
        ]
    )
    @test result.exception === nothing
    @test result.value == (sin(1), cos(1))
    @test result.observation == [(:sin, 1), (:int, 1), (:int, 1)]
end

@testset "RuntimeTarget applies only to call joinpoints" begin
    before = @AdviceBefore(jp -> :(() -> nothing))
    for (body, pc) in (
        (:(work(x) = x), PC(:execution_function; pattern = :work)),
        (:(x = 1), PC(:assignment; pattern = :x)),
        (:(y = x.f), PC(:reference_struct; pattern = :x))
    )
        aspects = [Aspect(pc & RuntimeTarget(:sin), before)]
        err = try
            runtime_condition_weave(body, aspects)
            nothing
        catch e
            e
        end
        @test err isa ArgumentError && occursin("RuntimeTarget", err.msg)
        diagnostics = WeaveDiagnostic[]
        weave(body, aspects; strict = false, diagnostics)
        @test any(
            d -> d.kind == :unsupported && occursin("RuntimeTarget", d.message),
            diagnostics
        )
    end
    # Composition with an unconditional execution is decided per position.
    mixed = runtime_condition_run(
        quote
            work(f, x) = f(x)
            (work(sin, 0.5), work(cos, 0.5))
        end,
        [
            Aspect(
                PC(:execution_function; pattern = :work) |
                (PC(:call_function; pattern = :f) & RuntimeTarget(:sin)),
                runtime_mark(:hit)
            )
        ]
    )
    @test mixed.exception === nothing
    @test mixed.observation == [(:hit, sin, 0.5), (:hit, 0.5), (:hit, cos, 0.5)]
end

@testset "RuntimeIf bound to a provider module ignores the woven module's names" begin
    # Two anonymous providers share a name; the woven module binds neither.
    provider = Module(:RuntimeIfProvider53)
    twin = Module(:RuntimeIfProvider53)
    Core.eval(provider, :(accept(info) = info.args[1] > 0))
    Core.eval(provider, :(gate = info -> true))
    Core.eval(twin, :(accept(info) = true))
    target = @PointcutCallFunction(:target)
    run(condition, body) = runtime_condition_run(
        body,
        [Aspect(target & condition, runtime_mark(:hit))];
        # A global of the same name in the woven module is never read.
        init = :(target(x) = x; accept(info) = error("woven module accept"))
    )
    body = quote
        target(1)
        target(-1)
        # Nor does a local of the same name shadow the provider's binding.
        local_accept() = (accept = info -> true; target(-2))
        local_accept()
    end
    bound = run(RuntimeIf(GlobalRef(provider, :accept)), body)
    @test bound.exception === nothing
    @test bound.observation == [(:hit, 1)]
    @test !isdefined(bound.scope, :RuntimeIfProvider53)
    other = run(RuntimeIf(GlobalRef(twin, :accept)), body)
    @test other.exception === nothing
    @test other.observation == [(:hit, 1), (:hit, -1), (:hit, -2)]
    # The binding is read when the guard is entered, by the usual rules.
    gate = RuntimeIf(GlobalRef(provider, :gate))
    output =
        runtime_condition_weave(:(target(1)), [Aspect(target & gate, runtime_mark(:hit))])
    scope = Module(gensym(:Fixture))
    Core.eval(scope, :(events = Any[]; target(x) = x))
    Core.eval(scope, output)
    Core.eval(provider, :(gate = info -> false))
    Core.eval(scope, output)
    @test Core.eval(scope, :events) == [(:hit, 1)]
    missing = run(RuntimeIf(GlobalRef(provider, :absent)), :(target(1)))
    @test missing.exception isa UndefVarError
    Core.eval(provider, :(notbool(info) = 1))
    notbool = run(RuntimeIf(GlobalRef(provider, :notbool)), :(target(1)))
    @test notbool.exception isa TypeError
end

@testset "Rewrite layers keep the original only where a guard needs it" begin
    target = @PointcutCallFunction(:target)
    calls = Any[]
    # A generator that mutates the expression it receives: it renames the callee of a
    # call, and puts a mark first in a block.
    renaming(label, callee) = @AdviceRewrite(
        (jp, ex) -> begin
            push!(calls, (label, ex.head))
            if Meta.isexpr(ex, :call)
                ex.args[1] = callee
            else
                pushfirst!(ex.args, :(push!(events, $(QuoteNode(label)))))
            end
            ex
        end
    )
    body = quote
        target(x) = (push!(events, (:target, x)); x)
        other(x) = (push!(events, (:other, x)); 10x)
        third(x) = (push!(events, (:third, x)); 100x)
        (target(1), target(-1))
    end
    init = :(positive(info) = info.args[1] > 0)
    run(aspects) = (empty!(calls); runtime_condition_run(body, aspects; init))
    # Unconditional: the mutated expression is the woven call.
    result = run([Aspect(target, renaming(:a, :other))])
    @test result.exception === nothing
    @test result.value == (10, -10)
    @test result.observation == [(:other, 1), (:other, -1)]
    @test calls == [(:a, :call), (:a, :call)]
    # Guarded: the false branch runs the expression from before the mutation.
    result = run([Aspect(target & RuntimeIf(:positive), renaming(:a, :other))])
    @test result.value == (10, -1)
    @test result.observation == [(:other, 1), (:target, -1)]
    @test calls == [(:a, :call), (:a, :call)]
    # Stacked layers call each generator once per site, inner layers first.
    expected = [(:inner, :call), (:outer, :block), (:inner, :call), (:outer, :block)]
    result = run([
        Aspect(target, renaming(:outer, :third)),
        Aspect(target & RuntimeIf(:positive), renaming(:inner, :other))
    ])
    @test result.value == (10, -1)
    @test result.observation == [:outer, (:other, 1), :outer, (:target, -1)]
    @test calls == expected
    result = run([
        Aspect(target & RuntimeIf(:positive), renaming(:outer, :third)),
        Aspect(target, renaming(:inner, :other))
    ])
    @test result.value == (10, -10)
    @test result.observation == [:outer, (:other, 1), (:other, -1)]
    @test calls == expected
end

@testset "A dynamic condition on empty Advice never runs" begin
    pc = PC(:call_function; pattern = :identity)
    live = Aspect(pc, @AdviceBefore(jp -> :(() -> nothing)))
    # The call frame an applied guard would need is the only `function` form here.
    has_call_frame(ex) =
        ex isa Expr && (ex.head === :function || any(has_call_frame, ex.args))
    for predicate in
        (:(hit(info) = (push!(calls, :hit); true)), :(hit(info) = error("ran")))
        source = quote
            calls = Symbol[]
            $predicate
            value = identity(1)
            (value, copy(calls))
        end
        empty = Aspect(pc & RuntimeIf(:hit), @AdviceNothing())
        for aspects in ([empty], [empty, live], [live, empty])
            woven = weave(deepcopy(source), aspects; call_scope = :complete)
            @test !has_call_frame(woven)
            @test Core.eval(Module(gensym(:EmptyGuard)), woven) == (1, Symbol[])
        end
    end
    diagnostics = WeaveDiagnostic[]
    weave(
        quote
            identity(1)
        end,
        [Aspect(pc & RuntimeIf(:hit), @AdviceNothing())];
        call_scope = :complete,
        diagnostics
    )
    @test only(d for d in diagnostics if d.kind === :matched).selected_count == 1
end
