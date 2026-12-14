@testset "Broadcast selection describes native dotted operations" begin
    index = AspectWeaver.Weaving.structure_index(quote
        f.(xs, ys; k = 1)
        xs .+ ys
        dest .= f.(xs)
        dest .+= ys
    end)
    for (pc, n) in (
        (@PCCallFunc(:f, 2), 1),
        (@PCCallFunc(:f, 1), 1),
        (@PCCallFunc(:+, 2), 1),
        (@PCAssign(:dest), 2),
        (@PCUpdateAssign(:dest, :+), 1)
    )
        @test length(AspectWeaver.Weaving.selected_occurrences(index, pc)) == n
    end
    for pc in (@PCCallFunc(:f), @PCCallFunc(:+), @PCAssign(:dest))
        @test all(
            node->node["parallel"]=="true",
            AspectWeaver.Weaving.selected_nodes!(
                index,
                pc,
                Dict{Any, Vector{AspectWeaver.Weaving.EzXML.Node}}()
            )
        )
    end
    @test isempty(
        AspectWeaver.Weaving.selected_occurrences(index, @PCCallFunc(Symbol(".+")))
    )
    splat = AspectWeaver.Weaving.structure_index(:(f.(xs...)))
    @test isempty(AspectWeaver.Weaving.selected_occurrences(splat, @PCCallFunc(:f, 1)))
end

@testset "Broadcast Advice surrounds a whole native operation" begin
    before = @AdviceBefore(jp -> :(() -> push!(events, :before)))
    running = @AdviceAfterReturning(jp -> :(value -> push!(events, :running)))
    fixture(body) = (
        init = quote
            events=Any[]
            xs=[1, 2]
            ys=[3, 4]
            dest=zeros(Int, 2)
            f(x, args...; kw = nothing) = (push!(events, (:f, x)); x)
            g(x) = (push!(events, (:g, x)); x+10)
            maker(x) =
                (push!(events, (:maker, x)); y->(push!(events, (:inner, x, y)); x+y))
            sink(x) = x
        end,
        body,
        observe = :((copy(dest), copy(events)))
    )
    for (source, pc) in (
        ("f.(g.(xs))", @PCCallFunc(:f)),
        ("f.(g.(xs)) .+ ys", @PCCallFunc(:+)),
        ("dest .= f.(g.(xs))", @PCAssign(:dest)),
        ("dest .+= f.(g.(xs))", @PCUpdateAssign(:dest, :+))
    )
        body=Meta.parse(source)
        original=run_fixture(fixture(body))
        result=run_fixture(
            fixture(body);
            transform = ex->public_weave(ex, [Aspect(pc, before & running)])
        )
        @test result.exception === nothing
        @test result.value == original.value
        @test result.observation[1] == original.observation[1]
        @test result.observation[2] == [:before; original.observation[2]; :running]
        @test result.input_unchanged
        # The two inner functions must interleave per element: fusion remains native.
        @test filter(x->x isa Tuple, result.observation[2]) ==
              [(:g, 1), (:f, 11), (:g, 2), (:f, 12)]
        if occursin("dest", source)
            @test result.value === Core.eval(result.scope, :dest)
        end
    end
    # Materialization boundaries are independently advisable, including keyword values.
    for source in (
        "f.(xs;kw=g.(ys))",
        "f.(g.(xs)...)",
        "f.((g.(xs),))",
        "sink(g.(xs))",
        "f.(begin;g.(xs);end)"
    )
        original=run_fixture(fixture(Meta.parse(source)))
        result=run_fixture(
            fixture(Meta.parse(source));
            transform = ex->public_weave(ex, [Aspect(@PCCallFunc(:g), before)])
        )
        @test result.exception_type === original.exception_type
        @test isequal(result.value, original.value)
        @test filter(x->x!==:before, result.observation[2]) == original.observation[2]
        @test count(isequal(:before), result.observation[2]) == 1
    end
    computed=run_fixture(
        fixture(:(maker.(Ref(2)).(ys)));
        transform = ex->public_weave(ex, [Aspect(@PCCallFunc(:maker), before)])
    )
    @test computed.value == [5, 6]
    @test computed.observation[2] == [:before, (:maker, 2), (:inner, 2, 3), (:inner, 2, 4)]
    for source in (
        "f.(3)",
        "f.(Ref(3))",
        "f.(fill(3))",
        "f.(Int[])",
        "f.(xs;kw=3)",
        "f.(Ref(3),xs...)"
    )
        original=run_fixture(fixture(Meta.parse(source)))
        result=run_fixture(
            fixture(Meta.parse(source));
            transform = ex->public_weave(ex, [Aspect(@PCCallFunc(:f), before & running)])
        )
        @test result.exception_type === original.exception_type
        @test isequal(result.value, original.value)
        @test result.observation[2] == [:before; original.observation[2]; :running]
    end
end

@testset "Broadcast unsupported selection fails before generators" begin
    generated=Ref(0)
    ordinary=@AdviceBefore(jp->begin
        generated[]+=1
        :(() -> nothing)
    end)
    for body in (:(f.(g.(xs))), :(f.(g.(xs)) .+ ys), :(dest .= g.(xs)), :(dest .+= g.(xs)))
        err=try
            public_weave(body, [Aspect(@PCCallFunc(:g), ordinary)])
            nothing
        catch error
            error
        end
        @test err isa ArgumentError
        @test occursin("fusion", sprint(showerror, err))
        @test generated[] == 0
    end
    # Even an earlier selected outer generator must not run before a later invalid hit.
    @test_throws ArgumentError public_weave(
        :(f.(g.(xs))),
        [Aspect(@PCCallFunc(:f), ordinary), Aspect(@PCCallFunc(:g), ordinary)]
    )
    @test generated[] == 0
    for layout in (:typed, :mutable),
        (body, pc) in (
            (:(f.(xs)), @PCCallFunc(:f)),
            (:(xs .+ ys), @PCCallFunc(:+)),
            (:(dest .= xs), @PCAssign(:dest)),
            (:(dest .+= xs), @PCUpdateAssign(:dest))
        )

        contextual=AspectWeaver.Advices(
            before = AspectWeaver.Weaving.AdviceWithArgs(
                jp->begin
                    generated[]+=1
                    :((args...)->nothing)
                end,
                layout
            )
        )
        err=try
            public_weave(body, [Aspect(pc, contextual)])
            nothing
        catch error
            error
        end
        @test err isa ArgumentError
        @test occursin("WithArgs", sprint(showerror, err))
        @test generated[] == 0
    end
    for (body, pc) in (
        (:(f.(xs)), @PCCallFunc(:f)),
        (:(dest .= xs), @PCAssign(:dest)),
        (:(dest .+= xs), @PCUpdateAssign(:dest))
    )
        runtime=@AdviceAround(jp->begin
            generated[]+=1
            :((proceed, args...)->proceed())
        end)
        @test_throws ArgumentError public_weave(body, [Aspect(pc, runtime)])
        @test generated[] == 0
    end
    # Non-strict mode retains the established unsupported-diagnostic/skip contract.
    for layout in (:typed, :mutable),
        (body, pc) in (
            (:(f.(xs)), @PCCallFunc(:f)),
            (:(dest .= xs), @PCAssign(:dest)),
            (:(dest .+= xs), @PCUpdateAssign(:dest))
        )

        contextual=AspectWeaver.Advices(
            before = AspectWeaver.Weaving.AdviceWithArgs(
                jp->begin
                    generated[]+=1
                    :((args...)->nothing)
                end,
                layout
            )
        )
        diagnostics=WeaveDiagnostic[]
        output=weave(body, [Aspect(pc, contextual)]; strict = false, diagnostics)
        @test any(d->d.kind==:unsupported, diagnostics)
        @test all(d->d.kind!=:matched || d.applied_count==0, diagnostics)
        @test generated[] == 0
        @test isequal(only(AspectWeaver.Weaving.top_statements(output)), body)
    end
    dotted_macro=Meta.parse("@. f(xs)")
    @test_throws ArgumentError public_weave(
        dotted_macro,
        [Aspect(@PCCallFunc(:f), ordinary)]
    )
    @test generated[] == 0
    untouched=public_weave(dotted_macro, [Aspect(@PCCallFunc(:f), @AdviceNothing())])
    statements=AspectWeaver.Weaving.top_statements(untouched)
    @test length(statements) == 1
    @test isequal(only(statements), dotted_macro)
    noop_fixture=(
        init = quote
            events=Any[]
            xs=[1, 2]
            f(x) = (push!(events, x); x+1)
        end,
        body = dotted_macro,
        observe = :(copy(events))
    )
    unchanged=compare_fixture(
        noop_fixture;
        transform = ex->public_weave(ex, [Aspect(@PCCallFunc(:f), @AdviceNothing())])
    )
    @test unchanged.transformed.value == [2, 3]
    @test unchanged.transformed.observation == [1, 2]
    native=run_fixture(
        (init = quote
            xs=[1, 2]
            f(x) = x+1
        end, body = dotted_macro, observe = :(copy(xs)));
        transform = ex->public_weave(ex, [Aspect(@PCCallFunc(:unselected), ordinary)])
    )
    @test native.exception === nothing && native.value == [2, 3]
    # Selecting the macro call itself remains a supported ordinary joinpoint.
    outer=run_fixture(
        (init = quote
            xs=[1, 2]
            events=Symbol[]
            f(x) = x+1
        end, body = dotted_macro, observe = :(copy(events)));
        transform = ex->public_weave(
            ex,
            [
                Aspect(
                    @PCXPath("//macrocall"),
                    @AdviceBefore(jp->:(()->push!(events, :outer)))
                )
            ]
        )
    )
    @test outer.exception === nothing &&
          outer.value == [2, 3] &&
          outer.observation == [:outer]
end

@testset "Broadcast in-place targets preserve evaluation, views and identity" begin
    before=@AdviceBefore(jp->:(()->push!(advice_events, :before)))
    for head in (Symbol(".="), Symbol(".+="))
        fixture=(
            init = quote
                events=Any[]
                advice_events=Symbol[]
                arr=[1, 2, 3]
                base() = (push!(events, :base); arr)
                idx() = (push!(events, :idx); 1:2)
                rhs() = (push!(events, :rhs); [10, 20])
            end,
            body = Expr(head, :(base()[idx()]), :(rhs())),
            observe = :((copy(arr), copy(events), copy(advice_events)))
        )
        original=run_fixture(fixture)
        pc=head==Symbol(".=") ? @PCAssign(nothing) : @PCUpdateAssign(nothing, :+)
        index=AspectWeaver.Weaving.structure_index(fixture.body)
        @test length(AspectWeaver.Weaving.selected_occurrences(index, pc)) == 1
        @test isempty(AspectWeaver.Weaving.selected_occurrences(index, @PCAssign(:base)))
        result=run_fixture(fixture; transform = ex->public_weave(ex, [Aspect(pc, before)]))
        @test result.exception === nothing
        @test result.value == original.value
        @test result.observation[1:2] == original.observation[1:2]
        @test result.observation[3] == [:before]
        @test all(e->count(isequal(e), result.observation[2])==1, (:base, :idx, :rhs))
        @test parent(result.value) === Core.eval(result.scope, :arr)
    end
    for body in (:(arr[2:4] .= arr[1:3]), :(arr[2:4] .+= arr[1:3]))
        fixture=(init = quote
            events=Any[]
            advice_events=Symbol[]
            arr=[1, 2, 3, 4]
        end, body, observe = :(copy(arr)))
        compared=compare_fixture(
            fixture;
            transform = ex->public_weave(ex, [Aspect(@PCAssign(:arr), before)])
        )
        @test parent(compared.transformed.value) ===
              Core.eval(compared.transformed.scope, :arr)
    end
    # A dotted index is its own materialization and may be advised successfully.
    fixture=(
        init = quote
            events=Any[]
            arr=[1, 2, 3]
            g(x) = (push!(events, x); x)
        end,
        body = :(arr[g.(1:2)] .= [10, 20]),
        observe = :((copy(arr), copy(events)))
    )
    compared=compare_fixture(
        fixture;
        transform = ex->public_weave(
            ex,
            [Aspect(@PCCallFunc(:g), @AdviceBefore(jp->:(()->nothing)))]
        )
    )
    @test compared.transformed.observation == ([10, 20, 3], [1, 2])
