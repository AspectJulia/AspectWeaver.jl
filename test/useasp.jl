function useasp_scope()
    scope = Module(gensym(:UseaspCaller))
    Core.eval(scope, :(using AspectWeaver))
    Core.eval(scope, :(include(path) = Base.include(@__MODULE__, path)))
    scope
end

function useasp_failure(f)
    try
        f()
        nothing
    catch err
        while err isa LoadError
            err = err.error
        end
        err
    end
end

useasp_get(scope, name) = Base.invokelatest(getfield, scope, name)

@testset "File marker prefix, suffix, scope and native declarations" begin
    mktempdir() do dir
        path = joinpath(dir, "app.jl")
        write(
            path,
            """
    using AspectWeaver
    events = Symbol[]
    generator(jp) = :(() -> push!(events, :advice))
    aspects = [Aspect(@PointcutCallFunction(:identity), @AdviceBefore(generator))]
    identity(push!(events, :prefix))
    setupasp(aspects; scope=@__MODULE__)
    @useasp
    using Base: identity
    import Base: +
    export work
    const SCALE = 2
    struct Box
        value::Int
    end
    macro callerprobe()
        QuoteNode(__module__)
    end
    work(x) = identity(x + SCALE)
    answer = work(4)
    push!(events, :suffix)
    (answer, Box(3).value, @callerprobe, copy(events))
    """
        )
        caller = useasp_scope()
        result = include_weaved(caller, path)
        @test result == (6, 3, caller, [:prefix, :advice, :suffix])
        @test parentmodule(useasp_get(caller, :work)) === caller
        @test parentmodule(useasp_get(caller, :Box)) === caller
        @test :work in names(caller)
        @test !isdefined(Main, :answer)
        @test Base.invokelatest(useasp_get(caller, :work), 5) == 7
        @test useasp_get(caller, :events) == [:prefix, :advice, :suffix, :advice]

        # No marker is an ordinary include, even without registration.
        native = joinpath(dir, "native.jl")
        write(native, "push!(events, :native)\nidentity(19)\n")
        @test include_weaved(caller, native) == 19
        @test last(useasp_get(caller, :events)) == :native
        fresh = useasp_scope()
        Core.eval(fresh, :(events = Symbol[]))
        @test include_weaved(fresh, native) == 19
        @test useasp_get(fresh, :events) == [:native]
        # Values need not be Exprs; the native callback also evaluates literals.
        write(native, "setupasp(Aspect[]; scope=@__MODULE__)\n@useasp\n42\n")
        @test include_weaved(fresh, native) == 42
    end
end

@testset "Marker grammar and errors do not evaluate arguments" begin
    mktempdir() do dir
        path = joinpath(dir, "markers.jl")
        for (source, message) in (
            ("@useasp\n", "requires setupasp"),
            ("setupasp(Aspect[]; scope=@__MODULE__)\n@useasp\n@useasp\n", "only once"),
            ("@useasp error(\"argument evaluated\")\n", "does not accept arguments"),
            ("begin\n@useasp\nend\n", "standalone file-top-level"),
            ("function f()\n@useasp\nend\n", "standalone file-top-level"),
            ("module Nested\n@useasp\nend\n", "standalone file-top-level"),
            ("x = (@useasp)\n", "standalone file-top-level")
        )
            write(path, source)
            err = useasp_failure(() -> include_weaved(useasp_scope(), path))
            @test err isa ArgumentError
            @test occursin(message, sprint(showerror, err))
        end
        outside = useasp_scope()
        err = useasp_failure(() -> Core.eval(outside, :(@useasp)))
        @test err isa ArgumentError
        @test occursin("only valid", sprint(showerror, err))
        # Quoted source stays data, both before and after activation.
        write(
            path,
            "q = :(@useasp)\nsetupasp(Aspect[]; scope=@__MODULE__)\nAspectWeaver.@useasp\nr = quote @useasp end\n(q, r)\n"
        )
        result = include_weaved(useasp_scope(), path)
        @test Meta.isexpr(result[1], :macrocall)
        @test Meta.isexpr(result[2], :block)
        @test AspectWeaver.Weaving.reject_nested_useasp(QuoteNode(:(@useasp))) === nothing
        @test AspectWeaver.Weaving.reject_nested_useasp(Expr(:inert, :(@useasp))) ===
              nothing
        @test AspectWeaver.Weaving.reject_nested_useasp(
            LineNumberNode(7, :callback_line)
        ) === nothing
        entries = AspectWeaver.Weaving.useasp_source_index(path)
        @test first(entries)[1] == LineNumberNode(1, Symbol(path))
        @test all(entry -> entry[1].file == Symbol(path), entries)
    end
end

@testset "Registration owner, custom header, live vectors and failed setup" begin
    mktempdir() do dir
        scope = useasp_scope()
        Core.eval(
            scope,
            quote
                events = Symbol[]
                a = [
                    Aspect(
                        @PointcutCallFunction(:identity),
                        @AdviceBefore(jp -> :(() -> push!(events, :a)))
                    )
                ]
                b = [
                    Aspect(
                        @PointcutCallFunction(:identity),
                        @AdviceBefore(jp -> :(() -> push!(events, :b)))
                    )
                ]
            end
        )
        a, b = useasp_get(scope, :a), useasp_get(scope, :b)
        setupasp(
            a;
            scope,
            config = AspConfig(toolsetname_header = :custom),
            sym_prefix = :useasp_prefix
        )
        slot = useasp_get(scope, AspectWeaver.Weaving.registered_weaver_slot)
        owner = slot[]
        @test owner.aspects === a && owner.sym_prefix === :useasp_prefix
        @test Base.invokelatest(isdefined, scope, Symbol("@custom"))
        @test_throws ArgumentError setupasp(
            b;
            scope,
            config = AspConfig(preserve_module = true)
        )
        @test slot[] === owner
        path = joinpath(dir, "live.jl")
        write(path, "@useasp\nidentity(1)\n")
        @test include_weaved(scope, path) == 1
        a[1] = b[1]
        @test include_weaved(scope, path) == 1
        @test useasp_get(scope, :events) == [:a, :b]
        # Captured parent owner remains fixed despite successful later setup.
        write(
            path,
            "@useasp\nsetupasp(b; scope=@__MODULE__, config=AspConfig(toolsetname_header=:other))\nidentity(2)\n"
        )
        a[1] = Aspect(
            @PointcutCallFunction(:identity),
            @AdviceBefore(jp -> :(() -> push!(events, :a)))
        )
        @test include_weaved(scope, path) == 2
        @test last(useasp_get(scope, :events)) == :a
        @test slot[].aspects === b
        write(path, "@useasp\nidentity(3)\n")
        @test include_weaved(scope, path) == 3
        @test last(useasp_get(scope, :events)) == :b
    end
end

# Registration bindings created in the same call must be read at the latest world.
function useasp_same_call_registration()
    a = [Aspect(@PointcutCallFunction(:identity), @AdviceNothing(); name = :a)]
    b = [Aspect(@PointcutCallFunction(:identity), @AdviceNothing(); name = :b)]
    scope = Module(gensym(:SameCallRegistration))
    missing = useasp_failure(() -> inspect_aspects(scope))
    setupasp(a; scope, sym_prefix = :same_call)
    first_snapshot = inspect_aspects(scope)
    slot = useasp_get(scope, AspectWeaver.Weaving.registered_weaver_slot)
    setupasp(b; scope, sym_prefix = :same_call)
    second_snapshot = inspect_aspects(scope)
    invalid = Module(gensym(:SameCallInvalid))
    Core.eval(invalid, :(const $(AspectWeaver.Weaving.registered_weaver_slot) = 1))
    invalid_inspect = useasp_failure(() -> inspect_aspects(invalid))
    refused = useasp_failure(() -> setupasp(Aspect[]; scope = invalid))
    (;
        missing,
        first_snapshot,
        slot,
        second_snapshot,
        invalid_inspect,
        refused,
        invalid_value = useasp_get(invalid, AspectWeaver.Weaving.registered_weaver_slot),
        invalid_has_api = Base.invokelatest(isdefined, invalid, :asp_code)
    )
end

@testset "Registration bindings are read at the latest world in the same call" begin
    result = useasp_same_call_registration()
    @test result.missing == ArgumentError("module has no AspectWeaver registration")
    @test getproperty.(result.first_snapshot.aspects, :name) == [:a]
    @test getproperty.(result.second_snapshot.aspects, :name) == [:b]
    # A second setup in the same call updates the published slot in place.
    @test getproperty.(result.slot[].aspects, :name) == [:b]
    @test result.invalid_inspect ==
          ArgumentError("invalid AspectWeaver registration binding")
    @test result.refused ==
          ArgumentError("reserved AspectWeaver registration binding already exists")
    @test result.invalid_value === 1 && !result.invalid_has_api
end

