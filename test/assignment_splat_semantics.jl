@testset "Assignment splats preserve native evaluation and access counts" begin
    for layout in (:mutable, :typed),
        update in (false, true),
        nested in (false, true),
        fail in (:none, :positions, :later, :rhs, :length, :iterate1, :iterate2)

        init=quote
            events=Any[]
            failat=$(QuoteNode(fail))
            problem=ErrorException("splat")
            step(k) = (push!(events, k); failat==k && throw(problem); nothing)
            a=zeros(Int, 2, 2)
            chain=[a]
            iterations=Ref(0)
            struct Indices end
            Base.length(::Indices) = (step(:length); 1)
            Base.iterate(::Indices) = begin
                iterations[]+=1
                step(iterations[]==1 ? :iterate1 : :iterate2)
                (iterations[]==1 ? 1 : 2, nothing)
            end
            Base.iterate(::Indices, ::Nothing) = nothing
            positions() = (step(:positions); Indices())
            later(x) = (step(:later); x)
            rhs() = (step(:rhs); 3)
        end
        target=nested ? :(chain[1]) : :a
        # end after a splat must use length of the original iterator at the
        # native point; later() exposes the order relative to RHS/iteration.
        lhs=Expr(:ref, target, Expr(:(...), :(positions())), Expr(:call, :later, :end))
        body=Expr(update ? :(+=) : :(=), lhs, :(rhs()))
        fixture=(; init, body = Expr(:block, body), observe = :((copy(a), copy(events))))
        noop=AspectWeaver.Advices(
            before = AspectWeaver.Weaving.AdviceWithArgs(jp->:((args...)->nothing), layout)
        )
        result=compare_fixture(
            fixture;
            transform = ex->public_weave(ex, [Aspect(@PointcutXPath("//assign"), noop)])
        )
        if !isnothing(result.transformed.exception)
            @test result.transformed.exception===Core.eval(
                result.transformed.scope,
                :problem
            )
        end
    end
    # A splatted LHS reads a simple root again after RHS, including rebinding.
    for layout in (:mutable, :typed), update in (false, true)
        fixture=(
            init = :(events=Any[]),
            body = quote
                function caller()
                    a=fill(2, 2, 2)
                    other=zeros(Int, 2, 2)
                    old=a
                    $(
                        update ? :(a[(1,)..., end]+=(a=other; 3)) :
                        :(a[(1,)..., end]=(a=other; 3))
                    )
                    (old, other)
                end
                caller()
            end,
            observe = :(copy(events))
        )
        noop=AspectWeaver.Advices(
            before = AspectWeaver.Weaving.AdviceWithArgs(jp->:((args...)->nothing), layout)
        )
        compare_fixture(
            fixture;
            transform = ex->public_weave(ex, [Aspect(@PointcutAssignmentArray(:a), noop)])
        )
    end
    for layout in (:mutable, :typed)
        fixture=(
            init = quote
                events=Any[]
                struct Value
                    v::Int
                end
                a=fill(Value(2), 2, 2)
                old=a
                other=fill(Value(0), 2, 2)
                Base.:+(x::Value, y::Value) = begin
                    push!(events, :op)
                    global a=other
                    Value(x.v+y.v)
                end
            end,
            body = quote
                a[(1,)..., end]+=Value(3)
                (getfield.(old, :v), getfield.(other, :v))
            end,
            observe = :(copy(events))
        )
        noop=AspectWeaver.Advices(
            before = AspectWeaver.Weaving.AdviceWithArgs(jp->:((args...)->nothing), layout)
        )
        result=compare_fixture(
            fixture;
            transform = ex->public_weave(ex, [Aspect(@PointcutAssignmentArray(:a), noop)])
        )
        @test result.transformed.observation==[:op]
    end
end

@testset "Splatted assignment keeps keyword indices" begin
    init = quote
        events = Any[]
        t(tag, v) = (push!(events, tag); v)
        struct KeyedStore end
        Base.getindex(::KeyedStore, i...; k = 0, kw...) =
            (push!(events, (:get, i, k, (; kw...))); 10)
        Base.setindex!(::KeyedStore, v, i...; k = 0, kw...) =
            (push!(events, (:set, v, i, k, (; kw...))); v)
        Base.firstindex(::KeyedStore, d) = 100 + d
        Base.lastindex(::KeyedStore, d) = 200 + d
        A = KeyedStore()
    end
    cases = [
        (
            :(A[t(:s, (1,))..., k=t(:k, 2)] = t(:rhs, 3)),
            [(type = :index, value = (1,), kargs = (k = 2,))]
        ),
        (
            :(A[t(:i, 1), t(:s, (2, 3))..., k=t(:k, 4)] = t(:rhs, 3)),
            [(type = :index, value = (1, 2, 3), kargs = (k = 4,))]
        ),
        (
            :(A[k=t(:k, 4), t(:s, (1,))...] = t(:rhs, 3)),
            [(type = :index, value = (1,), kargs = (k = 4,))]
        ),
        (
            :(A[t(:s, (1,))..., k=t(:k, end)] = t(:rhs, 3)),
            [(type = :index, value = (1,), kargs = (k = 202,))]
        ),
        (
            :(A[t(:s, (1,))..., var"end"=t(:k, end)] = t(:rhs, 3)),
            [(type = :index, value = (1,), kargs = (var"end" = 202,))]
        ),
        (
            :(A[t(:s, (1,))..., k=t(:k, 2)] += t(:rhs, 3)),
            [(type = :index, value = (1,), kargs = (k = 2,))]
        ),
        (
            :(A[t(:s, (1,))..., k=t(:k, end)] += t(:rhs, 3)),
            [(type = :index, value = (1,), kargs = (k = 202,))]
        )
    ]
    for layout in (:typed, :mutable), (body, expected) in cases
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
        fixture = (; init, body = Expr(:block, body), observe = :(copy(events)))
        native = run_fixture(fixture)
        woven = run_fixture(
            fixture;
            transform = ex -> public_weave(
                ex,
                [
                    Aspect(
                        @PointcutAssignment(nothing) | @PointcutUpdateAssignment(nothing),
                        record
                    )
                ]
            )
        )
        @test native.exception === nothing
        @test woven.exception === nothing
        @test isequal(native.value, woven.value)
        @test native.observation ==
              filter(e -> !(e isa Tuple && e[1] == :refs), woven.observation)
        records = filter(e -> e isa Tuple && e[1] == :refs, woven.observation)
        @test length(records) == 1
        @test collect(only(records)[2]) == expected
        @test woven.input_unchanged
    end
