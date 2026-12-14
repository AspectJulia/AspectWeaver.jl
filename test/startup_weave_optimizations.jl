@testset "Emitter owns rebuilt expressions and retains metadata identity" begin
    metadata = [:original]
    tag = AspectWeaver.Weaving.AttributeNode(:kept)
    shared = Expr(:call, :target, 1, tag, metadata)
    # Includes incomplete signatures: preparation must not assume two args,
    # and emit alone must preserve these ASTs without evaluating their syntax.
    input = Expr(
        :block,
        shared,
        Expr(:block, shared),
        Expr(:function),
        Expr(:function, :f),
        Expr(:(=), :binding),
        Expr(:(->), Expr(:tuple), 1)
    )
    # Expr equality compares arbitrary metadata by identity; copy snapshots
    # the expression structure while keeping those original metadata leaves.
    original = copy(input)
    output = AspectWeaver.Weaving.emit(input, :owned_arguments)
    @test isequal(input, original)
    @test isequal(output, input)
    @test output !== input && output.args !== input.args
    @test output.args[1] !== shared
    @test output.args[2].args[1] !== shared
    @test output.args[1] !== output.args[2].args[1]
    @test output.args[1].args[end] === metadata
    @test output.args[1].args[end-1] === tag
    @test metadata == [:original]
    push!(output.args[1].args, :output_only)
    @test isequal(input, original)
end

@testset "Emitter preserves nested generator traversal and selected input" begin
    generated = Any[]
    before = @AdviceBefore(jp -> begin
        push!(generated, deepcopy(jp.original_arg_exprs))
        token = length(generated)
        :(() -> push!(events, $(token)))
    end)
    input = :(target(target(1)))
    selected =
        AspectWeaver.Weaving.weaver([Aspect(@PointcutCallFunction(:target), before)])(input)
    selected_original = copy(selected)
    outer_info = selected.args[1]
    inner_info = selected.args[4].args[1]
    outer_param = only(outer_info.before).param
    inner_param = only(inner_info.before).param
    groups = (:before, :around, :after_returning, :after_throwing, :after)
    group_snapshots = [
        (info, name, copy(getfield(info, name))) for info in (outer_info, inner_info)
        for name in groups
    ]
    param_snapshots = [
        (param, copy(param.original_full_expr), deepcopy(param.original_arg_exprs)) for
        param in (outer_param, inner_param)
    ]
    emitted = AspectWeaver.Weaving.emit(selected, :nested_owned_arguments)
    @test generated == Any[Any[1], Any[:(target(1))]]
    @test isequal(selected, selected_original)
    @test selected.args[1] === outer_info
    @test selected.args[4].args[1] === inner_info
    @test only(outer_info.before).param === outer_param
    @test only(inner_info.before).param === inner_param
    for (info, name, original) in group_snapshots
        @test length(getfield(info, name)) == length(original)
        @test getfield(info, name) == original
    end
    for (param, original_expr, original_args) in param_snapshots
        @test param.original_full_expr == original_expr
        @test param.original_arg_exprs == original_args
    end
    result = run_fixture((
        init = quote
            events = Int[]
            target(x) = x+1
        end,
        body = AspectWeaver.Weaving.post_weave()(emitted),
        observe = :(copy(events))
    ))
    @test result.exception === nothing
    @test result.value == 3
    @test result.observation == [2, 1]
end
