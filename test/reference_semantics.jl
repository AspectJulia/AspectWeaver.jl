@testset "Reference values and index scope" begin
    init = quote
        events = Symbol[]
        A = [10 20; 30 40]
        chain = [[10, 20], [30, 40]]
        indices = [1, 2]
        i = 1
    end
    noop = @AdviceBeforeWithArgs(:mutable, jp -> :(_ -> nothing))
    cases = [
        (:(A[1, 2]), 20),
        (:(A[end]), 40),
        (:(A[begin, end]), 20),
        (:(A[1:2, :]), [10 20; 30 40]),
        (:(A[:, 2]), [20, 40]),
        (:(A[begin:end]), [10, 30, 20, 40]),
        (:(A[indices[end], end]), 40),
        (:(A[(1:end)[2]]), 30),
        (:(chain[1][(1:end)[1]]), 10),
        (:(chain[1][end]), 20),
        (:(A[(1, 2)...]), 20),
        (:(A[(i=2; i), 2]), 40)
    ]
    for (expression, expected) in cases
        fixture = (;
            init,
            body = Expr(:block, expression),
            observe = :((A = copy(A), events = copy(events), i = i))
        )
        result = compare_fixture(
            fixture;
            transform = ex -> public_weave(
                ex,
                [Aspect(@PointcutXPath("//ref[not(ancestor::ref)]"), noop)]
            )
        )
        @test result.original.exception === nothing
        @test result.transformed.value == expected
    end
    for expression in (:(A[100]), :(A[error("index")]))
        fixture = (; init, body = Expr(:block, expression), observe = :(copy(A)))
        compare_fixture(
            fixture;
            transform = ex -> public_weave(ex, [Aspect(@PointcutXPath("//ref"), noop)])
        )
    end
end

@testset "Index dimension arithmetic ignores a local +" begin
    init = quote
        A = [1 2; 3 4]
        g(var"+") = A[(1,)..., end]
    end
    fixture = (;
        init,
        body = Expr(:block, :(g((args...) -> error("local +")))),
        observe = :(copy(A))
    )
    for noop in (
        @AdviceBeforeWithArgs(:typed, jp -> :(_ -> nothing)),
        @AdviceBeforeWithArgs(:mutable, jp -> :(_ -> nothing))
    )
        result = compare_fixture(
            fixture;
            transform = ex -> public_weave(ex, [Aspect(@PointcutXPath("//ref"), noop)])
        )
        @test result.transformed.value == 2
    end
end

@testset "Assignment order and bindings" begin
    init = quote
        events = Symbol[]
        arr = [10, 20]
        idx() = (push!(events, :idx); 2)
        rhs() = (push!(events, :rhs); 7)
    end
    noop = @AdviceBeforeWithArgs(:mutable, jp -> :((refs, value) -> nothing))
    for expression in (
        :(arr[idx()] = rhs()),
        :(arr[end] = rhs()),
        :(arr[(1:end)[2]] = rhs()),
        :(arr[100] = rhs())
    )
        fixture = (;
            init,
            body = Expr(:block, expression),
            observe = :((arr = copy(arr), events = copy(events)))
        )
        result = compare_fixture(
            fixture;
            transform = ex ->
                public_weave(ex, [Aspect(@PointcutAssignment(:arr), noop)])
        )
        expression == :(arr[idx()] = rhs()) &&
            @test result.transformed.observation.events == [:rhs, :idx]
    end
    for body in (quote
        x=1
        x=3
        x
    end, quote
        function caller()
            x=1
            capture = () -> x
            x=3
            (x, capture())
        end
        caller()
    end)
        fixture = (; init, body, observe = :(copy(events)))
        result = compare_fixture(
            fixture;
            transform = ex -> public_weave(ex, [Aspect(@PointcutAssignment(:x), noop)])
        )
        @test result.original.exception === nothing
    end
end

@testset "Update assignment primitive" begin
    # Operator extraction is tested separately; this isolates evaluation order.
    init = quote
        events = Symbol[]
        arr = [10, 20]
        idx() = (push!(events, :idx); 2)
        rhs() = (push!(events, :rhs); arr[2] = 100; 7)
    end
    for expression in (:(arr[idx()] += rhs()), :(arr[end] += rhs()), :(arr[100] += rhs()))
        fixture = (;
            init,
            body = expression,
            observe = :((arr = copy(arr), events = copy(events)))
        )
        transform =
            ex -> begin
                name, refs = only(AspectWeaver.Weaving.parse_ref(ex.args[1]))
                param = AspectWeaver.Weaving.JoinPointParamReferenceAssignment(
                    ex,
                    name,
                    refs,
                    ex.args[2],
                    :+
                )
                advice = @AdviceBeforeWithArgs(
                    :mutable,
                    jp -> :((refs, value, op) -> nothing)
                )
                info = AspectWeaver.Weaving.AdviceInfoSet(
                    advice,
                    @PointcutAssignment(:arr),
                    param
                )
                AspectWeaver.Weaving.emit(Expr(:aj, info, ex.head, ex.args...))
            end
        result = compare_fixture(fixture; transform)
        if expression == :(arr[idx()] += rhs())
            @test result.transformed.value == 27
            @test result.transformed.observation == (arr = [10, 27], events = [:idx, :rhs])
        end
    end
end

@testset "Assignment targets keep Julia's evaluation order" begin
    # A computed object of a field target is evaluated before
    # the RHS; indexed targets and plain `x.b` targets evaluate after it.
    init = quote
        mutable struct OrderBox
            b
        end
        events = Any[]
        t(tag, v) = (push!(events, tag); v)
    end
    noop = @AdviceBeforeWithArgs(:mutable, jp -> :((refs, value) -> nothing))
    cases = [
        (:arr, quote
            arr = [OrderBox(0)]
            arr[t(:idx, 1)].b = t(:rhs, 5)
            arr[1].b
        end),
        (:a, quote
            a = [0, 0]
            a[t(:i, 1)] = t(:rhs, 5)
            a
        end),
        (:a, quote
            a = zeros(2, 2)
            a[t(:i, 1), t(:j, 2)] = t(:rhs, 5)
            a
        end),
        (:o, quote
            o = OrderBox(0)
            o.b = t(:rhs, 5)
            o.b
        end),
        (:o, quote
            o = OrderBox([0])
            o.b[t(:i, 1)] = t(:rhs, 5)
            o.b
        end),
        (:a, quote
            a = [[0]]
            a[t(:i, 1)][t(:j, 1)] = t(:rhs, 5)
            a
        end),
        (:o, quote
            o = OrderBox(OrderBox(0))
            o.b.b = t(:rhs, 5)
            o.b.b
        end),
        (:x, quote
            x = t(:rhs, 5)
        end),
        # The RHS rebinds the target's root variable.
        (:arr, quote
            function rebind_index_field()
                arr = [OrderBox(0)]
                other = [OrderBox(0)]
                arr[t(:idx, 1)].b = (push!(events, :rhs); arr = other; 9)
                (arr[1].b, other[1].b)
            end
            rebind_index_field()
        end),
        (:a, quote
            function rebind_index()
                a = [0, 0]
                b = [0, 0]
                a[t(:i, 1)] = (push!(events, :rhs); a = b; 9)
                (a, b)
            end
            rebind_index()
        end),
        (:o, quote
            function rebind_field()
                o = OrderBox(0)
                p = OrderBox(0)
                q = o
                o.b = (push!(events, :rhs); o = p; 9)
                (q.b, p.b)
            end
            rebind_field()
        end),
        # With `end` in the index, the object `o.b` is read before the RHS.
        (:o, quote
            function rebind_end()
                o = OrderBox([0, 0])
                p = o.b
                o.b[end] = (push!(events, :rhs); o.b = [0, 0, 0]; 9)
                (p, o.b)
            end
            rebind_end()
        end)
    ]
    for (name, body) in cases
        result = compare_fixture(
            (init, body, observe = :(copy(events)));
            transform = ex ->
                public_weave(ex, [Aspect(@PointcutAssignment(name), noop)])
        )
        @test result.transformed.exception === nothing
        @test result.transformed.input_unchanged
    end
end

