# Formal verification

[日本語](../ja/formal-verification.md)

The `formal/lean/` directory holds a Lean 4 formal model of AspectWeaver's weaving and proofs about that model. This page says what is proved, what the proof is about, how the model is tied to the implementation, what is left out, and how to check it.

## The proof is about a model

The proofs are about a **model**: AspectWeaver rewritten as a small core calculus. They are not about the Julia source. A Lean theorem guarantees only that a property holds for the model's `weave`; it does not follow from the theorems that the Julia implementation has the same property. The correspondence between the model and the implementation is sampled by the conformance scenarios in the next sections.

The core calculus has values (unit, Booleans, integers, strings and error classes), `let`, assignment, sequencing, conditionals, calls by function name, `return`, `throw`, `try`/`catch`, `try`/`finally`, `emit` for recording observations, and `proceed`. On this calculus the model defines Pointcuts, precedence, Advice, layers, the `weave` transformation, and a reference semantics that interprets a program under a list of Aspects directly.

## What is proved

The headline theorem says: for a well-formed program and Aspect list with a valid precedence, running the output of `weave` under the base semantics gives the same result (value or exception), the same observation trace and the same final globals as the reference semantics. The comparison covers terminating runs, because the woven program needs more fuel than the reference run. `weave` fails exactly when the precedence is invalid. Every property of all terminating reference runs also holds for the woven program.

The supporting theorems fall into these areas.

- Pointcut selection. Selection happens once per join point, in document order. `|` is a union, `&` an intersection and `Except` a static set difference; union and intersection are commutative and associative, and intersection distributes over union. `Within(scope)` selects strictly inside `scope`. Without runtime conditions, selection is decided at weave time.
- Precedence. A set of constraints is valid exactly when the names are distinct and known and some permutation satisfies every constraint. The order is the lexicographically least valid permutation; without constraints the first registration is the highest. `precedence=[:A => :B]` makes A's layer wrap B's.
- Layers and Around. With no Aspects, `weave` returns its input. Before runs before the lower layers of its layer. An Around that never calls `proceed` skips the lower layers. A framed call evaluates operands once and resolves the name before entering the layers. In an unframed call, an unconditional outer Before runs before operand evaluation.
- Advice at exit. Normal exit runs AfterReturning, then After. A failure runs AfterThrowing, then After, and keeps the exception. A failing AfterReturning hands its exception to AfterThrowing. A failing AfterThrowing still runs After, and a failing After takes precedence. A `return` is a normal exit. A failure while evaluating arguments is inside the exit Advice's monitoring.
- Runtime conditions. `CFlow` includes the entry and `CFlowBelow` excludes it, also in recursion, decided per layer at run time. A false condition skips the whole layer, and conditions of lower layers see the arguments that `proceed` replaced. Woven runs restore the control-flow counters on every exit.

For a terminating named call, `ref_call_caller_locals` ties the caller's locals to the operands actually entered in that execution. Skipping the operands preserves the initial locals. When evaluation reaches the operands, it uses the globals left by Before and preserves writes up to and including an operand that throws or returns. Reaching an empty list is a separate case.

The theorem index is in `formal/lean/README.md`. During `lake build`, Lean audits the transitive axiom dependencies of 56 theorems. It rejects dependencies outside `propext`, `Classical.choice` and `Quot.sound`. The audit examines declarations directly under `AspectWeaver.Statements` imported by the public module. With two auxiliary predicates excepted, every proposition or proposition-valued family requires a listed proof. A proof of a family must quantify all its arguments.

## Conformance scenarios

There are 40 conformance scenarios (C01–C40). They compare the value or exception and the order and number of events. C07 checks rejection of cyclic precedence, C23 and C24 check the final global `g`, and C33–C36 also check the caller's local after the call.

- The Julia side is `test/model_conformance.jl`, registered in the test group `call-execution`. It weaves each program with the real `weave`, runs it and compares the result with the expectation. For C23 and C24 it also compares the value of `g` after the run.
- The Lean side is `formal/lean/AspectWeaver/Conformance.lean`. The kernel checks the same expectations, for both the reference semantics and the woven program, during `lake build`. For C23 and C24 it also compares the final `g` of both runs. For the same program without the write to `g`, it checks that outcome and trace still agree and only this comparison fails. The Julia side checks the same.

