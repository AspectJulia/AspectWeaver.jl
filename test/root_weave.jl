@testset "Caller top-level weaving macros" begin
    caller = Module(gensym(:RootCaller))
    Core.eval(caller, :(using AspectWeaver))
    Core.eval(
        caller,
        quote
            events = Symbol[]
            aspects = [
                Aspect(
                    @PointcutAssignment(:rootvalue),
                    @AdviceBefore(jp -> :(() -> push!(events, :assignment)))
                ),
                Aspect(
                    @PointcutCallFunction(:rootwork),
                    @AdviceBefore(jp -> :(() -> push!(events, :call)))
                ),
                Aspect(
                    @PointcutExecutionFunction(:rootwork),
                    @AdviceBefore(jp -> :(() -> push!(events, :execution)))
                )
            ]
        end
    )
    program = :(@weave aspects begin
        using Base: identity
        import Base: +
        export rootwork
        const ROOT_SCALE = 2
        struct RootBox
            value::Int
        end
        macro rootmacro()
            QuoteNode(__module__)
        end
        function rootwork(x)
            return x + ROOT_SCALE
        end
        rootvalue = rootwork(4)
        identity(rootvalue)
    end)
    @test Core.eval(caller, program) == 6
    @test Core.eval(caller, :events) == [:assignment, :call, :execution]
    @test Core.eval(caller, :rootvalue) == 6
    @test parentmodule(Core.eval(caller, :rootwork)) === caller
    @test parentmodule(Core.eval(caller, :RootBox)) === caller
    @test Core.eval(caller, :(@rootmacro)) === caller
    @test :rootwork in names(caller)
    @test !isdefined(Main, :rootvalue)

    # Registration that explicitly names its owner works without the root helper.
    old = Module(gensym(:ExistingRoot))
    setupasp(Aspect[]; scope = old)
    @test Core.eval(old, :(@asp begin
        oldglobal = 7
        oldglobal
    end)) == 7
    @test Core.eval(old, :oldglobal) == 7
    # The helper removes scope=caller boilerplate; registration still precedes use.
    Core.eval(caller, :(@setupasp aspects config=AspConfig(toolsetname_header = :rootasp)))
    empty!(Core.eval(caller, :events))
    @test Core.eval(caller, :(@rootasp begin
        rootvalue = rootwork(1)
        rootvalue
    end)) == 3
    @test Core.eval(caller, :events) == [:assignment, :call, :execution]
    @test !isdefined(Main, Symbol("@rootasp"))

    # A newly evaluated inline generator must be callable in this expansion.
    @test Core.eval(
        caller,
        :(@weave [
            Aspect(
                @PointcutCallFunction(:identity),
                @AdviceBefore(jp -> :(() -> push!(events, :inline)))
            )
        ] begin
            identity(11)
        end)
    ) == 11
    @test last(Core.eval(caller, :events)) == :inline

    Core.eval(caller, quote
        input_order = Symbol[]
        macro sourceprobe()
            QuoteNode((__module__, __source__))
        end
    end)
    # Construct one macrocall explicitly: newlines otherwise terminate macro arguments.
    ordered = Expr(
        :macrocall,
        Symbol("@weave"),
        LineNumberNode(80, :root_source),
        :(push!(input_order, :aspects); Aspect[]),
        :(config=(push!(input_order, :config); AspConfig(preserve_linenumbernodes = true))),
        :(sym_prefix=(push!(input_order, :prefix); :root_prefix)),
        Expr(
            :block,
            LineNumberNode(84, :root_source),
            Expr(
                :(=),
                :hygiene,
                Expr(:macrocall, Symbol("@sourceprobe"), LineNumberNode(84, :root_source))
            ),
            :hygiene
        )
    )
    @test Core.eval(caller, ordered)[1] === caller
    @test Core.eval(caller, :input_order) == [:aspects, :config, :prefix]
    @test Core.eval(caller, :(hygiene[2].file)) == :root_source
    @test Core.eval(caller, :(hygiene[2].line)) > 0
    Core.eval(caller, :(empty!(input_order)))
    Core.eval(
        caller,
        :(@setupasp (push!(input_order, :aspects); Aspect[]) config=(push!(
            input_order,
            :config
        );
        AspConfig(toolsetname_header = :orderedasp)))
    )
    @test Core.eval(caller, :input_order) == [:aspects, :config]
    @test isdefined(caller, Symbol("@orderedasp"))

    for input in (
        :(root_single = 9),
        Expr(:block, :(root_single = 9), :root_single),
        Expr(:toplevel, :(root_single = 9), :root_single)
    )
        saved = deepcopy(input)
        invocation = Expr(
            :macrocall,
            Symbol("@weave"),
            LineNumberNode(1, :root_shapes),
            :(Aspect[]),
            input
        )
        @test Core.eval(caller, invocation) == 9
        @test isequal(input, saved)
    end
    for preserve in (false, true)
        input = Expr(:block, LineNumberNode(24, :root_lines), :(root_line = 1))
        invocation = Expr(
            :macrocall,
            Symbol("@weave"),
            LineNumberNode(1, :root_lines),
            :(Aspect[]),
            :(config=AspConfig(preserve_linenumbernodes = $preserve)),
            input
        )
        output = macroexpand(caller, invocation)
        hasline(x) = x isa LineNumberNode || x isa Expr && any(hasline, x.args)
        @test hasline(output) == preserve
    end
    default_input = Expr(:block, LineNumberNode(30, :root_defaults), :(root_default = 2))
    default_call = Expr(
        :macrocall,
        Symbol("@weave"),
        LineNumberNode(1, :root_defaults),
        :(Aspect[]),
        default_input
    )
    @test macroexpand(caller, default_call) == Expr(:block, weave(default_input).args...)
    # Compare the same raw return block; Julia owns its top-level return policy.
    returning = :(
        begin
            return_marker[] = :before
            return 17
            return_marker[] = :after
        end
    )
    native_scope = Module(gensym(:NativeReturn))
    woven_scope = Module(gensym(:WovenReturn))
    registered_scope = Module(gensym(:RegisteredReturn))
    Core.eval(woven_scope, :(using AspectWeaver))
    setupasp(Aspect[]; scope = registered_scope)
    for scope in (native_scope, woven_scope, registered_scope)
        Core.eval(scope, :(const return_marker = Ref(:initial)))
    end
    function return_observation(scope, input)
        value, error_type = try
            (Core.eval(scope, input), nothing)
        catch err
            (nothing, typeof(err))
        end
        marker = getfield(scope, :return_marker)[]
        (value, error_type, marker)
    end
    returning_call = Expr(
        :macrocall,
        Symbol("@weave"),
        LineNumberNode(1, :native_return),
        :(Aspect[]),
        deepcopy(returning)
    )
    registered_call = Expr(
        :macrocall,
        Symbol("@asp"),
        LineNumberNode(1, :native_return),
        deepcopy(returning)
    )
    native = return_observation(native_scope, returning)
    @test native == return_observation(woven_scope, returning_call)
    @test native == return_observation(registered_scope, registered_call)

    module_input = :(module ExportedRoot
    using Base: identity
    import Base: +
    export exported_work
    exported_work(x) = identity(x)
    end)
    module_aspect =
        Aspect(@PointcutCallFunction(:identity), @AdviceBefore(jp -> :(() -> nothing)))
    module_scope = Module(gensym(:ModuleExportRegression))
    Core.eval(module_scope, weave(module_input, [module_aspect]))
    exported = getfield(module_scope, :ExportedRoot)
    @test :exported_work in names(exported)
    @test Base.invokelatest(getfield(exported, :exported_work), 8) == 8
    declaration_index = AspectWeaver.Weaving.structure_index(:(
        begin
            using Base: identity
            import Base: +
            export identity
        end
    ))
    @test isempty(declaration_index.occurrences)
