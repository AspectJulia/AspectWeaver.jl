cflow_weave(ex, aspects; kwargs...) =
    public_weave(ex, aspects; call_scope = :complete, kwargs...)

cflow_mark(label) = @AdviceBeforeWithArgs(
    jp ->
        :((context...) -> push!(events, ($(QuoteNode(label)), last(context).args...)))
)

function cflow_run(body, aspects)
    run_fixture(
        (init = :(events = Any[]), body, observe = :(copy(events)));
        transform = ex -> cflow_weave(ex, aspects)
    )
end

@testset "CFlow includes and CFlowBelow excludes the entry" begin
    f = @PointcutExecutionFunction(:f)
    recursive = quote
        f(n) = n > 0 ? f(n-1) : nothing
        f(2)
    end
    @test cflow_run(recursive, [Aspect(f & CFlow(f), cflow_mark(:in))]).observation ==
          [(:in, 2), (:in, 1), (:in, 0)]
    @test cflow_run(recursive, [Aspect(f & CFlowBelow(f), cflow_mark(:below))]).observation ==
          [(:below, 1), (:below, 0)]
    # A call entry is a different joinpoint from the execution it reaches.
    calls = @PointcutCallFunction(:f)
    @test cflow_run(recursive, [Aspect(f & CFlowBelow(calls), cflow_mark(:x))]).observation ==
          [(:x, 2), (:x, 1), (:x, 0)]
    # Mutual recursion: g is below f only after f has been entered.
    mutual = quote
        f(n) = n > 0 ? g(n-1) : nothing
        g(n) = n > 0 ? f(n-1) : nothing
        g(3)
    end
    g = @PointcutExecutionFunction(:g)
    @test cflow_run(mutual, [Aspect(g & CFlowBelow(f), cflow_mark(:g))]).observation ==
          [(:g, 1)]
end

@testset "CFlow state is restored and isolated per Task" begin
    f = @PointcutExecutionFunction(:f)
    target = @PointcutCallFunction(:target)
    for condition in (CFlow, CFlowBelow)
        body = quote
            target(x) = x
            child() = target(:child)
            function f(fail)
                target(:parent)
                fetch(@async child())
                target(:parent_after)
                fail && throw(DomainError(0))
                return :done
            end
            f(false)
            target(:outside_normal)
            try
                f(true)
            catch err
                push!(events, (:caught, typeof(err)))
            end
            target(:outside_throw)
        end
        result = cflow_run(body, [Aspect(target & condition(f), cflow_mark(:t))])
        @test result.exception === nothing
        @test result.observation == [
            (:t, :parent),
            (:t, :parent_after),
            (:t, :parent),
            (:t, :parent_after),
            (:caught, DomainError)
        ]
        @test isempty(
            get(task_local_storage(), AspectWeaver.Weaving.CFLOW_STATE_KEY, Dict())
        )
    end
end

@testset "CFlow lifetime across advice, proceed and separate weaves" begin
    f = @PointcutExecutionFunction(:f)
    target = @PointcutCallFunction(:target)
    flow = CFlow(f)
    # Functions called by advice at the entry run inside the entry state, even when
    # the advice skips the body. Advice code itself is not woven, so it calls a
    # woven helper.
    skip = @AdviceAround(jp -> :(p -> helper()))
    twice = @AdviceAround(jp -> :(p -> (p(); p())))
    body = quote
        target(x) = x
        helper() = target(:advice)
        f() = target(:body)
        f()
    end
    for (around, expected) in ((skip, [(:t, :advice)]), (twice, [(:t, :body), (:t, :body)]))
        result = cflow_run(body, [Aspect(f, around), Aspect(target & flow, cflow_mark(:t))])
        @test result.observation == expected
    end
    for condition in (CFlow, CFlowBelow), shared in (true, false)
        entry_flow = condition(f)
        target_flow = shared ? entry_flow : condition(f)
        scope = Module(gensym(:CFlowSeparate))
        Core.eval(scope, :(events = Any[]; target(x) = x))
        Core.eval(
            scope,
            cflow_weave(:(f() = helper()), [Aspect(target & entry_flow, cflow_mark(:t))])
        )
        Core.eval(
            scope,
            cflow_weave(
                :(helper() = target(:other_file)),
                [Aspect(target & target_flow, cflow_mark(:t))]
            )
        )
        Core.eval(scope, :(f(); target(:outside)))
        @test Core.eval(scope, :events) == (shared ? [(:t, :other_file)] : [])
        @test isempty(
            get(task_local_storage(), AspectWeaver.Weaving.CFLOW_STATE_KEY, Dict())
        )
    end
end

# Test loads Random; the package does not depend on it.
const CFlowRandom = Test.Random