The scenarios cover Pointcut composition (C01 to C04), precedence (C05 to C07), nested Around with `proceed` called zero, one and two times and single evaluation of arguments (C08 to C11), Advice on each exit path (C12 to C17), `RuntimeArgs`, `RuntimeIf`, `CFlow` and `CFlowBelow` (C18 to C21), `RuntimeIf` decided again on the arguments replaced by an outer Around's `proceed` (C22), and the final value of a global written before a normal exit and before an exception (C23, C24).

C25–C28 cover result types, integer boundaries, caught and rethrown errors, and `RuntimeArgs(:Int)`. C29 and C30 distinguish name resolution from arity dispatch. C31 and C32 check source operator selection and operand order. In C33–C36 the final local depends on framing, failure partway through the operands, or a throwing Before.

C37–C39 check 18 inputs covering unary arithmetic and variadic addition. They compare operand order, result types, `MethodError` and the Advice on each exit path. C40 calls an undefined global and an uninitialized captured local in succession in one program.

These cases sample Julia's behavior on specific inputs. The table in `formal/lean/README.md` maps their IDs to the sources.

## Correspondence with Julia execution

Addition and subtraction wrap to signed 64 bits when both inputs are representable. Although `true == 1`, `RuntimeArgs(:Int)` excludes `true`. The recursion theorems quantify over all natural numbers. Julia's 64-bit countdown represents initial values from 0 through 9223372036854775807. The model preserves a generated exception's class and the value of a user-thrown string. Its observations omit exception fields, object identity and backtraces.

For named positional calls, the model author supplies a `LookupSite` at each source call. A local captured by a closure takes `captured`, and an ordinary call takes `ordinary`. The site and the target version's `Prog.timing` determine when lookup happens. With `call_scope=:complete`, an effectful argument and a missing global name, Julia 1.10.12 evaluates the argument before raising `UndefVarError`. Julia 1.13.1 raises it before the argument runs. On 1.10.12 the captured-local example and inert literal operands also use early lookup. With a bound name, replacing Around can skip dispatch. Calling `proceed` with the original wrong arity raises `MethodError`. The model has one declaration per name and omits general Julia method selection and mutable callable bindings.

Source operators `+`, `-`, `<`, `<=`, `>`, `>=`, `==` and `!` are selectable calls with their original spelling and operand order. Operations generated for guards and `proceed` introduce no further selection sites.

## What is left out

The model does not cover the following. The full list is the "Omissions" section of `formal/lean/README.md`.

- Introductions, the XML and XPath form of Pointcuts, and the string form of Pointcuts.
- Broadcast calls, macros, keyword and splat arguments, types and default arguments.
- Diagnostics, the `Tools` API, performance, and the lifetime and isolation of registrations.
- Assignment, reference, `for`, generator, module and struct join points.
- `@AdviceRewrite`, `@AdviceAppendFront`, `@AdviceAppendBack` and `@AdviceAfterCompletion`.
- `RuntimeTarget`, `NamePrefix`, `Tagged` and other conditions that need syntax or source information.
- Tasks and `propagate_tasks=true`; the model is single-threaded.

The state the implementation keeps, such as diagnostics, registration lifetime, Tasks and `propagate_tasks=true`, is checked with TLA+ models on [State model checking](state-models.md).

Also, Advice code in the model runs with fresh locals and cannot read or write the caller's local variables, whereas Julia callbacks are closures and can. The other simplifications are listed in the "Simplifications" section of `formal/lean/README.md`.

## How to build and check

You need only [elan](https://github.com/leanprover/elan). It fetches the Lean version pinned in `formal/lean/lean-toolchain` (`v4.36.0`) on first use in `formal/lean/`. The only dependency is Lean itself; Mathlib is not used.

Run these in `formal/lean/`.

```sh
lake build
lake exe trustcheck
lake exe trustcheck --fixtures TrustCheckFixtures
lake env lean AspectWeaver/Audit.lean
```

The first three commands match the `Lean` workflow. The lexical scanner detects `sorry`, `admit`, axiom declarations, `native_decide`, `unsafe` and `implemented_by` outside comments and strings. The default scan covers 29 files and fails if the root file or source directory is missing, or the directory has no Lean sources. Sixteen fixtures check the number and line numbers of violations. The last command reruns the axiom audit even with a warm cache and prints the dependencies of each theorem.

Run the Julia side of the scenarios from the repository root.

```sh
julia --startup-file=no --project=. test/run_group.jl call-execution
```

The Lean workflow runs on tags matching `v[0-9]+.[0-9]+.[0-9]+`. The development guide gives the commands for the 21 translation checks and the C11 mutation. [Development guide](development.md)
