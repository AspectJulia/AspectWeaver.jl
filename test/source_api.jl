@testset "Source API, paths and statement order" begin
    mktempdir() do dir
        mkpath(joinpath(dir, "sub", "nested"))
        write(
            joinpath(dir, "sub", "entry.jl"),
            "x=1\ny=2\ninclude(\"nested/child.jl\")\n(x,y,z)\n"
        )
        write(joinpath(dir, "sub", "nested", "child.jl"), "z=3\n")
        write(joinpath(dir, "single.jl"), "module Single\nx=8\nend\n")
        write(
            joinpath(dir, "order.jl"),
            "const seed=7\nmodule First\nconst n = parentmodule(@__MODULE__).seed\nend\nmid=First.n+1\nmodule Second\nconst n = parentmodule(@__MODULE__).mid\nend\nresult=(First.n, Second.n)\n"
        )
        for scope in (Main, Module(gensym(:FileAPI)))
            header = gensym(:source)
            setupasp(
                Aspect[];
                scope,
                config = AspConfig(
                    toolsetname_header = header,
                    debug_print_generated_syntax_tree = false
                )
            )
            src = Core.eval(scope, Symbol(header, :_src))
            src_nr = Core.eval(scope, Symbol(header, :_src_nr))
            cd(dir) do
                @test Base.invokelatest(src, "sub/entry.jl") == (1, 2, 3)
                for path in ("sub/entry.jl", joinpath(dir, "sub", "entry.jl"))
                    ex = Base.invokelatest(src_nr, path)
                    @test Core.eval(Module(gensym(:FileOutput)), ex) == (1, 2, 3)
                end
                @test Base.invokelatest(src_nr, "single.jl") isa Expr
                single = Module(gensym(:SingleOutput))
                Core.eval(single, Base.invokelatest(src_nr, "single.jl"))
                @test Core.eval(single, :(Single.x)) == 8
                ordered = Module(gensym(:OrderedOutput))
                Core.eval(ordered, Base.invokelatest(src_nr, "order.jl"))
                @test Core.eval(ordered, :result) == (7, 8)
            end
        end
        # Preserved and renamed modules stay next to their original position.
        preserved = Module(gensym(:Preserved))
        setupasp(
            Aspect[];
            scope = preserved,
            config = AspConfig(
                preserve_module = true,
                newname_prefix = :Woven,
                debug_print_generated_syntax_tree = false
            )
        )
        Base.invokelatest(Core.eval(preserved, :asp_src), joinpath(dir, "order.jl"))
        @test Core.eval(preserved, :result) == (7, 8)
        @test Core.eval(preserved, :(WovenFirst.n)) == 7
        @test Core.eval(preserved, :(WovenSecond.n)) == 8

        # A macro invoked from a file uses that file, even when pwd is elsewhere.
        scope = Module(gensym(:MacroSource))
        setupasp(
            Aspect[];
            scope,
            config = AspConfig(debug_print_generated_syntax_tree = false)
        )
        write(
            joinpath(dir, "sub", "driver.jl"),
            "@asp begin\ninclude(\"nested/child.jl\")\nend\nsyntax = @asp_nr begin\ninclude(\"nested/child.jl\")\nend\n"
        )
        mktempdir() do other
            cd(other) do
                Base.include(scope, joinpath(dir, "sub", "driver.jl"))
                @test Core.eval(scope, :z) == 3
                @test Core.eval(Module(gensym(:MacroOutput)), Core.eval(scope, :syntax)) ==
                      3
            end
        end
    end
    @test AspectWeaver.Weaving.source_directory(nothing) == pwd()
    @test AspectWeaver.Weaving.source_directory(:none) == pwd()
    @test AspectWeaver.Weaving.source_directory(Symbol("REPL[1]")) == pwd()
end