end

@testset "Broadcast custom style and error/control flow stay native" begin
    fixture=(
        init = quote
            events=Any[]
            advice_events=Symbol[]
            struct ProbeBox{T} <: AbstractVector{T}
                data::Vector{T}
            end
            Base.size(x::ProbeBox) = size(x.data)
            Base.getindex(x::ProbeBox, i::Int) = x.data[i]
            Base.setindex!(x::ProbeBox, v, i::Int) = (x.data[i]=v)
            struct ProbeStyle <: Base.Broadcast.AbstractArrayStyle{1} end
            Base.Broadcast.BroadcastStyle(::Type{<:ProbeBox}) = ProbeStyle()
            function Base.similar(
                bc::Base.Broadcast.Broadcasted{ProbeStyle},
                ::Type{T}
            ) where T
                push!(events, :allocate)
                ProbeBox(Vector{T}(undef, length(first(axes(bc)))))
            end
            xs=ProbeBox([1, 2])
            f(x) = (push!(events, (:f, x)); x)
            g(x) = (push!(events, (:g, x)); x+10)
        end,
        body = quote
            output=f.(g.(xs))
            (values = collect(output), custom = output isa ProbeBox)
        end,
        observe = :(copy(events))
    )
    compared=compare_fixture(
        fixture;
        transform = ex->public_weave(
            ex,
            [
                Aspect(
                    @PCCallFunc(:f),
                    @AdviceBefore(jp->:(()->push!(advice_events, :before)))
                )
            ]
        )
    )
    @test compared.transformed.value.custom
    @test compared.transformed.value.values == [11, 12]
    @test count(isequal(:allocate), compared.transformed.observation) == 1
    @test Core.eval(compared.transformed.scope, :(copy(advice_events))) == [:before]
    advices=@AdviceBefore(jp->:(()->push!(events, :before))) &
            @AdviceAfterThrowing(jp->:(err->push!(events, (:caught, err===problem)))) &
            @AdviceAfter(jp->:(()->push!(events, :after)))
    failed=run_fixture(
        (
            init = quote
                events=Any[]
                problem=ErrorException("broadcast")
                xs=[1, 2]
                f(x) = (push!(events, x); x==2 && throw(problem); x)
            end,
            body = :(f.(xs)),
            observe = :(copy(events))
        );
        transform = ex->public_weave(ex, [Aspect(@PCCallFunc(:f), advices)])
    )
    @test failed.exception === Core.eval(failed.scope, :problem)
    @test failed.observation == [:before, 1, 2, (:caught, true), :after]
    for side in (:callee, :rhs, :lhs)
        expression=side==:callee ? :((return :escaped).([1])) :
                   side==:rhs ? :(dest .= (return :escaped)) : :((return :escaped) .= [1])
        fixture=(
            init = quote
                events=Any[]
                advice_events=Any[]
            end,
            body = quote
                function work()
                    dest=[0]
                    $expression
                    :unreachable
                end
                work()
            end,
            observe = :(copy(events))
        )
        compared=compare_fixture(
            fixture;
            transform = ex->public_weave(
                ex,
                [
                    Aspect(
                        @PCXPath("//*[@parallel='true']"),
                        @AdviceBefore(jp->:(()->nothing))
                    )
                ]
            )
        )
        @test compared.transformed.value == :escaped
    end
end

@testset "Broadcast guards preserve occurrence paths and metadata boundaries" begin
    shared = :(g.(xs))
    input = Expr(
        :block,
        Expr(:., :f, Expr(:tuple, shared, shared)),
        Expr(:call, Symbol(".+"), shared, :ys),
        Expr(Symbol(".="), :dest, shared),
        Expr(Symbol(".+="), :dest, shared),
        Expr(:., :f, Expr(:tuple, Expr(:tuple, shared))),
        Expr(:macrocall, Symbol("@."), LineNumberNode(1), :(f(xs))),
        Expr(:quote, :(f.(g.(xs)))),
        Expr(:., :f, AspectWeaver.Weaving.AttributeNode(:tag), Expr(:tuple, shared))
    )
    original = deepcopy(input)
    guards = AspectWeaver.Weaving.broadcast_selection_guards(input)
    @test guards.fused == Set([(1, 2, 1), (1, 2, 2), (2, 2), (3, 2), (4, 2), (8, 2, 1)])
    @test guards.raw_dot_arguments == Set([(6, 3), (6, 3, 1), (6, 3, 2)])
    @test isequal(input, original)
    @test !((5, 2, 1, 1) in guards.fused)
    @test !((7, 1, 2, 1) in guards.fused)
    # Repeated invocations own their result sets even for shared Expr occurrences.
    push!(guards.fused, (99,))
    @test !((99,) in AspectWeaver.Weaving.broadcast_selection_guards(input).fused)
end

using REPL # Provides InteractiveUtils for the optimized code below.

@testset "Outer placement checks store each heap box before a collection can see it" begin
    # Julia 1.13 compiled a loop over a tuple of the two broadcast guards with heap boxes
    # whose pointer fields stayed unset across later allocations, so a collection there
    # marked garbage and crashed the process. Every box live across a call (a safepoint)
    # must have its pointer fields stored before it. The type tag of `ijl_gc_small_alloc`
    # (Julia 1.12 and 1.13) is a type's address in this process, or below 1024 an index
    # into Julia's table of builtin types. The check reads only that form and is skipped
    # elsewhere: Julia 1.10 passes no tag, 1.11 stores fields through struct-typed
    # `getelementptr` that the check does not follow, and 1.14 passes a tag computed at
    # run time.
    readable = v"1.12" <= VERSION < v"1.14-"
    # A tag names a type only as an entry of the table or as the address of one of the
    # `known` types. Any other literal is reported, never dereferenced.
    function tag_type(tag::UInt, known)
        tag < 1024 || return get(known, tag, nothing)
        tag % 16 == 0 || return nothing
        p = unsafe_load(cglobal(:jl_small_typeof, Ptr{Cvoid}), tag ÷ 8 + 1)
        p == C_NULL ? nothing : unsafe_pointer_to_objref(p)
    end
    known_types(types) =
        Dict{UInt, DataType}(UInt(pointer_from_objref(T)) => T for T in types)
    # The concrete types the optimized code of `f` on `sig` can box: the argument, value
    # and return types with their parameters and field types.
    function boxable_types(f, sig)
        out = Set{DataType}()
        function add(T)
            T isa Core.Const && return add(typeof(T.val))
            T isa Union && return (add(T.a); add(T.b))
            hasproperty(T, :typ) && !(T isa Type) && return add(T.typ)
            (T isa DataType && !(T in out)) || return
            push!(out, T)
            foreach(p -> p isa Type && add(p), T.parameters)
            isconcretetype(T) && foreach(i -> add(fieldtype(T, i)), 1:fieldcount(T))
        end
        foreach(add, sig.parameters)
        for (code, rt) in REPL.InteractiveUtils.code_typed(f, sig; optimize = true)
            add(rt)
            foreach(add, code.ssavaluetypes)
        end
        out
    end
    value = raw"%(?:\"[^\"]*\"|[\w.$-]+)"
    alloc = Regex(
        raw"^\s*(" *
        value *
        raw") = call .*@ijl_gc_small_alloc\(ptr [^,]+, i32 \d+, i32 \d+, i64 (\d+)\)"
    )
    any_alloc = r"= call .*@ijl_gc_\w*alloc\w*\("
    gep = Regex(
        raw"^\s*(" *
        value *
        raw") = getelementptr (?:inbounds )?(?:nuw )?i8, ptr (" *
        value *
        raw"), i64 (-?\d+)"
    )
    store = Regex(
        raw"^\s*store (?:atomic )?(?:volatile )?\w+ (" *
        value *
        raw"|[^,]+), ptr (" *
        value *
        ")"
    )
    fill = Regex(
        raw"^\s*call void @llvm\.mem(?:cpy|set|move)[^(]*\(ptr [^,]*?(" *
        value *
        raw"), [^,]+, i64 (\d+)"
    )
    call = r"^\s*(?:%\S+ = )?(?:tail |musttail |notail )?call [^@]*@(?!llvm\.)"
    terminator = r"^\s*(?:br|ret|switch|unreachable|resume|invoke)\b"
    function pointer_offsets(T::DataType, base = 0, out = Int[])
        for i = 1:fieldcount(T)
            F = fieldtype(T, i)
            offset = base + Int(fieldoffset(T, i))
            if !Base.allocatedinline(F)
                push!(out, offset)
            elseif F isa DataType && !Base.datatype_pointerfree(F)
                pointer_offsets(F, offset, out)
            end
        end
        out
    end
    # The boxes of `ir` live across a call before their pointer fields are stored, with
    # the unset offsets, the number of allocations read and the tags naming no known type.
    # A box stored into memory (a GC root slot) counts as live.
    function unset_boxes(ir, known)
        lines = split(ir, '\n')
        found = Tuple{String, Vector{Int}}[]
        read = 0
        unknown = UInt[]
        for (i, line) in enumerate(lines)
            m = match(alloc, line)
            isnothing(m) && continue
            box = m[1]
            t = parse(UInt, m[2])
            T = tag_type(t, known)
            T isa DataType || (push!(unknown, t); continue)
            read += 1
            unset = Set(pointer_offsets(T))
            offsets = Dict{String, Int}(box => 0)
            rooted = false
            for j = (i+1):length(lines)
                l = lines[j]
                (isempty(unset) || occursin(terminator, l)) && break
                g = match(gep, l)
                if !isnothing(g) && haskey(offsets, g[2])
                    offsets[g[1]] = offsets[g[2]] + parse(Int, g[3])
                    continue
                end
                s = match(store, l)
                if !isnothing(s) && haskey(offsets, s[2])
                    delete!(unset, offsets[s[2]])
                    continue
                end
                !isnothing(s) && s[1] == box && (rooted = true)
                c = match(fill, l)
                if !isnothing(c) && haskey(offsets, c[1])
                    o = offsets[c[1]]
                    filter!(w -> !(o <= w < o + parse(Int, c[2])), unset)
                    continue
                end
                if occursin(call, l)
                    rest = join(lines[(j+1):end], '\n')
                    used(name) = any(t -> occursin(name * t, rest), (",", ")", " ", "\n"))
                    (rooted || any(used, keys(offsets))) &&
                        push!(found, (box, sort!(collect(unset))))
                    break
                end
            end
        end
        (; found, read, unknown)
    end
    W = AspectWeaver.Weaving
    # The checker finds a box rooted before its field is stored, as Julia 1.13 compiled
    # the guard loop, and accepts the box once the store comes first.
    tag(T) = UInt(pointer_from_objref(T))
    allocation(name, T) =
        "  %\"$name\" = call noalias nonnull align 8 dereferenceable(16) ptr " *
        "@ijl_gc_small_alloc(ptr %ptls, i32 360, i32 16, i64 $(tag(T))) #11\n" *
        "  %\"$name.tag_addr\" = getelementptr inbounds i8, ptr %\"$name\", i64 -8\n" *
        "  store atomic i64 $(tag(T)), ptr %\"$name.tag_addr\" unordered, align 8\n"
    set = allocation("box::PositionSet", W.PositionSet)
    root_store = "  store ptr %\"box::PositionSet\", ptr %gc_slot_addr_1, align 8\n"
    field_store = "  store i64 %field, ptr %\"box::PositionSet\", align 8\n"
    next = allocation("box::RawDotArguments", W.RawDotArguments)
    known = known_types((W.PositionSet, W.RawDotArguments))
    @test unset_boxes(set * root_store * next, known) ==
          (found = [("%\"box::PositionSet\"", [0])], read = 2, unknown = UInt[])
    @test isempty(unset_boxes(set * field_store * root_store * next, known).found)
    # A literal that is not a known type's address or a table entry is reported without
    # being read as a type, so a change in the code's form cannot crash this process.
    not_types = UInt[0xdeadbee0, tag(W), 24, 1024+16]
    crafted = join(
        "  %\"box$i\" = call ptr @ijl_gc_small_alloc(ptr %ptls, i32 360, i32 16, i64 $t)\n"
        for (i, t) in enumerate(not_types)
    )
    @test unset_boxes(crafted * set * root_store * next, known) ==
          (found = [("%\"box::PositionSet\"", [0])], read = 2, unknown = not_types)
    st = Expr(:block, :(sin(1) + cos(1)), :(@. f(x) + g(y)), :(f.(g.(x))))
    S = typeof(W.shaped_macro_arguments(st))
    G = typeof(W.broadcast_selection_guards(st))
    # `weave` and the suggestions pass a `PositionKey`, `outer_constraints` the tuple.
    for K in (W.PositionKey, Tuple{Int, Int}), P in (Tuple{Int, Int}, Tuple{Int, Int, Int})
        sig = Tuple{Expr, S, G, K, P}
        ir = sprint(
            io -> REPL.InteractiveUtils.code_llvm(
                io,
                W.outer_placement,
                sig;
                debuginfo = :none
            )
        )
        checked = unset_boxes(ir, known_types(boxable_types(W.outer_placement, sig)))
        total = count(l -> occursin(any_alloc, l), split(ir, '\n'))
        @debug "outer_placement on $sig: read $(checked.read) of $total allocations" checked
        if readable
            # An empty read would pass without checking anything.
            @test checked.read > 0
            @test isempty(checked.unknown)
            @test isempty(checked.found)
        else
            @info "Skipped the heap box check of outer_placement on $sig: it reads the " *
                  "allocations of Julia 1.12 and 1.13 only, and read $(checked.read) of " *
                  "$total on Julia $VERSION"
            @test_skip isempty(checked.found)
        end
    end
