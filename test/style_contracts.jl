@testset "Julia style contracts" begin
    AJ = AspectWeaver
    for data in ([1, 2], (1, 2)), index in (Int32(1), Int32(3), Int32(0), big(2))
        expected = 1 <= index <= 2 ? data[index] : nothing
        @test AJ.Weaving.getn(index, data) == expected
        @test AJ.Weaving.getn(index)(data) == expected
    end
    expr = :(f(x))
    @test AJ.Weaving.ex_args(expr) === expr.args
    @test AJ.Weaving.expr_argument_getter(2)(expr) == :x
    @test Base.pkgversion(AJ) isa VersionNumber
    @test !isdefined(AJ, :version)
end

struct StyleCallableGenerator
    value::Int
end
(generator::StyleCallableGenerator)() = :(() -> nothing)
(generator::StyleCallableGenerator)(target) =
    :(style_value(x::StyleBox) = $(generator.value))

@testset "Concrete callable generators" begin
    AJ = AspectWeaver
    generator = StyleCallableGenerator(9)
    for constructor in (
        AJ.Weaving.AdviceNoArg,
        AJ.Weaving.AdviceWithArgs,
        AJ.Weaving.AdviceRewrite,
        AJ.Weaving.AdviceAround,
        AJ.Weaving.AdviceAppendFront,
        AJ.Weaving.AdviceAppendBack
    )
        advice = constructor(generator)
        @test isconcretetype(typeof(advice))
        @test fieldtype(typeof(advice), :generator) === StyleCallableGenerator
        @test advice.generator === generator
    end
    intro = Introduction(@PointcutStruct(:StyleBox), generator)
    @test fieldtype(typeof(intro), :generator) === StyleCallableGenerator
    @test Main in intro.module_roots
    entries = Introduction[intro]
    scope = Module(gensym(:CallableIntroduction))
    setupasp(Aspect[]; scope, introductions = entries)
    input = :(
        begin
            struct StyleBox end
            style_value(StyleBox())
        end
    )
    GC.gc()
    output = Base.invokelatest(getfield(scope, :asp_code_nr), input)
    @test Core.eval(Module(gensym(:CallableIntroOutput)), output) == 9
    entries[1] =
        Introduction(@PointcutStruct(:StyleBox), target -> :(style_value(x::StyleBox) = 11))
    GC.gc()
    output = Base.invokelatest(getfield(scope, :asp_code_nr), input)
    @test Core.eval(Module(gensym(:CallableIntroOutput)), output) == 11
end
