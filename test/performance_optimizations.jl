"""Traversal fixtures also used by the frozen-baseline diagnostic oracle."""
function optimization_index_inputs()
    shared = Expr(:call, :shared, :x)
    tagged = Expr(
        :call,
        :tagged,
        AspectWeaver.Weaving.AttributeNode(:early),
        :x,
        AspectWeaver.Weaving.AttributeNode(:late)
    )
    Any[
        7,
        LineNumberNode(2, :outer),
        Expr(
            :block,
            LineNumberNode(10, :first),
            shared,
            LineNumberNode(20, :second),
            shared,
            tagged
        ),
        Expr(:block, Expr(:quote, :(hidden())), Expr(:inert, :(hidden())), :(visible())),
        Meta.parse("function named(x::T; k=default())::T where T; body(x); end"),
        Meta.parse("short(x)=body(x)"),
        Meta.parse("(x, y=default()) -> body(x,y)"),
        Meta.parse("function ((x,y), z=default()); body(x,y,z); end"),
        Meta.parse("map(xs) do (x,y); body(x,y); end"),
        Meta.parse("let x=first(); for y in source(); local z=body(x,y); end; end"),
        Meta.parse("[body(x) for x in source() if predicate(x)]"),
        Meta.parse("begin global x=first(); const y=second(); (x=third(),); end"),
        Meta.parse("module Inner; struct Box; value; Box(x)=new(body(x)); end; end"),
        Meta.parse("macro sample(x); body(x); end"),
        Expr(:macrocall, Symbol("@sample"), LineNumberNode(30, :macro_source), :(body(x))),
        Meta.parse(
            "try; branch() && body(); catch err; recover(err); finally; cleanup(); end"
        )
    ]
end

@testset "Emission preserves fresh expression trees and metadata positions" begin
    shared = Expr(:call, :identity, :x)
    marker = AspectWeaver.Weaving.AttributeNode(:tagged)
    inputs = Any[
        Expr(:block, shared, shared, Expr(:call, :f, marker, :x)),
        Expr(:function, marker, Expr(:call, :f, :x), Expr(:block, shared)),
        Expr(:(=), marker, Expr(:call, :f, :x), shared),
        Expr(:(->), marker, Expr(:tuple, :x), shared),
        Expr(:function),
        Expr(:(=), :x),
        Expr(:(->), marker)
    ]
    function check_fresh(original, emitted)
        @test isequal(original, emitted)
        original isa Expr || return
        @test original !== emitted
        @test original.args !== emitted.args
        for (a, b) in zip(original.args, emitted.args)
            check_fresh(a, b)
        end
    end
    for input in inputs
        saved = deepcopy(input)
        emitted = AspectWeaver.Weaving.emit(input, :fixed)
        @test isequal(input, saved)
        check_fresh(input, emitted)
    end
    emitted = AspectWeaver.Weaving.emit(inputs[1], :fixed)
    @test emitted.args[1] !== emitted.args[2]
    @test emitted.args[3].args[2] === marker
end

@testset "Index traversal preserves occurrence positions and source locations" begin
    inputs = optimization_index_inputs()
    for input in inputs
        original = deepcopy(input)
        index = AspectWeaver.Weaving.structure_index(input)
        @test isequal(input, original)
        @test length(index.locations) >= 1
    end
    index = AspectWeaver.Weaving.structure_index(inputs[3])
    @test first.(
        AspectWeaver.Weaving.selected_occurrences(index, "//call[@attr='early late']")
    ) == [(5,)]
    executable = AspectWeaver.Weaving.executable_child_indices
    @test executable(inputs[3].args[5]) == 1:2
    for head in (:quote, :inert)
        @test isempty(executable(Expr(head, :(hidden()))))
    end
    @test executable(Expr(:function, Expr(:call, :f, :x), :x)) == 2:2
    @test executable(Expr(:(=), Expr(:call, :f, :x), :x)) == 2:2
    @test executable(Expr(:macrocall, Symbol("@f"), LineNumberNode(1), :x)) == 3:3
    @test isempty(
        AspectWeaver.Weaving.selected_occurrences(
            AspectWeaver.Weaving.structure_index(inputs[4]),
            "//call[@name='hidden']"
        )
    )
    @test length(
        AspectWeaver.Weaving.selected_occurrences(
            AspectWeaver.Weaving.structure_index(inputs[4]),
            "//call[@name='visible']"
        )
    ) == 1
    for input in inputs[5:9]
        index = AspectWeaver.Weaving.structure_index(input)
        @test isempty(
            AspectWeaver.Weaving.selected_occurrences(index, "//call[@name='default']")
        )
        @test length(
            AspectWeaver.Weaving.selected_occurrences(index, "//call[@name='body']")
        ) == 1
    end
end

@testset "Empty execution keyword metadata is one shared read-only dictionary" begin
    shared = AspectWeaver.Weaving.SHARED_EMPTY_EXECUTION_KARGS
    for fail in (false, true)
        fixture = (
            init = quote
                events = Any[]
                writes = Any[]
                input = [7]
                problem = ErrorException("execution")
            end,
            body = quote
                function work(x, depth)
                    depth > 0 && work(x, depth-1)
                    $(fail) && throw(problem)
                    x[1]
                end
                work(input, 1)
            end,
            observe = :((copy(events), copy(writes)))
        )
        before = @AdviceBeforeWithArgs(
            :mutable,
            jp -> :(info -> begin
                push!(events, (:before, info))
                push!(writes, try
                    info.kargs[:added] = "mutable"
                    nothing
                catch err
                    err
                end)
                info.args[2] = 100
            end)
        )
        throwing = @AdviceAfterThrowingWithArgs(
            :mutable,
            jp -> :((err, info) -> begin
                err === problem || error("exception identity")
                push!(events, (:throwing, info))
            end)
        )
        after =
            @AdviceAfterWithArgs(:mutable, jp -> :(info -> push!(events, (:after, info))))
        result = run_fixture(
            fixture;
            transform = ex -> public_weave(
                ex,
                [Aspect(@PointcutExecutionFunction(:work), before & throwing & after)]
            )
        )
        @test result.input_unchanged
        @test result.exception === (fail ? Core.eval(result.scope, :problem) : nothing)
        fail || @test result.value == 7
        events, writes = result.observation
        @test first.(events) == (
            fail ? [:before, :before, :throwing, :after, :throwing, :after] :
            [:before, :before, :after, :after]
        )
        for (_, info) in events
            @test info.kargs === shared
            @test isempty(info.kargs)
            @test info.args isa Vector
            @test info.args[1] === Core.eval(result.scope, :input)
        end
        # Writing to the shared dictionary fails instead of reaching later calls.
        @test all(w -> w isa MethodError, writes)
        @test events[1][2].args !== events[2][2].args
        @test events[1][2].args[2] == 100
    end
    @test isempty(shared)
