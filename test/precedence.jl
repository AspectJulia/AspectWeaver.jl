@testset "Explicit aspect precedence" begin
    pc = @PointcutExecutionFunction(:work)
    function named(label; pointcut = pc)
        event(suffix) = QuoteNode(Symbol(label, suffix))
        before = @ADBefore(jp -> :(() -> push!(events, $(event(:_before)))))
        around = @ADRewrite((jp, ex) -> quote
            push!(events, $(event(:_enter)))
            value = $ex
            push!(events, $(event(:_exit)))
            value
        end)
        running = @ADAfterReturning(jp -> :(value -> push!(events, $(event(:_running)))))
        throwing = @ADAfterThrowing(jp -> :(err -> push!(events, $(event(:_throwing)))))
        after = @ADAfter(jp -> :(() -> push!(events, $(event(:_after)))))
        Aspect(pointcut, before & around & running & throwing & after; name = label)
    end
    a, b, c = named(:a), named(:b), named(:c)
    config = AspConfig(
        preserve_linenumbernodes = true,
        debug_print_generated_syntax_tree = false
    )
    run(aspects; precedence = Pair{Symbol, Symbol}[], fixture = semantic_fixture()) =
        run_fixture(fixture; transform = ex -> weave(ex, aspects; config, precedence))
    # Each aspect is one layer; the higher layer wraps the lower one completely.
    expected(high, low) = [
        Symbol(high, :_before),
        Symbol(high, :_enter),
        Symbol(low, :_before),
        Symbol(low, :_enter),
        :start,
        :finish,
        Symbol(low, :_exit),
        Symbol(low, :_running),
        Symbol(low, :_after),
        Symbol(high, :_exit),
        Symbol(high, :_running),
        Symbol(high, :_after)
    ]
    # Without constraints the first registration has the highest precedence.
    plain = run([a, b])
    @test plain.exception === nothing
    @test plain.value == 41
    @test plain.observation.events == expected(:a, :b)
    constraints = [:a => :b]
    aspects = [a, b]
    saved_aspects, saved_constraints = copy(aspects), copy(constraints)
    for registration in ([a, b], [b, a])
        result = run(registration; precedence = constraints)
        @test result.exception === nothing
        @test result.value == 41
        @test result.observation.events == expected(:a, :b)
        @test result.input_unchanged
    end
    @test aspects == saved_aspects
    @test constraints == saved_constraints
    # Original-index eligibility breaks ties; a released earlier registration
    # moves ahead of an unconstrained later one.
    befores(result) = filter(e -> endswith(String(e), "_before"), result.observation.events)
    tie = run([a, b, c]; precedence = [:b => :a])
    @test befores(tie) == [:b_before, :a_before, :c_before]
    chain = run([a, b, c]; precedence = [:a => :b, :b => :c])
    @test befores(chain) == [:a_before, :b_before, :c_before]
    @test filter(e -> endswith(String(e), "_after"), chain.observation.events) ==
          [:c_after, :b_after, :a_after]
    @test run([a, b]; precedence = [:a => :b, :a => :b]).observation.events ==
          expected(:a, :b)
    missing = named(:missing; pointcut = @PointcutExecutionFunction(:absent))
    unmatched = run([a, b, missing]; precedence = [:a => :missing, :missing => :b])
    @test unmatched.observation.events == expected(:a, :b)
    @test run([a, missing]; precedence = [:a => :missing]).observation.events ==
          run([a]).observation.events
    # Exceptional exit unwinds the low layer before the high one.
    failure = (
        init = :(events = Symbol[]),
        body = quote
            function work()
                push!(events, :body)
                throw(DomainError(:sentinel))
            end
            work()
        end,
        observe = :(copy(events))
    )
    failed = run([a, b]; precedence = constraints, fixture = failure)
    @test failed.exception_type === DomainError
    @test failed.observation == [
        :a_before,
        :a_enter,
        :b_before,
        :b_enter,
        :body,
        :b_throwing,
        :b_after,
        :a_throwing,
        :a_after
    ]
    # Stored setup closure forwards constraints to code, source and macro APIs.
    scope = Module(gensym(:PrecedenceSetup))
    setupasp(aspects; scope, config, precedence = constraints)
    setup_result = run_fixture(
        semantic_fixture();
        transform = ex -> Base.invokelatest(getfield(scope, :asp_code_nr), ex)
    )
    @test setup_result.observation.events == expected(:a, :b)
    macro_result = run_fixture(
        semantic_fixture();
        transform = ex -> Base.macroexpand(
            scope,
            Expr(:macrocall, Symbol("@asp_nr"), LineNumberNode(1), ex)
        ).value
    )
    @test macro_result.observation.events == expected(:a, :b)
    registered_macro = run_fixture(
        semantic_fixture();
        transform = ex -> Base.macroexpand(
            scope,
            Expr(:macrocall, Symbol("@asp"), LineNumberNode(1), ex)
        )
    )
    @test registered_macro.observation.events == expected(:a, :b)
    mktemp() do path, io
        Base.show_unquoted(io, semantic_fixture().body)
        close(io)
        source_result = run_fixture(
            semantic_fixture();
            transform = ex -> Base.invokelatest(getfield(scope, :asp_src_nr), path)
        )
        @test source_result.observation.events == expected(:a, :b)
    end
    custom =
        AspConfig(toolsetname_header = :ordered, debug_print_generated_syntax_tree = false)
    custom_scope = Module(gensym(:CustomPrecedence))
    setupasp(aspects; scope = custom_scope, config = custom, precedence = constraints)
    custom_result = run_fixture(
        semantic_fixture();
        transform = ex ->
            Base.invokelatest(getfield(custom_scope, :ordered_code_nr), ex)
    )
    @test custom_result.observation.events == expected(:a, :b)
    diagnostics = WeaveDiagnostic[]
    weave(semantic_fixture().body, aspects; config, precedence = constraints, diagnostics)
    @test [d.aspect_index for d in diagnostics if d.kind == :matched] == [1, 2]
