# Run with each supported Julia/OS pair; never import the repository Manifest.
using Pkg
root = isempty(ARGS) ? dirname(@__DIR__) : abspath(ARGS[1])
println("Compatibility runtime: ", VERSION, " / ", Sys.KERNEL, " / ", Sys.ARCH)
mktempdir() do project
    Pkg.activate(project)
    @assert !isfile(joinpath(project, "Manifest.toml"))
    println("Clean project (no input Manifest): ", project)
    Pkg.develop(PackageSpec(path = root))
    Pkg.instantiate()
    Pkg.precompile()
    Pkg.test(
        "AspectWeaver";
        coverage = get(ENV, "ASPECTWEAVER_COVERAGE", "false") == "true"
    )
end
