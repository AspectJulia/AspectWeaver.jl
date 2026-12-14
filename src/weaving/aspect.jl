export Aspect, explain_precedence

"""Marks an entry of `collect_generator_modules` that has no generator."""
struct NoGenerator end

# Keep only modules that can define a registered generator's type or methods.
# Store defining modules on the immutable Aspect so replacing entries in a
# setupasp input array also replaces ownership. `generator_of(item)` returns the
# item's generator or `NoGenerator()`. A generator repeated (`===`) within one
# call is listed once; nothing is cached across calls, so methods added to a
# generator later are seen by the next Aspect or Introduction.
function collect_generator_modules(items, generator_of)
    roots = Module[]
    for (i, item) in enumerate(items)
        generator = generator_of(item)
        generator isa NoGenerator && continue
        # Scan inline: a call taking the untyped generator would dispatch dynamically.
        repeated = false
        for j = 1:(i-1)
            if generator_of(items[j]) === generator
                repeated = true
                break
            end
        end
        repeated || append_generator_modules!(roots, generator)
    end
    Tuple(unique(roots))
end

# A function barrier: specialize the method listing on the generator's type.
function append_generator_modules!(roots::Vector{Module}, generator)::Vector{Module}
    push!(roots, parentmodule(typeof(generator)))
    for method in methods(generator)
        push!(roots, method.module)
    end
    roots
end

generator_modules(generator) = collect_generator_modules((generator,), identity)

function generator_modules(advices::Advices)
    collect_generator_modules(
        1:fieldcount(Advices),
        function (field)
            advice = getfield(advices, field)
            # Every Advice type stores its generator; getfield avoids a per-type getproperty.
            isnothing(advice) ? NoGenerator() : getfield(advice, :generator)
        end
    )
end

struct Aspect
    pointcut::Pointcut
    advices::Advices
    name::Union{Nothing, Symbol}
    module_roots::Tuple{Vararg{Module}}
    function Aspect(
        pointcut::Pointcut,
        advices::Advices;
        name::Union{Nothing, Symbol} = nothing
    )
        validate(pointcut, advices)
        new(pointcut, advices, name, generator_modules(advices))
    end
end

"""Copy `aspects` into a `Vector` whose indices are registration positions."""
aspect_vector(aspects::AbstractVector{Aspect}) =
    copyto!(Vector{Aspect}(undef, length(aspects)), aspects)

"""Resolve high-to-low precedence order, choosing the earliest eligible registration."""
function aspect_order(aspects::AbstractVector{Aspect}, precedence)
    precedence isa AbstractVector ||
        throw(ArgumentError("precedence requires a vector of Symbol pairs"))
    names = aspect_names(aspects)
    indices = collect(eachindex(aspects))
    if aspects isa Vector{Aspect} &&
       precedence isa Vector{Pair{Symbol, Symbol}} &&
       isempty(precedence)
        return indices
    end
    n = length(aspects)
    successors, indegree = precedence_graph(names, precedence, n)
    order = Vector{Int}(undef, n)
    emitted = resolve_order!(order, successors, indegree, indices)
    emitted == n || throw(cyclic_precedence_error(aspects, indices, successors, indegree))
    order
end

# Map each Aspect name to its 1-based registration position, rejecting duplicates.
function aspect_names(aspects::AbstractVector{Aspect})
    names = Dict{Symbol, Int}()
    for (i, aspect) in enumerate(aspects)
        isnothing(aspect.name) && continue
        haskey(names, aspect.name) && throw(
            ArgumentError(
                "Duplicate aspect name $(aspect.name) at registrations $(names[aspect.name]) and $i"
            )
        )
        names[aspect.name] = i
    end
    names
end

# Validate the constraints and build successor lists over 1-based positions.
function precedence_graph(names::Dict{Symbol, Int}, precedence, n::Int)
    successors = [Int[] for _ = 1:n]
    indegree = zeros(Int, n)
    for (i, constraint) in enumerate(precedence)
        constraint isa Pair{Symbol, Symbol} || throw(
            ArgumentError("precedence constraint $i requires a Symbol => Symbol pair")
        )
        high, low = first(constraint), last(constraint)
        for name in (high, low)
            haskey(names, name) || throw(
                ArgumentError("Unknown aspect name $name in precedence constraint $i")
            )
        end
        high == low &&
            throw(ArgumentError("Self precedence constraint $i for aspect $high"))
        h, l = names[high], names[low]
        # Duplicate edges are harmless; each contributes and releases one indegree.
        push!(successors[h], l)
        indegree[l] += 1
    end
    successors, indegree
end