@testset "Destructuring assignment with WithArgs advice" begin
    # Destructuring keeps all bindings and reports the tuple path.
    init = quote
        mutable struct PairBox
            b
        end
        events = Any[]
        t(tag, v) = (push!(events, tag); v)
    end
    record = @AdviceBeforeWithArgs(
        :mutable,
        jp -> :((refs, value) -> push!(events, (refs, value)))
    )
    noop = @AdviceBeforeWithArgs(:mutable, jp -> :((refs, value) -> nothing))
    cases = [
        (:x, quote
            x, y = t(:rhs, (2, 3))
            (x, y)
        end, [(type = :tuple, value = 1)], (2, 3)),
        (:y, quote
            x, y = t(:rhs, (2, 3))
            (x, y)
        end, [(type = :tuple, value = 2)], (2, 3)),
        (
            :c,
            quote
                a, (b, c) = t(:rhs, (1, (2, 3)))
                (a, b, c)
            end,
            [(type = :tuple, value = 2), (type = :tuple, value = 2)],
            (1, (2, 3))
        ),
        (
            :o,
            quote
                o = PairBox(0)
                (o.b, y) = t(:rhs, (4, 5))
                (o.b, y)
            end,
            [(type = :field, value = :b), (type = :tuple, value = 1)],
            (4, 5)
        ),
        # Keep typed declarations in a local scope.
        (:x, quote
                function typed_destructure()
                    (x::Int, y) = t(:rhs, (6, 7))
                    (x, y)
                end
                typed_destructure()
            end, [(type = :tuple, value = 1)], (6, 7))
    ]
    for (name, body, refs, value) in cases
        fixture = (init, body, observe = :(copy(events)))
        compare_fixture(
            fixture;
            transform = ex -> public_weave(ex, [Aspect(@PointcutAssignment(name), noop)])
        )
        result = run_fixture(
            fixture;
            transform = ex ->
                public_weave(ex, [Aspect(@PointcutAssignment(name), record)])
        )
        @test result.exception === nothing
        @test result.value == run_fixture(fixture).value
        @test result.observation[(end-1):end] == [:rhs, (refs, value)] # `o = PairBox(0)` is also selected
    end
    # An indexed element keeps Julia's order: its index runs after the RHS, the
    # Advice and the earlier elements, so the Advice receives it as `nothing`.
    indexed = (; init, body = quote
        a = [0, 0]
        i = 1
        (i, a[t(:i, i)]) = t(:rhs, (2, 7))
        (i, a)
    end, observe = :(copy(events)))
    compare_fixture(
        indexed;
        transform = ex -> public_weave(ex, [Aspect(@PointcutAssignment(:a), noop)])
    )
    result = run_fixture(
        indexed;
        transform = ex -> public_weave(ex, [Aspect(@PointcutAssignment(:a), record)])
    )
    @test result.value == (2, [0, 7])
    @test result.observation[(end-2):end] == [
        :rhs,
        ([(type = :index, value = nothing), (type = :tuple, value = 2)], (2, 7)),
        :i
    ]
    # A destructuring update of variables reports each position, the RHS and the operator.
    update = @AdviceBeforeWithArgs(
        :mutable,
        jp -> :((refs, value, op) -> push!(events, (refs, value, op)))
    )
    destructured = (;
        init,
        body = quote
            struct Step end
            Base.:+(old::Tuple, ::Step) = (push!(events, (:old, old)); old .+ 1)
            function update()
                x, y = 1, 2
                r = ((x, y) += t(:rhs, Step()))
                (x, y, r)
            end
            update()
        end,
        observe = :(copy(events))
    )
    result = run_fixture(
        destructured;
        transform = ex ->
            public_weave(ex, [Aspect(@PointcutUpdateAssignment(:x), update)])
    )
    @test result.value == (2, 3, (2, 3))
    @test result.observation ==
          [:rhs, ([(type = :tuple, value = 1)], result.scope.Step(), :+), (:old, (1, 2))]
    @test run_fixture(destructured).observation == [:rhs, (:old, (1, 2))]
end

@testset "Reference advice skips indexed and field assignment targets" begin
    before = @AdviceBefore(jp -> :(() -> push!(events, :reference)))
    mutable_before =
        @AdviceBeforeWithArgs(:mutable, jp -> :(_ -> push!(events, :reference)))
    cases = [
        (:(a = [1, 2, 3]), :(a[2] = 0), [1, 0, 3], 0),
        (:(a = [1, 2, 3]), :(a[2] += 1), [1, 3, 3], 0),
        (:(a = [1, 2, 3]), :(a[end] *= 2), [1, 2, 6], 0),
        (:(a = [1, 2, 3]), :(a[2] ÷= 2), [1, 1, 3], 0),
        (:(a = [1, 2, 3]), :(a[2:3] .÷= 2), [1, 1, 1], 0),
        (:(a = [1, 2, 3]), :(a[2:3] .= 0), [1, 0, 0], 0),
        (:(a = [1, 2, 3]), :(a[2:3] .*= 2), [1, 4, 6], 0),
        (:(a = [1, 2, 3]), :((a[1], a[2]) = (5, 6)), [5, 6, 3], 0),
        (:(a = [1, 2, 3]), :(a[a[1]] = 9), [9, 2, 3], 1), # the index is still a read
        (:(a = Base.RefValue(1)), :(a.x += 1), 2, 0)
    ]
    for advice in (before, mutable_before), (init, statement, expected, reads) in cases
        code = quote
            events = Symbol[]
            $init
            $statement
            reads = length(events) # observing `a.x` below is itself a reference
            (a isa Base.RefValue ? a.x : a, reads)
        end
        woven = weave(code, [Aspect(@PointcutReference(:a), advice)])
        @test Core.eval(Module(gensym(:Target)), woven) == (expected, reads)
    end
end

@testset "Computed reference bases are evaluated once in Julia's order" begin
    init = quote
        mutable struct BaseBox
            value
        end
        events = Any[]
        t(tag, v) = (push!(events, tag); v)
        vec = [10, 20, 30]
        box = BaseBox(BaseBox(5))
        fv() = t(:base, vec)
        fb() = t(:base, box)
        x, y = 1.0 + 2.0im, 3.0 - 1.0im
    end
    advices = [
        @AdviceBefore(jp -> :(() -> push!(events, :before))),
        @AdviceAfter(jp -> :(() -> push!(events, :after))),
        @AdviceAfterReturning(jp -> :(r -> push!(events, (:returned, r)))),
        @AdviceBeforeWithArgs(:mutable, jp -> :((a...) -> push!(events, (:args, a...)))),
        @AdviceBeforeWithArgs(:typed, jp -> :((a...) -> push!(events, (:typed, a...)))),
        @AdviceAfterReturningWithArgs(
            :typed,
            jp -> :((a...) -> push!(events, (:returned_args, a...)))
        )
    ]
    pointcut =
        @PointcutReference(nothing) | @PointcutAssignment(nothing) |
        @PointcutUpdateAssignment(nothing)
    cases = [
        :(fv()[t(:i, 2)]),
        :(fv()[end]),
        :(fv()[begin]),
        :(fv()[t(:i, 2):end]),
        :(fv()[(t(:i, 1), 2)...]),
        :(fb().value.value),
        :((x + y).re),
        :((fv(), t(:b, vec))[1][end]),
        :(sum(fv()[k] for k = 1:2)),
        :(fv()[t(:i, 2)] = t(:rhs, 7)),
        :(fv()[end] = t(:rhs, 7)),
        :(fv()[t(:i, 1), end] = t(:rhs, 7)),
        :(fb().value = t(:rhs, 7)),
        :(fb().value.value = t(:rhs, 7)),
        :(fv()[t(:i, 2)] += t(:rhs, 7)),
        :(fv()[end] += t(:rhs, 7)),
        :(fb().value.value += t(:rhs, 7)),
        :(fv()[100]),
        :(fv()[t(:i, 100)] = t(:rhs, 7))
    ]
    for advice in advices, expression in cases
        fixture = (;
            init,
            body = Expr(:block, expression),
            observe = :((
                vec = copy(vec),
                box = box.value isa BaseBox ? box.value.value : box.value,
                events = filter(e -> e isa Symbol && e in (:base, :i, :b, :rhs), events)
            ))
        )
        result = compare_fixture(
            fixture;
            transform = ex -> public_weave(ex, [Aspect(pointcut, advice)])
        )
        @test result.transformed.input_unchanged
    end
    # Julia's own lowering evaluates the object of `f()[begin] = v` twice; a
    # WithArgs frame evaluates it once.
    result = run_fixture(
        (;
            init,
            body = :(fv()[begin] = t(:rhs, 7)),
            observe = :((copy(vec), copy(events)))
        );
        transform = ex -> public_weave(ex, [Aspect(pointcut, advices[4])])
    )
    @test result.observation[1] == [7, 20, 30]
    @test filter(e -> e isa Symbol, result.observation[2]) == [:rhs, :base]
    # The refs describe the fields and indices after the computed base.
    scope = Module(gensym(:ComputedBase))
    Core.eval(scope, init)
    woven = public_weave(
        quote
            (fv()[end], fb().value.value, (vec, vec)[2][t(:i, 1)], nest[2][end])
        end,
        [
            Aspect(
                @PointcutReference(nothing),
                @AdviceBeforeWithArgs(
                    :mutable,
                    jp -> :(refs -> push!(events, (:ref, refs)))
                )
            )
        ]
    )
    Core.eval(scope, :(nest = [[1], [2, 3]]))
    @test Core.eval(scope, woven) == (30, 5, 10, 3)
    @test filter(e -> e isa Tuple, Core.eval(scope, :events)) == [
        (:ref, [(type = :index, value = 3)]),
        # The nested `fb().value` is its own occurrence and the outer base.
        (:ref, [(type = :field, value = :value)]),
        (:ref, [(type = :field, value = :value)]),
        (:ref, [(type = :index, value = 2)]),
        (:ref, [(type = :index, value = 1)]),
        # Selected together, the outer reference reads the inner one's value.
        (:ref, [(type = :index, value = 2)]),
        (:ref, [(type = :index, value = 2)])
    ]
end

