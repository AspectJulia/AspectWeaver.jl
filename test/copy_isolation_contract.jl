const CopyIsolationW = AspectWeaver.Weaving

isdefined(@__MODULE__, :GeneratedNames) ||
    include(joinpath(@__DIR__, "support", "generated_names.jl"))

copy_isolation_hasaj(x) =
    x isa CopyIsolationW.AJNodeType ||
    x isa Expr && (x.head === :aj || any(copy_isolation_hasaj, x.args)) ||
    x isa AbstractArray && any(copy_isolation_hasaj, x) ||
    (x isa CopyIsolationW.IndexReferer || x isa CopyIsolationW.Unresolved) &&
    copy_isolation_hasaj(x.refexpr)

function copy_isolation_exprs!(acc::IdDict{Any, Nothing}, x)
    if x isa Expr
        acc[x] = nothing
        foreach(a -> copy_isolation_exprs!(acc, a), x.args)
    elseif x isa AbstractArray
        foreach(a -> copy_isolation_exprs!(acc, a), x)
    elseif x isa CopyIsolationW.IndexReferer || x isa CopyIsolationW.Unresolved
        copy_isolation_exprs!(acc, x.refexpr)
    end
    acc
end
copy_isolation_exprs(x) = copy_isolation_exprs!(IdDict{Any, Nothing}(), x)

# Fields checked for isolation between the index and its copies.
const COPY_ISOLATION_FIELDS = Dict{DataType, Tuple}(
    CopyIsolationW.FunctionCallNode => (:full_expr, :name, :referers, :arg_exprs),
    CopyIsolationW.AssignmentNode => (:full_expr, :referers, :value_expr),
    CopyIsolationW.ReferenceAssignmentNode => (:full_expr, :referers, :value_expr),
    CopyIsolationW.ReferenceNode => (:full_expr, :referers),
    CopyIsolationW.StdForNode => (:full_expr, :ranges, :body_expr),
    CopyIsolationW.GeneratorNode => (:full_expr, :ranges, :body_expr),
    CopyIsolationW.FunctionDefinitionNode => (:full_expr, :arg_exprs, :body_expr),
    CopyIsolationW.MacroDefinitionNode => (:full_expr, :body_expr),
    CopyIsolationW.ModuleNode => (:full_expr, :body_expr),
    CopyIsolationW.StructNode => (:full_expr, :body_expr),
    CopyIsolationW.MacroCallNode => (:full_expr,)
)

"""Skeleton that keeps every Expr and leaf object, to compare by identity later."""
copy_isolation_skeleton(x) =
    x isa Expr ? (x, x.head, map(copy_isolation_skeleton, x.args)) : x

function copy_isolation_unchanged(skeleton, x)
    if skeleton isa Tuple && length(skeleton) == 3 && skeleton[1] isa Expr
        object, head, args = skeleton
        x === object &&
            x.head === head &&
            length(x.args) == length(args) &&
            all(copy_isolation_unchanged(s, a) for (s, a) in zip(args, x.args))
    else
        skeleton === x
    end
end

"""Fresh Expr structure sharing leaves; unaffected by later mutation of `x`'s Exprs."""
copy_isolation_tree(x) = x isa Expr ? Expr(x.head, map(copy_isolation_tree, x.args)...) : x

function copy_isolation_same_tree(a, b)
    a isa Expr || b isa Expr || return isequal(a, b)
    a isa Expr && b isa Expr || return false
    a.head === b.head &&
        length(a.args) == length(b.args) &&
        all(copy_isolation_same_tree(x, y) for (x, y) in zip(a.args, b.args))
end

"""Canonical text of a syntax tree with generated names renamed (see test/support)."""
function copy_isolation_canon(x)
    names = GeneratedNames.Renamer()
    io = IOBuffer()
    function visit(v)
        if v isa Expr
            print(io, "(", v.head)
            for a in v.args
                print(io, " ")
                visit(a)
            end
            print(io, ")")
        elseif v isa Symbol
            print(io, ":", repr(GeneratedNames.rename(names, v)))
        elseif v isa QuoteNode
            print(io, "Q(")
            visit(v.value)
            print(io, ")")
        elseif v isa LineNumberNode
            print(io, "L", v.line, "@", v.file)
        elseif v isa GlobalRef
            print(io, "GR(", v.mod, ".", repr(GeneratedNames.rename(names, v.name)), ")")
        else
            print(io, typeof(v), "=", repr(v))
        end
    end
    visit(x)
    String(take!(io))
end

@testset "Copy isolation normalizer renames only generated names" begin
    for (label, a, b, same) in GeneratedNames.comparison_cases()
        @testset "$label" begin
            @test (copy_isolation_canon(a) == copy_isolation_canon(b)) == same
        end
    end
end

@testset "Rendered-text normalizer renames only generated names" begin
    for (label, a, b, same) in GeneratedNames.text_comparison_cases()
        @testset "$label" begin
            r = GeneratedNames.Renamer
            @test (
                GeneratedNames.rename_text(r(), a) == GeneratedNames.rename_text(r(), b)
            ) == same
        end
    end
