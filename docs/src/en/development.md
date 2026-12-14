# AspectWeaver development guide

[日本語](../ja/development.md)

Developers resolve dependencies locally and check changes with the usual precompilation and tests.

## Development environment

Prepare Julia and Git. The package's declared support range is in the root `Project.toml`, and the actual CI targets are in `.github/workflows/CI.yml`. When you change the support range, keep both settings, the documentation `Project.toml` and the README declaration consistent.

### Checking supported versions

The required CI tests are Julia 1.10, 1.11 and 1.12 and the regular release (setup-julia's `1`) on each of Windows and Linux. The `pre` preview version is a separate reference job, and the docs are verified on the regular release. You can also run the following locally with each Julia.

```sh
julia --startup-file=no scripts/check_compatibility.jl
```

This script creates a temporary project without a Manifest, `develop`s the working tree, and runs dependency resolution, normal precompilation and the full test suite. With Juliaup, switch between `julia +1.10` and `julia +release`.

## Julia checks

Run the following from the repository root. If loading fails, check the dependency and precompilation errors before running the tests.

Use the first command when preparing the dependencies for the first time. In an environment whose dependencies are already resolved, check loading with the second command and then run the tests you need. Use the third command, the full test suite, to check the change as a whole.

```powershell
julia --startup-file=no --project=. -e 'using Pkg; Pkg.instantiate(); Pkg.precompile()'
julia --startup-file=no --project=. -e 'using AspectWeaver'
julia --startup-file=no --project=. -e 'using Pkg; Pkg.test()'
```

When you modify the transformation, run the original code and the transformed code from separate initial states. Check not only return values but also exceptions, updates to variables and arrays, and the number and order of side effects.

For a localized change, run the regression files for the changed behavior. The published examples alone can be checked with the following command. If you changed only documentation links or explanations, check the affected documents and verify them with Documenter.

```powershell
julia --startup-file=no --project=. -e 'using AspectWeaver, Test; include("test/examples.jl")'
```

### Local test groups

Run the existing test groups that match the impact of the change, each in its own Julia process. First check the list.

```powershell
julia --startup-file=no --project=. test/run_group.jl --list
```

The groups in the catalog are `api`, `selection`, `call-execution`, `ref-assignment`, `registration-state`, `docs-examples`, `tools`, `performance` and `integration`. Each group is defined in `test/catalog.jl`, and `test/test_catalog.jl` checks all tests for duplicates and omissions. Run a target as follows.

```powershell
julia --startup-file=no --project=. test/run_group.jl call-execution
```

Every group loads `test/helpers.jl` and `test/fixtures/semantics.jl` in common. If the matching groups alone are not enough to judge the impact, run the required additional tests in a separate process. Running groups is not a substitute for the whole `Pkg.test()`.

### Running the groups in parallel

To run all groups in a short time, use `test/run_parallel.jl`. It runs each group as `test/run_group.jl` in a separate Julia process at the same time, after the catalog check of `test/test_catalog.jl`. The files it runs are the same as `Pkg.test()`; only the processes differ.

```powershell
julia --startup-file=no --project=. test/run_parallel.jl --jobs 4
```

`--jobs N` is the number of processes that run at once (by default half of the CPU threads, at most 4), and `--log-dir DIR` is where each group's log goes (a temporary directory by default). Listing group names runs only those groups. As `Pkg.test()` does, it passes `--check-bounds=yes` by default, and other flags such as `-O1` are passed to the Julia of each process (write a flag that takes a value as `-t4` or `--threads=4`, so that it is distinguishable from a group name). The `performance` group assumes the optimization level, so when passing `-O1` leave that group out or do not use its result as performance evidence. When a group fails, the exit code is 1 and the summary shows the end of its log. The wall time is roughly that of the longest group.

## Bounded checks for weaving

Run the Alloy check after changing Introduction collision detection. Run translation validation after changing Call Around or argument evaluation in `proceed`. Run both on a release candidate before tagging it. Pushing a `vX.Y.Z` tag runs both checks on GitHub Actions. The ordinary Julia test suite replays the saved Alloy cases in the `registration-state` group and the translation validation regressions in `call-execution`.

### Introduction collisions

Instantiate the Julia project from the repository root. The following examples use sh. The checks use Julia 1.13.1, Python 3.14 and JDK 21. [Julia downloads](https://julialang.org/downloads/), [Python downloads](https://www.python.org/downloads/), [JDK 21 downloads](https://adoptium.net/temurin/releases/?version=21)

```sh
julia --startup-file=no --project=. -e 'using Pkg; Pkg.instantiate()'
work=$(mktemp -d)
curl -fL -o "$work/alloy.jar" https://github.com/AlloyTools/org.alloytools.alloy/releases/download/v6.2.0/org.alloytools.alloy.dist.jar
python formal/alloy/check.py --jar "$work/alloy.jar" --output "$work/results"
```

The runner checks the SHA-256 of the Alloy 6.2.0 release JAR (`6b8c1cb5bc93bedfc7c61435c4e1ab6e688a242dc702a394628d9a9801edb78d`) before starting SAT4J. Give `--output` a new directory to retain verdict logs, witness XML and the generated Julia inputs.

The bounds are two target types, two method names and seven positional signatures. Across those 28 combinations, fixed and default parameters allow 68 declaration shapes. The model allows zero to two original definitions and zero to three ordered Introduction candidates. Expect SAT for the three examples and UNSAT for the three collision assertions. A mutant that overlooks shorter signatures from omitted defaults must yield a counterexample (SAT). The runner replays the four SAT witnesses through `weave` and checks acceptance or the reason for rejection. An unexpected verdict or replay result fails the check.

### Call Around translation validation

Put `lake` on PATH and use Lean 4.36.0 as pinned in `lean-toolchain`. Run the following from the repository root. The model's Lake project is under `formal/lean/`. [Lean installation](https://lean-lang.org/install/)

```sh
(cd formal/lean && lake build && lake exe trustcheck && lake exe trustcheck --fixtures TrustCheckFixtures) &&
julia --startup-file=no --project=. formal/translation-validation/run.jl
```

The validator applies one Around layer to one Call with one or two positional arguments and zero to two calls to `proceed`. It compares the Lean reference, an interpreter for the AST produced by `weave`, and native Julia execution for 21 cases, including exceptions from evaluating an argument or calling the target. It compares the types of values and events. For example, an integer reference result of `1` disagrees with a Julia result of `true`. The event sequence records evaluation counts and order. In the C11 mutant the result remains 6 while the argument evaluation count increases from one to two.

For late lookup on Julia 1.10.12 the interpreter reads the generated tuple binding and its splat. On 1.13.1 it reads the operand passed directly to the call. In either form the C11 mutation evaluates that operand twice.

A passing run prints `normal pass=21 mismatch=0 unknown=0 total=21`, `C11 mutation detected=true` and `unknown controls passed=true`. A normal mismatch, a missing counterexample, unsupported syntax in a required case or an exhausted exploration budget fails the run. Append `--fuel 0` to reproduce budget exhaustion. The result covers the listed inputs and the syntax supported by the interpreter.

In a Windows run with the checks running concurrently, Alloy and Julia replay took about 71 seconds. A clean Lean build and trust check took about 63 seconds, followed by about 38 seconds for translation validation. These measurements exclude tool downloads and dependency setup.

## Documentation checks

User-facing text is kept per language in `docs/src/ja/` and `docs/src/en/`. The documentation entry point is `docs/README.md`.

Check the Japanese text, code examples, local links and commands. Run the build and doctests at the repository root as follows.

```sh
julia --project=docs -e 'using Pkg; Pkg.develop(path=pwd()); Pkg.instantiate()'
julia --project=docs docs/make.jl
julia --project=docs -e '
using AspectWeaver, Documenter
DocMeta.setdocmeta!(
    AspectWeaver, :DocTestSetup, :(using AspectWeaver); recursive=true)
doctest(AspectWeaver)
'
```

`docs/make.jl` reads `docs/src/` directly and writes the HTML to `docs/build/`. It normally only builds and runs doctests, and does not publish. Publishing is limited to CI that explicitly sets `ASPECTWEAVER_DEPLOY=true`.

## Adding to the modules in the package

| Namespace | Module file | Features to add |
| :--- | :--- | :--- |
| `AspectWeaver` | `src/AspectWeaver.jl`, `src/api/` | Only loads the child modules and the API exports |
| `AspectWeaver.Weaving` | `src/weaving/Weaving.jl` | Weaving, selection conditions, Advice, diagnostics, configuration and registration. Place the implementation under `src/weaving/`, organized by responsibility |
| `AspectWeaver.Tools` | `src/tools/Tools.jl` | Features that inspect saved selection results or previews, candidate generation and display |

`Tools` uses the types and functions of `Weaving`, and `Weaving` does not depend on `Tools`. Redefining a shared core type on the Tools side produces a type distinct from the original, so import and use the definition from `Weaving`. Refer to sibling modules within the same package with relative imports. The following is a placement example written inside `AspectWeaver.Tools`, not code to run on its own.

```text
using ..Weaving: Pointcut, Aspect
import ..Weaving: to_xpath
# To add a method to to_xpath, extend the imported original function.
```

Child modules do not automatically inherit their parent's names. For relative names and import rules, see [Submodules and relative paths in the official manual](https://docs.julialang.org/en/v1/manual/modules/#Submodules-and-relative-paths).

Add new files and APIs according to the following rules.

- Include each file only once, from the file of its owning module, and load it after the definitions it depends on. In Julia, the file name of an included file and the module name are independent ([definitions of code loading in the official manual](https://docs.julialang.org/en/v1/manual/code-loading/#Definitions))
- Explicitly export public names from the owning module. `src/api/public.jl` exports, at the root, every name that `Weaving` and `Tools` export, as the same bindings, and documented qualified names that are not exported are maintained in `src/api/compat.jl`. The top-level `src/AspectWeaver.jl` only loads the child modules and these two files
- Creating compatibility APIs by wrapping functions in other functions or by duplicating types cannot keep the same bindings, so reuse the definitions at their definition sites

## Related documents

- Roles of the parts and the direction of their dependencies: [Module structure within the package](modules.md), [How AspectWeaver works](architecture.md)
- Current API and constraints: [Public API and reference tables](api.md) and each usage guide

When changing performance, use the fixed benchmarks (`benchmark/README.md`) and compare time and allocations.
