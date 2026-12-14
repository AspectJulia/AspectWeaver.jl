# A local entry: run with Test and AspectWeaver loaded. No suite exclusions.
@testset "Scope-bounded contextual calls" begin
    variants = [
        :mutable_before => @AdviceBeforeWithArgs(
            :mutable,
            jp -> :((refs, info) -> push!(events, :before))
        ),
        :typed_before => @AdviceBeforeWithArgs(
            :typed,
            jp -> :((refs, info) -> push!(events, :before))
        ),
        :default_before =>
            @AdviceBeforeWithArgs(jp -> :((refs, info) -> push!(events, :before))),
        :mutable_running => @AdviceAfterReturningWithArgs(
            :mutable,
            jp -> :((v, refs, info) -> push!(events, :running))
        ),
        :typed_after => @AdviceAfterWithArgs(
            :typed,
            jp -> :((refs, info) -> push!(events, :after))
        ),
        :runtime => @AdviceAroundWithArgs(
            jp -> :((p, refs, info) -> begin
                push!(events, :enter)
                v = p()
                push!(events, :leave)
                v
            end)
        )
    ]
    init = quote
        events = Any[]
        oldf(args...; kwargs...) =
            (push!(events, :old); sum(args) + sum(values(kwargs); init = 0))
        newf(args...; kwargs...) =
            (push!(events, :new); 10 + sum(args) + sum(values(kwargs); init = 0))
        thirdf(args...; kwargs...) =
            (push!(events, :third); 20 + sum(args) + sum(values(kwargs); init = 0))
        f = oldf
        holder = (f = oldf,)
        fs = Any[oldf]
        mark(x) = (push!(events, :arg); x)
        factory() = (push!(events, :callee); oldf)
        sentinel = ErrorException("scope sentinel")
    end
    callbacks = (:before, :running, :after, :enter, :leave)
    function execute(
        body,
        advice = nothing;
        declaration = :complete,
        selector = @PointcutXPath("(//call[@name='f'])[1]")
    )
        owner = Module(gensym(:ScopeBounded))
        Core.eval(owner, deepcopy(init))
        source = deepcopy(body)
        output =
            isnothing(advice) ? source :
            weave(source, [Aspect(selector, advice)]; call_scope = declaration)
        value, failure = nothing, nothing
        try
            Core.eval(owner, output)
            value = Base.invokelatest(Base.invokelatest(getfield, owner, :run))
        catch err
            failure = (
                typeof(err),
                sprint(showerror, err),
                err === Base.invokelatest(getfield, owner, :sentinel)
            )
        end
        @test isequal(source, body)
        (value, copy(Base.invokelatest(getfield, owner, :events)), failure)
    end
    outer(fragment; captured = false, localbinding = true) = quote
        function run()
            $(localbinding ? :(f=oldf) : nothing)
            $(captured ? :(keep=()->f) : nothing)
            $fragment
        end
    end
    rows = [
        (:local, outer(:(f((f=newf; mark(1))))), @PointcutXPath("(//call[@name='f'])[1]")),
        (
            :captured,
            outer(:(f((f=newf; mark(1)))); captured = true),
            @PointcutXPath("(//call[@name='f'])[1]")
        ),
        (
            :global,
            outer(:(f((global f=newf; mark(1)))); localbinding = false),
            @PointcutXPath("(//call[@name='f'])[1]")
        ),
        (
            :property,
            outer(:(holder.f((global holder=(f = newf,); mark(1))))),
            @PointcutXPath("(//call[@name='holder'])[1]")
        ),
        (
            :computed,
            outer(:(factory()(mark(1)))),
            @PointcutXPath("(//call[not(@name)])[1]")
        ),
        (
            :indexed,
            outer(:(fs[1]((fs[1]=newf; mark(1))))),
            @PointcutXPath("(//call[@name='fs'])[1]")
        ),
        (
            :keyword,
            outer(:(f((f=newf; mark(1)); k = mark(2)))),
            @PointcutXPath("(//call[@name='f'])[1]")
        ),
        (
            :empty_keyword,
            outer(:(f((f=newf; mark(1));))),
            @PointcutXPath("(//call[@name='f'])[1]")
        ),
        (
            :keyword_splat,
            outer(:(f((f=newf; mark(1)); (k = mark(2),)...))),
            @PointcutXPath("(//call[@name='f'])[1]")
        ),
        (
            :positional_splat,
            outer(:(f((f=newf; (mark(1),))...))),
            @PointcutXPath("(//call[@name='f'])[1]")
        ),
        (:return, outer(:(f(return 7))), @PointcutXPath("(//call[@name='f'])[1]")),
        (:throw, outer(:(f(throw(sentinel)))), @PointcutXPath("(//call[@name='f'])[1]")),
        (
            :recursion,
            quote
                function run()
                    function f(x)
                        x == 0 && return 1
                        f((f = newf; mark(0)))
                    end
                    f(1)
                end
            end,
            @PointcutXPath("(//call[@name='f'])[1]")
        )
    ]
    for captured in (false, true),
        (name, fragment) in (
            (:captured_keyword, :(f((f=newf; mark(1)); k = mark(2)))),
            (:captured_keyword_splat, :(f((f=newf; mark(1)); (k = mark(2),)...))),
            (:captured_positional_splat, :(f((f=newf; (mark(1),))...)))
        )

        push!(
            rows,
            (name, outer(fragment; captured), @PointcutXPath("(//call[@name='f'])[1]"))
        )
    end
    for (name, body, pc) in rows
        native = execute(body)
        for (variant, advice) in variants
            woven = execute(body, advice; selector = pc)
            @test isequal(native[1], woven[1])
            @test isequal(native[3], woven[3])
            @test native[2] == filter(e -> !(e in callbacks), woven[2])
            if name in (:return, :throw)
                # After runs even when operand evaluation exits the frame.
                @test count(==(:after), woven[2]) == (variant == :typed_after ? 1 : 0)
            elseif name != :recursion
                target = findfirst(e -> e in (:old, :new), woven[2])
                if variant in (:mutable_before, :typed_before, :default_before)
                    @test woven[2][target-1] == :before
                elseif variant == :mutable_running
                    @test woven[2][target+1] == :running
                elseif variant == :typed_after
                    @test woven[2][target+1] == :after
                else
                    @test woven[2][(target-1):(target+1)] ==
                          [:enter, woven[2][target], :leave]
                end
            end
        end
    end
    # A top-level generator, comprehension or `try ... catch err` that does not
    # enclose the call leaves its scope analyzable; calls they enclose stay rejected.
    neighbours = (
        :generator => :(pairs = Dict(k => k for k = 1:2)),
        :comprehension => :(squares = [k^2 for k = 1:2]),
        :try_catch => :(
            try
                throw(sentinel)
            catch err
                caught = err
            end
        )
    )
    for (neighbour, construct) in neighbours,
        fragment in (:(f(return 7)), :(f((f=newf; mark(1)))), :(f(1)))

        plain = outer(fragment)
        body = Expr(:block, construct, plain.args...)
        native = execute(body)
        @test isequal(native, execute(plain))
        for (variant, advice) in variants
            woven = execute(body, advice)
            @test isequal(native[1], woven[1])
            @test isequal(native[3], woven[3])
            @test native[2] == filter(e -> !(e in callbacks), woven[2])
        end
    end
    for enclosed in (
        :(squares = [f(mark(k)) for k = 1:2]),
        :(pairs = Dict(k => f(mark(k)) for k = 1:2)),
        :(
            try
                f(mark(1))
            catch err
            end
        ),
        :(
            try
                throw(sentinel)
            catch err
                f(mark(1))
            end
        ),
        :(
            try
                function run()
                    f = oldf
                    f(return 7)
                end
            catch err
            end
        )
    )
        @test_throws "unsupported binding or expansion construct" weave(
            enclosed,
            [Aspect(@PointcutXPath("(//call[@name='f'])[1]"), first(variants).second)];
            call_scope = :complete
        )
    end
    # Fragment positives are independent of unseen local/captured storage.
    for fragment in
        (:(f(1)), :(holder.f(mark(1))), :(fs[1](mark(1))), :(factory()(mark(1))))
        pc =
            fragment.args[1] == :f ? @PointcutCallFunction(:f) :
            @PointcutXPath("(//call)[1]")
        for captured in (false, true)
            body = outer(fragment; captured)
            native = execute(body)
            woven = execute(
                body,
                @AdviceAround(jp -> :(p -> p()));
                declaration = :fragment,
                selector = pc
            )
            @test native[1] == woven[1]
            @test native[2] == filter(e -> !(e in callbacks), woven[2])
        end
    end
    unknown = :(f((f=newf; 1)))
    # Without strict, the rejected call is kept as it is and reported.
    for strict in (true, false)
        records = WeaveDiagnostic[]
        weaving() = weave(
            unknown,
            [Aspect(@PointcutCallFunction(:f), first(variants).second)];
            strict,
            diagnostics = records
        )
        if strict
            @test_throws ArgumentError weaving()
        else
            @test weaving() isa Expr
        end
        @test any(
            r -> r.kind == :unsupported && occursin("call_scope=:complete", r.message),
            records
        )
        previewing() = preview_weave(
            unknown,
            [Aspect(@PointcutCallFunction(:f), first(variants).second)];
            strict
        )
        if strict
            @test_throws ArgumentError previewing()
        else
            preview = previewing()
            @test !preview.changed
            plan = only(preview.plans)
            @test plan.status == :skipped_unsupported
            @test preview.diagnostics[plan.diagnostic].kind == :unsupported
        end
    end
    @test !isempty(select_joinpoints(unknown, @PointcutCallFunction(:f)).occurrences)
    for aspect in (
        Aspect(@PointcutCallFunction(:missing), first(variants).second),
        Aspect(@PointcutCallFunction(:f), @AdviceBefore(jp -> :(() -> nothing)))
    )
        @test weave(unknown, [aspect]) isa Expr
    end
    @test_throws ArgumentError weave(unknown; call_scope = :incomplete)
    # Unqualified generator helpers could themselves capture unseen bindings.
    @test_throws ArgumentError weave(
        :(f(1)),
        [Aspect(@PointcutCallFunction(:f), first(variants).second)]
    )
    @test weave(
        :(f(1)),
        [
            Aspect(
                @PointcutCallFunction(:f),
                @AdviceBeforeWithArgs(jp -> :((refs, info)->0))
            )
        ]
    ) isa Expr
    # A GlobalRef supplies binding identity, but not a native read-point proof.
    refowner = Module(gensym(:GlobalRefCase))
    refexpr = Expr(:call, GlobalRef(refowner, :f), :((global f=newf; mark(1))))
    Core.eval(refowner, init)
    native = Core.eval(refowner, refexpr)
    Core.eval(refowner, :(f=oldf))
    refadvice = @AdviceBeforeWithArgs(jp -> :((refs, info)->push!(events, :before)))
    @test_throws ArgumentError weave(
        refexpr,
        [Aspect(@PointcutXPath("(//call)[1]"), refadvice)]
    )
    actual = Core.eval(
        refowner,
        weave(
            refexpr,
            [Aspect(@PointcutXPath("(//call)[1]"), refadvice)];
            call_scope = :complete
        )
    )
    @test actual == native
    # Captures supplied as source change native timing on 1.10. Unsupported
    # expansion/scope syntax gets no guessed timing even with complete assertion.
    @test_throws ArgumentError weave(
        quote
            function run()
                f=oldf
                @unknown_binding_macro f
                f(mark(1))
            end
        end,
        [Aspect(@PointcutCallFunction(:f), first(variants).second)];
        call_scope = :complete
    )
    # A default is analyzed: `x = f` reads and captures `f` as a closure does.
    # The native events are those other than the Advice's own.
    native_events(result) = (result[1], filter(!=(:before), result[2]), result[3])
    hidden_default = quote
        function run()
            f=oldf
            function hidden(x = f)
                x
            end
            f((f = newf; 1))
        end
    end
    @test isequal(
        execute(hidden_default),
        native_events(
            execute(
                hidden_default,
                first(variants).second;
                selector = @PointcutCallFunction(:f)
            )
        )
    )
    # Anonymous signatures spell positional defaults as `=`. Julia lowers the
    # default into a method body, so it captures `f` just like a named default.
    noop = @AdviceBeforeWithArgs(_ -> :((refs, info) -> 0))
    for hidden in (
        :(hidden = (x = f) -> x),
        :(hidden = (x = f,) -> x),
        :(hidden = (x = f;) -> x),
        :(hidden = (a = 0, x = f) -> x),
        :(hidden = (x::Any = f) -> x),
        :(hidden = function (x = f)
            x
        end),
        :(hidden = (x = () -> f) -> x()),
        :(function hidden(x = () -> f)
            x()
        end)
    )
        body = quote
            function run()
                f = oldf
                $hidden
                value = f((f = newf; 1))
                (value, hidden() === newf)
            end
        end
        @test execute(body)[1] == (1, true)
        @test isequal(
            execute(body),
            execute(body, noop; selector = @PointcutCallFunction(:f))
        )
    end
    # Plain assignments in an anonymous body and default-free signatures stay
    # analyzable.
    plains =
        (:(other = x -> (y = f; x)), :(other = (x, (a, b)) -> x), :(other = function (x)
            y = 1
            x
        end))
    for plain in plains
        body = quote
            function run()
                f = oldf
                $plain
                f(mark(1))
            end
        end
        native = execute(body)
        woven = execute(body, noop; selector = @PointcutCallFunction(:f))
        @test isequal(native, woven)
    end
    a = execute(outer(unknown))[1]
    b = execute(outer(unknown; captured = true))[1]
    late = AspectWeaver.Weaving.call_timing_profile() === :late_uncaptured
    @test (a, b) == (late ? (11, 1) : (1, 1))
    # Generated capture must not silently change another native call that was
    # outside the selected frame. A complete assertion alone is insufficient.
    capture_advice = @AdviceBeforeWithArgs(jp -> :((refs, info)->(keep=()->f; nothing)))
    @test_throws ArgumentError weave(
        :(f(1)),
        [Aspect(@PointcutCallFunction(:f), capture_advice)]
    )
    @test_throws ArgumentError weave(
        quote
            function run()
                f=oldf
                f(1)
                f((f = newf; 1))
            end
        end,
        [Aspect(@PointcutXPath("(//call[@name='f'])[1]"), capture_advice)];
        call_scope = :complete
    )

    # Real generated callback capture and mutation, across six actual variants.
    mutators = [
        @AdviceBeforeWithArgs(:mutable, jp -> :((refs, info) -> (f=thirdf))),
        @AdviceBeforeWithArgs(:typed, jp -> :((refs, info) -> (f=thirdf))),
        @AdviceBeforeWithArgs(jp -> :((refs, info) -> (keep=()->f; f=thirdf))),
        @AdviceAfterReturningWithArgs(:mutable, jp -> :((v, refs, info) -> (f=thirdf))),
        @AdviceAfterWithArgs(:typed, jp -> :((refs, info) -> (f=thirdf))),
        @AdviceAroundWithArgs(jp -> :((p, refs, info) -> (f=thirdf; p())))
    ]
    # Keyword/apply lowering is retained even when generated callbacks newly box
    # the callee. Exercise the combination, not only its two separate axes.
    for captured in (false, true),
        fragment in (
            :(f((f=newf; 1); k = 2)),
            :(f((f=newf; 1); (k = 2,)...)),
            :(f((f=newf; (1,))...)),
            :(f((f=newf; (1,))...; k = 2))
        )

        body=outer(fragment; captured)
        expected=execute(body)[1]
        for advice in mutators
            @test execute(body, advice)[1]==expected
        end
    end
    # A complete root proves this name is global despite its method's default
    # signature. A parameter with a default is a local of the body method, which
    # the default does not capture.
    recursive=quote
        target(x; k = 1) = x==0 ? k : target(x-1; k = k+1)+x
        run() = target(2; k = 3)
    end
    @test execute(recursive)[1]==8
    @test execute(
        recursive,
        first(variants).second;
        selector = @PointcutCallFunction(:target)
    )[1]==8
    defaulted = quote
        function run(f = oldf)
            f((f = newf; 1))
        end
    end
    @test isequal(
        execute(defaulted),
        native_events(
            execute(
                defaulted,
                first(variants).second;
                selector = @PointcutCallFunction(:f)
            )
        )
    )
    for (globalbinding, captured) in ((false, false), (false, true), (true, false))
        frag = globalbinding ? :(f((global f=newf; 1))) : unknown
        body = outer(frag; captured, localbinding = !globalbinding)
        expected = execute(body)[1]
        for advice in mutators
            if globalbinding
                # Explicit global writes differ from assignment in a callback's
                # own local scope; exercise the global callback separately below.
                continue
            end
            @test execute(body, advice)[1] == expected
        end
    end
    for (label, advice, expected, targetevents) in [
        (:repeat, @AdviceAround(jp -> :(p -> p()+p())), 2, [:old, :old]),
        (:replace, @AdviceAround(jp -> :(p -> p((9,), (k = 2,)))), 11, [:old]),
        (
            :snapshot,
            @AdviceAroundWithArgs(
                :mutable,
                jp -> :((p, refs, info) -> (info.args[1]=100; p()))
            ),
            1,
            [:old]
        ),
        (
            :global_mutation,
            @AdviceBeforeWithArgs(jp -> :((refs, info) -> (global f=thirdf))),
            1,
            [:old]
        )
    ]
        result = execute(outer(:(f(1)); localbinding = label!=:global_mutation), advice)
        @test result[1] == expected
        @test result[2] == targetevents
        @test result[3] === nothing
    end
    # Public option propagation: snapshot, preview, prepared preview, registered
    # code and source APIs use the same complete-input contract.
    input = outer(unknown)
    aspects = [Aspect(@PointcutCallFunction(:f), first(variants).second)]
    snapshot = inspect_aspects(aspects)
    @test weave(input, snapshot; call_scope = :complete) isa Expr
    @test preview_weave(input, snapshot; call_scope = :complete).after isa Expr
    @test preview_weave(
        prepare_inspection_context(input),
        aspects;
        call_scope = :complete
    ).after isa Expr
    owner = Module(gensym(:ScopeAPI))
    setupasp(aspects; scope = owner)
    @test Base.invokelatest(
        getfield(owner, :asp_code_nr),
        input;
        call_scope = :complete
    ) isa Expr
    mktempdir() do directory
        sourcepath = joinpath(directory, "api-input.jl")
        write(sourcepath, "function run()\n    f=oldf\n    f((f=newf;1))\nend\n")
        @test Base.invokelatest(
            getfield(owner, :asp_src_nr),
            sourcepath;
            call_scope = :complete
        ) isa Expr
        @test_throws ArgumentError Base.invokelatest(
            getfield(owner, :asp_src_nr),
            sourcepath
        )
    end
    Core.eval(owner, :(using AspectWeaver))
    Core.eval(owner, deepcopy(init))
    Core.eval(owner, :(aspects=$aspects))
    Core.eval(owner, :(@weave aspects call_scope=:complete begin
        function run()
            f=oldf
            f((f = newf; 1))
        end
    end))
    @test Base.invokelatest(Base.invokelatest(getfield, owner, :run)) ==
          (AspectWeaver.Weaving.call_timing_profile() === :late_uncaptured ? 11 : 1)

    # Each `let` binding opens a scope seen by later right-hand sides, and only
    # interpolations that escape every quote level read a binding at runtime.
    function compare_parsed(text, advice = @AdviceAround(jp -> :(p -> p())))
        # One module keeps `newf` identical in both quoted results.
        owner = Module(gensym(:ParsedScope))
        results = map((false, true)) do woven
            source = Meta.parse(text)
            output =
                woven ?
                weave(
                    source,
                    [Aspect(PC(:call_function; pattern = :f), advice)];
                    call_scope = :complete
                ) : source
            Core.eval(owner, output)
        end
        @test isequal(results...)
        results
    end
    for body in (
        raw"let f = oldf, answer = f((f = newf; 0)); keep = () -> f; (answer, keep() === newf); end",
        raw"f = oldf; keep = () -> :($f); answer = f((f = newf; 0)); (answer, keep() === newf)",
        raw"let f = oldf, answer = f((f = newf; 0)), f = oldf; keep = () -> f; (answer, keep() === oldf); end",
        raw"f = oldf; let f = f; keep = () -> f; end; (f((f = newf; 0)), f === newf)",
        raw"f = oldf; keep = () -> :(:($$f)); answer = f((f = newf; 0)); (answer, keep())",
        raw"f = oldf; keep = () -> :(:($f)); answer = f((f = newf; 0)); (answer, keep())",
        raw"f = oldf; keep = () -> :f; answer = f((f = newf; 0)); (answer, keep())",
        raw"f = oldf; keep = () -> :(f); answer = f((f = newf; 0)); (answer, keep())",
        raw"f = oldf; keep = () -> quote f end; answer = f((f = newf; 0)); (answer, last(keep().args))"
    )
        compare_parsed(
            raw"begin oldf(x) = :old; newf(x) = :new; function probe(); " *
            body *
            raw"; end; probe(); end"
        )
    end
    # A `while` condition runs in the enclosing scope and its body in a new local
    # scope at the same closure depth.
    noop_before = @AdviceBeforeWithArgs(jp -> :((refs, info) -> nothing))
    for body in (
        raw"while true; local f = oldf; keep = () -> f; global result = f((f = newf; 0)); global kept = keep() === newf; break; end; (result, kept)",
        raw"function probe(); f = oldf; while true; local f = oldf; keep = () -> f; break; end; f((f = newf; 0)); end; probe()",
        raw"function probe(); f = oldf; n = 0; while f((f = newf; 0)) === :old && (n += 1) < 3; local f = oldf; keep = () -> f; end; n; end; probe()",
        raw"function probe(); f = oldf; while true; keep = () -> f; return (f((f = newf; 0)), keep() === newf); end; end; probe()",
        raw"function probe(); while true; global f = oldf; keep = () -> f; global result = f((f = newf; 0)); break; end; (result, f === newf); end; probe()",
        raw"function probe(); f = oldf; while true; g = f; keep = () -> g; break; end; f((f = newf; 0)); end; probe()"
    )
        for advice in (noop_before, @AdviceAround(jp -> :(p -> p())))
            compare_parsed(
                raw"begin oldf(x) = :old; newf(x) = :new; " * body * raw"; end",
                advice
            )
        end
    end
    # A later `for` range runs where the earlier iteration variables exist, while
    # the first range runs in the enclosing scope.
    staged_advices = (
        @AdviceBeforeWithArgs(:typed, jp -> :((refs, info) -> 0)),
        @AdviceBeforeWithArgs(:mutable, jp -> :((refs, info) -> 0)),
        noop_before,
        @AdviceAround(jp -> :(p -> p()))
    )
    for outerbinding in ("", "f = oldf; ", "f = oldf; keep = () -> f; "),
        body in (
            raw"for f in (oldf,), j in (f((f = newf; 0)),); r = j; end",
            raw"for f in (oldf,), j in (f((f = newf; 0); k = 1),); r = j; end",
            raw"for f in (oldf,), j in (f((f = newf; (0,))...),); r = j; end",
            raw"for f in (oldf,), j in (f((f = newf; 0); (k = 1,)...),); r = j; end",
            raw"for f in (oldf,), i in (1, 2), j in (f((f = newf; i)),); r = (r, j); end",
            raw"for i in (1,), f in (oldf,), j in (f((f = newf; i)),); r = j; end",
            raw"for f in (oldf,), g in (f,), j in (g((g = newf; 0)),); r = (j, f === g); end",
            raw"for (f, n) in ((oldf, 1),), j in (f((f = newf; n)),); r = j; end",
            raw"for (n, (f,)) in ((1, (oldf,)),), j in (f((f = newf; n)),); r = j; end",
            raw"for f::Function in (oldf,), j in (f((f = newf; 0)),); r = j; end",
            raw"for f in (oldf,), j in (f((f = newf; 0)), (() -> f)()); r = (r, j); end",
            raw"for f in (oldf,), g in (1,), j in (f((f = newf; 0)), (() -> f)()); r = (r, j); end",
            raw"for f in (oldf,), j in (1,); keep2 = () -> f; r = f((f = newf; 0)); end",
            raw"for f in (oldf,), j in (f((f = newf; 0)),); r = (j, f); end",
            raw"for f in (oldf,), j in (f((f = newf; 0)),); keep2 = () -> f; r = j; end",
            raw"for j in (f((f = newf; 0)),), f in (oldf,); r = (j, f); end",
            raw"for g in (oldf,), j in (f((f = newf; 0)),); r = j; end"
        )
        # A call before any `f` iteration variable reads the enclosing `f`.
        isempty(outerbinding) && startswith(body, r"for (j|g) ") && continue
        source =
            raw"begin oldf(x...; k = 0) = (:old, x..., k); newf(x...; k = 0) = (:new, x..., k); " *
            raw"function probe(); r = nothing; " *
            outerbinding *
            body *
            (isempty(outerbinding) ? "; r" : "; (r, f)") *
            raw"; end; probe(); end"
        for advice in staged_advices
            compare_parsed(source, advice)
        end
    end
    for body in (
        raw"f = oldf; keep = () -> f; for outer f in (oldf,), j in (f((f = newf; 0)),); r = j; end",
        raw"g = oldf; keep = () -> g; for f in (oldf,), g in (f,), j in (g((g = newf; 0)),); r = j; end",
        raw"f = oldf; keep = () -> f; for f in (oldf,), g in (f,), j in (f((f = newf; 0)),); r = j; end"
    )
        source =
            raw"begin oldf(x...; k = 0) = (:old, x..., k); newf(x...; k = 0) = (:new, x..., k); " *
            raw"function probe(); r = nothing; " *
            body *
            raw"; (r, keep()); end; probe(); end"
        for advice in staged_advices
            compare_parsed(source, advice)
        end
    end
    # A function definition inside `local` binds its name in the declaring scope,
    # as when the declaration and the definition are written separately. A plain
    # definition assigns an existing enclosing local, as an assignment does.
    for declaration in (
        raw"local function f(x); :old; end",
        raw"local f(x) = :old",
        raw"local f; function f(x); :old; end",
        raw"local x = f(1); function f(x); :old; end",
        raw"function f(x); :old; end",
        raw"f(x) = :old"
    )
        source =
            raw"begin newf(x) = :new; function probe(); f = identity; " *
            raw"function inner(); " *
            declaration *
            raw"; f((f = newf; 1)); end; (inner(), f); end; probe(); end"
        for advice in staged_advices
            compare_parsed(source, advice)
        end
    end
    # Annotated declarations and `global` declarations analyse like their
    # separately written forms; other calls in a declaration only read names.
    function declared_owner(declaration, wrapper)
        source = Meta.parse(
            wrapper == :function ?
            "function probe(); f = identity; function inner(); $declaration; " *
            "f((f = newf; 1)); end; end" :
            "let f = identity; let; $declaration; f((f = newf; 1)); end; end"
        )
        owners = AspectWeaver.Weaving.call_scope_analysis(source)
        call = only(
            filter(
                ex ->
                    Meta.isexpr(ex, :call) &&
                    ex.args[1] === :f &&
                    Meta.isexpr(get(ex.args, 2, nothing), :block),
                collect(keys(owners))
            )
        )
        scope = owners[call]
        owner = AspectWeaver.Weaving.call_binding_owner(scope, :f)
        (
            isnothing(owner) ? :global : owner === scope ? :declaring : :enclosing,
            any(s -> :f in s.captured, values(owners))
        )
    end
    for (declarations, wrapper, expected) in (
            (
                (
                    raw"local f; function f(x::T)::Symbol where {T}; :old; end",
                    raw"local function f(x::T)::Symbol where {T}; :old; end",
                    raw"local function f(x::T) where {T}; :old; end",
                    raw"local function f(x)::Symbol; :old; end",
                    raw"local f(x::T) where {T} = :old",
                    raw"local f(x)::Symbol = :old",
                    raw"local (f(x::T)::Symbol) where {T} = :old"
                ),
                :function,
                (:declaring, false)
            ),
            (
                (
                    raw"global f; function f(x::T)::Symbol where {T}; :old; end",
                    raw"global function f(x::T)::Symbol where {T}; :old; end",
                    raw"global function f(x); :old; end",
                    raw"global f(x) = :old",
                    raw"global f(x::T)::Symbol where {T} = :old"
                ),
                :let,
                (:global, false)
            ),
            (
                (
                    raw"local x = f(1)",
                    raw"local x::Symbol = f(1)",
                    raw"local g = function (x); f(x); end",
                    raw"local g = 1, function f(x); :old; end",
                    raw"function f(x::T)::Symbol where {T}; :old; end"
                ),
                :function,
                (:enclosing, true)
            )
        ),
        declaration in declarations

        @test declared_owner(declaration, wrapper) == expected
    end
    # Calls in `let` and `for` binding right-hand sides are native calls outside
    # the selected frame, so generated capture of their callee is rejected.
    unseen_let = :(
        let g = f((f = newf; 1))
            g
        end
    )
    unseen_for = :(
        for x in f((f = newf; [1]))
            x
        end
    )
    for unseen in (unseen_let, unseen_for)
        @test_throws ArgumentError weave(
            quote
                function run()
                    f=oldf
                    f(1)
                    $unseen
                end
            end,
            [Aspect(@PointcutXPath("(//call[@name='f'])[1]"), capture_advice)];
            call_scope = :complete
        )
    end
    # A later range reads the enclosing callee unless an earlier range binds it.
    for (ranges, rejected) in (
        (:((x = (1,), y = f((f = newf; 1)))), true),
        (:((g = (oldf,), y = f((f = newf; 1)))), true),
        (:((f = (oldf,), y = f((f = newf; 1)))), false),
        (:((f = (oldf,), g = (1,), y = f((f = newf; 1)))), false)
    )
        staged = quote
            function run()
                f=oldf
                f(1)
                r = 0
                $(Expr(:for, Expr(:block, ranges.args...), :(r = y)))
                r
            end
        end
        selector = @PointcutXPath("(//call[@name='f'])[1]")
        weaving() =
            weave(staged, [Aspect(selector, capture_advice)]; call_scope = :complete)
        if rejected
            @test_throws ArgumentError weaving()
        else
            @test weaving() isa Expr
            @test execute(staged, capture_advice; selector) == execute(staged)
        end
    end
    # Generated interpolation reads a binding like a closure read; quoted names do not.
    unframed = quote
        function run()
            f=oldf
            f(1)
            f((f = newf; 1))
        end
    end
    for (advice, rejected) in (
        (@AdviceBeforeWithArgs(jp -> :((refs, info)->(keep=()->:($f); nothing))), true),
        (@AdviceBeforeWithArgs(jp -> :((refs, info)->(keep=()->:(f); nothing))), false),
        # Argument-free Before at a call is unframed, yet its generated closure can
        # still box the callee read by another unframed call.
        (@AdviceBefore(jp -> :(() -> (keep = () -> f; nothing))), true),
        (@AdviceBefore(jp -> :(() -> (keep = () -> :($f); nothing))), true),
        (@AdviceBefore(jp -> :(() -> (keep = () -> :(f); nothing))), false),
        (@AdviceBefore(jp -> :(() -> (keep = () -> g; nothing))), false),
        (@AdviceBefore(jp -> :(() -> push!(events, :before))), false),
        # Argument-free exit advice is unframed in the same way.
        (@AdviceAfter(jp -> :(() -> (keep = () -> f; nothing))), true),
        (@AdviceAfter(jp -> :(() -> (keep = () -> :($f); nothing))), true),
        (@AdviceAfter(jp -> :(() -> (keep = () -> :(f); nothing))), false),
        (@AdviceAfter(jp -> :(() -> push!(events, :after))), false),
        (@AdviceAfterReturning(jp -> :(r -> (keep = () -> f; nothing))), true),
        (@AdviceAfterReturning(jp -> :(r -> (keep = () -> g; r))), false),
        (@AdviceAfterThrowing(jp -> :(e -> (keep = () -> f; nothing))), true),
        (@AdviceAfterThrowing(jp -> :(e -> push!(events, e))), false)
    )
        weaving() = weave(
            unframed,
            [Aspect(@PointcutXPath("(//call[@name='f'])[1]"), advice)];
            call_scope = :complete
        )
        rejected ? (@test_throws ArgumentError weaving()) : (@test weaving() isa Expr)
    end
    # AST advice is spliced into the function itself, so its closure is the
    # program's own: woven code agrees with the source holding the inserted code.
    function inserted(code)
        "begin oldf(x) = :old; newf(x) = :new; function probe(); f = oldf; $code; (f((f = newf; 0)), f === newf); end; probe(); end"
    end
    ast_capture = (
        (@AdviceAppendFront(jp -> :(keep = () -> f)), "keep = () -> f; f(1)"),
        (@AdviceAppendBack(jp -> :(keep = () -> f)), "f(1); keep = () -> f"),
        (@AdviceRewrite((jp, ex) -> :((keep = () -> f; $ex))), "(keep = () -> f; f(1))")
    )
    for (advice, code) in ast_capture
        owner = Module(gensym(:InsertedScope))
        woven = weave(
            Meta.parse(inserted("f(1)")),
            [Aspect(@PointcutXPath("(//call[@name='f'])[1]"), advice)];
            call_scope = :complete
        )
        @test isequal(Core.eval(owner, woven), Core.eval(owner, Meta.parse(inserted(code))))
    end
    # The audit follows each advice's kind: closure advice at the same call does not
    # extend it to AST advice, and is still audited alongside it.
    for closure in (
            @AdviceBeforeWithArgs(jp -> :((refs, info) -> nothing)),
            @AdviceBefore(jp -> :(() -> nothing)),
            @AdviceAfter(jp -> :(() -> nothing)),
            @AdviceAfterReturning(jp -> :(r -> nothing)),
            @AdviceAfterThrowing(jp -> :(e -> nothing)),
            @AdviceAround(jp -> :(p -> p()))
        ),
        (advice, code) in ast_capture

        pc = @PointcutXPath("(//call[@name='f'])[1]")
        owner = Module(gensym(:CombinedScope))
        weaving() = weave(
            Meta.parse(inserted("f(1)")),
            [Aspect(pc, closure), Aspect(pc, advice)];
            call_scope = :complete
        )
        @test isequal(
            Core.eval(owner, weaving()),
            Core.eval(owner, Meta.parse(inserted(code)))
        )
    end
    for closure in (
            @AdviceBeforeWithArgs(jp -> :((refs, info) -> (keep = () -> f; nothing))),
            @AdviceBefore(jp -> :(() -> (keep = () -> f; nothing))),
            @AdviceAfter(jp -> :(() -> (keep = () -> f; nothing))),
            @AdviceAfterReturning(jp -> :(r -> (keep = () -> f; nothing))),
            @AdviceAfterThrowing(jp -> :(e -> (keep = () -> f; nothing)))
        ),
        (advice, _) in ast_capture

        pc = @PointcutXPath("(//call[@name='f'])[1]")
        @test_throws ArgumentError weave(
            unframed,
            [Aspect(pc, closure), Aspect(pc, advice)];
            call_scope = :complete
        )
    end
    # Fragment input keeps argument-free Before and exit advice unaudited: its
    # unbound-name rule would reject ordinary helpers such as `push!`.
    for advice in (
        @AdviceBefore(jp -> :(() -> push!(events, :before))),
        @AdviceAfter(jp -> :(() -> push!(events, :after))),
        @AdviceAfterReturning(jp -> :(r -> push!(events, r))),
        @AdviceAfterThrowing(jp -> :(e -> push!(events, e)))
    )
        @test weave(
            unframed,
            [Aspect(@PointcutXPath("(//call[@name='f'])[1]"), advice)]
        ) isa Expr
    end
    for advice in (
        @AdviceBefore(jp -> :(() -> nothing)),
        @AdviceBefore(jp -> :(() -> (keep = () -> :(f); nothing))),
        @AdviceAfter(jp -> :(() -> (keep = () -> :(f); nothing))),
        @AdviceAfterReturning(jp -> :(r -> r)),
        @AdviceAfterThrowing(jp -> :(e -> nothing))
    )
        compare_parsed(
            raw"begin oldf(x) = :old; newf(x) = :new; function probe(); f = oldf; f(1); (f((f = newf; 0)), f === newf); end; probe(); end",
            advice
        )
    end
    for (advice, rejected) in (
        (
            @AdviceBeforeWithArgs(jp -> :((refs, info) -> (local keep = () -> :($g); 0))),
            true
        ),
        (
            @AdviceBeforeWithArgs(jp -> :((refs, info) -> (local keep = () -> :(g); 0))),
            false
        )
    )
        weaving() = weave(
            :(f(1)),
            [Aspect(@PointcutCallFunction(:f), advice)];
            call_scope = :fragment
        )
        rejected ? (@test_throws ArgumentError weaving()) : (@test weaving() isa Expr)
    end
    # Names bound inside the generated code are not captures, even when spelled
    # like the callee; names it reads or assigns from outside still are.
    first_f = @PointcutXPath("(//call[@name='f'])[1]")
    @test weave(
        :(f(1)),
        [Aspect(@PointcutCallFunction(:f), @AdviceBeforeWithArgs(_ -> :((f, info) -> 0)))]
    ) isa Expr
    for (generated, fragment) in (
        (:((f, info) -> 0), true),
        (:((f, info) -> (local keep = () -> f; 0)), true),
        (:((refs, info) -> (local f = 1; f)), true),
        (:((refs, info) -> (local keep = f -> f; 0)), true),
        (:((f, info) -> (keep = () -> f; nothing)), false),
        (:((refs, info) -> let f = 1
            () -> f
        end), false),
        (:((refs, info) -> let g = 1, f = g
            () -> f
        end), false),
        (:((refs, info; f = 1) -> f), false),
        (:(((f, g), info) -> f), false),
        (:((refs, info) -> (for f = 1:2
            keep = () -> f
        end;
        0)), false),
        (:((refs, info) -> [() -> f for f = 1:2]), false),
        (:((refs, info) -> [() -> f for g = 1:2 for f = g:2 if f > 0]), false),
        (:((refs, info) -> (global f; 0)), false),
        (:((refs, info) -> (keep = () -> (global f; f); 0)), false),
        (:((refs, info) -> push!(events, (f = 1,), (; f = 2))), false)
    )
        advice = @AdviceBeforeWithArgs(_ -> generated)
        for declaration in (:fragment, :complete)
            weaving() = weave(
                declaration == :complete ? unframed : :(f(1)),
                [
                    Aspect(
                        declaration == :complete ? first_f : @PointcutCallFunction(:f),
                        advice
                    )
                ];
                call_scope = declaration
            )
            if declaration == :complete || fragment
                @test weaving() isa Expr
            else
                @test_throws ArgumentError weaving()
            end
        end
    end
    for advice in (
        @AdviceBeforeWithArgs(_ -> :((f, info) -> 0)),
        @AdviceBeforeWithArgs(_ -> :((f, info) -> (local keep = () -> f; 0))),
        @AdviceBeforeWithArgs(_ -> :((refs, info) -> let f = 1
            () -> f
        end)),
        @AdviceBeforeWithArgs(_ -> :((refs, info; f = 1) -> f)),
        @AdviceBeforeWithArgs(_ -> :((refs, info) -> [() -> f for f = 1:2])),
        @AdviceBeforeWithArgs(_ -> :((refs, info) -> (global f; 0))),
        @AdviceAfter(_ -> :(() -> (local f = 1; keep = () -> f; nothing))),
        @AdviceAfterReturning(_ -> :(f -> (keep = () -> f; f)))
    )
        compare_parsed(
            raw"begin oldf(x) = :old; newf(x) = :new; function probe(); f = oldf; f(1); (f((f = newf; 0)), f === newf); end; probe(); end",
            advice
        )
    end
    for generated in (
        :((refs, info) -> f),
        :((g, info) -> (local keep = g -> f; 0)),
        :((refs, info) -> let g = f
            g
        end),
        :((refs, info) -> let f = f
            f
        end),
        :((refs, info; k = f) -> 0),
        :((refs, info) -> (f = thirdf; 0)),
        :((refs, info) -> (keep = () -> (f = thirdf); 0)),
        :((refs, info) -> [x for x in f]),
        :((refs, info) -> (for outer f = 1:2
        end;
        0)),
        :((::f, info) -> 0),
        :((refs, info) -> (local g; keep = () -> :($f); 0))
    )
        weaving() = weave(
            unframed,
            [Aspect(first_f, @AdviceBeforeWithArgs(_ -> generated))];
            call_scope = :complete
        )
        @test_throws ArgumentError weaving()
        @test_throws ArgumentError weave(
            :(f(1)),
            [Aspect(@PointcutCallFunction(:f), @AdviceBeforeWithArgs(_ -> generated))]
        )
    end
    # A generated top-level definition assigns in the insertion scope itself.
    for generated in (:(function f(refs, info)
        0
    end), :(
        begin
            local f = (refs, info) -> 0
            f
        end
    ))
        @test_throws ArgumentError weave(
            unframed,
            [Aspect(first_f, @AdviceBeforeWithArgs(_ -> generated))];
            call_scope = :complete
        )
    end
    analysis = AspectWeaver.Weaving.generated_names(
        :((f, info; k = g) -> (local h = 1; [x -> (f, h, x, y) for y = 1:2]))
    )
    @test analysis.free == [:g, :(:)]
    @test analysis.bound == Set([:f, :info, :k, :h, :x, :y])
    @test analysis.unsupported == [:signature, :comprehension, :generator]
    @test isempty(analysis.unanalyzed)
    quoted = AspectWeaver.Weaving.generated_names(
        :((f, info) -> (f, :(g), $(GlobalRef(Base, :push!))))
    )
    @test isempty(quoted.free) && isempty(quoted.unanalyzed)
    shown = AspectWeaver.Weaving.generated_names(:((f, info) -> @show(f)))
    @test shown.unanalyzed == [:macrocall]
    # A type annotation reads its names; only the annotated side binds.
    binding_names(ex) = AspectWeaver.Weaving.call_binding_names!(Symbol[], ex)
    @test isempty(binding_names(:(::F)))
    @test isempty(binding_names(:(::F...)))
    @test isempty(binding_names(:(::M.F)))
    @test isempty(binding_names(:(::Vector{F})))
    @test binding_names(:(x::F)) == [:x]
    @test binding_names(Expr(:kw, :(x::F), 1)) == [:x]
    @test binding_names(:(x::F...)) == [:x]
    @test binding_names(:((a, b)::Tuple{F, F})) == [:a, :b]
    @test binding_names(Expr(:parameters, Expr(:kw, :(k::F), 0), :(::G))) == [:k]
    typed_call = [
        Aspect(
            @PointcutCallFunction(:F),
            @AdviceBeforeWithArgs(:typed, _ -> :((refs, info) -> 0))
        )
    ]
    function annotated(definition, arguments, advice)
        owner = Module(gensym(:AnnotatedArgument))
        Core.eval(owner, :(module M
        const F = Int
        end))
        source = quote
            F = Int
            swap() = (global F = Float64; 1)
            $definition
        end
        output = isnothing(advice) ? source : weave(source, advice; call_scope = :complete)
        Core.eval(owner, output)
        r = Core.eval(owner, :(run($(arguments...))))
        (r, typeof(r))
    end
    for (definition, arguments) in (
        (:(function run(::F)
            keep = () -> F
            F(swap())
        end), [0]),
        (:(function run(::F...)
            keep = () -> F
            F(swap())
        end), [0]),
        (:(function run(::M.F)
            keep = () -> F
            F(swap())
        end), [0]),
        (:(function run(::Vector{F})
            keep = () -> F
            F(swap())
        end), [:([0])]),
        (:(function run(x::F)
            keep = () -> F
            F(swap() + x)
        end), [0]),
        (:(function run(x::F = 0)
            keep = () -> F
            F(swap() + x)
        end), []),
        (:(function run((a, b)::Tuple{F, F})
            keep = () -> (a, F)
            F(swap() + a + b)
        end), [:((0, 0))]),
        (:(function run(; k::F = 0)
            keep = () -> F
            F(swap() + k)
        end), []),
        # A named argument still binds the called name.
        (:(function run(F::Type)
            keep = () -> F
            F(swap())
        end), [:Int])
    )
        native = annotated(definition, arguments, nothing)
        @test annotated(definition, arguments, typed_call) === native
    end
