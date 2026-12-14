
struct PointcutCallFunction <: Pointcut
    pattern::OptionalMatcher
    argc::Union{Nothing, Int}
    file::String
    line::Int
    function PointcutCallFunction(
        pattern::OptionalMatcher,
        argc::Union{Nothing, Int} = nothing,
        file::String = "",
        line::Int = 0
    )
        isnothing(argc) || argc >= 0 || throw(ArgumentError("argc must be nonnegative"))
        new(pattern, argc, file, line)
    end
end

@pointcut_macro PointcutCallFunction(pattern, argc = nothing) =
    PointcutCallFunction(pattern, argc)

function to_xpath(pc::PointcutCallFunction)
    path = "//call[$(name_predicate(pc.pattern))]"

    if !isnothing(pc.argc)
        path *= "[@argc='$(pc.argc)']"
    end

    path

end