@testset "CFlow state ids do not depend on the user RNG" begin
    f = @PointcutExecutionFunction(:f)
    g = @PointcutExecutionFunction(:g)
    target = @PointcutCallFunction(:target)
    CFlowRandom.seed!(123)
    expected = rand()
    CFlowRandom.seed!(123)
    CFlow(f)
    CFlowBelow(f)
    @test rand() == expected
    for (first, second) in
        ((CFlow, CFlow), (CFlowBelow, CFlowBelow), (CFlow, CFlowBelow), (CFlowBelow, CFlow))
        CFlowRandom.seed!(123)
        in_f = first(f)
        CFlowRandom.seed!(123)
        in_g = second(g)
        @test in_f.id != in_g.id
        body = quote
            target(x) = x
            f() = target(:f)
            g() = target(:g)
            f()
            g()
        end
        aspects = [
            Aspect(target & in_f, cflow_mark(:in_f)),
            Aspect(target & in_g, cflow_mark(:in_g))
        ]
        @test cflow_run(body, aspects).observation == [(:in_f, :f), (:in_g, :g)]
    end
    # A CFlowBelow entry must not count a CFlow entry as a level of its own.
    CFlowRandom.seed!(123)
    below_f = CFlowBelow(f)
    CFlowRandom.seed!(123)
    in_g = CFlow(g)
    body = quote
        f(n) = n > 0 ? f(n - 1) : nothing
        g() = f(0)
        f(1)
        g()
    end
    aspects = [Aspect(f & below_f, cflow_mark(:below)), Aspect(g & in_g, cflow_mark(:g))]
    @test cflow_run(body, aspects).observation == [(:below, 0), (:g,)]
end

@testset "CFlow entries reject unsupported joinpoints" begin
    advice = @AdviceBefore(jp -> :(() -> nothing))
    target = @PointcutCallFunction(:target)
    for entry in (@PointcutAssignment(:x), @PointcutFor())
        body = quote
            x = 1
            for i = 1:2
                target(i)
            end
        end
        @test_throws ArgumentError cflow_weave(
            body,
            [Aspect(target & CFlow(entry), advice)]
        )
        diagnostics = WeaveDiagnostic[]
        weave(
            body,
            [Aspect(target & CFlow(entry), advice)];
            strict = false,
            diagnostics,
            call_scope = :complete
        )
        @test any(d -> d.kind == :unsupported, diagnostics)
    end
end

@testset "CFlow entries follow the broadcast placement check" begin
    advice = @AdviceBefore(jp -> :(() -> 0))
    missing_target = @PointcutCallFunction(:missing)
    f = @PointcutCallFunction(:f)
    raw = quote
        f(x) = x
        r = @. f(1)
    end
    message = "Advice inside an unexpanded @. argument is unsupported"
    plain = try
        cflow_weave(raw, [Aspect(f, advice)])
        nothing
    catch err
        err
    end
    @test plain isa ArgumentError && occursin(message, plain.msg)
    for condition in (CFlow, CFlowBelow), strict in (true, false)
        diagnostics = WeaveDiagnostic[]
        err = try
            weave(
                raw,
                [Aspect(missing_target & condition(f), advice)];
                strict,
                diagnostics,
                call_scope = :complete
            )
            nothing
        catch err
            err
        end
        @test err isa ArgumentError && occursin(message, err.msg)
        strict || @test any(d -> d.kind == :unsupported, diagnostics)
    end
    # An entry on an inner fused broadcast is rejected without breaking fusion.
    fused = quote
        f(x) = x
        xs = [1, 2]
        identity.(f.(xs))
    end
    fused_err = try
        cflow_weave(fused, [Aspect(missing_target & CFlow(f), advice)])
        nothing
    catch err
        err
    end
    @test fused_err isa ArgumentError &&
          occursin("Advice on an inner fused broadcast is unsupported", fused_err.msg)
    # Explicit dotted syntax and an expanded AST keep the entry working.
    target = @PointcutCallFunction(:target)
    dotted =
        Expr(:macrocall, Symbol("@__dot__"), nothing, :(identity($(Expr(:$, :(f(1)))))))
    for operation in (:(identity.(f(1))), macroexpand(Main, dotted))
        body = quote
            target(x) = x
            f(x) = target(x)
            r = $operation
        end
        for condition in (CFlow, CFlowBelow)
            result = cflow_run(body, [Aspect(target & condition(f), cflow_mark(:t))])
            @test result.exception === nothing
            @test result.observation == [(:t, 1)]
        end
    end
end

@testset "Entry-only executions keep destructuring and return conversion" begin
    target = @PointcutCallFunction(:target)
    for (entry, body) in (
        (@PointcutExecutionFunction(:f), quote
            target(x) = x
            f((a, b)::Tuple) = target(a+b)
            f((1, 2))
        end),
        (@PointcutExecutionFunction(:g), quote
            target(x) = x
            g((a, b))::Float64 = target(a*b)
            g((2, 3))
        end)
    )
        aspects = [Aspect(target & CFlow(entry), cflow_mark(:t))]
        compare_fixture(
            (init = :(events = Any[]), body, observe = :(nothing));
            transform = ex -> cflow_weave(ex, aspects)
        )
        result = cflow_run(body, aspects)
        @test result.exception === nothing
        @test length(result.observation) == 1
    end
end

@testset "NoArg control-flow guards preserve caller operands" begin
    target = @PointcutCallFunction(:target)
    entry = @PointcutExecutionFunction(:entry)
    noop = @AdviceBefore(_ -> :(() -> nothing))
    for condition in (CFlow, CFlowBelow), active in (false, true)
        aspects = [Aspect(target & condition(entry), noop)]
        for work in (
            quote
                function work()
                    target(return 7)
                    9
                end
            end,
            quote
                function work()
                    target((x = 3; x))
                    x
                end
            end,
            quote
                function work()
                    n = 0
                    for i = 1:3
                        target(i == 2 ? break : (n += 1))
                    end
                    n
                end
            end,
            quote
                function work()
                    n = 0
                    for i = 1:3
                        target(i == 2 ? continue : (n += 1))
                    end
                    n
                end
            end,
            quote
                function work()
                    target((push!(events, :arg); 1); k = (push!(events, :kw); 2))
                end
            end
        )
            body = quote
                target(x; k = 0) = (push!(events, (:body, x, k)); x + k)
                $work
                entry() = work()
                $(active ? :(entry()) : :(work()))
            end
            fixture = (init = :(events = Any[]), body, observe = :(copy(events)))
            result = compare_fixture(fixture; transform = ex -> cflow_weave(ex, aspects))
            @test result.original.exception === nothing
            @test result.transformed.exception === nothing
            @test result.transformed.input_unchanged
        end
    end
