# Differential equivalence harness: run one extraction per project root, each in
# its own Julia process, and compare per-item normalized text byte for byte.
#
#   julia --startup-file=no --project=. benchmark/equivalence.jl --base <root> --candidate <root>
#         --out <dir> [--sample <dir>] [--inputs <root>] [--keep-text] [--only <regex>]
#
# Inputs are read from one root (--inputs, default this checkout) so both processes see
# identical files: src/ and test/ .jl files, hand-made @attr inputs, and the src/
# trees of the three .sample libraries under --sample (NOT_RUN when absent).
# Outputs: inputs.tsv (input SHA-256), <label>/manifest.tsv (item SHA-256),
# comparison.tsv, summary.txt. Item texts are kept only for mismatches unless
# --keep-text. Exit status is 1 on any mismatch, missing item or failed process.

using SHA

# The comparing process loads the package only to define the extraction code.
using AspectWeaver

include(joinpath(@__DIR__, "..", "test", "support", "generated_names.jl"))

const SAMPLE_LIBRARIES = ("CSV.jl", "DataFrames.jl", "Optim.jl")

function parse_options(args)
    options = Dict{String, String}()
    flags = Set{String}()
    i = 1
    while i <= length(args)
        key = args[i]
        startswith(key, "--") || throw(ArgumentError("unexpected argument $key"))
        if key in ("--keep-text",)
            push!(flags, key[3:end])
            i += 1
        else
            i < length(args) || throw(ArgumentError("missing value for $key"))
            options[key[3:end]] = args[i+1]
            i += 2
        end
    end
    options, flags
end

jl_files(dir) =
    isdir(dir) ?
    sort!([
        joinpath(d, f) for (d, _, fs) in walkdir(dir) for f in fs if endswith(f, ".jl")
    ]) : String[]

"""Input list as (id, kind, path or "", status). Paths are absolute."""
function input_list(inputs_root, sample, ncrafted)
    rows = Tuple{String, String, String, String}[]
    for dir in ("src", "test"), file in jl_files(joinpath(inputs_root, dir))
        push!(rows, (replace(relpath(file, inputs_root), '\\' => '/'), "file", file, "RUN"))
    end
    for i = 1:ncrafted
        push!(rows, ("crafted/$i", "crafted", "", "RUN"))
    end
    for lib in SAMPLE_LIBRARIES
        root = isnothing(sample) ? "" : joinpath(sample, lib)
        if isnothing(sample) || !isdir(joinpath(root, "src"))
            push!(rows, ("sample/$lib", "sample", root, "NOT_RUN"))
            continue
        end
        for file in jl_files(joinpath(root, "src"))
            id = "sample/" * replace(relpath(file, sample), '\\' => '/')
            push!(rows, (id, "file", file, "RUN"))
        end
    end
    rows
end

# ---------------------------------------------------------------- extraction

# Closure type names (`var"#g##0#g##1"` on Julia 1.12 and later) number closures by
# their place in the source, so two revisions can differ there with the same behavior.
# Each `#<name>##<digits>` segment of such a name gets `#<name>##c<k>`, numbered per
# name in first-appearance order, one table per text (or per canonical value): distinct
# closures in one text stay distinct.
const CLOSURE_NAME = r"(?<=var\")#[^#\"\s]+##\d+[^\"]*(?=\")"
const CLOSURE_SEGMENT = r"#([^#\"]+)##(\d+)"

const ClosureTable = Dict{String, Dict{String, Int}}

function renumber_closures(table::ClosureTable, s::AbstractString)
    segment(m) = begin
        name, number = match(CLOSURE_SEGMENT, m).captures
        numbers = get!(Dict{String, Int}, table, name)
        k = get!(() -> length(numbers) + 1, numbers, number)
        "#" * name * "##c" * string(k)
    end
    replace(s, CLOSURE_NAME => name -> replace(name, CLOSURE_SEGMENT => segment))
end

"""
Canonical text: generated names renamed (see test/support), closure numbers renumbered,
addresses masked. `active` maps each mutable value being printed to its depth among the
enclosing mutable values, so a cycle prints which enclosing value it returns to.
"""
mutable struct Canon
    io::IOBuffer
    names::GeneratedNames.Renamer
    closures::ClosureTable
    active::IdDict{Any, Int}
