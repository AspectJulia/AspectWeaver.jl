module AspectWeaver

import Logging

include("weaving/Weaving.jl")
include("tools/Tools.jl")

include("api/public.jl")
include("api/compat.jl")

end