end

copy_isolation_lines(x) =
    x isa LineNumberNode ? 1 : x isa Expr ? sum(copy_isolation_lines, x.args; init = 0) : 0

copy_isolation_occurrence_key(o) = (
    o.id,
    o.path,
    o.kind,
    o.expression_type,
    o.location.position,
    o.location.file,
    o.location.line,
    o.location.attributes
)

function copy_isolation_nodes(ex)
    index = CopyIsolationW.structure_index(ex)
    sort!([(id, pos, node) for (id, (pos, node)) in index.occurrences]; by = first)
end

copy_isolation_prepare(ex) = Expr(
    :toplevel,
    CopyIsolationW.top_statements(CopyIsolationW.pre_weave(pwd(), true)(ex))...
)

@testset "Copied node fields omit attribute nodes and internal :aj heads" begin
    prepared = copy_isolation_prepare(quote
        @attr t1 f(@attr t2 g(x::@attr(t3, Vector{Int})))
        function (@attr t4 Base.show)(io)
            io
        end
        @mymacro work(@attr t6 h(1))
        y::@attr(t7, Vector{Int}) = 1
        a[@attr(t8, k(1))] = 2
        (@attr t9 obj.field)[@attr(t10, m(2))] += 1
        v = q[@attr(t11, z(1))]
        (@attr t12 p(1)).fld(3)
        for i in @attr(t13, r(1))
        end
        [@attr(t14, s(x)) for x in @attr(t15, u(1))]
        module M
        struct S
            x::@attr(t16, Vector{Int})
        end
        macro mm(e)
            @attr t17 identity(e)
        end
        end
    end)
    @test copy_isolation_hasaj(prepared)
    nodes = copy_isolation_nodes(prepared)
    @test Set(typeof(n) for (_, _, n) in nodes) ⊇ Set([
        CopyIsolationW.FunctionCallNode,
        CopyIsolationW.FunctionDefinitionNode,
        CopyIsolationW.MacroCallNode,
        CopyIsolationW.AssignmentNode,
        CopyIsolationW.ReferenceAssignmentNode,
        CopyIsolationW.ReferenceNode,
        CopyIsolationW.StdForNode,
        CopyIsolationW.GeneratorNode,
        CopyIsolationW.ModuleNode,
        CopyIsolationW.StructNode,
        CopyIsolationW.MacroDefinitionNode
    ])
    referer_kinds = Set{DataType}()
    for (_, _, node) in nodes, field in COPY_ISOLATION_FIELDS[typeof(node)]
        @test !copy_isolation_hasaj(getproperty(node, field))
        if field === :referers
            union!(referer_kinds, typeof.(node.referers))
        end
    end
    @test CopyIsolationW.IndexReferer in referer_kinds
    @test CopyIsolationW.Unresolved in referer_kinds

    # Retained (uncopied) fields keep their metadata.
    definition =
        only(n for (_, _, n) in nodes if n isa CopyIsolationW.FunctionDefinitionNode)
    @test definition.name isa Expr
    @test definition.name.head === :.
    @test definition.name.args[1] === :Base
    @test definition.name.args[2] == QuoteNode(:show)
    @test definition.name.args[3] isa CopyIsolationW.AttributeNode
    @test definition.name.args[3].name === :t4
    macrocall = only(n for (_, _, n) in nodes if n isa CopyIsolationW.MacroCallNode)
    @test macrocall.name === Symbol("@mymacro")
    @test copy_isolation_hasaj(macrocall.args)
    @test copy_isolation_same_tree(macrocall.full_expr.args[3], :(work(h(1))))

    marker = CopyIsolationW.AttributeNode(:tag)
    aj(head, args...) = Expr(:aj, nothing, head, args...)
    inner = aj(:call, :g, marker, :x)
    call = CopyIsolationW.FunctionCallNode(
        aj(:call, aj(:curly, :F, marker, :T), inner, marker),
        aj(:curly, :F, marker, :T),
        CopyIsolationW.Referer[
            CopyIsolationW.IndexReferer(Any[aj(:call, :i, marker)]),
            CopyIsolationW.Unresolved(aj(:call, :base, marker))
        ],
        Any[inner],
        false,
        Any[]
    )
    @test copy_isolation_same_tree(call.full_expr, :(F{T}(g(x))))
    @test copy_isolation_same_tree(call.name, :(F{T}))
    @test copy_isolation_same_tree(only(call.arg_exprs), :(g(x)))
    @test copy_isolation_same_tree(only(call.referers[1].refexpr), :(i()))
    @test copy_isolation_same_tree(call.referers[2].refexpr, :(base()))
    body = aj(:block, aj(:call, :work, marker))
    constructed = Any[
        call,
        CopyIsolationW.AssignmentNode(
            aj(:(=), :y, aj(:call, :v, marker)),
            :y,
            CopyIsolationW.Referer[],
            aj(:call, :v, marker),
            Any[]
        ),
        CopyIsolationW.ReferenceAssignmentNode(
            aj(:(+=), aj(:ref, :a, aj(:call, :i, marker)), 1),
            :a,
            CopyIsolationW.Referer[CopyIsolationW.IndexReferer(Any[aj(:call, :i, marker)])],
            1,
            :+,
            Any[]
        ),
        CopyIsolationW.ReferenceNode(
            aj(:ref, :a, aj(:call, :i, marker)),
            :a,
            CopyIsolationW.Referer[CopyIsolationW.IndexReferer(Any[aj(:call, :i, marker)])],
            Any[]
        ),
        CopyIsolationW.StdForNode(
            aj(:for, aj(:(=), :i, aj(:call, :r, marker)), body),
            Any[aj(:(=), :i, aj(:call, :r, marker))],
            body,
            Any[]
        ),
        CopyIsolationW.GeneratorNode(
            aj(:generator, aj(:call, :s, marker), aj(:(=), :x, :xs)),
            Any[aj(:(=), :x, :xs)],
            aj(:call, :s, marker),
            Any[]
        ),
        CopyIsolationW.FunctionDefinitionNode(
            aj(:function, aj(:call, :f, aj(:(::), :x, :T)), body),
            :f,
            Any[aj(:(::), :x, aj(:curly, :V, marker))],
            body,
            Any[]
        ),
        CopyIsolationW.MacroDefinitionNode(
            aj(:macro, aj(:call, :m, :e), body),
            :m,
            body,
            Any[]
        ),
        CopyIsolationW.ModuleNode(aj(:module, true, :M, body), :M, true, body, Any[]),
        CopyIsolationW.StructNode(aj(:struct, false, :S, body), :S, false, body, Any[]),
        CopyIsolationW.MacroCallNode(
            aj(:macrocall, Symbol("@m"), nothing, aj(:call, :w, marker)),
            Symbol("@m"),
            Any[aj(:call, :w, marker)],
            Any[]
        )
    ]
    for node in constructed, field in COPY_ISOLATION_FIELDS[typeof(node)]
        @test !copy_isolation_hasaj(getproperty(node, field))
    end
    @test copy_isolation_same_tree(constructed[5].body_expr, :($(Expr(:block, :(work())))))
    @test copy_isolation_same_tree(only(constructed[7].arg_exprs), :(x::V{}))
    @test copy_isolation_same_tree(constructed[11].full_expr.args[3], :(w()))
