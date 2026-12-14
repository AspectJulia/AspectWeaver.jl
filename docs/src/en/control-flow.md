# Advice at exit

[日本語](../ja/control-flow.md)

Exit Advice runs after the target has ended. AfterReturning receives the value of a normal exit, AfterThrowing receives the thrown exception, and After runs on both normal exit and an exception. AfterCompletion receives the final state after these have been processed. The basic form and an example are in [Generators and callbacks](advices.md#Generators-and-callbacks). This page explains the rules that apply when there is a `return` or an exception. A "layer" in the text is the group of Advice that one Aspect attaches at a position ([Order and exit-time Advice](advices.md#Order-and-exit-time-Advice)).

For an ordinary function execution, AfterReturning runs once on normal exit, including implicit and explicit `return`, and receives the value after the type conversion applied on return to the caller. If that conversion fails, control proceeds to AfterThrowing. Because the original function body and the conversion by Around are evaluated at the function boundary, `return` inside other internal functions, lambdas and `do` blocks, and the ordering of try/finally, follow Julia's rules. A `return` in code added by an execution `@AdviceRewrite`, AppendFront or AppendBack leaves that Aspect's layer, not the whole function, and its value becomes the layer's normal return value. That value also goes through the return type conversion, AfterReturning and After, and the outer layer receives it as the result of the inner layer. A new local variable created by the added code in such a layer is not visible outside that layer.

For `@generated` functions, follow the [rules for exit Advice wrapping generated code](advices.md#Advice-on-@generated-functions).

AfterThrowing receives the exception object, and if the Advice finishes normally, `rethrow()` preserves the same exception and the backtrace of its origin. After runs once as a `finally`, on both normal and abnormal exit.

| Failure point | Advice that runs next | Exception that reaches the caller |
| :--- | :--- | :--- |
| Before, Around, target, return-value conversion | AfterThrowing → After | The original exception |
| AfterReturning | AfterThrowing → After | The AfterReturning exception |
| AfterThrowing | After | The AfterThrowing exception |
| After | None | The After exception (takes precedence over the exception in flight) |

With several Aspects, the table above applies to each Aspect's layer. The exit Advice of an inner layer runs first, and the exception that leaves that layer is observed by the exit Advice of the outer layer. For the layer order, see [Advice order](advices.md#Order-and-exit-time-Advice).

AfterThrowing and After also apply to simple variable assignments and struct definitions. A top-level assignment remains a global assignment and an assignment inside a function remains local. AfterReturning on a struct receives the definition's value, `nothing`. With AppendBack or Rewrite code, the whole keeps the last value of that code, and the return value of AfterReturning does not replace it. A module must stay at top level, so it cannot take exit Advice.

Evaluation of the callee, arguments, splats and keywords of a call is also within the exception-monitoring scope. Choosing NoArg or WithArgs does not change the scope to which AfterThrowing and After apply. A WithArgs Before runs after the arguments are evaluated. If argument evaluation fails partway, each piece of undetermined information is passed to the WithArgs exit Advice as `nothing`. Arguments that were already evaluated are not re-run to fill in the gaps. Exception monitoring does not add a new local scope to assignments inside arguments, so bindings for global, local, let, loop and closure follow the rules of the original code.

A WithArgs/Around call that is rejected at transformation time because it does not meet the [input scope conditions](weave.md#Call-Advice-input-scope) never reaches runtime exception monitoring.

A `@goto` that crosses the monitored scope of After or AfterThrowing (the whole joinpoint expression) is rejected at transformation time as unsupported. With After, a goto from inside the scope to a `@label` outside it is rejected, because the goto bypasses the `finally` and After would not run. With both After and AfterThrowing, a goto from outside to a `@label` inside the scope is rejected, because it would enter the monitor's handler, which lowering rejects. A goto out of a scope that has only AfterThrowing is accepted, because it leaves the monitor as native code does. When a goto and its label are both inside or both outside the scope, the code works as before. Labels of nested functions, lambdas and generators, and `@goto` inside a quote (other than the interpolations that are evaluated), do not pair with gotos of the enclosing function and are not checked. With `strict=false`, the rejected joinpoint is recorded as an `:unsupported` diagnostic and its original code is left unchanged. An execution monitors the whole function body, so gotos inside the body never meet this check. The same rule applies to a `@goto` in code generated by AppendFront, AppendBack or Rewrite: a goto that leaves that code and crosses an After or AfterCompletion monitor is rejected at transformation time, and with `strict=false` the Aspect's layer is left out with a diagnostic while the other layers are retained. A goto that stays within the generated code, a goto out of a scope with only AfterThrowing, and a goto to a `@label` inside the joinpoint are not affected.

## Receiving the final state of a layer

`@AdviceAfterCompletion(jp -> :(event -> ...))` (short name `@ADAfterCompletion`) receives the final state that its layer sends outward, once, as one event. When an AfterThrowing or After of the same layer throws again, the exception that leaves the layer changes. AfterCompletion receives the state after that exit Advice has run, so the result of the layer can be checked in one place. Only ordinary call and execution joinpoints can take it. Assignments, references, for loops, generators, structs, short-circuit expressions and chained comparisons, broadcasts and the execution of `@generated` functions are rejected at transformation time as unsupported. With `strict=false`, the diagnostic `:unsupported` is recorded and the original code is kept. There is no WithArgs version.

The event is a `CompletionEvent` value and describes the state of the layer that was settled just before the callback runs.

| Event | Meaning |
| :--- | :--- |
| `Returned(value, phase)` | The layer obtained the normal value `value`, and the exit Advice of the same layer also ended normally. A plain `return` in an execution body is the normal return of the function, so it gives this event |
| `Threw(exception, phase)` | The exception that the layer sends outward at that point. When the target throws `E`, AfterThrowing throws `F` and After throws `G`, one `Threw` carrying `G` is received |
| `Transferred(phase)` | A `return`, `break` or `continue` in a call argument left the layer without the normal value of that call |

`phase` is `:layer` after the layer is entered and `:setup` before it. A call with WithArgs or Around Advice evaluates its callee and arguments before it enters its layers. A failure or control transfer in that evaluation gives a `:setup` event, and the Before of that layer does not run. In a call with only NoArg Advice, the arguments are also evaluated inside the layer, so the event is `:layer`.

The normal return value of the callback is discarded, and the value of the layer is returned unchanged. When the callback throws an exception `H`, `H` leaves the layer. The same AfterCompletion is not called again, and `H` is not passed back to the AfterThrowing of the same layer. The exit Advice of the outer layers observes `H`.

The number of notifications follows the number of times the layer is entered. A layer whose runtime condition is false receives none. A layer whose condition fails to evaluate receives none either, because it was not entered. When an outer Around does not call `proceed()`, the outer layer receives one and the inner layer none. When it calls it twice, the inner layer receives two. Even when the callback itself throws, the layer is notified once.

A `@goto` that crosses the monitored scope of AfterCompletion is rejected by the same rules as for After.

```julia
using AspectWeaver
input = quote
    events = Any[]
    work(x) = x > 0 ? x : error("negative")
    function run(x)
        try
            work(x)
        catch err
            err
        end
    end
    (run(2), run(-1), events)
end
advice = @AdviceAfterThrowing(jp -> :(e -> throw(ArgumentError("replaced")))) &
    @AdviceAfterCompletion(jp -> :(event -> push!(events, event)))
output = weave(input, [Aspect(@PointcutExecutionFunction(:work), advice)])
value, failure, events = Core.eval(Module(:CompletionExample), output)
@assert value == 2 && failure isa ArgumentError
@assert events[1] isa Returned && events[1].value == 2 && events[1].phase == :layer
@assert events[2] isa Threw && events[2].exception === failure
@assert length(events) == 2
```