end

@testset "top-level struct definitions keep enclosing call scopes analyzable" begin
    struct_advices = [
        @AdviceBeforeWithArgs(:typed, jp -> :((refs, info) -> push!(events, :before))),
        @AdviceBeforeWithArgs(:mutable, jp -> :((refs, info) -> push!(events, :before))),
        @AdviceAfterWithArgs(:typed, jp -> :((refs, info) -> push!(events, :after))),
        @AdviceAroundWithArgs(jp -> :((p, refs, info) -> begin
            push!(events, :enter)
            v = p()
            push!(events, :leave)
            v
        end))
    ]
    prelude = quote
        events = Any[]
        mark(x) = (push!(events, (:arg, x)); x)
        probe_impl(x; k = 0) =
            (push!(events, (:probe, x, k)); x isa Symbol && error(x); (x, k))
        other_impl(x; k = 0) = (push!(events, (:other, x, k)); (x, -k))
        probe = probe_impl
        swap() = (global probe = other_impl; 1)
    end
    # `macroexpand` leaves a `:toplevel` expression unexpanded, so expand each
    # statement; `:toplevel` lets the program define a module.
    struct_source(owner, body) =
        Expr(:toplevel, (macroexpand(owner, a) for a in (prelude.args..., body.args...))...)
    function struct_program(body, advice)
        owner = Module(gensym(:StructScope))
        Core.eval(owner, :(events = Any[]))
        source = struct_source(owner, body)
        value = try
            output =
                isnothing(advice) ? source :
                weave(
                    source,
                    [Aspect(@PointcutCallFunction(:probe), advice)];
                    call_scope = :complete
                )
            Core.eval(owner, output)
            r = Base.invokelatest(Core.eval, owner, :(run()))
            (r, typeof(r))
        catch err
            (typeof(err), sprint(showerror, err))
        end
        events = Base.invokelatest(getfield, owner, :events)
        (value, filter(e -> e isa Tuple, events), count(e -> e isa Symbol, events))
    end
    bodies = [
        # The reported program: a keyword call after an unrelated struct.
        quote
            struct Box
                v::Vector{Int}
            end
            b() = probe(1; k = 2)
            run() = b()
        end,
        quote
            struct Box
                v::Vector{Int}
            end
            run() = probe(mark(3))
        end,
        quote
            mutable struct Cell{T}
                value::T
                Cell(value::T) where {T} = new{T}(value)
            end
            run() = (c = Cell(4); probe(mark(c.value); k = mark(5)))
        end,
        quote
            Base.@kwdef struct Options
                width::Int = 6
            end
            run() = probe(Options().width; k = mark(7))
        end,
        # A struct body opens its own scope: its `probe` is not the global one.
        quote
            struct Shadow
                x::Int
                if true
                    probe = identity
                end
            end
            run() = probe(mark(8); k = 1)
        end,
        quote
            module Inner
            struct Box
                v::Int
            end
            end
            run() = probe(mark(:raised); k = 9)
        end,
        # A global callee reassigned by an operand keeps its native read time.
        quote
            struct Box
                v::Int
            end
            run() = probe(swap(); k = mark(12))
        end
    ]
    for body in bodies, advice in struct_advices
        native = struct_program(body, nothing)
        woven = struct_program(body, advice)
        @test woven[1] == native[1]
        @test woven[2] == native[2]
        @test woven[3] > 0
    end
    rejected(body) =
        try
            weave(
                struct_source(Main, body),
                [Aspect(@PointcutCallFunction(:probe), first(struct_advices))];
                call_scope = :complete
            )
            nothing
        catch err
            sprint(showerror, err)
        end
    # Calls inside a struct definition stay rejected with a specific reason.
    for body in (quote
        struct Box
            v::Int
            Box(x) = new(probe(x; k = 1)[1])
        end
    end, quote
        struct Box
            v::Int
            if true
                probe(mark(1); k = 1)
            end
        end
    end)
        message = rejected(body)
        @test !isnothing(message) && occursin("inside a struct definition", message)
    end
    # A struct in a local scope still hides that scope's bindings.
    message = rejected(quote
        let a = 1
            struct Box
                v::Int
            end
            g(y) = probe(y)
            g(a)
        end
    end)
    @test !isnothing(message) &&
          occursin("unsupported binding or expansion construct", message)
