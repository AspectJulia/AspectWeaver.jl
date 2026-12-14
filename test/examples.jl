@testset "Published Julia examples" begin
    root = dirname(@__DIR__)
    files = [joinpath(root, "README.md"), joinpath(root, "README.jp.md")]
    append!(
        files,
        [
            joinpath(dir, name) for
            (dir, _, names) in walkdir(joinpath(root, "docs", "src")) for
            name in names if endswith(name, ".md")
        ]
    )
    examples = 0
    # Translations repeat the same fenced source; each distinct block runs once.
    evaluated = Set{String}()
    # Examples over the user-supplied `.sample/` sources (not tracked in Git) run only
    # when that directory is present; elsewhere they are recorded as skipped.
    samples = isdir(joinpath(root, ".sample"))
    for file in files
        for block in eachmatch(r"(?ms)^```julia\r?\n(.*?)^```", read(file, String))
            examples += 1
            block.captures[1] in evaluated && continue
            push!(evaluated, block.captures[1])
            if !samples && occursin("\".sample\"", block.captures[1])
                @test_skip false
                continue
            end
            scope = Module(gensym(:PublishedExample))
            # Evaluate the actual fenced source, including its assertions.
            @test begin
                Base.include_string(scope, block.captures[1], file)
                true
            end
        end
    end
    @test examples >= 5
end