end

@testset "Splatted assignment evaluates a computed base at Julia's point" begin
    init = quote
        events = Any[]
        ev(x) = (push!(events, x); x)
        struct BaseCells end
        Base.getindex(::BaseCells, i...; k = 0) = (push!(events, (:get, i, k)); 1)
        Base.setindex!(::BaseCells, v, i...; k = 0) =
            (push!(events, (:set, v, i, k)); v)
        Base.firstindex(::BaseCells) = (push!(events, :firstindex); 100)
        Base.firstindex(::BaseCells, d) = (push!(events, :firstindex); 100 + d)
        Base.lastindex(::BaseCells, d) = (push!(events, :lastindex); 200 + d)
        Base.axes(::BaseCells, d) = (push!(events, :axes); (300+d):(400+d))
        struct FirstOnlyCells end
        Base.setindex!(::FirstOnlyCells, v, i...) = (push!(events, (:set, v, i)); v)
        Base.getindex(::FirstOnlyCells, i...) = 1
        Base.firstindex(::FirstOnlyCells, d) = 100 + d
        struct Holder
            a
        end
        A = BaseCells()
        B = [7, 8]
        cells = [A]
        getA() = (push!(events, :A); A)
        getcells() = (push!(events, :cells); cells)
        getholder() = (push!(events, :holder); Holder(A))
        getfirst() = (push!(events, :F); FirstOnlyCells())
        fail(tag) = (push!(events, tag); error(string(tag)))
    end
    # `end` and `begin` would be bounds of the vector literals below.
    at_end, at_begin = Expr(:call, :ev, :end), Expr(:call, :ev, :begin)
    targets = [:(getA()), :(getcells()[ev(1)]), :(getholder().a)]
    tails = [
        [:(ev(2))],
        [at_end],
        [:(ev(2)), at_end],
        [Expr(:kw, Symbol("end"), :(ev(2)))],
        [Expr(:kw, Symbol("begin"), :(ev(2)))],
        [:(B[begin])],
        [:(B[end])],
        [Expr(:kw, :k, at_end)],
        [:(fail(:index))],
        # `begin` is compared with native for updates only; see below.
        [at_begin],
        [:(ev(2)), at_begin],
        [at_begin, at_end]
    ]
    resolves_begin(tail) =
        any(e -> e == at_begin || e == Expr(:kw, :k, at_begin), tail) &&
        !any(e -> e == at_end, tail)
    pointcut = @PointcutAssignment(nothing) | @PointcutUpdateAssignment(nothing)
    for layout in (:typed, :mutable)
        noop =
            layout == :typed ? @AdviceBeforeWithArgs(:typed, jp -> :((a...) -> nothing)) :
            @AdviceBeforeWithArgs(:mutable, jp -> :((a...) -> nothing))
        transform = ex -> public_weave(ex, [Aspect(pointcut, noop)])
        for target in targets,
            tail in tails,
            update in (false, true),
            rhs in (:(ev(3)), :(fail(:rhs)))

            !update && resolves_begin(tail) && continue
            lhs = Expr(:ref, target, Expr(:(...), :(ev((1,)))), tail...)
            body = Expr(:block, Expr(update ? :(+=) : :(=), lhs, rhs))
            result = compare_fixture((; init, body, observe = :(copy(events))); transform)
            @test result.transformed.input_unchanged
        end
        for update in (false, true)
            lhs = :(getfirst()[ev((1,))..., ev(begin)])
            body = Expr(:block, Expr(update ? :(+=) : :(=), lhs, :(ev(3))))
            compare_fixture((; init, body, observe = :(copy(events))); transform)
        end
        # With `begin` but no `end`, Julia evaluates the object of `f()[...] = v` at
        # the first `begin` and again for the setter; WithArgs evaluates it once.
        for tail in (
                [at_begin],
                [at_begin, :(ev(2))],
                [:(ev(2)), at_begin],
                [Expr(:kw, :k, at_begin)]
            ),
            target in targets[1:2]

            lhs = Expr(:ref, target, Expr(:(...), :(ev((1,)))), tail...)
            body = Expr(:block, Expr(:(=), lhs, :(ev(3))))
            fixture = (; init, body, observe = :(copy(events)))
            native = run_fixture(fixture)
            woven = run_fixture(fixture; transform)
            @test native.exception === nothing
            @test woven.exception === nothing
            @test isequal(native.value, woven.value)
            # Drop the second evaluation of the object, just before the setter.
            repeated = target == :(getA()) ? [:A] : [:cells, 1]
            expected = copy(native.observation)
            at = length(expected) - length(repeated)
            @test expected[at:(end-1)] == repeated
            deleteat!(expected, at:(length(expected)-1))
            @test woven.observation == expected
        end
    end
end