end

struct ScopeRaisingOperand
    err::Exception
end
AspectWeaver.Weaving.call_inert_operand(x::ScopeRaisingOperand) = throw(x.err)

@testset "fatal exceptions in call frame timing" begin
    weaving(err) = weave(
        :(f($(ScopeRaisingOperand(err)))),
        [Aspect(@PointcutCallFunction(:f), @AdviceAround(jp -> :(nothing)))]
    )
    @test_throws InterruptException weaving(InterruptException())
    err = try
        weaving(ErrorException("timing failed"))
    catch caught
        caught
    end
    @test err isa ArgumentError
    @test occursin("timing failed", sprint(showerror, err))
end

@testset "strict=false reports call timing rejections and weaves the other hits" begin
    prelude = quote
        events = Any[]
        always(_...) = true
        mark(x) = (push!(events, (:arg, x)); x)
        target(x) = (push!(events, (:target, x)); x + 1)
        kept(x) = (push!(events, (:kept, x)); 2x)
    end
    # Each target call is rejected by the call evaluation timing check for one reason.
    cases = [
        (:fragment, "unknown enclosing scope", quote
            (target(mark(1)), kept(10))
        end),
        (:complete, "calls inside a struct definition", quote
                struct Cell
                    v::Any
                    Cell(x) = new(target(x))
                end
                (Cell(1).v, kept(10))
            end),
        (
            :complete,
            "unsupported binding or expansion construct",
            quote
                r = try
                    target(mark(1))
                catch
                end
                (r, kept(10))
            end
        ),
        (
            :complete,
            "unsupported binding or expansion construct",
            quote
                let y = 1
                    @noinline(identity(0))
                    (target(mark(y)), kept(10))
                end
            end
        )
    ]
    target_pc = @PointcutCallFunction(:target)
    # Fragment input audits free names of generated Advice, so Advice embeds its log.
    framed_log = Any[]
    kept_pc = @PointcutCallFunction(:kept)
    framed = [
        Aspect(
            target_pc,
            @AdviceBeforeWithArgs(
                :typed,
                _ -> :((refs, info) -> $(push!)($framed_log, :framed))
            )
        ),
        Aspect(
            target_pc,
            @AdviceAfterWithArgs(
                :mutable,
                _ -> :((refs, info) -> $(push!)($framed_log, :framed))
            )
        ),
        Aspect(
            target_pc,
            @AdviceAround(_ -> :(p -> ($(push!)($framed_log, :framed); p())))
        ),
        Aspect(
            target_pc,
            @AdviceAroundWithArgs(
                _ -> :((p, refs, info) -> begin
                    $(push!)($framed_log, :framed)
                    p(info.args, info.kargs)
                end)
            )
        ),
        Aspect(
            target_pc & RuntimeIf(:always),
            @AdviceBefore(_ -> :(() -> $(push!)($framed_log, :framed)))
        ),
        # The control-flow entry at the target call needs its call frame.
        Aspect(
            kept_pc & CFlow(target_pc),
            @AdviceBefore(_ -> :(() -> $(push!)($framed_log, :framed)))
        )
    ]
    # Advice without a call frame at the rejected call and Advice at another call.
    kept_log = Any[]
    others = [
        Aspect(target_pc, @AdviceBefore(_ -> :(() -> push!(events, :plain)))),
        Aspect(
            kept_pc,
            @AdviceBeforeWithArgs(
                :typed,
                _ -> :((refs, info) -> $(push!)($kept_log, info.args))
            )
        )
    ]
    function program(body, aspects = nothing; scope = :complete, kwargs...)
        owner = Module(gensym(:TimingRejection))
        source = Expr(:block, prelude.args..., body.args...)
        output =
            isnothing(aspects) ? source :
            weave(source, aspects; call_scope = scope, kwargs...)
        value = try
            r = Core.eval(owner, output)
            (r, typeof(r))
        catch err
            (typeof(err), sprint(showerror, err))
        end
        (value, Base.invokelatest(getfield, owner, :events))
    end
    advice_event(e) = e === :plain
    for (scope, reason, body) in cases, (i, aspect) in enumerate(framed)
        native = program(body)
        aspects = [aspect, others...]
        records = WeaveDiagnostic[]
        empty!(kept_log)
        empty!(framed_log)
        woven = try
            program(body, aspects; scope, strict = false, diagnostics = records)
        catch err
            (typeof(err), sprint(showerror, err))
        end
        @test woven isa Tuple{Tuple, Vector{Any}}
        woven isa Tuple{Tuple, Vector{Any}} || continue
        @test woven[1] == native[1]
        @test filter(!advice_event, woven[2]) == native[2]
        @test isempty(framed_log)
        @test count(==(:plain), woven[2]) == 1
        @test kept_log == [(10,)]
        skipped = filter(r -> r.kind == :unsupported, records)
        @test length(skipped) == 1
        if length(skipped) == 1
            record = only(skipped)
            @test record.aspect_index == 1
            @test occursin(reason, record.message)
            @test occursin("call_scope=:complete", record.message)
            @test length(record.locations) == 1
            @test record.exception isa ArgumentError
        end
        matched = filter(r -> r.kind == :matched && r.aspect_index == 1, records)
        # A rejected control-flow entry leaves its guarded hit woven.
        @test only(matched).applied_count == (i == length(framed) ? 1 : 0)
        # Without a diagnostics array the skip is logged.
        @test_logs (:warn, Regex(reason)) match_mode = :any weave(
            Expr(:block, prelude.args..., body.args...),
            aspects;
            call_scope = scope,
            strict = false
        )
        # strict=true keeps the emit rejection.
        strict_records = WeaveDiagnostic[]
        err = try
            weave(
                Expr(:block, prelude.args..., body.args...),
                aspects;
                call_scope = scope,
                diagnostics = strict_records
            )
            nothing
        catch caught
            caught
        end
        @test err isa ArgumentError
        @test occursin(reason, sprint(showerror, err))
        @test any(r -> r.kind == :unsupported && isempty(r.locations), strict_records)
    end
