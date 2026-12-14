# AST positions are Int tuples whose type changes with depth. To compile once rather
# than once per depth, recursions number positions in an arena, follow a trie or keep
# an index stack, and tables use one concrete key type. Tuples are built only where a
# position is returned.

"""Visited AST positions as a flat tree: node `i` is child `indices[i]` of `parents[i]`.

Node 1 is the root `()`. Nodes are numbered in visit order, so a position needs no
allocation of its own while indexing; tuples are built only when read.
"""
struct PositionArena
    parents::Vector{Int}
    indices::Vector{Int}
end

PositionArena() = PositionArena(Int[0], Int[0])

"""Number a child position `index` of node `parent`."""
function arena_child!(arena::PositionArena, parent::Int, index::Int)
    push!(arena.parents, parent)
    push!(arena.indices, index)
    length(arena.parents)
end

"""Position tuple of arena node `id`."""
function arena_tuple(arena::PositionArena, id::Int)
    # Shallow positions are built directly; deeper ones through a vector.
    id == 1 && return ()
    p, i = arena.parents, arena.indices
    a = p[id]
    a == 1 && return (i[id],)
    b = p[a]
    b == 1 && return (i[a], i[id])
    c = p[b]
    c == 1 && return (i[b], i[a], i[id])
    p[c] == 1 && return (i[c], i[b], i[a], i[id])
    depth = 0
    node = id
    while node != 1
        depth += 1
        node = arena.parents[node]
    end
    indices = Vector{Int}(undef, depth)
    node = id
    for d = depth:-1:1
        indices[d] = arena.indices[node]
        node = arena.parents[node]
    end
    Tuple(indices)
end

"""Arena node `id`'s grandparent when `id` is child `j` of a node that is child `i`."""
function arena_grandparent(arena::PositionArena, id::Int, i::Int, j::Int)
    id == 1 && return 0
    arena.indices[id] == j || return 0
    parent = arena.parents[id]
    parent == 1 && return 0
    arena.indices[parent] == i || return 0
    arena.parents[parent]
end

"""Source location of every indexed position, read like a `Dict{Tuple, SourceLocation}`.

Locations are stored by arena node, so indexing only appends. Nodes are numbered in
visit order and children are visited by increasing argument index, so node numbers are
in lexicographic position order; a lookup by key is a binary search. Files and lines
are separate vectors, so appending stores no tuple of its own.
"""
struct LocationTable <: AbstractDict{Tuple, SourceLocation}
    arena::PositionArena
    files::Vector{Union{Nothing, String}}
    lines::Vector{Int} # NO_LINE for an unknown line
    # Arena node of each occurrence, by its number, so a selected occurrence's
    # location is read without searching by position.
    occurrence_nodes::Vector{Int}
end

const NO_LINE = typemin(Int)

LocationTable(arena::PositionArena) =
    LocationTable(arena, Union{Nothing, String}[], Int[], Int[])

@inline function location_push!(
    t::LocationTable,
    file::Union{Nothing, String},
    line::Union{Nothing, Int}
)
    push!(t.files, file)
    push!(t.lines, isnothing(line) ? NO_LINE : line)
    nothing
end

function location_at(t::LocationTable, id::Int)::SourceLocation
    line = t.lines[id]
    (t.files[id], line == NO_LINE ? nothing : line)
end

"""Value at occurrence number `id`'s position (`get(t, position, default)` for other
tables)."""
function occurrence_value(t::LocationTable, id::Int, @nospecialize(position), default)
    checkbounds(Bool, t.occurrence_nodes, id) || return get(t, position, default)
    location_at(t, t.occurrence_nodes[id])
end
occurrence_value(t, id::Int, @nospecialize(position), default) = get(t, position, default)

"""Compare arena node `id`'s position with `key` lexicographically (-1, 0 or 1)."""
function arena_compare(arena::PositionArena, id::Int, @nospecialize(key::Tuple), buffer)
    empty!(buffer)
    node = id
    while node != 1
        push!(buffer, arena.indices[node])
        node = arena.parents[node]
    end
    depth = length(buffer)
    for i = 1:min(depth, length(key))
        a, b = buffer[depth-i+1], getfield(key, i)::Int
        a == b || return a < b ? -1 : 1
    end
    depth == length(key) ? 0 : depth < length(key) ? -1 : 1
end

function arena_id(t::LocationTable, @nospecialize(key))
    key isa Tuple || return 0
    for i = 1:length(key)
        getfield(key, i) isa Int || return 0
    end
    low, high = 1, length(t.files)
    buffer = Int[]
    while low <= high
        middle = (low + high) >>> 1
        c = arena_compare(t.arena, middle, key, buffer)
        c == 0 && return middle
        c < 0 ? (low = middle + 1) : (high = middle - 1)
    end
    0
end

