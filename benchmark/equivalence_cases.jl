# Regression cases for the canonical text of benchmark/equivalence.jl. Needs only this
# repository's environment (Test and SHA are standard libraries):
#
#   julia --startup-file=no --project=. benchmark/equivalence_cases.jl

using Test

include(joinpath(@__DIR__, "equivalence.jl"))

# A vector whose indices start after `offset`, with the same values and size as `data`.
struct ShiftedVector{T} <: AbstractVector{T}
    data::Vector{T}
    offset::Int
end
Base.size(v::ShiftedVector) = size(v.data)
Base.axes(v::ShiftedVector) = ((v.offset+1):(v.offset+length(v.data)),)
Base.getindex(v::ShiftedVector, i::Int) = v.data[i-v.offset]

mutable struct Link
    next::Any
end

closure_pair(x) = (y -> x + y, z -> z - x)

@testset "equivalence canonical text" begin
    @testset "array shapes" begin
        @test canon_string([1 3 5; 2 4 6]) != canon_string([1 4; 2 5; 3 6])
        @test canon_string([1 3 5; 2 4 6]) == canon_string([1 3 5; 2 4 6])
        @test canon_string(zeros(Int, 0, 3)) != canon_string(zeros(Int, 0, 2))
        @test canon_string(zeros(Int, 0, 3)) == canon_string(zeros(Int, 0, 3))
        @test canon_string([1, 2, 3]) != canon_string([1 2 3])
        @test canon_string([1, 2]) != canon_string((1, 2))
        @test canon_string(Any[:a, 1]) == canon_string(Any[:a, 1])
    end

    @testset "array axes" begin
        a, b = ShiftedVector([1, 2], 0), ShiftedVector([1, 2], 5)
        @test collect(a) == collect(b) && size(a) == size(b)
        @test canon_string(a) != canon_string(b)
        @test canon_string(b) == canon_string(ShiftedVector([1, 2], 5))
    end

    @testset "self-referential containers" begin
        v = Any[]
        push!(v, v)
        @test canon_string(v) isa String
        w = Any[]
        push!(w, w)
        @test canon_string(v) == canon_string(w)
        # The inner vector refers to the outer one, or to itself: different structures.
        outer = Any[Any[]]
        push!(outer[1], outer)
        inner = Any[Any[]]
        push!(inner[1], inner[1])
        @test canon_string(outer) != canon_string(inner)

        d = Dict{Any, Any}(1 => 2)
        d[:self] = d
        @test canon_string(d) isa String
        e = Dict{Any, Any}(1 => 2)
        e[:self] = e
        @test canon_string(d) == canon_string(e)
        @test canon_string(d) !=
              canon_string(Dict{Any, Any}(1 => 2, :self => Dict{Any, Any}()))

        s = Link(nothing)
        s.next = s
        t = Link(Link(nothing))
        t.next.next = t
        u = Link(Link(nothing))
        u.next.next = u.next
        @test canon_string(s) isa String
        @test canon_string(t) != canon_string(u)

        mixed = Any[]
        holder = Dict{Any, Any}(:items => mixed)
        push!(mixed, holder)
        @test canon_string(holder) isa String
    end

    @testset "closure type names" begin
        # Closure numbers depend on where closures are defined, not on behavior.
        @test normalize_text("var\"#g##4#g##5\"{Int64}") ==
              normalize_text("var\"#g##0#g##1\"{Int64}")
        @test normalize_text("var\"#g##0#g##1\" var\"#g##2#g##3\"") ==
              normalize_text("var\"#g##6#g##7\" var\"#g##8#g##9\"")
        @test normalize_text("var\"#g##0#g##1\" var\"#g##2#g##3\"") !=
              normalize_text("var\"#g##0#g##1\" var\"#g##0#g##1\"")
        # Numbers are per closure name, so another method's closures do not shift them.
        @test normalize_text("var\"#g##0#g##1\" var\"#h##5#h##6\"") ==
              normalize_text("var\"#g##0#g##1\" var\"#h##0#h##1\"")
        f, g = closure_pair(1)
        @test canon_string((f, g)) != canon_string((f, f))
        @test canon_string((f, g)) == canon_string(closure_pair(2))
        # Names that are not closure names keep their numbers.
        @test normalize_text("var\"tag##1\" x##2") == "var\"tag##1\" x##2"
    end
end