end

@testset "Dotted short-circuit and comparison chains are whole broadcast calls" begin
    init = quote
        events = Any[]
        t(tag, v) = (push!(events, tag); v)
        h(v) = (push!(events, (:h, v)); v + 1)
        xs = [true, false, true]
        ys = [1, 2, 3]
    end
    before = @AdviceBefore(jp -> :(() -> push!(events, :before)))
    after = @AdviceAfterReturning(jp -> :(value -> push!(events, (:after, value))))
    for (pc, body, value) in (
        (@PCCallFunc(:&&), :(t(:x, xs) .&& (h.(ys) .> 2)), [false, false, true]),
        (@PCCallFunc(:||) & Broadcasting(), :(xs .|| (ys .> 1)), [true, true, true]),
        (@PCCallFunc(:<), :(t(:a, 0) .< h.(ys) .< 4), [true, true, false]),
        (@PCCallFunc(:<, 3), :(0 < t(:b, 1) .< ys), [false, true, true]),
        (@PCCallFunc(nothing, 3) & Broadcasting(), :(0 .< ys .>= 2), [false, true, true])
    )
        fixture = (; init, body, observe = :(copy(events)))
        native = run_fixture(fixture)
        @test native.value == value
        # The Advice runs once around the whole operation; operands keep their order.
        woven =
            run_fixture(fixture; transform = ex -> public_weave(ex, [Aspect(pc, before)]))
        @test woven.value == value
        @test woven.observation == [:before; native.observation]
        woven =
            run_fixture(fixture; transform = ex -> public_weave(ex, [Aspect(pc, after)]))
        @test woven.value == value
        @test woven.observation == [native.observation; [(:after, value)]]
        selection = select_joinpoints(body, pc)
        @test length(selection.occurrences) == 1
        @test only(selection.occurrences).kind == :call
    end
    plain = :(0 < ys < 4)
    @test isempty(select_joinpoints(plain, @PCCallFunc(:<)).occurrences)
    # An operand that fuses into the operation cannot take Advice of its own.
    @test_throws ArgumentError weave(:(xs .&& h.(ys)), [Aspect(@PCCallFunc(:h), before)])
    @test_throws ArgumentError weave(:(0 .< h.(ys) .< 4), [Aspect(@PCCallFunc(:h), before)])
    @test weave(:(xs .&& h(ys)), [Aspect(@PCCallFunc(:h), before)]) isa Expr
    for advice in (
        @AdviceBeforeWithArgs(:typed, jp -> :((refs, info) -> nothing)),
        @AdviceAround(jp -> :(proceed -> proceed()))
    )
        @test_throws ArgumentError weave(:(xs .&& ys), [Aspect(@PCCallFunc(:&&), advice)])
        diagnostics = WeaveDiagnostic[]
        output = weave(
            :(xs .< ys .< 4),
            [Aspect(@PCCallFunc(:<), advice)];
            strict = false,
            diagnostics
        )
        @test any(d -> d.kind == :unsupported, diagnostics)
        @test isequal(only(AspectWeaver.Weaving.top_statements(output)), :(xs .< ys .< 4))
    end
end

@testset "Expanding @. before selection is opt-in" begin
    init = quote
        events = Any[]
        h(v) = (push!(events, (:h, v)); v + 1)
        xs = [1, 2]
        dest = zeros(Int, 2)
    end
    body = quote
        @. dest = h(xs) * 2
        Base.@. dest += $identity(xs)
        y = @. xs > 1 && h(xs) < 4
        (copy(dest), y)
    end
    fixture = (; init, body, observe = :(copy(events)))
    expected = run_fixture(fixture)
    before = @AdviceBefore(jp -> :(() -> push!(events, :before)))
    expand = AspConfig(expand_dot_macro = true, preserve_linenumbernodes = true)
    # Disabled by default: selection still sees the macro, and inner Advice is refused.
    @test length(select_joinpoints(body, @PointcutXPath("//macrocall")).occurrences) == 3
    @test_throws ArgumentError weave(body, [Aspect(@PCCallFunc(:h), before)])
    @test !AspConfig().expand_dot_macro
    # Enabled: the expansion replaces the macro, and its whole operations are selectable.
    expanded = select_joinpoints(body, @PCCallFunc(:&&); expand_dot_macro = true)
    @test length(expanded.occurrences) == 1
    @test isempty(
        select_joinpoints(body, @PointcutXPath("//macrocall"); expand_dot_macro = true).occurrences
    )
    @test !occursin("@__dot__", string(expanded.selection_input))
    for (pc, hits) in (
        (@PCAssign(:dest) & Broadcasting(), 2), # `.=` and `.+=`
        (@PCUpdateAssign(:dest, :+), 1),
        (@PCCallFunc(:&&), 1)
    )
        woven = run_fixture(
            fixture;
            transform = ex -> public_weave(ex, [Aspect(pc, before)]; config = expand)
        )
        @test woven.value == expected.value
        @test count(==(:before), woven.observation) == hits
        @test filter(!=(:before), woven.observation) == expected.observation
    end
    # Inner fused operations of the expansion keep the fusion guard.
    @test_throws ArgumentError weave(
        body,
        [Aspect(@PCCallFunc(:h), before)];
        config = expand
    )
    # Only Base's macro is expanded; another module's `@.` stays opaque.
    other = :(Other.@. f(xs))
    @test isequal(
        only(AspectWeaver.Weaving.top_statements(weave(other; config = expand))),
        other
    )
    # Inspection contexts fix the setting; previews must not disagree with it.
    context = prepare_inspection_context(body; expand_dot_macro = true)
    @test context.expand_dot_macro
    @test preview_weave(context, [Aspect(@PCCallFunc(:&&), before)]) isa WeavePreview
    @test_throws ArgumentError preview_weave(
        context,
        [Aspect(@PCCallFunc(:&&), before)];
        config = AspConfig()
    )
end

@testset "Names starting with a dot are dotted only when they name an operator" begin
    before = @AdviceBefore(jp -> :(() -> push!(events, :before)))
    with_args = @AdviceBeforeWithArgs(:typed, jp -> :((refs, info) -> push!(events, :args)))
    around = @AdviceAround(jp -> :(proceed -> (push!(events, :around); proceed())))
    for name in (Symbol(".foo"), Symbol(".x1"), Symbol(".αβ"))
        body = Expr(:call, name, 1)
        fixture = (;
            init = quote
                events = Any[]
                $(Expr(:(=), Expr(:call, name, :x), :((push!(events, x); x + 1))))
            end,
            body,
            observe = :(copy(events))
        )
        selection = select_joinpoints(body, @PCCallFunc(name, 1))
        @test length(selection.occurrences) == 1
        @test only(selection.occurrences).kind == :call
        undotted = Symbol(string(name)[2:end])
        @test isempty(select_joinpoints(body, @PCCallFunc(undotted)).occurrences)
        @test isempty(
            select_joinpoints(body, @PCCallFunc(nothing, 1) & Broadcasting()).occurrences
        )
        native = run_fixture(fixture)
        @test native.value == 2
        for (advice, tag) in ((before, :before), (with_args, :args), (around, :around))
            woven = run_fixture(
                fixture;
                transform = ex -> public_weave(
                    ex,
                    [Aspect(@PCCallFunc(name), advice)];
                    call_scope = :complete
                )
            )
            @test woven.exception === nothing
            @test woven.value == native.value
            @test woven.observation == [tag; native.observation]
        end
    end
    # Operators keep their dotted meaning, ASCII and Unicode alike.
    for (body, name) in (
        (:(xs .+ ys), :+),
        (:(xs .== ys), :(==)),
        (:(xs .⊕ ys), :⊕),
        (:(.!(xs)), :!),
        (:(f.(xs)), :f)
    )
        selection = select_joinpoints(body, @PCCallFunc(name) & Broadcasting())
        @test length(selection.occurrences) == 1
        @test isempty(select_joinpoints(body, @PCCallFunc(Symbol(".", name))).occurrences)
    end
end

