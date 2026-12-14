module AlloyReplay

using AspectWeaver: Introduction, PC, weave

# Public weave must reject for the relevant collision. Other ArgumentErrors
# (for example an invalid introduction) cannot establish a match.
function verdict(originals, candidates)
    source = Expr(:block, :(struct Box end), :(struct Bag end), deepcopy(originals)...)
    registrations = [
        Introduction(PC(:struct; pattern = target), _ -> deepcopy(method)) for
        (target, method) in candidates
    ]
    try
        weave(source; introductions = registrations) isa Expr || error("expected a woven AST")
        return :accept
    catch err
        err isa ArgumentError || rethrow()
        message = sprint(showerror, err)
        occursin("method collides with supported source signature", message) && return :source
        occursin("method collides with an earlier introduction", message) && return :earlier
        rethrow()
    end
end

function replay(path = joinpath(@__DIR__, "examples.jl"))
    cases = Base.include(@__MODULE__, abspath(path))
    names = [:Disjoint, :OriginalCollision, :PartialTriple, :MutantNoOverwrite]
    [c.name for c in cases] == names || error("incomplete Alloy witness set")

    for c in cases
        if c.name === :PartialTriple
            length(c.candidates) == 3 || error("expected three ordered candidates")
            for count in 1:2
                verdict(c.originals, c.candidates[1:count]) === :accept ||
                    error("PartialTriple prefix $count should be accepted")
            end
        end
        actual = verdict(c.originals, c.candidates)
        allowed = if c.name === :Disjoint
            (:accept,)
        elseif c.name === :OriginalCollision
            (:source,)
        elseif c.name === :PartialTriple
            (:earlier,)
        else
            (:source, :earlier)  # The mutant accepted this overlapping input.
        end
        actual in allowed || error("$(c.name): weave returned $actual, expected one of $allowed")
        println("$(c.name): weave=$actual")
    end
    return length(cases)
end

end

if abspath(PROGRAM_FILE) == @__FILE__
    isempty(ARGS) ? AlloyReplay.replay() : AlloyReplay.replay(only(ARGS))
end