end

@testset "Precedence rejects invalid graphs before generators" begin
    calls = Ref(0)
    advice = @AdviceBefore(jp -> (calls[] += 1; :(() -> nothing)))
    pc = @PointcutExecutionFunction(:work)
    a = Aspect(pc, advice; name = :a)
    b = Aspect(pc, advice; name = :b)
    unmatched = Aspect(@PointcutExecutionFunction(:absent), advice; name = :u)
    for (aspects, constraints, message) in (
        ([a, a], Pair{Symbol, Symbol}[], "Duplicate aspect name"),
        ([a, b], [:a => :unknown], "Unknown aspect name"),
        ([a, b], [:a => :a], "Self precedence"),
        ([a, b], [:a => :b, :b => :a], "Cyclic aspect precedence"),
        ([a, b, unmatched], [:a => :b, :b => :u, :u => :a], "Cyclic aspect precedence"),
        ([a, b], [(:a, :b)], "Symbol => Symbol"),
        ([a, b], [:a => "b"], "Symbol => Symbol")
    )
        diagnostics = WeaveDiagnostic[]
        err = try
            weave(semantic_fixture().body, aspects; precedence = constraints, diagnostics)
            nothing
        catch error
            error
        end
        @test err isa ArgumentError
        @test occursin(message, sprint(showerror, err))
        @test calls[] == 0
        @test length(diagnostics) == 1
        @test only(diagnostics).kind == :invalid_input
        @test_throws ArgumentError setupasp(
            aspects;
            precedence = constraints,
            scope = Module(gensym())
        )
    end
end

@testset "Stable precedence across all three-aspect graphs" begin
    pc = @PointcutExecutionFunction(:work)
    aspects = [Aspect(pc, @AdviceNothing(); name) for name in (:a, :b, :c)]
    edges = [(i, j) for i = 1:3 for j = 1:3 if i != j]
    permutations = ((1, 2, 3), (1, 3, 2), (2, 1, 3), (2, 3, 1), (3, 1, 2), (3, 2, 1))
    for mask = 0:63
        chosen = [edges[i] for i in eachindex(edges) if !iszero(mask & (1 << (i-1)))]
        constraints = [aspects[high].name => aspects[low].name for (high, low) in chosen]
        valid = filter(permutations) do order
            all(
                findfirst(==(high), order) < findfirst(==(low), order) for
                (high, low) in chosen
            )
        end
        if isempty(valid)
            @test_throws ArgumentError AspectWeaver.Weaving.aspect_order(
                aspects,
                constraints
            )
        else
            expected = collect(first(valid))
            @test AspectWeaver.Weaving.aspect_order(aspects, constraints) == expected
            @test AspectWeaver.Weaving.aspect_order(
                aspects,
                vcat(constraints, constraints)
            ) == expected
        end
    end
    # Releasing an earlier registration must move it ahead of a disconnected one.
    four = [aspects; Aspect(pc, @AdviceNothing(); name = :d)]
    @test AspectWeaver.Weaving.aspect_order(four, [:a => :c, :b => :a]) == [2, 1, 3, 4]