end

@testset "Call argument metadata matches collect without Tuple boxing" begin
    mutable struct Holder
        value::Int
    end
    args_of = AspectWeaver.Weaving.mutable_call_args
    for args in (
        (),
        (1,),
        (Holder(1), UInt64(3), 1),
        (1, 2.0),
        (1, nothing),
        ("a", :b, 1.5, missing),
        Tuple(1:16),
        Tuple(Any[i for i = 1:17]),
        (Holder(1), Tuple(1:20)...)
    )
        expected = collect(args)
        values = args_of(args)
        @test typeof(values) === typeof(expected)
        @test isequal(values, expected)
        @test all(i -> values[i] === args[i], eachindex(args))
        @test args_of(args) !== values
    end
    heterogeneous = (Holder(1), UInt64(3), 1)
    args_of(heterogeneous)
    @test @allocations(args_of(heterogeneous)) < @allocations(collect(heterogeneous))
end

@testset "Empty call keyword metadata is a shared read-only dictionary" begin
    keywords(; kwargs...) = kwargs
    D = typeof(Dict(keywords()))
    @test D === typeof(Dict(keywords(; (;)...)))
    # Calls without keywords share one empty ImmutableDict with Dict(kwargs)'s types.
    empty_type = Base.ImmutableDict{keytype(D), valtype(D)}
    @test typeof(AspectWeaver.Weaving.mutable_call_kargs(keywords())) === empty_type
    @test typeof(AspectWeaver.Weaving.mutable_call_kargs(keywords(; a = 1))) ===
          typeof(Dict(keywords(; a = 1)))
    for (call, expected) in (
        (:(target(input)), empty_type),
        (:(target(input; empty...)), empty_type),
        (:(target(input; a = 1)), typeof(Dict(keywords(; a = 1))))
    )
        for fail in (false, true)
            fixture = (
                init = quote
                    events = Any[]
                    input = [7]
                    empty = (;)
                    problem = ErrorException("call")
                    target(x; kwargs...) = ($(fail) && throw(problem); x[1])
                end,
                body = Expr(:block, call),
                observe = :(copy(events))
            )
            before = @AdviceBeforeWithArgs(
                :mutable,
                jp -> :((refs, info) -> push!(events, (:before, info)))
            )
            throwing = @AdviceAfterThrowingWithArgs(
                :mutable,
                jp -> :((err, refs, info) -> push!(events, (:throwing, info)))
            )
            after = @AdviceAfterWithArgs(
                :mutable,
                jp -> :((refs, info) -> push!(events, (:after, info)))
            )
            result = run_fixture(
                fixture;
                transform = ex -> public_weave(
                    ex,
                    [
                        Aspect(@PointcutCallFunction(:target), before & throwing & after),
                        Aspect(@PointcutCallFunction(:target), before)
                    ];
                    call_scope = :complete
                )
            )
            @test result.exception === (fail ? Core.eval(result.scope, :problem) : nothing)
            events = result.observation
            @test first.(events) == (
                fail ? [:before, :before, :throwing, :after] : [:before, :before, :after]
            )
            for (_, info) in events
                @test typeof(info.kargs) === expected
                @test info.args[1] === Core.eval(result.scope, :input)
            end
            @test (events[1][2].kargs === events[2][2].kargs) == (expected === empty_type)
            @test events[1][2].args !== events[2][2].args
            fail && @test events[3][2].kargs === events[4][2].kargs
        end
    end
end

@testset "Advice accumulation keeps every slot and captured reference" begin
    aj = AspectWeaver.Weaving
    calls = Ref(0)
    generator = jp -> (calls[] += 1; :(() -> nothing))
    ordinary = aj.AdviceNoArg(generator)
    replacement = aj.AdviceRewrite(generator)
    slots = (:before, :around, :after_returning, :after_throwing, :after)
    pc = @PointcutExecutionFunction(:work)
    other_pc = @PointcutExecutionFunction(:other)
    first_param = aj.JoinPointParamDefault(:(work()))
    next_param = aj.JoinPointParamDefault(:(other()))
    # Slots are independent; these masks put each slot present and absent on each side.
    masks = (0, 10, 21, 31)
    for initial_mask in masks, append_mask in masks
        make(mask) = aj.Advices(;
            NamedTuple{slots}(
                ntuple(5) do i
                    iszero(mask & (1 << (i - 1))) ? nothing : i == 2 ? replacement : ordinary
                end
            )...
        )
        initial = make(initial_mask)
        appended = make(append_mask)
        info = aj.AdviceInfoSet(initial, pc, first_param)
        groups = map(slot -> getfield(info, slot), slots)
        debug = info.debuginfo_pointcuts
        for _ = 1:2
            @test aj.appendadviceinfo!(info, appended, other_pc, next_param) === info
        end
        @test info.debuginfo_pointcuts === debug
        @test info.debuginfo_pointcuts == [pc, other_pc, other_pc]
        for (i, slot) in enumerate(slots)
            group = getfield(info, slot)
            # An empty kind shares one never-mutated vector until its first addition.
            @test group === groups[i] || groups[i] === aj.NO_ADVICE_INFOS
            @test isempty(aj.NO_ADVICE_INFOS)
            expected = Any[]
            isnothing(getfield(initial, slot)) ||
                push!(expected, (getfield(initial, slot), pc, first_param))
            if !isnothing(getfield(appended, slot))
                for _ = 1:2
                    push!(expected, (getfield(appended, slot), other_pc, next_param))
                end
            end
            @test length(group) == length(expected)
            for (entry, (advice, pointcut, param)) in zip(group, expected)
                @test entry.advice === advice
                @test entry.pointcut === pointcut
                @test entry.param === param
            end
        end
    end
    @test calls[] == 0