@testset "The right side of a broadcast pipe is a broadcast call" begin
    init = quote
        events = Any[]
        f(x) = (push!(events, (:f, x)); x + 1)
        fs = [f]
        xs = [4, 9]
        bad = [4, -1]
    end
    before = @AdviceBefore(jp -> :(() -> push!(events, :before)))
    after = @AdviceAfterReturning(jp -> :(value -> push!(events, (:after, value))))
    throwing = @AdviceAfterThrowing(jp -> :(e -> push!(events, (:throwing, typeof(e)))))
    for (body, name) in ((:(xs .|> sqrt), :sqrt), (:(xs .|> f), :f), (:(xs .|> fs[1]), :fs))
        for pc in
            (@PCCallFunc(name), @PCCallFunc(name, 1), @PCCallFunc(name) & Broadcasting())
            selection = select_joinpoints(body, pc)
            @test length(selection.occurrences) == 1
            @test only(selection.occurrences).kind == :call
            index = AspectWeaver.Weaving.structure_index(body)
            @test length(AspectWeaver.Weaving.selected_occurrences(index, pc)) == 1
        end
        @test isempty(
            select_joinpoints(body, @PCCallFunc(name) & Broadcasting(false)).occurrences
        )
        # The pipe itself stays selectable with both operands.
        @test length(select_joinpoints(body, @PCCallFunc(:|>, 2)).occurrences) == 1
        fixture = (; init, body, observe = :(copy(events)))
        native = run_fixture(fixture)
        # Advice runs once around the whole broadcast, not once per element.
        for (advice, expected) in (
            (before, [:before; native.observation]),
            (after, [native.observation; [(:after, native.value)]])
        )
            woven = run_fixture(
                fixture;
                transform = ex -> public_weave(ex, [Aspect(@PCCallFunc(name), advice)])
            )
            @test woven.exception === nothing
            @test woven.value == native.value
            @test woven.observation == expected
        end
    end
    fixture = (; init, body = :(bad .|> sqrt), observe = :(copy(events)))
    native = run_fixture(fixture)
    woven = run_fixture(
        fixture;
        transform = ex -> public_weave(ex, [Aspect(@PCCallFunc(:sqrt), throwing)])
    )
    @test native.exception_type === DomainError
    @test woven.exception_type === native.exception_type
    @test woven.observation == [native.observation; [(:throwing, DomainError)]]
    # The ordinary pipe's right side stays an ordinary call.
    @test isempty(
        select_joinpoints(:(xs |> sqrt), @PCCallFunc(:sqrt) & Broadcasting()).occurrences
    )
    for advice in (
        @AdviceBeforeWithArgs(:typed, jp -> :((refs, info) -> nothing)),
        @AdviceAround(jp -> :(proceed -> proceed()))
    )
        @test_throws ArgumentError weave(
            :(xs .|> sqrt),
            [Aspect(@PCCallFunc(:sqrt), advice)]
        )
        diagnostics = WeaveDiagnostic[]
        output = weave(
            :(xs .|> sqrt),
            [Aspect(@PCCallFunc(:sqrt), advice)];
            strict = false,
            diagnostics
        )
        @test any(d -> d.kind == :unsupported, diagnostics)
        @test isequal(only(AspectWeaver.Weaving.top_statements(output)), :(xs .|> sqrt))
    end
    # Inside an outer broadcast the pipe fuses, so its right side cannot take Advice.
    @test_throws ArgumentError weave(
        :(identity.(xs .|> sqrt)),
        [Aspect(@PCCallFunc(:sqrt), before)]
    )
end
@testset "Advice keeps the argument shape that Base macros require" begin
    init = quote
        events = Any[]
        A = zeros(3)
    end
    before = @AdviceBefore(jp -> :(() -> push!(events, :before)))
    for (name, body, pc) in (
        ("@view", :(Base.@view A[1:2]), @PointcutReference(:A)),
        ("@simd", :(Base.@simd for i in eachindex(A)
            A[i] = i
        end), @PointcutFor()),
        ("@threads", :(Threads.@threads :static for i = 1:3
            A[i] = i
        end), @PointcutFor()),
        ("@kwdef", :(Base.@kwdef struct ShapedMacroKw
            a::Int = 1
        end), @PointcutStruct(:ShapedMacroKw))
    )
        fixture = (; init, body = Expr(:block, body), observe = :(copy(events)))
        @test run_fixture(fixture).exception === nothing
        err = try
            weave(fixture.body, [Aspect(pc, before)])
            nothing
        catch err
            err
        end
        @test err isa ArgumentError && occursin("argument of $name", err.msg)
        diagnostics = WeaveDiagnostic[]
        err = try
            weave(fixture.body, [Aspect(pc, before)]; strict = false, diagnostics)
            nothing
        catch err
            err
        end
        @test err isa ArgumentError
        @test any(d -> d.kind == :unsupported, diagnostics)
        # An aspect without Advice leaves the argument in place.
        output = weave(fixture.body, [Aspect(pc, AspectWeaver.Advices())])
        @test run_fixture((; fixture..., body = output)).exception === nothing
    end
    # The unqualified and module-qualified names refer to the same macros.
    for name in
        (Symbol("@view"), :(Base.$(Symbol("@view"))), GlobalRef(Base, Symbol("@view")))
        body = Expr(:macrocall, name, LineNumberNode(1), :(A[1:2]))
        @test_throws ArgumentError weave(
            Expr(:block, body),
            [Aspect(@PointcutReference(:A), before)]
        )
    end
    # A control-flow entry is checked before it is inserted.
    loop = :(Base.@simd for i in eachindex(A)
        A[i] = f(i)
    end)
    err = try
        weave(
            Expr(:block, loop),
            [Aspect(@PointcutCallFunction(:missing) & CFlow(@PointcutFor()), before)];
            call_scope = :complete
        )
        nothing
    catch err
        err
    end
    @test err isa ArgumentError && occursin("argument of @simd", err.msg)
    # Selections inside the argument keep working.
    for (body, value, calls) in (
        (:(collect(Base.@view A[identity(1):2])), [0.0, 0.0], 1),
        (quote
            Base.@simd for i in eachindex(A)
                A[i] = identity(i)
            end
            A
        end, [1.0, 2.0, 3.0], 3)
    )
        fixture = (; init, body, observe = :(copy(events)))
        native = run_fixture(fixture)
        woven = run_fixture(
            fixture;
            transform = ex ->
                public_weave(ex, [Aspect(@PointcutCallFunction(:identity), before)])
        )
        @test native.value == value
        @test woven.exception === nothing
        @test woven.value == native.value
        @test woven.observation == fill(:before, calls)
    end
    # Other macros take a block argument unchanged.
    fixture = (; init, body = :(Base.@inbounds A[1]), observe = :(copy(events)))
    woven = run_fixture(
        fixture;
        transform = ex -> public_weave(ex, [Aspect(@PointcutReference(:A), before)])
    )
    @test woven.exception === nothing
    @test woven.value == 0.0
    @test woven.observation == [:before]
end
@testset "Advice keeps the comprehension shape that @threads requires" begin
    # Only Julia versions whose @threads takes a comprehension are exercised.
    accepted = try
        macroexpand(@__MODULE__, :(Threads.@threads [i for i = 1:2]))
        true
    catch
        false
    end
    if !accepted
        @test_skip accepted
    else
        init = quote
            events = Threads.Atomic{Int}(0)
        end
        before = @AdviceBefore(jp -> :(() -> Threads.atomic_add!(events, 1)))
        generator = Aspect(PC(:generator), before)
        comprehensions = (
            (:([identity(i) for i = 1:4]), 4),
            (:(Int[identity(i) for i = 1:4]), 4),
            (:([identity(i) for i = 1:4 if isodd(i)]), 2),
            (:([identity(i + j) for i = 1:2 for j = 1:2]), 4),
            (:([identity(i + j) for i = 1:2, j = 1:2]), 4)
        )
        for schedule in (nothing, :static, :dynamic, :greedy),
            (comp, calls) in comprehensions

            loop =
                isnothing(schedule) ? :(Threads.@threads $comp) :
                :(Threads.@threads $(QuoteNode(schedule)) $comp)
            body = Expr(:block, loop)
            # Advice on the generator is refused at weave time, also with strict = false
            # and as a control-flow entry.
            for kwargs in (NamedTuple(), (; strict = false))
                err = try
                    weave(deepcopy(body), [generator]; kwargs...)
                    nothing
                catch err
                    err
                end
                @test err isa ArgumentError && occursin("@threads", err.msg)
                @test err isa ArgumentError && occursin("generator", err.msg)
                @test err isa ArgumentError && occursin("select an expression", err.msg)
            end
            entry = Aspect(@PointcutCallFunction(:missing) & CFlow(PC(:generator)), before)
            err = try
                weave(deepcopy(body), [entry]; call_scope = :complete)
                nothing
            catch err
                err
            end
            @test err isa ArgumentError && occursin("@threads", err.msg)
            # Expressions inside the body stay selectable and give the native values.
            fixture = (; init, body, observe = :(events[]))
            native = run_fixture(fixture)
            woven = run_fixture(
                fixture;
                transform = ex -> public_weave(
                    ex,
                    [Aspect(@PointcutCallFunction(:identity), before)]
                )
            )
            @test native.exception === nothing
            @test woven.exception === nothing
            @test sort(vec(woven.value)) == sort(vec(native.value))
            @test woven.observation == calls
        end
    end
end
@testset "A macro defined in the weaving call is checked at the latest world" begin
    before = @AdviceBefore(jp -> :(() -> nothing))
    shaped = Symbol("@view")
    # Defining the module and weaving in one call keeps the caller's world older
    # than the macro binding, as in a function that defines and weaves.
    function weave_after(define)
        scope = Core.eval(@__MODULE__, define)
        Core.eval(scope, :(const $shaped = $(getfield(Base, shaped))))
        body = Expr(:macrocall, GlobalRef(scope, shaped), LineNumberNode(1), :(A[1:2]))
        weave(Expr(:block, body), [Aspect(@PointcutReference(:A), before)])
    end
    # A binding to Base's macro keeps its argument shape.
    err = try
        weave_after(:(baremodule $(gensym(:ShapedAlias)) end))
        nothing
    catch err
        err
    end
    @test err isa ArgumentError && occursin("argument of @view", err.msg)
    # A user macro of the same name is not Base's, even where Base's is visible.
    function weave_own()
        scope = Core.eval(@__MODULE__, :(module $(gensym(:ShapedOwn)) end))
        Core.eval(scope, :(macro view(ex)
            esc(ex)
        end))
        body = Expr(:macrocall, GlobalRef(scope, shaped), LineNumberNode(1), :(A[1:2]))
        weave(Expr(:block, body), [Aspect(@PointcutReference(:A), before)])
    end
    @test weave_own() isa Expr
end


"""The Base calls that `ex`, a multi-`for` generator, lowers to: `:collect`,
`:typed_collect` or `:flatten` when the lowered top level returns
`collect(Flatten(Generator(...)))`, `collect(T, Flatten(...))` or `Flatten(...)`."""
function multi_for_lowering(ex)
    code = Meta.lower(Main, ex).args[1].code
    ret = code[end]
    ret isa Core.ReturnNode && ret.val isa Core.SSAValue || return nothing
    statement(v) = v isa Core.SSAValue ? code[v.id] : v
    calls(v, name) =
        Meta.isexpr(statement(v), :call) && statement(v).args[1] == GlobalRef(Base, name)
    flattens(v) =
        calls(v, :Flatten) &&
        length(statement(v).args) == 2 &&
        calls(statement(v).args[2], :Generator)
    result = statement(ret.val)
    flattens(ret.val) && return :flatten
    calls(ret.val, :collect) || return nothing
    length(result.args) == 2 && flattens(result.args[2]) && return :collect
    if length(result.args) == 3 && flattens(result.args[3])
        # The element type is evaluated before the generator is built.
        element = result.args[2]
        generator = statement(result.args[3]).args[2]
        element isa Core.SSAValue && element.id < generator.id && return :typed_collect
    end
    nothing
end