end

@testset "Generator rewrites of joinpoint syntax stay isolated" begin
    leaf = [1, 2]
    source() = Expr(:block, Expr(:call, :outer, Expr(:call, :inner, 1), leaf))
    function rewrite(jp)
        full = jp.original_full_expr
        full.args[1] = :rewritten
        push!(full.args, :appended)
        for arg in jp.original_arg_exprs
            arg isa Expr && empty!(arg.args)
        end
        empty!(jp.original_arg_exprs)
        :(() -> nothing)
    end
    seen = Any[]
    observe(jp) =
        (push!(seen, copy_isolation_tree(jp.original_full_expr)); :(() -> nothing))
    expected = Dict(:inner => :(inner(1)), :outer => Expr(:call, :outer, :(inner(1)), leaf))
    for (mutated, observed) in ((:outer, :inner), (:inner, :outer)),
        reversed in (false, true)

        aspects = [
            Aspect(@PointcutCallFunction(mutated), @AdviceBefore(rewrite)),
            Aspect(@PointcutCallFunction(observed), @AdviceBefore(observe))
        ]
        reversed && reverse!(aspects)
        plain = [
            Aspect(@PointcutCallFunction(mutated), @AdviceBefore(_ -> :(() -> nothing))),
            Aspect(@PointcutCallFunction(observed), @AdviceBefore(observe))
        ]
        reversed && reverse!(plain)
        input = source()
        skeleton = copy_isolation_skeleton(input)
        empty!(seen)
        output = weave(input, aspects; sym_prefix = :isolated)
        @test copy_isolation_unchanged(skeleton, input)
        @test leaf == [1, 2]
        @test length(seen) == 1
        @test copy_isolation_same_tree(only(seen), expected[observed])
        empty!(seen)
        @test copy_isolation_canon(output) ==
              copy_isolation_canon(weave(source(), plain; sym_prefix = :isolated))

        context = prepare_inspection_context(source())
        selector = @PointcutCallFunction(nothing)
        selection = select_joinpoints(context, selector)
        master = [
            (id, copy_isolation_tree(node.full_expr), copy_isolation_tree(node.arg_exprs)) for (id, (_, node)) in getfield(context, :_index).occurrences
        ]
        empty!(seen)
        first_preview = preview_weave(context, plain; sym_prefix = :isolated)
        first_seen = copy(seen)
        empty!(seen)
        preview_weave(context, aspects; sym_prefix = :isolated)
        @test copy_isolation_same_tree(only(seen), expected[observed])
        empty!(seen)
        again = select_joinpoints(context, selector)
        @test copy_isolation_occurrence_key.(again.occurrences) ==
              copy_isolation_occurrence_key.(selection.occurrences)
        @test copy_isolation_same_tree(again.selection_input, selection.selection_input)
        second_preview = preview_weave(context, plain; sym_prefix = :isolated)
        @test length(seen) == length(first_seen) == 1
        @test copy_isolation_same_tree(only(seen), only(first_seen))
        @test copy_isolation_canon(second_preview.after) ==
              copy_isolation_canon(first_preview.after)
        @test copy_isolation_same_tree(context.selection_input, selection.selection_input)
        for (id, full, args) in master
            _, node = getfield(context, :_index).occurrences[id]
            @test copy_isolation_same_tree(node.full_expr, full)
            @test length(node.arg_exprs) == length(args)
            @test all(
                copy_isolation_same_tree(a, b) for (a, b) in zip(node.arg_exprs, args)
            )
        end
    end
