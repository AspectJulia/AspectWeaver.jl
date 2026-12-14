using AspectJulia
import AspectWeaver
using Test

@testset "AspectJulia forwards AspectWeaver" begin
    @test names(AspectJulia) ⊇ setdiff(names(AspectWeaver), [:AspectWeaver])
    @test AspectJulia.weave === AspectWeaver.weave
    @test AspectJulia.Weaving === AspectWeaver.Weaving
    log = Symbol[]
    advice = @AdviceBefore(jp -> :(() -> push!($log, :before)))
    code = weave(:(identity(1)), [Aspect(@PointcutCallFunction(:identity), advice)])
    @test eval(code) == 1
    @test log == [:before]
end