end

@testset "strict=false reports generated Advice capture audit rejections" begin
    prelude = quote
        events = Any[]
        target(x) = (push!(events, (:target, x)); x + 1)
        kept(x) = (push!(events, (:kept, x)); 2x)
    end
    body = quote
        (target(1), kept(10))
    end
    target_pc = @PointcutCallFunction(:target)
    kept_pc = @PointcutCallFunction(:kept)
    log = Any[]
    calls = Dict{Symbol, Int}()
    counted(name, code) = _ -> (calls[name] = get(calls, name, 0) + 1; code)
    # Each generated Advice is rejected by the capture audit for one reason.
    cases = [
        (
            :fragment,
            "unbound generated name push!",
            :((refs, info) -> push!(events, :rejected))
        ),
        (
            :fragment,
            "unsupported generated syntax macrocall",
            :((refs, info) -> @noinline($(push!)($log, :rejected)))
        ),
        (
            :complete,
            "unanalyzed binding/expansion construct",
            :((refs, info) -> @noinline($(push!)($log, :rejected)))
        )
    ]
    same = Aspect(
        target_pc,
        @AdviceAfterWithArgs(
            :typed,
            counted(:same, :((refs, info) -> $(push!)($log, (:same, info.args))))
        )
    )
    other = Aspect(
        kept_pc,
        @AdviceBeforeWithArgs(
            :typed,
            counted(:other, :((refs, info) -> $(push!)($log, (:other, info.args))))
        )
    )
    function program(aspects = nothing; scope = :fragment, kwargs...)
        owner = Module(gensym(:AuditRejection))
        source = Expr(:block, prelude.args..., body.args...)
        output =
            isnothing(aspects) ? source :
            weave(source, aspects; call_scope = scope, kwargs...)
        value = Core.eval(owner, output)
        (value, typeof(value), Base.invokelatest(getfield, owner, :events))
    end
    native = program()
    position = only(
        select_joinpoints(Expr(:block, prelude.args..., body.args...), target_pc).occurrences
    ).location.position
    for (scope, reason, code) in cases, layout in (:alone, :first, :second)
        rejected =
            Aspect(target_pc, @AdviceBeforeWithArgs(:typed, counted(:rejected, code)))
        aspects =
            layout === :alone ? [rejected, other] :
            layout === :first ? [rejected, same, other] : [same, rejected, other]
        rejected_index = layout === :second ? 2 : 1
        records = WeaveDiagnostic[]
        empty!(log)
        empty!(calls)
        woven = try
            program(aspects; scope, strict = false, diagnostics = records)
        catch err
            (typeof(err), sprint(showerror, err))
        end
        @test woven == native
        # Each generator runs once, the rejected one included.
        @test calls[:rejected] == 1
        @test calls[:other] == 1
        @test get(calls, :same, 0) == (layout === :alone ? 0 : 1)
        @test !(:rejected in log)
        @test count(e -> e == (:other, (10,)), log) == 1
        @test count(e -> e == (:same, (1,)), log) == (layout === :alone ? 0 : 1)
        skipped = filter(r -> r.kind == :unsupported, records)
        @test length(skipped) == 1
        if length(skipped) == 1
            record = only(skipped)
            @test record.aspect_index == rejected_index
            @test record.advices == [:before]
            @test occursin(reason, record.message)
            @test occursin("AST position $position", record.message)
            @test length(record.locations) == 1
            @test only(record.locations).position == position
            @test !isnothing(only(record.locations).line)
            @test record.exception isa ArgumentError
        end
        applied(i) =
            only(filter(r -> r.kind == :matched && r.aspect_index == i, records)).applied_count
        @test applied(rejected_index) == 0
        @test all(i -> applied(i) == 1, setdiff(eachindex(aspects), rejected_index))
        # A call left without Advice is kept as written.
        layout === :alone && @test !preview_weave(
            Expr(:block, prelude.args..., body.args...),
            [rejected];
            call_scope = scope,
            strict = false
        ).changed
        # Without a diagnostics array the skip is logged.
        @test_logs (:warn, Regex(reason)) match_mode = :any weave(
            Expr(:block, prelude.args..., body.args...),
            aspects;
            call_scope = scope,
            strict = false
        )
        # strict=true keeps the emit rejection and its message.
        strict_records = WeaveDiagnostic[]
        empty!(calls)
        err = try
            weave(
                Expr(:block, prelude.args..., body.args...),
                aspects;
                call_scope = scope,
                diagnostics = strict_records
            )
            nothing
        catch caught
            caught
        end
        @test err isa ArgumentError
        @test startswith(
            sprint(showerror, err),
            "ArgumentError: Cannot preserve callee evaluation for target(1): "
        )
        @test occursin(reason, sprint(showerror, err))
        @test calls[:rejected] == 1
        @test any(r -> r.kind == :unsupported && isempty(r.locations), strict_records)
    end