@testset "Property shorthand keeps its implicit name" begin
    init = quote
        struct CountingGetter
            log::Vector{Any}
        end
        Base.getproperty(g::CountingGetter, s::Symbol) =
            s === :log ? getfield(g, :log) : (push!(getfield(g, :log), s); s)
        events = Any[]
        obj = (x = 1, y = 2.0, inner = (x = :deep,))
        g = CountingGetter(events)
        x = 7
        kw(args...; kwargs...) = (args, values(kwargs))
    end
    advices = [
        @AdviceBefore(jp -> :(() -> push!(events, :before))),
        @AdviceAfter(jp -> :(() -> push!(events, :after))),
        @AdviceAfterReturning(jp -> :(r -> push!(events, (:returned, r)))),
        @AdviceBeforeWithArgs(:mutable, jp -> :((a...) -> push!(events, :args))),
        @AdviceBeforeWithArgs(:typed, jp -> :((a...) -> push!(events, :typed)))
    ]
    pointcuts = [@PointcutReference(nothing), @PointcutXPath("//ref")]
    cases = [
        :((; obj.x)),
        :((; obj.x, obj.y)),
        :((; obj.inner.x)),
        :((; x = obj.x)),
        :((obj.x,)),
        :((a = 1, obj.x)),
        :((a = 1, obj.x, obj.y)),
        :(kw(; obj.x)),
        :(kw(1; obj.x, obj.y)),
        :(kw(; obj.x, z = 3)),
        :(kw(; x = obj.x)),
        :(kw(obj.x)),
        :((; g.x, g.y)),
        :(kw(; g.x)),
        :((a = g.y, g.x)),
        :((; x)),
        :(kw(; x)),
        :((; x, obj.y)),
        :((; obj.missing)),
        :(kw(; obj.missing))
    ]
    advice_kinds = (:before, :after, :args, :typed)
    for pointcut in pointcuts, advice in advices, expression in cases
        fixture = (;
            init,
            body = Expr(:block, expression),
            observe = :(filter(e -> !(e in $advice_kinds) && !(e isa Tuple), events))
        )
        result = compare_fixture(
            fixture;
            transform = ex -> public_weave(ex, [Aspect(pointcut, advice)])
        )
        @test typeof(result.transformed.value) === typeof(result.original.value)
        @test result.transformed.input_unchanged
    end
    # The advice runs at each shorthand reference, and the key is the property name.
    scope = Module(gensym(:Shorthand))
    Core.eval(scope, init)
    woven = public_weave(
        :(((; obj.x), kw(; obj.y), (a = 1, obj.inner.x), (obj.x,))),
        [Aspect(@PointcutReference(:obj), advices[1])]
    )
    @test Core.eval(scope, woven) == ((x = 1,), ((), (y = 2.0,)), (a = 1, x = :deep), (1,))
    @test count(==(:before), Core.eval(scope, :events)) == 5
end

@testset "Update assignment re-reads simple targets and asserts the old value" begin
    init = quote
        mutable struct UpdateBox
            v
        end
        events = Any[]
        t(tag, v) = (push!(events, tag); v)
        factory() = (push!(events, :factory); vec)
        vec = [1, 10]
        a = [2]
        old = a
        other = [0]
        box = UpdateBox(2)
        oldbox = box
        otherbox = UpdateBox(0)
    end
    observe = :((
        old = copy(old),
        other = copy(other),
        vec = copy(vec),
        oldbox = oldbox.v,
        otherbox = otherbox.v,
        events = copy(events)
    ))
    cases = [
        (:a, :(a[1] += (a = other; 3))),
        (:a, :(
            let a = old, other = other
                a[1] += (a = other; 3)
                (old, other)
            end
        )),
        (:a, :(
            let a = [1, 10], i = 1
                a[i] += (i = 2; 3)
                a
            end
        )),
        (:box, :(box.v += (box = otherbox; 3))),
        (nothing, :(
            let i = 1
                factory()[i] += t(:rhs, (i = 2; 3))
                i
            end
        )),
        (:x, :(
            let x = 1
                x::Int += 0.5
                x
            end
        )),
        (:x, :(
            let x = 1.5
                x::Int += t(:rhs, 1)
            end
        )),
        (:a, :(a[1]::Int += t(:rhs, 1))),
        (:a, :(
            let a = Any[1]
                a[1]::Int += t(:rhs, 0.5)
                a
            end
        )),
        (:a, :(
            let a = [1.5]
                a[1]::Int += t(:rhs, 1)
            end
        )),
        (:box, :(
            let box = UpdateBox(1.5)
                box.v::Int += t(:rhs, 1)
            end
        )),
        (:box, :(
            let box = UpdateBox(1)
                box.v::Int += t(:rhs, 0.5)
                box.v
            end
        ))
    ]
    advices = (
        @AdviceBeforeWithArgs(:typed, jp -> :((refs, value, op) -> 0)),
        @AdviceBeforeWithArgs(:mutable, jp -> :((refs, value, op) -> 0))
    )
    for advice in advices, (name, expression) in cases
        fixture = (; init, body = Expr(:block, expression), observe)
        result = compare_fixture(
            fixture;
            transform = ex -> public_weave(
                ex,
                [Aspect(PC(:update_assignment; pattern = name), advice)]
            )
        )
        # A failed assertion stops before the RHS, and `factory()` runs once.
        if expression == cases[10][2]
            @test result.transformed.exception isa TypeError
            @test isempty(result.transformed.observation.events)
        elseif isnothing(name)
            @test result.transformed.observation.events == [:factory, :rhs]
            @test result.transformed.observation.vec == [1, 4]
        end
    end
end

@testset "Update assignment reads its operator at Julia's time" begin
    # Julia 1.10 reads an uncaptured local or global operator after the RHS; later
    # series read it after the target's object and indices, before the old value.
    init = quote
        mutable struct OpBox
            a
        end
        events = Any[]
        t(tag, v) = (push!(events, tag); v)
        tadd(a, b) = (Base.:+(a[1], b), Base.:+(a[2], b))
        tsub(a, b) = (Base.:-(a[1], b), Base.:-(a[2], b))
        getv(v) = t(:object, v)
    end
    observe = :(copy(events))
    rebind = :(
        begin
            var"+" = Base.:-
            t(:rhs, 3)
        end
    )
    statements = [
        :(x += $rebind),
        :(x::Int += $rebind),
        :((x, y) += begin
            var"+" = tsub
            t(:rhs, 3)
        end),
        :(box.a += $rebind),
        :(v[1] += $rebind),
        :(v[t(:i, 1)]::Int += $rebind),
        :(v[i...] += $rebind),
        :(getv(v)[end] += $rebind),
        :(getv(boxes)[1].a += $rebind),
        :(v[(var"+" = Base.:-; 1)] += t(:rhs, 3)),
        :(x += (var"+" = Base.:-; x = 20; 3))
    ]
    # Julia 1.10 reads a captured operator early; the weaver cannot see a capture
    # outside the statement there, so this case is checked on later series only.
    AspectWeaver.Weaving.call_timing_profile() === :early &&
        push!(statements, :(x += (peek = () -> var"+"; var"+" = Base.:-; t(:rhs, 3))))
    function work(statement)
        start = Meta.isexpr(statement.args[1], :tuple) ? :tadd : :(Base.:+)
        :(function work()
            var"+" = $start
            x, y = 10, 20
            box = OpBox(10)
            boxes = [OpBox(10)]
            v = [10]
            i = (1,)
            $statement
            (x, y, box.a, boxes[1].a, v)
        end)
    end
    advices = (
        @AdviceBeforeWithArgs(:typed, jp -> :((refs, value, op) -> 0)),
        @AdviceBeforeWithArgs(:mutable, jp -> :((refs, value, op) -> 0))
    )
    for advice in advices, statement in statements
        fixture = (; init, body = Expr(:block, work(statement), :(work())), observe)
        # The positions of a destructuring update share one joinpoint.
        pointcut =
            Meta.isexpr(statement.args[1], :tuple) ? @PointcutUpdateAssignment(:x) :
            @PointcutUpdateAssignment(nothing)
        compare_fixture(
            fixture;
            transform = ex -> public_weave(ex, [Aspect(pointcut, advice)])
        )
    end
    # A global operator rebound by a call in the RHS.
    for advice in advices
        fixture = (;
            init = quote
                events = Any[]
                setminus() = (global var"+" = Base.:-; 3)
            end,
            body = quote
                var"+" = Base.:+
                function gwork()
                    x = 10
                    x += setminus()
                    global var"+" = Base.:+
                    x
                end
                gwork()
            end,
            observe = :(copy(events))
        )
        compare_fixture(
            fixture;
            transform = ex ->
                public_weave(ex, [Aspect(@PointcutUpdateAssignment(:x), advice)])
        )
    end
    # Without evaluation between the native and the woven read, the operator is
    # read at the call as before.
    reads_operator(ex) =
        Meta.isexpr(ex, :(=)) && ex.args[2] === :+ ||
        ex isa Expr && any(reads_operator, ex.args)
    for statement in (:(x += 1), :(x += y), :((x, y) += 1), :(x::Int += y))
        woven = public_weave(
            :(
                let x = 1, y = 2
                    $statement
                end
            ),
            [Aspect(@PointcutUpdateAssignment(:x), first(advices))]
        )
        @test !reads_operator(woven)
    end
end

