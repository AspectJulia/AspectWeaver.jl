# Supported environments and verification

[日本語](../ja/compatibility.md)

The minimum supported series is Julia 1.10, and 1.x releases from 1.10 onward are supported. Logging uses the 1.x bundled standard library, and EzXML uses 1.x at 1.2 or later. The root and documentation `Project.toml` files specify `julia = "1.10"`.

The versions on which call WithArgs/Around can handle arguments that involve evaluation are narrower: the Julia 1.10 series and the 1.11–1.14 series. Unconfirmed versions such as 1.15 or later raise an `ArgumentError`. For details, see [Call Advice input scope](weave.md#Call-Advice-input-scope).

The supported versions for each feature are as follows.

| Feature | Supported Julia |
| :--- | :--- |
| The package as a whole | 1.x from 1.10 onward |
| Call WithArgs／Around with arguments that involve evaluation | The 1.10 series and the 1.11–1.14 series. Unconfirmed versions raise an `ArgumentError` ([Call Advice input scope](weave.md#Call-Advice-input-scope)) |
| `propagate_tasks=true` of `CFlow`／`CFlowBelow` | 1.11 or later. 1.10 raises an `ArgumentError` ([Runtime conditions](pointcuts.md#Runtime-conditions)) |
| Advice on the outer generators of stacked `for` clauses and on the generator of a typed comprehension | Confirmed on 1.10–1.13. Versions with a different lowering raise an `ArgumentError` ([`Pointcut` factory](pointcuts.md#Pointcut-factory)) |
| WithArgs on updating assignment with `call_scope=:fragment` | On 1.10, the point at which the operator is read can differ from Julia ([References and assignment](references.md)) |

The CI configuration and the procedure for running the full test suite on each version are in the [development guide](development.md#Checking-supported-versions).