end

@testset "Generator slots survive generation and Rewrite rejections at one call" begin
    pc = @PointcutCallFunction(:identity)
    generated = Tuple{Int, Symbol}[]
    executed = Symbol[]
    record(layer, kind, code) = (push!(generated, (layer, kind)); code)
    rejected_before = @AdviceBeforeWithArgs(
        _ -> record(1, :before, :((refs, info) -> @noinline(nothing)))
    )
    rejected_rewrite = @AdviceRewrite((_, ex) -> record(2, :around, :(break)))
    kept_before = @AdviceBeforeWithArgs(
        _ -> record(3, :before, :((refs, info) -> $(push!)($executed, :before)))
    )
    kept_rewrite = @AdviceRewrite((_, ex) -> record(3, :around, :($ex + 10)))
    aspects = [
        Aspect(pc, rejected_before),
        Aspect(pc, rejected_rewrite),
        Aspect(pc, kept_before & kept_rewrite)
    ]
    diagnostics = WeaveDiagnostic[]
    woven = weave(:(identity(1)), aspects; strict = false, diagnostics)
    @test generated == [(1, :before), (3, :before), (3, :around), (2, :around)]
    skipped = filter(d -> d.kind === :unsupported, diagnostics)
    @test getproperty.(skipped, :aspect_index) == [1, 2]
    @test getproperty.(skipped, :advices) == [[:before], [:around]]
    expected_position =
        only(select_joinpoints(:(identity(1)), pc).occurrences).location.position
    @test getproperty.(only.(getproperty.(skipped, :locations)), :position) ==
          fill(expected_position, 2)
    @test occursin("macrocall", skipped[1].message)
    @test occursin("break", skipped[2].message)
    matched = sort(filter(d -> d.kind === :matched, diagnostics); by = d -> d.aspect_index)
    @test getproperty.(matched, :applied_count) == [0, 0, 1]
    @test [(d.kind, d.aspect_index, d.applied_count, d.advices) for d in diagnostics] == [
        (:matched, 1, 0, [:before]),
        (:matched, 2, 0, [:around]),
        (:matched, 3, 1, [:before, :around]),
        (:unsupported, 1, 0, [:before]),
        (:unsupported, 2, 0, [:around])
    ]
    @test Core.eval(Module(gensym(:SeededLayers)), woven) == 11
    @test executed == [:before]
end

@testset "Cached Rewrite retains bindings after the last WithArgs layer is rejected" begin
    pc = @PointcutCallFunction(:identity)
    outer = Aspect(
        pc,
        @AdviceBeforeWithArgs(_ -> :((refs, info) -> $nothing)) &
        @AdviceRewrite((_, ex) -> :(break))
    )
    generated = Ref(0)
    inner = Aspect(pc, @AdviceRewrite((_, ex) -> begin
        generated[] += 1
        :($ex + 10)
    end))
    diagnostics = WeaveDiagnostic[]
    woven = weave(:(identity(1)), [outer, inner]; strict = false, diagnostics)
    @test generated[] == 1
    skipped = filter(d -> d.kind === :unsupported, diagnostics)
    @test getproperty.(skipped, :aspect_index) == [1]
    @test occursin("break", only(skipped).message)
    matched = sort(filter(d -> d.kind === :matched, diagnostics); by = d -> d.aspect_index)
    @test getproperty.(matched, :applied_count) == [0, 1]
    @test Core.eval(Module(gensym(:RemovedCallFrame)), woven) == 11
end

@testset "Rejected frame readers preserve surviving Rewrite evaluation" begin
    pc = @PointcutCallFunction(:target)
    outer = Aspect(
        pc,
        @AdviceBeforeWithArgs(_ -> :((refs, info) -> $nothing)) &
        @AdviceRewrite((_, ex) -> :(break))
    )
    for mode in (:single, :discard, :duplicate), throwing in (false, true)
        outcomes = []
        for rejected in (false, true)
            generated = Ref(0)
            before = Aspect(pc, @AdviceBefore(_ -> :(() -> push!(events, :before))))
            rewrite = Aspect(
                pc,
                @AdviceRewrite(
                    (_, ex) -> begin
                        generated[] += 1
                        mode === :discard ? :(
                            begin
                                11
                            end
                        ) : mode === :duplicate ? :($ex + $ex + 10) : :($ex + 10)
                    end
                )
            )
            source = quote
                function probe()
                    value = 0
                    result = target(
                        (push!(events, :operand); bad && error("operand"); value = 1);
                        k = (push!(events, :keyword); 2)
                    )
                    (result, value)
                end
            end
            aspects = rejected ? [outer, before, rewrite] : [before, rewrite]
            diagnostics = WeaveDiagnostic[]
            woven =
                weave(source, aspects; strict = false, diagnostics, call_scope = :complete)
            context = Module(gensym(:NativeRetry))
            Core.eval(context, :(const events = Symbol[]))
            Core.eval(context, :(const bad = $throwing))
            Core.eval(context, :(target(x; k) = (push!(events, :call); x)))
            Core.eval(context, woven)
            result = try
                Core.eval(context, :(probe()))
            catch err
                @test err isa ErrorException
                sprint(showerror, err)
            end
            events = Core.eval(context, :events)
            push!(outcomes, (result, copy(events)))
            @test generated[] == 1
            skipped = filter(d -> d.kind === :unsupported, diagnostics)
            matched = sort(
                filter(d -> d.kind === :matched, diagnostics);
                by = d -> d.aspect_index
            )
            @test getproperty.(matched, :applied_count) == (rejected ? [0, 1, 1] : [1, 1])
            if rejected
                @test getproperty.(skipped, :aspect_index) == [1]
                @test occursin("break", only(skipped).message)
            else
                @test isempty(skipped)
            end
        end
        @test outcomes[1] == outcomes[2]
        result, events = outcomes[2]
        expected =
            mode === :discard ? [:before] :
            throwing ? [:before, :operand] :
            mode === :duplicate ?
            [:before, :operand, :keyword, :call, :operand, :keyword, :call] :
            [:before, :operand, :keyword, :call]
        @test events == expected
        @test result == (
            mode === :discard ? (11, 0) :
            throwing ? "operand" : mode === :duplicate ? (12, 1) : (11, 1)
        )
    end

    # Extracting internal fragments cannot restore a complete native call; all
    # generated frame bindings, including the literal-power binding, must survive.
    for mode in (:arguments, :literal, :mixed, :quoted)
        selected = mode === :literal ? @PointcutCallFunction(:^) : pc
        rejected = Aspect(
            selected,
            @AdviceBeforeWithArgs(_ -> :((refs, info) -> $nothing)) &
            @AdviceRewrite((_, ex) -> :(break))
        )
        generated = Ref(0)
        rewrite = Aspect(
            selected,
            @AdviceRewrite(
                (_, ex) -> begin
                    generated[] += 1
                    mode === :literal ? :($(ex.args[3]) isa Val{2} ? 11 : 0) :
                    mode === :mixed ? :($ex + first($(last(ex.args).args[1])) + 9) :
                    mode === :quoted ?
                    Expr(:block, Expr(:quote, last(ex.args).args[1]), 11) :
                    Expr(:call, :+, Expr(:call, ex.args[1], ex.args[3]), 10)
                end
            )
        )
        diagnostics = WeaveDiagnostic[]
        source = mode === :literal ? :(2 ^ 2) : :(target((push!(events, :operand); 1)))
        woven = weave(
            source,
            [rejected, rewrite];
            strict = false,
            diagnostics,
            call_scope = :complete
        )
        context = Module(gensym(:FragmentRetry))
        Core.eval(context, :(const events = Symbol[]))
        Core.eval(context, :(target(x) = x))
        @test Core.eval(context, woven) == 11
        @test Core.eval(context, :events) == (mode in (:literal, :quoted) ? [] : [:operand])
        @test generated[] == 1
        @test getproperty.(
            filter(d -> d.kind === :unsupported, diagnostics),
            :aspect_index
        ) == [1]
        matched =
            sort(filter(d -> d.kind === :matched, diagnostics); by = d -> d.aspect_index)
        @test getproperty.(matched, :applied_count) == [0, 1]
    end
end