end

@testset "CFlow shares the entry table across identities and recursive exits" begin
    entry = @PointcutExecutionFunction(:entry)
    target = @PointcutCallFunction(:target)
    aspects = [
        Aspect(target & CFlow(entry), cflow_mark(:in)),
        Aspect(target & CFlowBelow(entry), cflow_mark(:below))
    ]
    for fail in (false, true)
        result = cflow_run(quote
            target(x) = x
            function entry(n)
                target(n)
                n > 0 && entry(n-1)
                n == 0 && $fail && throw(DomainError(n))
                nothing
            end
            entry(1)
            target(:outside)
        end, aspects)
        expected = Any[(:in, 1), (:below, 1), (:in, 0), (:below, 0)]
        @test fail ? result.exception isa DomainError : result.exception === nothing
        @test result.observation == expected
        @test isempty(
            get(task_local_storage(), AspectWeaver.Weaving.CFLOW_STATE_KEY, Dict())
        )
    end
end

@testset "CFlow keys retain full identities across hash collisions" begin
    w = AspectWeaver.Weaving
    a = UInt128(0x1234)
    b = (UInt128(1) << Sys.WORD_SIZE) | a
    absent = (UInt128(2) << Sys.WORD_SIZE) | a
    @test isbitstype(w.CFlowKey)
    @test w.CFlowKey(b).id === b
    @test w.CFlowKey(a) != w.CFlowKey(b)
    @test !isequal(w.CFlowKey(a), w.CFlowKey(b))
    for seed in (UInt(0), UInt(17), typemax(UInt))
        @test hash(w.CFlowKey(a), seed) === hash(w.CFlowKey(b), seed)
    end
    seen = fetch(
        @async begin
            counts = w.cflow_counts()
            initial = (w.cflow_depth(a), w.cflow_depth(b), w.cflow_depth(absent))
            w.cflow_enter!(counts, a)
            w.cflow_enter!(counts, b)
            w.cflow_enter!(counts, a)
            active = (w.cflow_depth(a), w.cflow_depth(b), w.cflow_depth(absent))
            yield()
            same_table = w.cflow_counts() === counts
            problem = ErrorException("colliding CFlow cleanup")
            child = fetch(
                @async begin
                    child_initial = (w.cflow_depth(a), w.cflow_depth(b))
                    child_counts = w.cflow_counts()
                    w.cflow_enter!(child_counts, b)
                    child_active = nothing
                    child_caught = false
                    try
                        yield()
                        child_active = (w.cflow_depth(a), w.cflow_depth(b))
                        throw(problem)
                    catch err
                        child_caught = err === problem
                    finally
                        w.cflow_exit!(child_counts, b)
                    end
                    (;
                        initial = child_initial,
                        active = child_active,
                        caught = child_caught,
                        distinct = child_counts !== counts,
                        empty = isempty(child_counts)
                    )
                end
            )
            recursion_depths = Int[]
            function nested(n)
                w.cflow_enter!(counts, b)
                try
                    push!(recursion_depths, w.cflow_depth(b))
                    n == 0 && throw(problem)
                    nested(n - 1)
                finally
                    w.cflow_exit!(counts, b)
                end
            end
            caught = try
                nested(3)
                false
            catch err
                err === problem
            end
            restored = (w.cflow_depth(a), w.cflow_depth(b))
            w.cflow_exit!(counts, a)
            after_first = (w.cflow_depth(a), w.cflow_depth(b))
            w.cflow_exit!(counts, b)
            after_second = (w.cflow_depth(a), w.cflow_depth(b))
            w.cflow_exit!(counts, a)
            empty = isempty(counts)
            ids = [(UInt128(i) << Sys.WORD_SIZE) | a for i = 1:64]
            foreach(id -> w.cflow_enter!(counts, id), ids)
            all_present =
                length(counts) == 64 && all(id -> w.cflow_depth(id) == 1, ids)
            foreach(id -> w.cflow_exit!(counts, id), reverse(ids))
            (;
                initial,
                active,
                same_table,
                child,
                recursion_depths,
                caught,
                restored,
                after_first,
                after_second,
                empty,
                all_present,
                final_empty = isempty(counts)
            )
        end
    )
    @test seen.initial == (0, 0, 0)
    @test seen.active == (2, 1, 0)
    @test seen.same_table
    @test seen.child.initial == (0, 0)
    @test seen.child.active == (0, 1)
    @test seen.child.caught && seen.child.distinct && seen.child.empty
    @test seen.recursion_depths == [2, 3, 4, 5]
    @test seen.caught
    @test seen.restored == (2, 1)
    @test seen.after_first == (1, 1)
    @test seen.after_second == (1, 0)
    @test seen.empty && seen.all_present && seen.final_empty
end