@testset "Input AST ownership and single expressions" begin
    input = quote
        x=1
        identity(x)
    end
    saved = deepcopy(input)
    outputs = Any[]
    for preserve in (false, true, false, true)
        push!(
            outputs,
            public_weave(
                input;
                config = AspConfig(
                    preserve_linenumbernodes = preserve,
                    debug_print_generated_syntax_tree = false
                )
            )
        )
        @test isequal(input, saved)
    end
    hasline(x) = x isa LineNumberNode || x isa Expr && any(hasline, x.args)
    @test !hasline(outputs[1])
    @test hasline(outputs[2])
    @test isequal(outputs[1], outputs[3])
    @test isequal(outputs[2], outputs[4])
    output = public_weave(:(x=1))
    scope = Module(gensym(:SingleExpression))
    @test Core.eval(scope, output) == 1
    @test Core.eval(scope, :x) == 1
end

@testset "Literal includes outside file-level statements run as include runs them" begin
    mktempdir() do dir
        mkpath(joinpath(dir, "sub", "deeper"))
        probe = joinpath(dir, "sub", "probe.jl")
        grand = joinpath(dir, "sub", "deeper", "grand.jl")
        broken = joinpath(dir, "sub", "broken.jl")
        write(grand, "grandseen = Base.source_path()\n")
        write(joinpath(dir, "sub", "deeper", "value.jl"), ":dynamic\n")
        write(
            probe,
            """
            seen = Base.source_path()
            include("deeper/grand.jl")
            p = "deeper/value.jl"
            dyn = include(p)
            struct Box
                v::Int
            end
            shared = identity(41)
            (seen, grandseen, dyn, Box(shared).v + 1)
            """
        )
        write(broken, "brokenseen = Base.source_path()\nerror(\"child failure\")\n")
        literal = repr(probe)
        hits = Symbol[]
        aspects = [
            Aspect(
                @PointcutCallFunction(:identity),
                @AdviceBefore(jp -> :(() -> push!($hits, :hit)))
            )
        ]
        before = Base.source_path(nothing)
        for position in (
            "try\nglobal r = include($literal)\ncatch\nend",
            "if true\nr = include($literal)\nend",
            "function load()\nlocal shared = 0\ninclude($literal)\nend\nr = load()",
            "r = let shared = 0\ninclude($literal)\nend",
            "r = include($literal)",
            "r = (() -> include($literal))()"
        )
            source = Meta.parseall(
                "module M\n$position\nend\n(M.r, isdefined(M, :shared), M.shared, isdefined(M, :Box), parentmodule(M.Box) === M)\n"
            )
            expected = ((probe, grand, :dynamic, 42), true, 41, true, true)
            @test Core.eval(Module(gensym(:NativeInclude)), source) == expected
            empty!(hits)
            woven = weave(source, aspects; dir)
            @test Core.eval(Module(gensym(:WovenInclude)), woven) == expected
            @test hits == [:hit]
            @test Base.source_path(nothing) == before
        end
        # A failure in the child is wrapped and the caller's SOURCE_PATH comes back.
        source = Meta.parseall(
            "module M\nfunction load()\ninclude($(repr(broken)))\nend\nend\nerr = try\nM.load()\nnothing\ncatch caught\ncaught\nend\n(err, M.brokenseen)\n"
        )
        for ex in (source, weave(source, Aspect[]; dir))
            err, seen = Core.eval(Module(gensym(:FailedInclude)), ex)
            @test seen == broken
            @test err isa LoadError && err.file == broken && err.line == 2
            @test err.error == ErrorException("child failure")
            @test Base.source_path(nothing) == before
        end
        # The preserved original module evaluates the child as include does too.
        source = Meta.parseall("module M\nload() = include($literal)\nend\n")
        config = AspConfig(preserve_module = true, newname_prefix = :Woven)
        scope = Module(gensym(:PreservedInclude))
        Core.eval(scope, weave(source, Aspect[]; dir, config))
        for name in (:M, :WovenM)
            loader = Core.eval(scope, name)
            @test Base.invokelatest(Base.invokelatest(getfield, loader, :load)) ==
                  (probe, grand, :dynamic, 42)
            @test Base.invokelatest(isdefined, loader, :shared)
            @test parentmodule(Base.invokelatest(getfield, loader, :Box)) === loader
        end
        # File-level statements keep inlining the child.
        for source in (:(include($probe)), :(module M
        include($probe)
        end), :(
            begin
                include($probe)
            end
        ))
            woven = weave(source, Aspect[]; dir)
            calls(x) =
                x isa GlobalRef && x.name === :include_static_child ||
                x isa Expr && any(calls, x.args)
            @test !calls(woven)
        end
    end