# The weaver rewrites multi-for generators where Julia lowers them to these shapes.
const MULTI_FOR_REWRITES =
    multi_for_lowering(:([i + j for i = 1:2 for j = 1:2])) === :collect &&
    multi_for_lowering(:(Int[i for i = 1:2 for j = 1:2])) === :typed_collect &&
    multi_for_lowering(:((i for i = 1:2 for j = 1:2))) === :flatten

count_flattens(ex) =
    ex isa Expr ? (ex.head === :flatten) + sum(count_flattens, ex.args; init = 0) : 0

function contains_head(ex, head)
    ex isa Expr || return false
    ex.head === head || any(a -> contains_head(a, head), ex.args)
end

@testset "Advice on multi-for generators keeps the Julia lowering" begin
    rewrites = MULTI_FOR_REWRITES
    @test AspectWeaver.Weaving.REWRITES_MULTI_FOR_GENERATORS === rewrites
    # Other shapes do not pass the check.
    for (ex, shape) in (
        (:([i for i = 1:2]), :collect),
        (:(Int[i for i = 1:2]), :typed_collect),
        (:((i for i = 1:2)), :flatten),
        (:(f(x)), :collect),
        (:([i + j for i = 1:2 for j = 1:2]), :flatten),
        (:(Int[i for i = 1:2 for j = 1:2]), :collect)
    )
        @test !AspectWeaver.Weaving.lowers_multi_for_to(ex, shape)
    end
    if rewrites
        @test multi_for_lowering(:(Int[i + j for i = 1:2 for j = 1:2])) === :typed_collect
        @test multi_for_lowering(:((i + j for i = 1:2 for j = 1:2))) === :flatten
        @test multi_for_lowering(:([i + j for i = 1:3 if isodd(i) for j = 1:i])) === :collect
    end
    init = quote
        events = Any[]
        r(tag, x) = (push!(events, tag); x)
        boom() = error("boom")
    end
    before = @AdviceBefore(jp -> :(() -> push!(events, :before)))
    outer = @PointcutXPath("//for[@comprehension][not(ancestor::for[@comprehension])]")
    middle = @PointcutXPath(
        "//for[@comprehension][.//for[@comprehension]][ancestor::for[@comprehension]]"
    )
    inner = @PointcutXPath("//for[@comprehension][not(.//for[@comprehension])]")
    tagged(tag) = Dict(
        :before =>
            @AdviceBefore(jp -> :(() -> push!(events, ($(QuoteNode(tag)), :before)))),
        :after =>
            @AdviceAfter(jp -> :(() -> push!(events, ($(QuoteNode(tag)), :after)))),
        :returning => @AdviceAfterReturning(
            jp -> :(v -> push!(events, ($(QuoteNode(tag)), :returning, nameof(typeof(v)))))
        ),
        :throwing => @AdviceAfterThrowing(
            jp -> :(e -> push!(events, ($(QuoteNode(tag)), :throwing, typeof(e))))
        ),
        :before_withargs => @AdviceBeforeWithArgs(
            :mutable,
            jp -> :(() -> push!(events, ($(QuoteNode(tag)), :before_withargs)))
        ),
        :after_withargs => @AdviceAfterWithArgs(
            :mutable,
            jp -> :(() -> push!(events, ($(QuoteNode(tag)), :after_withargs)))
        )
    )
    # Each multi-for generator with the single generators that Julia lowers it to.
    pairs = (
        (
            :([r(:body, i + j) for i in r(:outer, 1:2) for j in r(:inner, 1:i)]),
            :(collect(
                Base.Flatten(
                    (r(:body, i + j) for j in r(:inner, 1:i)) for i in r(:outer, 1:2)
                )
            ))
        ),
        (
            :(r(:T, Float64)[
                r(:body, i * j) for i in r(:outer, 1:3) for j in r(:inner, 1:i)
            ]),
            :(collect(
                r(:T, Float64),
                Base.Flatten(
                    (r(:body, i * j) for j in r(:inner, 1:i)) for i in r(:outer, 1:3)
                )
            ))
        ),
        (
            :([
                i + j for i in r(:outer, 1:3) if r(:filter, isodd(i)) for
                j in r(:inner, 1:i)
            ]),
            :(collect(
                Base.Flatten(
                    (i + j for j in r(:inner, 1:i)) for
                    i in r(:outer, 1:3) if r(:filter, isodd(i))
                )
            ))
        ),
        (
            :([i + j for i in r(:outer, 1:0) for j in r(:inner, 1:2)]),
            :(collect(
                Base.Flatten((i + j for j in r(:inner, 1:2)) for i in r(:outer, 1:0))
            ))
        ),
        (
            quote
                g = ((i, j) for i in r(:outer, 1:2) for j in r(:inner, i:2))
                push!(events, :built)
                (g isa Base.Iterators.Flatten{<:Base.Generator}, collect(g))
            end,
            quote
                g = Base.Flatten(((i, j) for j in r(:inner, i:2)) for i in r(:outer, 1:2))
                push!(events, :built)
                (g isa Base.Iterators.Flatten{<:Base.Generator}, collect(g))
            end
        ),
        (
            :([
                r(:body, i + j + k) for i in r(:outer, 1:2) for j in r(:middle, 1:2) for
                k in r(:inner, 1:j)
            ]),
            :(collect(
                Base.Flatten(
                    Base.Flatten(
                        (r(:body, i + j + k) for k in r(:inner, 1:j)) for
                        j in r(:middle, 1:2)
                    ) for i in r(:outer, 1:2)
                )
            ))
        ),
        (
            :([i + j for i in r(:outer, boom()) for j = 1:i]),
            :(collect(Base.Flatten((i + j for j = 1:i) for i in r(:outer, boom()))))
        ),
        (
            :([i + j for i in r(:outer, 1:2) for j in (i == 2 ? boom() : r(:inner, 1:i))]),
            :(collect(
                Base.Flatten(
                    (i + j for j in (i == 2 ? boom() : r(:inner, 1:i))) for
                    i in r(:outer, 1:2)
                )
            ))
        )
    )
    observe = :(copy(events))
    for (body, lowered) in pairs
        fixture = (; init, body = Expr(:block, body), observe)
        native = run_fixture(fixture)
        expected = run_fixture((; fixture..., body = Expr(:block, lowered)))
        @test isequal(native.value, expected.value)
        @test typeof(native.value) === typeof(expected.value)
        @test native.observation == expected.observation
        @test native.exception_type === expected.exception_type
        if rewrites
            # Advice on the outer generator runs once, when the generator is built, and
            # Advice on an inner generator runs each time the enclosing one iterates.
            selections = Any[[outer], [inner], [outer, inner]]
            count_flattens(body) > 1 &&
                append!(selections, Any[[middle], [outer, middle, inner]])
            for kind in keys(tagged(:outer)), pcs in selections
                aspects = [
                    Aspect(pc, tagged(pc === outer ? :o : pc === middle ? :m : :i)[kind]) for pc in pcs
                ]
                # Each outer or middle generator with Advice loses its `:flatten`.
                rewritten = count(pc -> pc === outer || pc === middle, pcs)
                @test count_flattens(weave(fixture.body, aspects)) ==
                      count_flattens(body) - rewritten
                woven = run_fixture(fixture; transform = ex -> weave(ex, aspects))
                reference = run_fixture(
                    (; fixture..., body = Expr(:block, lowered));
                    transform = ex -> weave(ex, aspects)
                )
                @test isequal(woven.value, reference.value)
                @test typeof(woven.value) === typeof(native.value)
                @test woven.observation == reference.observation
                @test woven.exception_type === native.exception_type
                @test filter(
                    e -> !(e isa Tuple && length(e) >= 2 && e[1] in (:o, :m, :i)),
                    woven.observation
                ) == native.observation
            end
            # The public setup/code API produces the same program.
            aspects =
                [Aspect(outer, tagged(:o)[:before]), Aspect(inner, tagged(:i)[:after])]
            public = run_fixture(fixture; transform = ex -> public_weave(ex, aspects))
            reference = run_fixture(
                (; fixture..., body = Expr(:block, lowered));
                transform = ex -> weave(ex, aspects)
            )
            @test isequal(public.value, reference.value)
            @test public.observation == reference.observation
            @test public.exception_type === native.exception_type
        end
    end
    if rewrites
        # The events, spelled out: Advice at construction, then iteration.
        body = :([r(:body, i + j) for i in r(:outer, 1:2) for j in r(:inner, 1:i)])
        fixture = (; init, body = Expr(:block, body), observe)
        woven_with(aspects) = run_fixture(fixture; transform = ex -> weave(ex, aspects))
        both = woven_with([
            Aspect(outer, tagged(:o)[:before]),
            Aspect(inner, tagged(:i)[:before])
        ])
        @test both.value == [2, 3, 4]
        @test both.observation == [
            (:o, :before),
            :outer,
            (:i, :before),
            :inner,
            :body,
            (:i, :before),
            :inner,
            :body,
            :body
        ]
        returning = woven_with([Aspect(outer, tagged(:o)[:returning])])
        @test returning.observation ==
              [:outer, (:o, :returning, :Generator), :inner, :body, :inner, :body, :body]
        typed = run_fixture(
            (;
                fixture...,
                body = :(r(:T, Float64)[i + j for i in r(:outer, 1:2) for j = 1:i])
            );
            transform = ex -> weave(ex, [Aspect(outer, tagged(:o)[:after])])
        )
        @test typed.value == [2.0, 3.0, 4.0] && typed.value isa Vector{Float64}
        @test typed.observation == [:T, :outer, (:o, :after)]
        lazy = run_fixture(
            (;
                fixture...,
                body = quote
                    g = (i + j for i in r(:outer, 1:2) for j in r(:inner, 1:i))
                    push!(events, :built)
                    collect(g)
                end
            );
            transform = ex -> weave(
                ex,
                [Aspect(outer, tagged(:o)[:before]), Aspect(inner, tagged(:i)[:after])]
            )
        )
        @test lazy.value == [2, 3, 4]
        @test lazy.observation ==
              [(:o, :before), :outer, :built, :inner, (:i, :after), :inner, (:i, :after)]
        throwing = run_fixture(
            (;
                fixture...,
                body = :([i + j for i in r(:outer, 1:2) for j in (i == 2 ? boom() : 1:i)])
            );
            transform = ex -> weave(
                ex,
                [
                    Aspect(outer, tagged(:o)[:throwing]),
                    Aspect(inner, tagged(:i)[:throwing])
                ]
            )
        )
        @test throwing.exception isa ErrorException
        @test throwing.observation == [:outer, (:i, :throwing, ErrorException)]
        # Around and control-flow entries are refused as on a single generator.
        for (multi, single) in (
            (:([i + j for i = 1:2 for j = 1:i]), :([i for i = 1:2])),
            (:([i + j + k for i = 1:2 for j = 1:2 for k = 1:j]), :([i for i = 1:2]))
        )
            for aspect in (
                Aspect(@PointcutGenerator(), @AdviceAround(jp -> :(f -> f()))),
                Aspect(
                    @PointcutCallFunction(:missing) & CFlow(@PointcutGenerator()),
                    before
                )
            )
                errors = map((multi, single)) do ex
                    try
                        weave(Expr(:block, ex), [aspect]; call_scope = :complete)
                        nothing
                    catch err
                        err
                    end
                end
                @test all(err -> err isa ArgumentError, errors)
                @test !occursin("multi-for", errors[1].msg)
                @test replace(errors[1].msg, r"AST position \([^)]*\)" => "") ==
                      replace(errors[2].msg, r"AST position \([^)]*\)" => "")
            end
        end
        # Only multi-for generators with Advice on their outer generators are rewritten.
        multi = Expr(:block, :([r(:body, i + j) for i in r(:outer, 1:2) for j = 1:i]))
        for (aspects, kept) in (
            ([Aspect(inner, before)], true),
            ([Aspect(@PointcutCallFunction(:r), before)], true),
            ([Aspect(outer, @AdviceNothing())], true),
            ([Aspect(outer, AspectWeaver.Advices())], true),
            ([Aspect(outer, before)], false)
        )
            out = weave(multi, aspects)
            @test contains_head(out, :flatten) == kept
            @test contains_head(out, :comprehension) == kept
        end
        single = Expr(:block, :([r(:body, i) for i in r(:outer, 1:2)]))
        @test contains_head(
            weave(single, [Aspect(@PointcutGenerator(), before)]),
            :comprehension
        )
        # Diagnostics record the outer generator as matched.
        diagnostics = WeaveDiagnostic[]
        weave(multi, [Aspect(outer, before)]; strict = false, diagnostics)
        @test !any(d -> d.kind == :unsupported, diagnostics)
        @test any(d -> d.kind == :matched && d.applied_count == 1, diagnostics)
    end