end

@testset "Weaving macro diagnostics and source directory" begin
    caller = Module(gensym(:RootDiagnostics))
    Core.eval(caller, :(using AspectWeaver))
    function macro_failure(invocation)
        try
            macroexpand(caller, invocation)
            nothing
        catch err
            while err isa LoadError
                err = err.error
            end
            err
        end
    end
    for (invocation, message) in (
        (:(@weave Aspect[]), "@weave requires aspects followed by an Expr body"),
        (:(@weave Aspect[] 1), "@weave requires an Expr body"),
        (:(@weave Aspect[] unknown=1 begin
            x=1
        end), "unsupported weaving macro option: unknown"),
        (
            :(@weave Aspect[] strict=true strict=false begin
                x=1
            end),
            "duplicate weaving macro option: strict"
        ),
        (:(@setupasp Aspect[] scope=Main), "unsupported weaving macro option: scope"),
        (:(@setupasp Aspect[] unknown=1), "unsupported weaving macro option: unknown")
    )
        err = macro_failure(invocation)
        @test err isa ArgumentError
        @test err.msg == message
    end
    @test_throws ArgumentError Core.eval(
        caller,
        :(@setupasp Aspect[] config=AspConfig(preserve_module = true))
    )
    @test !isdefined(caller, :asp_code)
    Core.eval(
        caller,
        quote
            records = WeaveDiagnostic[]
            guarded = [
                Aspect(
                    @PointcutCallFunction(:identity),
                    @AdviceBeforeWithArgs(jp -> :((refs, args) -> nothing))
                )
            ]
        end
    )
    strict_call = :(@weave guarded diagnostics=records begin
        identity.([1, 2])
    end)
    err = macro_failure(strict_call)
    expected = try
        weave(strict_call.args[end], getfield(caller, :guarded))
        nothing
    catch failure
        failure
    end
    @test err isa ArgumentError
    @test expected isa ArgumentError
    @test err.msg == expected.msg
    @test only(Core.eval(caller, :records)).kind == :unsupported
    Core.eval(caller, :(empty!(records)))
    @test Core.eval(caller, :(@weave guarded strict=false diagnostics=records begin
        identity.([1, 2])
    end)) == [1, 2]
    @test first(Core.eval(caller, :records)).kind == :unsupported
    mktempdir() do dir
        write(joinpath(dir, "child.jl"), "root_included = 13\n")
        write(
            joinpath(dir, "driver.jl"),
            "@weave Aspect[] begin\ninclude(\"child.jl\")\nend\n"
        )
        mktempdir() do other
            cd(other) do
                @test Base.include(caller, joinpath(dir, "driver.jl")) == 13
                @test Core.eval(caller, :root_included) == 13
            end
        end
    end