end

@testset "Composite and scoped selection match the set-based selection" begin
    aj = AspectWeaver.Weaving
    input = quote
        function outer(x)
            f(1)
            g(2)
            function inner(y)
                f(3)
                h(4)
            end
        end
        f(5)
        g(f(6))
        x |> f
    end
    index = aj.structure_index(input)
    queries = Dict{Any, Vector{aj.EzXML.Node}}()
    ids(nodes) = [node["_ajid"] for node in nodes]
    reference(pc::aj.Pointcut) = aj.selected_nodes!(index, pc, queries)
    function reference(pc::aj.CompositePointcut)
        left, right = reference(pc.left), reference(pc.right)
        l, r = Set(ids(left)), Set(ids(right))
        keep = pc isa aj.UnionPointcut ? union(l, r) : intersect(l, r)
        nodes = Dict(node["_ajid"] => node for node in Iterators.flatten((left, right)))
        [nodes[id] for id in sort!(collect(keep); by = id -> parse(Int, id))]
    end
    f, g, h =
        (@PointcutCallFunction(:f), @PointcutCallFunction(:g), @PointcutCallFunction(:h))
    any_call = @PointcutXPath("//call")
    for pc in (f | g, g | f, f & any_call, (f | g) & (g | h), f | g | h, f & g, f | f)
        @test ids(aj.selected_nodes!(index, pc, Dict{Any, Vector{aj.EzXML.Node}}())) ==
              ids(reference(pc))
    end
    for scope in (@PointcutExecutionFunction(:outer), @PointcutExecutionFunction(:inner))
        selected =
            aj.selected_nodes!(index, f & Within(scope), Dict{Any, Vector{aj.EzXML.Node}}())
        scopes = Set(ids(aj.selected_nodes!(index, scope, queries)))
        expected = filter(aj.selected_nodes!(index, f, queries)) do node
            any(a -> a["_ajid"] in scopes, aj.EzXML.findall("ancestor::*[@_ajid]", node))
        end
        @test ids(selected) == ids(expected)
    end
end

@testset "Preview change detection matches line-stripped copies" begin
    stripped(ex) = AspectWeaver.Tools.copy_for_display(ex)
    same(a, b) = AspectWeaver.Tools.isequal_without_lines(a, b)
    function reference(x, y)
        if x isa Expr && y isa Expr
            x.head === y.head && length(x.args) == length(y.args) || return false
            return all(reference.(x.args, y.args))
        end
        x isa QuoteNode && y isa QuoteNode && return reference(x.value, y.value)
        typeof(x) === typeof(y) && isequal(x, y)
    end
    line = LineNumberNode(1, :file)
    pairs = [
        (quote
            x = 1
        end, Expr(:block, :(x = 1))),
        (Expr(:toplevel, line, :(f(x))), Expr(:toplevel, :(f(x)))),
        (Expr(:call, :f, line), Expr(:call, :f)),
        (Expr(:toplevel, Expr(:call, :f, line)), Expr(:toplevel, Expr(:call, :f))),
        (Expr(:block, Expr(:line, 1), :x), Expr(:block, :x)),
        (Expr(:toplevel, Expr(:line, 1), :x), Expr(:toplevel, :x)),
        (Expr(:quote, line, :x), Expr(:quote, :x)),
        (
            Expr(:block, QuoteNode(Expr(:block, line, :x))),
            Expr(:block, QuoteNode(Expr(:block, :x)))
        ),
        (Expr(:block, :x, :y), Expr(:block, :x)),
        (Expr(:block, [1, 2]), Expr(:block, [1, 2])),
        (Expr(:block, Dict(:a => [1])), Expr(:block, Dict(:a => [1]))),
        (Expr(:call, :f, "text"), Expr(:call, :f, "text")),
        (Expr(:call, :f, 1), Expr(:call, :f, 1.0)),
        (Expr(:call, :f, 0.0), Expr(:call, :f, -0.0)),
        (Expr(:call, :f, [1, 2]), Expr(:call, :f, [1.0, 2.0])),
        (Expr(:call, :f, QuoteNode([1])), Expr(:call, :f, QuoteNode([1]))),
        (Expr(:call, :f, QuoteNode(1)), Expr(:call, :f, QuoteNode(1.0))),
        (Expr(:block, :x), Expr(:toplevel, :x)),
        (:(function f(x)
            x
        end), :(function f(x)
            x
        end))
    ]
    for (a, b) in pairs
        @test same(a, b) == reference(stripped(a), stripped(b))
        @test same(b, a) == reference(stripped(b), stripped(a))
    end
end