@testset "Generated CFlow and CFlowBelow guards separate colliding identities" begin
    w = AspectWeaver.Weaving
    outer = CFlow(@PointcutExecutionFunction(:outer))
    inner = CFlowBelow(@PointcutExecutionFunction(:inner))
    ids = Dict(
        outer.id => UInt128(0xbad),
        inner.id => (UInt128(1) << Sys.WORD_SIZE) | UInt128(0xbad)
    )
    @test hash(w.CFlowKey(ids[outer.id])) == hash(w.CFlowKey(ids[inner.id]))
    replaced = Set{UInt128}()
    # Rename generated literal IDs injectively; public constructors remain random.
    function rename_ids(ex)
        if ex isa UInt128 && haskey(ids, ex)
            push!(replaced, ex)
            ids[ex]
        elseif ex isa Expr
            Expr(ex.head, map(rename_ids, ex.args)...)
        elseif ex isa QuoteNode
            QuoteNode(rename_ids(ex.value))
        else
            ex
        end
    end
    body = quote
        target(x) = x
        function inner(fail)
            target(:b)
            yield()
            fail && throw(problem)
            target(:after_b)
        end
        function outer(fail)
            target(:a)
            inner(fail)
            target(:after_a)
        end
        inner(false)
        outer(false)
        try
            outer(true)
        catch err
            push!(events, (:caught, typeof(err)))
        end
        target(:outside)
    end
    original = deepcopy(body)
    aspects = [
        Aspect(@PointcutCallFunction(:target) & outer, cflow_mark(:A)),
        Aspect(@PointcutCallFunction(:target) & inner, cflow_mark(:B))
    ]
    result = run_fixture(
        (
            init = :(events = Any[]; problem = ErrorException("woven collision")),
            body,
            observe = :(copy(events))
        );
        transform = ex -> rename_ids(cflow_weave(ex, aspects))
    )
    @test replaced == Set(keys(ids))
    @test result.exception === nothing
    @test result.value === :outside
    @test result.observation == [
        (:B, :b),
        (:B, :after_b),
        (:A, :a),
        (:A, :b),
        (:B, :b),
        (:A, :after_b),
        (:B, :after_b),
        (:A, :after_a),
        (:A, :a),
        (:A, :b),
        (:B, :b),
        (:caught, ErrorException)
    ]
    @test body == original
    @test isempty(get(task_local_storage(), w.CFLOW_STATE_KEY, Dict()))
end

@testset "CFlow propagates into child Tasks only when requested" begin
    entry = @PointcutExecutionFunction(:entry)
    target = @PointcutCallFunction(:target)
    body = quote
        target(x) = x
        function entry()
            target(:parent)
            fetch(Threads.@spawn target(:spawn))
            fetch(@async target(:async))
            Threads.@threads for i = 1:2
                target(:threads)
            end
            # Created inside the entry, run after it returns.
            Threads.@spawn (wait(gate); target(:late))
        end
        late = entry()
        notify(gate)
        fetch(late)
        fetch(Threads.@spawn target(:outside_task))
        target(:outside)
    end
    # Children may run on other threads; the advice serializes its record.
    mark(label) = @AdviceBeforeWithArgs(
        jp -> :(
            (refs, info) -> lock(
                () -> push!(events, ($(QuoteNode(label)), info.args[1])),
                events_lock
            )
        )
    )
    run(aspects) = run_fixture(
        (
            init = :(events = Any[]; events_lock = ReentrantLock(); gate = Base.Event()),
            body,
            observe = :(sort!(copy(events); by = string))
        );
        transform = ex -> cflow_weave(ex, aspects)
    )
    for propagate in (false, true)
        if propagate && !isdefined(Base, :ScopedValues)
            @test_throws ArgumentError CFlow(entry; propagate_tasks = true)
            @test_throws ArgumentError CFlowBelow(entry; propagate_tasks = true)
            continue
        end
        flow = CFlow(entry; propagate_tasks = propagate)
        below = CFlowBelow(entry; propagate_tasks = propagate)
        result =
            run([Aspect(target & flow, mark(:in)), Aspect(target & below, mark(:below))])
        @test result.exception === nothing
        children = propagate ? [:async, :late, :spawn, :threads, :threads] : Symbol[]
        expected =
            [(label, x) for label in (:below, :in) for x in sort!([:parent; children])]
        @test result.observation == sort!(expected; by = string)
        @test isempty(
            get(task_local_storage(), AspectWeaver.Weaving.CFLOW_STATE_KEY, Dict())
        )
        # The default keeps the per-Task table; the scoped value is opt-in.
        text = string(cflow_weave(body, [Aspect(target & flow, mark(:in))]))
        @test occursin("cflow_scope", text) == propagate
        @test occursin("cflow_counts", text) == !propagate
    end
end

@testset "Propagated CFlow restores state, nests and round-trips" begin
    isdefined(Base, :ScopedValues) || return
    w = AspectWeaver.Weaving
    entry = @PointcutExecutionFunction(:entry)
    target = @PointcutCallFunction(:target)
    flow = CFlow(entry; propagate_tasks = true)
    below = CFlowBelow(entry; propagate_tasks = true)
    @test flow != CFlow(entry) && hash(flow) != hash(CFlow(entry))
    text = repr(target & flow & below)
    @test occursin("propagate_tasks = true", text)
    restored = parse_pointcut(text)
    @test restored.conditions[1] == flow && restored.conditions[1].id != flow.id
    @test restored.conditions[2] == below
    @test repr(restored) == text
    @test_throws ArgumentError parse_pointcut(
        "PC(:call_function; pattern=:target) & CFlow(PC(:call_function; pattern=:f); propagate_tasks = 1)"
    )
    # Recursion, an exception and a per-Task condition at the same entry.
    per_task = CFlowBelow(entry)
    result = cflow_run(
        quote
            target(x) = x
            function entry(n)
                target(n)
                fetch(schedule(Task(() -> target((:child, n)))))
                n > 0 ? entry(n - 1) : throw(DomainError(n))
            end
            entry(1)
        end,
        [
            Aspect(target & below, cflow_mark(:below)),
            Aspect(target & per_task, cflow_mark(:task))
        ]
    )
    @test result.exception isa DomainError
    # Children see the propagated condition only, at every recursion depth.
    @test result.observation == [
        (:below, 1),
        (:task, 1),
        (:below, (:child, 1)),
        (:below, 0),
        (:task, 0),
        (:below, (:child, 0))
    ]
    @test w.cflow_scoped_depth(below.id) == 0
    @test w.cflow_scoped_depth(per_task.id) == 0
    @test isempty(get(task_local_storage(), w.CFLOW_STATE_KEY, Dict()))