end

@testset "Weaving macro bodies inside functions and module bodies" begin
    caller = Module(gensym(:MacroBodies))
    Core.eval(caller, :(using AspectWeaver))
    Core.eval(
        caller,
        quote
            events = Symbol[]
            aspects = [
                Aspect(
                    @PointcutCallFunction(:g),
                    @AdviceBefore(jp -> :(() -> push!(events, :before)))
                )
            ]
            g(x) = x
        end
    )
    # The macro reads `aspects` when it expands, after the definitions above.
    Core.eval(caller, quote
        single() = @weave aspects g(7)
        assigned() = (y = @weave aspects g(8); y + 1)
        block() = @weave aspects begin
            g(9)
        end
    end)
    @test Core.eval(caller, :(single())) == 7
    @test Core.eval(caller, :(assigned())) == 9
    @test Core.eval(caller, :(block())) == 9
    @test Core.eval(caller, :(events)) == [:before, :before, :before]
    # A module body stays a top-level form.
    Core.eval(caller, :(@weave Aspect[] module Inner
    const Z = 2
    end))
    @test Core.eval(caller, :(Inner.Z)) == 2
end

@testset "A weave macro body with a local keeps block semantics" begin
    mktempdir() do dir
        write(
            joinpath(dir, "a.jl"),
            "x = 5
"
        )
        caller = Module(gensym(:MacroLocal))
        Core.eval(caller, :(using AspectWeaver))
        Core.eval(caller, :(include(path) = Base.include($caller, path)))
        path = joinpath(dir, "a.jl")
        value = Core.eval(caller, :(@weave Aspect[] begin
            local x = 1
            include($path)
            x
        end))
        @test value == 1
        @test Core.eval(caller, :x) == 5
    end
end

@testset "Methods defined by a runtime include are callable right after it" begin
    mktempdir() do dir
        write(joinpath(dir, "s.jl"), "fi(x) = x + 1\n")
        path = joinpath(dir, "s.jl")
        caller = Module(gensym(:World))
        Core.eval(caller, :(using AspectWeaver))
        Core.eval(caller, :(include(p) = Base.include($caller, p)))
        @test Core.eval(caller, :(@weave Aspect[] begin
            local y = 1
            include($path)
            fi(y)
        end)) == 2
        # The same for a runtime include in weave's own output.
        scope = Module(gensym(:WorldWeave))
        Core.eval(scope, :(include(p) = Base.include($scope, p)))
        input = Expr(:block, :(
            if true
                include($path)
                fi(1)
            end
        ), :(r = include($path)), :(fi(r(5))))
        @test Core.eval(scope, weave(input, Aspect[])) == 7
    end
end

@testset "Runtime includes refresh the world wherever Julia refreshes it" begin
    mktempdir() do dir
        write(
            joinpath(dir, "s.jl"),
            "fi(x) = x + 1
"
        )
        path = joinpath(dir, "s.jl")
        scope = Module(gensym(:Refresh))
        Core.eval(scope, :(include(p) = Base.include($scope, p)))
        # Top-level `let`, loops and an assignment inside a kept block.
        inputs = (:(
            let a = 1
                include($path)
                fi(a)
            end
        ), :(
            begin
                local a = 2
                r = include($path)
                fi(r(a))
            end
        ), :(
            for i = 1:1
                include($path)
                global looped = fi(i)
            end
        ))
        for input in inputs
            Core.eval(scope, weave(Expr(:block, input), Aspect[]))
        end
        @test Core.eval(scope, :looped) == 2
        # Inside a function the macro's body needs no refresh and must compile.
        caller = Module(gensym(:InFunction))
        Core.eval(caller, :(using AspectWeaver))
        Core.eval(caller, :(include(p) = Base.include($caller, p)))
        Core.eval(caller, :(function g()
            @weave Aspect[] begin
                local a = 1
                include($path)
                a
            end
        end))
        @test Base.invokelatest(Core.eval(caller, :g)) == 1
    end
