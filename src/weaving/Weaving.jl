# Core definitions have one owner; peripheral tools only consume this namespace.
module Weaving

import Logging

include("util.jl")
include("advice/advice.jl")
include("match/argument.jl")
include("pointcut/pointcut.jl")
include("configuration/options.jl")
include("ajnode.jl")
include("syntax_types.jl")
include("joinpoint/joinpoint.jl")
include("adviceinfo.jl")
include("customnode.jl")
include("aspect.jl")
include("introduction.jl")
include("pipeline/preprocess.jl")
include("epath/epath.jl")
include("pipeline/emit.jl")
include("pipeline/diagnostics.jl")
include("pipeline/weaver.jl")
include("api/macros.jl")
include("api/weave.jl")
include("api/setupasp.jl")
include("configuration/snapshot.jl")
include("configuration/bundle.jl")
include("api/useasp.jl")
include("precompile.jl")

# Entries a package image kept from precompilation do not hold in this session.
__init__() = reset_world!(GENERIC_DEEPCOPY)

end
