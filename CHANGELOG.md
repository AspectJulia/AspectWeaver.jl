# Changelog

## 1.1.0

Changes since 1.0.2.

### Added

- `joinpoint_location(jp)` returns the `JoinPointLocation` of the site an Advice
  generator is generating for during `weave`, in the coordinates of the AST that
  `weave` selects on (the AST after Introductions, the `selection_input` of
  `preview_weave`), which equal those of `select_joinpoints` on the original input
  only when no Introduction changes the selection input. It returns `nothing` for
  a joinpoint built by hand or kept after `weave` returned, and is computed only
  when called.
- `suggest_pointcuts(context, targets; negatives=...)` accepts selected occurrence
  vectors from the same `InspectionContext`, without adding tags. It checks
  structural membership in the full index; callers must supply values from that
  context because equal public fields cannot authenticate their origin. Existing
  tag-based calls remain compatible.
- `suggest_pointcuts` with occurrence vectors from an `InspectionContext` accepts
  `negative_scope_exclusions=true` (default `false`, which changes nothing). For a
  negative example that is a named call whose target gives the same
  `PC(:call_function; pattern, argc)` seed, it adds the candidate
  `Except(base, base & Within(PC(:execution_function; pattern = scope)))`, where
  `scope` is the nearest named function enclosing the negative. Module scopes and
  negatives outside a named function add nothing. At most
  `generation_limits.negative_scope_candidates` (32) such candidates are added, and
  `negative_scope_truncated` reports when the limit cut some of them.
- `check_pointcut_cases` compares static Pointcut match counts with ordered,
  named source cases. It uses trusted preprocessing, which can read literal
  includes; it does not execute source bodies or advice generators. Runtime
  guards remain static candidates.
- `check_event_order` independently checks saved `BehaviorComparison` event
  traces: every guarded event requires a strictly earlier prerequisite. It
  reports rule and event indices without rerunning code or changing comparison
  results or report schemas. Missing events are unavailable; a captured empty
  trace passes, and the check does not require guarded events to occur.
- Completed `BehaviorComparison` results support `report_data` and
  `report_json` with the independent `behavior_comparison` schema version 1.
  The report contains stored match flags, observation names and mismatch count,
  and each run's Boolean `threw` flag. It does not inspect runtime values or
  evaluate the program again; matching observations do not establish whole-program
  equivalence. Existing static and explanation schemas are unchanged.
- `check_pointcut_cases` cases accept an optional `expected_positions`: a vector
  of integer tuples, one per `expected_count`, compared as an unordered set with
  the AST positions of the selected occurrences under `detail=:compact`. A case
  with it passes only when both the count and the positions match; a count match
  with different positions is reported as `position_mismatch`, with the actual,
  missing and unexpected positions. Cases without it keep the count-only check.
  Positions are paths in the preprocessed case AST, not source lines.
- `check_pointcut_cases` takes `limits = PointcutDSLLimits()`, which bounds the read of
  the DSL text as `parse_pointcut(dsl; limits)` does. A DSL over a limit gives the
  `pointcut_parse_error` result with no cases; the limit does not apply to case
  sources. A `limits` value that is not a `PointcutDSLLimits` throws an
  `ArgumentError`.
- `selection_overlap_report(preview)` lists, from a saved `detail=:full` preview,
  the occurrences where two or more Aspects with Advice are planned, with each
  member's Aspect index, registration index, plan index and runtime-guarded flag.
  It reads the stored selections, plans and diagnostics without weaving,
  selecting or running generators. A static overlap is a review hint, not proof
  of runtime interference.
- A Lean 4 formal model of `weave` in `formal/lean/`, with machine-checked proofs that the
  woven program and a reference semantics agree on outcome, trace and final
  globals, covering Pointcut composition, precedence, nested Around, exit Advice
  and the runtime conditions. The proof is about the model, not the Julia source;
  24 conformance scenarios, also asserted in `test/model_conformance.jl`, sample
  the correspondence on outcome and trace, and in two of them on the final value
  of a named global. The documentation page `formal-verification.md` describes the
  statements, the omissions and the build commands, and a tag-triggered workflow
  builds the model and checks that it uses no unproved assumptions.

### Changed

- Around on execution accepts `@goto` and `@label` when both are closed inside a
  nested function (`function`, an arrow, a short-form method or a do-block) in
  the execution body. Such jumps stay in that function after `proceed` moves the
  body. `@goto` and `@label` in the target body itself, `new` in inner
  constructors and quote-interpolated forms are still rejected; with
  `strict=false` the Aspect is still skipped with a diagnostic.