@testset "specialization-annotated parameters bind method locals" begin
    # Analysis of the method `g` written in `probe`, which has its own `x`.
    function annotated_scope(definition)
        source = Meta.parse(
            "function probe(); x = identity; $definition; x((x = newx; 1)); g(0); end"
        )
        owners = AspectWeaver.Weaving.call_scope_analysis(source)
        method = only(
            filter(
                ex ->
                    ex_head_in(ex, (:function, :(=))) &&
                    Meta.isexpr(ex.args[1], :call) &&
                    ex.args[1].args[1] === :g,
                collect(keys(owners))
            )
        )
        scope = owners[method.args[2]]
        probe = scope.parent
        (AspectWeaver.Weaving.call_binding_owner(scope, :x) === scope, :x in probe.captured)
    end
    ex_head_in(ex, heads) = ex isa Expr && ex.head in heads
    for (definition, expected) in (
        ("g(x) = x", (true, false)),
        ("g(@nospecialize(x)) = x", (true, false)),
        ("g(Base.@nospecialize(x::Int)) = x", (true, false)),
        ("g(@specialize(x)) = x", (true, false)),
        ("function g(@nospecialize(x)); x; end", (true, false)),
        ("g(@nospecialize(x...)) = x", (true, false)),
        # A default inside or outside the annotation, as an unannotated one,
        # does not capture `probe`'s `x` unless it reads it.
        ("g(x = 1) = x", (true, false)),
        ("g(@nospecialize(x = 1)) = x", (true, false)),
        ("g(Base.@specialize(x::Int = 1)) = x", (true, false)),
        ("function g(@nospecialize(x = 1)); x; end", (true, false)),
        ("g(@nospecialize(x) = 1) = x", (true, false)),
        ("g(@nospecialize(y = x)) = y", (false, true)),
        ("g(y = x) = y", (false, true))
    )
        @test annotated_scope(definition) == expected
    end
    # On the runtimes that read an uncaptured local callee after its operands, the
    # method's own `x` does not capture `probe`'s, so the weave keeps that read.
    # Default expressions are analyzed, annotated or not: `y = x` reads and
    # captures `probe`'s `x`, which is then read before its operands.
    noop = @AdviceBeforeWithArgs(:mutable, jp -> :((refs, info) -> nothing))
    for (definition, refused) in (
        ("g(x) = x", false),
        ("g(@nospecialize(x)) = x", false),
        ("g(@nospecialize(x = 1)) = x", false),
        ("g(@nospecialize(x) = 1) = x", false),
        ("g(x = 1) = x", false),
        ("g(@nospecialize(y = x)) = y", false),
        ("g(y = x) = y", false),
        # A `where` on the signature stays unanalyzed.
        ("g(y = x) where {T} = y", true)
    )
        text =
            "begin oldx(v) = (:old, v); newx(v) = (:new, v); " *
            "function probe(); x = oldx; $definition; " *
            "(x((x = newx; 1)), g(0)); end; probe(); end"
        owner = Module(gensym(:AnnotatedScope))
        native = Core.eval(owner, Meta.parse(text))
        woven = try
            weave(
                Meta.parse(text),
                [Aspect(@PointcutCallFunction(:x), noop)];
                call_scope = :complete
            )
        catch err
            err
        end
        @test (woven isa ArgumentError) == refused
        refused || @test Core.eval(owner, woven) == native
    end
end

@testset "complete call scopes analyze default argument expressions" begin
    # Julia evaluates each default in a method of the closure, not in the body
    # method: an outer local that a default reads, assigns or closes over is
    # captured, earlier parameters are visible, and a later parameter's or a
    # destructured name is the outer binding.
    init = """
    events = Any[]
    h1(v) = (push!(events, :h1); (:h1, v))
    h2(v) = (push!(events, :h2); (:h2, v))
    oldf(v) = (push!(events, :old); (:old, v))
    newf(v) = (push!(events, :new); (:new, v))
    mark(v) = (push!(events, :arg); v)
    t(tag, v) = (push!(events, tag); v)
    """
    outer(definition, use = "g()") =
        "function caller(); x = h1; $definition; " *
        "r = x(begin x = h2; mark(1) end); (r, $use); end; caller()"
    # Functions from the native and woven modules compare by name.
    normalize(v::Function) = nameof(v)
    normalize(v::Union{Tuple, AbstractVector}) = map(normalize, v)
    normalize(v) = v
    function run_text(source)
        owner = Module(gensym(:DefaultScope))
        Core.eval(owner, Meta.parse("begin\n$init\nend"))
        value = Core.eval(owner, source)
        (normalize(value), copy(Core.eval(owner, :events)))
    end
    call_advices = (
        @AdviceBeforeWithArgs(:mutable, jp -> :((refs, info) -> 0)),
        @AdviceAroundWithArgs(jp -> :((p, refs, info) -> p()))
    )
    update_advices = (
        @AdviceBeforeWithArgs(:mutable, jp -> :((refs, value, op) -> 0)),
        @AdviceBeforeWithArgs(:typed, jp -> :((refs, value, op) -> 0))
    )
    accepted = [
        # An outer local read by a default, inside or outside an annotation.
        outer("g(y = x) = y") => :x,
        outer("g(@nospecialize(y = x)) = y") => :x,
        outer("g(@nospecialize(y) = x) = y") => :x,
        outer("g(; y = x) = y") => :x,
        outer("g(y = x(0)) = y") => :x,
        outer("g(; y = x(0)) = y") => :x,
        outer("g(y = let z = x; z end) = y") => :x,
        outer("g = (y = x) -> y") => :x,
        outer("g = function (y = x); y; end") => :x,
        # A closure in a default captures the outer local.
        outer("g(y = () -> x) = y()", "g()(0)") => :x,
        outer("g(; y = () -> x) = y()", "g()(0)") => :x,
        # A default assigns the outer local.
        outer("g(y = (x = h2; 1)) = y") => :x,
        # Earlier parameters, plain or annotated, and simple defaults leave the
        # outer local uncaptured.
        outer("g(a, y = a) = y", "g(0)") => :x,
        outer("g(a; y = a) = y", "g(0)") => :x,
        outer("g(a = 1; y = a) = y") => :x,
        outer("g(@nospecialize(a), y = a) = y", "g(0)") => :x,
        outer("g(a, @nospecialize(y = () -> a)) = y()", "g(0)") => :x,
        outer("g(a = 1, y = () -> a) = y()") => :x,
        outer("g(xs...; y = xs) = y", "g(0)") => :x,
        outer("g(y = 1) = y") => :x,
        outer("g(y::Any = 1) = y") => :x,
        outer("g(; y = 1, z = y) = z") => :x,
        outer("g(; y = (w = 1; w), z = x) = z") => :x,
        outer("g(y = 1; x = 2) = x") => :x,
        outer("g(x = 1) = x") => :x,
        # A later parameter's, the own parameter's, a body local's or a
        # destructured name in a default is the outer local.
        outer("g(y = x, x = 1) = y") => :x,
        outer("g(; y = x, x = 1) = y") => :x,
        outer("g(y = x; x = 1) = y") => :x,
        outer("g(x = x) = x") => :x,
        outer("g(; x = x) = x") => :x,
        outer("function g(y = x); local x = 3; y; end") => :x,
        outer("function g(y = x); x = 3; y; end") => :x,
        outer("g((a, x), y = x) = y", "g((0, 2))") => :x,
        outer("g((a, x); y = x) = y", "g((0, 2))") => :x,
        # The callee is a parameter or local of the method with defaults. A
        # default's closure or assignment acts in another method than the body.
        "function run(f = oldf); f((f = newf; mark(1))); end; run()" => :f,
        "function run(; f = oldf); f((f = newf; mark(1))); end; run()" => :f,
        "function run(f; k = 1); f((f = newf; mark(k))); end; run(oldf)" => :f,
        "function run(f = oldf; k = 1); f((f = newf; mark(k))); end; run()" => :f,
        "function run(; f = oldf, k = 1); f((f = newf; mark(k))); end; run()" => :f,
        "function run(f, g = () -> f); (f((f = newf; mark(1))), g()); end; run(oldf)" =>
            :f,
        "function run(f; g = () -> f); (f((f = newf; mark(1))), g()); end; run(oldf)" =>
            :f,
        "function run(; f = oldf, g = () -> f); (f((f = newf; mark(1))), g()); end; run()" =>
            :f,
        "function run(f, k = (f = newf; 1)); f((f = h1; mark(k))); end; run(oldf)" =>
            :f,
        "function run(f; k = (f = newf; 1)); f((f = h1; mark(k))); end; run(oldf)" =>
            :f,
        "function run(f; g = () -> f, k = (f = newf; 1)); " *
        "(f((f = h1; mark(k))), g()); end; run(oldf)" => :f,
        "function run(f, g = (f = newf; () -> f)); " *
        "(f((f = h1; mark(1))), g()); end; run(oldf)" => :f,
        "function run(f; k = (f = newf; 1)); f(mark(k)); end; run(oldf)" => :f,
        "function run(y = 1); f = oldf; f((f = newf; mark(y))); end; run()" => :f,
        "function run(f = oldf); k = () -> f; (f((f = newf; mark(1))), k()); end; run()" =>
            :f,
        "run = function (f = oldf); f((f = newf; mark(1))); end; run()" => :f,
        # An update operator on Julia 1.10: one captured through a default is read
        # before the old value, an uncaptured one after the right-hand side.
        "function work(y = 0); var\"+\" = Base.:+; x = 10; " *
        "x += begin var\"+\" = Base.:-; t(:rhs, 3) end; x; end; work()" => :update,
        "function work(var\"+\" = Base.:+); x = 10; " *
        "x += begin var\"+\" = Base.:-; t(:rhs, 3) end; x; end; work()" => :update,
        "function work(); var\"+\" = Base.:+; g(y = var\"+\") = y; x = 10; " *
        "x += begin var\"+\" = Base.:-; t(:rhs, 3) end; (x, g()(1, 1)); end; work()" =>
            :update,
        "function work(); var\"+\" = Base.:+; g(y = 1) = y; x = 10; " *
        "x += begin var\"+\" = Base.:-; t(:rhs, 3) end; (x, g()); end; work()" =>
            :update
    ]
    for (source, target) in accepted
        native = run_text(Meta.parse(source))
        update = target === :update
        selector =
            update ? @PointcutUpdateAssignment(:x) : PC(:call_function; pattern = target)
        for advice in (update ? update_advices : call_advices)
            woven = try
                weave(Meta.parse(source), [Aspect(selector, advice)]; call_scope = :complete)
            catch err
                err
            end
            @test !(woven isa Exception) && run_text(woven) == native
        end
    end
    # Forms whose defaults are not modeled stay refused: a comprehension, a macro
    # call, a `local` or `global` declaration directly in a default, and a
    # return type or `where` on the signature.
    refused = (
        outer("g(y = [x for _ in 1:1]) = y"),
        outer("g(y = @inline(x)) = y"),
        outer("g(y = (local x = 5; x), z = x) = z"),
        outer("g(; y = (local x = 5; x), z = x) = z"),
        outer("g(y = (global x2 = 5; x)) = y"),
        outer("g(y = 1)::Any = y"),
        outer("g(y = x) where {T} = y")
    )
    for source in refused, advice in call_advices
        @test_throws ArgumentError weave(
            Meta.parse(source),
            [Aspect(@PointcutCallFunction(:x), advice)];
            call_scope = :complete
        )
    end
end

@testset "generated Advice at non-call joinpoints is audited for unframed callee captures" begin
    # Julia 1.10 reads an uncaptured local callee after its operands. A closure
    # that generated Advice adds at another joinpoint can box that callee and move
    # the read; the weave must keep the native result or refuse.
    init = quote
        events = Any[]
        oldf(v) = (push!(events, :old); (:old, v))
        newf(v) = (push!(events, :new); (:new, v))
    end
    source = quote
        function caller()
            f = oldf
            g(y = 1) = y
            z = 1
            r = f((f = newf; 1))
            (r, g(), z)
        end
    end
    function run_program(ex)
        owner = Module(gensym(:NonCallAudit))
        Core.eval(owner, init)
        Core.eval(owner, ex)
        value = Base.invokelatest(Base.invokelatest(getfield, owner, :caller))
        (value, copy(Base.invokelatest(getfield, owner, :events)))
    end
    native = run_program(source)
    default_pc = PC(:default_argument)
    assignment_pc = PC(:assignment; pattern = :z)
    inner_pc = PC(:execution_function; pattern = :g)
    capturing = [
        (default_pc, @AdviceBefore(jp -> :(() -> (f; 0)))),
        (assignment_pc, @AdviceBefore(jp -> :(() -> (f; 0)))),
        (assignment_pc, @AdviceAfter(jp -> :(() -> (f; 0)))),
        (inner_pc, @AdviceBefore(jp -> :(() -> (f; 0)))),
        (inner_pc, @AdviceAfter(jp -> :(() -> (f; 0)))),
        (inner_pc, @AdviceAround(jp -> :((proceed, args...) -> (f; proceed(args...)))))
    ]
    for (pc, advice) in capturing, scope in (:complete, :fragment)
        woven = try
            weave(source, [Aspect(pc, advice)]; call_scope = scope)
        catch err
            err
        end
        @test woven isa ArgumentError || run_program(woven) == native
        if woven isa ArgumentError
            @test occursin("may capture f", sprint(showerror, woven))
        end
    end
    # Advice that reads no binding of an unframed callee is woven as before.
    record = :(() -> push!(events, :advice))
    for scope in (:complete, :fragment)
        for pc in (default_pc, assignment_pc, inner_pc)
            for code in (:(() -> 0), :(() -> (oldf; 0)), record)
                woven = weave(
                    source,
                    [Aspect(pc, @AdviceBefore(jp -> code))];
                    call_scope = scope
                )
                value, events = run_program(woven)
                @test value == native[1]
                @test filter(!=(:advice), events) == native[2]
                @test count(==(:advice), events) == (code === record ? 1 : 0)
            end
        end
        # At the outer function the generated `f` is the global, not the local.
        @test weave(
            source,
            [
                Aspect(
                    PC(:execution_function; pattern = :caller),
                    @AdviceBefore(jp -> :(() -> (f; 0)))
                )
            ];
            call_scope = scope
        ) isa Expr
    end