end

@testset "A nested entry that throws releases only its own CFlow level" begin
    w = AspectWeaver.Weaving
    entry = @PointcutExecutionFunction(:entry)
    inner = @PointcutExecutionFunction(:inner)
    target = @PointcutCallFunction(:target)
    for propagate in (false, true)
        propagate && !isdefined(Base, :ScopedValues) && continue
        below = CFlowBelow(entry; propagate_tasks = propagate)
        within = CFlow(inner; propagate_tasks = propagate)
        reader = propagate ? w.cflow_scoped_depth : w.cflow_depth
        result = cflow_run(
            quote
                target(x) = x
                function probe(tag)
                    depths = ($reader($(below.id)), $reader($(within.id)))
                    push!(events, (tag, depths))
                    target(tag)
                end
                inner() = (probe(:inner); throw(DomainError(0)))
                function entry(n)
                    probe((:enter, n))
                    n == 0 && inner()
                    try
                        entry(n - 1)
                    catch err
                        err isa DomainError || rethrow()
                    end
                    probe((:after, n))
                end
                entry(1)
                probe(:outside)
            end,
            [
                Aspect(target & below, cflow_mark(:below)),
                Aspect(target & within, cflow_mark(:within))
            ]
        )
        @test result.exception === nothing
        @test result.observation == [
            ((:enter, 1), (1, 0)),
            (:below, (:enter, 1)),
            ((:enter, 0), (2, 0)),
            (:below, (:enter, 0)),
            (:inner, (2, 1)),
            (:below, :inner),
            (:within, :inner),
            # The inner entries are gone while the outer one is still active.
            ((:after, 1), (1, 0)),
            (:below, (:after, 1)),
            (:outside, (0, 0))
        ]
        @test w.cflow_depth(below.id) == 0 && w.cflow_depth(within.id) == 0
        @test isempty(get(task_local_storage(), w.CFLOW_STATE_KEY, Dict()))
        if propagate
            @test w.cflow_scoped_depth(below.id) == 0
            @test w.cflow_scoped_depth(within.id) == 0
        end
    end
end

@testset "Propagated CFlow enters many ids at once, one count per occurrence" begin
    isdefined(Base, :ScopedValues) || return
    w = AspectWeaver.Weaving
    # The published memory after entering each id list in turn, outermost first.
    function entered(lists)
        ex = :(collect($(w.CFLOW_SCOPED)[]))
        for ids in reverse(lists)
            ex = Expr(
                :tryfinally,
                ex,
                nothing,
                Expr(:call, w.cflow_sorted_scope, sort(collect(ids))...)
            )
        end
        Core.eval(@__MODULE__, ex)
    end
    function expected(lists)
        counts = Dict{UInt128, Int}()
        for ids in lists, id in ids
            counts[id] = get(counts, id, 0) + 1
        end
        sort!(collect(counts); by = first)
    end
    # Unsorted, distinct ids without the user RNG.
    spread(K, salt) =
        Tuple(UInt128(i + salt) * 0x9e3779b97f4a7c15f39cc0605cedc835 for i = 1:K)
    for K in (1, 8, 16, 17, 32, 128)
        ids = spread(K, 0)
        # The entry helper itself accepts repeated ids and counts each occurrence.
        repeated = (ids..., ids[1:2:end]..., ids[1])
        overlap = (ids[2:2:end]..., spread(K, 1000)...)
        cases = [
            [ids],
            [repeated],
            [(sort([ids...])...,)],
            [ids, overlap],
            [repeated, overlap, repeated],
            [(UInt128(0), typemax(UInt128)), ids, (UInt128(0),)],
            [fill(ids, depth) for depth in (1, 2, 5)]...
        ]
        for lists in cases
            @test entered(lists) == expected(lists)
        end
    end
    # Entering builds new memory; the scope that a child Task shares keeps its own.
    outer = spread(32, 7)
    # The quoted block is evaluated in the current module, so its bindings live in `let`.
    ex = Expr(
        :tryfinally,
        quote
            let
                parent = $(w.CFLOW_SCOPED)[]
                before = copy(parent)
                inner = $(Expr(
                    :tryfinally,
                    :($(w.CFLOW_SCOPED)[]),
                    nothing,
                    Expr(
                        :call,
                        w.cflow_sorted_scope,
                        sort([spread(32, 300)..., outer...])...
                    )
                ))
                (parent == before, inner !== parent, length(inner))
            end
        end,
        nothing,
        Expr(:call, w.cflow_sorted_scope, sort(collect(outer))...)
    )
    @test Core.eval(@__MODULE__, ex) == (true, true, 64)
    @test isempty(w.CFLOW_SCOPED[])
    # Woven: every condition sees the recursion depth, also in a child Task.
    entry = @PointcutExecutionFunction(:entry)
    target = @PointcutCallFunction(:target)
    for K in (1, 8, 32, 128)
        flows = [CFlow(entry; propagate_tasks = true) for _ = 1:K]
        ids = Tuple(flow.id for flow in flows)
        depths = :(() -> map($(w.cflow_scoped_depth), $ids))
        result = cflow_run(
            quote
                target(x) = x
                function entry(n)
                    target(n)
                    probe = $depths
                    push!(events, (:depths, n, probe(), fetch(schedule(Task(probe)))))
                    n > 0 ? entry(n - 1) : nothing
                end
                entry(3)
            end,
            [Aspect(target & flow, cflow_mark(:t)) for flow in flows]
        )
        @test result.exception === nothing
        observed = filter(e -> first(e) === :depths, result.observation)
        @test observed ==
              [(:depths, n, ntuple(_ -> 4 - n, K), ntuple(_ -> 4 - n, K)) for n = 3:-1:0]
        @test count(e -> first(e) === :t, result.observation) == 4K
    end
    @test isempty(w.CFLOW_SCOPED[])