end

@testset "Earliest ready registration wins in larger graphs" begin
    pc = @PointcutExecutionFunction(:work)
    named(n) = [Aspect(pc, @AdviceNothing(); name = Symbol(:a, i)) for i = 1:n]
    # Each later registration releases an earlier one.
    for m in (4, 64)
        constraints = [Symbol(:a, m + k) => Symbol(:a, k) for k = 1:m]
        @test AspectWeaver.Weaving.aspect_order(named(2m), constraints) ==
              collect(Iterators.flatten((m + k, k) for k = 1:m))
    end
    function reference(n, edges)
        indegree = zeros(Int, n)
        for (_, low) in edges
            indegree[low] += 1
        end
        order = Int[]
        while length(order) < n
            next = findfirst(==(0), indegree)
            push!(order, next)
            indegree[next] = -1
            for (high, low) in edges
                high == next && (indegree[low] -= 1)
            end
        end
        order
    end
    state = UInt64(1)
    draw(k) = Int(((state = state * 0x5851f42d4c957f2d + 1) >> 33) % k) + 1
    for n in (2, 17, 120)
        aspects = named(n)
        for _ = 1:5
            topo = sortperm([draw(1 << 20) for _ = 1:n])
            edges = Tuple{Int, Int}[]
            for _ = 1:(2n)
                i, j = minmax(draw(n), draw(n))
                i == j || push!(edges, (topo[i], topo[j]))
            end
            constraints = [Symbol(:a, high) => Symbol(:a, low) for (high, low) in edges]
            @test AspectWeaver.Weaving.aspect_order(aspects, constraints) ==
                  reference(n, edges)
            isempty(edges) && continue
            high, low = edges[1]
            cyclic = [constraints; Symbol(:a, low) => Symbol(:a, high)]
            @test_throws ArgumentError AspectWeaver.Weaving.aspect_order(aspects, cyclic)
            # Every witness edge is an input constraint; resolution covers all.
            explained = explain_precedence(aspects, cyclic)
            input = Set([edges; (low, high)])
            @test !explained.valid && !isempty(explained.cycle_witnesses)
            @test all(explained.cycle_witnesses) do witness
                all(zip(witness, [witness[2:end]; witness[1]])) do edge
                    edge in input
                end
            end
            @test sort(
                [
                    explained.processed
                    reduce(vcat, explained.cyclic_components)
                    explained.blocked_downstream
                ]
            ) == 1:n
        end
    end
end

@testset "Empty precedence returns fresh registration order after validation" begin
    pc = @PointcutExecutionFunction(:work)
    advice = @AdviceBefore(jp -> :(() -> nothing))
    for n in (0, 1, 8, 64)
        aspects = Aspect[Aspect(pc, advice; name = Symbol(:plain, i)) for i = 1:n]
        constraints = Pair{Symbol, Symbol}[]
        first_order = AspectWeaver.Weaving.aspect_order(aspects, constraints)
        second_order = AspectWeaver.Weaving.aspect_order(aspects, constraints)
        @test first_order == collect(1:n)
        @test first_order !== second_order
        push!(first_order, -1)
        @test second_order == collect(1:n)
        @test length(aspects) == n
        @test isempty(constraints)
        @test AspectWeaver.Weaving.aspect_order(view(aspects, :), constraints) ==
              second_order
        @test AspectWeaver.Weaving.aspect_order(aspects, Any[]) == second_order
    end
    duplicate = Aspect[Aspect(pc, advice; name = :same), Aspect(pc, advice; name = :same)]
    err = try
        AspectWeaver.Weaving.aspect_order(duplicate, Pair{Symbol, Symbol}[])
    catch caught
        caught
    end
    @test err isa ArgumentError
    @test sprint(showerror, err) ==
          "ArgumentError: Duplicate aspect name same at registrations 1 and 2"
    @test_throws ArgumentError AspectWeaver.Weaving.aspect_order(duplicate, ())
