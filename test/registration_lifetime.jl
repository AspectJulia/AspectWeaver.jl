@testset "Registration generator lifetime" begin
    project = dirname(Base.active_project())
    fixture = joinpath(@__DIR__, "fixtures", "registration_lifetime.jl")
    command = `$(Base.julia_cmd()) --startup-file=no --project=$project $fixture $(pathof(AspectWeaver))`
    result = run_child(command)
    log = result.stdout * result.stderr
    @test child_succeeded(result)
    @test occursin("REGISTRATION_GC_PASS", log)

    # Inspect actual generated method constants, rather than retaining a separate
    # test-side reference to the registration while checking its ownership.
    function owners(method)
        result = AspectWeaver.Weaving.RegisteredWeaver[]
        function visit(value)
            if value isa AspectWeaver.Weaving.RegisteredWeaver
                push!(result, value)
            elseif value isa Expr
                foreach(visit, value.args)
            elseif value isa QuoteNode
                visit(value.value)
            end
        end
        foreach(visit, Base.uncompressed_ast(method).code)
        if isempty(result) && :call_scope in Base.kwarg_decl(method)
            # Inspect the body linked by this exact Method, including saved old wrappers.
            body = Base.invokelatest(Base.bodyfunction, method)
            body_method = only(methods(body))
            foreach(visit, Base.uncompressed_ast(body_method).code)
        end
        unique(result)
    end
    function registration(label)
        source = Module(gensym(:GeneratorSource))
        Core.eval(source, :(using AspectWeaver))
        Core.eval(
            source,
            quote
                const label = $(QuoteNode(label))
                named(jp) = :(() -> push!(events, $(QuoteNode(label))))
                closure = let value=label
                    jp -> :(() -> push!(events, $(QuoteNode(value))))
                end
                struct CallableGenerator end
                (generator::CallableGenerator)(jp) =
                    :(() -> push!(events, $(QuoteNode(label))))
            end
        )
        (
            source,
            [
                Base.invokelatest(getfield, source, :named),
                Base.invokelatest(getfield, source, :closure),
                Base.invokelatest(Base.invokelatest(getfield, source, :CallableGenerator))
            ]
        )
    end
    source_a, generators_a = registration(:a)
    source_b, generators_b = registration(:b)
    pc = @PointcutExecutionFunction(:work)
    modules(owner) =
        unique(Module[m for aspect in owner.aspects for m in aspect.module_roots])
    latestfield(scope, name) = Base.invokelatest(getfield, scope, name)
    input = :(
        begin
            events=Symbol[]
            work() = 7
            work()
            events
        end
    )
    evaluate(callable) =
        Core.eval(Module(gensym(:RegistrationOutput)), Base.invokelatest(callable, input))
    destination_a = Module(gensym(:DestinationA))
    destination_b = Module(gensym(:DestinationB))
    config = AspConfig(toolsetname_header = :lifetime)
    for (generator_a, generator_b) in zip(generators_a, generators_b)
        aspects = [
            Aspect(pc, @AdviceBefore(generator_a); name = :a),
            Aspect(pc, @AdviceBefore(generator_b) & @AdviceAfter(generator_a); name = :b)
        ]
        setupasp(aspects; scope = destination_a, config, precedence = [:a => :b])
        callable = latestfield(destination_a, :lifetime_code_nr)
        owner = only(owners(which(callable, (Expr,))))
        @test Set(modules(owner)) == Set([source_a, source_b])
        @test all(a -> length(a.module_roots) == length(unique(a.module_roots)), aspects)
        @test owner.aspects === aspects
        @test evaluate(callable) == [:a, :b, :a]
        for name in (:lifetime_code, :lifetime_src, :lifetime_src_nr)
            method = only(methods(latestfield(destination_a, name)))
            @test only(owners(method)) === owner
        end
        for name in (Symbol("@lifetime"), Symbol("@lifetime_nr"))
            @test only(owners(only(methods(latestfield(destination_a, name))))) === owner
        end
    end

    # A repeated header replaces the existing methods without adding a binding
    # per setup. A saved generic function follows normal method replacement;
    # a saved old Method still owns its original registration.
    saved_callable = latestfield(destination_a, :lifetime_code_nr)
    saved_method = which(saved_callable, (Expr,))
    bindings = Set(names(destination_a; all = true))
    setupasp(
        [Aspect(pc, @AdviceBefore(first(generators_b)))];
        scope = destination_b,
        config
    )
    for _ = 1:8
        setupasp(
            [Aspect(pc, @AdviceBefore(first(generators_a)))];
            scope = destination_a,
            config
        )
    end
    GC.gc()
    @test Set(names(destination_a; all = true)) == bindings
    @test latestfield(destination_a, :lifetime_code_nr) === saved_callable
    @test evaluate(saved_callable) == [:a]
    @test evaluate(latestfield(destination_b, :lifetime_code_nr)) == [:b]
    old_owner = only(owners(saved_method))
    @test Set(modules(old_owner)) == Set([source_a, source_b])
    @test Core.eval(
        Module(gensym(:OldRegistration)),
        Base.invokelatest(old_owner, input, pwd())
    ) == [:a, :b, :a]

    # Keep the pre-existing live-array contract: changes after setup take effect
    # on the next call, and root ownership follows the current Aspect values.
    live = Aspect[]
    setupasp(live; scope = destination_b, config)
    callable = latestfield(destination_b, :lifetime_code_nr)
    @test evaluate(callable) == Symbol[]
    push!(live, Aspect(pc, @AdviceBefore(first(generators_a))))
    @test evaluate(callable) == [:a]
    live[1] = Aspect(pc, @AdviceBefore(first(generators_b)))
    @test evaluate(callable) == [:b]
    owner = only(owners(which(callable, (Expr,))))
    @test modules(owner) == [source_b]
    empty!(live)
    @test isempty(owner.aspects)
    @test evaluate(callable) == Symbol[]
    parent = [Aspect(pc, @AdviceBefore(first(generators_a)))]
    setupasp(view(parent, :); scope = destination_b, config)
    callable = latestfield(destination_b, :lifetime_code_nr)
    @test evaluate(callable) == [:a]
    parent[1] = Aspect(pc, @AdviceBefore(first(generators_b)))
    @test evaluate(callable) == [:b]

    # The original constructor has only two positional arguments, with a name
    # keyword. Preserve both calls; the ownership field is private state.
    @test Aspect(pc, @AdviceBefore(first(generators_a))).name === nothing
    @test Aspect(pc, @AdviceBefore(first(generators_a)); name = :named).name === :named
    @test !applicable(Aspect, pc, @AdviceBefore(first(generators_a)), :named)