end
Canon(active = IdDict{Any, Int}()) =
    Canon(IOBuffer(), GeneratedNames.Renamer(), ClosureTable(), active)

# Text: generated-name tokens (see test/support) and closure numbers are renumbered,
# numbered per text unless `closures` is shared.
function normalize_text(s::AbstractString, closures = ClosureTable())
    s = GeneratedNames.rename_text(GeneratedNames.Renamer(), s)
    s = renumber_closures(closures, s)
    replace(s, r"0x[0-9a-f]{8,16}" => "0xADDR", r"@0x[0-9a-f]+" => "@0xADDR")
end

# Prints `body()` for a mutable value unless it encloses itself: then only the depth of
# the enclosing value it returns to, so different reference structures stay different.
function guarded!(body, c::Canon, x)
    depth = get(c.active, x, nothing)
    isnothing(depth) || return print(c.io, "<cycle depth=", depth, ">")
    c.active[x] = length(c.active) + 1
    try
        body()
    finally
        delete!(c.active, x)
    end
end
guarded!(body, c::Canon, x::Union{Tuple, NamedTuple}) = body()

function canon_elements!(c::Canon, x)
    for (i, a) in enumerate(x)
        i > 1 && print(c.io, ", ")
        canon!(c, a)
    end
end

function canon!(c::Canon, x)
    io = c.io
    if x isa Expr
        print(io, "(", x.head)
        for a in x.args
            print(io, " ")
            canon!(c, a)
        end
        print(io, ")")
    elseif x isa Symbol
        print(io, ":", repr(GeneratedNames.rename(c.names, x)))
    elseif x isa QuoteNode
        print(io, "Q(")
        canon!(c, x.value)
        print(io, ")")
    elseif x isa LineNumberNode
        print(io, "L", x.line, "@", x.file)
    elseif x isa GlobalRef
        print(io, "GR(", x.mod, ".")
        canon!(c, x.name)
        print(io, ")")
    elseif x isa Union{Number, AbstractString, AbstractChar, Nothing, Missing, Bool}
        print(io, typeof(x), "=", repr(x))
    elseif x isa Regex
        print(io, "Regex=", repr(x))
    elseif x isa Union{Type, Module}
        print(io, "T=", normalize_text(string(x), c.closures))
    elseif x isa Function
        print(io, "F=", normalize_text(string(typeof(x)), c.closures))
    elseif x isa AbstractArray
        guarded!(c, x) do
            print(io, normalize_text(string(typeof(x)), c.closures), "[size=", size(x))
            # An Array always has 1-based axes; any other array records its own.
            x isa Array || print(io, " axes=", normalize_text(repr(axes(x)), c.closures))
            print(io, ": ")
            canon_elements!(c, x)
            print(io, "]")
        end
    elseif x isa Union{Tuple, Set}
        guarded!(c, x) do
            print(io, normalize_text(string(typeof(x)), c.closures), "[")
            canon_elements!(c, x)
            print(io, "]")
        end
    elseif x isa NamedTuple
        print(io, "NT(")
        for (k, v) in pairs(x)
            print(io, k, "=")
            canon!(c, v)
            print(io, ";")
        end
        print(io, ")")
    elseif x isa Pair
        canon!(c, x.first)
        print(io, "=>")
        canon!(c, x.second)
    elseif x isa AbstractDict
        guarded!(c, x) do
            print(io, normalize_text(string(typeof(x)), c.closures), "{")
            # Keys are sorted by their own text; it sees the enclosing values for cycles.
            entries = [(canon_string(k, c.active), v) for (k, v) in x]
            for (k, v) in sort!(entries; by = first)
                print(io, k, "=>")
                canon!(c, v)
                print(io, ";")
            end
            print(io, "}")
        end
    elseif isstructtype(typeof(x)) && !(nameof(parentmodule(typeof(x))) in (:EzXML,))
        fields() = begin
            print(io, normalize_text(string(typeof(x)), c.closures), "{")
            for name in propertynames(x)
                print(io, name, "=")
                v = try
                    getproperty(x, name)
                catch err
                    print(io, "<error ", typeof(err), ">;")
                    continue
                end
                canon!(c, v)
                print(io, ";")
            end
            print(io, "}")
        end
        ismutable(x) ? guarded!(fields, c, x) : fields()
    else
        print(
            io,
            normalize_text(string(typeof(x)), c.closures),
            "=",
            normalize_text(repr(x), c.closures)
        )
    end
    nothing