end

@testset "A captured CFlow context runs a job on an existing worker" begin
    w = AspectWeaver.Weaving
    # Every version accepts the calls and returns the job's value.
    context = capture_cflow_context()
    @test context isa CFlowContext
    @test with_cflow_context(() -> :value, context) === :value
    @test_throws DomainError with_cflow_context(() -> throw(DomainError(0)), context)
    # Julia 1.10 has no propagated CFlow, so a context carries no state there.
    isdefined(Base, :ScopedValues) || return
    entry = @PointcutExecutionFunction(:entry)
    target = @PointcutCallFunction(:target)
    flow = CFlow(entry; propagate_tasks = true)
    below = CFlowBelow(entry; propagate_tasks = true)
    per_task = CFlow(entry)
    depth = :($(w.cflow_scoped_depth)($(flow.id)))
    result = cflow_run(
        quote
            target(x) = x
            entry(f) = f()
            function scenario()
                jobs = Channel{Any}(0)
                done = Channel{Any}(0)
                # Created outside every entry, before any context exists.
                worker = Threads.@spawn for (context, job) in jobs
                    value = try
                        isnothing(context) ? job() : $with_cflow_context(job, context)
                    catch err
                        err
                    end
                    put!(done, (value, $depth))
                end
                submit(context, job) = (put!(jobs, (context, job)); take!(done))
                outside = $capture_cflow_context()
                inside = entry(() -> $capture_cflow_context())
                push!(events, (:r, submit(outside, () -> target(:outside))))
                push!(events, (:r, submit(inside, () -> target(:inside))))
                push!(events, (:r, submit(inside, () -> (target(:throw); error("job")))))
                push!(events, (:r, submit(nothing, () -> target(:plain))))
                child = () -> fetch(Threads.@spawn (target(:child); $depth))
                push!(events, (:r, submit(inside, child)))
                close(jobs)
                wait(worker)
            end
            scenario()
        end,
        [
            Aspect(target & flow, cflow_mark(:flow)),
            Aspect(target & below, cflow_mark(:below)),
            Aspect(target & per_task, cflow_mark(:task))
        ]
    )
    @test result.exception === nothing
    observed = map(result.observation) do event
        event[1] === :r && event[2][1] isa ErrorException ? (:r, (:error, event[2][2])) : event
    end
    # The per-Task condition stays with the sender; the worker restores its own state.
    @test observed == [
        (:r, (:outside, 0)),
        (:flow, :inside),
        (:below, :inside),
        (:r, (:inside, 0)),
        (:flow, :throw),
        (:below, :throw),
        (:r, (:error, 0)),
        (:r, (:plain, 0)),
        (:flow, :child),
        (:below, :child),
        (:r, (1, 0))
    ]
    @test w.cflow_scoped_depth(flow.id) == 0
end

@testset "One CFlow context on two workers keeps their updates apart" begin
    isdefined(Base, :ScopedValues) || return
    w = AspectWeaver.Weaving
    entry = @PointcutExecutionFunction(:entry)
    flow = CFlow(entry; propagate_tasks = true)
    depth = :($(w.cflow_scoped_depth)($(flow.id)))
    result = cflow_run(
        quote
            target(x) = x
            entry(f) = f()
            function start_worker()
                jobs = Channel{Any}(0)
                done = Channel{Any}(0)
                Threads.@spawn for (context, job) in jobs
                    put!(done, isnothing(context) ? job() : $with_cflow_context(job, context))
                end
                (jobs, done)
            end
            function scenario()
                (a_jobs, a_done), (b_jobs, b_done) = start_worker(), start_worker()
                context = entry(() -> $capture_cflow_context())
                ready, resume = Channel{Int}(1), Channel{Nothing}(1)
                # A enters the entry again and waits there while B runs.
                put!(
                    a_jobs,
                    (
                        context,
                        () -> entry(() -> (put!(ready, $depth); take!(resume); $depth))
                    )
                )
                push!(events, (:a_inside, take!(ready)))
                put!(b_jobs, (context, () -> (target(:b); $depth)))
                push!(events, (:b, take!(b_done)))
                put!(resume, nothing)
                push!(events, (:a_after, take!(a_done)))
                for (jobs, done) in ((a_jobs, a_done), (b_jobs, b_done))
                    put!(jobs, (nothing, () -> $depth))
                    push!(events, (:plain, take!(done)))
                    close(jobs)
                end
            end
            scenario()
        end,
        [Aspect(@PointcutCallFunction(:target) & flow, cflow_mark(:x))]
    )
    @test result.exception === nothing
    @test result.observation ==
          [(:a_inside, 2), (:x, :b), (:b, 1), (:a_after, 2), (:plain, 0), (:plain, 0)]