end

@testset "Cyclic precedence errors separate cycles from blocked Aspects" begin
    calls = Ref(0)
    advice = @AdviceBefore(jp -> (calls[] += 1; :(() -> nothing)))
    pc = @PointcutExecutionFunction(:work)
    make(names...) = [Aspect(pc, advice; name) for name in names]
    message(aspects, constraints) =
        try
            AspectWeaver.Weaving.aspect_order(aspects, constraints)
            nothing
        catch error
            @test error isa ArgumentError
            sprint(showerror, error)
        end
    four = make(:A, :B, :C, :D)
    constraints = [:A => :B, :B => :A, :B => :C]
    # The prefix keeps every blocked name; the detail names the cycle and C apart.
    @test message(four, constraints) ==
          "ArgumentError: Cyclic aspect precedence involving A, B, C; " *
          "cycle A => B => A; waiting on a cycle: C"
    explanation = explain_precedence(four, constraints)
    @test explanation.valid === false
    @test explanation.order === nothing
    @test explanation.processed == [4]
    @test explanation.cyclic_components == [[1, 2]]
    @test explanation.cycle_witnesses == [[1, 2]]
    @test explanation.blocked_downstream == [3]
    @test explanation.pair === nothing
    # Independent cycles are reported separately, each with its own witness.
    six = make(:A, :B, :C, :D, :E, :F)
    two = [:A => :B, :B => :A, :C => :D, :D => :C, :B => :E, :D => :E]
    @test message(six, two) ==
          "ArgumentError: Cyclic aspect precedence involving A, B, C, D, E; " *
          "cycle A => B => A; cycle C => D => C; waiting on a cycle: E"
    both = explain_precedence(six, two)
    @test both.cyclic_components == [[1, 2], [3, 4]]
    @test both.cycle_witnesses == [[1, 2], [3, 4]]
    @test both.blocked_downstream == [5]
    @test both.processed == [6]
    # Many small cycles share one search workspace: its cost must follow the
    # size of each cycle rather than the whole graph.
    pairs_of(n) = [iseven(i) ? [i - 1] : [i + 1] for i = 1:n]
    cycles(n) = AspectWeaver.Weaving.precedence_cycles(pairs_of(n), ones(Int, n))
    many = cycles(40)
    @test many[1] == [[i, i + 1] for i = 1:2:40]
    @test many[2] == [[i, i + 1] for i = 1:2:40]
    @test isempty(many[3])
    allocated(n) = @allocated cycles(n)
    allocated(16)
    @test allocated(20_000) < 40_000_000
    # Without blocked Aspects the message has no waiting part; the witness is
    # the shortest cycle through the earliest registration.
    @test message(make(:A, :B, :C), [:A => :B, :B => :C, :C => :A, :A => :C]) ==
          "ArgumentError: Cyclic aspect precedence involving A, B, C; cycle A => C => A"
    chord = explain_precedence(make(:A, :B, :C), [:B => :C, :C => :A, :A => :B])
    @test chord.cyclic_components == [[1, 2, 3]]
    @test chord.cycle_witnesses == [[1, 2, 3]]
    @test isempty(chord.blocked_downstream)
    @test isempty(chord.processed)
    # Invalid input other than a cycle raises the same errors as aspect_order.
    for (aspects, constraints, text) in (
        (make(:A, :A), Pair{Symbol, Symbol}[], "Duplicate aspect name"),
        (make(:A, :B), [:A => :X], "Unknown aspect name"),
        (make(:A, :B), [:A => :A], "Self precedence"),
        (make(:A, :B), [(:A, :B)], "Symbol => Symbol")
    )
        err = try
            explain_precedence(aspects, constraints)
        catch error
            error
        end
        @test err isa ArgumentError
        @test occursin(text, sprint(showerror, err))
    end
    @test_throws ArgumentError explain_precedence(four, (:A => :B,))
    @test calls[] == 0
    @test :explain_precedence in names(AspectWeaver)
end