end

function canon_string(x, active = IdDict{Any, Int}())
    c = Canon(active)
    canon!(c, x)
    String(take!(c.io))
end

"""Short values stay readable; long ones are summarized by their SHA-256."""
function digest(x)
    s = canon_string(x)
    sizeof(s) <= 400 ? s : "sha256:" * bytes2hex(sha256(s)) * " bytes=" * string(sizeof(s))
end

function error_text(err)
    "EXCEPTION " *
    normalize_text(string(typeof(err))) *
    ": " *
    normalize_text(sprint(showerror, err))
end

function crafted_inputs(W)
    Any[
        :(@attr t1 f(@attr t2 g(x::@attr(t3, Vector{Int})))),
        :(f(@attr(t1, g(xs))...; k = @attr(t2, h(1)), m...)),
        :((@attr t1 Vector{Int})(x)),
        :(y::@attr(t1, Vector{Int}) = 1),
        :((a, b::@attr(t1, Vector{Int})) = (1, 2)),
        :(
            function g(
                x::@attr(t1, Vector{Int}),
                y = @attr(t2, h(1));
                k::@attr(t3, Vector{Int}) = 2
            ) end
        ),
        :(function g2(@attr(t1, x::Int), @attr(t2, ys...)) end),
        :(f(@attr(t1, x::Int), @attr(t2, ys...))),
        Expr(
            :call,
            :f,
            Expr(:parameters, W.appendmeta(:t2, Expr(:kw, :k, 1))),
            W.appendmeta(:t1, Expr(:(...), :xs)),
            2
        ),
        Expr(:for, W.appendmeta(:t1, :(i = 1:3)), Expr(:block)),
        Expr(:generator, :x, W.appendmeta(:t1, :(x = xs))),
        :((@attr t1 obj.field)[1] = 2),
        :(@attr(t1, obj.field) += 1),
        :(@attr t1 f(@attr(t2, x::Int)...)),
        :(@generated function gen(x)
            :(x)
        end),
        :(function opt(x)
            if @generated
                :(x)
            else
                x
            end
        end),
        quote
            @attr t1 f(@attr t2 g(x::@attr(t3, Vector{Int})))
            function (@attr t4 Base.show)(io)
                io
            end
            @mymacro work(@attr t1 h(1))
            a[@attr(t1, k(1))] = 2
            (@attr t1 obj.field)[@attr(t2, m(2))] += 1
            v = q[@attr(t1, z(1))]
            (@attr t1 p(1)).fld(3)
            [@attr(t1, s(x)) for x in @attr(t2, u(1))]
            module M
            struct S
                x::@attr(t1, Vector{Int})
            end
            end
        end
    ]
end

const NCRAFTED = 17

