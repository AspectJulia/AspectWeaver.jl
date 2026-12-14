using AspectWeaver
using Documenter
# Renders ```mermaid blocks on the HTML pages; the PDF builder renders them itself.
using DocumenterMermaid
# DocumenterMermaid loads `mermaid@11`; pin the release docs/pdf/render.mjs uses.
function Documenter.HTMLWriter.domify(
    ::Documenter.HTMLWriter.DCtx,
    ::Documenter.MarkdownAST.Node,
    ::DocumenterMermaid.MermaidScriptBlock
)
    Documenter.DOM.@tags script
    return script[:type=>"module"](
        """
        import mermaid from 'https://cdn.jsdelivr.net/npm/mermaid@11.16.1/+esm';
        mermaid.initialize({startOnLoad: true, theme: "neutral"});
        """
    )
end

docs_repo = get(ENV, "GITHUB_REPOSITORY", "AspectJulia/AspectWeaver.jl")
docs_owner, docs_project = split(docs_repo, '/'; limit = 2)

DocMeta.setdocmeta!(AspectWeaver, :DocTestSetup, :(using AspectWeaver); recursive = true)

languages = [("English", "en", "Home"), ("日本語", "ja", "ホーム")]

guides = [
    # Selecting and advising
    "pointcuts",
    "signatures",
    "attributes",
    "advices",
    "control-flow",
    "calls",
    "references",
    "introductions",
    "introduction-constraints",
    # Weaving and running
    "weave",
    "source-api",
    "configuration",
    "aspect-bundles",
    "aspect-configuration",
    "usage-patterns",
    "sample-usage",
    # Checking results
    "diagnostics",
    "debugging",
    "suggestions",
    "inspection",
    "report-data",
    # Reference and background
    "api",
    "syntax",
    "architecture",
    "modules",
    "compatibility",
    "migration",
    "formal-verification",
    "state-models",
    "aop-comparison",
    "runtime-performance-current",
    "weave-performance"
]

makedocs(;
    modules = [AspectWeaver, AspectWeaver.Weaving, AspectWeaver.Tools],
    authors = "Osamu Ishimura and contributors",
    sitename = "AspectWeaver.jl",
    source = joinpath(@__DIR__, "src"),
    build = joinpath(@__DIR__, "build"),
    remotes = nothing,
    checkdocs = :exports,
    doctest = true,
    format = Documenter.HTML(;
        prettyurls = get(ENV, "CI", "false") == "true",
        canonical = "https://$(docs_owner).github.io/$(docs_project)",
        edit_link = nothing,
        repolink = "https://github.com/$(docs_repo)"
    ),
    # Each language has its own directory with the same page names; Japanese (`ja/`)
    # is the canonical source and the others are translations.
    pages = [
        "AspectWeaver.jl"=>"index.md",
        [
            label=>[
                home=>"$dir/index.md",
                [guide=>"$dir/$guide.md" for guide in guides]...
            ] for (label, dir, home) in languages
        ]...
    ]
)

if get(ENV, "ASPECTWEAVER_DEPLOY", "false") == "true"
    deploydocs(; repo = "github.com/$(docs_repo)", devbranch = "main")
end