@testset "Precedence explanations agree with brute force on three-aspect graphs" begin
    pc = @PointcutExecutionFunction(:work)
    aspects = [Aspect(pc, @AdviceNothing(); name) for name in (:a, :b, :c)]
    edges = [(i, j) for i = 1:3 for j = 1:3 if i != j]
    function reachable(chosen, from, to)
        seen = Set([from])
        stack = [from]
        while !isempty(stack)
            node = pop!(stack)
            for (high, low) in chosen
                high == node || continue
                low == to && return true
                low in seen || (push!(seen, low); push!(stack, low))
            end
        end
        false
    end
    is_path(chosen, path) = all(k -> (path[k], path[k+1]) in chosen, 1:(length(path)-1))
    for mask = 0:63
        chosen = [edges[i] for i in eachindex(edges) if !iszero(mask & (1 << (i-1)))]
        constraints = [aspects[high].name => aspects[low].name for (high, low) in chosen]
        explanation = explain_precedence(aspects, constraints)
        on_cycle = [reachable(chosen, i, i) for i = 1:3]
        if any(on_cycle)
            @test explanation.valid === false
            @test explanation.order === nothing
            err = try
                AspectWeaver.Weaving.aspect_order(aspects, constraints)
            catch error
                error
            end
            @test startswith(
                sprint(showerror, err),
                "ArgumentError: Cyclic aspect precedence involving "
            )
            cyclic = sort(reduce(vcat, explanation.cyclic_components))
            @test cyclic == findall(on_cycle)
            # Each component is strongly connected and each witness is a cycle
            # built only from input constraints.
            for (component, witness) in
                zip(explanation.cyclic_components, explanation.cycle_witnesses)
                @test all(reachable(chosen, i, j) for i in component for j in component)
                @test first(witness) == minimum(component)
                @test issubset(witness, component)
                @test allunique(witness)
                @test is_path(chosen, [witness; first(witness)])
            end
            @test all(!on_cycle[i] for i in explanation.blocked_downstream)
            @test sort([explanation.processed; cyclic; explanation.blocked_downstream]) ==
                  [1, 2, 3]
        else
            order = AspectWeaver.Weaving.aspect_order(aspects, constraints)
            @test explanation.valid === true
            @test explanation.order == order
            @test explanation.processed == order
            @test isempty(explanation.cyclic_components)
            @test isempty(explanation.cycle_witnesses)
            @test isempty(explanation.blocked_downstream)
            for i = 1:3, j = 1:3
                i == j && continue
                pair = explain_precedence(
                    aspects,
                    constraints;
                    pair = aspects[i].name => aspects[j].name
                ).pair
                @test pair.query == (i, j)
                positions = (findfirst(==(i), order), findfirst(==(j), order))
                @test pair.order_positions == positions
                forward, backward = reachable(chosen, i, j), reachable(chosen, j, i)
                @test pair.reason ===
                      (forward ? :constraint : backward ? :reverse_constraint : :selection)
                @test isempty(pair.path) == !forward
                @test isempty(pair.reverse_path) == !backward
                if forward
                    @test first(pair.path) == i && last(pair.path) == j
                    @test is_path(chosen, pair.path)
                    @test positions[1] < positions[2]
                end
                if backward
                    @test first(pair.reverse_path) == j && last(pair.reverse_path) == i
                    @test is_path(chosen, pair.reverse_path)
                end
                # The earlier one was chosen while the other was not yet
                # eligible or was eligible with a later registration position.
                steps = pair.eligible_steps
                early, late = positions[1] < positions[2] ? (i, j) : (j, i)
                early_step, late_step = positions[1] < positions[2] ? steps : reverse(steps)
                chosen_at = min(positions...)
                @test early_step <= chosen_at
                @test late_step > chosen_at || early < late
            end
        end
    end
end

