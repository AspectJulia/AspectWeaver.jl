@testset "Owned traversal replaces children before parents" begin
    visits = Symbol[]
    input = :(outer(inner(1)))
    saved = deepcopy(input)
    result = AspectWeaver.Weaving.owned_postwalk!(deepcopy(input)) do ex
        push!(visits, ex.args[1])
        ex.args[1] == :inner ? :(added(2)) : ex
    end
    @test result == :(outer(added(2)))
    @test visits == [:inner, :outer]
    @test input == saved
    @test AspectWeaver.Weaving.owned_postwalk!(error, :atom) == :atom
    @test AspectWeaver.Weaving.owned_postwalk!(_ -> :replaced, deepcopy(input)) == :replaced
    @test AspectWeaver.Weaving.owned_postwalk!(
        ex -> Expr(:tuple, ex.args...),
        :(f(g(1)))
    ) == Expr(:tuple, :f, Expr(:tuple, :g, 1))
end

@testset "round2 referer operations" begin
    W = AspectWeaver.Weaving
    cases = [
        W.Referer[],
        W.Referer[W.IndexReferer([:i])],
        W.Referer[
            W.FieldReferer(QuoteNode(:field)),
            W.IndexReferer([:i]),
            W.TupleReferer(2)
        ],
        W.Referer[W.TupleReferer(1)],
        W.Referer[W.Unresolved(:x)]
    ]
    expected = ["%", "%[]", "(,%.field[])", "(%,)", nothing]
    for (refs, value) in zip(cases, expected)
        saved = copy(refs)
        if any(r -> r isa W.Unresolved, refs)
            @test_logs (:info, "Unresolved referer found") @test W.referers_to_str(refs) ===
                                                                 value
        else
            @test W.referers_to_str(refs) == value
        end
        @test refs == saved
        @test W.is_empty_referer(refs) ==
              (length(filter(r -> !(r isa W.Unresolved), refs)) == 0)
    end
    refs = W.Referer[W.Unresolved(:x), W.TupleReferer(0)]
    @test_logs (:info, "Unresolved referer found") @test W.referers_to_str(refs) === nothing
    @test_throws ArgumentError W.referers_to_str(W.Referer[W.TupleReferer(0)])
    @test W.referers_to_str(W.Referer[], "custom") == "custom"
end

@testset "Long referer wrappers retain text and error order" begin
    W = AspectWeaver.Weaving
    pattern = W.Referer[
        W.IndexReferer([:i]),
        W.FieldReferer(QuoteNode(:field)),
        W.TupleReferer(2),
        W.RestReferer(1),
        W.PropertyReferer(:property)
    ]
    for n in (9, 16, 128), initial in ("%", "root", :custom)
        refs = [pattern[mod1(i, length(pattern))] for i = 1:n]
        @test W.referers_to_str(refs, initial) == W.short_referers_to_str(refs, initial)
    end
    padding = W.Referer[W.IndexReferer([:i]) for _ = 1:9]
    @test_logs (:info, "Unresolved referer found") @test W.referers_to_str(
        [padding; W.Unresolved(:x); W.TupleReferer(0)]
    ) === nothing
    @test_throws ArgumentError W.referers_to_str(
        [padding; W.TupleReferer(0); W.Unresolved(:x)]
    )
end