end

@testset "Applying a CFlow context sets only the CFlow scoped value" begin
    isdefined(Base, :ScopedValues) || return
    w = AspectWeaver.Weaving
    SV = Base.ScopedValues
    other = SV.ScopedValue(:default)
    id = UInt128(0x5eed)
    # The state that a propagated entry of `id` publishes.
    context = SV.with(other => :sender) do
        Core.eval(
            @__MODULE__,
            Expr(
                :tryfinally,
                :($capture_cflow_context()),
                nothing,
                Expr(:call, w.cflow_sorted_scope, id)
            )
        )
    end
    @test w.cflow_scoped_depth(id) == 0
    worker = SV.with(other => :worker) do
        Threads.@spawn with_cflow_context(context) do
            (other[], w.cflow_scoped_depth(id), fetch(@async w.cflow_scoped_depth(id)))
        end
    end
    @test fetch(worker) == (:worker, 1, 1)
    # Capture reads the state at the call; outside the entry it is empty.
    @test with_cflow_context(() -> w.cflow_scoped_depth(id), capture_cflow_context()) == 0
    @test with_cflow_context(() -> w.cflow_scoped_depth(id), context) == 1
    @test w.cflow_scoped_depth(id) == 0
end

@testset "Applying a CFlow context replaces and restores a nonempty state" begin
    if isdefined(Base, :ScopedValues)
        w = AspectWeaver.Weaving
        SV = Base.ScopedValues
        other = SV.ScopedValue(:default)
        entry_w = @PointcutExecutionFunction(:entry_w)
        entry_s = @PointcutExecutionFunction(:entry_s)
        entry_h = @PointcutExecutionFunction(:entry_h)
        flow_w = CFlow(entry_w; propagate_tasks = true)
        flow_s = CFlow(entry_s; propagate_tasks = true)
        flow_h = CFlow(entry_h; propagate_tasks = true)
        flow_local = CFlow(entry_w)
        depth_w = :($(w.cflow_scoped_depth)($(flow_w.id)))
        depth_s = :($(w.cflow_scoped_depth)($(flow_s.id)))
        depth_h = :($(w.cflow_scoped_depth)($(flow_h.id)))
        failure = DomainError(:identity)
        result = cflow_run(
            quote
                entry_w(f) = f()
                entry_s(f) = f()
                entry_h(f) = f()
                target(tag) = ($(depth_w), $(depth_s), $(depth_h), $other[])
                function scenario()
                    empty = $capture_cflow_context()
                    captured = entry_s(
                        () -> entry_h(() -> entry_h(() -> $capture_cflow_context()))
                    )
                    for (context, expected_inside) in
                        ((empty, (0, 0, 0)), (captured, (0, 1, 2)))
                        entry_w(
                            () -> entry_h() do
                                saved_other = $other[]
                                for throws in (false, true)
                                    err = nothing
                                    inside = nothing
                                    inside_other = nothing
                                    observed = nothing
                                    child = nothing
                                    value = try
                                        $with_cflow_context(context) do
                                            inside = ($(depth_w), $(depth_s), $(depth_h))
                                            inside_other = $other[]
                                            observed = target(:observed)
                                            child = fetch(@async target(:child))
                                            throws && throw($failure)
                                            :returned
                                        end
                                    catch caught
                                        err = caught
                                        nothing
                                    end
                                    push!(
                                        events,
                                        (
                                            :probe,
                                            expected_inside,
                                            throws,
                                            inside,
                                            inside_other,
                                            saved_other,
                                            observed,
                                            child,
                                            ($(depth_w), $(depth_s), $(depth_h)),
                                            $other[],
                                            value,
                                            err
                                        )
                                    )
                                end
                            end
                        )
                    end
                end
                $(SV.with)($other => :worker) do
                    scenario()
                end
            end,
            [
                Aspect(@PointcutExecutionFunction(:target) & flow_w, cflow_mark(:w)),
                Aspect(@PointcutExecutionFunction(:target) & flow_s, cflow_mark(:s)),
                Aspect(@PointcutExecutionFunction(:target) & flow_h, cflow_mark(:h)),
                Aspect(
                    @PointcutExecutionFunction(:target) & flow_local,
                    cflow_mark(:local)
                )
            ]
        )
        @test result.exception === nothing
        probes = filter(event -> first(event) === :probe, result.observation)
        @test length(probes) == 4
        for probe in probes
            _,
            expected_inside,
            throws,
            inside,
            inside_other,
            saved_other,
            observed,
            child,
            restored,
            other_after,
            value,
            err = probe
            @test inside == expected_inside
            @test inside_other === saved_other === :worker
            @test observed == (expected_inside..., :worker)
            @test child == (expected_inside..., :worker)
            @test restored == (1, 0, 1)
            @test other_after === saved_other
            if throws
                @test err === failure
            else
                @test err === nothing
                @test value === :returned
            end
        end
        @test count(==((:w, :observed)), result.observation) == 0
        @test count(==((:s, :observed)), result.observation) == 2
        @test count(==((:h, :observed)), result.observation) == 2
        @test count(==((:s, :child)), result.observation) == 2
        @test count(==((:h, :child)), result.observation) == 2
        @test count(==((:local, :observed)), result.observation) == 4
        @test count(==((:local, :child)), result.observation) == 0
    end
