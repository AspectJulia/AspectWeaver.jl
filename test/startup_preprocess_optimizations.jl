@testset "Preprocessing rebuilds owned ASTs and keeps pass boundaries" begin
    metadata = [:unchanged]
    shared = Expr(:call, :target, metadata)
    input = Expr(
        :block,
        shared,
        Expr(:toplevel, 1, Expr(:toplevel, 2)),
        Expr(:block, Expr(:toplevel, 3, 4)),
        shared
    )
    original = copy(input)
    expected = Expr(:block, shared, 1, Expr(:toplevel, 2), Expr(:block, 3, 4), shared)
    squashed = AspectWeaver.Weaving.squash_toplevel_inside_block(input)
    @test squashed == expected
    @test input == original
    @test squashed !== input && squashed.args !== input.args
    @test squashed.args[1] !== shared
    @test squashed.args[end] !== shared
    @test squashed.args[1] !== squashed.args[end]
    @test squashed.args[1].args[2] === metadata
    for (output, result) in (
        (AspectWeaver.Weaving.static_solve_include(input, pwd()), original),
        (AspectWeaver.Weaving.prepare_source(input, pwd(), Symbol[]), expected)
    )
        @test output == result
        @test output !== input && output.args !== input.args
        @test output.args[1] !== shared
        @test output.args[1].args[2] === metadata
    end
    push!(squashed.args[1].args, :output_only)
    @test input == original
    @test metadata == [:unchanged]
end

@testset "Quoted includes and macros preserve each preprocessing contract" begin
    for head in (:quote, :inert)
        hidden = Expr(
            head,
            Expr(:block, :(include("must-not-be-opened.jl")), Expr(:toplevel, 1, 2))
        )
        original = copy(hidden)
        @test AspectWeaver.Weaving.static_solve_include(hidden, pwd()) === hidden
        @test AspectWeaver.Weaving.prepare_source(hidden, pwd(), [Symbol("@attr")]) ==
              AspectWeaver.Weaving.squash_toplevel_inside_block(hidden)
        @test AspectWeaver.Weaving.squash_toplevel_inside_block(hidden) ==
              Expr(head, Expr(:block, :(include("must-not-be-opened.jl")), 1, 2))
        @test hidden == original
    end
    # Nested @attr expands from the inside out in AspectWeaver's macro context.
    inner = Expr(
        :macrocall,
        Symbol("@attr"),
        LineNumberNode(11, :inner),
        QuoteNode(:inner),
        :(target())
    )
    input = Expr(
        :macrocall,
        Symbol("@attr"),
        LineNumberNode(12, :outer),
        QuoteNode(:outer),
        inner
    )
    original = copy(input)
    expanded = AspectWeaver.Weaving.prepare_source(input, pwd(), [Symbol("@attr")])
    @test expanded == Expr(
        :call,
        :target,
        AspectWeaver.Weaving.AttributeNode(:inner),
        AspectWeaver.Weaving.AttributeNode(:outer)
    )
    @test AspectWeaver.Weaving.ex_meta(expanded) == [:inner, :outer]
    @test input == original
    quoted = Expr(:quote, input)
    @test AspectWeaver.Weaving.prepare_source(quoted, pwd(), [Symbol("@attr")]) == quoted
end

@testset "Include expansion precedes flattening and attribute expansion" begin
    mktempdir() do dir
        mkpath(joinpath(dir, "sub"))
        write(
            joinpath(dir, "entry.jl"),
            "first = 1\ninclude(\"sub/child.jl\")\nfirst + second\n"
        )
        write(joinpath(dir, "sub", "child.jl"), "second = first + 2\n")
        input = Expr(:block, :(include("entry.jl")))
        original = copy(input)
        prepared = AspectWeaver.Weaving.pre_weave(dir, true)(input)
        @test input == original
        # Only the immediate entry-file wrapper is flattened in this pass;
        # its included child's toplevel remains until top_statements runs.
        @test count(x -> Meta.isexpr(x, :toplevel), prepared.args) == 1
        output = Expr(:toplevel, AspectWeaver.Weaving.top_statements(prepared)...)
        @test Core.eval(Module(gensym(:IncludedOrder)), output) == 4
        @test any(x -> x isa LineNumberNode, prepared.args)
        # When expansion creates a toplevel inside a block, the flatten pass
        # already ran. It must not be reapplied after the macro expansion.
        macro_input = Expr(
            :macrocall,
            Symbol("@attr"),
            LineNumberNode(20, :macro_source),
            QuoteNode(:tag),
            Expr(:toplevel, 7, 8)
        )
        output = AspectWeaver.Weaving.pre_weave(dir, true)(Expr(:block, macro_input))
        @test output.args[1].head == :toplevel
        @test AspectWeaver.Weaving.ex_meta(output.args[1]) == [:tag]
    end