@testset "A complete program shows when an update reads a captured operator" begin
    # Julia 1.10 reads a captured (boxed) local operator before the old value and an
    # uncaptured one after the RHS; the complete program shows which one it is.
    init = quote
        events = Any[]
        t(tag, v) = (push!(events, tag); v)
    end
    observe = :(copy(events))
    captured = :(function work()
        var"+" = Base.:+
        peek = () -> var"+"
        x = 10
        x += begin
            var"+" = Base.:-
            t(:rhs, 3)
        end
        (x, peek()(1, 1))
    end)
    uncaptured = :(function work()
        var"+" = Base.:+
        x = 10
        x += begin
            var"+" = Base.:-
            t(:rhs, 3)
        end
        x
    end)
    advices = (
        @AdviceBeforeWithArgs(:typed, jp -> :((refs, value, op) -> 0)),
        @AdviceBeforeWithArgs(:mutable, jp -> :((refs, value, op) -> 0))
    )
    aspects(advice) = [Aspect(@PointcutUpdateAssignment(:x), advice)]
    for advice in advices, program in (captured, uncaptured)
        fixture = (; init, body = Expr(:block, program, :(work())), observe)
        compare_fixture(
            fixture;
            transform = ex -> public_weave(ex, aspects(advice); call_scope = :complete)
        )
    end
    # Only the captured operator is read early on 1.10; fragment input keeps the
    # read at the call there, since it cannot show a capture.
    reads_operator(ex) =
        Meta.isexpr(ex, :(=)) && ex.args[2] === :+ ||
        ex isa Expr && any(reads_operator, ex.args)
    late = AspectWeaver.Weaving.call_timing_profile() === :late_uncaptured
    advice = first(advices)
    @test reads_operator(public_weave(captured, aspects(advice); call_scope = :complete))
    @test reads_operator(
        public_weave(uncaptured, aspects(advice); call_scope = :complete)
    ) == !late
    for program in (captured, uncaptured)
        @test reads_operator(public_weave(program, aspects(advice))) == !late
    end
end

@testset "Splatted updates preserve assertions and captured operator timing" begin
    init = quote
        events = Symbol[]
        t(tag, value) = (push!(events, tag); value)
    end
    advices = (
        @AdviceBeforeWithArgs(:typed, jp -> :((refs, value, op) -> nothing)),
        @AdviceBeforeWithArgs(:mutable, jp -> :((refs, value, op) -> nothing))
    )
    for advice in advices, old in (1, 1.5)
        expression = quote
            a = Any[$old]
            a[t(:indices, (1,))...]::t(:type, Int) += t(:rhs, 0.5)
        end
        fixture = (; init, body = expression, observe = :((copy(a), copy(events))))
        result = compare_fixture(
            fixture;
            transform = ex ->
                public_weave(ex, [Aspect(@PointcutUpdateAssignment(:a), advice)])
        )
        @test result.transformed.input_unchanged
        @test result.transformed.observation ==
              (old isa Int ? ([1.5], [:indices, :type, :rhs]) : ([1.5], [:indices, :type]))
        @test result.transformed.exception_type === (old isa Int ? nothing : TypeError)
    end
    for advice in advices, captured in (false, true)
        program = quote
            function work()
                var"+" = Base.:+
                $(captured ? :(peek = () -> var"+") : nothing)
                a = [10]
                indices = (1,)
                a[indices...] += begin
                    var"+" = Base.:-
                    t(:rhs, 3)
                end
                (a[1], $(captured ? :(peek()(1, 1)) : 0))
            end
            work()
        end
        result = compare_fixture(
            (; init, body = program, observe = :(copy(events)));
            transform = ex -> public_weave(
                ex,
                [Aspect(@PointcutUpdateAssignment(:a), advice)];
                call_scope = :complete
            )
        )
        @test result.transformed.exception === nothing
        @test result.transformed.observation == [:rhs]
    end
end

@testset "AfterReturning on an assignment keeps the target before the RHS" begin
    init = quote
        mutable struct ReturnBox
            value
        end
        events = Symbol[]
        cell = ReturnBox(0)
        root() = (push!(events, :root); cell)
        rhs() = (push!(events, :rhs); 7)
        failing_root() = (push!(events, :root); error("root"))
        failing_rhs() = (push!(events, :rhs); error("rhs"))
    end
    observe = :((value = cell.value, events = copy(events)))
    advice = @AdviceAfterReturning(jp -> :(value -> 0))
    for expression in (
        :(root().value = rhs()),
        :(failing_root().value = rhs()),
        :(root().value = failing_rhs())
    )
        fixture = (; init, body = Expr(:block, expression), observe)
        result = compare_fixture(
            fixture;
            transform = ex ->
                public_weave(ex, [Aspect(PC(:assignment_struct), advice)])
        )
        expression == :(root().value = rhs()) &&
            @test result.transformed.observation.events == [:root, :rhs]
    end
end

@testset "Keyword indices keep their names and native evaluation order" begin
    init = quote
        mutable struct KeyBox
            a
        end
        events = Any[]
        t(tag, v) = (push!(events, tag); v)
        struct Keyed end
        Base.getindex(::Keyed, i...; k = 0, kw...) =
            (push!(events, (:get, i, k, (; kw...))); 0)
        Base.setindex!(::Keyed, v, i...; k = 0, kw...) =
            (push!(events, (:set, v, i, k, (; kw...))); v)
        Base.firstindex(::Keyed) = 100
        Base.lastindex(::Keyed) = 200
        Base.firstindex(::Keyed, d) = 100 + d
        Base.lastindex(::Keyed, d) = 200 + d
        A = Keyed()
        fA() = t(:base, A)
        box = KeyBox(A)
        fbox() = t(:base, box)
    end
    cases = [
        :(A[k=t(:k, 3)]),
        :(fA()[k=t(:k, 3)]),
        :(fA()[t(:i, 1), t(:s, (2, 3))..., k=t(:k, 4)]),
        :(fA()[k=t(:k, 4), t(:i, 1), t(:s, (2,))...]),
        :(fA()[t(:i, 1), k=t(:k, end)]),
        :(fA()[k=t(:k, end), t(:i, 1)]),
        :(A[k=begin, 1, 2]),
        :(A[k=1, end]),
        :(A[k=:]),
        :(A[var"end"=t(:k, 1)]),
        :(A[var"end"=end]),
        :(fA()[t(:s, (1,))..., k=t(:k, end)]),
        # A keyword named `end` disables Julia's splat-first order, as `end` does.
        :(fA()[t(:s, (1,))..., var"end"=t(:k, 1)]),
        :(fbox().a[t(:i, 1), k=t(:k, end)]),
        :(fA()[t(:i, 1), k=t(:k, 2)] = t(:rhs, 3)),
        :(fbox().a[t(:i, 1), k=t(:k, 2)] = t(:rhs, 3)),
        :(fbox().a[t(:i, 1), k=t(:k, end)] = t(:rhs, 3)),
        :(fbox().a[t(:i, 1), var"end"=t(:k, 1)] = t(:rhs, 3)),
        :(fA()[t(:i, 1), k=t(:k, 2)] += t(:rhs, 3)),
        :(fA()[k=t(:k, end)] += t(:rhs, 3))
    ]
    pointcut =
        @PointcutXPath("//ref") | @PointcutAssignment(nothing) |
        @PointcutUpdateAssignment(nothing)
    for layout in (:typed, :mutable), expression in cases
        noop =
            layout == :typed ? @AdviceBeforeWithArgs(:typed, jp -> :((a...) -> nothing)) :
            @AdviceBeforeWithArgs(:mutable, jp -> :((a...) -> nothing))
        fixture = (; init, body = Expr(:block, expression), observe = :(copy(events)))
        result = compare_fixture(
            fixture;
            transform = ex -> public_weave(ex, [Aspect(pointcut, noop)])
        )
        @test result.transformed.exception === nothing
        @test result.transformed.input_unchanged
    end
    # Keyword indices are reported as `kargs`, positional ones keep their shape.
    for layout in (:typed, :mutable)
        record =
            layout == :typed ?
            @AdviceBeforeWithArgs(
                :typed,
                jp -> :((refs, a...) -> push!(events, (:refs, refs)))
            ) :
            @AdviceBeforeWithArgs(
                :mutable,
                jp -> :((refs, a...) -> push!(events, (:refs, refs)))
            )
        for (expression, expected) in (
            (:(A[k=3]), [(type = :index, value = (), kargs = (k = 3,))]),
            (
                :(A[1, (2, 3)..., k=4]),
                [(type = :index, value = (1, 2, 3), kargs = (k = 4,))]
            ),
            (:(A[1, k=end]), [(type = :index, value = 1, kargs = (k = 202,))]),
            (
                :(A[1, 2, var"end"=end, k=4]),
                [(type = :index, value = (1, 2), kargs = (var"end" = 203, k = 4))]
            ),
            # `box.a` is a reference of its own; the outer one reports the index step.
            (:(box.a[k=1]), [(type = :index, value = (), kargs = (k = 1,))]),
            (:(A[1]), [(type = :index, value = 1)])
        )
            result = run_fixture(
                (; init, body = Expr(:block, expression), observe = :(copy(events)));
                transform = ex ->
                    public_weave(ex, [Aspect(@PointcutXPath("//ref"), record)])
            )
            @test result.exception === nothing
            @test collect(
                last([e[2] for e in result.observation if e isa Tuple && e[1] == :refs])
            ) == expected
        end
        for (expression, expected) in (
            (:(A[1, k=2] = 3), [(type = :index, value = 1, kargs = (k = 2,))]),
            (:(A[(1,)..., k=end] = 3), [(type = :index, value = (1,), kargs = (k = 202,))]),
            (:(A[k=2] += 3), [(type = :index, value = (), kargs = (k = 2,))])
        )
            result = run_fixture(
                (; init, body = Expr(:block, expression), observe = :(copy(events)));
                transform = ex -> public_weave(
                    ex,
                    [
                        Aspect(
                            @PointcutAssignment(nothing) |
                            @PointcutUpdateAssignment(nothing),
                            record
                        )
                    ]
                )
            )
            @test result.exception === nothing
            @test collect(
                only(e[2] for e in result.observation if e isa Tuple && e[1] == :refs)
            ) == expected
        end
    end
end