end

@testset "Preordered scoped entries preserve duplicates, nesting and task inheritance" begin
    if isdefined(Base, :ScopedValues)
        W = AspectWeaver.Weaving
        scope = Module()
        enter = Expr(
            :tryfinally,
            :(f()),
            nothing,
            Expr(:call, GlobalRef(W, :cflow_sorted_scope), Expr(:(...), :ids))
        )
        Core.eval(scope, :(enter_sorted(f, ids...) = $enter))
        run = Base.invokelatest(getfield, scope, :enter_sorted)
        run_in_scope = (f, entries...) -> Base.invokelatest(run, f, entries...)
        ids = Tuple(sort(UInt128.([collect(1:32); 1; 4])))
        run_in_scope(ids...) do
            @test W.cflow_scoped_depth(UInt128(1)) == 2
            @test W.cflow_scoped_depth(UInt128(32)) == 1
            inherited = @async W.cflow_scoped_depth(UInt128(4))
            @test fetch(inherited) == 2
            run_in_scope(ids...) do
                @test W.cflow_scoped_depth(UInt128(1)) == 4
                @test W.cflow_scoped_depth(UInt128(32)) == 2
            end
            @test W.cflow_scoped_depth(UInt128(1)) == 2
            @test_throws ErrorException Base.invokelatest(
                run,
                () -> error("scope exit"),
                ids...
            )
            @test W.cflow_scoped_depth(UInt128(1)) == 2
        end
        @test all(W.cflow_scoped_depth(id) == 0 for id in ids)
    end
end

@testset "Many independent CFlow entries preserve order and guard thresholds" begin
    w = AspectWeaver.Weaving
    entry = PC(:execution_function; pattern = :entry)
    flows = [CFlowBelow(entry) for _ = 1:96]
    source = quote
        hits = Ref(0)
        function entry(n)
            n > 0 && entry(n - 1)
            nothing
        end
        entry(2)
        hits[]
    end
    advice = @AdviceBefore(_ -> :(() -> (hits[] += 1)))
    @test Core.eval(
        Module(),
        weave(source, [Aspect(entry & flow, advice) for flow in flows])
    ) == 192
    a = w.AdviceInfoSet(entry, w.JoinPointParamOperation(:(entry(1))))
    ids = [(UInt128(i) << 64) | UInt128(7) for i = 1:384]
    for id in [ids; reverse(ids)]
        w.add_cflow_entry!(a, (; id, propagate_tasks = isodd(id >> 64)))
    end
    @test a.cflow_entries == ids
    @test a.cflow_propagated == ids[1:2:end]
    @test all(id -> w.has_cflow_entry(a, id), ids)
    @test !w.has_cflow_entry(a, UInt128(7))
    kept = w.without_layers(a, Int[])
    @test kept.cflow_entries == ids
    @test all(id -> w.has_cflow_entry(kept, id), ids)
end

@testset "An execution CFlow entry reads no arguments" begin
    scope = Module(gensym(:Expanded))
    # The expanded `@nospecialize` is an unnamed `:meta` argument, which WithArgs rejects.
    expanded = macroexpand(scope, :(f(@nospecialize(x)) = helper(x)))
    quiet = @AdviceBefore(jp -> :(() -> nothing))
    entry = PC(:execution_function; pattern = :f)
    target = PC(:call_function; pattern = :helper)
    source = quote
        events = Any[]
        helper(x) = x
        $expanded
        outside = helper(0)
        (outside, f(1), helper(2))
    end
    for condition in (CFlow(entry), CFlowBelow(entry))
        absent = Aspect(PC(:execution_function; pattern = :absent) & condition, quiet)
        @test Core.eval(Module(gensym(:OnlyEntry)), cflow_weave(source, [absent])) ==
              (0, 1, 2)
    end
    marks = @AdviceBefore(jp -> :(() -> push!(events, :inside)))
    guarded = Aspect(target & CFlow(entry), marks)
    below = Aspect(target & CFlowBelow(entry), marks)
    scope_in = Module(gensym(:GuardedEntry))
    @test Core.eval(scope_in, cflow_weave(source, [guarded])) == (0, 1, 2)
    @test Core.eval(scope_in, :events) == [:inside]
    scope_below = Module(gensym(:GuardedBelow))
    @test Core.eval(scope_below, cflow_weave(source, [below])) == (0, 1, 2)
    @test Core.eval(scope_below, :events) == [:inside]

    # A real WithArgs on the same function keeps the existing restriction.
    withargs = Aspect(entry, @AdviceBeforeWithArgs(jp -> :((refs, info) -> nothing)))
    @test_throws ArgumentError cflow_weave(source, [withargs])

    # The state is restored after a return and an exception.
    recursive = quote
        events = Any[]
        helper(x) = x
        function f(n)
            n == 0 && return helper(0)
            n == 1 && error("stop")
            f(n - 2)
        end
        a = helper(9)
        b = f(2)
        c = try
            f(3)
        catch
            :caught
        end
        d = helper(8)
        (a, b, c, d)
    end
    scope_state = Module(gensym(:EntryState))
    @test Core.eval(scope_state, cflow_weave(recursive, [guarded])) == (9, 0, :caught, 8)
    @test Core.eval(scope_state, :events) == [:inside]
end
