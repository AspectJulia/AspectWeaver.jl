struct PointcutAssignmentMutable <: Pointcut
    pattern::OptionalMatcher
    jptype::Symbol
    file::String
    line::Int
    function PointcutAssignmentMutable(
        pattern::OptionalMatcher,
        jptype::Symbol,
        file::String = "",
        line::Int = 0
    )
        new(pattern, jptype, file, line)
    end
end

@pointcut_macro PointcutAssignmentArray(pattern) = PointcutAssignmentMutable(pattern, :ref)
@pointcut_macro PointcutAssignmentStruct(pattern) =
    PointcutAssignmentMutable(pattern, :field)

function to_xpath(pc::PointcutAssignmentMutable)
    name = name_predicate(pc.pattern)
    if pc.jptype == :ref
        "//assign[$name][@ref='%[]']"
    else
        "//assign[$name][contains(@ref, '%.')]"
    end
end