end


@testset "Advice keeps the generators that multi-for generators require" begin
    init = :(events = Any[])
    before = @AdviceBefore(jp -> :(() -> push!(events, :before)))
    bodies = (
        :([i + j for i = 1:2 for j = 1:2]),
        :(Float64[i * j for i = 1:3 for j = 1:i]),
        :(collect((i, j) for i = 1:2 for j = i:2)),
        :([i + j + k for i = 1:2 for j = 1:2 for k = 1:j]),
        :([i + j for i = 1:0 for j = 1:2])
    )
    for body in bodies
        fixture = (; init, body = Expr(:block, body), observe = :(copy(events)))
        native = run_fixture(fixture)
        @test native.exception === nothing
        # Julia versions whose lowering is not reproduced refuse the outer generator.
        if !MULTI_FOR_REWRITES
            err = try
                weave(fixture.body, [Aspect(@PointcutGenerator(), before)])
                nothing
            catch err
                err
            end
            @test err isa ArgumentError && occursin("multi-for generator", err.msg)
            diagnostics = WeaveDiagnostic[]
            err = try
                weave(
                    fixture.body,
                    [Aspect(@PointcutGenerator(), before)];
                    strict = false,
                    diagnostics
                )
                nothing
            catch err
                err
            end
            @test err isa ArgumentError
            @test any(d -> d.kind == :unsupported, diagnostics)
            # A control-flow entry is checked before it is inserted.
            entry = @PointcutXPath("//for[@comprehension][for[@comprehension]]")
            err = try
                weave(
                    fixture.body,
                    [Aspect(@PointcutCallFunction(:missing) & CFlow(entry), before)];
                    call_scope = :complete
                )
                nothing
            catch err
                err
            end
            @test err isa ArgumentError && occursin("multi-for generator", err.msg)
        end
        # An aspect without Advice leaves the generator in place.
        for advice in (@AdviceNothing(), AspectWeaver.Advices())
            woven = run_fixture(
                fixture;
                transform = ex -> weave(ex, [Aspect(@PointcutGenerator(), advice)])
            )
            @test woven.exception === nothing
            @test isequal(woven.value, native.value)
            @test typeof(woven.value) === typeof(native.value)
        end
    end
    # The innermost generator, the bodies and the ranges stay selectable.
    innermost = @PointcutXPath("//for[@comprehension][not(for[@comprehension])]")
    for (body, pc, calls) in (
        (:([identity(i) + j for i = 1:2 for j = 1:i]), @PointcutCallFunction(:identity), 3),
        (
            :([i + j for i = identity(1):2 for j = identity(1):i]),
            @PointcutCallFunction(:identity),
            3
        ),
        (:(Int[i + j for i = 1:3 for j = 1:i]), innermost, 3),
        (:(collect(i + j for i = 1:2 for j = 1:i)), innermost, 2),
        (:([i + j + k for i = 1:2 for j = 1:2 for k = 1:j]), innermost, 4),
        (:([i + j for i = 1:0 for j = 1:2]), innermost, 0)
    )
        fixture = (; init, body = Expr(:block, body), observe = :(copy(events)))
        native = run_fixture(fixture)
        woven = run_fixture(fixture; transform = ex -> weave(ex, [Aspect(pc, before)]))
        @test woven.exception === nothing
        @test isequal(woven.value, native.value)
        @test typeof(woven.value) === typeof(native.value)
        @test woven.observation == fill(:before, calls)
    end
    # A single generator keeps its Advice.
    fixture = (; init, body = :([i for i = 1:3]), observe = :(copy(events)))
    woven = run_fixture(
        fixture;
        transform = ex -> weave(ex, [Aspect(@PointcutGenerator(), before)])
    )
    @test woven.value == [1, 2, 3]
    @test woven.observation == [:before]
end


"""The order in which the lowered `ex`, a typed comprehension `ty()[... items() ...]`,
evaluates its type and its iterator: `:iterator_first` when `items` is evaluated before
`ty` without building a generator, `:type_first` when `ty` is evaluated first and passed
to `collect`, and `nothing` otherwise."""
function typed_comprehension_lowering(ex)
    code = Meta.lower(Main, ex).args[1].code
    # Julia 1.10 and 1.11 keep the names as symbols.
    names(st, name) = st === name || st == GlobalRef(Main, name)
    refers(st, name) =
        names(st, name) ||
        Meta.isexpr(st, :call) && !isempty(st.args) && names(st.args[1], name)
    calls(name) =
        any(st -> Meta.isexpr(st, :call) && st.args[1] == GlobalRef(Base, name), code)
    type = findfirst(st -> refers(st, :ty), code)
    iterator = findfirst(st -> refers(st, :items), code)
    (isnothing(type) || isnothing(iterator)) && return nothing
    iterator < type && !calls(:Generator) && !calls(:collect) && return :iterator_first
    type < iterator && calls(:collect) && return :type_first
    nothing
end

@testset "Advice on the generator of a typed comprehension keeps the evaluation order" begin
    order = typed_comprehension_lowering(:(ty()[i for i in items()]))
    filtered = typed_comprehension_lowering(:(ty()[i for i in items() if c(i)]))
    @test AspectWeaver.Weaving.TYPED_COMPREHENSION_ORDER ==
          (something(order, :unknown), something(filtered, :unknown))
    for ex in (:([i for i in items()]), :(f(x)), :(ty()[i for i = 1:2]))
        @test AspectWeaver.Weaving.typed_comprehension_order(ex) === :unknown
    end
    init = quote
        events = Any[]
        element = Ref{Any}(Int)
        r(tag, x) = (push!(events, tag); x)
        ty() = (push!(events, :type); element[])
        # The iterator changes the type that the type expression selects.
        items(n = 2) = (push!(events, :iter); element[] = Float64; 1:n)
        boom() = error("boom")
    end
    tagged = Dict(
        :before => @AdviceBefore(jp -> :(() -> push!(events, (:g, :before)))),
        :after => @AdviceAfter(jp -> :(() -> push!(events, (:g, :after)))),
        :returning => @AdviceAfterReturning(
            jp -> :(v -> push!(events, (:g, :returning, nameof(typeof(v)))))
        ),
        :throwing => @AdviceAfterThrowing(
            jp -> :(e -> push!(events, (:g, :throwing, typeof(e))))
        ),
        :before_withargs => @AdviceBeforeWithArgs(
            :mutable,
            jp -> :(() -> push!(events, (:g, :before_withargs)))
        ),
        :after_withargs => @AdviceAfterWithArgs(
            :mutable,
            jp -> :(() -> push!(events, (:g, :after_withargs)))
        )
    )
    advice_event(e) = e isa Tuple && !isempty(e) && e[1] === :g
    bodies = (
        :(ty()[r(:body, i) for i in items()]),
        :(ty()[r(:body, i + j) for i in items(), j in r(:inner, 1:2)]),
        :(ty()[i for i in items(0)]),
        :(ty()[i for i in Iterators.takewhile(<(3), items(4))]),
        :(ty()[(i, j) for (i, j) in zip(items(), 3:4)]),
        :(ty()[i for i in r(:iter, boom())]),
        :((boom(); ty())[i for i in items()]),
        :(ty()[i for i in items() if r(:filter, isodd(i))]),
        :(ty()[i + j for i in items() for j = 1:i]),
        :(ty()[(r(:body, i) for i in items())...]),
        :([r(:body, i) for i in items()])
    )
    observe = :(copy(events))
    for body in bodies
        fixture = (; init, body = Expr(:block, body), observe)
        native = run_fixture(fixture)
        for kind in keys(tagged)
            aspects = [Aspect(@PointcutGenerator(), tagged[kind])]
            woven = run_fixture(fixture; transform = ex -> weave(ex, aspects))
            @test isequal(woven.value, native.value)
            @test typeof(woven.value) === typeof(native.value)
            @test filter(!advice_event, woven.observation) == native.observation
            @test woven.exception_type === native.exception_type
        end
        # An aspect without Advice leaves a typed comprehension's generator as it is.
        direct =
            body.head === :typed_comprehension &&
            Meta.isexpr(body.args[end], :generator) &&
            !Meta.isexpr(body.args[end].args[end], :filter)
        for advice in (@AdviceNothing(), AspectWeaver.Advices())
            aspects = [Aspect(@PointcutGenerator(), advice)]
            out = weave(fixture.body, aspects)
            direct && @test Meta.isexpr(out.args[end].args[end], :generator)
            woven = run_fixture(fixture; transform = ex -> weave(ex, aspects))
            @test isequal(woven.value, native.value)
            @test typeof(woven.value) === typeof(native.value)
            @test woven.observation == native.observation
            @test woven.exception_type === native.exception_type
        end
    end
    # The events, spelled out.
    body = :(ty()[r(:body, i) for i in items()])
    fixture = (; init, body = Expr(:block, body), observe)
    woven_with(kinds...) = run_fixture(
        fixture;
        transform = ex ->
            weave(ex, [Aspect(@PointcutGenerator(), tagged[k]) for k in kinds])
    )
    native = run_fixture(fixture)
    @test native.value == [1.0, 2.0] && native.value isa Vector{Float64}
    if order === :iterator_first
        @test native.observation == [:iter, :type, :body, :body]
        before = woven_with(:before)
        @test before.value isa Vector{Float64}
        @test before.observation == [(:g, :before), :iter, :type, :body, :body]
        after = woven_with(:after, :returning)
        @test after.observation ==
              [:iter, (:g, :returning, :Generator), (:g, :after), :type, :body, :body]
    end
    # Positions inside the generator keep the comprehension native.
    for pc in (
        @PointcutCallFunction(:items),
        @PointcutCallFunction(:r),
        @PointcutCallFunction(:ty)
    )
        aspects = [Aspect(pc, tagged[:before])]
        woven = run_fixture(fixture; transform = ex -> weave(ex, aspects))
        @test isequal(woven.value, native.value)
        @test typeof(woven.value) === typeof(native.value)
        @test filter(!advice_event, woven.observation) == native.observation
        @test contains_head(weave(fixture.body, aspects), :typed_comprehension)
    end
    # Advice on both the type and the generator runs each where its expression runs.
    both = run_fixture(
        fixture;
        transform = ex -> weave(
            ex,
            [
                Aspect(@PointcutGenerator(), tagged[:before]),
                Aspect(
                    @PointcutCallFunction(:ty),
                    @AdviceBefore(jp -> :(() -> push!(events, (:t, :before))))
                )
            ]
        )
    )
    @test both.value isa Vector{Float64}
    @test filter(e -> !(e isa Tuple), both.observation) == native.observation
    order === :iterator_first &&
        @test both.observation == [(:g, :before), :iter, (:t, :before), :type, :body, :body]
    # The public setup/code API produces the same program.
    public = run_fixture(
        fixture;
        transform = ex ->
            public_weave(ex, [Aspect(@PointcutGenerator(), tagged[:before])])
    )
    @test public.value isa Vector{Float64}
    @test public.observation == woven_with(:before).observation
