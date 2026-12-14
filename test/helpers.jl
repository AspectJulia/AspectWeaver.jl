"""Execute a fixture in a fresh module and retain observable outcomes and input mutation."""
function run_fixture(fixture; transform = identity)
    scope = Module(gensym(:Fixture))
    Core.eval(scope, deepcopy(fixture.init))
    input = deepcopy(fixture.body)
    original = deepcopy(input)
    # Transformation failures must fail the test, not become fixture exceptions.
    output = transform(input)
    value = nothing
    exception = nothing
    threw = false
    trace = nothing
    try
        value = Core.eval(scope, output)
    catch err
        threw = true
        exception = err
        trace = catch_backtrace()
    end
    observation = Core.eval(scope, fixture.observe)
    (;
        scope,
        value,
        observation,
        exception,
        threw,
        trace,
        exception_type = threw ? typeof(exception) : nothing,
        input_unchanged = isequal(input, original)
    )
end

"""
Compare a fixture run with and without `transform`. Exceptions are compared by type
identity unless `exception_projection` is given; it receives each run's outcome
(including `outcome.scope`) in the latest world, and its two results are compared
with `isequal`. Use it for exception types defined by `fixture.init`, which differ
between the two fresh modules. A projection should first check that the exception is the type in
`outcome.scope`, since `nameof` alone matches a same-named type of another module.
"""
function compare_fixture(fixture; transform = identity, exception_projection = nothing)
    original = run_fixture(fixture)
    transformed = run_fixture(fixture; transform)
    @test original.scope !== transformed.scope
    @test original.threw == transformed.threw
    @test isequal(original.value, transformed.value)
    @test isequal(original.observation, transformed.observation)
    if isnothing(exception_projection)
        @test original.exception_type === transformed.exception_type
    else
        # The fixture's types are newer than this method's world.
        project = outcome -> Base.invokelatest(exception_projection, outcome)
        @test isequal(project(original), project(transformed))
    end
    (; original, transformed)
end

"""Use the public setup/code API, with its own tool namespace for each transformation."""
function public_weave(
    ex,
    aspects = Aspect[];
    call_scope = :fragment,
    config = AspConfig(
        preserve_linenumbernodes = true,
        debug_print_generated_syntax_tree = false
    )
)
    scope = Module(gensym(:Weaver))
    setupasp(aspects; config, scope)
    Base.invokelatest(
        () -> getfield(scope, Symbol(config.toolsetname_header, :_code_nr))(ex; call_scope)
    )
end

"""
Outcome of a child process started by a test. Its display shows the exit status,
the command arguments, and the captured output, but never the command environment,
which may carry tokens or keys inherited from the parent process.
"""
struct ChildResult
    args::Vector{String}
    exitcode::Int
    termsignal::Int
    stdout::String
    stderr::String
end

child_succeeded(result::ChildResult) = result.exitcode == 0 && result.termsignal == 0

function Base.show(io::IO, result::ChildResult)
    print(io, "ChildResult(exitcode = ", result.exitcode)
    print(io, ", termsignal = ", result.termsignal, ")")
    print(io, "\n  args: ", Base.shell_escape(result.args...))
    print(io, "\n  stdout: ", repr(result.stdout))
    print(io, "\n  stderr: ", repr(result.stderr))
end

"""Thrown for a failed child process; its message comes from the redacted `ChildResult`."""
struct ChildProcessFailed <: Exception
    result::ChildResult
end

Base.showerror(io::IO, err::ChildProcessFailed) =
    print(io, "ChildProcessFailed: ", err.result)

"""
Run `command` with its environment unchanged, capturing stdout and stderr separately.
A nonzero exit returns a result instead of throwing. A start failure is rethrown
outside the catch block, so the original exception, whose message would show the
environment, is not chained into the report.
"""
function run_child(command::Cmd)
    stdout = IOBuffer()
    stderr = IOBuffer()
    process = nothing
    failure = nothing
    try
        process = run(pipeline(ignorestatus(command); stdout, stderr))
    catch err
        failure = err isa Base.IOError ? "IOError code $(err.code)" : string(typeof(err))
    end
    isnothing(failure) || error(
        "Could not start child process ($failure): ",
        Base.shell_escape(command.exec...)
    )
    ChildResult(
        copy(command.exec),
        process.exitcode,
        process.termsignal,
        String(take!(stdout)),
        String(take!(stderr))
    )
end

"""Return the stdout of a successful child, or throw `ChildProcessFailed`."""
function child_stdout(result::ChildResult)
    child_succeeded(result) || throw(ChildProcessFailed(result))
    result.stdout
end

child_stdout(command::Cmd) = child_stdout(run_child(command))

function reference_expand_attributes(ex)
    ex isa Expr || return ex
    ex.head in (:quote, :inert) && return ex
    w = AspectWeaver.Weaving
    rebuilt = w.rebuild_expr_args(reference_expand_attributes, ex)
    w.expands_macro(rebuilt, w.aj_macros_to_expand) ? w.expand_own_macro(rebuilt) : rebuilt
end
