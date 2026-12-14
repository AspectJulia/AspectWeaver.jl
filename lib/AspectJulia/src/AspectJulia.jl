"""
    AspectJulia

Former name of `AspectWeaver`, kept so that published code written with
`using AspectJulia` keeps working. Every binding is the original AspectWeaver
binding; new code should use AspectWeaver directly.
"""
module AspectJulia

import AspectWeaver

# Root bindings, including qualified-only ones and the Weaving/Tools modules.
for name in names(AspectWeaver; all = true, imported = true)
    name in (:AspectWeaver, :eval, :include) && continue
    startswith(String(name), "#") && continue
    @eval import AspectWeaver: $name
    Base.isexported(AspectWeaver, name) && @eval export $name
end

end
