@testset "Argument lookup at tuple boundaries" begin
    @test AspectWeaver.Weaving.getn(-1, ()) === nothing
    @test AspectWeaver.Weaving.getn(0, (:x,)) === nothing
    @test AspectWeaver.Weaving.getn(1, (:x,)) === :x
    @test AspectWeaver.Weaving.getn(2, (:x,)) === nothing
end