end

@testset "Joinpoints at one position share parameter objects" begin
    seen = Any[]
    record(jp) = (push!(seen, jp); :(() -> nothing))
    source = :(
        begin
            outer(inner(1))
            2 |> piped
        end
    )
    weave(
        source,
        [
            Aspect(@PointcutCallFunction(:inner), @AdviceBefore(record)),
            Aspect(@PointcutCallFunction(:inner), @AdviceAfter(record))
        ]
    )
    @test length(seen) == 2
    for field in (:original_full_expr, :name, :referers, :original_arg_exprs)
        @test getfield(seen[1], field) === getfield(seen[2], field)
    end
    empty!(seen)
    weave(
        source,
        [
            Aspect(@PointcutCallFunction(:|>), @AdviceBefore(record)),
            Aspect(@PointcutCallFunction(:piped), @AdviceBefore(record))
        ]
    )
    @test length(seen) == 2
    @test seen[1].original_full_expr !== seen[2].original_full_expr
    @test isdisjoint(
        keys(copy_isolation_exprs(seen[1].original_full_expr)),
        keys(copy_isolation_exprs(seen[2].original_full_expr))
    )

    prepared = copy_isolation_prepare(quote
        f(g(1), h(2))
        y = q[1]
        a[i] += 1
        z = 2
        for k = 1:2
        end
        [x for x in xs]
        function run(x)
            x
        end
        macro mm(e)
            e
        end
        @mm call()
        module M
        struct S
            x
        end
        end
    end)
    nodes = copy_isolation_nodes(prepared)
    @test Set(typeof(n) for (_, _, n) in nodes) == Set(keys(COPY_ISOLATION_FIELDS))
    for (_, _, node) in nodes
        p1 = CopyIsolationW.to_joinpoint_param(node)
        p2 = CopyIsolationW.to_joinpoint_param(node)
        @test p1 === p2
        @test node.full_expr === p1.original_full_expr
        @test node.full_expr === node.full_expr
    end

    events = Any[]
    params = Any[]
    target = @PointcutCallFunction(:target)
    entry(label) = @AdviceBeforeWithArgs(
        jp -> (
            push!(params, jp);
            :((context...) ->
                    push!(events, ($(QuoteNode(label)), last(context).args...)))
        )
    )
    after(label) = @AdviceAfterWithArgs(
        jp -> (
            push!(params, jp);
            :((context...) ->
                    push!(events, ($(QuoteNode(label)), last(context).args...)))
        )
    )
    result = run_fixture(
        (
            init = :(events = Any[]; target(x) = x + 1),
            body = Expr(:block, :(target(2))),
            observe = :(copy(events))
        );
        transform = ex -> public_weave(
            ex,
            [Aspect(target & CFlow(target), entry(:flow)), Aspect(target, after(:after))];
            call_scope = :complete
        )
    )
    @test result.exception === nothing
    @test result.value == 3
    @test result.observation == [(:flow, 2), (:after, 2)]
    @test length(params) == 2
    @test params[1].original_full_expr === params[2].original_full_expr
    @test params[1].original_arg_exprs === params[2].original_arg_exprs
end

@testset "Line removal on preview output does not reach the context" begin
    code = quote
        function work(x)
            y = x + 1
            y
        end
        work(1)
    end
    context = prepare_inspection_context(code)
    embed = Aspect(
        @PointcutExecutionFunction(:work),
        @AdviceBefore(jp -> :(() -> $(jp.original_body_expr)))
    )
    occurrences = getfield(context, :_index).occurrences
    node_lines() = sort([
        (
            id,
            copy_isolation_lines(node.full_expr),
            hasproperty(node, :body_expr) ? copy_isolation_lines(node.body_expr) : 0
        ) for (id, (_, node)) in occurrences
    ])
    input_lines = copy_isolation_lines(context.selection_input)
    master_input_lines = copy_isolation_lines(getfield(context, :_input))
    lines_before = node_lines()
    @test input_lines > 0
    @test any(entry -> entry[3] > 0, lines_before)
    outputs = String[]
    renders = String[]
    for _ = 1:3
        preview = preview_weave(context, [embed]; sym_prefix = :isolated)
        @test copy_isolation_lines(preview.selection_input) == input_lines
        push!(outputs, copy_isolation_canon(preview.after))
        push!(
            renders,
            GeneratedNames.rename_text(
                GeneratedNames.Renamer(),
                sprint(io -> render_preview(io, preview))
            )
        )
        @test copy_isolation_lines(context.selection_input) == input_lines
        @test copy_isolation_lines(getfield(context, :_input)) == master_input_lines
        @test node_lines() == lines_before
    end
    @test allequal(outputs)
    @test allequal(renders)