end

@testset "Registered keyword entry points retain methods and stable bindings" begin
    # This scope is separate from the original lifetime and GC regression above.
    function literal_owner(method)
        found = AspectWeaver.Weaving.RegisteredWeaver[]
        function visit(value)
            if value isa AspectWeaver.Weaving.RegisteredWeaver
                push!(found, value)
            elseif value isa Expr
                foreach(visit, value.args)
            elseif value isa QuoteNode
                visit(value.value)
            end
        end
        foreach(visit, Base.uncompressed_ast(method).code)
        only(unique(found))
    end
    caught(f) =
        try
            f()
            nothing
        catch err
            err
        end
    generated = Ref(0)
    before = @AdviceBefore(jp -> (generated[] += 1; :(() -> nothing)))
    original_aspects = [Aspect(@PointcutCallFunction(:identity), before)]
    replacement_aspects = copy(original_aspects)
    destination = Module(gensym(:KeywordEntries))
    config = AspConfig(toolsetname_header = :keyword_entry)
    setupasp(original_aspects; scope = destination, config)
    saved_methods = Tuple{Method, Method}[]
    entries = []
    mktempdir() do directory
        source = joinpath(directory, "entry.jl")
        write(source, "identity(1)\n")
        for suffix in (:code, :src, :code_nr, :src_nr)
            callable =
                Base.invokelatest(getfield, destination, Symbol(:keyword_entry_, suffix))
            argument = suffix in (:src, :src_nr) ? source : :(identity(1))
            positional = which(callable, (typeof(argument),))
            keyword = which(
                Core.kwcall,
                (typeof((call_scope = :complete,)), typeof(callable), typeof(argument))
            )
            push!(saved_methods, (positional, keyword))
            push!(entries, (callable, typeof(argument)))
            @test Base.kwarg_decl(positional) == [:call_scope]
            @test literal_owner(positional) === literal_owner(keyword)
            @test literal_owner(positional).aspects === original_aspects
            for options in
                (NamedTuple(), (call_scope = :fragment,), (call_scope = :complete,))
                result = Base.invokelatest(callable, argument; options...)
                if suffix in (:code_nr, :src_nr)
                    @test result isa Expr
                    @test Core.eval(Module(gensym(:KeywordResult)), result) == 1
                else
                    @test result == 1
                end
            end
            for options in ((unknown = true,), (call_scope = :complete, unknown = true))
                count_before = generated[]
                @test_throws MethodError Base.invokelatest(callable, argument; options...)
                @test generated[] == count_before
            end
            count_before = generated[]
            invalid =
                caught(() -> Base.invokelatest(callable, argument; call_scope = :invalid))
            @test invalid isa ArgumentError
            @test sprint(showerror, invalid) ==
                  "ArgumentError: call_scope must be :fragment or :complete"
            @test generated[] == count_before
            for options in ((call_scope = 1,), (call_scope = 1, unknown = true))
                count_before = generated[]
                invalid = caught(() -> Base.invokelatest(callable, argument; options...))
                @test invalid isa TypeError
                @test occursin("call_scope", sprint(showerror, invalid))
                @test generated[] == count_before
            end
            for arguments in ((), (42,), (argument, argument))
                @test_throws MethodError Base.invokelatest(callable, arguments...)
            end
            if suffix in (:src, :src_nr)
                @test_throws TypeError Base.invokelatest(
                    callable,
                    source * ".missing";
                    call_scope = 1
                )
            end
        end
        bindings = Set(names(destination; all = true))
        for _ = 1:8
            setupasp(replacement_aspects; scope = destination, config)
        end
        @test Set(names(destination; all = true)) == bindings
        for ((old_positional, old_keyword), (callable, argument_type)) in
            zip(saved_methods, entries)
            new_positional = which(callable, (argument_type,))
            new_keyword = which(
                Core.kwcall,
                (typeof((call_scope = :complete,)), typeof(callable), argument_type)
            )
            @test literal_owner(old_positional) === literal_owner(old_keyword)
            @test literal_owner(old_positional).aspects === original_aspects
            @test literal_owner(new_positional) === literal_owner(new_keyword)
            @test literal_owner(new_positional).aspects === replacement_aspects
            @test literal_owner(old_positional) !== literal_owner(new_positional)
        end
    end