@testset "Nested includes, source locations and independent activation" begin
    mktempdir() do dir
        mkpath(joinpath(dir, "sub"))
        child = joinpath(dir, "sub", "child.jl")
        parent = joinpath(dir, "parent.jl")
        write(
            child,
            "childfile = @__FILE__\nchilddir = @__DIR__\nchildwork() = identity(8)\nchildwork()\n"
        )
        for preserve in (false, true)
            scope = useasp_scope()
            Core.eval(scope, :(events = Symbol[]))
            aspects = [
                Aspect(
                    @PointcutCallFunction(:identity),
                    @AdviceBefore(jp -> :(() -> push!(events, :hit)))
                )
            ]
            setupasp(
                aspects;
                scope,
                config = AspConfig(preserve_linenumbernodes = preserve)
            )
            write(parent, "@useasp\ninclude(\"sub/child.jl\")\n")
            mktempdir() do other
                cd(other) do
                    @test include_weaved(scope, parent) == 8
                end
            end
            @test useasp_get(scope, :events) == [:hit]
            @test useasp_get(scope, :childfile) == child
            @test useasp_get(scope, :childdir) == dirname(child)
            method = only(methods(useasp_get(scope, :childwork)))
            @test String(method.file) == child && method.line == 3
            # An inherited child marker is a contract error, before its prefix runs.
            write(joinpath(dir, "sub", "marker.jl"), "push!(events, :bad)\n@useasp\n")
            write(parent, "@useasp\ninclude(\"sub/marker.jl\")\n")
            err = useasp_failure(() -> include_weaved(scope, parent))
            @test err isa ArgumentError
            @test useasp_get(scope, :events) == [:hit]
            write(
                joinpath(dir, "sub", "failure.jl"),
                "function childfailure()\n error(\"child origin\")\nend\nchildfailure()\n"
            )
            write(parent, "@useasp\ninclude(\"sub/failure.jl\")\n")
            observed = try
                include_weaved(scope, parent)
                nothing
            catch caught
                (caught, catch_backtrace())
            end
            @test observed[1] isa LoadError
            @test any(
                frame ->
                    frame.func == :childfailure &&
                    String(frame.file) == joinpath(dir, "sub", "failure.jl") &&
                    frame.line == 2,
                stacktrace(observed[2])
            )
        end
        scope = useasp_scope()
        Core.eval(
            scope,
            quote
                events = Symbol[]
                a = [
                    Aspect(
                        @PointcutCallFunction(:identity),
                        @AdviceBefore(jp -> :(() -> push!(events, :a)))
                    )
                ]
                b = [
                    Aspect(
                        @PointcutCallFunction(:identity),
                        @AdviceBefore(jp -> :(() -> push!(events, :b)))
                    )
                ]
            end
        )
        setupasp(useasp_get(scope, :a); scope)
        independent = joinpath(dir, "independent.jl")
        write(independent, "setupasp(b; scope=@__MODULE__)\n@useasp\nidentity(2)\n")
        write(
            parent,
            "@useasp\ninclude_weaved(@__MODULE__, \"independent.jl\")\nidentity(3)\n"
        )
        @test include_weaved(scope, parent) == 3
        @test useasp_get(scope, :events) == [:b, :a]
        # Computed and qualified native includes do not inherit the mapping.
        write(independent, "identity(4)\n")
        write(
            parent,
            "@useasp\np = \"independent.jl\"\ninclude(p)\nBase.include(@__MODULE__, p)\n"
        )
        @test include_weaved(scope, parent) == 4
        @test useasp_get(scope, :events) == [:b, :a]
    end
end

@testset "Exceptions, loads, tasks and source wrappers" begin
    mktempdir() do dir
        bad, good = joinpath(dir, "bad.jl"), joinpath(dir, "good.jl")
        write(
            bad,
            "setupasp(Aspect[]; scope=@__MODULE__)\n@useasp\nerror(\"suffix failure\")\n"
        )
        write(good, "setupasp(Aspect[]; scope=@__MODULE__)\n@useasp\nidentity(7)\n")
        scope = useasp_scope()
        err = try
            include_weaved(scope, bad)
            nothing
        catch caught
            caught
        end
        @test err isa LoadError
        @test err.file == bad && err.line == 3
        @test useasp_failure(() -> throw(err)) isa ErrorException
        @test include_weaved(scope, good) == 7
        @test fetch(@async include_weaved(useasp_scope(), good)) == 7
        @test fetch(@async include_weaved(useasp_scope(), good)) == 7
        # A separate caller does not acquire another module's registration.
        write(good, "@useasp\n7\n")
        @test useasp_failure(() -> include_weaved(useasp_scope(), good)) isa ArgumentError
        @test include_weaved(scope, good) == 7
        write(
            good,
            "setupasp(Aspect[]; scope=@__MODULE__)\n@useasp\nfunction origin()\n error(\"origin\")\nend\norigin()\n"
        )
        observed = try
            include_weaved(useasp_scope(), good)
            nothing
        catch caught
            (caught, catch_backtrace())
        end
        @test observed[1] isa LoadError
        @test any(
            frame -> frame.func == :origin && String(frame.file) == good && frame.line == 4,
            stacktrace(observed[2])
        )
        # Match native top-level return behavior and side effects on this Julia.
        write(good, "push!(events, :before)\nreturn 17\npush!(events, :after)\n")
        native, woven = useasp_scope(), useasp_scope()
        Core.eval(native, :(events = Symbol[]))
        Core.eval(woven, :(events = Symbol[]))
        native_result = try
            (Base.include(native, good), nothing)
        catch e
            (nothing, typeof(useasp_failure(() -> throw(e))))
        end
        write(
            good,
            "setupasp(Aspect[]; scope=@__MODULE__)\n@useasp\npush!(events, :before)\nreturn 17\npush!(events, :after)\n"
        )
        woven_result = try
            (include_weaved(woven, good), nothing)
        catch e
            (nothing, typeof(useasp_failure(() -> throw(e))))
        end
        @test native_result == woven_result
        @test useasp_get(native, :events) == useasp_get(woven, :events)
        # Metadata indexing never evaluates or raises a later parser error early.
        for malformed in ("if\n", "x = (\n", "function broken(\n")
            native, woven = useasp_scope(), useasp_scope()
            for caller in (native, woven)
                Core.eval(caller, :(events = Symbol[]))
                setupasp(Aspect[]; scope = caller)
            end
            source = "push!(events, :before_parse_error)\nnothing\n" * malformed
            write(good, source)
            native_error = useasp_failure(() -> Base.include(native, good))
            write(good, replace(source, "\nnothing\n" => "\n@useasp\n"))
            woven_error = useasp_failure(() -> include_weaved(woven, good))
            @test typeof(native_error) === typeof(woven_error)
            @test !(woven_error isa ArgumentError)
            @test useasp_get(native, :events) == useasp_get(woven, :events)
        end
    end
end

@testset "Loader transports introductions, precedence and composite selection" begin
    mktempdir() do dir
        path = joinpath(dir, "composite.jl")
        write(
            path,
            """
    using AspectWeaver
    events = Symbol[]
    pc = PC(:call_function; pattern=:identity)
    firstadvice(jp) = :(() -> push!(events, :first))
    secondadvice(jp) = :(() -> push!(events, :second))
    aspects = [Aspect(pc | pc, @AdviceBefore(secondadvice); name=:second),
               Aspect(pc & pc, @AdviceBefore(firstadvice); name=:first)]
    introductions = [Introduction(PC(:struct; pattern=:Widget) | PC(:struct; pattern=:Widget),
        target -> :(payload(x::Widget) = x.value))]
    setupasp(aspects; scope=@__MODULE__, precedence=[:first => :second], introductions,
             config=AspConfig(toolsetname_header=:composite), sym_prefix=:file_composite)
    @useasp
    struct Widget; value::Int; end
    identity(payload(Widget(9)))
    """
        )
        scope = useasp_scope()
        @test include_weaved(scope, path) == 9
        @test useasp_get(scope, :events) == [:first, :second]
        owner = useasp_get(scope, AspectWeaver.Weaving.registered_weaver_slot)[]
        @test owner.introductions === useasp_get(scope, :introductions)
        @test owner.precedence == [:first => :second]
        @test owner.config.toolsetname_header === :composite
    end
end

@testset "Streaming Introduction collision guards retain prior effects" begin
    mktempdir() do dir
        path = joinpath(dir, "collisions.jl")
        registration = """
            events = Symbol[]
            intros = [Introduction(@PointcutStruct(:Widget), _ -> :(payload(x::Widget) = x.value))]
            setupasp(Aspect[]; scope=@__MODULE__, introductions=intros)
            @useasp
            """
        declaration = "struct Widget; value::Int; end\n"
        later = "push!(events, :before_collision)\npayload(x::Widget) = 99\n"
        for tail in (later, "push!(events, :before_collision)\ninclude(\"later.jl\")\n")
            write(joinpath(dir, "later.jl"), "payload(x::Widget) = 99\n")
            write(path, registration * declaration * tail)
            scope = useasp_scope()
            err = useasp_failure(() -> include_weaved(scope, path))
            @test err isa ArgumentError
            @test occursin("collides with an earlier introduction", sprint(showerror, err))
            @test useasp_get(scope, :events) == [:before_collision]
            @test Core.eval(scope, :(payload(Widget(5)))) == 5
        end
        # Source before activation also participates, without being evaluated again.
        write(path, declaration * "payload(x::Widget) = 99\n" * registration * declaration)
        scope = useasp_scope()
        err = useasp_failure(() -> include_weaved(scope, path))
        @test err isa ArgumentError
        @test occursin("collides with supported source signature", sprint(showerror, err))
        @test Core.eval(scope, :(payload(Widget(5)))) == 99
        # Repeating a compatible declaration must not repeat its introduction.
        write(
            path,
            registration * declaration * "push!(events, :before_collision)\n" * declaration
        )
        scope = useasp_scope()
        err = useasp_failure(() -> include_weaved(scope, path))
        @test err isa ArgumentError
        @test occursin("collides with an earlier introduction", sprint(showerror, err))
        @test useasp_get(scope, :events) == [:before_collision]
        # Supported distinct overloads and ordinary source redefinitions stay native.
        write(
            path,
            registration *
            declaration *
            "payload(x::Widget, y::Int) = x.value+y\nraw(x) = 1\nraw(x) = 2\n(payload(Widget(5)), payload(Widget(5), 2), raw(0))\n"
        )
        @test include_weaved(useasp_scope(), path) == (5, 7, 2)
    end