end

@testset "Index XML attributes for attribute-tagged syntax" begin
    inputs = Any[
        :(@attr t1 f(@attr t2 g(x::@attr(t3, Vector{Int})))),
        :(f(@attr(t1, g(xs))...; k = @attr(t2, h(1)), m...)),
        :((@attr t1 Vector{Int})(x)),
        :(y::@attr(t1, Vector{Int}) = 1),
        :((a, b::@attr(t1, Vector{Int})) = (1, 2)),
        :(
            function g(
                x::@attr(t1, Vector{Int}),
                y = @attr(t2, h(1));
                k::@attr(t3, Vector{Int}) = 2
            ) end
        ),
        :(function g2(@attr(t1, x::Int), @attr(t2, ys...)) end),
        :(f(@attr(t1, x::Int), @attr(t2, ys...))),
        Expr(
            :call,
            :f,
            Expr(:parameters, CopyIsolationW.appendmeta(:t2, Expr(:kw, :k, 1))),
            CopyIsolationW.appendmeta(:t1, Expr(:(...), :xs)),
            2
        ),
        Expr(:for, CopyIsolationW.appendmeta(:t1, :(i = 1:3)), Expr(:block)),
        Expr(:generator, :x, CopyIsolationW.appendmeta(:t1, :(x = xs))),
        :((@attr t1 obj.field)[1] = 2),
        :(@attr(t1, obj.field) += 1),
        :(@attr t1 f(@attr(t2, x::Int)...)),
        :(@generated function gen(x)
            :(x)
        end),
        :(function opt(x)
            if @generated
                :(x)
            else
                x
            end
        end)
    ]
    signature(name, args...) =
        "<function name=\"$name\" argcount=\"$(length(args))\"" * join(
            " arg$(i)_kind=\"$kind\" arg$(i)_name=\"$arg\" arg$(i)_hasname=\"true\"" *
            " arg$(i)_type=\"$type\"" *
            " arg$(i)_variadic=\"$variadic\" arg$(i)_default=\"$default\"" for
            (i, (kind, arg, type, variadic, default)) in enumerate(args)
        )
    vector_int = "curly(s:Vector,s:Int)"
    expected = [
        "<call name=\"f\" argc=\"1\" attr=\"t1\" _ajid=\"1\"><call name=\"g\" argc=\"1\" attr=\"t2\" _ajid=\"2\"/></call>",
        "<call name=\"f\" _ajid=\"1\"><call name=\"h\" argc=\"1\" attr=\"t2\" _ajid=\"2\"/><call name=\"g\" argc=\"1\" attr=\"t1\" _ajid=\"3\"/></call>",
        "<call name=\"Vector{Int}\" argc=\"1\" _ajid=\"1\"/>",
        "<assign type=\"$vector_int\" name=\"y\" _ajid=\"1\"/>",
        "<assign name=\"a\" ref=\"(%,)\" _ajid=\"1\"/><assign type=\"$vector_int\" name=\"b\" ref=\"(,%)\" _ajid=\"2\"/>",
        signature(
            "g",
            ("normal", "x", vector_int, false, false),
            ("normal", "y", "", false, true),
            ("kw", "k", vector_int, false, true)
        ) * " _ajkeywords=\";|k|false|true|$vector_int;\" _ajid=\"1\"/>",
        signature(
            "g2",
            ("normal", "x", "s:Int", false, false),
            ("normal", "ys", "", true, false)
        ) * " _ajid=\"1\"/>",
        "<call name=\"f\" _ajid=\"1\"/>",
        "<call name=\"f\" _ajid=\"1\"/>",
        "<for iterc=\"1\" _ajid=\"1\"><call name=\":\" argc=\"2\" _ajid=\"2\"/></for>",
        "<for iterc=\"1\" comprehension=\"true\" _ajid=\"1\"/>",
        "<assign name=\"obj\" ref=\"%.field[]\" _ajid=\"1\"><ref name=\"obj\" ref=\"%.field\" _ajrefkind=\"field\" attr=\"t1\" _ajid=\"2\"/></assign>",
        "<assign op=\"+\" name=\"obj\" ref=\"%.field\" _ajid=\"1\"/>",
        "<call name=\"f\" attr=\"t1\" _ajid=\"1\"/>",
        "<macrocall name=\"@generated\" _ajid=\"1\">" *
        signature("gen", ("normal", "x", "", false, false)) *
        " _ajid=\"2\"/></macrocall>",
        signature("opt", ("normal", "x", "", false, false)) *
        " _ajid=\"1\"><macrocall name=\"@generated\" _ajid=\"2\"/></function>"
    ]
    @test length(inputs) == length(expected)
    for (ex, xml) in zip(inputs, expected)
        prepared = copy_isolation_prepare(deepcopy(ex))
        index = CopyIsolationW.structure_index(prepared; on_unsupported = (e, l) -> nothing)
        # Source positions (E28) depend on where this file lives; compare the rest.
        text = replace(string(index.doc), r" _ajfile=\"[^\"]*\" _ajline=\"[0-9]+\"" => "")
        @test text ==
              "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<joinpoint>$xml</joinpoint>\n"
    end