end
@testset "Expr argument rebuilding is one-to-one and nonrecursive" begin
    line = LineNumberNode(97, :rebuild_source)
    leaf = [:shared]
    nested = Expr(:call, :unvisited, leaf)
    opaque = QuoteNode(nested)
    input = Expr(:block, line, nested, leaf, opaque, nested)
    original_args = copy(input.args)
    visited = Any[]
    output = AspectWeaver.Weaving.rebuild_expr_args(input) do child
        push!(visited, child)
        child
    end
    @test output !== input && output.args !== input.args
    @test output.head === input.head
    @test length(visited) == length(input.args)
    @test all(a === b for (a, b) in zip(visited, input.args))
    @test all(a === b for (a, b) in zip(output.args, input.args))
    @test output.args[2] === output.args[end] === nested
    @test nested.args == Any[:unvisited, leaf]
    push!(output.args, :output_only)
    @test length(input.args) == length(original_args)
    @test all(a === b for (a, b) in zip(input.args, original_args))
end

@testset "Postprocessing keeps ownership and quoted metadata boundaries" begin
    marker = AspectWeaver.Weaving.AttributeNode(:hidden)
    payload = [:retained]
    shared = Expr(:call, :target, marker, payload)
    opaque = QuoteNode(Expr(:call, :quoted, marker))
    line = LineNumberNode(71, :postprocess_source)
    input = Expr(
        :block,
        marker,
        shared,
        line,
        Expr(:quote, shared),
        Expr(:inert, shared),
        opaque,
        shared
    )
    saved = copy(input.args)
    clean = Expr(:call, :target, payload)
    expected =
        Expr(:block, clean, line, Expr(:quote, clean), Expr(:inert, clean), opaque, clean)
    transform = AspectWeaver.Weaving.post_weave()
    output = transform(input)
    @test output == expected
    @test input.args == saved
    @test input.args[2] === shared
    @test shared.args[2] === marker
    @test output !== input && output.args !== input.args
    @test output.args[1] !== shared
    @test output.args[1] !== output.args[end]
    @test output.args[3].args[1] !== output.args[1]
    @test output.args[4].args[1] !== output.args[3].args[1]
    @test output.args[1].args[2] === payload
    @test output.args[2] === line
    @test output.args[5] === opaque
    @test opaque.value.args[end] === marker
    push!(output.args[1].args, :output_only)
    @test shared.args == Any[:target, marker, payload]
    @test output.args[end] == clean
    @test transform(Expr(:tuple, marker)) == Expr(:tuple)
    @test transform(marker) === marker
    @test transform(payload) === payload
    @test transform(nothing) === nothing
    @test transform(input) == expected
end

@testset "Sanitized copies keep quoted macros and drop quoted metadata" begin
    attr = Symbol("@attr")
    line = LineNumberNode(1, :sanitize_source)
    marker = AspectWeaver.Weaving.AttributeNode(:hidden)
    tagged = Expr(:macrocall, attr, line, :tracked, Expr(:call, :f, 1))
    qualified = Expr(
        :macrocall,
        Expr(:., :AspectWeaver, QuoteNode(attr)),
        line,
        :tracked,
        Expr(:call, :g, 2)
    )
    quoted = Expr(:quote, Expr(:block, tagged, Expr(:call, :h, marker)))
    malformed = Expr(:quote, Expr(:macrocall, attr, line))
    input = Expr(:block, tagged, qualified, quoted, Expr(:inert, tagged), malformed)
    saved = deepcopy(input)
    expected = Expr(
        :toplevel,
        Expr(:call, :f, 1),
        Expr(:call, :g, 2),
        Expr(:quote, Expr(:block, tagged, Expr(:call, :h))),
        Expr(:inert, tagged),
        Expr(:quote, Expr(:macrocall, attr, line))
    )
    preview = preview_weave(input, Aspect[])
    @test preview.before == expected
    @test preview.after == expected
    @test input == saved
    woven = weave(input, Aspect[])
    @test woven == expected
    @test input == saved
end