end

@testset "Streaming original-arity constructors yield to later source constructors" begin
    mktempdir() do dir
        path = joinpath(dir, "later_constructor.jl")
        # Each registration is given as source for the file and as an object for weave.
        field = "Introduction(@PointcutStruct(:Point), _ -> [IntroducedField(:(hits = 0))])"
        explicit = "Introduction(@PointcutStruct(:Point), _ -> :(Point(x) = Point(round(Int, x), -1)))"
        objects = Dict(
            field => Introduction(
                @PointcutStruct(:Point),
                _ -> [IntroducedField(:(hits = 0))]
            ),
            explicit => Introduction(
                @PointcutStruct(:Point),
                _ -> :(Point(x) = Point(round(Int, x), -1))
            )
        )
        registration(intros) = """
            setupasp(Aspect[]; scope=@__MODULE__, introductions=[$(join(intros, ", "))])
            @useasp
            """
        declaration = "struct Point; x::Int; end\n"
        later = "Point(x) = Point(round(Int, x))\n"
        uses = "push!(events, Point(2).x)\npush!(events, try Point(2.4) catch err typeof(err) end)\n"
        result = "(events, Point(2.4).hits, Point(2.4).x, typeof(Point(2.4).x), length(methods(Point)))\n"
        bodies = [
            "events = Any[]\n" * declaration * later * result,
            "events = Any[]\n" * declaration * "include(\"later.jl\")\n" * result,
            "events = Any[]\n" * declaration * uses * later * result,
            "events = Any[]\n" * declaration * uses * "include(\"later.jl\")\n" * result
        ]
        write(joinpath(dir, "later.jl"), later)
        function batch(body, intros)
            ex = Meta.parseall(body; filename = path)
            woven = weave(ex, Aspect[]; introductions = [objects[i] for i in intros], dir)
            Core.eval(Module(gensym(:BatchPoint)), woven)
        end
        for body in bodies
            expected = batch(body, [field])
            @test expected[2:4] == (0, 2, Int)
            write(path, registration([field]) * body)
            @test include_weaved(useasp_scope(), path) == expected
        end
        @test batch(bodies[3], [field])[1] == Any[2, MethodError]
        # An explicit introduction of the same signature still collides with the source,
        # when the source statement is reached.
        intros = [field, explicit]
        @test_throws ArgumentError batch(bodies[1], intros)
        for body in bodies[3:4]
            write(path, registration(intros) * body)
            scope = useasp_scope()
            err = useasp_failure(() -> include_weaved(scope, path))
            @test err isa ArgumentError
            @test occursin("collides with an earlier introduction", sprint(showerror, err))
            # The explicit constructor serves calls until the source collides with it.
            events = useasp_get(scope, :events)
            @test length(events) == 2 && events[1] == 2 && events[2].hits == -1
        end
        # Without a later source constructor the original-arity constructors remain.
        write(
            path,
            registration([field]) * "events = Any[]\n" * declaration * uses * "events\n"
        )
        @test include_weaved(useasp_scope(), path) == Any[2, InexactError]
    end
end

@testset "Precompiled streaming constructors are not overwritten" begin
    mktempdir() do dir
        package = joinpath(dir, "packages", "LaterConstructorProbe")
        mkpath(joinpath(package, "src"))
        write(
            joinpath(package, "src", "LaterConstructorProbe.jl"),
            """
            module LaterConstructorProbe
            using AspectWeaver
            intros = [Introduction(@PointcutStruct(:Point), _ -> [IntroducedField(:(hits = 0))])]
            setupasp(Aspect[]; scope=@__MODULE__, introductions=intros)
            include_weaved(@__MODULE__, "woven.jl")
            end
            """
        )
        write(
            joinpath(package, "src", "woven.jl"),
            "@useasp\nstruct Point; x::Int; end\ninclude(\"later.jl\")\n"
        )
        write(joinpath(package, "src", "later.jl"), "Point(x) = Point(round(Int, x))\n")
        depots = join([joinpath(dir, "depot"); DEPOT_PATH], Sys.iswindows() ? ';' : ':')
        loads = join(
            [joinpath(dir, "packages"), pkgdir(AspectWeaver), "@stdlib"],
            Sys.iswindows() ? ';' : ':'
        )
        probe = """
            using LaterConstructorProbe
            id = Base.PkgId("LaterConstructorProbe")
            point = LaterConstructorProbe.Point(2.4)
            print(Base.isprecompiled(id), ' ', point.x, ' ', point.hits)
            """
        command = addenv(
            `$(Base.julia_cmd()) --startup-file=no --compiled-modules=yes --warn-overwrite=yes -e $probe`,
            "JULIA_DEPOT_PATH" => depots,
            "JULIA_LOAD_PATH" => loads,
            "JULIA_PROJECT" => nothing,
            "JULIA_PKG_OFFLINE" => "true"
        )
        result = run_child(command)
        @test child_stdout(result) == "true 2 0"
        @test !occursin("overwrit", result.stderr)
    end
end

@testset "Streaming new-arity source constructors are rejected as in weave" begin
    mktempdir() do dir
        path = joinpath(dir, "new_arity.jl")
        intro = Introduction(@PointcutStruct(:Point), _ -> [IntroducedField(:(hits = 0))])
        registration = """
            setupasp(Aspect[]; scope=@__MODULE__, introductions=[Introduction(@PointcutStruct(:Point), _ -> [IntroducedField(:(hits = 0))])])
            @useasp
            """
        declaration = "events = Any[]\nstruct Point; x::Int; end\npush!(events, :between)\n"
        later = "Point(x, y) = Point(x + y)\n"
        result = "(events, Point(1, 2).x, try Point(2.4) catch err typeof(err) end)\n"
        write(joinpath(dir, "later.jl"), later)
        # The registration location differs between the file and this test.
        message(err) = replace(sprint(showerror, err), r"\(\S.*?:\d+\)" => "(location)")
        for body in
            (declaration * later * result, declaration * "include(\"later.jl\")\n" * result)
            write(path, body)
            native = Base.include(useasp_scope(), path)
            @test native == (Any[:between], 3, InexactError)
            expected = useasp_failure(
                () ->
                    weave(Meta.parseall(body), Aspect[]; introductions = [intro], dir)
            )
            @test expected isa ArgumentError
            @test occursin("which a source constructor replaces", expected.msg)
            write(path, registration * body)
            scope = useasp_scope()
            err = useasp_failure(() -> include_weaved(scope, path))
            @test err isa ArgumentError
            @test message(err) == message(expected)
            # The source constructor is rejected before it replaces the automatic one;
            # the statements before it have run.
            @test useasp_get(scope, :events) == Any[:between]
            point = Core.eval(scope, :(Point(1, 2)))
            @test (point.x, point.hits) == (1, 2)
            @test_throws InexactError Core.eval(scope, :(Point(2.4)))
        end
    end
end

@testset "Precompiled rejected source constructors do not overwrite" begin
    # A new-arity and an unclassified later source constructor, as in the streaming tests.
    for (name, later, message) in (
        (
            "NewArityProbe",
            "Point(x, y) = Point(x + y)\n",
            "which a source constructor replaces"
        ),
        ("UnclassifiedProbe", "Point((x,)) = Point(x)\n", "unclassified constructors")
    )
        mktempdir() do dir
            package = joinpath(dir, "packages", name)
            mkpath(joinpath(package, "src"))
            write(
                joinpath(package, "src", "$name.jl"),
                """
                module $name
                using AspectWeaver
                intros = [Introduction(@PointcutStruct(:Point), _ -> [IntroducedField(:(hits = 0))])]
                setupasp(Aspect[]; scope=@__MODULE__, introductions=intros)
                include_weaved(@__MODULE__, "woven.jl")
                end
                """
            )
            write(
                joinpath(package, "src", "woven.jl"),
                "@useasp\nstruct Point; x::Int; end\ninclude(\"later.jl\")\n"
            )
            write(joinpath(package, "src", "later.jl"), later)
            sep = Sys.iswindows() ? ';' : ':'
            depots = join([joinpath(dir, "depot"); DEPOT_PATH], sep)
            loads = join([joinpath(dir, "packages"), pkgdir(AspectWeaver), "@stdlib"], sep)
            command = addenv(
                `$(Base.julia_cmd()) --startup-file=no --compiled-modules=yes --warn-overwrite=yes -e "using $name"`,
                "JULIA_DEPOT_PATH" => depots,
                "JULIA_LOAD_PATH" => loads,
                "JULIA_PROJECT" => nothing,
                "JULIA_PKG_OFFLINE" => "true"
            )
            result = run_child(command)
            log = result.stdout * result.stderr
            @test !child_succeeded(result)
            @test occursin(message, log)
            @test !occursin("overwrit", log)
        end
    end
end