end

@testset "A weave macro never expands a literal include in place" begin
    mktempdir() do dir
        path = joinpath(dir, "defs.jl")
        write(
            path,
            "fm(x) = x + 1
fm_value = 4
"
        )
        caller = Module(gensym(:MacroInclude))
        Core.eval(caller, :(using AspectWeaver))
        Core.eval(caller, :(include(p) = Base.include($caller, p)))
        # In a function body the file's definitions stay global, as with `include`.
        Core.eval(caller, :(loader() = @weave Aspect[] begin
            include($path)
            2
        end))
        @test !isdefined(caller, :fm)
        @test Core.eval(caller, :(loader())) == 2
        @test Core.eval(caller, :(fm(fm_value))) == 5
        expanded = macroexpand(caller, :(@weave Aspect[] begin
            include($path)
        end))
        @test occursin("include_static_child", string(expanded))
        # At top level the include returns the file's value and defines its names.
        other = Module(gensym(:MacroIncludeTop))
        Core.eval(other, :(using AspectWeaver))
        Core.eval(other, :(include(p) = Base.include($other, p)))
        @test Core.eval(other, :(@weave Aspect[] begin
            include($path)
        end)) == 4
        @test Core.eval(other, :(fm(1))) == 2
    end
end

@testset "The world-refresh probe reads lowering's answer" begin
    lowers = AspectWeaver.Weaving.lowers_form
    @test !lowers(Symbol("no-such-form"))
    @test lowers(:block)
    @test lowers(AspectWeaver.Weaving.WORLD_REFRESH) == (VERSION >= v"1.12-")
    @test AspectWeaver.Weaving.INCLUDE_REFRESHES_WORLD == (VERSION >= v"1.12-")
end

@testset "Registered macros weave their body as the weave macro does" begin
    mktempdir() do dir
        path = joinpath(dir, "defs.jl")
        write(path, "fr(x) = x + 1\nx = 5\n")
        scope = Module(gensym(:RegisteredBody))
        Core.eval(scope, :(using AspectWeaver))
        Core.eval(scope, :(include(p) = Base.include($scope, p)))
        setupasp(
            Aspect[];
            scope,
            config = AspConfig(debug_print_generated_syntax_tree = false)
        )
        # In a function body the file's definitions stay global, as with `include`.
        Core.eval(scope, :(loader() = @asp begin
            include($path)
            2
        end))
        @test !isdefined(scope, :fr)
        @test Core.eval(scope, :(loader())) == 2
        @test Core.eval(scope, :(fr(x))) == 6
        # A `local` directly in the body spans the body; the include stays global.
        @test Core.eval(scope, :(@asp begin
            local x = 1
            include($path)
            x
        end)) == 1
        @test Core.eval(scope, :x) == 5
        syntax = Core.eval(scope, :(@asp_nr begin
            include($path)
        end))
        @test occursin("include_static_child", string(syntax))
    end
end

@testset "An inlined empty child keeps the value of its include" begin
    mktempdir() do dir
        write(joinpath(dir, "empty.jl"), "")
        write(joinpath(dir, "lines.jl"), "# only a comment\n\n")
        scope = Module(gensym(:EmptyChild))
        for name in ("empty.jl", "lines.jl")
            input = Expr(:block, :(ev = 1), :(include($name)))
            @test Core.eval(scope, weave(input, Aspect[]; dir)) === nothing
            @test Core.eval(scope, :ev) == 1
        end
        input = Expr(:block, :(include("empty.jl")), :(ev + 1))
        @test Core.eval(scope, weave(input, Aspect[]; dir)) == 2
    end
end

@testset "The weave macro accepts a snapshot and a bundle with an include in its body" begin
    mktempdir() do dir
        path = joinpath(dir, "defs.jl")
        write(
            path,
            "fs(x) = x + 1
"
        )
        caller = Module(gensym(:SnapshotMacro))
        Core.eval(caller, :(using AspectWeaver))
        Core.eval(caller, :(include(p) = Base.include($caller, p)))
        Core.eval(caller, :(const snapshot = inspect_aspects(Aspect[])))
        Core.eval(caller, :(loader() = @weave snapshot begin
            include($path)
            3
        end))
        @test Core.eval(caller, :(loader())) == 3
        @test Core.eval(caller, :(fs(1))) == 2
        Core.eval(caller, :(const bundle = AspectBundle($caller)))
        @test Core.eval(caller, :(@weave bundle begin
            local v = fs(2)
            v
        end)) == 3
    end
end