@testset "Unparsed outer constructors mark only same-scope struct targets" begin
    make(name) = Introduction(@PointcutStruct(name), _ -> :($name() = $name(1)))
    boxed = quote
        struct Box
            value::Int
        end
        Box((x,)) = Box(x)
    end
    @test_throws ArgumentError weave(boxed; introductions = [make(:Box)])
    other = quote
        struct Box
            value::Int
        end
        Other((x,)) = x
        module Inner
        Box((x,)) = x
        end
    end
    output = weave(other; introductions = [make(:Box)])
    @test Core.eval(
        Module(gensym(:OuterConstructor)),
        Expr(:block, output, :(Box().value))
    ) == 1
end

@testset "Selection-time execution checks accept destructured argument forms" begin
    pattern = Expr(:tuple, Expr(:parameters, :x, :y))
    advice = @AdviceBeforeWithArgs(jp -> :(info -> nothing))
    for arg in (pattern, Expr(:tuple, :z, pattern))
        ex = Expr(:block, Expr(:function, Expr(:call, :work, arg), Expr(:block, 1)))
        diagnostics = WeaveDiagnostic[]
        output = weave(
            ex,
            [Aspect(@PointcutExecutionFunction(:work), advice)];
            strict = false,
            diagnostics
        )
        @test !any(d -> d.kind == :unsupported, diagnostics)
        @test output != weave(ex)
    end
    # Supported names still pass selection and reach emit.
    valid = :(work((a, b), _, ::Int; k = 1) = a + b + k)
    woven = weave(valid, [Aspect(@PointcutExecutionFunction(:work), advice)])
    @test woven != weave(valid)
end

@testset "Context preview with introductions matches a direct preview" begin
    intro = Introduction(@PointcutStruct(:Widget), t -> :(describe(x::$(t.name)) = 1))
    advice = Aspect(@PointcutCallFunction(:identity), @AdviceBefore(jp -> :(() -> nothing)))
    input = quote
        struct Widget
            value::Int
        end
        identity(Widget(1))
    end
    context = AspectWeaver.Tools.prepare_inspection_context(input)
    contextual = preview_weave(context, [advice]; introductions = [intro], sym_prefix = :p)
    direct = preview_weave(input, [advice]; introductions = [intro], sym_prefix = :p)
    @test contextual.after == direct.after
    @test contextual.changed && direct.changed
    @test getfield(context, :_input) ==
          getfield(AspectWeaver.Tools.prepare_inspection_context(input), :_input)
end

@testset "Precompile workload never requires an unproven call timing" begin
    aj = AspectWeaver.Weaving
    @test aj.precompile_workload() === nothing
    # Simulate a runtime without a timing proof: loading must still succeed.
    supported = aj.call_timing_supported()
    try
        @eval aj call_timing_supported() = false
        @test Base.invokelatest(aj.precompile_workload) === nothing
        @test_throws ArgumentError Base.invokelatest(
            weave,
            :(f(x) = x; g(y) = f(y)),
            [
                Aspect(
                    @PointcutCallFunction(:f),
                    @AdviceBeforeWithArgs(jp -> :((r, i) -> nothing))
                )
            ];
            call_scope = :complete
        )
    finally
        @eval aj call_timing_supported() = !isnothing(call_timing_profile())
    end
    @test aj.call_timing_supported() == supported
end

@testset "Framed execution retains interleaved metadata slots" begin
    w = AspectWeaver.Weaving
    marker = AspectWeaver.Weaving.AttributeNode
    signature = Expr(:(::), Expr(:call, :target, :x), :Int)
    definition = Expr(
        :function,
        marker(:leading),
        signature,
        marker(:middle),
        Expr(:block, :x),
        marker(:trailing)
    )
    body = Expr(:block, definition, :(target(UInt64(2))))
    original = deepcopy(body)
    for layout in (:typed, :mutable)
        advice = AspectWeaver.Advices(
            before = AspectWeaver.Weaving.AdviceWithArgs(
                jp -> :(info -> push!(events, (:before, info.args[1]))),
                layout
            ),
            after_returning = AspectWeaver.Weaving.AdviceWithArgs(
                jp -> :((value, info) -> push!(events, (:after, value, info.args[1]))),
                layout
            )
        )
        result = run_fixture(
            (init = :(events = Any[]), body, observe = :(copy(events)));
            transform = ex ->
                public_weave(ex, [Aspect(@PointcutExecutionFunction(:target), advice)])
        )
        @test result.exception === nothing
        @test result.value === 2
        @test result.observation == [(:before, UInt64(2)), (:after, 2, UInt64(2))]
        @test result.observation[2][2] === 2
        @test body == original
    end
end

# Compared in a function: this loop at top level aborts Julia 1.10's code generator.
function position_key_matches(position)
    key = AspectWeaver.Weaving.PositionKey(position)
    hash(key) == hash(position) &&
        isequal(AspectWeaver.Weaving.PositionKey(Tuple(collect(position))), key)
end

# Compared in a function for the same reason as above.
function position_key_seeded_hashes_match()
    positions = ((), (4, 1, 2), Tuple(1:40))
    seeds = (zero(UInt), hash(()), hash(10), 0x77cfa1eef01bca90 % UInt)
    all(
        hash(AspectWeaver.Weaving.PositionKey(position), seed) == hash(position, seed) for
        position in positions for seed in seeds
    )
end

@testset "Position key hashing matches the tuple's for any seed" begin
    @test position_key_seeded_hashes_match()
end

@testset "Position tables accept tuples with tuple hashing" begin
    W = AspectWeaver.Weaving
    for position in ((), (1,), (2, 3), (4, 1, 2, 7))
        @test position_key_matches(position)
    end
    @test !isequal(W.PositionKey((1, 2)), W.PositionKey((1, 2, 3)))
    @test !isequal(W.PositionKey((1, 2)), W.PositionKey((2, 1)))
    table = W.PositionTable{String}()
    table[(1, 2)] = "a"
    table[(3, 4)] = "b"
    @test table[W.PositionKey((1, 2))] == "a"
    @test table[(3, 4)] == "b"
    @test get(table, (9,), "none") == "none"
    @test get(table, :not_a_position, "none") == "none"
    @test_throws KeyError table[(9,)]
    @test haskey(table, (1, 2)) && !haskey(table, (1,))
    @test table == Dict((1, 2) => "a", (3, 4) => "b")
    delete!(table, (1, 2))
    @test collect(table) == [(3, 4) => "b"]
    set = W.PositionSet()
    push!(set, (1, 2))
    push!(set, (5,))
    @test (1, 2) in set && (5,) in set && !((2,) in set) && !(:x in set)
    @test set == Set([(1, 2), (5,)])
