# The root exports every name that Weaving and Tools export, as the same bindings.
using .Weaving, .Tools

for mod in (Weaving, Tools), name in names(mod)
    name === nameof(mod) || @eval export $name
end