@testset "Keyword names in calls inside an index are not bounds" begin
    init = quote
        events = Any[]
        t(tag, v) = (push!(events, tag); v)
        A = [10, 20, 30]
        fA() = t(:base, A)
        f(; var"end" = 0, var"begin" = 0, k = 0) = (var"end", var"begin", k)
        g(; kw...) = values(kw)
    end
    cases = [
        (:(A[f(; var"end" = 1)[1]]), 10),
        (:(A[f(var"end" = 1)[1]]), 10),
        (:(A[f(; var"begin" = 2)[2]]), 20),
        (:(A[g(; var"end" = 2)[1]]), 20),
        (:(A[f(; k = end)[3]]), 30),
        (:(A[f(var"end" = end)[1]]), 30),
        (:(A[f(; var"end" = begin)[1]]), 10),
        (:(fA()[t(:s, (f(; var"end" = 2)[1],))...]), 20),
        # Only a resolved `begin` moves the object before the splatted indices.
        (:(fA()[t(:s, (f(; var"begin" = 2)[2],))...] = t(:rhs, 5)), 5),
        (:(fA()[t(:i, f(; var"begin" = 2))[2]] += t(:rhs, 5)), 25)
    ]
    pointcut =
        @PointcutXPath("//ref") | @PointcutAssignment(nothing) |
        @PointcutUpdateAssignment(nothing)
    for layout in (:typed, :mutable), (expression, expected) in cases
        noop =
            layout == :typed ? @AdviceBeforeWithArgs(:typed, jp -> :((a...) -> nothing)) :
            @AdviceBeforeWithArgs(:mutable, jp -> :((a...) -> nothing))
        fixture = (;
            init,
            body = Expr(:block, expression),
            observe = :((events = copy(events), A = copy(A)))
        )
        result = compare_fixture(
            fixture;
            transform = ex -> public_weave(ex, [Aspect(pointcut, noop)])
        )
        @test result.original.value == expected
        @test result.transformed.exception === nothing
    end
end

@testset "Update assignment re-reads variable keyword indices" begin
    init = quote
        events = Any[]
        struct KeywordCells end
        Base.getindex(::KeywordCells, i...; k = 0) = (push!(events, (:get, i, k)); 1)
        Base.setindex!(::KeywordCells, v, i...; k = 0) =
            (push!(events, (:set, v, i, k)); v)
        Base.firstindex(::KeywordCells) = 100
        Base.firstindex(::KeywordCells, d) = 100 + d
        A = KeywordCells()
    end
    cases = [
        :(A[i, k=x] += (x = 5; i = 9; 1)),
        :(A[k=x] += (x = 5; 1)),
        :(A[k=x, i] += (x = 5; i = 9; 1)),
        :(A[i, k=(x; x)] += (x = 5; i = 9; 1)),
        :(A[i, k=begin] += (i = 9; 1)),
        :(A[i, k=x] = (x = 5; i = 9; 1))
    ]
    for layout in (:typed, :mutable), expression in cases
        noop =
            layout == :typed ? @AdviceBeforeWithArgs(:typed, jp -> :((a...) -> nothing)) :
            @AdviceBeforeWithArgs(:mutable, jp -> :((a...) -> nothing))
        body = quote
            function caller()
                x = 1
                i = 1
                $expression
                (x, i)
            end
            caller()
        end
        result = compare_fixture(
            (; init, body, observe = :(copy(events)));
            transform = ex -> public_weave(
                ex,
                [
                    Aspect(
                        @PointcutAssignment(nothing) | @PointcutUpdateAssignment(nothing),
                        noop
                    )
                ]
            )
        )
        @test result.transformed.exception === nothing
        @test result.transformed.input_unchanged
    end
end

@testset "`begin` after a splat reads the axes of its dimension" begin
    init = quote
        events = Any[]
        struct AxisCells end
        Base.getindex(::AxisCells, i...; k = 0) = (push!(events, (:get, i, k)); 1)
        Base.firstindex(::AxisCells) = (push!(events, :firstindex); 100)
        Base.firstindex(::AxisCells, d) = (push!(events, :firstindex); 100 + d)
        Base.lastindex(::AxisCells, d) = (push!(events, :lastindex); 200 + d)
        Base.axes(::AxisCells, d) = (push!(events, :axes); (300+d):(400+d))
        struct FirstOnly end
        Base.getindex(::FirstOnly, i...) = i
        Base.firstindex(::FirstOnly, d) = 100 + d
        A = AxisCells()
        F = FirstOnly()
        x = (1,)
    end
    cases = [
        :(A[x..., begin]),
        :(A[x..., end]),
        :(A[x..., begin, end]),
        :(A[x..., 1, begin]),
        :(A[x..., k=begin]),
        :(A[x..., (begin,)...]),
        :(A[(begin,)...]),
        :(A[begin, x...]),
        :(A[(begin,)..., begin]),
        :(A[x..., (begin:end)[1]]),
        :(F[x..., begin]),
        :(F[begin, 1])
    ]
    for layout in (:typed, :mutable), expression in cases
        noop =
            layout == :typed ? @AdviceBeforeWithArgs(:typed, jp -> :((a...) -> nothing)) :
            @AdviceBeforeWithArgs(:mutable, jp -> :((a...) -> nothing))
        result = compare_fixture(
            (; init, body = Expr(:block, expression), observe = :(copy(events)));
            transform = ex -> public_weave(ex, [Aspect(@PointcutXPath("//ref"), noop)])
        )
        @test result.transformed.input_unchanged
    end
end

@testset "Splat lengths before `begin`/`end` follow Julia's order" begin
    init = quote
        events = Any[]
        struct Indices
            tag::Symbol
        end
        Base.IteratorSize(::Type{Indices}) = Base.SizeUnknown()
        Base.length(x::Indices) = (
            push!(events, x.tag);
            x.tag == :error ? error("length") :
            x.tag == :argument ? throw(ArgumentError("length")) : 1
        )
        Base.iterate(::Indices) = (1, nothing)
        Base.iterate(::Indices, ::Nothing) = nothing
        a = fill(7, 2, 2, 2)
        b = fill(7, 2, 2, 2, 2)
        fs = fill(identity, 2, 2, 2)
        l, r, m = Indices(:left), Indices(:right), Indices(:middle)
        e, g = Indices(:error), Indices(:argument)
    end
    cases = [
        (:(a[l..., r..., end]), @PointcutXPath("//ref")),
        (:(b[l..., r..., m..., end]), @PointcutXPath("//ref")),
        (:(a[l..., r..., begin]), @PointcutXPath("//ref")),
        (:(b[l..., end, r..., end]), @PointcutXPath("//ref")),
        (:(b[l..., 1, r..., end]), @PointcutXPath("//ref")),
        (:(a[l..., r..., (end-1):end]), @PointcutXPath("//ref")),
        (:(a[l..., e..., end]), @PointcutXPath("//ref")),
        (:(a[e..., g..., end]), @PointcutXPath("//ref")),
        (:(a[l..., r..., end] = 1), @PointcutAssignment(nothing)),
        (:(b[l..., 1, r..., begin] = 1), @PointcutAssignment(nothing)),
        (:(a[e..., g..., end] = 1), @PointcutAssignment(nothing)),
        (:(a[l..., r..., end] += 1), @PointcutUpdateAssignment(nothing)),
        (:(a[e..., g..., end] += 1), @PointcutUpdateAssignment(nothing)),
        (:(fs[l..., r..., end](2)), @PointcutCallFunction(:fs)),
        (:(fs[e..., g..., end](2)), @PointcutCallFunction(:fs))
    ]
    for layout in (:typed, :mutable), (expression, pointcut) in cases
        noop =
            layout == :typed ? @AdviceBeforeWithArgs(:typed, jp -> :((a...) -> nothing)) :
            @AdviceBeforeWithArgs(:mutable, jp -> :((a...) -> nothing))
        result = compare_fixture(
            (;
                init,
                body = Expr(:block, expression),
                observe = :((events = copy(events), a = copy(a), b = copy(b)))
            );
            transform = ex ->
                public_weave(ex, [Aspect(pointcut, noop)]; call_scope = :complete)
        )
        @test result.transformed.input_unchanged
    end
end