end

@testset "Syntax deep copies keep deepcopy aliasing" begin
    W = AspectWeaver.Weaving
    shared = Expr(:call, :f, Ref(1))
    leaf = Ref(2)
    shared_args = Any[:g, 1]
    input = Expr(
        :block,
        shared,
        shared,
        QuoteNode(shared),
        [shared, leaf],
        leaf,
        Expr(:call),
        LineNumberNode(3, :file),
        "text"
    )
    push!(input.args, Expr(:tuple))
    input.args[6].args = input.args[end].args = shared_args
    copied = W.ast_deepcopy(input)
    @test copied.args[1] === copied.args[2] !== input.args[1]
    @test copied.args[3].value === copied.args[1]
    @test copied.args[4][1] === copied.args[1]
    @test copied.args[4][2] === copied.args[5] !== leaf
    @test copied.args[1].args[2] !== shared.args[2]
    @test copied.args[1].args[2][] == 1
    @test copied.args[6].args === copied.args[9].args !== shared_args
    @test copied.args[7] === input.args[7] && copied.args[8] == "text"
    @test copied.args[1].head === :call && copied.args[6].args == Any[:g, 1]
    @test W.ast_deepcopy(:symbol) === :symbol
end

@testset "AST copy helpers keep their contracts" begin
    W = AspectWeaver.Weaving
    input = Expr(:block, LineNumberNode(1, :file), :(f(g(1), $(Expr(:aj, :x)))))
    for copy_ast in (W.copy_input, W.copy_for_result)
        copied = copy_ast(input)
        @test copied == input && copied !== input
        @test copied.args[2].args[3] !== input.args[2].args[3]
    end
    @test W.count_joinpoints(Expr(:block, Expr(:aj, Expr(:aj, 1)), :x)) == 2
    @test W.count_joinpoints(:x) == 0
    held = Expr(:block, LineNumberNode(1, :file), Expr(:call, :f, QuoteNode(Base)))
    shown = AspectWeaver.Tools.copy_for_display(held)
    @test shown.args == Any[held.args[2]] && shown.args[1] !== held.args[2]
    @test shown.args[1].args[2].value === Base && length(held.args) == 2
    @test AspectWeaver.Tools.copy_for_display(held, true) == held
end

@testset "Occurrences are stored by their number" begin
    W = AspectWeaver.Weaving
    node = W.IgnoreNode()
    # Arena node k + 1 is position (1, …, k).
    arena = W.PositionArena()
    stored = W.OccurrenceTable(arena)
    for k = 1:40
        W.set_occurrence!(stored, k, W.arena_child!(arena, k, k), node)
    end
    @test length(stored) == 40
    @test stored["3"] == ((1, 2, 3), node)
    @test get(stored, "40", nothing) == (Tuple(1:40), node)
    # Only canonical ids match, as Dict keys would.
    for missing in ("0", "41", "03", "+3", "x", "")
        @test !haskey(stored, missing)
        @test get(stored, missing, nothing) === nothing
    end
    @test_throws KeyError stored["41"]
    @test collect(keys(stored)) == string.(1:40)
    @test_throws TypeError W.set_occurrence!(stored, 41, 2, (1, 2))
    @test length(stored) == 40
end

@testset "Anonymous advice functions are marked for inlining" begin
    W = AspectWeaver.Weaving
    arrow = :((refs, info) -> capture(info))
    marked = W.inline_advice(arrow)
    @test marked.head === :-> && marked.args[1] == arrow.args[1]
    @test marked.args[2].args[1] == Expr(:meta, :inline)
    @test arrow.args[2].args[1] != Expr(:meta, :inline)
    anonymous = :(function (info)
        capture(info)
    end)
    @test W.inline_advice(anonymous).args[2].args[1] == Expr(:meta, :inline)
    named = :(function f(info)
        capture(info)
    end)
    @test W.inline_advice(named) === named
    @test W.inline_advice(:handler) === :handler
end

@testset "Index locations read like a tuple-keyed Dict" begin
    input = Expr(
        :block,
        LineNumberNode(10, :first),
        Expr(:call, :f, Expr(:call, :g, :x)),
        LineNumberNode(20, :second),
        Expr(:(=), :y, Expr(:ref, :a, 1))
    )
    locations = AspectWeaver.Weaving.structure_index(input).locations
    @test length(locations) == length(collect(locations))
    @test locations[(2,)] == ("first", 10)
    @test locations[(2, 2)] == ("first", 10)
    @test locations[(4,)] == ("second", 20)
    @test get(locations, (9, 9), :missing) === :missing
    @test get(locations, :not_a_position, :missing) === :missing
    @test_throws KeyError locations[(4, 9)]
    @test all(locations[k] == v for (k, v) in locations)
    @test issorted(collect(keys(locations)))
end

@testset "XML attributes keep their values literally" begin
    aj = AspectWeaver.Weaving
    X = aj.EzXML
    for (name, value) in (
        ("name", "push!"),
        ("ref", "[1].x"),
        ("name", "&"),
        ("name", "a&amp;b"),
        ("argc", "")
    )
        node = aj.xml_attribute!(X.ElementNode("call"), name, value)
        @test node[name] == value
    end
    twice = aj.xml_attribute!(
        aj.xml_attribute!(X.ElementNode("call"), "name", "a"),
        "name",
        "b"
    )
    @test twice["name"] == "b"
    @test length(collect(X.attributes(twice))) == 1
    # A call named `&` is indexed with its name and can be selected by it.
    index = AspectWeaver.Weaving.structure_index(:(a & b))
    @test length(AspectWeaver.Weaving.selected_occurrences(index, "//call[@name='&']")) == 1