@testset "Streaming unclassified source constructors are rejected as in weave" begin
    mktempdir() do dir
        path = joinpath(dir, "unclassified.jl")
        # Each registration is given as source for the file and as an object for weave.
        field = "Introduction(@PointcutStruct(:Point), _ -> [IntroducedField(:(hits = 0))])"
        constructor = "Introduction(@PointcutStruct(:Point), _ -> :(Point() = Point(5)))"
        objects = Dict(
            field => Introduction(
                @PointcutStruct(:Point),
                _ -> [IntroducedField(:(hits = 0))]
            ),
            constructor =>
                Introduction(@PointcutStruct(:Point), _ -> :(Point() = Point(5)))
        )
        registration(intro) = """
            setupasp(Aspect[]; scope=@__MODULE__, introductions=[$intro])
            @useasp
            """
        declaration = "events = Any[]\nstruct Point; x::Int; end\npush!(events, :between)\n"
        # A destructured argument leaves the constructor unclassified.
        later = "Point(x::Int, y::Int, (z,)) = Point(x + y + z)\n"
        result = "(events, Point(1, 2, (3,)).x, fieldnames(Point))\n"
        write(joinpath(dir, "later.jl"), later)
        # The registration location differs between the file and this test.
        message(err) = replace(sprint(showerror, err), r"\(\S.*?:\d+\)" => "(location)")
        for (intro, expected_message) in (
                (
                    field,
                    "fields cannot be introduced into a struct with unclassified constructors"
                ),
                (constructor, "cannot classify existing constructors for Point")
            ),
            body in (
                declaration * later * result,
                declaration * "include(\"later.jl\")\n" * result
            )

            write(path, body)
            native = Base.include(useasp_scope(), path)
            @test native == (Any[:between], 6, (:x,))
            expected = useasp_failure(
                () -> weave(
                    Meta.parseall(body),
                    Aspect[];
                    introductions = [objects[intro]],
                    dir
                )
            )
            @test expected isa ArgumentError
            @test occursin(expected_message, expected.msg)
            write(path, registration(intro) * body)
            scope = useasp_scope()
            err = useasp_failure(() -> include_weaved(scope, path))
            @test err isa ArgumentError
            @test message(err) == message(expected)
            # The unclassified constructor is rejected before it is defined; the
            # statements before it have run.
            @test useasp_get(scope, :events) == Any[:between]
            @test_throws MethodError Core.eval(scope, :(Point(1, 2, (3,))))
        end
        # A function that only shares the module is not a constructor of the struct.
        other = "events = Any[]\nstruct Point; x::Int; end\nscale(x::Int, (y,)) = x * y\n(Point(2).hits, scale(2, (3,)))\n"
        write(path, registration(field) * other)
        @test include_weaved(useasp_scope(), path) == (0, 6)
    end
end

@testset "Documented source methods are recorded as undocumented ones" begin
    mktempdir() do dir
        path = joinpath(dir, "documented.jl")
        field = "Introduction(@PointcutStruct(:Point), _ -> [IntroducedField(:(hits = 0))])"
        explicit = "Introduction(@PointcutStruct(:Point), _ -> :(Point(x) = Point(round(Int, x), -1)))"
        objects = Dict(
            field => Introduction(
                @PointcutStruct(:Point),
                _ -> [IntroducedField(:(hits = 0))]
            ),
            explicit => Introduction(
                @PointcutStruct(:Point),
                _ -> :(Point(x) = Point(round(Int, x), -1))
            )
        )
        registration(intros) = """
            setupasp(Aspect[]; scope=@__MODULE__, introductions=[$(join(intros, ", "))])
            @useasp
            """
        # The undocumented definition first, then each documentation form.
        documented(definition) = [
            definition,
            "\"Documented.\" " * definition,
            "@doc \"Documented.\" " * definition,
            "Core.@doc \"Documented.\" " * definition,
            "Base.@doc raw\"Documented.\" " * definition
        ]
        message(err) = replace(sprint(showerror, err), r"\(\S.*?:\d+\)" => "(location)")
        function batch(body, intros)
            ex = Meta.parseall(body; filename = path)
            woven = weave(ex, Aspect[]; introductions = [objects[i] for i in intros], dir)
            Core.eval(Module(gensym(:BatchPoint)), woven)
        end
        function stream(body, intros)
            write(path, registration(intros) * body)
            scope = useasp_scope()
            (scope, useasp_failure(() -> include_weaved(scope, path)))
        end
        # A documented original-arity source constructor omits the compatible one, so
        # the use before it fails as without the documentation.
        prefix = "events = Any[]\nstruct Point; x::Int; end\npush!(events, try Point(2.4) catch err typeof(err) end)\n"
        result = "(events, Point(2.4).hits, Point(2.4).x, length(methods(Point)))\n"
        for definition in documented("Point(x) = Point(round(Int, x))")
            body = prefix * definition * "\n" * result
            @test batch(body, [field]) == (Any[MethodError], 0, 2, 4)
            write(path, registration([field]) * body)
            @test include_weaved(useasp_scope(), path) == (Any[MethodError], 0, 2, 4)
        end
        # A documented source method collides with an explicit introduction as an
        # undocumented one does, at the same statement.
        plain = nothing
        for definition in documented("Point(x) = Point(round(Int, x))")
            body = prefix * definition * "\n" * result
            expected = useasp_failure(() -> batch(body, [field, explicit]))
            scope, err = stream(body, [field, explicit])
            @test expected isa ArgumentError && err isa ArgumentError
            isnothing(plain) && (plain = (message(expected), message(err)))
            @test (message(expected), message(err)) == plain
            # The explicit constructor served the use before the source statement.
            events = useasp_get(scope, :events)
            @test length(events) == 1 && events[1].hits == -1
        end
        # A documented new-arity source constructor is rejected as an undocumented one.
        prefix = "events = Any[]\nstruct Point; x::Int; end\npush!(events, :between)\n"
        result = "(events, Point(1, 2).x, try Point(2.4) catch err typeof(err) end)\n"
        plain = nothing
        for definition in documented("Point(x, y) = Point(x + y)")
            body = prefix * definition * "\n" * result
            @test Base.include_string(useasp_scope(), body) ==
                  (Any[:between], 3, InexactError)
            expected = useasp_failure(() -> batch(body, [field]))
            scope, err = stream(body, [field])
            @test expected isa ArgumentError && err isa ArgumentError
            isnothing(plain) && (plain = message(expected))
            @test message(expected) == message(err) == plain
            @test useasp_get(scope, :events) == Any[:between]
            @test_throws InexactError Core.eval(scope, :(Point(2.4)))
        end
        # Documentation of a signature without a definition records no method, so the
        # compatible constructor remains as in native code.
        body = "struct Point; x::Int; end\n\"Documented.\" Point(x)\ntry Point(2.4) catch err typeof(err) end\n"
        @test Base.include_string(useasp_scope(), body) == InexactError
        @test batch(body, [field]) == InexactError
        write(path, registration([field]) * body)
        @test include_weaved(useasp_scope(), path) == InexactError
    end
end

@testset "Original top-level metadata and strict callback diagnostics" begin
    mktempdir() do dir
        path = joinpath(dir, "original-source.jl")
        prefix = """
            using AspectWeaver
            seen = Tuple{Symbol,Int}[]
            function call_source(jp)
                original = only(jp.original_arg_exprs)
                push!(seen, (original.args[2].file, original.args[2].line))
                :(() -> nothing)
            end
            function assignment_source(jp)
                original = jp.original_full_expr.args[2]
                push!(seen, (original.args[2].file, original.args[2].line))
                :(() -> nothing)
            end
            aspects = [Aspect(@PointcutCallFunction(:identity), @AdviceBefore(call_source)),
                       Aspect(@PointcutAssignment(:sourcevalue), @AdviceBefore(assignment_source))]
            setupasp(aspects; scope=@__MODULE__)
            """
        callline = count(==('\n'), prefix) + 2
        assignmentline = callline + 1
        write(
            path,
            prefix * "@useasp\nidentity(@__LINE__)\nsourcevalue = @__LINE__\nsourcevalue\n"
        )
        scope = useasp_scope()
        @test include_weaved(scope, path) == assignmentline
        @test useasp_get(scope, :seen) ==
              [(Symbol(path), callline), (Symbol(path), assignmentline)]

        strictpath = joinpath(dir, "strict-source.jl")
        write(
            strictpath,
            "aspects = [Aspect(@PointcutCallFunction(:identity), @AdviceBeforeWithArgs(jp -> :((refs,args) -> nothing)))]\nsetupasp(aspects; scope=@__MODULE__)\n@useasp\nidentity.([1,2])\n"
        )
        err = try
            include_weaved(useasp_scope(), strictpath)
            nothing
        catch caught
            caught
        end
        @test err isa LoadError
        @test err.file == strictpath && err.line == 4
        inner = useasp_failure(() -> throw(err))
        @test inner isa ArgumentError
        @test occursin("$strictpath:4", sprint(showerror, inner))
    end
end

@testset "Former AspectJulia entry point" begin
    # Published sources mark weaved files with the former package name.
    for marker in (
        :(AspectJulia.@useasp),
        :(AspectJulia.Weaving.@useasp),
        :(AspectWeaver.@useasp),
        :(AspectWeaver.Weaving.@useasp)
    )
        @test AspectWeaver.Weaving.is_useasp_marker(marker)
    end
    @test !AspectWeaver.Weaving.is_useasp_marker(:(Other.@useasp))
    @test !AspectWeaver.Weaving.is_useasp_marker(:(AspectJulia.Other.@useasp))
    # The compatibility package forwards every binding to AspectWeaver.
    legacy = Module(:LegacyEntry)
    Base.include(
        legacy,
        joinpath(@__DIR__, "..", "lib", "AspectJulia", "src", "AspectJulia.jl")
    )
    AspectJulia = Core.eval(legacy, :AspectJulia)
    @test setdiff(names(AspectWeaver), [:AspectWeaver]) ⊆ names(AspectJulia)
    @test AspectJulia.weave === AspectWeaver.weave
    @test AspectJulia.Weaving === AspectWeaver.Weaving
    @test getfield(AspectJulia, Symbol("@useasp")) === AspectWeaver.Weaving.var"@useasp"