@testset "Zero-index reads are selected only by index_count = 0" begin
    W = AspectWeaver.Weaving
    E = AspectWeaver.Weaving.EzXML
    zero = PC(:reference_array; index_count = 0)
    zero_r = PC(:reference_array; pattern = :r, index_count = 0)
    # The factory: index_count is a reference_array keyword that only accepts 0.
    @test zero_r isa W.PointcutSelector
    @test zero_r.parameter === 0
    @test isequal(
        PC(:reference_array; pattern = :r, index_count = nothing),
        PC(:reference_array; pattern = :r)
    )
    for bad in (1, -1, true, 0.0, :zero)
        @test_throws ArgumentError PC(:reference_array; index_count = bad)
    end
    for kind in (:reference, :reference_struct, :assignment_array)
        @test_throws ArgumentError PC(kind; index_count = 0)
    end
    @test W.to_xpath(PC(:reference_array)) == "//ref[true()][@ref='%[]']"
    @test W.to_xpath(zero_r) == "//zeroref[@name='r'][@ref='%[]']"
    # The DSL keeps the existing text and round-trips the keyword.
    @test repr(PC(:reference_array; pattern = :r)) ==
          "PC(:reference_array; pattern=:r, file=\"\", line=0)"
    @test repr(zero_r) ==
          "PC(:reference_array; pattern=:r, index_count=0, file=\"\", line=0)"
    @test isequal(parse_pointcut(repr(zero_r)), zero_r)
    # Every part of a pointcut can ask for an index with zero-index reads.
    for pc in
        (zero, zero | PC(:reference), PC(:reference) & zero, Except(PC(:reference), zero))
        @test W.reads_zero_index(pc)
    end
    @test W.reads_zero_index(PC(:call_function) & Within(zero))
    @test !W.reads_zero_index(PC(:reference) & Within(PC(:reference_array)))

    code = quote
        r = Ref(1)
        v = fill(2)
        arr = [10, 20]
        getr() = r
        nested = Ref(Ref(7))
        a = r[] + v[]
        b = Int[]
        c = arr[1]
        d = getr()[]
        e = Vector{Int}[]
        r[] = 5
        r[] += 1
        k = nested[][]
        (a, b, c, d, e, k, r[])
    end
    xml(st; zero_reads = false) = W.structure_index(st; zero_index_reads = zero_reads)
    names(index, pc) = [n.name for (_, n) in W.selected_occurrences(index, pc)]
    positions(index, pc) = first.(W.selected_occurrences(index, pc))
    walk(st, pcs...) = begin
        plan = W.WalkPlan()
        all(pc -> W.plan_pointcut!(plan, pc), pcs) || return nothing
        W.structure_index(st; plan)
    end
    # Without index_count = 0, the index has no zero-index read.
    @test isempty(E.findall("//zeroref", xml(code).doc))
    @test length(E.findall("//zeroref", xml(code; zero_reads = true).doc)) == 7
    @test names(xml(code; zero_reads = true), zero) == [:r, :v, :Int, nothing, :nested, :r]
    @test names(xml(code; zero_reads = true), zero_r) == [:r, :r]
    @test positions(walk(code, zero), zero) == positions(xml(code; zero_reads = true), zero)
    @test positions(walk(code, zero_r), zero_r) ==
          positions(xml(code; zero_reads = true), zero_r)
    @test isempty(W.selected_occurrences(xml(code), zero))
    # Existing selections are the same in every index, whatever else it selects.
    for pc in (
        PC(:reference),
        PC(:reference_array),
        PC(:reference_struct),
        PC(:reference; pattern = :r),
        PC(:call_function),
        PC(:assignment_array),
        PC(:xpath; xpath = "//ref"),
        PC(:xpath; xpath = "//ref | //call")
    )
        expected = positions(xml(code), pc)
        @test positions(xml(code; zero_reads = true), pc) == expected
        plan = W.WalkPlan()
        if W.plan_pointcut!(plan, pc)
            @test positions(walk(code, pc), pc) == expected
            @test positions(walk(code, pc, zero), pc) == expected
        end
    end
    # Occurrence ids of the other occurrences do not move.
    plain = xml(code)
    with_zero = xml(code; zero_reads = true)
    @test [
        n["_ajid"] for n in E.findall("//*[@_ajid][not(self::zeroref)]", with_zero.doc)
    ] == [n["_ajid"] for n in E.findall("//*[@_ajid]", plain.doc)]
    # Within and a zero-index read: the call `getr()` is inside `getr()[]`.
    inside = PC(:call_function; pattern = :getr) & Within(zero)
    @test length(W.selected_occurrences(xml(code; zero_reads = true), inside)) == 1
    @test positions(walk(code, inside), inside) ==
          positions(xml(code; zero_reads = true), inside)

    # Weaving keeps the values; only the zero-index reads run the advice.
    body = quote
        events = Any[]
        $(code)
    end
    native = Core.eval(Module(gensym(:Native)), body)
    before = @AdviceBefore(jp -> :(() -> push!(events, :zero)))
    reference = @AdviceBefore(jp -> :(() -> push!(events, :reference)))
    returned = @AdviceAfterReturning(jp -> :(value -> push!(events, value)))
    after = @AdviceAfter(jp -> :(() -> push!(events, :after)))
    around = @AdviceAround(jp -> :(proceed -> (push!(events, :around); proceed())))
    run(aspects) = begin
        scope = Module(gensym(:Woven))
        value = Core.eval(scope, public_weave(body, aspects))
        (value, Core.eval(scope, :events))
    end
    value, events = run([Aspect(zero_r, before)])
    @test isequal(value, native)
    @test events == [:zero, :zero]
    value, events = run([Aspect(zero_r, returned)])
    @test isequal(value, native)
    @test events == [1, 6]
    value, events = run([Aspect(zero_r, after)])
    @test isequal(value, native)
    @test events == [:after, :after]
    # Around rejects a zero-index read as it rejects an indexed read.
    @test_throws ArgumentError run([Aspect(zero_r, around)])
    @test_throws ArgumentError run([Aspect(PC(:reference_array; pattern = :arr), around)])
    # `Int[]` is read as `getindex(Int)`, as Julia lowers it.
    value, events =
        run([Aspect(PC(:reference_array; pattern = :Int, index_count = 0), returned)])
    @test isequal(value, native)
    @test length(events) == 1 && events[1] == Int[] && events[1] isa Vector{Int}
    # Another aspect selects as without the zero-index pointcut, on either route.
    _, alone = run([Aspect(PC(:reference), reference)])
    _, both = run([Aspect(PC(:reference), reference), Aspect(zero_r, before)])
    @test count(==(:reference), both) == length(alone)
    @test count(==(:zero), both) == 2
    _, xml_both =
        run([Aspect(PC(:xpath; xpath = "//ref"), reference), Aspect(zero_r, before)])
    @test count(==(:reference), xml_both) == length(alone)
    @test count(==(:zero), xml_both) == 2
    # WithArgs passes the empty index list, as for `r[] = value`.
    value, events = run([
        Aspect(
            zero_r,
            @AdviceBeforeWithArgs(:mutable, jp -> :((a...) -> push!(events, a)))
        )
    ])
    @test isequal(value, native)
    @test length(events) == 2

    # Inspection, explanation and preview use an index with zero-index reads for a
    # selector that asks for them; other occurrence ids are the same.
    context = prepare_inspection_context(body)
    ids(result) = [o.id for o in result.occurrences]
    calls = ids(select_joinpoints(context, PC(:call_function)))
    selected = select_joinpoints(context, zero_r)
    @test length(selected.occurrences) == 2
    @test all(o -> o.kind == :zeroref, selected.occurrences)
    @test ids(select_joinpoints(context, PC(:call_function))) == calls
    @test ids(select_joinpoints(context, PC(:call_function) | zero_r))[1:length(calls)] ==
          calls
    @test length(select_joinpoints(body, zero_r).occurrences) == 2
    @test isempty(
        select_joinpoints(context, PC(:reference_array; pattern = :r)).occurrences
    )
    support = inspect_support(body, [PC(:call_function), zero_r])
    @test ids(support.selections[1].result) == calls
    @test ids(support.selections[2].result) == ids(selected)
    explained = explain_selection(context, zero_r)
    @test explained.selected_count == 2
    @test [o.id for o in explained.occurrences if o.selected] == ids(selected)
    plain_count = explain_selection(context, PC(:reference)).occurrence_count
    # The 7 reads of `code` and `Any[]`.
    @test explained.occurrence_count == plain_count + 8
    count_check(o) = only(c for c in o.explanation.checks if c.check == "index_count")
    for o in explained.occurrences
        o.selected && @test count_check(o).status == "passed"
    end
    @test count(
        o ->
            !isnothing(o.explanation.checks) && any(
                c -> c.check == "index_count" && c.status == "failed",
                o.explanation.checks
            ),
        explained.occurrences
    ) > 0
    indexed = [o for o in explained.occurrences if o.id <= plain_count]
    @test !any(o -> o.selected, indexed)
    for (pc, selected_count) in ((zero_r, 2), (PC(:reference_array; pattern = :r), 0))
        preview = preview_weave(context, [Aspect(pc, before)])
        direct = preview_weave(body, [Aspect(pc, before)])
        @test [ids(s) for s in preview.selections] == [ids(s) for s in direct.selections]
        @test length(only(preview.selections).occurrences) == selected_count
        scope = Module(gensym(:Preview))
        @test isequal(Core.eval(scope, preview.after), native)
        @test Core.eval(scope, :events) == fill(:zero, selected_count)
    end
end