- Advice on the comprehension or its generator inside `Threads.@threads` is
  rejected at weave time with an `ArgumentError` that names `@threads`, also
  with `strict=false` and for CFlow entries. On Julia versions whose
  `@threads` accepts a comprehension (1.14), this used to produce code that
  failed only when evaluated. `outer_constraints` reports these positions, and
  expressions inside the comprehension body stay selectable.
- An inherited child of `include_weaved` restores `SOURCE_PATH` exactly as it was
  before the child ran: a key that held `nothing` keeps `nothing` instead of being
  deleted.
- The user documentation is restructured. Pages gain overviews of the Pointcut and
  Advice kinds, callback arguments, joinpoint fields, `AspConfig` fields and `weave`
  keywords. The inspection and debugging material is split into separate pages for
  suggestions and report data, and the Introduction constraints and Aspect
  configuration have pages of their own.

### Fixed

- `RuntimeArgs` equality distinguishes literal types in stored type syntax on
  every supported Julia series. For example, `Val{1}` and `Val{true}` now
  remain separate as elements of a `Set` or keys in a `Dict`.

- The cache that decides how syntax leaves are copied no longer accepts entries from
  the precompilation run. A package image kept them with that run's world number,
  which a later session could reach with a different method table; the cache is now
  emptied on the first use after loading.
- When an audit rejects the last Advice layer that reads a call frame, the re-emitted
  code keeps the call's ordinary bindings. The cached framed call is restored to a
  native call at the same AST position, without running the generator again, so
  argument evaluation order, keywords and exceptions match the remaining layers.

### Development

- The registration slot, `include_weaved` activation, task-local save and restore,
  the world-stamped copy cache, the record-once rule of weave diagnostics, the
  AfterCompletion monitor states and the preview stages and plan statuses are explicit
  state types and transition functions. `formal/tla/` holds TLA+ models of these
  protocols and of the control-flow counters, the execution exit state and the emit
  retry, with `check.sh`, which runs TLC on every configuration and compares each
  result with its expectation.