end

@testset "Inherited children keep the native include environment" begin
    mktempdir() do dir
        mkpath(joinpath(dir, "sub", "deeper"))
        child = joinpath(dir, "sub", "child.jl")
        deeper = joinpath(dir, "sub", "deeper", "grand.jl")
        for (name, value) in (
            "grand.jl" => ":parent",
            joinpath("sub", "grand.jl") => ":child",
            "weaved.jl" => ":parentweaved",
            joinpath("sub", "weaved.jl") => ":childweaved"
        )
            write(joinpath(dir, name), value * "\n")
        end
        write(joinpath(dir, "sub", "fails.jl"), "error(\"grandchild failure\")\n")
        write(deeper, "deeperpath = Base.source_path()\n")
        write(
            child,
            """
            p = "grand.jl"
            viabase = Base.include(@__MODULE__, p)
            viainclude = include(p)
            viaweaved = include_weaved(@__MODULE__, "weaved.jl")
            try
                Base.include(@__MODULE__, "fails.jl")
            catch
            end
            include("deeper/grand.jl")
            (viabase, viainclude, viaweaved, Base.source_path(), deeperpath)
            """
        )
        expected = (:child, :child, :childweaved, child, deeper)
        @test Base.include(useasp_scope(), child) == expected
        parent = joinpath(dir, "parent.jl")
        write(
            parent,
            "using AspectWeaver\nsetupasp(Aspect[]; scope=@__MODULE__)\n@useasp\ninclude(\"sub/child.jl\")\n"
        )
        before = Base.source_path(nothing)
        @test include_weaved(useasp_scope(), parent) == expected
        @test Base.source_path(nothing) == before

        # A failing child restores the caller and nests LoadError as native include does.
        write(
            joinpath(dir, "sub", "broken.jl"),
            "brokenpath = Base.source_path()\nerror(\"child failure\")\n"
        )
        write(
            parent,
            "setupasp(Aspect[]; scope=@__MODULE__)\n@useasp\ninclude(\"sub/broken.jl\")\n"
        )
        native = joinpath(dir, "native.jl")
        write(native, "include(\"sub/broken.jl\")\n")
        loader = joinpath(dir, "loader.jl")
        write(
            loader,
            "err = try\n load(@__MODULE__, target)\n nothing\ncatch caught\n caught\nend\n(err, Base.source_path())\n"
        )
        for (target, load, line) in ((native, Base.include, 1), (parent, include_weaved, 3))
            scope = useasp_scope()
            Core.eval(scope, :(target = $target))
            Core.eval(scope, :(load = $load))
            err, after = Base.include(scope, loader)
            @test after == loader
            @test useasp_get(scope, :brokenpath) == joinpath(dir, "sub", "broken.jl")
            @test err isa LoadError && err.file == target && err.line == line
            inner = err.error
            @test inner isa LoadError
            @test inner.file == joinpath(dir, "sub", "broken.jl") && inner.line == 2
            @test inner.error isa ErrorException
        end
        @test Base.source_path(nothing) == before
    end
end

@testset "Inherited includes outside file-level statements keep include semantics" begin
    mktempdir() do dir
        mkpath(joinpath(dir, "sub"))
        probe = joinpath(dir, "sub", "probe.jl")
        grand = joinpath(dir, "sub", "grand.jl")
        write(grand, "grandseen = Base.source_path()\n")
        write(
            probe,
            "seen = Base.source_path()\ninclude(\"grand.jl\")\nstruct Box\n    v::Int\nend\nshared = identity(41)\n(seen, grandseen, Box(shared).v + 1)\n"
        )
        native = joinpath(dir, "native.jl")
        parent = joinpath(dir, "parent.jl")
        header = "events = Symbol[]\nsetupasp([Aspect(@PointcutCallFunction(:identity), @AdviceBefore(jp -> :(() -> push!(events, :hit))))]; scope=@__MODULE__)\n@useasp\n"
        result = "(r, isdefined(@__MODULE__, :shared), isdefined(@__MODULE__, :Box), Base.source_path())\n"
        before = Base.source_path(nothing)
        for position in (
            "try\nglobal r = include(\"sub/probe.jl\")\ncatch\nend\n",
            "if true\nr = include(\"sub/probe.jl\")\nend\n",
            "function load()\nlocal shared = 0\ninclude(\"sub/probe.jl\")\nend\nr = load()\n",
            "r = let shared = 0\ninclude(\"sub/probe.jl\")\nend\n",
            "r = include(\"sub/probe.jl\")\n"
        )
            write(native, position * result)
            write(parent, header * position * result)
            @test Base.include(useasp_scope(), native) ==
                  ((probe, grand, 42), true, true, native)
            scope = useasp_scope()
            @test include_weaved(scope, parent) == ((probe, grand, 42), true, true, parent)
            @test useasp_get(scope, :events) == [:hit]
            @test Base.source_path(nothing) == before
        end
        # A marker in a child included from a function is still rejected before weaving.
        write(joinpath(dir, "sub", "marker.jl"), "@useasp\n")
        write(parent, header * "function load()\ninclude(\"sub/marker.jl\")\nend\n")
        err = useasp_failure(() -> include_weaved(useasp_scope(), parent))
        @test err isa ArgumentError && occursin("inherited includes", err.msg)
    end
end

@testset "Precompiled packages track statically included files" begin
    mktempdir() do dir
        package = joinpath(dir, "packages", "StaticIncludeProbe")
        mkpath(joinpath(package, "src", "nested"))
        # Without a project file the package resolves AspectWeaver through the load path.
        write(
            joinpath(package, "src", "StaticIncludeProbe.jl"),
            """
            module StaticIncludeProbe
            using AspectWeaver
            setupasp(Aspect[]; scope=@__MODULE__)
            include_weaved(@__MODULE__, "woven.jl")
            @asp include("nested/macro_child.jl")
            asp_src(joinpath(@__DIR__, "nested", "src_file.jl"))
            end
            """
        )
        write(
            joinpath(package, "src", "woven.jl"),
            "@useasp\ninclude(\"nested/child.jl\")\n"
        )
        write(joinpath(package, "src", "nested", "child.jl"), "include(\"grand.jl\")\n")
        grand = joinpath(package, "src", "nested", "grand.jl")
        macro_child = joinpath(package, "src", "nested", "macro_child.jl")
        write(grand, "grand() = :old\n")
        write(macro_child, "macro_child() = :old\n")
        # A file given to the registered source API is a dependency too.
        src_file = joinpath(package, "src", "nested", "src_file.jl")
        write(src_file, "src_file() = :old\n")
        depots = join([joinpath(dir, "depot"); DEPOT_PATH], Sys.iswindows() ? ';' : ':')
        loads = join(
            [joinpath(dir, "packages"), pkgdir(AspectWeaver), "@stdlib"],
            Sys.iswindows() ? ';' : ':'
        )
        probe = """
            using StaticIncludeProbe
            id = Base.PkgId("StaticIncludeProbe")
            print(Base.isprecompiled(id), ' ', StaticIncludeProbe.grand(), ' ', StaticIncludeProbe.macro_child(), ' ', StaticIncludeProbe.src_file())
            """
        command = addenv(
            `$(Base.julia_cmd()) --startup-file=no --compiled-modules=yes -e $probe`,
            "JULIA_DEPOT_PATH" => depots,
            "JULIA_LOAD_PATH" => loads,
            "JULIA_PROJECT" => nothing,
            "JULIA_PKG_OFFLINE" => "true"
        )
        @test child_stdout(command) == "true old old old"
        write(grand, "grand() = :new_grand\n")
        @test child_stdout(command) == "true new_grand old old"
        write(macro_child, "macro_child() = :new_macro\n")
        @test child_stdout(command) == "true new_grand new_macro old"
        write(src_file, "src_file() = :new_src\n")
        @test child_stdout(command) == "true new_grand new_macro new_src"
    end
end

# A path whose conversion throws stands in for a failing metadata read.
struct UseaspThrowingPath <: AbstractString
    err::Any
end
Base.ncodeunits(::UseaspThrowingPath) = 0
Base.iterate(::UseaspThrowingPath, _ = 1) = nothing
Base.String(path::UseaspThrowingPath) = throw(path.err)
Base.convert(::Type{String}, path::UseaspThrowingPath) = throw(path.err)

@testset "Metadata pre-read rethrows interrupts and resource exhaustion" begin
    for err in (InterruptException(), OutOfMemoryError(), StackOverflowError())
        @test try
            AspectWeaver.Weaving.useasp_source_index(UseaspThrowingPath(err))
            nothing
        catch caught
            caught
        end === err
    end
    # Ordinary read failures are left for native include to report.
    for err in (SystemError("open", 2), ErrorException("read failure"))
        @test isnothing(AspectWeaver.Weaving.useasp_source_index(UseaspThrowingPath(err)))
    end
    mktempdir() do dir
        path = joinpath(dir, "malformed.jl")
        write(path, "setupasp(Aspect[]; scope=@__MODULE__)\nnothing\nx = (\n")
        native = useasp_failure(() -> Base.include(useasp_scope(), path))
        write(path, "setupasp(Aspect[]; scope=@__MODULE__)\n@useasp\nx = (\n")
        woven = useasp_failure(() -> include_weaved(useasp_scope(), path))
        @test typeof(native) === typeof(woven)
        @test !(woven isa ArgumentError)
        @test isnothing(
            AspectWeaver.Weaving.useasp_source_index(joinpath(dir, "missing.jl"))
        )
    end
