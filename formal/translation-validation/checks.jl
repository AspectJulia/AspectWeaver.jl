using Test

include("run.jl")

@testset "Call Around translation validation" begin
    tv = TranslationValidation
    woven = tv.woven_case(tv.C11...)
    expected = tv.observation(:val, 6, ["operand", "body", "body"])
    @test tv.same_observation(tv.interpret(woven), expected)
    @test tv.same_observation(tv.replay(woven), expected)

    one = tv.observation(:val, 1, String[])
    @test tv.same_observation(tv.interpret(1), one)
    @test !tv.same_observation(tv.interpret(:(1 == 1)), one)

    mutant = tv.delay_operand(woven)
    duplicate = tv.observation(:val, 6, ["operand", "body", "operand", "body"])
    @test tv.same_observation(tv.interpret(mutant), duplicate)
    @test tv.same_observation(tv.replay(mutant), duplicate)
    @test duplicate.evaluations === expected.evaluations + 1

    dead_branch = Expr(:if, :(1 == 1), 3, Expr(:while, true, 0))
    @test tv.interpret(dead_branch) isa tv.Unknown
    native = tv.replay(dead_branch)
    @test !(native isa tv.Unknown) &&
          tv.same_observation(native, tv.observation(:val, 3, String[]))
    @test tv.interpret(woven; fuel = 0) isa tv.Unknown

    # Both operands succeed and only the second body call throws.
    second_throw = tv.woven_case(2, 2, "body2")
    thrown = tv.observation(:exn, "body2", ["operand", "operand2", "body", "body"])
    @test tv.same_observation(tv.interpret(second_throw), thrown)
    @test tv.same_observation(tv.replay(second_throw), thrown)
end