end

@testset "call scope errors name the blocking construct and a workaround" begin
    guarded = Aspect(
        @PointcutCallFunction(:target) & CFlow(@PointcutExecutionFunction(:drain)),
        @AdviceBefore(_ -> :(() -> nothing))
    )
    message(body; kwargs...) =
        try
            weave(body, [guarded]; call_scope = :complete, kwargs...)
            nothing
        catch err
            sprint(showerror, err)
        end
    here = basename(@__FILE__)
    spawned = quote
        target(x) = x
        drain() = target(worker)
        worker = Threads.@spawn nothing
    end
    text = message(spawned)
    @test !isnothing(text)
    @test occursin("unsupported binding or expansion construct in enclosing scope", text)
    @test occursin("macro call Threads.@spawn at ", text)
    @test occursin(r"at \S+:\d+", text) && occursin("$(here):", text)
    @test occursin("macroexpand", text)
    @test occursin("remove", text)
    shown = message(quote
        target(x) = x
        drain() = target(worker)
        worker = @show 1
    end)
    @test occursin("macro call @show at ", shown)
    @test occursin("macro call @show", message(quote
        target(x) = x
        drain() = target(y)
        @show 1
    end))
    @test occursin("try block", message(quote
        target(x) = x
        drain() =
            let y = 1
                r = try
                    target(y)
                catch
                end
                r
            end
    end))
    @test occursin("call to eval", message(quote
        target(x) = x
        drain() =
            let y = 1
                eval(:z)
                target(y)
            end
    end))
    # The same blocked call under strict=false is a diagnostic with the same text.
    records = WeaveDiagnostic[]
    @test weave(
        spawned,
        [guarded];
        call_scope = :complete,
        strict = false,
        diagnostics = records
    ) isa Expr
    @test any(
        r ->
            occursin("macro call Threads.@spawn", r.message) &&
            occursin("macroexpand", r.message),
        records
    )
    # The decision is unchanged: the expanded program and a call of an inert
    # operand still weave.
    @test weave(macroexpand(@__MODULE__, spawned), [guarded]; call_scope = :complete) isa
          Expr
    @test isnothing(message(quote
        target(x) = x
        drain() = target(1)
        worker = Threads.@spawn nothing
    end))
    # A struct body keeps its own message.
    boxed = message(quote
        target(x) = x
        struct Cell
            v::Any
            Cell(x) = new(target(x))
        end
    end)
    @test occursin(
        "calls inside a struct definition, including inner constructors, are not analyzed. Pass",
        boxed
    )
    @test !occursin("macroexpand", boxed)
    # Fragment Advice with an unbound name points at value interpolation and
    # complete input.
    unbound = Aspect(
        @PointcutCallFunction(:identity),
        @AdviceBeforeWithArgs(_ -> :((refs, args) -> nothing))
    )
    fragment = try
        weave(:(identity(3)), [unbound])
        nothing
    catch err
        sprint(showerror, err)
    end
    @test occursin("unbound generated name nothing", fragment)
    @test occursin("\$nothing", fragment)
    @test occursin("or weave the complete program with call_scope=:complete", fragment)
    # Both workarounds weave.
    embedded = Aspect(
        @PointcutCallFunction(:identity),
        @AdviceBeforeWithArgs(_ -> :((refs, args) -> $nothing))
    )
    @test Core.eval(Module(gensym(:Embedded)), weave(:(identity(3)), [embedded])) == 3
    @test weave(:(identity(3)), [unbound]; call_scope = :complete) isa Expr
end

@testset "Unsafe scope propagation preserves first reasons and roots" begin
    W = AspectWeaver.Weaving
    for first_reason in (:eval, :include), parent_unsafe in (false, true)
        leaf = Expr(:block, Expr(:call, first_reason, :x))
        parent = Expr(:block, :(identity(x)), Expr(:let, Expr(:block), leaf))
        parent_unsafe && pushfirst!(parent.args, :(eval(y)))
        outer = Expr(:block, Expr(:let, Expr(:block), parent))
        sibling = Expr(:block, :(identity(x)))
        module_body = Expr(:block, Expr(:let, Expr(:block), sibling))
        source = Expr(
            :block,
            Expr(:let, Expr(:block), outer),
            Expr(:module, true, :Separate, module_body)
        )
        owners = W.call_scope_analysis(source)
        @test owners[leaf].unsafe
        @test owners[leaf].unsafe_reason == "call to $first_reason"
        expected = parent_unsafe ? "call to eval" : "call to $first_reason"
        @test owners[parent].unsafe_reason == expected
        @test owners[outer].unsafe_reason == expected
        @test owners[outer].unsafe
        @test !owners[source].unsafe
        @test !owners[module_body].unsafe
        @test !owners[sibling].unsafe
    end
    # The first unsafe sibling propagates its reason through shared safe ancestors.
    left = Expr(:block, :(eval(x)))
    right = Expr(:block, :(include(path)))
    outer = Expr(:block, Expr(:let, Expr(:block), left), Expr(:let, Expr(:block), right))
    owners = W.call_scope_analysis(Expr(:let, Expr(:block), outer))
    @test owners[outer].unsafe_reason == "call to eval"
    @test owners[left].unsafe_reason == "call to eval"
    @test owners[right].unsafe_reason == "call to include"
end

@testset "Repeated rejected hits retain first attributed locations" begin
    W = AspectWeaver.Weaving
    calls = Expr(:block, [:(@attr tracked target($i)) for i = 1:64]...)
    source = Expr(:block, :(target(x) = x), calls)
    advice = @AdviceBeforeWithArgs(:typed, _ -> :((refs, info) -> @noinline(nothing)))
    aspects = [Aspect(PC(:call_function; pattern = :target), advice)]
    records = WeaveDiagnostic[]
    output = weave(source, aspects; strict = false, diagnostics = records)
    @test Core.eval(Module(gensym(:RejectedHits)), output) == 64
    rejected = filter(record -> record.kind == :unsupported, records)
    @test length(rejected) == 64
    @test all(record -> only(record.locations).attributes == [:tracked], rejected)
    matched = only(filter(record -> record.kind == :matched, records))
    @test matched.selected_count == 64 && matched.applied_count == 0
    @test Set(only(record.locations).position for record in rejected) ==
          Set(location.position for location in matched.locations)
    sites = Ref{Any}(nothing)
    context = W.DiagnosticContext(WeaveDiagnostic[], false, false, nothing)
    prepared = W.prepare_source(source, "", W.aj_macros_to_expand)
    W.weaver(aspects; context, emit_sites = sites)(prepared)
    tables = sites[]
    @test isnothing(tables.reverse_positions[])
    @test isnothing(tables.record_locations[])
    position, aiset = first(tables.selected)
    index = tables.record_indices[1]
    locations = context.records[index].locations
    first_location = W.JoinPointLocation(position, "first.jl", 10, [:first])
    pushfirst!(locations, W.JoinPointLocation(position, "second.jl", 20, [:second]))
    pushfirst!(locations, first_location)
    W.rejected_hit!(context, tables, aspects, aiset, 1, ArgumentError("rejected"))
    @test only(last(context.records).locations) === first_location
    reverse = tables.reverse_positions[]
    W.rejected_hit!(context, tables, aspects, aiset, 1, ArgumentError("rejected again"))
    @test tables.reverse_positions[] === reverse
    @test only(last(context.records).locations) === first_location
end

@testset "Framed calls reject outer returns from AST Advice" begin
    source = quote
        target() = 1
        function caller()
            target()
            99
        end
        caller()
    end
    pc = PC(:call_function; pattern = :target)
    front = @AdviceAppendFront(jp -> :(return 7))
    ordinary = @AdviceBefore(jp -> :(() -> nothing))
    for advice in (front, front & ordinary)
        @test Core.eval(
            Module(gensym(:ReturnTarget)),
            weave(source, [Aspect(pc, advice)]; call_scope = :complete)
        ) == 7
    end
    frames = (
        @AdviceBeforeWithArgs(jp -> :((refs, info) -> nothing)),
        @AdviceBeforeWithArgs(:typed, jp -> :((refs, info) -> nothing)),
        @AdviceAfterReturningWithArgs(jp -> :((v, refs, info) -> nothing)),
        @AdviceAround(jp -> :(proceed -> proceed()))
    )
    asts = (
        front,
        @AdviceAppendBack(jp -> :(return 7)),
        @AdviceRewrite((jp, ex) -> :(return 7))
    )
    for ast in asts, frame in frames
        error = try
            weave(source, [Aspect(pc, ast), Aspect(pc, frame)]; call_scope = :complete)
            nothing
        catch err
            err
        end
        @test error isa ArgumentError
        @test occursin("return target", sprint(showerror, error))
    end
    safe = (
        :((() -> (return 7))()),
        :(function inner()
            ;return 7;
        end),
        :(inner() = (return 7)),
        :(map([1]) do x
            ;return x;
        end),
        Expr(:quote, Expr(:return, 7)),
        Expr(:inert, Expr(:return, 7))
    )
    for code in safe
        advice = @AdviceAppendFront(jp -> deepcopy(code)) & first(frames)
        @test Core.eval(
            Module(gensym(:NestedReturn)),
            weave(source, [Aspect(pc, advice)]; call_scope = :complete)
        ) == 99
    end
    interpolated = Expr(:quote, Expr(Symbol(Char(36)), Expr(:return, 7)))
    @test_throws ArgumentError weave(
        source,
        [Aspect(pc, @AdviceAppendFront(jp -> interpolated) & first(frames))];
        call_scope = :complete
    )
    dynamic = pc & RuntimeIf(:enabled)
    @test_throws ArgumentError weave(
        source,
        [Aspect(dynamic, front)];
        call_scope = :complete
    )
end


@testset "Non-strict framed AST return rejection retains other Advice" begin
    source = quote
        target() = 1
        function caller()
            target()
            99
        end
        caller()
    end
    pc = PC(:call_function; pattern = :target)
    for kind in (:front, :back, :rewrite)
        generated = Ref(0)
        generator(jp) = (generated[] += 1; :(return 7))
        ast =
            kind === :front ? @AdviceAppendFront(generator) :
            kind === :back ? @AdviceAppendBack(generator) :
            @AdviceRewrite((jp, ex) -> generator(jp))
        callback = @AdviceBeforeWithArgs(jp -> :((refs, info) -> nothing))
        diagnostics = WeaveDiagnostic[]
        out = weave(
            source,
            [Aspect(pc, ast), Aspect(pc, callback)];
            call_scope = :complete,
            strict = false,
            diagnostics
        )
        @test Core.eval(Module(gensym(:SkippedReturn)), out) == 99
        @test generated[] == 1
        @test count(
            d -> d.kind === :unsupported && occursin("return target", d.message),
            diagnostics
        ) == 1
    end
end

@testset "Let method bindings capture enclosing callees" begin
    variants = (
        @AdviceBeforeWithArgs(:typed, jp -> :((refs, info) -> nothing)),
        @AdviceAroundWithArgs(jp -> :((proceed, refs, info) -> proceed()))
    )
    bindings = (
        (:(g() = f), :(keep())),
        (:(g(x::Int) = f), :(keep(1))),
        (:(g(x = f) = x), :(keep())),
        (:(g(; x = f) = x), :(keep())),
        (:(g = f), :keep)
    )
    for (binding, readback) in bindings, advice in variants
        source = quote
            oldf(x) = :old
            newf(x) = :new
            function work()
                f = oldf
                keep = $(Expr(:let, Expr(:block, binding), Expr(:block, :g)))
                answer = f((f = newf; 0))
                (answer, $readback === newf)
            end
            work()
        end
        result = compare_fixture(
            (init = nothing, body = source, observe = nothing);
            transform = ex -> weave(
                ex,
                [Aspect(PC(:call_function; pattern = :f), advice)];
                call_scope = :complete
            )
        )
        @test isnothing(result.original.exception)
    end
end

@testset "Runtime included files have independent global call scopes" begin
    mktempdir() do dir
        child = joinpath(dir, "child.jl")
        nested = joinpath(dir, "nested.jl")
        write(nested, "f = x -> :old\nf((f = x -> :new; 0))\n")
        quiet = @AdviceBeforeWithArgs(:typed, jp -> :((refs, info) -> nothing))
        for nested_include in (false, true),
            captured in (false, true),
            tried in (false, true)

            write(child, nested_include ? "include(\"nested.jl\")\n" : read(nested, String))
            reader = captured ? "reader=()->f" : "reader=()->(x->:parent)"
            call = "include(" * repr(child) * ")"
            tried && (call = "try " * call * " finally nothing end")
            source = Meta.parseall(
                "module M; function load(); f=x->:parent; $reader; answer=$call; (answer,reader()(0)); end; result=load(); end; M.result"
            )
            result = compare_fixture(
                (init = nothing, body = source, observe = nothing);
                transform = ex -> weave(
                    ex,
                    [Aspect(PC(:call_function; pattern = :f), quiet)];
                    dir,
                    call_scope = :complete
                )
            )
            @test isnothing(result.original.exception)
        end
        source = Meta.parseall("include(" * repr(child) * ")")
        result = compare_fixture(
            (
                init = :(include(p) = Base.include(@__MODULE__, p)),
                body = source,
                observe = nothing
            );
            transform = ex -> weave(
                ex,
                [Aspect(PC(:call_function; pattern = :f), quiet)];
                dir,
                call_scope = :complete
            )
        )
        @test isnothing(result.original.exception)
        write(
            child,
            "let; f=x->:old; reader=()->f; result=f((f=x->:new;0)); (result,reader()(0)); end\n"
        )
        source = Meta.parseall(
            "module M; function load(); try include(" *
            repr(child) *
            ") finally nothing end; end; result=load(); end; M.result"
        )
        result = compare_fixture(
            (init = nothing, body = source, observe = nothing);
            transform = ex -> weave(
                ex,
                [Aspect(PC(:call_function; pattern = :f), quiet)];
                dir,
                call_scope = :complete
            )
        )
        @test isnothing(result.original.exception)
    end