end

# Replace each `from => to` symbol once; replacements are not visited again.
useasp_replace(ex, pairs) =
    ex isa Symbol && haskey(pairs, ex) ? pairs[ex] :
    ex isa Expr ? Expr(ex.head, (useasp_replace(arg, pairs) for arg in ex.args)...) : ex

# The ordinary top-level expressions of a file, in order, as its include passes them.
function useasp_ordinary_statements(path)
    filter(
        ex ->
            !(ex isa LineNumberNode) &&
            !AspectWeaver.Weaving.is_useasp_marker(ex) &&
            !(ex isa Expr && ex.head in (:error, :incomplete)),
        Meta.parseall(read(path, String); filename = path).args
    )
end

function useasp_recording_mapper(pairs = Dict{Symbol, Any}())
    seen = Any[]
    mapper = function (ex)
        push!(seen, deepcopy(ex))
        useasp_replace(ex, pairs)
    end
    (mapper, seen)
end

@testset "User expression mapper composes with streaming weaving" begin
    mktempdir() do dir
        child = "push!(events, :child)\nidentity(0)\n"
        write(joinpath(dir, "child.jl"), child)
        write(joinpath(dir, "made.jl"), "push!(events, :made)\nidentity(0)\n")
        path = joinpath(dir, "mapped.jl")
        write(
            path,
            """
            using AspectWeaver
            events = Any[]
            generator(jp) = :(() -> push!(events, :advice))
            aspects = [Aspect(@PointcutCallFunction(:identity), @AdviceBefore(generator))]
            push!(events, MAPPED)
            WOVEN
            include("child.jl")
            setupasp(aspects; scope=@__MODULE__)
            @useasp
            push!(events, MAPPED)
            WOVEN
            include("child.jl")
            MAKE_INCLUDE
            (copy(events), MAPPED)
            """
        )
        pairs = Dict{Symbol, Any}(
            :MAPPED => QuoteNode(:mapped),
            :WOVEN => :(identity(0)),
            :MAKE_INCLUDE => :(include("made.jl"))
        )
        mapper, seen = useasp_recording_mapper(pairs)
        scope = useasp_scope()
        # The prefix runs the mapped statements natively, the native include of the
        # prefix and its child are not mapped, and the woven suffix weaves the mapped
        # statements and literal children read from them, which are not mapped either.
        @test include_weaved(mapper, scope, path) == (
            Any[:mapped, :child, :mapped, :advice, :child, :advice, :made, :advice],
            :mapped
        )
        # Once per ordinary original statement, in order; never the marker, the children
        # or a mapped result.
        @test isequal(seen, useasp_ordinary_statements(path))
        @test length(seen) == 13

        # The do-block form passes the mapper first.
        do_seen = Any[]
        do_scope = useasp_scope()
        value = include_weaved(do_scope, path) do ex
            push!(do_seen, ex)
            useasp_replace(ex, pairs)
        end
        @test value[2] == :mapped && length(do_seen) == 13

        # `identity` is the two-argument loader.
        plain = joinpath(dir, "plain.jl")
        write(
            plain,
            """
            using AspectWeaver
            events = Symbol[]
            aspects = [Aspect(@PointcutCallFunction(:identity),
                @AdviceBefore(jp -> :(() -> push!(events, :advice))))]
            setupasp(aspects; scope=@__MODULE__)
            @useasp
            include("child.jl")
            identity(copy(events))
            """
        )
        write(joinpath(dir, "child.jl"), "push!(events, :child)\n")
        @test include_weaved(identity, useasp_scope(), plain) ==
              include_weaved(useasp_scope(), plain) ==
              [:child, :advice]
    end
end

@testset "Mapper markers, errors and source locations" begin
    mktempdir() do dir
        path = joinpath(dir, "mapped_errors.jl")
        marker = Expr(:macrocall, Symbol("@useasp"), LineNumberNode(1, :mapper))
        prefix = "events = Symbol[]\nsetupasp(Aspect[]; scope=@__MODULE__)\n"
        # A mapper cannot make a marker, standalone or nested, before or after the
        # original one; earlier statements keep their effects.
        for (source, line) in (
                (prefix * "push!(events, :before)\nMARK\n@useasp\n", 4),
                (prefix * "@useasp\npush!(events, :before)\nMARK\n", 5)
            ),
            made in (marker, Expr(:block, :(push!(events, :made)), marker))

            write(path, source)
            mapper, _ = useasp_recording_mapper(Dict{Symbol, Any}(:MARK => made))
            scope = useasp_scope()
            err = try
                include_weaved(mapper, scope, path)
                nothing
            catch caught
                caught
            end
            @test err isa LoadError && err.file == path && err.line == line
            @test err.error isa ArgumentError
            @test occursin("must not return a @useasp marker", sprint(showerror, err.error))
            @test useasp_get(scope, :events) == [:before]
        end
        # A marker added by mutating the given expression is also rejected.
        write(path, prefix * "@useasp\npush!(events, :before)\nbegin\n    nothing\nend\n")
        scope = useasp_scope()
        mutate = ex -> (Meta.isexpr(ex, :block) && push!(ex.args, marker); ex)
        err = try
            include_weaved(mutate, scope, path)
            nothing
        catch caught
            caught
        end
        @test err isa LoadError && err.line == 5 && err.error isa ArgumentError
        @test occursin("must not return a @useasp marker", sprint(showerror, err.error))
        @test useasp_get(scope, :events) == [:before]
        # Original nested markers are rejected before the mapper sees them.
        write(path, prefix * "@useasp\nbegin\n    @useasp\nend\n")
        mapper, seen = useasp_recording_mapper()
        err = useasp_failure(() -> include_weaved(mapper, useasp_scope(), path))
        @test err isa ArgumentError
        @test occursin("standalone file-top-level marker", sprint(showerror, err))
        @test length(seen) == 2

        # Mapper exceptions and failures of mapped statements carry the original
        # statement's file and line, before and after the marker.
        for (source, line) in (
                (prefix * "push!(events, :before)\nFAIL\n@useasp\n", 4),
                (prefix * "@useasp\npush!(events, :before)\n\nFAIL\n", 6)
            ),
            fail in (:mapper, :mapped)

            write(path, source)
            mapper = function (ex)
                ex === :FAIL && fail === :mapper && error("mapper failed")
                ex === :FAIL ? :(error("mapped failed")) : ex
            end
            scope = useasp_scope()
            err = try
                include_weaved(mapper, scope, path)
                nothing
            catch caught
                caught
            end
            @test err isa LoadError && err.file == path && err.line == line
            @test err.error isa ErrorException
            @test err.error.msg == (fail === :mapper ? "mapper failed" : "mapped failed")
            @test useasp_get(scope, :events) == [:before]
        end

        # Parser errors reach the native include unmapped.
        write(path, "setupasp(Aspect[]; scope=@__MODULE__)\n@useasp\ny = 1\nx = (\n")
        mapper, seen = useasp_recording_mapper()
        mapped = useasp_failure(() -> include_weaved(mapper, useasp_scope(), path))
        native = useasp_failure(() -> include_weaved(useasp_scope(), path))
        @test typeof(mapped) === typeof(native)
        @test !(mapped isa ArgumentError)
        @test isequal(seen, useasp_ordinary_statements(path))
    end
end

@testset "Mapped statements drive introduction records" begin
    mktempdir() do dir
        path = joinpath(dir, "mapped_intro.jl")
        registration = """
            intros = [Introduction(@PointcutStruct(:Widget), _ -> :(payload(x::Widget) = x.value))]
            setupasp(Aspect[]; scope=@__MODULE__, introductions=intros)
            @useasp
            """
        declaration = "struct Widget; value::Int; end\n"
        rename = Dict{Symbol, Any}(:other => :payload)
        # Prefix records use the mapped statements, without mapping them again.
        write(path, declaration * "other(x::Widget) = 99\n" * registration * declaration)
        @test (include_weaved(useasp_scope(), path); true)
        mapper, seen = useasp_recording_mapper(rename)
        scope = useasp_scope()
        err = useasp_failure(() -> include_weaved(mapper, scope, path))
        @test err isa ArgumentError
        @test occursin("collides with supported source signature", sprint(showerror, err))
        @test Core.eval(scope, :(payload(Widget(5)))) == 99
        @test length(seen) == 5
        # Suffix statements are woven as mapped.
        write(
            path,
            registration *
            declaration *
            "events = [:before]\nother(x::Widget) = 99\n(events, payload(Widget(5)))\n"
        )
        @test include_weaved(useasp_scope(), path) == ([:before], 5)
        scope = useasp_scope()
        mapper, _ = useasp_recording_mapper(rename)
        err = useasp_failure(() -> include_weaved(mapper, scope, path))
        @test err isa ArgumentError
        @test occursin("collides with an earlier introduction", sprint(showerror, err))
        @test useasp_get(scope, :events) == [:before]

        # A mapper's output cannot be read ahead, so with a mapper a later
        # original-arity constructor is checked as any later source method.
        field = "Introduction(@PointcutStruct(:Point), _ -> [IntroducedField(:(hits = 0))])"
        write(
            path,
            "setupasp(Aspect[]; scope=@__MODULE__, introductions=[$field])\n@useasp\n" *
            "events = [:between]\nstruct Point; x::Int; end\nPoint(x) = Point(round(Int, x))\n" *
            "(events, Point(2.4).hits)\n"
        )
        @test include_weaved(useasp_scope(), path) == ([:between], 0)
        scope = useasp_scope()
        err = useasp_failure(() -> include_weaved(ex -> ex, scope, path))
        @test err isa ArgumentError
        @test occursin("collides with an earlier introduction", sprint(showerror, err))
        @test useasp_get(scope, :events) == [:between]
    end