function run_extraction(options)
    W = AspectWeaver.Weaving
    out = options["extract"]
    mkpath(joinpath(out, "items"))
    rows = input_list(options["inputs"], get(options, "sample", nothing), NCRAFTED)
    crafted = crafted_inputs(W)
    length(crafted) == NCRAFTED || error("crafted input count changed")
    only_pattern = haskey(options, "only") ? Regex(options["only"]) : nothing

    plain_calls() = @PointcutXPath("//call[not(@parallel)]")

    selectors() = [
        "call" => @PointcutCallFunction(nothing),
        # Whole-call weaving rejects inner fused broadcasts; this keeps generators running.
        "call-plain" => plain_calls(),
        "execution" => @PointcutExecutionFunction(nothing),
        "reference" => @PointcutReference(nothing),
        "assignment" => @PointcutAssignment(nothing),
        "struct" => @PointcutStruct(nothing)
    ]

    function prepare(ex, dir)
        unsupported = String[]
        prepared =
            Expr(:toplevel, W.top_statements(W.pre_weave(dir, true)(deepcopy(ex)))...)
        index = W.structure_index(
            prepared;
            on_unsupported = (err, location) ->
                push!(unsupported, error_text(err) * " at " * canon_string(location))
        )
        prepared, index, unsupported
    end

    function write_records(io, records)
        println(io, "diagnostics ", length(records))
        for r in records
            println(
                io,
                "  ",
                r.kind,
                " aspect=",
                r.aspect_index,
                " selected=",
                r.selected_count,
                " applied=",
                r.applied_count,
                " advices=",
                r.advices
            )
            for l in r.locations
                println(
                    io,
                    "    at ",
                    l.position,
                    " file=",
                    l.file,
                    " line=",
                    l.line,
                    " attributes=",
                    l.attributes
                )
            end
            println(io, "    message=", normalize_text(r.message))
            isnothing(r.exception) || println(io, "    ", error_text(r.exception))
        end
    end

    occurrence_text(o) = string(
        o.id,
        " ",
        o.path,
        " ",
        o.kind,
        " ",
        nameof(o.expression_type),
        " ",
        o.location.position,
        " ",
        o.location.file,
        ":",
        o.location.line,
        " ",
        o.location.attributes
    )

    function write_selection(io, result)
        println(io, "selection_input ", digest(result.selection_input))
        println(io, "occurrences ", length(result.occurrences))
        foreach(o -> println(io, "  ", occurrence_text(o)), result.occurrences)
        println(io, "guarded ", result.guarded)
        write_records(io, result.diagnostics)
    end

    lazy_fields =
        (:full_expr, :name, :referers, :arg_exprs, :value_expr, :ranges, :body_expr)
    function expr_ids!(acc, x)
        if x isa Expr
            acc[x] = nothing
            foreach(a -> expr_ids!(acc, a), x.args)
        elseif x isa AbstractArray
            foreach(a -> expr_ids!(acc, a), x)
        elseif x isa W.IndexReferer || x isa W.Unresolved
            expr_ids!(acc, x.refexpr)
        end
        acc
    end

    function item_xml(io, ex, dir)
        _, index, unsupported = prepare(ex, dir)
        println(io, "unsupported ", length(unsupported))
        foreach(u -> println(io, "  ", u), unsupported)
        print(io, string(index.doc))
        ids = sort!(collect(keys(index.occurrences)); by = id -> parse(Int, id))
        for id in ids
            position, node = index.occurrences[id]
            println(io, id, " ", position, " ", nameof(typeof(node)))
        end
        for position in sort!(collect(keys(index.locations)); by = collect)
            println(io, "location ", position, " ", index.locations[position])
        end
    end

    function item_nodes(io, ex, dir)
        prepared, index, _ = prepare(ex, dir)
        input_exprs = expr_ids!(IdDict{Any, Nothing}(), prepared)
        owners = IdDict{Any, String}()
        ids = sort!(collect(keys(index.occurrences)); by = id -> parse(Int, id))
        for id in ids
            _, node = index.occurrences[id]
            println(io, "node ", id, " ", nameof(typeof(node)))
            for name in propertynames(node)
                value = getproperty(node, name)
                println(
                    io,
                    "  ",
                    name,
                    " :: ",
                    normalize_text(string(typeof(value))),
                    " = ",
                    digest(value)
                )
            end
            fields = [f for f in lazy_fields if hasproperty(node, f)]
            stable = all(f -> getproperty(node, f) === getproperty(node, f), fields)
            internal = shared_input = false
            for f in fields
                (f === :name && node isa W.FunctionDefinitionNode) && continue
                for e in keys(expr_ids!(IdDict{Any, Nothing}(), getproperty(node, f)))
                    shared_input |= haskey(input_exprs, e)
                    previous = get(owners, e, nothing)
                    if !isnothing(previous)
                        internal = true
                        println(io, "  shares ", f, " with ", previous)
                    end
                    owners[e] = id * "." * string(f)
                end
            end
            println(
                io,
                "  stable_access=",
                stable,
                " shares=",
                internal,
                " shares_input=",
                shared_input
            )
            param = try
                p1 = W.to_joinpoint_param(node)
                p2 = W.to_joinpoint_param(node)
                same_full =
                    hasproperty(node, :full_expr) && hasproperty(p1, :original_full_expr) ?
                    node.full_expr === p1.original_full_expr : nothing
                "param_identical=$(p1 === p2) full_expr_shared=$same_full value=$(digest(p1))"
            catch err
                error_text(err)
            end
            println(io, "  ", param)
        end
    end

    function item_weave(io, ex, dir, label, selector)
        params = String[]
        generator = jp -> (push!(params, digest(jp)); :(() -> nothing))
        records = W.WeaveDiagnostic[]
        output = try
            weave(
                deepcopy(ex),
                [Aspect(selector, @AdviceBefore(generator))];
                dir,
                strict = false,
                diagnostics = records,
                sym_prefix = :eqv
            )
        catch err
            error_text(err)
        end
        println(io, "selector ", label)
        println(io, "output ", output isa String ? output : digest(output))
        println(io, "params ", length(params))
        foreach(p -> println(io, "  ", p), params)
        write_records(io, records)
    end

    function item_select(io, ex, dir)
        for (label, selector) in selectors()
            println(io, "selector ", label)
            try
                write_selection(
                    io,
                    select_joinpoints(deepcopy(ex), selector; dir, strict = false)
                )
            catch err
                println(io, error_text(err))
            end
        end
    end

    function item_suggest(io, ex, dir)
        for tag in (:t1, :target)
            result = suggest_pointcuts(deepcopy(ex); tag, dir, strict = false)
            println(
                io,
                "tag ",
                tag,
                " status=",
                result.status,
                " truncated=",
                result.union_truncated
            )
            println(io, "limits ", result.generation_limits)
            println(io, "selection_input ", digest(result.selection_input))
            foreach(o -> println(io, "  target ", occurrence_text(o)), result.targets)
            foreach(
                o -> println(io, "  unsupported ", occurrence_text(o)),
                result.unsupported_targets
            )
            for s in result.candidates
                println(
                    io,
                    "  candidate ",
                    s.dsl,
                    " hits=",
                    [o.id for o in s.hits],
                    " missed=",
                    [o.id for o in s.missed],
                    " extra=",
                    [o.id for o in s.extra],
                    " tag=",
                    s.requires_tag,
                    " ",
                    s.explanation
                )
            end
            write_records(io, result.diagnostics)
        end
    end

    function item_inspect(io, ex, dir)
        result = inspect_support(
            deepcopy(ex),
            [last(s) for s in selectors()];
            dir,
            strict = false
        )
        stage(s) =
            string(s.status) * (
                isnothing(s.failure) ? "" :
                " " *
                string(s.failure.stage) *
                " " *
                normalize_text(string(s.failure.exception_type)) *
                " " *
                normalize_text(s.failure.message) *
                " " *
                canon_string(s.failure.location)
            )
        println(io, "preparation ", stage(result.preparation))
        println(io, "indexing ", stage(result.indexing))
        println(io, "prepared_input ", digest(result.prepared_input))
        write_records(io, result.diagnostics)
        for s in result.selections
            println(io, "selection ", s.selector_index, " ", stage(s.stage))
            isnothing(s.result) || write_selection(io, s.result)
        end
    end

    function write_preview(io, preview)
        for view in (:comparison, :generated)
            text = sprint(io -> render_preview(io, preview; view))
            println(io, "render ", view, " ", digest(normalize_text(text)))
        end
        println(io, "after ", digest(preview.after))
        println(io, "selection_input ", digest(preview.selection_input))
        println(io, "changed ", preview.changed, " summary ", canon_string(preview.summary))
        for s in preview.selections
            println(io, "aspect ", s.aspect_index, " guarded=", s.guarded)
            foreach(o -> println(io, "  ", occurrence_text(o)), s.occurrences)
        end
        write_records(io, preview.diagnostics)
    end

    function item_preview(io, ex, dir)
        context = prepare_inspection_context(deepcopy(ex); dir, strict = false)
        aspects = [
            Aspect(plain_calls(), @AdviceBefore(jp -> :(() -> nothing))),
            Aspect(
                @PointcutExecutionFunction(nothing),
                @AdviceBefore(jp -> :(() -> nothing))
            )
        ]
        write_preview(io, preview_weave(context, aspects; sym_prefix = :eqv))
    end

    function item_context(io, ex, dir)
        context = prepare_inspection_context(deepcopy(ex); dir, strict = false)
        seen = String[]
        observe = jp -> (push!(seen, digest(jp.original_full_expr)); :(() -> nothing))
        rewrite = jp -> begin
            push!(seen, digest(jp.original_full_expr))
            args = jp.original_full_expr.args
            isempty(args) || (args[1] = :rewritten)
            push!(args, :appended)
            jp isa W.JoinPointCallFunction && empty!(jp.original_arg_exprs)
            :(() -> nothing)
        end
        rounds = [
            [Aspect(plain_calls(), @AdviceBefore(observe))],
            [Aspect(plain_calls(), @AdviceBefore(rewrite))],
            [Aspect(plain_calls(), @AdviceBefore(observe))]
        ]
        for (i, aspects) in enumerate(rounds)
            empty!(seen)
            println(io, "round ", i)
            try
                write_preview(io, preview_weave(context, aspects; sym_prefix = :eqv))
            catch err
                println(io, error_text(err))
            end
            println(io, "generator_calls ", length(seen))
            foreach(s -> println(io, "  ", s), seen)
        end
        write_selection(io, select_joinpoints(context, plain_calls()))
        println(io, "context_input ", digest(context.selection_input))
    end

    items = [
        "xml" => item_xml,
        "nodes" => item_nodes,
        (
            "weave-" * label =>
                (io, ex, dir) -> item_weave(io, ex, dir, label, selector) for
            (label, selector) in selectors()
        )...,
        "select" => item_select,
        "suggest" => item_suggest,
        "inspect" => item_inspect,
        "preview" => item_preview,
        "context" => item_context
    ]

    open(joinpath(out, "manifest.tsv"), "w") do manifest
        println(manifest, "item\tsha256\tbytes\tseconds\texception")
        n = 0
        for (input_id, kind, path, status) in rows
            status == "RUN" || continue
            isnothing(only_pattern) || occursin(only_pattern, input_id) || continue
            n += 1
            ex, dir = if kind == "crafted"
                crafted[parse(Int, split(input_id, "/")[2])], options["inputs"]
            else
                parsed = try
                    Meta.parseall(read(path, String); filename = path)
                catch err
                    err
                end
                parsed, dirname(path)
            end
            for (label, item) in items
                item_id = input_id * "#" * label
                started = time()
                text = if ex isa Exception
                    "PARSE " * error_text(ex)
                else
                    try
                        sprint(io -> item(io, ex, dir))
                    catch err
                        err isa InterruptException && rethrow()
                        error_text(err)
                    end
                end
                bytes = codeunits(text)
                file = joinpath(out, "items", bytes2hex(sha1(item_id)) * ".txt")
                write(file, item_id * "\n" * text)
                println(
                    manifest,
                    item_id,
                    "\t",
                    bytes2hex(sha256(bytes)),
                    "\t",
                    length(bytes),
                    "\t",
                    round(time() - started; digits = 3),
                    "\t",
                    occursin("EXCEPTION ", text)
                )
                flush(manifest)
            end
            n % 25 == 0 && println(stderr, "extracted ", n, " inputs")
        end
    end