Base.length(t::LocationTable) = length(t.files)
Base.haskey(t::LocationTable, @nospecialize(key)) = arena_id(t, key) != 0
function Base.get(t::LocationTable, @nospecialize(key), default)
    id = arena_id(t, key)
    id == 0 ? default : location_at(t, id)
end
function Base.getindex(t::LocationTable, @nospecialize(key))
    id = arena_id(t, key)
    id == 0 && throw(KeyError(key))
    location_at(t, id)
end
function Base.iterate(t::LocationTable, id = 1)
    id > length(t.files) && return nothing
    (Pair{Tuple, SourceLocation}(arena_tuple(t.arena, id), location_at(t, id)), id + 1)
end

"""Positions as a prefix trie, with the advice selected and the generated site at each."""
mutable struct PositionTrie
    selected::Any
    generated::Any
    children::Dict{Int, PositionTrie}
end

PositionTrie() = PositionTrie(nothing, nothing, Dict{Int, PositionTrie}())

function trie_node!(trie::PositionTrie, @nospecialize(position::Tuple))
    node = trie
    for i = 1:length(position)
        node = get!(PositionTrie, node.children, getfield(position, i)::Int)
    end
    node
end

trie_child(::Nothing, ::Int) = nothing
trie_child(node::PositionTrie, index::Int) = get(node.children, index, nothing)
trie_selected(::Nothing) = nothing
trie_selected(node::PositionTrie) = node.selected

"""An AST position as a concrete table key. Hash and equality match the tuple's."""
struct PositionKey
    position::Tuple
    PositionKey(@nospecialize(position::Tuple)) = new(position)
end

function Base.hash(key::PositionKey, h::UInt)
    # Base.hash(::Tuple) starts from the empty tuple's hash and folds from the last element.
    t = key.position
    out = hash((), h)
    for i = length(t):-1:1
        out = hash(getfield(t, i)::Int, out)
    end
    out
end

function Base.isequal(a::PositionKey, b::PositionKey)
    s, t = a.position, b.position
    length(s) == length(t) || return false
    for i = 1:length(s)
        getfield(s, i)::Int == getfield(t, i)::Int || return false
    end
    true
end

Base.:(==)(a::PositionKey, b::PositionKey) = isequal(a, b)

position_key(key::PositionKey) = key
position_key(@nospecialize(position::Tuple)) = PositionKey(position)
position_key(@nospecialize(other)) = nothing

"""Position-keyed table, read and written with tuple keys like a `Dict`."""
struct PositionTable{V} <: AbstractDict{Tuple, V}
    table::Dict{PositionKey, V}
end

PositionTable{V}() where {V} = PositionTable{V}(Dict{PositionKey, V}())

Base.length(t::PositionTable) = length(t.table)
Base.isempty(t::PositionTable) = isempty(t.table)
Base.sizehint!(t::PositionTable, n) = (sizehint!(t.table, n); t)
function Base.haskey(t::PositionTable, @nospecialize(key))
    k = position_key(key)
    !isnothing(k) && haskey(t.table, k)
end
function Base.get(t::PositionTable, @nospecialize(key), default)
    k = position_key(key)
    isnothing(k) ? default : get(t.table, k, default)
end
Base.get!(f::Base.Callable, t::PositionTable, @nospecialize(key)) =
    get!(f, t.table, position_key(key)::PositionKey)

const NO_POSITION_VALUE = Ref(nothing)

function Base.getindex(t::PositionTable, @nospecialize(key))
    value = get(t, key, NO_POSITION_VALUE)
    value === NO_POSITION_VALUE && throw(KeyError(key))
    value
end
Base.setindex!(t::PositionTable, value, @nospecialize(key)) =
    (t.table[position_key(key)::PositionKey] = value; t)
function Base.delete!(t::PositionTable, @nospecialize(key))
    k = position_key(key)
    isnothing(k) || delete!(t.table, k)
    t
end
function Base.iterate(t::PositionTable{V}, state...) where {V}
    next = iterate(t.table, state...)
    isnothing(next) && return nothing
    (pair, state) = next
    (Pair{Tuple, V}(pair.first.position, pair.second), state)
end

"""Set of positions, used with tuple elements like a `Set{Tuple}`."""
struct PositionSet <: AbstractSet{Tuple}
    set::Set{PositionKey}
end

PositionSet() = PositionSet(Set{PositionKey}())

Base.length(s::PositionSet) = length(s.set)
Base.isempty(s::PositionSet) = isempty(s.set)
function Base.in(@nospecialize(position), s::PositionSet)
    k = position_key(position)
    !isnothing(k) && k in s.set
end
Base.push!(s::PositionSet, @nospecialize(position)) =
    (push!(s.set, position_key(position)::PositionKey); s)
function Base.iterate(s::PositionSet, state...)
    next = iterate(s.set, state...)
    isnothing(next) && return nothing
    (next[1].position, next[2])
end