end

@testset "One preprocessing pass matches include, squash and macro passes" begin
    aj = AspectWeaver.Weaving
    source = quote
        begin
            $(Expr(:toplevel, :(a = 1), Expr(:toplevel, :b)))
            @attr t begin
                x
            end
            @attr u $(Expr(:toplevel, :(c = 2)))
            y = $(QuoteNode(:(z + 1)))
            quote
                begin
                    $(Expr(:toplevel, :(d = 3)))
                    @attr v w
                end
            end
        end
    end
    passes(ex) = reference_expand_attributes(
        aj.squash_toplevel_inside_block(
            aj.static_solve_include(ex, pwd(); stackdict = IdDict{Any, Any}())
        )
    )
    fused(ex) =
        aj.prepare_source(ex, pwd(), aj.aj_macros_to_expand; stackdict = IdDict{Any, Any}())
    @test fused(source) == passes(source)
    @test sprint(dump, fused(source)) == sprint(dump, passes(source))
end

@testset "Narrowed element types are computed without building a vector" begin
    W = AspectWeaver.Weaving
    for v in Any[
        Any[1, 2],
        Any[1, 2.0],
        Any[:a, "b"],
        Any[1, nothing],
        Any[Int[1], Any[2]],
        Any[(1, Int[]), (2, Any[])]
    ]
        narrowed = W.narrowed_vector(v)
        @test W.narrowed_eltype(v) === eltype(narrowed)
        # `narrowed_vector` returns its input when nothing narrows; `native_copies`
        # always returns a new vector.
        @test (narrowed === v) == (eltype(narrowed) === Any)
        copies = W.native_copies(v)
        @test copies !== v && typeof(copies) === typeof(narrowed) && copies == v
    end
    targets = Expr(:tuple, (Symbol("x", i) for i = 1:16)...)
    parts = W.parse_ref(targets)
    @test parts isa Vector{Tuple{Symbol, Vector{W.TupleReferer}}}
    @test first.(parts) == [Symbol("x", i) for i = 1:16]
    @test isempty(W.parse_ref(Expr(:tuple)))
end

@testset "Deeper composites compile no new selection methods" begin
    W = AspectWeaver.Weaving
    tree(n) = foldl(|, [PC(:call_function; pattern = Symbol("d", i)) for i = 1:n])
    source = :(d1(d2()); d3())
    xml = W.structure_index(source)
    plan = W.WalkPlan()
    W.plan_pointcut!(plan, tree(3))
    walk = W.structure_index(source; plan)
    context = prepare_inspection_context(source)
    select(pc) = (
        W.select_occurrences!(xml, pc, Dict{Any, Vector{W.EzXML.Node}}()),
        W.select_occurrences!(walk, pc, Dict{Any, Vector{Int}}()),
        select_joinpoints(context, pc),
        select_joinpoints(source, pc)
    )
    functions = (
        W.selection_key,
        W.selected_nodes!,
        W.selected_ids!,
        W.select_occurrences!,
        W.sorted_selected_nodes!,
        W.ordered_merge_operands!,
        W.merge_selected_nodes,
        W.merged_ids,
        W.cached_selection!,
        W.reads_zero_index,
        W.selects_operations,
        W.selects_default_arguments,
        AspectWeaver.Tools.build_selection_result,
        AspectWeaver.Tools.context_index,
        select_joinpoints,
        hash,
        isequal
    )
    specializations() =
        [mi for f in functions for m in methods(f) for mi in Base.specializations(m)]
    # Two depths compile what selection needs for every depth.
    foreach(n -> select(tree(n)), (5, 6))
    compiled = specializations()
    results = [select(tree(n)) for n = 7:30]
    # A key compared with another type in a hash slot may compile one comparison.
    added = setdiff(specializations(), compiled)
    @test all(mi -> mi.def.name === :isequal, added)
    # Operands are held by reference: a tree of any depth has one type.
    @test typeof(tree(7)) === typeof(tree(30)) === UnionPointcut
    @test [W.occurrence_id.(first(r)) for r in results] == fill([1, 2, 3], 24)
    @test all(r -> length(r[3].occurrences) == 3, results)
    # A key is hashed without visiting its operands. The function barrier measures a
    # compiled call on every Julia version, as `@allocated` does from Julia 1.11.
    key = W.selection_key(tree(30))
    hashed(k) = @allocated hash(k)
    hashed(key)
    @test hashed(key) == 0
    @test hash(key) == hash(W.selection_key(tree(30)))
end