end

@testset "Rejected layers preserve surviving slots and generator counts" begin
    n=24
    for stage in (:before, :after), rejected in (collect(1:n), collect(1:2:n), [n], Int[])
        scope=Module(gensym(:SurvivingLayers))
        Core.eval(scope, :(events=Tuple{Symbol, Int}[]))
        events=GlobalRef(scope, :events)
        generated=Tuple{Symbol, Int}[]
        aspects=Aspect[]
        for i = 1:n
            before=@AdviceBeforeWithArgs(
                jp -> begin
                    push!(generated, (:before, i))
                    stage===:before && i in rejected ?
                    :((refs, info)->unbound_generated_value) :
                    :((refs, info)->$(GlobalRef(Base, :push!))($events, (:before, $i)))
                end
            )
            after=@AdviceAfterWithArgs(
                jp -> begin
                    push!(generated, (:after, i))
                    stage===:after && i in rejected ?
                    :((refs, info)->unbound_generated_value) :
                    :((refs, info)->$(GlobalRef(Base, :push!))($events, (:after, $i)))
                end
            )
            push!(
                aspects,
                Aspect(
                    PC(:call_function; pattern = :identity),
                    AspectWeaver.Weaving.Advices(;
                        before = before.before,
                        after = after.after
                    )
                )
            )
        end
        diagnostics=WeaveDiagnostic[]
        woven=with_logger(NullLogger()) do
            weave(:(identity(3)), aspects; strict = false, diagnostics)
        end
        @test Core.eval(scope, woven)==3
        kept=setdiff(1:n, rejected)
        expected=[(:before, i) for i in kept]
        append!(expected, [(:after, i) for i in reverse(kept)])
        @test Core.eval(scope, :events)==expected
        expected_generators=Tuple{Symbol, Int}[]
        for i = 1:n
            push!(expected_generators, (:before, i))
            stage===:before && i in rejected || push!(expected_generators, (:after, i))
        end
        @test generated==expected_generators
        @test [d.aspect_index for d in diagnostics if d.kind===:unsupported]==rejected
    end
end

@testset "Generated name collection retains first-use order at scale" begin
    W = AspectWeaver.Weaving
    for count in (0, 4, 16, 128, 2048)
        names = [Symbol(:item_, i) for i = 1:count]
        body = Expr(:tuple, :identity, names..., reverse(names)..., :identity)
        callback = Expr(:->, Expr(:tuple), body)
        found = W.generated_names(callback)
        @test found.free == [:identity; names]
        @test isempty(found.bound) &&
              isempty(found.unsupported) &&
              isempty(found.unanalyzed)
        source = Expr(
            :toplevel,
            :(target(x) = x),
            :(payload = 0),
            [Expr(:(=), name, i) for (i, name) in enumerate(names)]...,
            :(identity(payload)),
            :(target(payload))
        )
        woven = weave(
            source,
            [
                Aspect(
                    PC(:call_function; pattern = :target),
                    @AdviceBefore(_ -> deepcopy(callback))
                )
            ];
            call_scope = :complete
        )
        # Large cases exercise name collection and weaving; compiling a huge
        # returned Tuple tests Julia's tuple specialization rather than this audit.
        count <= 16 && @test Core.eval(Module(gensym(:GeneratedNameOrder)), woven) == 0
    end
    source = quote
        target(x) = x
        function work()
            first = identity
            second = identity
            payload = 0
            first(payload)
            second(payload)
            target(0)
        end
    end
    callback = :(() -> (second, first, second))
    error = try
        weave(
            source,
            [Aspect(PC(:call_function; pattern = :target), @AdviceBefore(_ -> callback))];
            call_scope = :complete
        )
        nothing
    catch err
        err
    end
    @test error isa ArgumentError
    @test occursin("second", sprint(showerror, error))
end

@testset "Framed calls reject outer break and continue from AST Advice" begin
    source = quote
        target(x = 0) = x
        function caller()
            total = 0
            for i = 1:2
                target()
                total += i
            end
            total
        end
        caller()
    end
    pc = PC(:call_function; pattern = :target)
    frame = @AdviceBeforeWithArgs(jp -> :((refs, info) -> nothing))
    around = @AdviceAround(jp -> :(proceed -> proceed()))
    for transfer in (:break, :continue)
        code = Expr(transfer)
        asts = (
            @AdviceAppendFront(jp -> code),
            @AdviceAppendBack(jp -> code),
            @AdviceRewrite((jp, ex) -> code)
        )
        @test Core.eval(
            Module(gensym(:PlainTransfer)),
            weave(source, [Aspect(pc, first(asts))]; call_scope = :complete)
        ) == 0
        for ast in asts
            for other in (frame, around)
                error = try
                    weave(source, [Aspect(pc, ast), Aspect(pc, other)]; call_scope = :complete)
                    nothing
                catch err
                    err
                end
                @test error isa ArgumentError
                @test occursin("break", sprint(showerror, error))
            end
            @test_throws ArgumentError weave(
                source,
                [Aspect(pc & RuntimeIf(:enabled), ast)];
                call_scope = :complete
            )
        end
    end
    safe = (
        :(
            for _ = 1:2
                break
            end
        ),
        :(
            while true
                break
            end
        ),
        :(
            for _ = 1:2
                continue
            end
        ),
        Expr(:for, :(_ = (break; 1:1)), Expr(:block)),
        Expr(:while, Expr(:block, Expr(:break), false), Expr(:block)),
        :(() -> (
            for _ = 1:2
                break
            end
        )),
        Expr(:quote, Expr(:break)),
        Expr(:inert, Expr(:continue))
    )
    for code in safe
        advice = @AdviceAppendFront(jp -> deepcopy(code)) & frame
        @test Core.eval(
            Module(gensym(:OwnLoop)),
            weave(source, [Aspect(pc, advice)]; call_scope = :complete)
        ) == 3
    end
    # A `continue` in a loop's header reaches the enclosing loop, and a quote's
    # interpolation is evaluated.
    for code in (
        Expr(:while, Expr(:block, Expr(:continue), false), Expr(:block)),
        Expr(:quote, Expr(Symbol(Char(36)), Expr(:break)))
    )
        @test_throws ArgumentError weave(
            source,
            [Aspect(pc, @AdviceAppendFront(jp -> deepcopy(code)) & frame)];
            call_scope = :complete
        )
    end
    # The caller's own loop control in an operand stays in the caller.
    operand = quote
        target(x) = x
        function caller()
            n = 0
            for i = 1:3
                n = target(i == 2 ? break : i)
            end
            n
        end
        caller()
    end
    for advice in (frame, @AdviceRewrite((jp, ex) -> ex) & frame)
        @test Core.eval(
            Module(gensym(:OperandBreak)),
            weave(operand, [Aspect(pc, advice)]; call_scope = :complete)
        ) == 1
    end

    for kind in (:front, :back, :rewrite)
        generated = Ref(0)
        generator(jp) = (generated[] += 1; :(break))
        ast =
            kind === :front ? @AdviceAppendFront(generator) :
            kind === :back ? @AdviceAppendBack(generator) :
            @AdviceRewrite((jp, ex) -> generator(jp))
        diagnostics = WeaveDiagnostic[]
        out = weave(
            source,
            [Aspect(pc, ast), Aspect(pc, frame)];
            call_scope = :complete,
            strict = false,
            diagnostics
        )
        @test Core.eval(Module(gensym(:SkippedTransfer)), out) == 3
        @test generated[] == 1
        @test count(
            d -> d.kind === :unsupported && occursin("break", d.message),
            diagnostics
        ) == 1
    end
end

@testset "An explicit local in a top-level block is scoped to that statement" begin
    evaluate(ex) = Core.eval(Module(gensym(:TopLocal)), ex)
    frames =
        (@AdviceBeforeWithArgs(_ -> :((refs, info) -> 0)), @AdviceAround(_ -> :(p -> p())))
    captured = Meta.parseall("""
    oldf(x) = :old
    newf(x) = :new
    begin
        local f = oldf
        local keep = () -> f
        local result = f((f = newf; 0))
        (result, keep() === newf)
    end
    """)
    native = evaluate(captured)
    @test native == (:old, true)
    for advice in frames
        woven = weave(
            captured,
            [Aspect(@PointcutCallFunction(:f), advice)];
            call_scope = :complete
        )
        @test evaluate(woven) == native
    end

    capture_f = Aspect(PC(:assignment; pattern = :z), @AdviceBefore(_ -> :(() -> (f; 0))))
    for wrap in (identity, body -> "module M\n$body\nend")
        source = Meta.parseall(wrap("""
        oldf(x) = :old
        newf(x) = :new
        begin
            local f = oldf
            z = 0
            f((f = newf; 0))
        end
        """))
        @test_throws ArgumentError weave(source, [capture_f]; call_scope = :complete)
    end

    # The local of one block neither reaches a sibling statement nor turns the
    # block's plain assignments into locals.
    separate = Meta.parseall("""
    f = x -> :global
    begin
        local f = x -> :local
        kept = f(0)
    end
    z = 0
    (kept, f((f = x -> :new; 0)))
    """)
    expected = evaluate(separate)
    @test expected[1] == :local
    @test evaluate(weave(separate, [capture_f]; call_scope = :complete)) == expected

    # Each statement of a module body is its own top-level statement.
    in_module = Meta.parseall("""
    module M
    f = x -> :global
    begin
        local f = x -> :local
    end
    z = 0
    f((f = x -> :new; 0))
    end
    """)
    weave(in_module, [capture_f]; call_scope = :complete)

    # An unsafe child can capture the statement's local but not a sibling's global.
    unsafe_child = Meta.parseall("""
    h(x) = x
    begin
        local f = identity
        try
            f(1)
        catch
        end
        f((f = identity; 0))
    end
    h((0; 1))
    """)
    frame = @AdviceBeforeWithArgs(_ -> :((refs, info) -> 0))
    error = try
        weave(unsafe_child, [Aspect(@PointcutCallFunction(:f), frame)]; call_scope = :complete)
        nothing
    catch err
        err
    end
    @test error isa ArgumentError
    @test occursin("try block", sprint(showerror, error))
    @test evaluate(
        weave(
            unsafe_child,
            [Aspect(@PointcutCallFunction(:h), frame)];
            call_scope = :complete
        )
    ) == 1
end

@testset "Generated local methods and parameter defaults bind their own names" begin
    names(ex) = AspectWeaver.Weaving.generated_names(ex).free
    long_helper = :((refs, info) -> begin
        local function helper(x)
            x
        end
        helper(0)
        0
    end)
    short_helper = :((refs, info) -> begin
        local helper(x) = x
        helper(0)
        0
    end)
    @test isempty(names(long_helper))
    @test isempty(names(short_helper))
    for callback in (long_helper, short_helper)
        aspect =
            Aspect(@PointcutCallFunction(:identity), @AdviceBeforeWithArgs(_ -> callback))
        @test Core.eval(Module(gensym(:Check)), weave(:(identity(1)), [aspect])) == 1
    end

    source = quote
        function work()
            f = identity
            f(1)
            f((f = identity; 0))
        end
        work()
    end
    first_call = @PointcutXPath("(//call[@name='f'])[1]")
    native = Core.eval(Module(gensym(:Native)), source)
    for callback in (
        :((f, info; snapshot = f) -> 0),
        :((f, info; snapshot = info, other = snapshot) -> 0),
        :((f, info = f) -> 0)
    )
        @test isempty(names(callback))
        aspect = Aspect(first_call, @AdviceBeforeWithArgs(_ -> callback))
        woven = weave(source, [aspect]; call_scope = :complete)
        @test Core.eval(Module(gensym(:Woven)), woven) == native
        diagnostics = WeaveDiagnostic[]
        relaxed =
            weave(source, [aspect]; call_scope = :complete, strict = false, diagnostics)
        @test isempty(filter(d -> d.kind == :unsupported, diagnostics))
        @test Core.eval(Module(gensym(:Woven)), relaxed) == native
    end

    # Fragment input still refuses any parameter other than a plain name.
    @test_throws ArgumentError weave(
        :(identity(1)),
        [
            Aspect(
                @PointcutCallFunction(:identity),
                @AdviceBeforeWithArgs(_ -> :((refs, info; snapshot = refs) -> 0))
            )
        ]
    )

    outer_default = :((refs, info; snapshot = f) -> 0)
    @test names(outer_default) == [:f]
    @test_throws ArgumentError weave(
        source,
        [Aspect(first_call, @AdviceBeforeWithArgs(_ -> outer_default))];
        call_scope = :complete
    )
    outer_helper = :((refs, info) -> begin
        local helper(x) = f
        helper(0)
        0
    end)
    @test names(outer_helper) == [:f]
    @test_throws ArgumentError weave(
        :(f(1)),
        [Aspect(@PointcutCallFunction(:f), @AdviceBeforeWithArgs(_ -> outer_helper))]
    )
end
