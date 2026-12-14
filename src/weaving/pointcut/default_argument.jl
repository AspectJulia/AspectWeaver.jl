"""XML element of the default value of an argument of a named function definition. Like
`SHORT_CIRCUIT_ELEMENT`, it is an occurrence only in an index built for a selection that
asks for it (`selects_default_arguments`)."""
const DEFAULT_ARGUMENT_ELEMENT = "defaultarg"

"""
The evaluation of the default value of one argument of a named function definition,
`PC(:default_argument; owner, parameter, keyword, position)`.

`owner` is the name of the function as its definition writes it (`string` of the name,
so a qualified `Base.show` is `"Base.show"`), and `parameter` the declared name of the
argument; a Symbol matches exactly, a String by substring and `nothing` any. `keyword`
is `true` for a keyword argument, `false` for a positional one, or `nothing` for either.
`position` is the 1-based place of the declaration among the positional, or among the
keyword, declarations of the signature in the order written, or `nothing` for any.

The joinpoint is the right-hand side of the default as written: advice runs exactly when
Julia evaluates it, that is, when the call does not pass the argument. Only Before
without argument information is supported; see `validate_default_argument_advices`.
"""
struct PointcutDefaultArgument <: Pointcut
    owner::OptionalMatcher
    parameter::OptionalMatcher
    keyword::Union{Nothing, Bool}
    position::Union{Nothing, Int}
    file::String
    line::Int
    function PointcutDefaultArgument(
        owner,
        parameter,
        keyword = nothing,
        position = nothing,
        file::String = "",
        line::Int = 0
    )
        owner isa OptionalMatcher ||
            throw(ArgumentError("owner must be a Symbol, String or nothing"))
        parameter isa OptionalMatcher ||
            throw(ArgumentError("parameter must be a Symbol, String or nothing"))
        keyword isa Union{Nothing, Bool} ||
            throw(ArgumentError("keyword must be a Bool or nothing"))
        isnothing(position) ||
            position isa Int && !(position isa Bool) && position > 0 ||
            throw(ArgumentError("position must be a positive Int or nothing"))
        new(owner, parameter, keyword, position, file, line)
    end
end

validate(::PointcutDefaultArgument, advices::Advices) =
    validate_default_argument_advices(advices)

"""Advice of a default value: Before, not WithArgs. The joinpoint has no argument
information, and the default stays where it is written, so that it is evaluated, binds
and refers to the earlier arguments as natively; exit advice and Around would have to
handle a `return`, an assignment or an exception of the default expression."""
function validate_default_argument_advices(advices::Advices)
    any(
        !isnothing,
        (advices.around, advices.after_returning, advices.after_throwing, advices.after)
    ) && throw(
        ArgumentError(
            "Default argument pointcuts support only Before advice without arguments"
        )
    )
    !isnothing(advices.before) &&
        advice_has_context(advices.before) &&
        throw(ArgumentError("Default argument pointcuts do not support WithArgs advice"))
    true
end

"""XPath condition on attribute `attribute`: a Symbol matches exactly, a String by
substring, and `nothing` adds none."""
attribute_predicate(attribute, ::Nothing) = ""
attribute_predicate(
    attribute,
    pattern::Symbol
) = "[@$attribute=$(xpath_literal(string(pattern)))]"
attribute_predicate(
    attribute,
    pattern::String
) = "[contains(@$attribute, $(xpath_literal(pattern)))]"

function to_xpath(pc::PointcutDefaultArgument)
    path = "//$DEFAULT_ARGUMENT_ELEMENT"
    path *= attribute_predicate("owner", pc.owner)
    path *= attribute_predicate("name", pc.parameter)
    isnothing(pc.keyword) || (path *= "[@keyword='$(pc.keyword)']")
    isnothing(pc.position) || (path *= "[@position='$(pc.position)']")
    path
end