@testset "Guard plans and explanations build each subtree key once" begin
    W = AspectWeaver.Weaving
    T = AspectWeaver.Tools
    ready = RuntimeIf(:ready)
    leaf(i) = PC(:call_function; pattern = Symbol("e", i))
    # Every union is the base of a filtered Pointcut, so each filtered node reads the
    # selection of the whole tree below it.
    tree(n) = foldl((a, i) -> (a | leaf(i)) & ready, 2:n; init = leaf(1) & ready)
    scope = PC(:execution_function; pattern = :outer)
    source = :(e1(); e2(); e3(e4()))
    xml = W.structure_index(source)
    selections(node::W.GuardLeaf) = [node.selection]
    selections(node::W.GuardFiltered) = [node.selection; selections(node.base)]
    selections(node::W.GuardExcept) = [node.exclude; selections(node.base)]
    selections(node::W.GuardChain) = reduce(vcat, map(selections, node.terms))
    shapes = [
        tree(6),
        Except(tree(4), leaf(2) | leaf(3)),
        ((tree(3) & leaf(1)) | leaf(4)) & RuntimeArgs(:Int),
        (tree(3) & Within(scope | leaf(9))) | (leaf(2) & ready),
        Except(tree(3) | leaf(5), Except(leaf(1) | leaf(2), leaf(2)))
    ]
    for pc in shapes
        queries = Dict{Any, Vector{W.EzXML.Node}}()
        plan = W.GuardPlan(xml, pc, queries)
        foreach(id -> W.dynamic_guard(plan, id), 1:4)
        # Every key read is the selection key of its own Pointcut.
        for s in selections(plan.root)
            isnothing(s.key) && continue
            @test isequal(s.key, W.selection_key(s.pointcut))
            @test hash(s.key) == hash(W.selection_key(s.pointcut))
        end
    end
    # A filtered node passes its base's parts of its key to the selections below it.
    pc = tree(6)
    queries = Dict{Any, Vector{W.EzXML.Node}}()
    nodes = W.select_occurrences!(xml, pc, queries)
    plan = W.GuardPlan(xml, pc, queries)
    @test [W.guard_state(plan, W.occurrence_id(n)) for n in nodes] == fill(W.GuardRuntime, 4)
    node = plan.root
    for _ = 1:5
        below = first(node.base.terms)
        @test below.selection.key === node.selection.key[2].left
        node = below
    end
    @test node.base isa W.GuardLeaf
    @test W.guarded_occurrences(xml, pc, nodes, queries) == map(W.occurrence_id, nodes)
    # Explanations of every depth share one plan type and compile no new methods.
    context = prepare_inspection_context(source)
    explain(pc) = (
        explain_selection(context, pc),
        W.guarded_occurrences(
            xml,
            pc,
            W.select_occurrences!(xml, pc, Dict{Any, Any}()),
            Dict{Any, Any}()
        )
    )
    functions = (
        T.explain_plan,
        T.explain_parts,
        T.explain_ids,
        T.explain_occurrence,
        T.explain_node,
        W.guard_key!,
        W.guard_keys!,
        W.chain_keys!,
        W.guard_node,
        W.dynamic_guard,
        W.guard_state,
        W.selected_occurrence
    )
    specializations() =
        [mi for f in functions for m in methods(f) for mi in Base.specializations(m)]
    foreach(n -> explain(tree(n)), (5, 6))
    compiled = specializations()
    results = [explain(tree(n)) for n = 7:20]
    @test isempty(setdiff(specializations(), compiled))
    @test typeof(T.explain_plan(xml, tree(7), Dict{Any, Any}())) ===
          typeof(T.explain_plan(xml, tree(20), Dict{Any, Any}())) ===
          T.ExplainPlan
    @test [r[1].selected_count for r in results] == fill(4, 14)
    @test [last(r) for r in results] == fill([1, 2, 3, 4], 14)
end

@testset "Nested tuple references keep their types and independent paths" begin
    W = AspectWeaver.Weaving
    nested = foldl((value, _) -> Expr(:tuple, value), 1:128; init = :x)
    parts = W.parse_ref(nested)
    @test parts isa Vector{Tuple{Symbol, Vector{W.TupleReferer}}}
    @test only(parts)[1] == :x
    @test getfield.(only(parts)[2], :nth) == ones(Int, 128)
    @test W.referers_to_str(only(parts)[2]) == repeat("(", 128) * "%" * repeat(",)", 128)
    with_empty = Expr(:tuple, :x, Expr(:tuple))
    @test W.parse_ref(with_empty) isa Vector{Any}
    @test W.parse_ref(Expr(:tuple, with_empty)) isa
          Vector{Tuple{Symbol, Vector{W.TupleReferer}}}
    @test W.parse_ref(Expr(:tuple, Expr(:tuple))) isa Vector{Any}
    source = Expr(:tuple, Expr(:tuple, :x, :y), :z)
    saved = deepcopy(source)
    parts = W.parse_ref(source)
    @test first.(parts) == [:x, :y, :z]
    @test [getfield.(refs, :nth) for (_, refs) in parts] == [[1, 1], [2, 1], [2]]
    push!(parts[1][2], W.TupleReferer(9))
    @test length(parts[2][2]) == 2 && length(parts[3][2]) == 1
    @test source == saved
    mixed = W.parse_ref(:(a.b, x))
    @test mixed isa Vector{Any}
    @test first(mixed)[2] isa Vector{W.Referer}
    @test last(mixed)[2] isa Vector{W.TupleReferer}
end

@testset "Execution selection keeps entry and compatible appended params" begin
    W = AspectWeaver.Weaving
    pc = PC(:execution_function; pattern = :work)
    param = Ref{Any}()
    weave(:(work(x) = x), [Aspect(pc, @AdviceBefore(jp -> (param[] = jp; :(() -> 0))))])
    jp = param[]
    execution = W.JoinPointParamExecutionFunction(
        jp.original_full_expr,
        jp.name,
        jp.original_arg_exprs,
        jp.original_body_expr
    )
    ordinary = W.JoinPointParamDefault(:(identity(1)))
    for entry in (execution, ordinary)
        info = W.AdviceInfoSet(pc, entry)
        @test W.selects_execution(info) == (entry === execution)
        for slot in
            (:before, :around, :after_returning, :after_throwing, :after, :after_completion)
            advice = slot === :around ? W.AdviceRewrite(_ -> 0) : W.AdviceNoArg(_ -> 0)
            added = W.Advices(; slot => advice)
            W.appendadviceinfo!(info, added, pc, execution)
            @test W.selects_execution(info)
        end
        @test W.selects_execution(W.without_layers(info, collect(eachindex(info.layers))))
        @test W.selects_execution(W.without_layers(info, Int[])) == (entry === execution)
    end