@testset "Property destructuring and slurping targets are assignments" begin
    W = AspectWeaver.Weaving
    E = AspectWeaver.Weaving.EzXML
    code = quote
        (; a, b) = p
        (x, rest...) = q
        (front..., z) = q
        (y, (; c)) = r
        (u, (v, w)...) = q
        (k, o.f...) = q
        (m, arr[1]...) = q
        (_, _...) = q
        (n, f().g...) = q
        (s, t) = q
    end
    # An index step compares by its index expressions.
    steps(refs) = [r isa W.IndexReferer ? r.refexpr : r for r in refs]
    occurrences(index, pc) =
        [(n.name, steps(n.referers)) for (_, n) in W.selected_occurrences(index, pc)]
    walk(st, pc) = begin
        plan = W.WalkPlan()
        W.plan_pointcut!(plan, pc) || return nothing
        W.structure_index(st; plan)
    end
    index = W.structure_index(code)
    P, R, T = W.PropertyReferer, W.RestReferer, W.TupleReferer
    @test occurrences(index, PC(:assignment)) == [
        (:a, [P(:a)]),
        (:b, [P(:b)]),
        (:x, [T(1)]),
        (:rest, [R(2)]),
        (:front, [R(1)]),
        (:z, [T(2)]),
        (:y, [T(1)]),
        (:c, [P(:c), T(2)]),
        (:u, [T(1)]),
        (:v, [T(1), R(2)]),
        (:w, [T(2), R(2)]),
        (:k, [T(1)]),
        (:o, [W.FieldReferer(QuoteNode(:f)), R(2)]),
        (:m, [T(1)]),
        (:arr, [[1], R(2)]),
        (:n, [T(1)]),
        (:s, [T(1)]),
        (:t, [T(2)])
    ]
    refs = [(n["name"], n["ref"]) for n in E.findall("//assign", index.doc)]
    @test refs == [
        ("a", "(;%)"),
        ("b", "(;%)"),
        ("x", "(%,)"),
        ("rest", "(,...%)"),
        ("front", "(...%,)"),
        ("z", "(,%)"),
        ("y", "(%,)"),
        ("c", "(,(;%))"),
        ("u", "(%,)"),
        ("v", "(,...(%,))"),
        ("w", "(,...(,%))"),
        ("k", "(%,)"),
        ("o", "(,...%.f)"),
        ("m", "(%,)"),
        ("arr", "(,...%[])"),
        ("n", "(%,)"),
        ("s", "(%,)"),
        ("t", "(,%)")
    ]
    # A property or slurped target is not an array or field assignment of its own.
    @test [n for (n, _) in occurrences(index, PC(:assignment_struct))] == [:o]
    @test isempty(occurrences(index, PC(:assignment_array)))
    # Walk selection agrees with the XML index.
    for pc in (
        PC(:assignment),
        PC(:assignment; pattern = :a),
        PC(:assignment; pattern = :rest),
        PC(:assignment; pattern = :front),
        PC(:assignment; pattern = :c),
        PC(:assignment; pattern = :w),
        PC(:assignment; pattern = :o),
        PC(:assignment; pattern = :arr),
        PC(:assignment_struct),
        PC(:assignment_array; pattern = :arr)
    )
        @test occurrences(walk(code, pc), pc) == occurrences(index, pc)
    end
    @test length(occurrences(index, PC(:assignment; pattern = :rest))) == 1
    # A type assertion annotates its own target only.
    typed = W.structure_index(:(function typed()
        (; a::Int, b) = p
        (x, rest::Tuple...) = q
    end))
    @test [
        (n["name"], haskey(n, "type") ? n["type"] : nothing) for
        n in E.findall("//assign", typed.doc)
    ] == [("a", "s:Int"), ("b", nothing), ("x", nothing), ("rest", "s:Tuple")]
    typed_code = :(function typed()
        (; a::Int, b) = p
        (x, rest::Tuple...) = q
    end)
    for (pc, selected) in
        ((PC(:assignment; type = :Int), [:a]), (PC(:assignment; type = :Tuple), [:rest]))
        @test first.(occurrences(typed, pc)) == selected
        @test occurrences(walk(typed_code, pc), pc) == occurrences(typed, pc)
    end

    # Native and woven agree, and WithArgs evaluates the RHS once, before the Advice.
    # Each case gives the expected value as an expression of the fixture's module.
    init = quote
        events = Any[]
        t(tag, v) = (push!(events, tag); v)
        struct Logged end
        Base.getproperty(::Logged, s::Symbol) =
            (push!(events, (:get, s)); s === :a ? 1 : 2)
        struct Steps
            n::Int
        end
        Base.iterate(s::Steps, i = 1) =
            (push!(events, (:iterate, i)); i > s.n ? nothing : (10i, i + 1))
        Base.IteratorSize(::Type{Steps}) = Base.SizeUnknown()
        mutable struct Slot
            f
        end
        slot = Slot(0)
        arr = Any[0, 0]
    end
    cases = [
        (
            :a,
            quote
                (; a, b) = t(:rhs, Logged())
                (a, b)
            end,
            [(type = :property, value = :a)],
            :(Logged())
        ),
        (
            :b,
            quote
                (; a, b) = t(:rhs, Logged())
                (a, b)
            end,
            [(type = :property, value = :b)],
            :(Logged())
        ),
        (
            :rest,
            quote
                (x, rest...) = t(:rhs, (1, 2, 3))
                (x, rest)
            end,
            [(type = :rest, value = 2)],
            (1, 2, 3)
        ),
        (
            :front,
            quote
                (front..., z) = t(:rhs, (1, 2, 3))
                (front, z)
            end,
            [(type = :rest, value = 1)],
            (1, 2, 3)
        ),
        (
            :rest,
            quote
                (x, rest...) = t(:rhs, Steps(3))
                (x, collect(rest)) # a lazy rest has the fixture module's type
            end,
            [(type = :rest, value = 2)],
            :(Steps(3))
        ),
        (
            :c,
            quote
                (y, (; c)) = t(:rhs, (1, Logged()))
                (y, c)
            end,
            [(type = :property, value = :c), (type = :tuple, value = 2)],
            :((1, Logged()))
        ),
        (
            :w,
            quote
                (u, (v, w)...) = t(:rhs, (1, 2, 3))
                (u, v, w)
            end,
            [(type = :tuple, value = 2), (type = :rest, value = 2)],
            (1, 2, 3)
        ),
        (
            :slot,
            quote
                (k, slot.f...) = t(:rhs, (1, 2, 3))
                (k, slot.f)
            end,
            [(type = :field, value = :f), (type = :rest, value = 2)],
            (1, 2, 3)
        ),
        (
            :arr,
            quote
                (m, arr[t(:i, 1)]...) = t(:rhs, (1, 2, 3))
                (m, arr)
            end,
            [(type = :index, value = nothing), (type = :rest, value = 2)],
            (1, 2, 3)
        ),
        (
            :a,
            quote
                function typed_properties()
                    (; a::Int, b) = t(:rhs, Logged())
                    (a, b)
                end
                typed_properties()
            end,
            [(type = :property, value = :a)],
            :(Logged())
        ),
        (
            :rest,
            quote
                function typed_rest()
                    (x, rest::Tuple...) = t(:rhs, (1, 2, 3))
                    (x, rest)
                end
                typed_rest()
            end,
            [(type = :rest, value = 2)],
            (1, 2, 3)
        )
    ]
    record = @AdviceBeforeWithArgs(
        :mutable,
        jp -> :((refs, value) -> push!(events, (:advice, refs, value)))
    )
    typed_record = @AdviceBeforeWithArgs(
        :typed,
        jp -> :((refs, value) -> push!(events, (:advice, refs, value)))
    )
    note(tag) = jp -> :(() -> push!(events, $(QuoteNode(tag))))
    plain = (
        @AdviceBefore(note(:before)),
        @AdviceAfter(note(:after)),
        @AdviceAfterReturning(jp -> :(v -> push!(events, :returning)))
    )
    marks = (:before, :after, :returning)
    advice_entry(e) = e isa Tuple && first(e) === :advice
    woven(name, advice) =
        ex -> public_weave(ex, [Aspect(PC(:assignment; pattern = name), advice)])
    for (name, body, expected, value) in cases
        fixture = (; init, body, observe = :(copy(events)))
        native = run_fixture(fixture)
        @test native.exception === nothing
        for advice in plain
            result = run_fixture(fixture; transform = woven(name, advice))
            @test result.exception === nothing
            @test isequal(result.value, native.value)
            @test filter(e -> !(e in marks), result.observation) == native.observation
            @test count(e -> e in marks, result.observation) == 1
        end
        for (advice, form) in ((record, Vector), (typed_record, Tuple))
            result = run_fixture(fixture; transform = woven(name, advice))
            @test result.exception === nothing
            @test isequal(result.value, native.value)
            observation = result.observation
            # The RHS once, then the Advice, then Julia's own destructuring.
            @test filter(!advice_entry, observation) == native.observation
            @test count(advice_entry, observation) == 1
            at = findfirst(advice_entry, observation)
            @test observation[at-1] === :rhs
            _, refs, seen = observation[at]
            @test refs isa form
            @test collect(refs) == expected
            @test isequal(seen, Core.eval(result.scope, value))
        end
    end
    # Julia's errors keep their type and time.
    failing = (;
        init,
        body = quote
            (; a, missing_field) = t(:rhs, (a = 1,))
        end,
        observe = :(copy(events))
    )
    noop = (
        @AdviceBeforeWithArgs(:mutable, jp -> :((refs, value) -> nothing)),
        @AdviceBefore(jp -> :(() -> nothing))
    )
    for advice in noop
        compare_fixture(failing; transform = woven(:a, advice))
    end
end

@testset "Assertions in reference chains preserve native evaluation" begin
    init = quote
        events = Symbol[]
        a = [7, 8]
        chain = [[7, 8]]
        mutable struct Holder
            value::Vector{Int}
        end
        obj = Holder(a)
        expected(T) = (push!(events, :type); T)
        index() = (push!(events, :index); 1)
        rhs() = (push!(events, :rhs); 3)
    end
    reads = [
        :((a::expected(Vector{Int}))[index()]),
        :((a::expected(Int))[index()]),
        :((obj::expected(Holder)).value),
        :((obj::expected(Int)).value),
        :((chain[index()]::expected(Vector{Int}))[index()]),
        :((chain[index()]::expected(Int))[index()]),
        :(((obj::expected(Holder)).value::expected(Vector{Int}))[index()])
    ]
    targets = [
        :((a::expected(Vector{Int}))[index()]),
        :((a::expected(Int))[index()]),
        :((chain[index()]::expected(Vector{Int}))[end]),
        :((chain[index()]::expected(Int))[end]),
        :((a::expected(Vector{Int}))[(index(),)...]),
        :((a::expected(Int))[(index(),)...])
    ]
    for advice in (
        @AdviceBeforeWithArgs(:typed, _ -> :((args...) -> nothing)),
        @AdviceBeforeWithArgs(:mutable, _ -> :((args...) -> nothing))
    )
        for expression in reads
            compare_fixture(
                (; init, body = expression, observe = :(copy(events)));
                transform = ex -> public_weave(ex, [Aspect(PC(:reference), advice)])
            )
        end
        for target in targets,
            (head, kind) in ((:(=), :assignment), (:(+=), :update_assignment))

            compare_fixture(
                (;
                    init,
                    body = Expr(head, target, :(rhs())),
                    observe = :((copy(events), copy(a), deepcopy(chain)))
                );
                transform = ex -> public_weave(ex, [Aspect(PC(kind), advice)])
            )
        end
    end