@testset "Precedence explanations for valid orders and snapshots" begin
    calls = Ref(0)
    advice = @AdviceBefore(jp -> (calls[] += 1; :(() -> nothing)))
    pc = @PointcutExecutionFunction(:work)
    four = [Aspect(pc, advice; name) for name in (:a, :b, :c, :d)]
    constraints = [:a => :c, :b => :a]
    explanation = explain_precedence(four, constraints; pair = :b => :c)
    @test explanation.valid === true
    @test explanation.order == [2, 1, 3, 4]
    @test explanation.pair == (
        query = (2, 3),
        reason = :constraint,
        path = [2, 1, 3],
        reverse_path = Int[],
        order_positions = (1, 3),
        eligible_steps = (1, 3)
    )
    reverse_pair = explain_precedence(four, constraints; pair = :c => :b).pair
    @test reverse_pair.reason === :reverse_constraint
    @test reverse_pair.path == Int[]
    @test reverse_pair.reverse_path == [2, 1, 3]
    # No path: d was eligible from the first step, but a was released at step 2
    # and has the earlier registration position.
    selection = explain_precedence(four, constraints; pair = :a => :d).pair
    @test selection.reason === :selection
    @test selection.order_positions == (2, 4)
    @test selection.eligible_steps == (2, 1)
    # Registration positions are accepted for unnamed Aspects too.
    unnamed = [four; Aspect(pc, advice)]
    by_position = explain_precedence(unnamed, constraints; pair = 5 => 4).pair
    @test by_position.reason === :selection
    @test by_position.order_positions == (5, 4)
    for bad in (:a => :x, :a => :a, 1 => 1, 0 => 1, 1 => 6, (:a, :b), :a => 1)
        @test_throws ArgumentError explain_precedence(unnamed, constraints; pair = bad)
    end
    # Cycles keep the path part of a pair explanation, without an order.
    cyclic = explain_precedence(four, [:a => :b, :b => :a]; pair = :a => :b).pair
    @test cyclic.reason === :cycle
    @test cyclic.path == [1, 2] && cyclic.reverse_path == [2, 1]
    @test cyclic.order_positions === nothing && cyclic.eligible_steps === nothing
    blocked = explain_precedence(four, [:a => :b, :b => :a]; pair = :c => :d).pair
    @test blocked.reason === :unresolved
    # The fast path without constraints is explained as registration order.
    plain = explain_precedence(four)
    @test plain.valid && plain.order == [1, 2, 3, 4] && plain.processed == [1, 2, 3, 4]
    @test explain_precedence(Aspect[]).order == Int[]
    # Snapshots, including those whose precedence filter_aspects projected (E35).
    names3 = [Aspect(pc, advice; name) for name in (:low, :middle, :high)]
    snapshot = inspect_aspects(names3; precedence = [:high => :middle, :middle => :low])
    full = explain_precedence(snapshot; pair = :high => :low)
    @test full.order == snapshot.order
    @test full.pair.path == [3, 2, 1]
    kept = filter_aspects(a -> a.name != :middle, snapshot; precedence = :project)
    projected = explain_precedence(kept; pair = :high => :low)
    @test projected.order == kept.order == [2, 1]
    @test projected.pair.reason === :constraint
    @test projected.pair.path == [2, 1]
    @test calls[] == 0
end

@testset "Selection overlap members follow precedence and keep registration labels" begin
    generated = Ref(0)
    advice = @AdviceBefore(jp -> (generated[] += 1; :(() -> $(nothing))))
    pc = PC(:call_function; pattern = :save)
    a, b, c = [Aspect(pc, advice; name) for name in (:a, :b, :c)]
    input = Meta.parseall("save(1)"; filename = "precedence-overlap.jl")
    regs(report) = [m.registration_index for m in only(report).members]
    plain = preview_weave(input, [a, b])
    @test regs(selection_overlap_report(plain)) == [1, 2]
    reversed = preview_weave(input, [a, b]; precedence = [:b => :a])
    row = only(selection_overlap_report(reversed))
    @test [m.registration_index for m in row.members] == [2, 1]
    # Plan order is the resolved precedence order; indices still name the registration.
    @test [m.plan_index for m in row.members] == [1, 2]
    @test [reversed.plans[m.plan_index].registration_index for m in row.members] == [2, 1]
    tie = preview_weave(input, [a, b, c]; precedence = [:b => :a])
    @test regs(selection_overlap_report(tie)) == [2, 1, 3]
    chain = preview_weave(input, [a, b, c]; precedence = [:c => :b, :b => :a])
    @test regs(selection_overlap_report(chain)) == [3, 2, 1]
    # Registration labels stay original and noncontiguous in a reconfigured snapshot.
    snapshot = inspect_aspects([a, b, c])
    kept = reorder_aspects(filter_aspects(x -> x.name != :b, snapshot), [2, 1])
    @test kept.registration_indices == [3, 1]
    shown = preview_weave(input, kept)
    @test regs(selection_overlap_report(shown)) == [3, 1]
    @test generated[] > 0
    count = generated[]
    selection_overlap_report(shown)
    selection_overlap_report(reversed)
    @test generated[] == count
end