end

@testset "Registration binds its implementation outside the registration scope" begin
    events = Symbol[]
    pc = @PointcutExecutionFunction(:work)
    advice = @AdviceBefore(jp -> :(() -> $(push!)($events, :before)))
    config = AspConfig(toolsetname_header = :scoped_entry)
    latestfield(scope, name) = Base.invokelatest(getfield, scope, name)
    bare(label) = Core.eval(@__MODULE__, :(baremodule $(gensym(label)) end))
    input = :(
        begin
            work() = 7
            work()
        end
    )
    # Woven names come from gensym, so only their order of appearance is compared.
    function normalized(value)
        seen = Dict{Symbol, Int}()
        rename(x) =
            if x isa Symbol && startswith(string(x), "##")
                Symbol("##", get!(seen, x, length(seen) + 1))
            elseif x isa Expr
                Expr(x.head, map(rename, x.args)...)
            else
                x
            end
        rename(value)
    end
    function results(scope, aspects, source)
        setupasp(aspects; scope, config, sym_prefix = :scoped)
        output = Any[]
        for (name, argument) in (
            (:scoped_entry_code, input),
            (:scoped_entry_src, source),
            (:scoped_entry_code_nr, input),
            (:scoped_entry_src_nr, source)
        )
            callable = latestfield(scope, name)
            for options in (NamedTuple(), (call_scope = :complete,))
                empty!(events)
                value = Base.invokelatest(callable, argument; options...)
                push!(output, (normalized(value), copy(events)))
            end
        end
        for name in (Symbol("@scoped_entry"), Symbol("@scoped_entry_nr"))
            empty!(events)
            value = Core.eval(scope, Expr(:macrocall, name, LineNumberNode(1, :x), input))
            push!(output, (normalized(value), copy(events)))
        end
        output
    end
    mktempdir() do directory
        source = joinpath(directory, "entry.jl")
        write(source, "work() = 7\nwork()\n")
        for aspects in (Aspect[], [Aspect(pc, advice)])
            expected = results(Module(gensym(:NativeScope)), aspects, source)
            @test results(bare(:BareScope), aspects, source) == expected
            @test count(((value, _),) -> value == 7, expected) == 5
        end
    end

    # Registering again in the same bare scope replaces the methods in place.
    scope = bare(:ReRegistration)
    setupasp(Aspect[]; scope, config)
    callable = latestfield(scope, :scoped_entry_code)
    empty!(events)
    @test Base.invokelatest(callable, input) == 7
    @test isempty(events)
    setupasp([Aspect(pc, advice)]; scope, config)
    @test latestfield(scope, :scoped_entry_code) === callable
    @test Base.invokelatest(callable, input) == 7
    @test events == [:before]

    # A name owned by another binding is rejected before anything is defined.
    generated = (
        :scoped_entry_code,
        :scoped_entry_src,
        :scoped_entry_code_nr,
        :scoped_entry_src_nr,
        Symbol("@scoped_entry"),
        Symbol("@scoped_entry_nr")
    )
    exporter(name) =
        Expr(:module, true, :Exporter, Expr(:block, :(export $name), :($name() = 1)))
    # Without binding partitions, a looked-up implicit binding cannot be shadowed.
    resolved_implicit_fixed = !isdefined(Base, :binding_kind)
    colliding(name) = (
        (:(const $name = 1),),
        (:($name = $identity),),
        (:(struct $name end),),
        (exporter(name), :(using .Exporter: $name)),
        (exporter(name), :(import .Exporter: $name)),
        (resolved_implicit_fixed ? ((exporter(name), :(using .Exporter), name),) : ())...
    )
    for scope_kind in (:native, :bare), name in generated, definitions in colliding(name)
        scope = scope_kind === :bare ? bare(:Collision) : Module(gensym(:Collision))
        foreach(definition -> Core.eval(scope, definition), definitions)
        before = Set(names(scope; all = true, imported = true))
        err = try
            setupasp(Aspect[]; scope, config)
            nothing
        catch caught
            caught
        end
        @test err isa ArgumentError
        @test Set(names(scope; all = true, imported = true)) == before
        @test all(
            other -> other === name || !Base.invokelatest(isdefined, scope, other),
            generated
        )
        @test !Base.invokelatest(
            isdefined,
            scope,
            AspectWeaver.Weaving.registered_weaver_slot
        )
    end

    # A name visible only through `using` is shadowed, as a definition in the scope
    # would shadow it, unless the binding is already fixed by an earlier lookup.
    for name in generated, used in (false, true)
        scope = Module(gensym(:Shadow))
        Core.eval(scope, exporter(name))
        Core.eval(scope, :(using .Exporter))
        used && Core.eval(scope, name)
        if used && resolved_implicit_fixed
            @test_throws ArgumentError setupasp(Aspect[]; scope, config)
            @test all(
                other -> other === name || !Base.invokelatest(isdefined, scope, other),
                generated
            )
        else
            setupasp(Aspect[]; scope, config)
            @test Base.invokelatest(Base.binding_module, scope, name) === scope
            @test Base.invokelatest(latestfield(scope, :scoped_entry_code), input) == 7
        end
        @test length(methods(latestfield(latestfield(scope, :Exporter), name))) == 1
    end
    for header in (:debug, :info), used in (false, true)
        scope = Module(gensym(:BaseShadow))
        macro_name = Symbol("@", header)
        used && Core.eval(scope, macro_name)
        shadow_config = AspConfig(toolsetname_header = header)
        if used && resolved_implicit_fixed
            @test_throws ArgumentError setupasp(Aspect[]; scope, config = shadow_config)
            @test !Base.invokelatest(isdefined, scope, Symbol(header, :_code))
            @test Base.invokelatest(Base.binding_module, scope, macro_name) !== scope
        else
            setupasp([Aspect(pc, advice)]; scope, config = shadow_config)
            @test Base.invokelatest(Base.binding_module, scope, macro_name) === scope
            empty!(events)
            macro_call = Expr(:macrocall, macro_name, LineNumberNode(1, :x), input)
            @test Core.eval(scope, macro_call) == 7
            @test events == [:before]
            @test parentmodule(latestfield(scope, macro_name)) === scope
        end
        @test parentmodule(getfield(Base, macro_name)) !== scope
    end

    # A function the scope already owns under a generated name still gains the entry.
    scope = bare(:OwnedFunction)
    Core.eval(scope, :(scoped_entry_code(value::$Int) = value))
    setupasp(Aspect[]; scope, config)
    callable = latestfield(scope, :scoped_entry_code)
    @test Base.invokelatest(callable, 3) == 3
    @test Base.invokelatest(callable, input) == 7