end

# ---------------------------------------------------------------- comparison

function read_manifest(path)
    entries = Dict{String, String}()
    order = String[]
    isfile(path) || return entries, order
    for line in Iterators.drop(eachline(path), 1)
        fields = split(line, '\t')
        entries[fields[1]] = fields[2]
        push!(order, fields[1])
    end
    entries, order
end

function compare_main(options, flags)
    base = abspath(options["base"])
    candidate = abspath(options["candidate"])
    out = abspath(options["out"])
    inputs_root = abspath(get(options, "inputs", dirname(@__DIR__)))
    sample = haskey(options, "sample") ? abspath(options["sample"]) : nothing
    mkpath(out)
    rows = input_list(inputs_root, sample, NCRAFTED)
    open(joinpath(out, "inputs.tsv"), "w") do io
        println(io, "input\tstatus\tsha256\tpath")
        for (id, kind, path, status) in rows
            hash =
                kind == "file" ? bytes2hex(sha256(read(path))) :
                kind == "crafted" ? "crafted:" * id : ""
            println(io, id, "\t", status, "\t", hash, "\t", path)
        end
    end
    script = abspath(@__FILE__)
    procs = map((("base", base), ("candidate", candidate))) do (label, root)
        dir = joinpath(out, label)
        rm(dir; force = true, recursive = true)
        mkpath(dir)
        args = ["--extract", dir, "--inputs", inputs_root]
        isnothing(sample) || append!(args, ["--sample", sample])
        haskey(options, "only") && append!(args, ["--only", options["only"]])
        cmd = `$(Base.julia_cmd()) --startup-file=no --project=$root $script $args`
        log = open(joinpath(out, label * ".log"), "w")
        (label, log, run(pipeline(cmd; stdout = log, stderr = log); wait = false))
    end
    exits = Dict(label => (wait(p); close(log); p.exitcode) for (label, log, p) in procs)
    left, order = read_manifest(joinpath(out, "base", "manifest.tsv"))
    right, right_order = read_manifest(joinpath(out, "candidate", "manifest.tsv"))
    all_items = unique!(vcat(order, right_order))
    mismatched = String[]
    per_input = Dict{String, Vector{Bool}}()
    open(joinpath(out, "comparison.tsv"), "w") do io
        println(io, "item\tresult\tbase_sha256\tcandidate_sha256")
        for item in all_items
            a, b = get(left, item, "MISSING"), get(right, item, "MISSING")
            ok = a == b && a != "MISSING"
            ok || push!(mismatched, item)
            push!(get!(per_input, first(split(item, '#')), Bool[]), ok)
            println(io, item, "\t", ok ? "MATCH" : "MISMATCH", "\t", a, "\t", b)
        end
    end
    if !("keep-text" in flags)
        keep = Set(bytes2hex(sha1(item)) * ".txt" for item in mismatched)
        for label in ("base", "candidate")
            dir = joinpath(out, label, "items")
            isdir(dir) || continue
            for f in readdir(dir)
                f in keep || rm(joinpath(dir, f))
            end
        end
    end
    run_inputs = count(r -> r[4] == "RUN", rows)
    not_run = [r[1] for r in rows if r[4] == "NOT_RUN"]
    bad_inputs = sort!([k for (k, v) in per_input if !all(v)])
    failed = any(!=(0), values(exits))
    summary = """
    base=$base
    candidate=$candidate
    inputs_root=$inputs_root
    sample=$(something(sample, "(none)"))
    exit base=$(exits["base"]) candidate=$(exits["candidate"])
    inputs listed=$(length(rows)) run=$run_inputs compared=$(length(per_input)) not_run=$(length(not_run)) $(not_run)
    items compared=$(length(all_items)) match=$(length(all_items) - length(mismatched)) mismatch=$(length(mismatched))
    inputs match=$(length(per_input) - length(bad_inputs)) mismatch=$(length(bad_inputs))
    mismatched inputs: $(join(bad_inputs, ", "))
    mismatched items: $(join(first(mismatched, 50), ", "))
    result=$(failed || !isempty(mismatched) || isempty(all_items) ? "MISMATCH" : "MATCH")
    """
    write(joinpath(out, "summary.txt"), summary)
    print(summary)
    failed || !isempty(mismatched) || isempty(all_items) ? 1 : 0
end

function main(args)
    options, flags = parse_options(args)
    if haskey(options, "extract")
        run_extraction(options)
        return 0
    end
    all(k -> haskey(options, k), ("base", "candidate", "out")) || throw(
        ArgumentError(
            "usage: equivalence.jl --base <root> --candidate <root> --out <dir> [--sample <dir>] [--inputs <root>] [--keep-text] [--only <regex>]"
        )
    )
    compare_main(options, flags)
end

if abspath(PROGRAM_FILE) == @__FILE__
    exit(main(ARGS))
end