end

@testset "Copied fields are independent and keep their element types" begin
    prepared = copy_isolation_prepare(quote
        f(g(1), h(2))
        f(1, x)
        s(x)
        F{T}(x)
        a[k(1), 2] = 3
        y = q[1]
        w = p(1).fld[2]
        for i = 1:2, j = 3:4
            body(i, j)
        end
        [x for x in xs]
        function g(x::Int, y)
            x + y
        end
        function io_only(io)
            io
        end
        h(x) = x
        macro mm(e)
            e
        end
        @mm call(1)
        module M
        struct S
            x
        end
        end
    end)
    input_exprs = copy_isolation_exprs(prepared)
    nodes = copy_isolation_nodes(prepared)
    owners = IdDict{Any, Any}()
    shared = Any[]
    for (id, _, node) in nodes
        fields = COPY_ISOLATION_FIELDS[typeof(node)]
        for field in fields
            for ex in keys(copy_isolation_exprs(getproperty(node, field)))
                haskey(input_exprs, ex) && push!(shared, (id, field, :input))
                previous = get(owners, ex, nothing)
                isnothing(previous) || push!(shared, (id, field, previous))
                owners[ex] = (id, field)
            end
        end
    end
    @test isempty(shared)

    function only_node(xpath)
        index = CopyIsolationW.structure_index(prepared)
        last(only(CopyIsolationW.selected_occurrences(index, xpath)))
    end
    @test typeof(only_node("//call[@name='f'][@argc='2'][call]").arg_exprs) == Vector{Expr}
    @test typeof(only_node("//call[@name='f'][not(call)]").arg_exprs) == Vector{Any}
    @test typeof(only_node("//call[@name='s']").arg_exprs) == Vector{Symbol}
    @test typeof(only_node("//call[@name='k']").arg_exprs) == Vector{Int}
    @test typeof(only_node("//call[@name='F{T}']").name) == Expr
    for (_, _, node) in nodes
        hasproperty(node, :referers) &&
            @test typeof(node.referers) == Vector{CopyIsolationW.Referer}
        hasproperty(node, :ranges) && @test typeof(node.ranges) == Vector{Expr}
        node isa CopyIsolationW.GeneratorNode ||
            !hasproperty(node, :body_expr) ||
            @test node.body_expr isa Expr
    end
    assign = only_node("//assign[@name='a']")
    index_ref = only(r for r in assign.referers if r isa CopyIsolationW.IndexReferer)
    @test typeof(index_ref.refexpr) == Vector{Any}
    reference = only_node("//ref[@name='q']")
    @test typeof(only(reference.referers).refexpr) == Vector{Int}
    @test typeof(only_node("//function[@name='g']").arg_exprs) == Vector{Any}
    @test typeof(only_node("//function[@name='io_only']").arg_exprs) == Vector{Symbol}
    @test only_node("//for[not(@comprehension)]").ranges |> length == 2
end

@testset "Isbits vectors copy through the shared table" begin
    copy_with(x, stackdict = IdDict{Any, Any}()) =
        CopyIsolationW.syntax_deepcopy_internal(x, stackdict)
    ints = collect(1:5)
    stackdict = IdDict{Any, Any}()
    copied = copy_with(ints, stackdict)
    @test copied == ints && typeof(copied) == Vector{Int} && copied !== ints
    @test copy_with(ints, stackdict) === copied
    copied[1] = 0
    @test ints[1] == 1
    pair = copy_with((ints, Any[ints, :(f(1))]))
    @test pair[1] === pair[2][1] && pair[1] !== ints
    @test typeof(pair[2]) == Vector{Any} && pair[2][2] == :(f(1))
    exprs = [:(a(1)), :(b(2))]
    copied_exprs = copy_with(exprs)
    @test copied_exprs == exprs && typeof(copied_exprs) == Vector{Expr}
    @test all(copied_exprs[i] !== exprs[i] for i in eachindex(exprs))
end