end

@testset "Re-registration during precompilation fails instead of losing the cache" begin
    mktempdir() do dir
        sep = Sys.iswindows() ? ';' : ':'
        depots = join([joinpath(dir, "depot"); DEPOT_PATH], sep)
        loads = join([joinpath(dir, "packages"), pkgdir(AspectWeaver), "@stdlib"], sep)
        function load(name, body)
            package = joinpath(dir, "packages", name)
            mkpath(joinpath(package, "src"))
            # Without a project file the package resolves AspectWeaver through the load path.
            write(
                joinpath(package, "src", "$name.jl"),
                "module $name\nusing AspectWeaver\n$body\nend\n"
            )
            probe = """
                using $name
                print("PRECOMPILED=", Base.isprecompiled(Base.PkgId("$name")), ' ', $name.value)
                """
            command = addenv(
                `$(Base.julia_cmd()) --startup-file=no --compiled-modules=yes -e $probe`,
                "JULIA_DEPOT_PATH" => depots,
                "JULIA_LOAD_PATH" => loads,
                "JULIA_PROJECT" => nothing,
                "JULIA_PKG_OFFLINE" => "true"
            )
            result = run_child(command)
            (child_succeeded(result), result.stdout * result.stderr)
        end
        # The generated methods own their registration, so a second registration
        # under the same names would replace them, which precompilation forbids.
        ok, log = load(
            "RepeatedRegistration",
            "setupasp(Aspect[]; scope=@__MODULE__)\nsetupasp(Aspect[]; scope=@__MODULE__)\nvalue = asp_code(:(1 + 1))"
        )
        @test !ok
        @test !occursin("PRECOMPILED=", log)
        @test occursin(
            "ArgumentError: setupasp cannot replace the generated method asp_code(::Expr) during precompilation",
            log
        )
        # Registrations under distinct names replace nothing and keep the cache.
        ok, log = load(
            "DistinctRegistration",
            "setupasp(Aspect[]; scope=@__MODULE__)\nsetupasp(Aspect[]; scope=@__MODULE__, config=AspConfig(toolsetname_header=:other))\nvalue = (asp_code(:(1 + 1)), other_code(:(2 + 2)))"
        )
        @test ok
        @test endswith(log, "PRECOMPILED=true (2, 4)")
        # The check reports the same refusal while precompiling, and changes nothing.
        ok, log = load(
            "CheckedRegistration",
            "setupasp(Aspect[]; scope=@__MODULE__)
checked = check_registration(@__MODULE__)
value = (checked.allowed, occursin(\"during precompilation\", something(checked.reason, \"\")), check_registration(@__MODULE__; toolsetname_header=:other).allowed, asp_code(:(1 + 1)))"
        )
        @test ok
        @test endswith(log, "PRECOMPILED=true (false, true, true, 2)")
        # An exact keyword method alone is replaced as well, and Julia would reject
        # that only after other generated methods were defined.
        keyword_only(submodule, name, type, header) = """
            module $submodule
            using AspectWeaver
            function $name end
            Core.kwcall(keywords::NamedTuple, ::typeof($name), arg::$type) = :legacy
            const checked = check_registration(@__MODULE__; toolsetname_header = :$header)
            end
            """
        cases = (
            (:Code, :asp_code, :Expr, :asp),
            (:Src, :asp_src, :AbstractString, :asp),
            (:CodeNr, :asp_code_nr, :Expr, :asp),
            (:SrcNr, :asp_src_nr, :AbstractString, :asp),
            (:Header, :custom_code, :Expr, :custom)
        )
        ok, log = load(
            "KeywordOnlyChecks",
            join((keyword_only(case...) for case in cases), "\n") *
            "\nvalue = map(m -> (m.checked.allowed, occursin(\"keyword method of\", something(m.checked.reason, \"\")) && occursin(\"during precompilation\", m.checked.reason)), ($(join(first.(cases), ", ")),))"
        )
        @test ok
        @test endswith(log, "PRECOMPILED=true " * repr(ntuple(_ -> (false, true), 5)))
        ok, log = load(
            "KeywordOnlyRegistration",
            keyword_only(:Inner, :asp_code, :Expr, :asp) *
            "\nsetupasp(Aspect[]; scope=Inner)\nvalue = 1"
        )
        @test !ok
        @test occursin(
            "ArgumentError: setupasp cannot replace the keyword method of asp_code(::Expr) during precompilation",
            log
        )
        @test !occursin("Method overwriting", log)
    end
end

@testset "An exact keyword method is replaced outside precompilation" begin
    scope = Module(gensym(:KeywordOnly))
    Core.eval(
        scope,
        quote
            function asp_code end
            Core.kwcall(keywords::NamedTuple, ::typeof(asp_code), ex::Expr) = :legacy
        end
    )
    @test check_registration(scope).allowed
    setupasp(Aspect[]; scope)
    @test Base.invokelatest(getfield(scope, :asp_code), :(1 + 1); call_scope = :fragment) ==
          2
end

@testset "check_registration reports generated names without registering" begin
    fresh() = Core.eval(@__MODULE__, :(module $(gensym(:CheckRegistration)) end))
    # Names, binding owners and method tables observed before and after a check.
    function state(scope)
        listed = Set(names(scope; all = true, imported = true))
        tables = Dict(
            name => length(
                Base.invokelatest(methods, Base.invokelatest(getfield, scope, name))
            ) for
            name in listed if Base.invokelatest(getfield, scope, name) isa Function
        )
        (listed, tables)
    end
    function checked(scope; kwargs...)
        before = state(scope)
        result = check_registration(scope; kwargs...)
        @test state(scope) == before
        result
    end
    functions = (:asp_code, :asp_src, :asp_code_nr, :asp_src_nr)
    macros = (Symbol("@asp"), Symbol("@asp_nr"))

    scope = fresh()
    result = checked(scope)
    @test result.functions == functions
    @test result.macros == macros
    @test isempty(result.existing)
    @test isempty(result.registered)
    @test isempty(result.conflicts)
    @test result.allowed
    @test result.reason === nothing
    @test !Base.invokelatest(isdefined, scope, :asp_code)

    setupasp(Aspect[]; scope)
    # The reads that show an absent binding find each registered one.
    @test Base.invokelatest(isdefined, scope, :asp_code)
    @test Base.invokelatest(isdefined, scope, Symbol("@asp"))
    result = checked(scope)
    @test Set(result.existing) == Set((functions..., macros...))
    @test Set(result.registered) == Set((functions..., macros...))
    @test isempty(result.conflicts)
    @test result.allowed
    @test result.reason === nothing
    @test Base.invokelatest(getfield(scope, :asp_code), :(1 + 1)) == 2

    # A distinct header names other bindings in the same module.
    result = checked(scope; toolsetname_header = :other)
    @test result.functions == (:other_code, :other_src, :other_code_nr, :other_src_nr)
    @test result.macros == (Symbol("@other"), Symbol("@other_nr"))
    @test isempty(result.existing)
    @test result.allowed
    result = checked(scope; config = AspConfig(toolsetname_header = :other))
    @test result.functions[1] === :other_code
    @test checked(
        scope;
        config = AspConfig(toolsetname_header = :other),
        toolsetname_header = :asp
    ).functions[1] === :asp_code

    # A user binding blocks setupasp; a user-owned function is replaced instead.
    scope = fresh()
    Core.eval(scope, :(asp_src = 1))
    Core.eval(scope, :(asp_code(x::Expr) = x))
    result = checked(scope)
    @test Set(result.existing) == Set((:asp_src, :asp_code))
    @test isempty(result.registered)
    @test result.conflicts == [:asp_src]
    @test !result.allowed
    @test result.reason == "generated API name asp_src conflicts with an existing binding"
    @test_throws ArgumentError(result.reason) setupasp(Aspect[]; scope)
    @test !Base.invokelatest(isdefined, scope, Symbol("@asp"))

    # An invalid configuration is reported as setupasp would reject it.
    result = checked(fresh(); config = AspConfig(preserve_module = true))
    @test !result.allowed
    @test occursin("preserve_module", result.reason)

    scope = fresh()
    Core.eval(scope, :(const $(AspectWeaver.Weaving.registered_weaver_slot) = 1))
    result = checked(scope)
    @test !result.allowed
    @test result.reason == "reserved AspectWeaver registration binding already exists"
end

@testset "Overlapping registration headers cannot replace an earlier tool" begin
    function registration_state(scope)
        listed = Set(names(scope; all = true, imported = true))
        tables = Dict(
            name => collect(
                Base.invokelatest(methods, Base.invokelatest(getfield, scope, name))
            ) for
            name in listed if Base.invokelatest(getfield, scope, name) isa Function
        )
        (listed, tables, inspect_aspects(scope).config.toolsetname_header)
    end
    for base in (:asp, :custom), reverse in (false, true), interleave in (false, true)
        longer = Symbol(base, :_nr)
        first, second = reverse ? (longer, base) : (base, longer)
        scope = Module(gensym(:HeaderOverlap))
        Core.eval(scope, :(const executions = Ref(0)))
        config(header) = AspConfig(toolsetname_header = header)
        setupasp(Aspect[]; scope, config = config(first))
        macro_name = Symbol("@", longer)
        program = Expr(:macrocall, macro_name, LineNumberNode(1), :(
            begin
                executions[] += 1
                7
            end
        ))
        initial = Core.eval(scope, deepcopy(program))
        @test reverse ? initial == 7 : initial isa Expr
        @test Core.eval(scope, :(executions[])) == (reverse ? 1 : 0)
        interleave && setupasp(Aspect[]; scope, config = config(:unrelated))
        before = registration_state(scope)
        checked = check_registration(scope; toolsetname_header = second)
        @test !checked.allowed
        @test macro_name in checked.registered
        @test isempty(checked.conflicts)
        @test occursin(string(macro_name), checked.reason)
        @test occursin(repr(first), checked.reason)
        @test occursin(repr(second), checked.reason)
        @test registration_state(scope) == before
        @test_throws ArgumentError(checked.reason) setupasp(
            Aspect[];
            scope,
            config = config(second)
        )
        @test registration_state(scope) == before
        @test all(name -> !Base.invokelatest(isdefined, scope, name), checked.functions)
        after = Core.eval(scope, deepcopy(program))
        @test reverse ? after == 7 : after isa Expr
        @test Core.eval(scope, :(executions[])) == (reverse ? 2 : 0)

        @test check_registration(scope; toolsetname_header = first).allowed
        setupasp(Aspect[]; scope, config = config(first))
        @test inspect_aspects(scope).config.toolsetname_header === first
        @test check_registration(scope; toolsetname_header = :another).allowed
        setupasp(Aspect[]; scope, config = config(:another))
        @test inspect_aspects(scope).config.toolsetname_header === :another
        other_scope = Module(gensym(:SeparateHeader))
        @test check_registration(other_scope; toolsetname_header = second).allowed
        setupasp(Aspect[]; scope = other_scope, config = config(second))
        @test inspect_aspects(other_scope).config.toolsetname_header === second
    end
end

@testset "Registration rejects methods that intercept supported inputs atomically" begin
    function registration_state(scope)
        listed = sort!(names(scope; all = true); by = string)
        tables = Dict(
            name => collect(
                Base.invokelatest(methods, Base.invokelatest(getfield, scope, name))
            ) for
            name in listed if Base.invokelatest(getfield, scope, name) isa Function
        )
        slot = AspectWeaver.Weaving.registered_weaver_slot
        owner =
            Base.invokelatest(isdefined, scope, slot) ?
            Base.invokelatest(getfield, scope, slot)[] : nothing
        (listed, tables, owner)
    end
    cases = (
        (:asp_src_nr, :(asp_src_nr(path::String) = :legacy)),
        (:asp_src, :(asp_src(path::SubString{String}) = :legacy)),
        (:asp_src_nr, :(asp_src_nr(path::Union{String, Int}) = :legacy)),
        (:asp_src_nr, :(asp_src_nr(paths::String...) = :legacy)),
        (Symbol("@asp"), :(macro asp(ex::Expr)
            ;QuoteNode(:legacy);
        end)),
        (Symbol("@asp_nr"), :(macro asp_nr(ex::Symbol)
            ;QuoteNode(:legacy);
        end)),
        (
            :asp_src_nr,
            quote
                asp_src_nr(path::AbstractString) = :legacy
                function Core.kwcall(
                    keywords::NamedTuple{(:legacy,)},
                    ::typeof(asp_src_nr),
                    path::AbstractString
                )
                    :legacy
                end
            end
        )
    )
    for registered in (false, true), (name, definition) in cases
        scope = Module(gensym(:DispatchConflict))
        registered && setupasp(Aspect[]; scope, sym_prefix = :original)
        Core.eval(scope, definition)
        before = registration_state(scope)
        checked = check_registration(scope)
        @test registration_state(scope) == before
        @test !checked.allowed
        @test checked.conflicts == [name]
        @test occursin(string(name), checked.reason)
        @test occursin("existing method", checked.reason)
        @test_throws ArgumentError(checked.reason) setupasp(Aspect[]; scope)
        @test registration_state(scope) == before
        @test (name in checked.registered) == (registered && definition !== cases[end][2])
    end

    scope = Module(gensym(:CoexistingMethods))
    Core.eval(scope, quote
        asp_src_nr(path::Any) = :fallback
        asp_src_nr(path::Int) = :integer
        asp_src_nr() = :no_argument
        macro asp(first, second)
            QuoteNode(:two_arguments)
        end
    end)
    @test check_registration(scope).allowed
    @test isempty(check_registration(scope).conflicts)
    setupasp(Aspect[]; scope)
    entry = Base.invokelatest(getfield, scope, :asp_src_nr)
    @test Base.invokelatest(entry, 1) === :integer
    @test Base.invokelatest(entry, [1]) === :fallback
    @test Base.invokelatest(entry) === :no_argument
    @test Core.eval(scope, :(@asp(1, 2))) === :two_arguments
    @test Core.eval(scope, :(@asp begin
        identity(7)
    end)) == 7
    mktempdir() do dir
        path = joinpath(dir, "input.jl")
        write(path, "identity(7)\n")
        @test Base.invokelatest(entry, path) isa Expr
        @test Base.invokelatest(entry, SubString(path)) isa Expr
    end
    @test check_registration(scope).allowed
    setupasp(Aspect[]; scope)
    @test check_registration(scope).allowed

    scope = Module(gensym(:ReplaceExact))
    Core.eval(scope, :(asp_src_nr(path::AbstractString) = :legacy))
    Core.eval(scope, :(macro asp(ex)
        ;QuoteNode(:legacy);
    end))
    @test check_registration(scope).allowed
    setupasp(Aspect[]; scope)
    @test Core.eval(scope, :(@asp begin
        2 + 3
    end)) == 5
    @test check_registration(scope).allowed
end
