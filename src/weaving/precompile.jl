precompile(structure_index, (Expr,))
precompile(extract, (Expr, Nothing, Int))
precompile(extract, (Expr, Expr, Int))
precompile(parse_ref, (Expr,))
precompile(parse_ref, (Symbol,))
precompile(to_xml, (FunctionCallNode,))
precompile(to_xml, (FunctionDefinitionNode,))

# Weave representative call/execution inputs while generating the package image, so
# the native code of the full pipeline is cached. Without it a fresh process spends
# several seconds compiling on its first weave. Generators here are package-local.
# Package loading must not depend on this optional workload: WithArgs call frames
# with non-literal operands run only on runtimes with a timing proof.
function precompile_workload()
    code = quote
        work(x, i; k = 1) = x + i + k
        function run(x)
            y = work(x, 1)
            z = work(x, 2; k = 3)
            y + z
        end
    end
    plain = @AdviceBefore(jp -> :(() -> nothing)) & @AdviceAfter(jp -> :(() -> nothing))
    weave(code, [Aspect(@PointcutCallFunction(:work), plain)]; call_scope = :complete)
    if call_timing_supported()
        withargs =
            @AdviceBeforeWithArgs(:mutable, jp -> :((refs, info) -> nothing)) &
            @AdviceAfterWithArgs(:typed, jp -> :((refs, info) -> nothing))
        weave(
            code,
            [Aspect(@PointcutCallFunction(:work), withargs)];
            call_scope = :complete
        )
    end
    execution = @AdviceBeforeWithArgs(:typed, jp -> :(info -> nothing))
    weave(code, [Aspect(@PointcutExecutionFunction(:work), execution)])
    # Loop bodies add deeper position tuples and typed argument/iteration nodes
    # that the straight-line workload does not compile.
    loop_body = quote
        checksum = seed
        for value in data
            checksum = work(state, value ⊻ checksum)
        end
        checksum
    end
    loop_code = :(function run_loop(state::UInt64, data::Vector{UInt64}, seed::UInt64)
        ;$loop_body;
    end)
    weave(loop_code, [Aspect(@PointcutCallFunction(:work), plain)]; call_scope = :complete)
    if call_timing_supported()
        for layout in (:mutable, :typed)
            advice =
                Advices(before = AdviceWithArgs(jp -> :((refs, info) -> nothing), layout))
            weave(
                loop_code,
                [Aspect(@PointcutCallFunction(:work), advice)];
                call_scope = :complete
            )
        end
    end
    # Indexing compiles per node, leaf and referer kind. A source with every common
    # syntax family and literal type keeps that out of a first real-source weave.
    syntax = quote
        module PrecompileSyntax
        struct Point
            x::Float64
            y
        end
        mutable struct Box{T}
            value::T
        end
        macro twice(e)
            esc(e)
        end
        const LIMIT = 10
        function scan(data, p::Point; scale = 1.5)
            total = 0
            (a, b) = (p.x, p.y)
            box = Box(data[1])
            box.value = data[end]
            data[1] += 1
            total += a * scale
            label = "point $(p.x) $('c') $(:sym)"
            for (i, v) in enumerate(data), w = 1:2
                if v > LIMIT && i != w
                    total = total + f(v)(w)
                elseif v isa Int
                    total -= g().h(v)
                end
            end
            squares = [v^2 for v in data if v > 0]
            doubled = map(data) do v
                2v
            end
            sums = data .+ squares
            sums .= abs.(sums)
            let z = squares[1]
                z += 1
            end
            try
                @twice total += length(label)
            catch err
                rethrow()
            end
            while total < 0
                total = -total
            end
            lambda = x -> x + 1
            p.x.y[1].z = data[2].w
            (first, box.value, rest...) = (data[1], f(1).g, data[2:end])
            data[i, 2].k += sizes[end].n
            h(a)(b)[1] = view(data, :)[2]
            println("$total", 'x', :q, 2.5, true, nothing, [1 2; 3 4], (k = 1,))
            # Literal leaf types each compile a visitor: hex, Float32, wide integers.
            flags = (0x01, 0x0001, 0x00000001, 0x0000000000000001, 1.0f0)
            wide = (
                170141183460469231731687303715884105727,
                0x0123456789abcdef0123456789abcdef
            )
            total < 0 && return
            total > 0 ? lambda(total) : nothing
        end
        end
    end
    # Index with the same callback type as weave, so its visitor is the cached one.
    # Weaving this syntax here slowed steady weaves, so it is only indexed.
    prepared = pre_weave(pwd(), true; copy = true)(syntax)
    context = DiagnosticContext(WeaveDiagnostic[], false, false, nothing)
    structure_index(
        Expr(:toplevel, top_statements(prepared; root = true)...);
        on_unsupported = ReportUnsupported(context)
    )
    # The walk index and each built-in predicate, as weaves without XPath select.
    pointcuts = (
        @PointcutCallFunction(:f),
        @PointcutCallFunction("g", 1) & Within(@PointcutExecutionFunction(nothing)),
        @PointcutExecutionFunction(:scan, [AAny()]) | @PointcutExecutionArrow(),
        @PointcutAssignment(:total) & Tagged(:hot),
        @PointcutAssignmentArray(nothing),
        @PointcutReferenceStruct(nothing),
        @PointcutUpdateAssignment(nothing),
        @PointcutFor() & NamePrefix("x"),
        @PointcutGenerator(),
        @PointcutModule(:PrecompileSyntax) & ModulePath((:PrecompileSyntax,)),
        @PointcutStruct(nothing)
    )
    plan = WalkPlan()
    foreach(pc -> plan_pointcut!(plan, pc), pointcuts)
    index = structure_index(
        Expr(:toplevel, top_statements(prepared; root = true)...);
        on_unsupported = ReportUnsupported(context),
        plan
    )
    queries = Dict{Any, Vector{Int}}()
    foreach(pc -> selected_ids!(index, pc, queries), pointcuts)
    # Reached only through dynamic dispatch or finalizers on the first weave.
    precompile(EzXML.finalize_node, (EzXML.Node,))
    precompile(append!, (Vector{Pair{String, String}}, Vector{Pair{String, String}}))
    precompile(Base.deepcopy_internal, (String, IdDict{Any, Any}))
    for name in (Symbol, Expr, Nothing),
        refs in (
            Vector{Any},
            Vector{Referer},
            Vector{IndexReferer},
            Vector{FieldReferer},
            Vector{TupleReferer},
            Vector{Unresolved}
        )

        pair = Tuple{name, refs}
        precompile(Base.indexed_iterate, (pair, Int))
        precompile(Base.indexed_iterate, (pair, Int, Int))
        precompile(getindex, (Vector{pair}, Int))
        precompile(Vector{pair}, (UndefInitializer, Int))
    end
    for V in (
        Vector{FunctionCallNode},
        Vector{ReferenceNode},
        Vector{AssignmentNode},
        Vector{Tuple{Symbol, Vector{Any}}},
        Vector{Tuple{Expr, Vector{Any}}},
        Vector{Tuple{Expr, Vector{IndexReferer}}},
        Vector{Tuple{Symbol, Vector{IndexReferer}}},
        Vector{Tuple{Symbol, Vector{FieldReferer}}}
    )
        precompile(iterate, (V,))
        precompile(iterate, (V, Int))
        precompile(length, (V,))
        precompile(eachindex, (V,))
        precompile(getindex, (V, Int))
    end
    frame = Tuple{Vector{Any}, Vector{Any}, Expr, Vector{Any}}
    precompile(Base.indexed_iterate, (frame, Int))
    precompile(Base.indexed_iterate, (frame, Int, Int))
    precompile(isempty, (Vector{EzXML.Node},))
    precompile(Base.vect, (Expr, Vararg{Expr}))
    # Calls written in user code: building aspects and calling weave with common keywords.
    for P in (
        PointcutAssignment,
        PointcutAssignmentMutable,
        PointcutCallFunction,
        PointcutExecutionFunction,
        PointcutExecutionSyntax,
        PointcutObject,
        PointcutSelector,
        PointcutXPath
    )
        precompile(Aspect, (P, Advices))
    end
    precompile(Base.vect, (Aspect,))
    precompile(Base.vect, (Aspect, Vararg{Aspect}))
    for keywords in (
        (:dir,),
        (:strict,),
        (:dir, :strict),
        (:call_scope,),
        (:diagnostics,),
        (:dir, :strict, :diagnostics),
        (:sym_prefix, :call_scope),
        (:diagnostics, :sym_prefix, :call_scope)
    )
        types = Dict(
            :dir => String,
            :strict => Bool,
            :call_scope => Symbol,
            :diagnostics => Vector{WeaveDiagnostic},
            :sym_prefix => Symbol
        )
        values = Tuple{(types[k] for k in keywords)...}
        NT = NamedTuple{keywords, values}
        precompile(Core.kwcall, (NT, typeof(weave), Expr, Vector{Aspect}))
        precompile(NamedTuple{keywords}, (values,))
    end
    for T in (QuoteNode, Symbol, Expr, Int, String, Char, Bool, Float64, Nothing, GlobalRef)
        precompile(syntax_key, (T,))
    end
    precompile(getindex, (Vector{Expr}, Int))
    precompile(|>, (Vector{Expr}, typeof(length)))
    # Vectors narrowed to a literal element type reach these helpers at run time.
    for T in (Bool, Char, String, Symbol, QuoteNode, Expr, Int, Float64, LineNumberNode)
        precompile(collect_as, (Type{T}, Vector{Any}))
        precompile(collect_as, (Type{T}, Vector{T}))
        precompile(
            Core.kwcall,
            (NamedTuple{(:context,), Tuple{Symbol}}, typeof(parse_arguments), Vector{T})
        )
    end
    precompile(collect_as, (Type{Tuple{Expr, Vector{IndexReferer}}}, Vector{Any}))
    nothing
end

ccall(:jl_generating_output, Cint, ()) == 1 && precompile_workload()
