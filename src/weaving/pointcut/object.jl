struct PointcutObject <: Pointcut
    pattern::OptionalMatcher
    pctype::Symbol
    flag::Bool # if object is module, true if not bare module. if object is struct, true if mutable struct
    file::String
    line::Int
end

@pointcut_macro PointcutModule(pattern, notbare = true) =
    PointcutObject(pattern, :module, notbare)
@pointcut_macro PointcutStruct(pattern, mutable = false) =
    PointcutObject(pattern, :struct, mutable)

function to_xpath(pc::PointcutObject)
    name = name_predicate(pc.pattern)

    if pc.pctype == :module
        path = "//module[$name]"
        if !(pc.flag)
            path *= "[@bare]"
        else
            path *= "[not(@bare)]"
        end
    else
        path = "//struct[$name]"
        if pc.flag
            path *= "[@mutable]"
        else
            path *= "[not(@mutable)]"
        end
    end
    path
end

validate(pc::PointcutObject, advices::Advices) = validate_object_advices(pc.pctype, advices)

"""Definitions carry no argument information. A struct definition may be monitored
like any statement. A `module` must stay at top level, so it cannot be wrapped in
`try` or assigned for AfterReturning; only Before applies to it."""
function validate_object_advices(kind::Symbol, advices::Advices)
    advices_have_context(advices) &&
        throw(ArgumentError("Definition pointcuts do not support WithArgs advice"))
    if kind == :module
        for (field, name) in (
            (:after_returning, "AfterReturning"),
            (:after_throwing, "AfterThrowing"),
            (:after, "After")
        )
            isnothing(getfield(advices, field)) || throw(
                ArgumentError(
                    "Module definitions support only Before among insertion advice; $name would place the module outside top level"
                )
            )
        end
    end
    true
end
