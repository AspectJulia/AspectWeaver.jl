@declare_macro AdviceRewrite(func) = Advices(around = AdviceRewrite(func))
@declare_macro AdviceAppendFront(func) = Advices(around = AdviceAppendFront(func))
@declare_macro AdviceAppendBack(func) = Advices(around = AdviceAppendBack(func))

# Generate a runtime callable `(proceed) -> result`. AdviceRewrite instead wraps the
# joinpoint AST at weave time.
@declare_macro AdviceAround(func) = Advices(around = AdviceAround(func))

# Context is `(proceed, refs, info)` for calls or `(proceed, info)` for execution.
# The default layout is :typed; :mutable changes the context representation.
@export_macrowithalias macro AdviceAroundWithArgs(args...)
    layout = withargs_layout(args, "AroundWithArgs")
    :(Advices(around = AdviceAround($(esc(last(args))), $(QuoteNode(layout)))))
end