# Emit `indices[position]` into the prefix of `order` and return how many were
# emitted. On a cycle it stops early; then emitted positions have indegree -1
# and the remaining ones a positive indegree.
function resolve_order!(
    order::Vector{Int},
    successors::Vector{Vector{Int}},
    indegree::Vector{Int},
    indices::AbstractVector{Int}
)
    n = length(order)
    # The ready min-heap lives reversed at the tail of `order`: it holds only
    # unemitted positions, so it never reaches the emitted prefix. Ascending
    # positions already form a valid heap.
    ready = 0
    for i = 1:n
        if indegree[i] == 0
            ready += 1
            order[n+1-ready] = i
        end
    end
    for k = 1:n
        ready == 0 && return k - 1
        next = order[n]
        ready = heap_pop!(order, ready)
        order[k] = indices[next]
        indegree[next] = -1
        for successor in successors[next]
            indegree[successor] -= 1
            indegree[successor] == 0 && (ready = heap_push!(order, ready, successor))
        end
    end
    n
end

# Keep the original message as the prefix and name the cycles and waiting Aspects.
function cyclic_precedence_error(aspects, indices, successors, indegree)
    name(i) = aspects[indices[i]].name
    blocked = [name(i) for i in eachindex(indegree) if indegree[i] > 0]
    _, witnesses, downstream = precedence_cycles(successors, indegree)
    message = IOBuffer()
    print(message, "Cyclic aspect precedence involving ", join(blocked, ", "))
    for witness in witnesses
        print(message, "; cycle ", join(name.([witness; first(witness)]), " => "))
    end
    isempty(downstream) ||
        print(message, "; waiting on a cycle: ", join(name.(downstream), ", "))
    ArgumentError(String(take!(message)))
end

# Split the positions left with a positive indegree into the strongly connected
# components that contain a cycle, one shortest cycle through the earliest
# position of each, and the positions that only wait on a cycle. O(N + E).
function precedence_cycles(successors::Vector{Vector{Int}}, indegree::Vector{Int})
    n = length(indegree)
    remaining(i) = indegree[i] > 0
    # Iterative Tarjan over the remaining subgraph.
    index = zeros(Int, n)
    lowlink = zeros(Int, n)
    onstack = falses(n)
    stack = Int[]
    work = Tuple{Int, Int}[]
    counter = 0
    components = Vector{Int}[]
    for root = 1:n
        (remaining(root) && index[root] == 0) || continue
        counter += 1
        index[root] = lowlink[root] = counter
        push!(stack, root)
        onstack[root] = true
        push!(work, (root, 1))
        while !isempty(work)
            v, next = work[end]
            if next <= length(successors[v])
                work[end] = (v, next + 1)
                w = successors[v][next]
                remaining(w) || continue
                if index[w] == 0
                    counter += 1
                    index[w] = lowlink[w] = counter
                    push!(stack, w)
                    onstack[w] = true
                    push!(work, (w, 1))
                elseif onstack[w]
                    lowlink[v] = min(lowlink[v], index[w])
                end
            else
                pop!(work)
                if !isempty(work)
                    caller = first(work[end])
                    lowlink[caller] = min(lowlink[caller], lowlink[v])
                end
                lowlink[v] == index[v] || continue
                component = Int[]
                while true
                    w = pop!(stack)
                    onstack[w] = false
                    push!(component, w)
                    w == v && break
                end
                # Self constraints are rejected, so a single position is acyclic.
                length(component) > 1 && push!(components, sort!(component))
            end
        end
    end
    sort!(components; by = first)
    membership = zeros(Int, n)
    for (c, component) in enumerate(components), i in component
        membership[i] = c
    end
    parent = zeros(Int, n)
    witnesses = [
        precedence_path(
            successors,
            first(component),
            first(component),
            membership,
            c,
            parent
        ) for (c, component) in enumerate(components)
    ]
    downstream = [i for i = 1:n if remaining(i) && membership[i] == 0]
    components, witnesses, downstream
end

# Shortest constraint path from `from` to `to` over positions whose `membership`
# equals `group`, without repeating `to` at the end; empty if none. With
# `from == to` this is a shortest cycle through `from`. O(N + E). `parent` is an
# all-zero workspace of N entries, zeroed again on return, so that searches of
# separate components can share it and together stay linear.
function precedence_path(
    successors::Vector{Vector{Int}},
    from::Int,
    to::Int,
    membership = nothing,
    group = 0,
    parent::Vector{Int} = zeros(Int, length(successors))
)
    queue = [from]
    head = 1
    path = Int[]
    while isempty(path) && head <= length(queue)
        u = queue[head]
        head += 1
        for w in successors[u]
            isnothing(membership) || membership[w] == group || continue
            if w == to
                push!(path, u)
                while path[end] != from
                    push!(path, parent[path[end]])
                end
                reverse!(path)
                from == to || push!(path, to)
                break
            end
            (w == from || parent[w] != 0) && continue
            parent[w] = u
            push!(queue, w)
        end
    end
    parent[queue] .= 0
    path
end

function precedence_query(pair, names::Dict{Symbol, Int}, indices::Vector{Int})
    pair isa Union{Pair{Symbol, Symbol}, Pair{<:Integer, <:Integer}} ||
        throw(ArgumentError("pair requires a Symbol => Symbol or Integer => Integer pair"))
    function position(key)
        found = key isa Symbol ? get(names, key, nothing) : findfirst(==(key), indices)
        isnothing(found) && throw(
            ArgumentError(
                key isa Symbol ? "Unknown aspect name $key in pair" :
                "Registration position $key in pair is out of range"
            )
        )
        found
    end
    i, j = position(first(pair)), position(last(pair))
    i == j && throw(ArgumentError("pair requires two different Aspects"))
    i, j
