@testset "Pure public weaving" begin
    calls = Ref(0)
    aspect = Aspect(
        @PointcutCallFunction(:identity),
        @AdviceBefore(jp -> begin
            calls[] += 1
            :(() -> push!(events, :advice))
        end)
    )
    input = quote
        events = Symbol[]
        function work(x)
            identity(x+1)
        end
        value = work(3)
        (value, events)
    end
    saved = deepcopy(input)
    visible_names() = filter(n -> !startswith(string(n), "#"), names(Main; all = true))
    names_before = visible_names()
    outputs = [weave(input, [aspect]) for _ = 1:2]
    @test calls[] == 2 # Generators run during transformation; generated callbacks do not.
    @test input == saved
    @test visible_names() == names_before
    @test all(ex -> ex isa Expr, outputs)
    for output in outputs
        @test Core.eval(Module(gensym(:PureResult)), output) == (4, [:advice])
    end
    @test Core.eval(Module(gensym(:ExistingResult)), public_weave(input, [aspect])) ==
          (4, [:advice])
    @test Core.eval(Module(gensym(:EmptyResult)), weave(input)) == (4, Symbol[])
    @test input == saved
    for preserve in (true, false)
        output = weave(input; config = AspConfig(preserve_linenumbernodes = preserve))
        @test Core.eval(Module(gensym(:ConfiguredResult)), output) == (4, Symbol[])
        @test input == saved
    end
    quoted = :(ast = :(include("file-that-must-not-be-read.jl")))
    result = Core.eval(Module(gensym(:Quoted)), weave(quoted))
    @test result == :(include("file-that-must-not-be-read.jl"))
    module_name = gensym(:Unregistered)
    declaration = Expr(:module, true, module_name, Expr(:block, :(value=42)))
    output = weave(declaration)
    @test !isdefined(Main, module_name)
    @test Core.eval(Module(gensym(:Declared)), output) isa Module
    mktempdir() do dir
        write(joinpath(dir, "included.jl"), "included_value=9\n")
        output = weave(:(include("included.jl")); dir)
        @test Core.eval(Module(gensym(:ExplicitDirectory)), output) == 9
    end
end