@testset "Expr argument vectors preserve backing-storage aliases" begin
    for reverse_order in (false, true)
        expr = :(f(1))
        matrix = reshape(expr.args, 2, 1)
        input = Expr(:tuple, (reverse_order ? (matrix, expr) : (expr, matrix))...)
        for copier in (
            x -> CopyIsolationW.expr_deepcopy(x, IdDict{Any, Any}()),
            x -> preview_weave(x, Aspect[]).rawinput
        )
            copied = copier(input)
            ex = only(filter(x -> x isa Expr, copied.args))
            mat = only(filter(x -> x isa Matrix, copied.args))
            expected = deepcopy(input)
            expected_ex = only(filter(x -> x isa Expr, expected.args))
            expected_mat = only(filter(x -> x isa Matrix, expected.args))
            ex.args[2] = expected_ex.args[2] = 9
            @test mat[2] == expected_mat[2]
            @test expr.args[2] == matrix[2] == 1
        end
    end
    cyclic = Expr(:tuple)
    push!(cyclic.args, cyclic)
    copied = CopyIsolationW.expr_deepcopy(cyclic, IdDict{Any, Any}())
    @test copied !== cyclic && only(copied.args) === copied
end

@testset "AST copies honor specialized container deepcopy methods" begin
    scope = Module()
    Core.eval(
        scope,
        quote
            struct Payload
                data::Vector{Int}
            end
            vector = Payload[Payload([1])]
            dict = Dict(:value => Payload([1]))
            function Base.deepcopy_internal(xs::Vector{Payload}, memo::IdDict)
                get!(memo, xs) do
                    [Payload([2]) for _ in xs]
                end
            end
            function Base.deepcopy_internal(xs::Dict{Symbol, Payload}, memo::IdDict)
                get!(memo, xs) do
                    Dict(k => Payload([3]) for k in keys(xs))
                end
            end
        end
    )
    for container in (:vector, :dict)
        value = getfield(scope, container)
        source = Expr(:call, :identity, value)
        expected = Base.invokelatest(deepcopy, source).args[2]
        actual = Base.invokelatest(preview_weave, source, Aspect[]).rawinput.args[2]
        item(x) = container === :vector ? x[1].data : x[:value].data
        @test item(actual) == item(expected)
        @test item(value) == [1]
    end
end

@testset "Specialized copies can keep a Module and isolate its data" begin
    scope = Module()
    Core.eval(
        scope,
        quote
            struct Owned
                data::Vector{Int}
                owner::Module
            end
            function Base.deepcopy_internal(xs::Vector{Owned}, memo::IdDict)
                get!(memo, xs) do
                    [Owned(Base.deepcopy_internal(x.data, memo), x.owner) for x in xs]
                end
            end
            value = [Owned([1], Main)]
            Base.deepcopy_internal(::Dict{Symbol, Owned}, ::IdDict) =
                error("deepcopy of Modules not supported")
            broken = Dict(:key => only(value))
            function Base.deepcopy_internal(xs::Dict{Int, Owned}, memo::IdDict)
                memo[xs[1].data] = Int[]
                Base.deepcopy_internal(xs[1].owner, memo)
            end
            refused = Dict(1 => only(value))
        end
    )
    value = Base.invokelatest(getfield, scope, :value)
    input = Expr(:tuple, value, value)
    context = Base.invokelatest(prepare_inspection_context, input)
    preview = Base.invokelatest(preview_weave, input, Aspect[])
    for result in (preview.rawinput, Base.invokelatest(getproperty, context, :rawinput))
        xs = result.args[1]
        @test xs === result.args[2] && xs !== value
        @test xs[1].owner === Main
        xs[1].data[1] = 9
        @test value[1].data == [1]
    end
    value[1].data[1] = 2
    @test Base.invokelatest(getproperty, context, :rawinput).args[1][1].data == [1]
    broken = Base.invokelatest(getfield, scope, :broken)
    @test_throws ErrorException("deepcopy of Modules not supported") Base.invokelatest(
        preview_weave,
        Expr(:tuple, broken),
        Aspect[]
    )
    refused = Base.invokelatest(getfield, scope, :refused)
    source = Expr(:tuple, refused, value[1].data)
    copied = Base.invokelatest(preview_weave, source, Aspect[]).rawinput
    @test copied.args[1] === refused
    @test copied.args[2] == [2] && copied.args[2] !== value[1].data
end

@testset "Later deepcopy methods invalidate the container fast path" begin
    scope = Module()
    Core.eval(scope, quote
        struct LaterPayload
            data::Vector{Int}
        end
        value = [LaterPayload([1])]
    end)
    value = Base.invokelatest(getfield, scope, :value)
    input = Expr(:tuple, value, value)
    before = Base.invokelatest(preview_weave, input, Aspect[]).rawinput
    @test before.args[1][1].data == [1]
    @test before.args[1] === before.args[2] && before.args[1] !== value
    Core.eval(
        scope,
        quote
            function Base.deepcopy_internal(xs::Vector{LaterPayload}, memo::IdDict)
                get!(memo, xs) do
                    [LaterPayload([9]) for _ in xs]
                end
            end
        end
    )
    after = Base.invokelatest(preview_weave, input, Aspect[]).rawinput
    @test after.args[1][1].data == [9]
    @test after.args[1] === after.args[2] && after.args[1] !== value
    @test value[1].data == [1]