end

@testset "One-argument dotted operators are broadcast functions" begin
    init = quote
        events = Any[]
        t(tag, v) = (push!(events, tag); v)
        g(x) = (push!(events, (:g, x)); x + 10)
        f(x) = (push!(events, (:f, x)); x + 1)
        xs = [1, 2]
        ys = [3, 4]
        bad = [1, 2, 3]
    end
    before = @AdviceBefore(jp -> :(() -> push!(events, :before)))
    after = @AdviceAfterReturning(jp -> :(value -> push!(events, (:after, value))))
    throwing = @AdviceAfterThrowing(jp -> :(e -> push!(events, (:throwing, typeof(e)))))
    # Walk selection and the XML index agree, and both read `(.op)(...)` as `a .op b`.
    count_both(body, pc) = (
        length(select_joinpoints(body, pc).occurrences),
        length(
            AspectWeaver.Weaving.selected_occurrences(
                AspectWeaver.Weaving.structure_index(body),
                pc
            )
        )
    )
    for (body, name, argc, n) in (
        (:((.+)([1], [2])), :+, 2, 1),
        (:((.+)(xs, ys)), :+, 2, 1),
        (:((.-)(xs)), :-, 1, 1),
        (:((.+)((.+)(xs, ys), xs)), :+, 2, 2),
        (:(g.((.+)(xs, ys))), :+, 2, 1)
    )
        for pc in
            (@PCCallFunc(name), @PCCallFunc(name, argc), @PCCallFunc(name) & Broadcasting())
            @test count_both(body, pc) == (n, n)
            @test all(o -> o.kind == :call, select_joinpoints(body, pc).occurrences)
        end
        @test count_both(body, @PCCallFunc(name) & Broadcasting(false)) == (0, 0)
        @test count_both(body, @PCCallFunc(Symbol(".", name))) == (0, 0)
    end
    # A broadcast pipe called as a function selects its right side as `x .|> f` does.
    @test count_both(:((.|>)(xs, f)), @PCCallFunc(:f) & Broadcasting()) == (1, 1)
    @test count_both(:((.|>)(xs, f)), @PCCallFunc(:|>, 2)) == (1, 1)
    # The function value itself is not a call, and other dotted forms stay as they were.
    for body in (:((.+)), :(map((.+), xs, ys)), :((.+).(xs, ys)))
        @test count_both(body, @PCCallFunc(:+)) == (0, 0)
        @test weave(body) isa Expr
    end
    @test count_both(:(map((.+), xs, ys)), @PCCallFunc(:map)) == (1, 1)
    # Before and after Advice run once around the whole native broadcast.
    for body in (:((.+)(t(:a, xs), t(:b, ys))), :((.-)(t(:a, xs))), :((.|>)(xs, f)))
        name = body.args[1].args[1] === :|> ? :f : body.args[1].args[1]
        fixture = (; init, body, observe = :(copy(events)))
        native = run_fixture(fixture)
        for (advice, expected) in (
            (before, [:before; native.observation]),
            (after, [native.observation; [(:after, native.value)]])
        )
            woven = run_fixture(
                fixture;
                transform = ex -> public_weave(ex, [Aspect(@PCCallFunc(name), advice)])
            )
            @test woven.exception === nothing
            @test woven.value == native.value
            @test typeof(woven.value) === typeof(native.value)
            @test woven.observation == expected
        end
    end
    fixture = (; init, body = :((.+)(t(:a, xs), t(:b, bad))), observe = :(copy(events)))
    native = run_fixture(fixture)
    woven = run_fixture(
        fixture;
        transform = ex -> public_weave(ex, [Aspect(@PCCallFunc(:+), throwing)])
    )
    @test native.exception_type === DimensionMismatch
    @test woven.exception_type === native.exception_type
    @test woven.observation == [native.observation; [(:throwing, DimensionMismatch)]]
    # A call inside the outer broadcast fuses, as native lowering fuses it.
    @test AspectWeaver.Weaving.broadcast_selection_guards(:(g.((.+)(xs, ys)))).fused ==
          Set([(2, 1)])
    @test AspectWeaver.Weaving.broadcast_selection_guards(:((.+)((.+)(xs, ys), xs))).fused ==
          Set([(2,)])
    for body in (:(g.((.+)(xs, ys))), :((.+)(g.(xs), ys)))
        name = body.head === :. ? :+ : :g
        @test_throws ArgumentError weave(body, [Aspect(@PCCallFunc(name), before)])
    end
    fixture = (; init, body = :(f.((.+)(g.(xs), ys))), observe = :(copy(events)))
    native = run_fixture(fixture)
    woven = run_fixture(
        fixture;
        transform = ex -> public_weave(ex, [Aspect(@PCCallFunc(:f), before)])
    )
    @test woven.value == native.value
    @test woven.observation == [:before; native.observation]
    @test filter(x -> x isa Tuple, native.observation) ==
          [(:g, 1), (:f, 14), (:g, 2), (:f, 16)]
    # WithArgs and Around on a broadcast are refused as for `a .+ b`.
    for advice in (
        @AdviceBeforeWithArgs(:typed, jp -> :((refs, info) -> nothing)),
        @AdviceAround(jp -> :(proceed -> proceed()))
    )
        body = :((.+)(xs, ys))
        @test_throws ArgumentError weave(body, [Aspect(@PCCallFunc(:+), advice)])
        diagnostics = WeaveDiagnostic[]
        output = weave(body, [Aspect(@PCCallFunc(:+), advice)]; strict = false, diagnostics)
        @test any(d -> d.kind == :unsupported, diagnostics)
        @test isequal(only(AspectWeaver.Weaving.top_statements(output)), body)
    end
end

@testset "Independent macros keep ordinary joinpoints" begin
    pc = PC(:assignment; pattern = :x)
    for name in (Symbol("@enum"), Symbol("@info"), Symbol("@logmsg"), Symbol("@doc"))
        source =
            Expr(:macrocall, Expr(:., :Other, QuoteNode(name)), LineNumberNode(1), :(x = 1))
        @test length(select_joinpoints(source, pc).occurrences) == 1
    end
    source = :(Other.@__dot__ identity(1))
    advice = Aspect(
        PC(:call_function; pattern = :identity),
        @AdviceBefore(_ -> :(() -> nothing))
    )
    @test weave(source, [advice]) isa Expr
end

@testset "Macro declaration treatment follows known bindings" begin
    pc = PC(:assignment; pattern = :x)
    for (name, args, owners) in (
        (Symbol("@enum"), Any[:E, :(x=1)], (Base, Base.Enums)),
        (Symbol("@info"), Any["message", :(x=1)], (Base, Base.CoreLogging, Logging)),
        (
            Symbol("@logmsg"),
            Any[:Info, "message", :(x=1)],
            (Base, Base.CoreLogging, Logging)
        ),
        (Symbol("@doc"), Any["text", :(x=1)], (Core, Base))
    )
        foreign =
            Expr(:macrocall, Expr(:., :Other, QuoteNode(name)), LineNumberNode(1), args...)
        @test length(select_joinpoints(foreign, pc).occurrences) == 1
        for owner in owners
            for reference in (GlobalRef(owner, name), Expr(:., owner, QuoteNode(name)))
                source = Expr(:macrocall, reference, LineNumberNode(1), args...)
                @test isempty(select_joinpoints(source, pc).occurrences)
            end
        end
    end
    for expand_dot in (false, true)
        source = quote
            baremodule Other
            import Base
            macro __dot__(ex)
                Base.esc(ex)
            end
            end
            hits = Ref(0)
            value = Other.@__dot__ identity(1)
            (value, hits[])
        end
        advice = Aspect(
            PC(:call_function; pattern = :identity),
            @AdviceBefore(_ -> :(() -> (hits[] += 1)))
        )
        @test Core.eval(
            Module(),
            weave(source, [advice]; config = AspConfig(expand_dot_macro = expand_dot))
        ) == (1, 1)
    end
end

@testset "Typed generator advice preserves iterator-size effects before type evaluation" begin
    init = quote
        events = Symbol[]
        chosen = Ref{Any}(Int)
        fail_trait = Ref(false)
        struct TraceIter{S} end
        Base.IteratorSize(::Type{Base.Generator{TraceIter{S}, F}}) where {S, F} =
            error("typed comprehension must query the iterator trait")
        Base.IteratorSize(::Type{TraceIter{S}}) where S = begin
            push!(events, :trait)
            chosen[] = Float64
            fail_trait[] && error("trait failure")
            S()
        end
        Base.length(::TraceIter) = 2
        Base.size(::TraceIter) = (2,)
        Base.iterate(::TraceIter, s = 1) = s <= 2 ? (s, s + 1) : nothing
        items(S) = (push!(events, :iterator); TraceIter{S}())
        ty() = (push!(events, :type); chosen[])
    end
    advice = @AdviceBefore(_ -> :(() -> nothing))
    for trait in (:(Base.SizeUnknown), :(Base.HasLength), :(Base.HasShape{1})),
        failing in (false, true)

        body = quote
            fail_trait[] = $failing
            ty()[i for i in items($trait)]
        end
        fixture = (; init, body, observe = :(copy(events)))
        result = compare_fixture(
            fixture;
            transform = ex -> weave(ex, [Aspect(@PointcutGenerator(), advice)])
        )
        @test result.transformed.observation ==
              (failing ? [:iterator, :trait] : [:iterator, :trait, :type])
    end
    for body in (
        quote
            function local_type()
                T = Int
                (T = ty())[i for i in items(Base.SizeUnknown)]
                T
            end
            local_type()
        end,
        quote
            function return_type()
                (return :early)[i for i in items(Base.SizeUnknown)]
            end
            return_type()
        end
    )
        compare_fixture(
            (; init, body, observe = :(copy(events)));
            transform = ex -> weave(ex, [Aspect(@PointcutGenerator(), advice)])
        )
    end
end