end

"""
    explain_precedence(aspects, precedence = Pair{Symbol, Symbol}[]; pair = nothing)
    explain_precedence(snapshot::AspectConfiguration; pair = nothing)

Explain how `precedence` orders `aspects`, without running any Advice generator.
Invalid names and constraints raise the same `ArgumentError` as `weave`; a cycle
is explained instead of raised. Positions are registration positions in
`aspects`. Returns a NamedTuple:

- `valid`: whether an order exists; `order`: that high-to-low order, or `nothing`.
- `processed`: positions resolved before a cycle stopped resolution (`order` if valid).
- `cyclic_components`: the strongly connected groups of unresolved Aspects that
  contain a cycle, each ascending, ordered by their first position.
- `cycle_witnesses`: per component, a shortest cycle `[p1, ..., pk]` through its
  first position; `p1 => p2`, ..., `pk => p1` are all input constraints.
- `blocked_downstream`: unresolved positions outside any cycle; they only wait on one.
- `pair`: `nothing`, or for `pair = a => b` (names or positions) a NamedTuple with
  `query = (a, b)`, `reason`, `path` (a shortest constraint path from a to b, or
  empty), `reverse_path` (from b to a), `order_positions` (the places of a and b
  in `order`) and `eligible_steps` (the step at which each became eligible), the
  last two `nothing` when there is no order. `reason` is `:constraint`,
  `:reverse_constraint`, `:cycle` (both paths), `:selection` (no path; the order
  comes from the earliest-registration choice) or `:unresolved`.
"""
function explain_precedence(
    aspects::AbstractVector{Aspect},
    precedence = Pair{Symbol, Symbol}[];
    pair = nothing
)
    precedence isa AbstractVector ||
        throw(ArgumentError("precedence requires a vector of Symbol pairs"))
    names = aspect_names(aspects)
    indices = collect(eachindex(aspects))
    n = length(aspects)
    successors, indegree = precedence_graph(names, precedence, n)
    query = isnothing(pair) ? nothing : precedence_query(pair, names, indices)
    order = Vector{Int}(undef, n)
    emitted = resolve_order!(order, successors, indegree, Base.OneTo(n))
    resize!(order, emitted)
    valid = emitted == n
    components, witnesses, downstream =
        valid ? (Vector{Int}[], Vector{Int}[], Int[]) :
        precedence_cycles(successors, indegree)
    at(positions) = indices[positions]
    (;
        valid,
        order = valid ? at(order) : nothing,
        processed = at(order),
        cyclic_components = map(at, components),
        cycle_witnesses = map(at, witnesses),
        blocked_downstream = at(downstream),
        pair = isnothing(query) ? nothing :
               explain_pair(successors, order, valid, query, indices)
    )
end

# Separate the constraint paths (required) from the chosen order (release step
# and registration position) for one pair of 1-based positions.
function explain_pair(successors, order, valid, (i, j), indices)
    path = precedence_path(successors, i, j)
    reverse_path = precedence_path(successors, j, i)
    reason = if !isempty(path)
        isempty(reverse_path) ? :constraint : :cycle
    elseif !isempty(reverse_path)
        :reverse_constraint
    else
        valid ? :selection : :unresolved
    end
    order_positions = eligible_steps = nothing
    if valid
        place = invperm(order)
        step = ones(Int, length(order))
        for (k, u) in enumerate(order), w in successors[u]
            step[w] = max(step[w], k + 1)
        end
        order_positions = (place[i], place[j])
        eligible_steps = (step[i], step[j])
    end
    (;
        query = (indices[i], indices[j]),
        reason,
        path = indices[path],
        reverse_path = indices[reverse_path],
        order_positions,
        eligible_steps
    )
end

# Heap element j is stored at `buffer[end+1-j]`; both helpers return the new size.
function heap_push!(buffer::Vector{Int}, heap_size::Int, value::Int)
    n = length(buffer)
    heap_size += 1
    i = heap_size
    while i > 1
        parent = i >> 1
        buffer[n+1-parent] <= value && break
        buffer[n+1-i] = buffer[n+1-parent]
        i = parent
    end
    buffer[n+1-i] = value
    heap_size
end

function heap_pop!(buffer::Vector{Int}, heap_size::Int)
    n = length(buffer)
    last_value = buffer[n+1-heap_size]
    heap_size -= 1
    i = 1
    while true
        child = 2i
        child > heap_size && break
        if child < heap_size && buffer[n-child] < buffer[n+1-child]
            child += 1
        end
        buffer[n+1-child] >= last_value && break
        buffer[n+1-i] = buffer[n+1-child]
        i = child
    end
    heap_size > 0 && (buffer[n+1-i] = last_value)
    heap_size
end