end


@testset "Module detection follows SimpleVector elements without sharing mutable children" begin
    W = AspectWeaver.Weaving
    for payload in
        (Core.svec(Main), Ref(Core.svec(Main)), (nested = Core.svec(Core.svec(Main)),))
        source = Expr(:call, GlobalRef(Base, :identity), QuoteNode(payload))
        @test Core.eval(Main, source) === payload
        @test W.holds_module(payload, Base.IdSet{Any}(), Base.IdSet{Any}())
        output = weave(source)
        @test output !== source
        @test Core.eval(Main, output) === payload
        @test source.args[2].value === payload
    end
    child = [1, 2]
    payload = Core.svec(child, child)
    source = Expr(:call, GlobalRef(Base, :identity), QuoteNode(payload))
    first_copy = Core.eval(Main, weave(source))
    second_copy = Core.eval(Main, weave(source))
    @test first_copy !== payload
    @test first_copy[1] === first_copy[2]
    @test first_copy[1] !== child
    @test second_copy[1] !== first_copy[1]
    push!(first_copy[1], 3)
    @test first_copy[2] == [1, 2, 3]
    @test child == second_copy[1] == [1, 2]
end

@testset "Nested statement blocks preserve scope and preparation boundaries" begin
    nest(ex, depth) = foldl((node, _) -> Expr(:block, node), 1:depth; init = ex)
    for depth in (1, 32, 128)
        source = nest(:(identity(7)), depth)
        original = deepcopy(source)
        prepared =
            CopyIsolationW.prepare_source(source, pwd(), CopyIsolationW.aj_macros_to_expand)
        @test prepared == source
        @test source == original
        @test CopyIsolationW.top_statements(prepared) == [:(identity(7))]
        @test Core.eval(Module(gensym(:Nested)), weave(source, Aspect[])) == 7

        local_body = :(
            begin
                local x = 2
                x
            end
        )
        scoped = nest(local_body, depth)
        @test CopyIsolationW.top_statements(scoped) == [scoped]
        @test length(CopyIsolationW.top_statements(scoped; root = true)) == 1
        @test Core.eval(Module(gensym(:Scoped)), weave(scoped, Aspect[])) == 2
    end
    boundaries = [
        :(function f()
            ;local x;
        end),
        :(f() = begin
            local x
        end),
        :(x -> begin
            local y
        end),
        :(
            let
                local x;
            end
        ),
        :(
            for i = 1:2
                ;local x;
            end
        ),
        :(
            while false
                ;local x;
            end
        ),
        :(
            try
                ;local x;
            finally
                ;nothing;
            end
        ),
        :(
            quote
                local x
            end
        ),
        :([
            begin
                local x
                i
            end for i = 1:2
        ]),
        :(map(1:2) do i
            ;local x;
            i;
        end)
    ]
    for boundary in boundaries
        source = nest(boundary, 32)
        @test CopyIsolationW.top_statements(source) == [boundary]
    end
    local_syntax = [
        :(local x),
        :(
            if true
                ;local x;
            end
        ),
        Expr(:(=), :x, Expr(:block, :(local y), 1)),
        :(@unknown begin
            local x
        end)
    ]
    for syntax in local_syntax
        source = nest(syntax, 32)
        @test CopyIsolationW.top_statements(source) == [source]
    end
    tagged = CopyIsolationW.prepare_source(
        :(@attr tagged begin
            identity(7)
        end),
        pwd(),
        CopyIsolationW.aj_macros_to_expand
    )
    @test CopyIsolationW.top_statements(nest(tagged, 32)) == [tagged]

    shared = Expr(:block, :(identity(7)))
    source = nest(shared, 32)
    @test CopyIsolationW.top_statements(source) == [:(identity(7))]
    pushfirst!(shared.args, :(local x))
    @test CopyIsolationW.top_statements(source) == [source]
    popfirst!(shared.args)
    @test CopyIsolationW.top_statements(source) == [:(identity(7))]

    mktempdir() do dir
        write(joinpath(dir, "child.jl"), "global from_child = 7\n")
        for local_scope in (false, true), depth in (1, 32)
            body = Expr(:block, :(include("child.jl")))
            local_scope && pushfirst!(body.args, :(local x = 2))
            source = Expr(:toplevel, nest(body, depth))
            records = CopyIsolationW.IncludeRecord[]
            prepared = CopyIsolationW.prepare_source(
                source,
                dir,
                CopyIsolationW.aj_macros_to_expand;
                included = records
            )
            @test only(records).mode == (local_scope ? :runtime : :static)
            staged = reference_expand_attributes(
                CopyIsolationW.squash_toplevel_inside_block(
                    CopyIsolationW.static_solve_include(source, dir)
                )
            )
            @test copy_isolation_same_tree(prepared, staged)
        end
    end
end