end

@testset "Literal include paths are normalized as include normalizes them" begin
    mktempdir() do dir
        mkpath(joinpath(dir, "sub"))
        write(joinpath(dir, "leaf.jl"), "(@__FILE__, @__DIR__)")
        up = joinpath(dir, "sub", "up.jl")
        write(up, "include(" * repr("../leaf.jl") * ")")
        dot = joinpath(dir, "sub", "dot.jl")
        write(dot, "include(" * repr("./../leaf.jl") * ")")
        expected = (joinpath(dir, "leaf.jl"), dir)
        # A fresh module needs its own `include`, as a `module` block defines one.
        function fresh(name)
            scope = Module(gensym(name))
            Core.eval(scope, :(include(path) = Base.include($scope, path)))
            scope
        end
        for entry in (up, dot)
            # At a statement position the file is spliced; elsewhere it runs as
            # `include` runs it. Both read the same normalized path.
            statement = Expr(:block, Meta.parse("include($(repr(entry)))"))
            assigned = Meta.parse("r = include($(repr(entry)))")
            for source in (statement, assigned)
                @test Core.eval(fresh(:NativePath), source) == expected
                woven = weave(
                    source,
                    Aspect[];
                    dir,
                    config = AspConfig(preserve_linenumbernodes = true)
                )
                @test Core.eval(fresh(:WovenPath), woven) == expected
            end
            # The line nodes of the spliced file carry the normalized path too.
            files = Set{String}()
            collect_files!(x) =
                x isa LineNumberNode ? push!(files, string(x.file)) :
                x isa Expr ? foreach(collect_files!, x.args) : nothing
            collect_files!(
                weave(
                    statement,
                    Aspect[];
                    dir,
                    config = AspConfig(preserve_linenumbernodes = true)
                )
            )
            @test joinpath(dir, "leaf.jl") in files
            @test !any(f -> occursin("..", f) || occursin("./", f), files)
        end
    end
end

@testset "An include inside a block that stays whole runs at global scope" begin
    mktempdir() do dir
        write(joinpath(dir, "b.jl"), "module IncM\nend\nz = 2\n")
        write(joinpath(dir, "c.jl"), "macro two()\n    2\nend\nq = @two\n")
        input = Expr(
            :toplevel,
            :(x = 10),
            :(
                begin
                    local x = 1
                    include($(joinpath(dir, "b.jl")))
                    include($(joinpath(dir, "c.jl")))
                    y = x + z + q
                end
            ),
            :((x, y, z, q))
        )
        function fresh(name)
            scope = Module(gensym(name))
            Core.eval(scope, :(include(path) = Base.include($scope, path)))
            scope
        end
        native = Core.eval(fresh(:Native), input)
        @test native == (10, 5, 2, 2)
        woven = weave(input, Aspect[]; dir)
        @test Core.eval(fresh(:Woven), woven) == native
    end
end

@testset "The input block is a sequence of statements for its includes too" begin
    mktempdir() do dir
        write(joinpath(dir, "a.jl"), "x = 5\n")
        input = quote
            local x = 1
            include($(joinpath(dir, "a.jl")))
            x
        end
        records = AspectWeaver.Weaving.IncludeRecord[]
        prepared = AspectWeaver.Weaving.prepare_source(
            input,
            dir,
            AspectWeaver.Weaving.aj_macros_to_expand;
            included = records
        )
        @test only(records).mode == :static
        output = weave(input, Aspect[]; dir)
        @test !any(a -> a isa AspectWeaver.Weaving.StaticInclude, output.args)
        scope = Module(gensym(:RootInclude))
        Core.eval(scope, :(include(path) = Base.include($scope, path)))
        @test Core.eval(scope, output) == 5
    end
end