end

@testset "benchmark scripts report medians and handle degenerate input" begin
    function benchmark_module(name)
        m = Module()
        Core.eval(m, :(include(path) = Base.include(@__MODULE__, path)))
        Base.include(m, joinpath(@__DIR__, "..", "benchmark", name))
        m
    end
    call(m, name, args...) =
        Base.invokelatest(Base.invokelatest(getfield, m, name), args...)

    @testset "median of 1, 2, 3 and 4 values" begin
        for name in ("runtime_cflow_depth.jl", "include_weaved.jl", "weave_source.jl")
            m = benchmark_module(name)
            median(v) = call(m, :median, v)
            @test median([4.0]) == 4.0
            @test median([9.0, 1.0]) == 5.0
            @test median([7.0, 1.0, 3.0]) == 3.0
            @test median([9.0, 3.0, 7.0, 1.0]) == 5.0
        end
    end

    @testset "non-positive repetition counts are rejected" begin
        @test_throws ErrorException call(
            benchmark_module("runtime_cflow_depth.jl"),
            :driver,
            mktempdir(),
            0
        )
        @test_throws ErrorException call(
            benchmark_module("include_weaved.jl"),
            :measure,
            _ -> nothing,
            "",
            0
        )
    end

    @testset "include_weaved needs source bodies" begin
        m = benchmark_module("include_weaved.jl")
        mktempdir() do dir
            @test_throws ErrorException call(m, :generate, dir, String[], 1_000, false)
            path, count = call(m, :generate, dir, ["value = 1"], 40, true)
            @test count >= 40
            @test isfile(path)
            empty_source = mkpath(joinpath(dir, "empty"))
            @test_throws ErrorException call(
                m,
                :main,
                [joinpath(dir, "out.csv"), "--weaving-src", empty_source]
            )
            write(joinpath(empty_source, "broken.jl"), "this is not ( valid\n")
            @test_throws ErrorException call(
                m,
                :main,
                [joinpath(dir, "out.csv"), "--weaving-src", empty_source]
            )
            @test !isfile(joinpath(dir, "out.csv"))
        end
    end

    @testset "weave_source summary reads the CSV it writes" begin
        m = benchmark_module("weave_source.jl")
        header = Base.invokelatest(getfield, m, :HEADER)
        columns = split(header, ',')
        function write_run(path, rows)
            open(path, "w") do io
                println(io, header)
                for row in rows
                    fields = fill("", length(columns))
                    for (name, value) in row
                        fields[findfirst(==(name), columns)] = string(value)
                    end
                    call(m, :csvrow, io, fields...)
                end
            end
        end
        passing(name, seconds) = [
            "case" => name,
            "status" => "PASS",
            "median_seconds" => seconds,
            "min_seconds" => seconds / 2,
            "median_bytes" => 100,
            "median_allocations" => 4,
            "median_gc_seconds" => 0.0,
            "output_hash" => "abc"
        ]
        failing(name, message) = [
            "case" => name,
            "status" => "ERROR",
            "error" => sprint(showerror, ErrorException(message))
        ]
        mktempdir() do dir
            for message in (
                "single line",
                "first line\nsecond line",
                "windows\r\nline, with \"quotes\"\n"
            )
                paths = [joinpath(dir, "run$i.csv") for i = 1:4]
                for (i, path) in enumerate(paths)
                    write_run(path, [passing("pass", 0.5 + i), failing("fail", message)])
                end
                summary = joinpath(dir, "summary.csv")
                call(m, :summarize, summary, paths)
                lines = readlines(summary)
                @test length(lines) == 3
                pass = split(lines[2], ',')
                @test pass[1:3] == ["pass", "PASS", "4"]
                @test parse(Float64, pass[4]) == 3000.0
                @test startswith(lines[3], "fail,ERROR/ERROR/ERROR/ERROR,4,") ||
                      startswith(lines[3], "fail,ERROR,4,")
            end
            good = joinpath(dir, "good.csv")
            write_run(good, [passing("pass", 1.0)])
            summary = joinpath(dir, "kept.csv")
            write(summary, "previous\n")
            duplicate = joinpath(dir, "duplicate.csv")
            write_run(duplicate, [passing("pass", 1.0), passing("pass", 1.0)])
            missing_case = joinpath(dir, "missing.csv")
            write_run(missing_case, [passing("other", 1.0)])
            short = joinpath(dir, "short.csv")
            write(short, header * "\n\"pass\",\"PASS\"\n")
            for bad in (duplicate, missing_case, short)
                @test_throws ErrorException call(m, :summarize, summary, [good, bad])
            end
            @test read(summary, String) == "previous\n"
        end
    end
end

module WithArgsValidationExtension
import AspectWeaver.Weaving: JoinPointParam, preresolve

struct Probe <: JoinPointParam
    original_full_expr::Expr
    calls::Base.RefValue{Int}
end

function preresolve(param::Probe, original, withargs, prefix)
    param.calls[] += 1
    param.calls[] == 2 && throw(ArgumentError("second validation"))
    nothing
end
end

@testset "WithArgs validation caches only successful built-in checks" begin
    W = AspectWeaver.Weaving
    advice = @AdviceBeforeWithArgs(_ -> :((refs, info) -> nothing))
    cache = Set{Tuple{W.PositionKey, DataType}}()
    extension = WithArgsValidationExtension.Probe(:(a[i]), Ref(0))
    check(param) = W.validate_selected(nothing, param, advice, cache, (1,))
    @test check(extension) === nothing
    @test check(extension) isa ArgumentError
    @test extension.calls[] == 2
    @test isempty(cache)
    reference = W.JoinPointParamReference(:(a[i]), :a, W.Referer[])
    @test check(reference) === nothing
    @test check(reference) === nothing
    @test length(cache) == 1
end