end

@testset "Typed reference assignment checks the old value before the RHS" begin
    init = quote
        events = Symbol[]
        a = Any[7]
        object() = (push!(events, :object); a)
        index() = (push!(events, :index); 1)
        expected(T) = (push!(events, :type); T)
        rhs() = (push!(events, :rhs); 1.5)
    end
    for target in (:(a[1]), :(object()[index()]), :(object()[(index(),)...])),
        type in (:Int, :Float64),
        advice in (
            @AdviceBeforeWithArgs(:typed, _ -> :((args...) -> nothing)),
            @AdviceBeforeWithArgs(:mutable, _ -> :((args...) -> nothing))
        )

        body = Expr(:(=), Expr(:(::), target, :(expected($type))), :(rhs()))
        compare_fixture(
            (; init, body, observe = :((copy(a), copy(events))));
            transform = ex -> public_weave(ex, [Aspect(PC(:assignment), advice)])
        )
    end
end

@testset "Indexed callee and parent call Advice share one evaluation" begin
    source = quote
        events = Symbol[]
        refs_seen = Any[]
        target(x) = (push!(events, :target); x + 1)
        fs = [target]
        index() = (push!(events, :index); 1)
        argument() = (push!(events, :argument); 2)
        result = fs[index()](argument())
        (result, events, refs_seen)
    end
    parents = (
        @AdviceAround(_ -> :(p -> (push!(events, :parent); p()))),
        @AdviceBeforeWithArgs(
            :typed,
            _ -> :((refs, info) -> (push!(events, :parent); push!(refs_seen, refs)))
        ),
        @AdviceBeforeWithArgs(
            :mutable,
            _ -> :((refs, info) ->
                    (push!(events, :parent); push!(refs_seen, copy(refs))))
        )
    )
    child = Aspect(
        PC(:reference_array; pattern = :fs),
        @AdviceBefore(_ -> :(() -> push!(events, :reference)))
    )
    for (i, advice) in enumerate(parents), reversed in (false, true)
        parent = Aspect(PC(:call_function; pattern = :fs), advice)
        aspects = reversed ? [child, parent] : [parent, child]
        result, events, refs =
            Core.eval(Module(), weave(source, aspects; call_scope = :complete))
        @test result == 3
        @test events == [:reference, :index, :argument, :parent, :target]
        i == 1 || @test only(only(refs)) == (type = :index, value = 1)
    end
end

@testset "Reference metadata survives Advice inside nested callee syntax" begin
    for form in (:simple, :nested, :asserted, :splatted, :pipe),
        layout in (:plain, :typed, :mutable)

        target =
            form === :nested ? :(boxes[index()].slots[index()]) :
            form === :asserted ? :((fs[index()]::Function)) :
            form === :splatted ? :(fs[(index(),)...]) : :(fs[index()])
        expression =
            form === :pipe ? :(argument() |> $target) : Expr(:call, target, :(argument()))
        source = quote
            events = Symbol[]
            refs_seen = Any[]
            children = Any[]
            target(x) = (push!(events, :target); x + 1)
            fs = [target]
            boxes = [(slots = fs,)]
            index() = (push!(events, :index); 1)
            argument() = (push!(events, :argument); 2)
            result = $expression
            (result, events, refs_seen, children)
        end
        name = form === :nested ? :boxes : :fs
        child_advice =
            layout === :plain ? @AdviceBefore(_ -> :(() -> push!(events, :reference))) :
            layout === :typed ?
            @AdviceBeforeWithArgs(:typed, _ -> :(refs -> push!(children, refs))) :
            @AdviceBeforeWithArgs(:mutable, _ -> :(refs -> push!(children, copy(refs))))
        parent = Aspect(
            PC(:call_function; pattern = name),
            @AdviceBeforeWithArgs(:typed, _ -> :((refs, info) -> push!(refs_seen, refs)))
        )
        child = Aspect(PC(:reference; pattern = name), child_advice)
        result, events, refs, children =
            Core.eval(Module(), weave(source, [parent, child]; call_scope = :complete))
        @test result == 3
        @test count(==(:index), events) == (form === :nested ? 2 : 1)
        @test count(==(:argument), events) == 1
        index_value = form === :splatted ? (1,) : 1
        expected =
            form === :nested ?
            (
                (type = :index, value = 1),
                (type = :field, value = :slots),
                (type = :index, value = 1)
            ) : ((type = :index, value = index_value),)
        @test only(refs) == expected
        if layout !== :plain
            @test Tuple(last(children)) == expected
        end
    end
    source = :(
        begin
            target(x) = x + 1
            fs = [target]
            seen = Any[]
            result = fs[1](2)
            (result, seen)
        end
    )
    parent = Aspect(
        PC(:call_function; pattern = :fs),
        @AdviceBeforeWithArgs(:typed, _ -> :((refs, info) -> push!(seen, refs)))
    )
    child = Aspect(
        PC(:reference_array; pattern = :fs),
        @AdviceRewrite((jp, ex) -> :(
            begin
                target
            end
        ))
    )
    @test Core.eval(Module(), weave(source, [parent, child]; call_scope = :complete)) ==
          (3, [()])
end

@testset "Quoted index interpolation retains its bound object" begin
    W = AspectWeaver.Weaving
    for bound in (:begin, :end),
        op in (:read, :write, :update, :call),
        layout in (:typed, :mutable)

        index = Expr(:quote, Expr(:$, bound))
        ref = Expr(:ref, :A, index)
        expression =
            op == :read ? ref :
            op == :call ? Expr(:call, ref, 2) : Expr(op == :write ? :(=) : :(+=), ref, 99)
        init =
            op == :call ? :(A = [x -> x + 10, x -> x + 20, x -> x + 30]) :
            :(A = [10, 20, 30])
        body = Expr(
            :block,
            init,
            Expr(:(=), bound, bound == :end ? 1 : 3),
            Expr(:(=), :result, expression),
            op == :call ? :result : :((result, A))
        )
        pc =
            op == :read ? PC(:reference; pattern = :A) :
            op == :call ? PC(:call_function; pattern = :A) :
            op == :write ? PC(:assignment; pattern = :A) : @PointcutUpdateAssignment(:A)
        advice =
            layout == :typed ? @AdviceBeforeWithArgs(:typed, _ -> :((a...) -> nothing)) :
            @AdviceBeforeWithArgs(:mutable, _ -> :((a...) -> nothing))
        native = Core.eval(Module(gensym(:BoundNative)), body)
        woven = Core.eval(
            Module(gensym(:BoundWoven)),
            weave(body, [Aspect(pc, advice)]; call_scope = :complete)
        )
        @test woven == native
    end
    for expression in (
        Expr(:quote, :end),
        Expr(:inert, Expr(:$, :end)),
        Expr(:quote, Expr(:quote, Expr(:$, :end)))
    )
        @test !W.resolves_bound(expression, (:begin, :end))
        @test W.lower_index_bounds(expression, :obj, 1, false) == expression
    end
    nested = Expr(:quote, Expr(:quote, Expr(:$, Expr(:$, :end))))
    @test W.resolves_bound(nested, (:end,))
    @test W.lower_index_bounds(nested, :obj, 1, false) == Expr(
        :quote,
        Expr(:quote, Expr(:$, Expr(:$, Expr(:call, GlobalRef(Base, :lastindex), :obj))))
    )
    inner = Expr(:quote, Expr(:$, :(B[end])))
    @test !W.resolves_bound(inner, (:end,))
    @test W.lower_index_bounds(inner, :obj, 1, false) == inner
    outer = Expr(:quote, Expr(:$, Expr(:ref, :end, 1)))
    @test W.resolves_bound(outer, (:end,))
end

@testset "Property assignment annotations belong to each occurrence" begin
    W = AspectWeaver.Weaving
    for source in (
        :((; x::Int, x) = obj),
        :((a, (; x::Int, x)) = obj),
        :((; x, x::Int) = obj),
        :((; x::Int, x::Float64, x) = obj)
    )
        allx = PC(:assignment; pattern = :x)
        typed = PC(:assignment; pattern = :x, type = :Int)
        plan = W.WalkPlan()
        @test W.plan_pointcut!(plan, allx)
        @test W.plan_pointcut!(plan, typed)
        xml, walk = W.structure_index(source), W.structure_index(source; plan)
        for pc in (allx, typed, PC(:assignment; pattern = :x, type = :Float64))
            left = W.selected_occurrences(xml, pc)
            right = W.selected_occurrences(walk, pc)
            @test first.(left) == first.(right)
            @test [node.annotation for (_, node) in left] == [node.annotation for (_, node) in right]
        end
        @test length(W.selected_occurrences(xml, typed)) == 1
        @test length(W.selected_occurrences(xml, allx)) ==
              (occursin("Float64", string(source)) ? 3 : 2)
    end
end