@testset "Typed generator advice keeps the comprehension's scope, exits and lifetime" begin
    quiet = Aspect(@PointcutGenerator(), @AdviceBefore(_ -> :(() -> nothing)))
    woven(ex) = weave(ex, [quiet])
    for (body, expected) in (
        (:(function work()
            Int[x for x in (ys = 1:2)]
            @isdefined(ys)
        end), false),
        (:(function work()
            (T = Int)[x for x = 1:2]
            @isdefined(T)
        end), false),
        (:(function work()
            ys = 0
            result = Int[x for x in (ys = 1:2)]
            (result, ys)
        end), ([1, 2], 1:2)),
        (:(function work()
            T = Float64
            result = (T = Int)[x for x = 1:2]
            (result, T)
        end), ([1, 2], Int)),
        (:(function work()
            Int[x + length(ys) for x in (ys = 1:2)]
        end), [3, 4]),
        (:(function work()
            Int[x for x in (return :early)]
        end), :early),
        (:(function work()
            Int[x + y for x in (return :first), y = 1:2]
        end), :first),
        (:(function work()
            Int[x + y for x = 1:2, y in (return :second)]
        end), :second),
        (:(function work()
            Int[x + y for x in (p = 1:2), y in (q = 1:2)]
            (@isdefined(p), @isdefined(q))
        end), (false, false)),
        (:(function work()
            r = 0
            for i = 1:3
                Int[x for x in (i == 2 ? break : 1:2)]
                r = i
            end
            r
        end), 1),
        # Filtered and multi-`for` comprehensions are lowered through plain calls.
        (:(function work()
            Int[x for x in (ys = 1:2) if x > 0]
            @isdefined(ys)
        end), true),
        (:(function work()
            Int[y for x in (ys = 1:2) for y = 1:x]
            @isdefined(ys)
        end), true)
    )
        source = Expr(:block, body, :(work()))
        result = compare_fixture(
            (; init = :(nothing), body = source, observe = :(nothing));
            transform = woven
        )
        @test result.transformed.value == expected
    end
    top_level = quote
        Int[x for x in (ys = 1:2)]
        @isdefined(ys)
    end
    @test compare_fixture(
        (; init = :(nothing), body = top_level, observe = :(nothing));
        transform = woven
    ).transformed.value === false

    observed = Aspect(
        @PointcutGenerator(),
        @AdviceBefore(_ -> :(() -> push!(events, :before))) &
        @AdviceAfter(_ -> :(() -> push!(events, :after)))
    )
    for failing in (false, true)
        fixture = (;
            init = quote
                events = Symbol[]
                items() =
                    (push!(events, :iterator); $failing && error("iterator"); 1:2)
                ty() = (push!(events, :type); Int)
            end,
            body = :(ty()[i for i in items()]),
            observe = :(copy(events))
        )
        result = run_fixture(fixture; transform = ex -> weave(ex, [observed]))
        @test result.exception_type === (failing ? ErrorException : nothing)
        @test result.observation ==
              (failing ? [:before, :iterator, :after] : [:before, :iterator, :after, :type])
    end

    # Woven code that needs a literal generator keeps it.
    for (advice, expected) in (
        (@AdviceAppendFront(_ -> :(push!(events, sum([i for i = 1:2])))), [3]),
        (@AdviceRewrite((_, ex) -> Expr(:comprehension, ex)), [])
    )
        fixture = (;
            init = :(events = Int[]),
            body = :(Int[i for i = 1:2]),
            observe = :(copy(events))
        )
        result = run_fixture(
            fixture;
            transform = ex -> weave(ex, [Aspect(@PointcutGenerator(), advice)])
        )
        @test result.exception === nothing
        @test result.value == [1, 2]
        @test result.observation == expected
    end

    owner = Module(gensym(:TypedGeneratorLifetime))
    Core.eval(owner, quote
        references = WeakRef[]
        function make_values()
            values = zeros(UInt8, 4096)
            push!(references, WeakRef(values))
            values
        end
    end)
    # A binding added by evaluation is visible only from the latest world.
    bindings() = Set(Base.invokelatest(names, owner; all = true))
    before = bindings()
    source = quote
        UInt8[x for x in make_values()]
        nothing
    end
    for _ = 1:3
        @test Core.eval(owner, woven(deepcopy(source))) === nothing
    end
    @test all(setdiff(bindings(), before)) do name
        binding = Base.invokelatest(getfield, owner, name)
        binding isa DataType && binding <: Function
    end
    GC.gc(true)
    GC.gc(true)
    references = Base.invokelatest(getfield, owner, :references)
    @test length(references) == 3
    @test all(ref -> ref.value === nothing, references)
end

@testset "Do calls share dotted operator and pipe selection with ordinary calls" begin
    W = AspectWeaver.Weaving
    examples = (
        (:((.⊗)(values) do x
            ;x;
        end), :⊗, true, 1),
        (:(|>(consume) do ;
            7;
        end), :consume, false, 1),
        (:((.|>)(consume) do ;
            7;
        end), :consume, true, 1),
        (:(map(values) do x
            ;x;
        end), :map, false, 1),
        (:(apply(values; scale = 2) do x
            ;x;
        end), :apply, false, 1)
    )
    for (source, name, broadcast, expected) in examples
        call, callback = source.args
        ordinary = Expr(:call, call.args[1], callback, call.args[2:end]...)
        saved = deepcopy(source)
        for pc in (
            PC(:call_function),
            PC(:call_function; pattern = name),
            PC(:call_function; argc = 1),
            PC(:call_function; argc = 2),
            PC(:call_function) & Broadcasting(),
            PC(:call_function) & Broadcasting(false),
            PC(:call_function; pattern = name) & Broadcasting(broadcast)
        )
            call_signature(node) = (node.name, node.isparallel, length(node.arg_exprs))
            xml = W.structure_index(source)
            normal = W.structure_index(ordinary)
            selected = W.selected_occurrences(xml, pc)
            @test call_signature.(last.(selected)) ==
                  call_signature.(last.(W.selected_occurrences(normal, pc)))
            plan = W.WalkPlan()
            @test W.plan_pointcut!(plan, pc)
            walk = W.selected_occurrences(W.structure_index(source; plan), pc)
            @test first.(walk) == first.(selected)
            @test call_signature.(last.(walk)) == call_signature.(last.(selected))
            @test all(node -> node.full_expr == source, last.(selected))
        end
        @test length(
            select_joinpoints(source, PC(:call_function; pattern = name)).occurrences
        ) == expected
        @test source == saved
    end
    fixture(body) = (init = quote
        events = Symbol[]
        values = [1, 2]
        ⊗(f, x) = f(x)
        consume(f) = f()
    end, body, observe = :(copy(events)))
    before = @AdviceBefore(_ -> :(() -> push!(events, :before)))
    for (source, name, broadcast, _) in examples[1:3]
        pc = PC(:call_function; pattern = name) & Broadcasting(broadcast)
        native = run_fixture(fixture(source))
        woven = run_fixture(
            fixture(source);
            transform = ex -> public_weave(ex, [Aspect(pc, before)])
        )
        @test native.exception === nothing
        @test woven.exception === nothing
        @test woven.value == native.value
        @test woven.observation == [:before]
        @test woven.input_unchanged
    end
end


@testset "Dotted do calls retain broadcast advice and fusion boundaries" begin
    W = AspectWeaver.Weaving
    source = :((.⊗)([1, 2]) do x
        ;x;
    end)
    pc = PC(:call_function; pattern = :⊗)
    before = @AdviceBefore(_ -> :(() -> nothing))
    contextual = @AdviceBeforeWithArgs(:typed, _ -> :((refs, info) -> nothing))
    around = @AdviceAround(_ -> :(proceed -> proceed()))
    completed = @AdviceAfterCompletion(_ -> :(info -> nothing))
    @test W.broadcast_kind(source) === :call
    @test W.broadcast_kind(:(map([1, 2]) do x
        ;x;
    end)) === nothing
    for (selected, advice, message) in (
        (pc, contextual, "Broadcast operations do not support"),
        (pc, around, "Broadcast operations do not support"),
        (pc, completed, "AfterCompletion supports only call and execution joinpoints"),
        (pc & RuntimeIf(:active), before, "do not support broadcast calls"),
        (
            PC(:call_function; pattern = :absent) & CFlow(pc),
            before,
            "do not support broadcast calls"
        )
    )
        err = try
            weave(source, [Aspect(selected, advice)]; strict = true, call_scope = :complete)
            nothing
        catch err
            err
        end
        @test err isa ArgumentError && occursin(message, err.msg)
    end
    fused = Expr(:., :identity, Expr(:tuple, source))
    err = try
        weave(fused, [Aspect(pc, before)]; strict = true)
        nothing
    catch err
        err
    end
    @test err isa ArgumentError
    @test err isa ArgumentError && occursin("inner fused broadcast", err.msg)
end

@testset "Invoke macros retain each supported argument shape" begin
    before = @AdviceBefore(jp -> :(() -> push!(events, :before)))
    init = quote
        events = Symbol[]
        target(x::Integer) = x + 1
        mutable struct InvokeBox
            value::Int
        end
        obj = InvokeBox(3)
        arr = [4]
    end
    for macro_name in (Symbol("@invoke"), Symbol("@invokelatest"))
        for (argument, pc) in (
            (:(target(1::Integer)), PC(:call_function; pattern = :target)),
            (:(obj.value), PC(:reference_struct)),
            (:(arr[1]), PC(:reference_array)),
            (:(obj.value = 8), PC(:assignment_struct)),
            (:(arr[1] = 8), PC(:assignment_array))
        )
            body =
                Expr(:macrocall, GlobalRef(Base, macro_name), LineNumberNode(1), argument)
            fixture = (; init, body, observe = :((copy(events), obj.value, copy(arr))))
            native = run_fixture(fixture)
            @test native.exception === nothing
            for strict in (true, false)
                diagnostics = WeaveDiagnostic[]
                err = try
                    weave(body, [Aspect(pc, before)]; strict, diagnostics)
                    nothing
                catch err
                    err
                end
                @test err isa ArgumentError
                @test occursin("argument of $macro_name", sprint(showerror, err))
                @test any(d -> d.kind == :unsupported, diagnostics)
            end
            untouched = run_fixture(
                fixture;
                transform = ex -> weave(ex, [Aspect(pc, AspectWeaver.Advices())])
            )
            @test untouched.exception === nothing
            @test untouched.value == native.value
            macro_pc = PC(:macro_call; pattern = String(macro_name))
            wrapped = run_fixture(
                fixture;
                transform = ex -> weave(ex, [Aspect(macro_pc, before)])
            )
            @test wrapped.exception === nothing
            @test wrapped.value == native.value
            @test wrapped.observation == ([:before], native.observation[2:3]...)
        end
        for name in (macro_name, Expr(:., :Base, QuoteNode(macro_name)))
            body = Expr(:macrocall, name, LineNumberNode(1), :(target(1::Integer)))
            @test_throws ArgumentError weave(
                body,
                [Aspect(PC(:call_function; pattern = :target), before)]
            )
        end
        alias_scope = Module(gensym(:InvokeAlias))
        Core.eval(alias_scope, :(const $macro_name = $(getfield(Base, macro_name))))
        body = Expr(
            :macrocall,
            GlobalRef(alias_scope, macro_name),
            LineNumberNode(1),
            :(target(1::Integer))
        )
        @test_throws ArgumentError weave(
            body,
            [Aspect(PC(:call_function; pattern = :target), before)]
        )
        custom_scope = Module(gensym(:InvokeCustom))
        definition = :(macro own(ex)
            esc(ex)
        end)
        definition.args[1].args[1] = Symbol(String(macro_name)[2:end])
        Core.eval(custom_scope, definition)
        qualified = Expr(
            :macrocall,
            Expr(:., custom_scope, QuoteNode(macro_name)),
            LineNumberNode(1),
            :(target(1::Integer))
        )
        @test weave(qualified, [Aspect(PC(:call_function; pattern = :target), before)]) isa
              Expr
        for name in (GlobalRef(custom_scope, macro_name),)
            body = Expr(:macrocall, name, LineNumberNode(1), :(target(1::Integer)))
            result = Base.invokelatest(
                run_fixture,
                (; init, body, observe = :(copy(events)));
                transform = ex ->
                    weave(ex, [Aspect(PC(:call_function; pattern = :target), before)])
            )
            @test result.exception === nothing
            @test result.value == 2
            @test result.observation == [:before]
        end
    end
end