- `lake exe trustcheck` in `formal/lean/` now skips Lean character literals (such as
  `'"'` and `'\''`) and raw strings (`r"…"`, `r#"…"#`), so a `"` inside them no longer
  hides or exposes a forbidden word. A string gap (`\` and a line break) keeps its line
  break, so later violations report the right line. Interpolated strings are still
  ignored as a whole.
  `lake exe trustcheck --fixtures TrustCheckFixtures` checks the lexer against fixture
  files, and the Lean workflow runs it.
- The PDF builder accepts `--documenter-timeout-seconds`,
  `--prepare-timeout-seconds` and `--render-timeout-seconds`, with defaults of
  900, 300 and 900 seconds. Each stage shares one deadline across its probes
  and commands, plus one five-second total cleanup budget shared by all its
  commands, cleanup waits and handle closures; only a new stage starts a new
  budget. Exhausting or exceeding the budget (exactly five seconds counts as
  used up) fails as `CLEANUP_FAILED` and is never a pass. Synchronous OS calls
  and pure Python filesystem operations cannot be forcibly interrupted, so an
  overrun is detected after the call returns; owned handles are still released.
- PDF build failures retain partial binary logs and stage outcomes in
  `build-manifest.json`; the first launch, timeout or unexpected nonzero-exit
  failure stays primary with its actual exit code, a later cleanup failure is
  appended as a secondary diagnostic, and later stages remain
  `NOT_RUN`. On Windows, owned children and descendants are contained in a Job
  Object before execution and cleaned up even after the root exits. Batch
  arguments containing embedded double quotes, percent signs or newlines are
  rejected before launch. Actual POSIX containment verification remains pending.
- PDF rendering uses a fresh pending file beside the destination, validates the
  PDF and input identities, then publishes without overwriting an existing file.
  Publication requires hardlink support. Failure rollback removes only files
  whose identities still match the builder's owned files, preserves third-party
  replacements and reports residual paths. `--prepare-only` records preparation
  separately from PDF generation and starts no pfpdf version or render process.
- The PDF builder accepts `--mermaid-js PATH` for an existing Mermaid 11.16.1
  script verified against the pinned SHA-256. Local diagram rendering uses no
  network; invalid local input fails without CDN fallback. Omitting the option
  keeps the pinned CDN path.
- The PDF builder accepts `--julia PATH` to select an existing executable. It
  resolves the selection once, uses it for version detection and Documenter, and
  records its absolute path, SHA-256 and version in both manifests. Omitting the
  option keeps PATH lookup; an invalid explicit selection fails without fallback.
- Benchmark runners validate every effective depot component before creating
  output or launching a child, rejecting paths that contain the platform depot
  separator. This includes the output depot, a used default home depot and both
  raw and resolved explicit fallback paths. Existing valid path behavior is
  unchanged.
- The sample benchmark preparation and runners accept `--fallback-depot PATH`
  to select one existing cache directory. Defaults remain unchanged, including
  the first depot used by each runner. Ambient `JULIA_DEPOT_PATH` is ignored;
  offline mode, disabled automatic precompilation and one Julia/BLAS thread
  remain in effect. The option adds no installation, cache copying or
  synchronization and does not enforce operating-system write protection.
- New sample `inventory.json` and improvements `fixed-input.json` packets
  freeze the ordered depot paths and controlled settings in
  `sample_environment`. Runs require the same effective configuration.
  Legacy packets without this field accept only the omitted option and
  historical defaults. To choose an explicit cache for legacy inputs or change
  a frozen configuration, prepare again in a fresh output directory; existing
  fixed inputs are never migrated in place. Improvements `summarize` rejects
  the launch-only option. Selected paths are logged, so avoid secrets in
  directory names.
- `run_startup_weave.py --prepare-only` accepts
  `--process-timeout-seconds`: positive finite seconds up to 2700, default 180.
  Preparation freezes this setting for all 15 jobs; execution rejects an explicit
  override. A missing setting alone defaults to 180, but existing command and
  runner fingerprint checks still reject old packets prepared by a different
  runner. Prepare those inputs again in a fresh output directory.
- `run_sample_performance.py` recovers its directly owned child on parent-side
  interruption or failure after launch, before attempting diagnostics, and keeps
  the original exception and available failure evidence. Cleanup kills a running
  child and waits for it, including when the child has already exited.
- `run_performance_probes.py` limits its optional PowerShell background snapshot
  to 30 seconds and records whether it was available, unavailable, timed out,
  failed to launch or exited nonzero. Snapshot failure does not relax the required
  Julia process, CSV or input-drift checks.
- The single-process `Pkg.test()` no longer stops at globals that `test/cflow.jl`
  left in `Main`. Its quoted code, run with `Core.eval`, is now inside a `let`, so
  `parent`, `before` and `inner` are no longer bound in `Main`.
- The Julia sources changed for the call-binding and suggestion fixes are formatted
  with `scripts/format_julia.jl`.
- The PDF builder uses pfpdf 0.7.0 and accepts `--pfpdf-template PATH` for the
  shared `carmine-technical` template directory.
- The `carmine-technical` PDF template is bundled under `docs/pdf/`, and the PDF
  workflow no longer fetches a separate repository for it.

## 1.0.2

Changes since 1.0.1.

### Changed

- `to_xpath` renders a union as one flat list of clauses instead of nested
  parentheses, so a long chain of unions, or an intersection or exclusion built
  on one, stays below libxml2's nesting limit. Operands that render to the same
  text collapse into one clause. The same flat form is used when a union is
  combined into a larger XPath predicate.
- `AspectBundle` names escape a backslash, `[`, `]` and `.` in an instance or a
  key with a preceding backslash, so different instance and key pairs always
  produce different Aspect names. Names built from keys without these
  characters are unchanged.
- `InspectionContext` keeps one structure index for each combination of the
  opt-in occurrence kinds (index-less reads, operations and default arguments)
  and reuses it across selections. Repeated selections no longer rebuild it, at
  the cost of holding up to seven extra indexes for the life of the context.
  Query results are still kept per call and are governed by
  `clear_selection_cache!` and `query_cache_capacity` only.

### Fixed

- A `return` inside a function nested in the code returned by a `@generated`
  function no longer counts as a return of that code, so AfterReturning is no
  longer rejected for it. A `return` in a signature position that runs in the
  enclosing code still counts. Julia itself rejects closures in code returned
  by a generator, so such code fails at evaluation as it does without weaving.

### Development

- The PDF builder follows the block and inline rules of Julia's Markdown parser
  when it finds links and code regions, including those inside lists, quotes,
  footnotes and admonitions. Code, queries and external links are kept intact,
  external links are classified by their parsed origin, and fallback heading
  anchors no longer collide with Documenter ids. The builder rejects local
  images, which cannot be shown in the PDF.
- The benchmark runners are stricter. A probe that exits 0 without its expected
  non-empty CSV fails, and `run_startup_weave.py` refuses an incomplete run, an
  emptied, shortened or redirected frozen plan, and input drift seen at any
  point of the run. `prepare_sample_performance.py` writes a validated
  `Project.toml` for paths that need TOML escaping. Primary coverage counts only
  one fixed file that applied the same nonzero match in every run and trial.
  `runtime_summary.py` refuses an output that is one of its inputs, by path or
  as a link, and rejects a case whose checksum differs between processes that
  ran the same iteration count.

## 1.0.1

Changes since 1.0.0.

### Changed

These inputs are now rejected or reported differently. Each one previously
produced wrong code, a lowering error or a misleading result.

- Qualified lowering-only callees such as `Base.ccall`,
  `Core.Intrinsics.llvmcall` and `GlobalRef(Base, :llvmcall)` are rejected by
  WithArgs and Around, like the bare names.
- With `call_scope=:complete`, a `local` declared in a top-level statement is
  a binding of that statement. Calls in `try`, generators and comprehensions
  inside such a statement are rejected.
- A return type whose user macro may hide a closure is rejected together with
  a body local or reassignment, because the sharing cannot be verified.
  `@NamedTuple` and `@Kwargs` are transparent.
- With `strict=false`, an unsupported return type is recorded as
  `:unsupported` and skipped instead of stopping with `:internal_error`.
- AST Advice with a `break`, `continue` or `@goto` that leaves the added code
  is rejected at a framed call. A generated `@goto` that crosses an After or
  AfterCompletion monitor is rejected too.
- `explain_selection` finds a read without an index, a short-circuit or chained
  comparison and a default value by position and kind. A numeric `id` of one of
  them is an `ArgumentError` when the input holds more than one of these sorts.
- `try_preview_weave` reports a match-count violation at `:selection`, and every
  failure from emission onward at `:weave`.
- `check_registration` and `setupasp` refuse, before defining anything, a
  registration that would replace a keyword method during precompilation.

### Fixed

#### Execution and return types

- A `return` written in a return type leaves the method. Advice and the body do
  not run, as in Julia.
- `@__FUNCTION__` in a return type evaluated in the frame refers to the original
  function. When only the annotation of a method with keywords uses it, Julia
  1.13 returns the hidden keyword body and woven code returns the function.
- Reassigning a named callable receiver no longer leaks out of the frame, with
  or without Around.
- A body or short-circuit that ends with a `@label` no longer fails in lowering.
- A guarded Around or Rewrite between the body and an AppendBack converts the
  value when it reads it, and an AppendBack that replaces the value no longer
  converts it first.
- A dynamic condition on an Aspect without Advice is not run.
- An execution `CFlow` entry reads no arguments, so `@nospecialize` no longer
  rejects it.
- A single typed destructuring arrow argument works with WithArgs and Around.
- `local x::Int = 1` and `global g += 1` no longer count as body bindings, which
  rejected valid functions.

#### Calls, references and assignments

- A `local` in a `while` condition or the first `for` iterator stays in the
  enclosing block, so its scope matches Julia.
- A global `x::T = v` with WithArgs evaluates `T` before `v`, as Julia does.
- Temporaries of WithArgs at top level, including the argument tuple of After
  and AfterThrowing, are local, so values are released and re-entry is safe.
- A typed comprehension keeps its temporaries local, and a `return` in its
  iterator leaves the enclosing method.
- Generated-code analysis reads `local` and `global` function declarations and
  scopes default arguments like the source analysis.
- Tagged (`@attr`) type assertions, splat indices, documented modules and
  structs, `@static` blocks, `@nospecialize` and anonymous typed arguments keep
  their meaning.
- The location of a default value is the line of its right-hand side.
- Equal label names in default values and in the body no longer reject a goto
  that stays in the body.

#### Introductions

- A vararg source constructor can delegate to an original-arity constructor in
  a streamed file.
- A `where` binder named `Type` no longer hides a `Core.Type` constructor from
  the collision check.
- A bare `new` reads the constructor receiver on entry, so a local cannot shadow
  its type parameters.
- A literal `elseif` condition proves a branch dead.
- `@attr` in a field default is honored, including in `@kwdef`.
- A literal `include` inside an ordinary expression takes part in the collision
  check.

#### Tools

- `compare_woven` tells apart `#` types owned outside the compared module.
- Displaying a Pointcut with a circular or very deep `Expr` no longer overflows
  the stack. The strict writer still rejects such a value.
- An exact-name selection no longer interns the display text of computed names.

### Performance

- Keyword conditions, adjacent built-in conditions and alternating filtered
  unions no longer grow quadratically. A selector with many distinct keyword
  names no longer exceeds the XPath limit.
- Precedence checks, precedence projection, Pointcut display, field Introductions
  with independent bounds, `report_data`, `suggest_pointcuts` module paths and
  display paths use memory proportional to their input.
- Unmatched struct Introductions return without reading every declaration, and
  run-time matching of more than 16 keywords reads each name once.

### Development

- The benchmark summarizers reject missing or inconsistent runs. In particular,
  the supplemental summary reports matching coverage only when every trial of
  all three processes applied the same nonzero match.
- The benchmark runners detect input drift and honor `--timeout-seconds`, and
  `test/run_parallel.jl` no longer loads a whole log to print its tail.
- GitHub Actions use `julia-actions/setup-julia` v3 and `actions/setup-node` v7.

## 1.0.0

Changes since AspectJulia 0.1.0-DEV (commit `812ae7f`). This release does not
keep backward compatibility and has no switch for the previous behavior.

### Package

- The package is renamed from **AspectJulia** to **AspectWeaver**; use
  `using AspectWeaver`. The compatibility package `AspectJulia`
  (`lib/AspectJulia`) keeps `using AspectJulia` working by re-exporting every
  AspectWeaver name with the same bindings.
- Julia 1.10 or later is required (previously 1.6). The `Dates` dependency is
  gone.
- Public names are defined in the submodules `AspectWeaver.Weaving` (weaving,
  configuration, registration) and `AspectWeaver.Tools` (inspection, preview,
  candidate generation); the root module exports the same bindings.

### Breaking changes

- **`@AdviceAround` receives `proceed`.** In 0.1.0-DEV `@AdviceAround` was meant
  as a weave-time AST replacement taking `(jp, original)`. That is now
  `@AdviceRewrite` / `@ADRewrite`. `@AdviceAround` / `@ADAround` builds a
  run-time function that receives `proceed`; a `(jp, ex)` generator passed to
  it raises an `ArgumentError` that points to `@AdviceRewrite`.
- **AfterRunning is AfterReturning.** `@AdviceAfterRunning`,
  `@AdviceAfterRunningWithArgs` and their aliases `@ADAfterRunning`,
  `@ADAfterRunningA`, `@ADAfterR`, `@ADAfterRA` are replaced by
  `@AdviceAfterReturning` / `@AdviceAfterReturningWithArgs` and the aliases
  `@ADAfterReturning`, `@ADAfterReturn`, `@ADAfterReturningWithArgs`,
  `@ADAfterReturnArgs`.
- **Renamed and removed aliases.** `@ADBeforeA`, `@ADAfterA` and
  `@ADAfterThrowingA` are now `@ADBeforeArgs`, `@ADAfterArgs` and
  `@ADAfterThrowArgs` (or the `...WithArgs` forms); `@ADAppendF` /
  `@ADAppendB` are now `@ADAppendFront` / `@ADAppendBack`; `@PCAssignArray` /
  `@PCAssignAry` are now `@PCAssignArr`; `@PCAssignSt` is now
  `@PCAssignStruct`; `@PCSt` is now `@PCStruct`.
  `@PointcutMutableAssignmentStruct`, `@PCMutAssignStruct` and
  `@PCMutAssignSt` are removed (use `@PointcutAssignmentStruct`).
- **Removed names.** The JoinPoint short names (`JPCallFunc`, `JPExecFunc`,
  `JPAssign`, `JPRef`, `JPStruct` and the rest; use the full `JoinPoint...`
  names), `unpack`, `printepath` and `ExprUtil`.
- **Default Aspect order.** Without constraints, the first registered Aspect
  now has the highest precedence (its Advice runs outermost); in 0.1.0-DEV the
  last one did.
- **Layered Advice.** Each Aspect forms one layer at a joinpoint: Before,
  Around and AfterReturning, with AfterThrowing/After monitoring the layer.
  Previously the Before and After advice of every Aspect shared one block
  around the original code.
- **WithArgs information is type-preserving by default.** `info.args` is a
  Tuple and `info.kargs` a NamedTuple. The previous Vector/Dict form is
  available with `:mutable`, e.g. `@AdviceBeforeWithArgs :mutable (jp -> ...)`.
- **Errors raise instead of logging.** Invalid configuration, combining two
  Advice of the same kind with `&`, a generator with the wrong arguments or a
  non-`Expr` result, and Advice that a Pointcut does not support raise an
  `ArgumentError`; previously they were logged and weaving continued.
  Unsupported syntax can be recorded instead with `strict=false` (see Added).
- **Quieter logging.** Loading the package no longer replaces the global
  logger, and weaving no longer logs the working directory, the joinpoint count
  or the registered tool list. `AspConfig(debug_printgeneratedsyntaxtree=true)`
  is now `debug_print_generated_syntax_tree` and defaults to `false`.
- **Pointcut text.** `show` and `string(pc)` print Julia source such as
  `PC(:call_function; pattern=:f, argc=2, file="", line=0)` instead of forms
  such as `PointcutCallFunction(f)` and `PointcutXPath("//call")`, and
  `parse_pointcut` reads it back. `convert(String, pc)` for Pointcuts is
  removed; use `string(pc)`.
- **Structural XML.** `@PointcutXPath` must select joinpoint elements
  (`//*` is an `ArgumentError`). `function` elements describe their arguments
  with `argcount` and `argN_kind`, `argN_name`, `argN_type`, `argN_variadic`,
  `argN_default` instead of a single `args` attribute.
- **`@PointcutModule` / `@PointcutStruct` flags.**
  `@PointcutModule(:M, notbare)` and `@PointcutStruct(:S, mutable)` match only
  the specified kind (ordinary module or baremodule; `struct` or
  `mutable struct`).

### Fixed

- In 0.1.0-DEV, weaving with `@PointcutCallFunction`,
  `@PointcutExecutionFunction`, `@PointcutAssignment`, `@PointcutModule` or
  `@PointcutStruct` raised an error, `@AdviceAround` could not be constructed,
  and `@AdviceAppendFront` / `@AdviceAppendBack` called their generator with
  the original expression and replaced it. These now work as documented;
  Append generators take only the joinpoint and add an expression before or
  after the original one.

### Added

#### Weaving entry points and configuration

- `weave(expr, aspects; config, dir, diagnostics, strict, call_scope)` returns
  the woven AST without registering anything.
- `@weave aspects begin ... end` weaves and runs code in place, `@setupasp`
  registers the `asp` tools from a macro, and `include_weaved(scope, path)`
  with the `@useasp` marker weaves a file from the marker onward.
- `Aspect(pointcut, advices; name=:A)` and `precedence=[:A => :B]` on `weave`
  and `setupasp` order Aspects explicitly.
- `AspConfig` options `strict` (default `true`) and `expand_dot_macro`
  (expands Base's `@.` before selection; default `false`).
- `call_scope=:fragment` / `:complete` states whether the input contains the
  bindings that call WithArgs/Around need to fix the evaluation order. With
  `:complete`, the default argument expressions of a method are analysed, so
  calls inside methods with defaults can take call WithArgs/Around.
- `include_weaved(mapexpr, scope, path)` (also with a do block) applies a user
  expression transformation to each top-level expression before weaving it,
  and `include_weaved(scope, path; call_scope=:complete)` weaves the statements
  after the marker as a complete program.
- `check_registration(scope; config, toolsetname_header)` returns the names
  `setupasp` would generate, their collisions with existing bindings and
  whether registration is allowed, without changing the scope.

#### Advice

- `@AdviceAround` / `@AdviceAroundWithArgs` with `proceed` on calls (including
  do-syntax calls) and on executions of named and anonymous functions.
  `proceed` can be called zero or more times, and
  `proceed(args::Tuple, kwargs::NamedTuple)` replaces the arguments of a call
  or re-runs a function body with replaced bindings. Tuple- and
  property-destructured arguments are destructured again on every `proceed`.
- `@AdviceRewrite` for weave-time AST replacement.
- `@AdviceAfterCompletion` / `@ADAfterCompletion` on calls and executions
  receives the final state of its layer once, as a `CompletionEvent`
  (`Returned`, `Threw` or `Transferred`).
- WithArgs on calls with splats, keyword splats, type assertions, computed or
  indexed callees, parametric constructor callees such as `Ref{Int}(x)` and
  `Module.f`, and on executions with unnamed typed, default, variadic,
  keyword, destructured and `@nospecialize` / `@specialize` arguments.
- WithArgs on assignments, update assignments (including destructured ones)
  and references, passing `refs`, `value` and `op`, including references and
  assignments whose base is a computed expression (`factory().field`,
  `factory()[i] = v`).
- After/AfterThrowing on simple variable assignments; Before and exit Advice on
  struct definitions; Before on module definitions. AfterReturning on a struct
  receives the definition's value `nothing`. With AppendBack or Rewrite code on
  the struct, the whole keeps the last value of that code, and the return value
  of AfterReturning does not replace it.
- Before, After, AfterReturning and AfterThrowing on `@generated` functions,
  including docstrings, `@inline`, the short form, defaults and keywords. Their
  callbacks may call functions with keyword arguments.

#### Pointcuts and conditions

- New Pointcuts: `@PointcutReference` / `@PointcutReferenceArray` /
  `@PointcutReferenceStruct`, `@PointcutUpdateAssignment`, `@PointcutFor`,
  `@PointcutGenerator`, `@PointcutExecutionDoBlock`,
  `@PointcutExecutionArrow` and `@PointcutExecutionAnonymousFunction`, each
  with `PC...` short names.
- `@PointcutCallFunction(:f, argc)` and `@PointcutAssignment(:x, T)` (a type
  annotation written on the left-hand side) narrow selection.
- `Pointcut(kind; ...)` / `PC(kind; ...)` build any of the 22 Pointcut kinds
  from keywords, e.g. `PC(:xpath; xpath="//call")`. The kinds
  `:macro_call`, `:macro_definition`, `:short_circuit` (`x && y`, `x || y`),
  `:chained_comparison` (`a < b <= c`) and `:default_argument` (the evaluation
  of an argument's default value) have no dedicated macro.
  `PC(:reference_array; index_count=0)` selects zero-index reads `r[]`.
- A call whose callee is a `GlobalRef`, as macros and generated code insert,
  has no name: a Pointcut with `pattern` does not select it, while
  `PC(:call_function)` without `pattern` and XPath `//call` do.
- Property destructuring `(; a, b) = x` and slurping `a, rest... = x` are
  assignment joinpoints without an opt-in, as tuple destructuring is:
  `PC(:assignment)` without `pattern` also selects their variables, and
  WithArgs receives `(type=:property, value=name)` and
  `(type=:rest, value=position)` in `refs`.
- `a | b` and `a & b` build union and intersection Pointcuts, and
  `Except(base, exclude)` (`ExceptPointcut`) their static set difference.
- Static conditions `NamePrefix`, `Tagged` (tags from `@attr`), `ModulePath`,
  `Within`, `WithinModule`, `Broadcasting`, `InSourceFile` and `AtSource` (the
  file and line of the selected code), `HasKeyword` (a declared keyword
  argument), `HasWhereUpperBound` (an explicit `where` upper bound) and
  `ReferenceKind` (the last operation of a reference), attached with
  `pc & condition`.
- Dynamic conditions `CFlow`, `CFlowBelow` (optionally propagated to child
  Tasks with `propagate_tasks=true` on Julia 1.11 or later), `RuntimeArgs`,
  `RuntimeIf` and `RuntimeTarget` (the callee that the call frame resolved),
  decided at run time at call, execution, assignment and reference
  joinpoints, and also usable with `@AdviceRewrite` and Append Advice.
  `RuntimeArgs` accepts bounds such as `AbstractVector{<:Real}` and tuple type
  parameters such as `NamedTuple{(:x, :y)}`, and `RuntimeIf` accepts a
  `GlobalRef` to a provider module's predicate.
- `capture_cflow_context()` and `with_cflow_context(f, context)` carry the
  propagated CFlow state to existing worker Tasks.
- Function argument conditions with the `ArgumentSpec` helpers `AAny`,
  `AType`, `VAAny`, `VAType`, `KAAny`, `KAType`, `KVAAny` and `KVAType`.
- Broadcast calls and assignments (`f.(xs)`, `xs .+ ys`, `dest .= rhs`) and
  dotted `.&&` / `.||` / chained comparisons are selectable.
- `parse_pointcut(text)` reads the text printed by `show` / `string(pc)` back
  into an equal Pointcut without evaluating it, and `parse_condition(text)`
  reads a condition saved on its own. Both take
  `limits = PointcutDSLLimits(...)` for tighter limits in one call.

#### Introduction

- `Introduction` adds methods, outer constructors, a supertype
  (`IntroducedSupertype`) and fields with defaults (`IntroducedField`) to
  selected structs, with collision checks against existing methods. Pass it to
  `weave` / `setupasp` with `introductions=...`.
  Documented structs, `@kwdef` structs and mutable structs with `const`
  fields can be selected; an introduced method that would replace the keyword
  constructor of `@kwdef` is a collision.
  A collision error shows the existing and new declarations, the positional
  arity at which they overlap, the argument types compared there, the parts
  not compared (defaults not passed, an empty vararg tail, keyword arguments)
  and the where variables that arity does not need.
  Each declaration of a repeated module name is checked as its own collision
  space, as Julia replaces the earlier module.
  Original-arity constructors of parametric structs use Julia's own
  constructor signature shape, and a field default may name a type parameter.
  Introduced and source methods may end with a literal fixed-length
  `Vararg{T, N}`, which is compared as N positional arguments of type `T`.
  Methods of callable objects of a selected struct, `(self::T)(...)`,
  `(::T)(...)` and `(self::T{P})(...) where {P}`, can be introduced; their
  collision keys contain the receiver's type but not the receiver's name.

#### Inspection, diagnostics and reuse

- `WeaveDiagnostic` records (via `diagnostics=`) with selection and
  application counts and `JoinPointLocation`s, and `summarize_diagnostics`.
  The error and record of a failed Advice generator name the Aspect and the
  target, the record keeps its `backtrace`, and `message_fallback` marks a
  message whose exception could not be shown.
  `strict=false` keeps unsupported locations unchanged and records them.
- `select_joinpoints`, `preview_weave` / `render_preview`, and
  `inspect_support` / `prepare_inspection_context` show selections and
  before/after code without registering anything. `preview_weave` also takes
  a prepared `InspectionContext` with a bundle, saves the plan of each
  occurrence (`OccurrencePlan`), the CFlow entries (`CFlowEntryPlan`) and the
  constructors introductions place (`IntroductionConstructorPlan`), and with
  `detail=:generated` or `:summary` saves less. `try_preview_weave` returns a
  `PreviewFailure` with what was recorded instead of throwing, and
  `diff_previews` compares two previews.
- `inspect_support(...; detail=:compact)` and `detail=:counts` keep fewer
  results (`CompactSupportInspection`, `CountSupportInspection`), and
  `inspect_support_source` adds a parsing stage for source strings.
  `outer_constraints` reports the outer macro or broadcast that constrains a
  selected position, `included_files` lists the files that preprocessing read,
  and `selection_cache_stats` / `clear_selection_cache!` inspect and clear the
  selection cache of a context.
- `explain_selection(context, pointcut)` explains why each occurrence is or is
  not selected, and `explain_precedence` explains an Aspect order or a
  precedence cycle.
- `compare_woven` / `assert_woven_matches` run the original and the woven code
  and compare chosen observations (`BehaviorComparison`).
- `report_data` / `report_json` turn selection, support, preview and
  diagnostics results into plain data or JSON (`schema_version = 2`),
  including the included files, outer macro constraints, guarded counts,
  the parsing stage of a source inspection and the planned introduction
  constructors of a preview. The result of `explain_selection` keeps
  `schema_version = 1`.
- `suggest_pointcuts` / `render_suggestions` propose Pointcuts from
  expressions marked with `@attr`, also from an `InspectionContext`.
  `negative_tag` marks expressions not to select (`forbidden_hits`),
  `advices` adds a static check of each candidate against the given Advice,
  and candidates for function definitions can use the declared argument
  signatures.
  `rank_suggestions` keeps the candidates within limits on misses, extras
  and forbidden hits and orders them by a chosen objective
  (`RankedSuggestions`).
- `inspect_aspects`, `filter_aspects`, `reorder_aspects` and `reconfigure`
  snapshot, rearrange and reconfigure a configuration
  (`AspectConfiguration`), which `weave` and `setupasp` accept.
  `filter_aspects(...; precedence=:project)` keeps the precedence that passed
  through the removed Aspects.
- `AspectBundle` lets a module provide named Pointcuts, Aspects and
  Introductions to other modules; `instance=` names several bundles from one
  factory apart.
- `expect_matches=Dict(:name => count)` on `weave` and `preview_weave` with
  a list of Aspects, a configuration snapshot or a bundle declares how many
  occurrences each named Aspect statically selects (an integer or a range);
  outside it, the weave throws an `ArgumentError` before any Advice generator
  runs, also with `strict=false`. The Aspects of a bundle are named by their
  qualified names, such as `Symbol("Provider.audit")`.
- `max_output_nodes=n` on `weave` and `preview_weave` with a list of Aspects,
  a configuration snapshot or a bundle limits the `Expr` occurrences of the
  generated code. Each Advice layer is counted as it is built and the output
  at the end; over the limit, the weave stops before the next layer, records
  an `:output_limit` diagnostic with the position, layer and Aspect, and
  throws an `ArgumentError`, also with `strict=false`.

#### Performance

- When every Pointcut is built in, `weave` selects joinpoints during a single
  AST walk without building the XML index.
- The default type-preserving WithArgs form avoids the per-call allocation of
  the Vector/Dict form.
