# Run the test groups of catalog.jl as parallel Julia processes.
#
#     julia --startup-file=no --project=. test/run_parallel.jl [--jobs N] [--log-dir DIR] [flags...] [groups...]
#
# Each group runs `run_group.jl <group>` in a process of its own with the same
# executable and project, so the groups cover the files that `Pkg.test()` covers,
# each in a fresh process. The catalog test (`test_catalog.jl`) runs here first. As
# `Pkg.test()`, the processes get `--check-bounds=yes` unless a `--check-bounds` flag
# is given; other flags such as `-O1` are passed to them (write a flag that takes a
# value as `-t4` or `--threads=4`, so that it is not read as a group name). The output
# of each group goes to a log in the log directory, and the summary names the failed
# groups and their logs.
include("catalog.jl")


function parse_arguments(args)
    jobs = clamp(Sys.CPU_THREADS ÷ 2, 1, 4)
    logdir = nothing
    flags = String[]
    groups = String[]
    i = 1
    while i <= length(args)
        a = args[i]
        value(name) =
            i < length(args) ? args[i+1] : throw(ArgumentError("$name needs a value"))
        if a == "--jobs"
            jobs = parse(Int, value(a))
            i += 2
        elseif startswith(a, "--jobs=")
            jobs = parse(Int, a[(length("--jobs=")+1):end])
            i += 1
        elseif a == "--log-dir"
            logdir = value(a)
            i += 2
        elseif startswith(a, "--log-dir=")
            logdir = a[(length("--log-dir=")+1):end]
            i += 1
        elseif startswith(a, "-")
            push!(flags, a)
            i += 1
        elseif a in TestCatalog.GROUPS
            push!(groups, a)
            i += 1
        else
            throw(
                ArgumentError(
                    "unknown group $(repr(a)); groups: " * join(TestCatalog.GROUPS, ", ")
                )
            )
        end
    end
    jobs >= 1 || throw(ArgumentError("--jobs must be at least 1"))
    any(f -> startswith(f, "--check-bounds"), flags) || push!(flags, "--check-bounds=yes")
    unique!(groups)
    isempty(groups) && (groups = collect(TestCatalog.GROUPS))
    (; jobs, logdir, flags, groups)
end

"""Groups with more files first, so that the longest ones start early."""
ordered_groups(groups) =
    sort(groups; by = g -> -count(entry -> last(entry) == g, TestCatalog.TESTS))

function tail_lines(path, n)
    recent = String[]
    for line in eachline(path)
        length(recent) == n && popfirst!(recent)
        push!(recent, line)
    end
    join(recent, "\n")
end

function run_groups(options)
    project = Base.active_project()
    isnothing(project) &&
        throw(ArgumentError("no active project; run with --project=<package root>"))
    logdir = something(options.logdir, mktempdir(; prefix = "aspectweaver-tests-"))
    mkpath(logdir)
    runner = joinpath(@__DIR__, "run_group.jl")
    julia = `$(Base.julia_cmd()) --project=$project $(options.flags)`
    pending = ordered_groups(options.groups)
    running = Dict{String, Any}()
    results = Pair{String, Any}[]
    started = time()
    println("jobs: $(options.jobs), logs: $logdir")
    try
        while !isempty(pending) || !isempty(running)
            while !isempty(pending) && length(running) < options.jobs
                group = popfirst!(pending)
                path = joinpath(logdir, group * ".log")
                io = open(path, "w")
                process = try
                    run(
                        pipeline(`$julia $runner $group`; stdout = io, stderr = io);
                        wait = false
                    )
                catch
                    close(io)
                    rethrow()
                end
                running[group] = (; process, io, path, started = time())
                println("start  ", group)
            end
            sleep(0.5)
            for (group, entry) in collect(running)
                process_exited(entry.process) || continue
                delete!(running, group)
                close(entry.io)
                ok = success(entry.process)
                seconds = round(time() - entry.started; digits = 1)
                push!(results, group => (; ok, seconds, path = entry.path))
                println(
                    ok ? "pass   " : "FAIL   ",
                    rpad(group, 20),
                    lpad(seconds, 8),
                    "s  ",
                    entry.path
                )
            end
        end
    finally
        # An interrupted run leaves no group process behind.
        for entry in values(running)
            process_exited(entry.process) || kill(entry.process)
            close(entry.io)
        end
    end
    total = round(time() - started; digits = 1)
    failed = [group for (group, result) in results if !result.ok]
    println()
    println("groups: $(length(results)), failed: $(length(failed)), wall time: $(total)s")
    for group in failed
        path = only(result.path for (g, result) in results if g == group)
        println()
        println("---- $group ($path), last lines:")
        println(tail_lines(path, 40))
    end
    isempty(failed)
end

if "--list" in ARGS
    println(join(TestCatalog.GROUPS, "\n"))
else
    options = parse_arguments(ARGS)
    # The catalog test needs no group process; it checks the inventory once.
    include("test_catalog.jl")
    # A script exits on Ctrl-C without running `finally`; the groups must be stopped.
    Base.exit_on_sigint(false)
    run_groups(options) || exit(1)
end