end

@testset "Explicit loaders keep their own mappers" begin
    mktempdir() do dir
        write(joinpath(dir, "inner.jl"), "1 + 1\n:inner\n")
        path = joinpath(dir, "outer.jl")
        write(
            path,
            """
            using AspectWeaver
            inner_seen = Any[]
            setupasp(Aspect[]; scope=@__MODULE__)
            @useasp
            inner = include_weaved(ex -> (push!(inner_seen, ex); ex), @__MODULE__, "inner.jl")
            plain = include_weaved(@__MODULE__, "inner.jl")
            (inner, plain, inner_seen)
            """
        )
        mapper, seen = useasp_recording_mapper()
        inner, plain, inner_seen = include_weaved(mapper, useasp_scope(), path)
        @test inner === plain === :inner
        @test isequal(inner_seen, useasp_ordinary_statements(joinpath(dir, "inner.jl")))
        @test isequal(seen, useasp_ordinary_statements(path))
    end
end

@testset "Loader call_scope declares each top-level statement complete" begin
    mktempdir() do dir
        registration = """
            using AspectWeaver
            seen = Any[]
            aspects = [Aspect(@PointcutCallFunction(:identity),
                @AdviceBeforeWithArgs(jp -> :((refs, info) -> push!(seen, info.args))))]
            setupasp(aspects; scope=@__MODULE__)
            """
        path = joinpath(dir, "complete.jl")
        write(
            path,
            registration *
            "@useasp\n" *
            "function work(x)\n    identity(x)\nend\n" *
            "captured = let y = 2\n    g = () -> identity(y)\n    y = 5\n    g()\nend\n" *
            "(work(3), captured)\n"
        )
        # The default keeps rejecting calls that read unseen bindings.
        scope = useasp_scope()
        err = useasp_failure(() -> include_weaved(scope, path))
        @test err isa ArgumentError
        @test occursin("call_scope=:complete", sprint(showerror, err))
        @test useasp_get(scope, :seen) == []
        err = useasp_failure(() -> include_weaved(scope, path; call_scope = :fragment))
        @test err isa ArgumentError
        @test occursin("call_scope=:complete", sprint(showerror, err))

        # Each statement is analyzed whole, including captures reassigned later.
        scope = useasp_scope()
        @test include_weaved(scope, path; call_scope = :complete) == (3, 5)
        @test useasp_get(scope, :seen) == [(5,), (3,)]
        scope = useasp_scope()
        @test include_weaved(identity, scope, path; call_scope = :complete) == (3, 5)
        @test useasp_get(scope, :seen) == [(5,), (3,)]
        scope = useasp_scope()
        value = include_weaved(scope, path; call_scope = :complete) do ex
            ex
        end
        @test value == (3, 5)
        @test useasp_get(scope, :seen) == [(5,), (3,)]

        # Literal children inherit the declaration; explicit loaders use their own.
        write(joinpath(dir, "child.jl"), "child_work(x) = identity(x)\nchild_work(7)\n")
        write(
            joinpath(dir, "explicit.jl"),
            "@useasp\nexplicit_work(x) = identity(x)\nexplicit_work(8)\n"
        )
        parent = joinpath(dir, "parent.jl")
        write(parent, registration * "@useasp\ninclude(\"child.jl\")\n")
        scope = useasp_scope()
        @test include_weaved(scope, parent; call_scope = :complete) == 7
        @test useasp_get(scope, :seen) == [(7,)]
        @test useasp_failure(() -> include_weaved(useasp_scope(), parent)) isa ArgumentError
        write(
            parent,
            registration * "@useasp\ninclude_weaved(@__MODULE__, \"explicit.jl\")\n"
        )
        err = useasp_failure(
            () -> include_weaved(useasp_scope(), parent; call_scope = :complete)
        )
        @test err isa ArgumentError
        @test occursin("call_scope=:complete", sprint(showerror, err))
        write(
            parent,
            registration *
            "@useasp\ninclude_weaved(@__MODULE__, \"explicit.jl\"; call_scope=:complete)\n"
        )
        scope = useasp_scope()
        @test include_weaved(scope, parent) == 8
        @test useasp_get(scope, :seen) == [(8,)]

        # Constructs whose completeness cannot be analyzed are still rejected.
        for statement in (
            "let y = 1
    @noinline(identity(y))
end
",
            "struct Cell\n    x\n    Cell(x) = new(identity(x))\nend\n"
        )
            write(path, registration * "@useasp\n" * statement)
            err = useasp_failure(
                () -> include_weaved(useasp_scope(), path; call_scope = :complete)
            )
            @test err isa ArgumentError
        end

        # Invalid declarations are rejected before any statement runs.
        write(path, "effects = [:ran]
" * registration * "@useasp
1
")
        for (mapexpr, options) in Iterators.product(
            (nothing, identity, ex -> ex),
            ((call_scope = :whole,), (call_scope = "complete",), (unknown = true,))
        )
            scope = useasp_scope()
            err = useasp_failure(
                () ->
                    isnothing(mapexpr) ? include_weaved(scope, path; options...) :
                    include_weaved(mapexpr, scope, path; options...)
            )
            if haskey(options, :unknown)
                @test err isa MethodError
            elseif options.call_scope isa Symbol
                @test err isa ArgumentError
                @test sprint(showerror, err) ==
                      "ArgumentError: call_scope must be :fragment or :complete"
            else
                @test err isa TypeError
            end
            @test !isdefined(scope, :effects)
        end
        scope = useasp_scope()
        @test include_weaved(scope, path; call_scope = :complete) == 1
        @test useasp_get(scope, :effects) == [:ran]
    end
end

@testset "Includes inside a block after the marker run as include runs them" begin
    mktempdir() do dir
        mkpath(joinpath(dir, "sub"))
        write(joinpath(dir, "sub", "leaf.jl"), "leafpath = Base.source_path()\n")
        write(
            joinpath(dir, "sub", "child.jl"),
            "childpath = Base.source_path()\ninclude(\"leaf.jl\")\nchildwork() = identity(3)\nchildwork()\n"
        )
        parent = joinpath(dir, "parent.jl")
        write(parent, "@useasp\nbegin\n    include(\"sub/child.jl\")\nend\n")
        scope = useasp_scope()
        Core.eval(scope, :(events = Symbol[]))
        aspects = [
            Aspect(
                @PointcutCallFunction(:identity),
                @AdviceBefore(jp -> :(() -> push!(events, :hit)))
            )
        ]
        setupasp(aspects; scope)
        @test include_weaved(scope, parent) == 3
        @test useasp_get(scope, :events) == [:hit]
        # The child and its computed include see the child's own path.
        @test useasp_get(scope, :childpath) == joinpath(dir, "sub", "child.jl")
        @test useasp_get(scope, :leafpath) == joinpath(dir, "sub", "leaf.jl")
    end
end

@testset "A block that declares a local runs its include at global scope" begin
    mktempdir() do dir
        write(joinpath(dir, "b.jl"), "x = 5\n")
        parent = joinpath(dir, "parent.jl")
        write(
            parent,
            "@useasp\nx = 10\nbegin\n    local x = 1\n    include(\"b.jl\")\n    inner = x\nend\n(x, inner)\n"
        )
        scope = useasp_scope()
        setupasp(Aspect[]; scope)
        @test include_weaved(scope, parent) == (5, 1)
    end
end

@testset "Module includes retain owner, nested context and load errors" begin
    mktempdir() do dir
        mkdir(joinpath(dir, "sub"))
        parent = joinpath(dir, "parent.jl")
        child = joinpath(dir, "sub", "child.jl")
        write(joinpath(dir, "grand.jl"), ":parent\n")
        write(joinpath(dir, "sub", "grand.jl"), ":child\n")
        write(
            child,
            "source_file = Base.source_path()\np = \"grand.jl\"\nresult = include(p)\nchildmethod() = 8\n"
        )
        definitions = [
            "module M\ninclude(\"sub/child.jl\")\nvalue = childmethod()\nend",
            "module Outer\nmodule M\ninclude(\"sub/child.jl\")\nvalue = childmethod()\nend\nend\nconst M = Outer.M",
            "\"documented\"\nmodule M\ninclude(\"sub/child.jl\")\nvalue = childmethod()\nend",
            "baremodule M\nimport Base\ninclude(p) = Base.include(M, p)\ninclude(\"sub/child.jl\")\nvalue = childmethod()\nend"
        ]
        prior = Base.source_path()
        for definition in definitions
            write(
                parent,
                "@useasp\n" *
                definition *
                "\n(M.source_file, M.result, M.value, Base.source_path())\n"
            )
            scope = Module()
            Core.eval(scope, :(using AspectWeaver))
            setupasp(Aspect[]; scope)
            @test include_weaved(scope, parent) == (child, :child, 8, parent)
            @test Base.source_path() == prior
        end
        write(child, "x = 1\nerror(\"child failure\")\n")
        write(parent, "@useasp\nmodule M\ninclude(\"sub/child.jl\")\nend\n")
        scope = Module()
        Core.eval(scope, :(using AspectWeaver))
        setupasp(Aspect[]; scope)
        err = try
            include_weaved(scope, parent)
            nothing
        catch err
            err
        end
        errors = Any[]
        while err isa LoadError
            push!(errors, err)
            err = err.error
        end
        @test any(e -> e.file == child && e.line == 2, errors)
        @test Base.source_path() == prior
    end
end

@testset "Woven child includes notify observers at execution" begin
    mktempdir() do dir
        function observe(
            woven;
            failure = nothing,
            mapexpr = identity,
            change_source = false
        )
            parent = joinpath(dir, "parent.jl")
            marker = woven ? "@useasp" : "# native"
            write(
                parent,
                "using AspectWeaver\nsetupasp(Aspect[]; scope=@__MODULE__)\n" *
                "include(\"before.jl\")\n" *
                marker *
                "\n" *
                "include(\"child.jl\")\nvalue = include(\"rhs.jl\")\n" *
                "later() = include(\"runtime.jl\")\nlater()\nlater()\n" *
                "if false; include(\"never.jl\"); end\n" *
                "dynamic = \"dynamic.jl\"\ninclude(dynamic)\n" *
                "Base.include(@__MODULE__, \"explicit.jl\")\n" *
                "module Nested; include(\"module.jl\"); end\n17\n"
            )
            write(joinpath(dir, "child.jl"), "include(\"grand.jl\")\n")
            for name in (
                "before",
                "grand",
                "rhs",
                "runtime",
                "never",
                "dynamic",
                "explicit",
                "module"
            )
                write(joinpath(dir, name * ".jl"), "17\n")
            end
            scope = useasp_scope()
            events = Any[]
            observed_module(m) = m === scope ? :root : nameof(m)
            first =
                (m, p) -> begin
                    push!(
                        events,
                        (1, observed_module(m), basename(p), Base.source_path(nothing))
                    )
                    if change_source && basename(p) == "child.jl"
                        task_local_storage()[:SOURCE_PATH] = joinpath(dir, "observer.jl")
                    end
                    basename(p) == failure && error("callback failed")
                end
            # This callback is newer than the executing test function's world.
            second = Core.eval(
                Module(),
                :(
                    (m, p) -> push!(
                        $events,
                        (2, $observed_module(m), basename(p), Base.source_path(nothing))
                    )
                )
            )
            previous = Base.source_path(nothing)
            push!(Base.include_callbacks, first, second)
            result = nothing
            errors = Any[]
            try
                result = include_weaved(mapexpr, scope, parent)
            catch err
                while err isa LoadError
                    push!(errors, (err.file, err.line))
                    err = err.error
                end
                push!(errors, sprint(showerror, err))
            finally
                filter!(cb -> cb !== first && cb !== second, Base.include_callbacks)
            end
            @test Base.source_path(nothing) === previous
            (; events, errors, result)
        end
        for mapexpr in (identity, ex -> ex),
            failure in (nothing, "child.jl", "grand.jl", "rhs.jl", "runtime.jl")

            native = observe(false; failure, mapexpr)
            woven = observe(true; failure, mapexpr)
            @test woven == native
            if isnothing(failure)
                @test woven.result == 17
                @test isempty(woven.errors)
                @test [event[3] for event in woven.events[1:2:end]] == [
                    "parent.jl",
                    "before.jl",
                    "child.jl",
                    "grand.jl",
                    "rhs.jl",
                    "runtime.jl",
                    "runtime.jl",
                    "dynamic.jl",
                    "explicit.jl",
                    "module.jl"
                ]
                @test [event[1] for event in woven.events] == repeat([1, 2], 10)
                @test woven.events[end][2] == :Nested
            else
                @test last(woven.errors) == "callback failed"
                @test woven.events[end][1] == 1
                @test woven.events[end][3] == failure
            end
        end
        @test observe(true; change_source = true) == observe(false; change_source = true)
        seen = Any[]
        callback = (m, p) -> push!(seen, p)
        child = joinpath(dir, "runtime.jl")
        source = Expr(
            :block,
            LineNumberNode(1, Symbol(joinpath(dir, "inspect.jl"))),
            :(result = include($child))
        )
        push!(Base.include_callbacks, callback)
        try
            weave(source, Aspect[])
            preview_weave(source, Aspect[])
            @test isempty(seen)
        finally
            filter!(cb -> cb !== callback, Base.include_callbacks)
        end
    end
end

@testset "Mapper syntax reuse preserves prefix collision declarations" begin
    mktempdir() do dir
        path = joinpath(dir, "mapped.jl")
        write(
            path,
            "struct Widget; value::Int; end\nf(x::Widget)=1\ng(x::Widget)=2\n@useasp\nstruct Widget; value::Int; end\nsuffix_ran=true\n"
        )
        for kind in (:identity, :copy, :root, :nested)
            scope = useasp_scope()
            setupasp(
                Aspect[];
                scope,
                introductions = [
                    Introduction(PC(:struct; pattern = :Widget), _ -> :(f(x::Widget) = 99))
                ]
            )
            buffer = Expr(:(=))
            signature = Expr(:call)
            mapper =
                kind == :identity ? identity :
                kind == :copy ? deepcopy :
                ex -> begin
                    if Meta.isexpr(ex, :(=)) && Meta.isexpr(ex.args[1], :call)
                        if kind == :root
                            empty!(buffer.args)
                            append!(buffer.args, ex.args)
                            return buffer
                        else
                            empty!(signature.args)
                            append!(signature.args, ex.args[1].args)
                            ex.args[1] = signature
                        end
                    end
                    ex
                end
            err = useasp_failure(() -> include_weaved(mapper, scope, path))
            @test err isa ArgumentError
            @test occursin(
                "method collides with supported source signature",
                sprint(showerror, err)
            )
            @test Core.eval(scope, :((f(Widget(7)), g(Widget(7))))) == (1, 2)
            @test !isdefined(scope, :suffix_ran)
        end
    end
end

@testset "Streaming vararg source constructors stay beside original-arity constructors" begin
    mktempdir() do dir
        path = joinpath(dir, "cell.jl")
        field =
            Introduction(@PointcutStruct(:Cell), _ -> [IntroducedField(:(extra::Int = 0))])
        function stream(body)
            write(path, "@useasp\n" * body)
            scope = useasp_scope()
            Core.eval(scope, :(using AspectWeaver))
            setupasp(Aspect[]; scope, introductions = [field])
            include_weaved(scope, path)
        end
        batch(body) = Core.eval(
            Module(gensym(:BatchCell)),
            weave(Meta.parseall(body), Aspect[]; dir, introductions = [field])
        )
        declaration = "struct Cell\n    value::Int\nend\n"
        cases = (
            (
                "Cell(value::Int, labels::String...) = Cell(value)\n",
                "(Cell(1, \"ok\").extra, Cell(1).value)\n"
            ),
            (
                "Cell(value::Int, labels...) = Cell(value)\n",
                "(Cell(1, \"ok\").extra, Cell(1).value)\n"
            ),
            (
                "Cell(value::Int, labels::T...) where {T} = Cell(value)\n",
                "(Cell(1, 2.0).extra, Cell(1).value)\n"
            ),
            (
                "Cell(value::Int, labels::Vararg{String}) = Cell(value)\n",
                "(Cell(1, \"ok\").extra, Cell(1).value)\n"
            )
        )
        for (definition, use) in cases
            body = declaration * definition * use
            expected = batch(body)
            @test expected == (0, 1)
            @test stream(body) == expected
            write(joinpath(dir, "child.jl"), definition)
            included = declaration * "include(\"child.jl\")\n" * use
            @test stream(included) == batch(included) == expected
        end
        # An equal fixed source constructor is still omitted in favour of the source.
        fixed = declaration * "Cell(value::Int) = Cell(value, 5)\nCell(1).extra\n"
        @test stream(fixed) == batch(fixed) == 5
        # An explicit introduction that overlaps a later vararg is still a collision.
        explicit = Introduction(@PointcutStruct(:Cell), _ -> :(mark(c::Cell) = 1))
        write(path, "@useasp\n" * declaration * "mark(c::Cell, labels::String...) = 2\n")
        scope = useasp_scope()
        Core.eval(scope, :(using AspectWeaver))
        setupasp(Aspect[]; scope, introductions = [explicit])
        err = useasp_failure(() -> include_weaved(scope, path))
        @test err isa ArgumentError
        @test occursin("collides with an earlier introduction", sprint(showerror, err))
    end
end

@testset "Streaming detects collisions in includes on the right of an assignment" begin
    mktempdir() do dir
        path = joinpath(dir, "main.jl")
        write(joinpath(dir, "marks.jl"), "mark(x::Cell) = 2\n")
        write(joinpath(dir, "makes.jl"), "Cell(x::Int, y::Int) = Cell(x + y)\n")
        for (file, generator, message) in (
            (
                "marks.jl",
                _ -> :(mark(x::Cell) = 1),
                "collides with an earlier introduction"
            ),
            (
                "makes.jl",
                _ -> IntroducedField(:(extra::Int = 0)),
                "which a source constructor replaces"
            )
        )
            write(
                path,
                "@useasp\nstruct Cell\n    x::Int\nend\nloaded = include(\"$file\")\n"
            )
            scope = useasp_scope()
            Core.eval(scope, :(using AspectWeaver))
            setupasp(
                Aspect[];
                scope,
                introductions = [Introduction(@PointcutStruct(:Cell), generator)]
            )
            err = useasp_failure(() -> include_weaved(scope, path))
            @test err isa ArgumentError
            @test occursin(message, sprint(showerror, err))
        end
    end
end
