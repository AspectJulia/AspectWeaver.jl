
@defparam struct JoinPointObject <: JoinPoint
    pointcut::Pointcut
    original_full_expr::Expr
    name::Symbol
    jptype::Symbol
    flag::Bool
    original_body_expr::Expr
end

export JoinPointObject

JoinPointModule = JoinPointObject
export JoinPointModule

JoinPointStruct = JoinPointObject
export JoinPointStruct


function need_preresolveargs(::JoinPointParamObject)
    false
end

function preresolve(::JoinPointParamObject, x::Expr, ::Bool, ::Symbol)
    exhead = x |> ex_head
    exargs = x |> ex_args

    st_base = Expr(exhead, exargs...)

    ([], [], st_base, [])

end
"""The joinpoint of a whole short-circuit expression or chained comparison. Its advice
receives a `JoinPointDefault`; the expression is kept unchanged, without operands
resolved before it, so its advice takes no argument information."""
struct JoinPointParamOperation <: JoinPointParam
    original_full_expr::Expr
end

create_joinpoint(pc::Pointcut, param::JoinPointParamOperation) =
    JoinPointDefault(pc, param.original_full_expr)

need_preresolveargs(::JoinPointParamOperation) = false

preresolve(::JoinPointParamOperation, x::Expr, ::Bool, ::Symbol) =
    ([], [], ex_unwrap(x), [])

"""The joinpoint of the default value of an argument. Its advice receives a
`JoinPointDefault` whose expression is the right-hand side of the default (a value or
name is wrapped in a block); the right-hand side stays in its place in the signature,
so its advice takes no argument information."""
struct JoinPointParamDefaultArgument <: JoinPointParam
    original_full_expr::Expr
end

create_joinpoint(pc::Pointcut, param::JoinPointParamDefaultArgument) =
    JoinPointDefault(pc, param.original_full_expr)

need_preresolveargs(::JoinPointParamDefaultArgument) = false

preresolve(::JoinPointParamDefaultArgument, x::Expr, ::Bool, ::Symbol) =
    ([], [], ex_unwrap(x), [])
