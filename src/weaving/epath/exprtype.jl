abstract type ExprType end

"""
Set attribute `name` of `n`, replacing one of the same name, without a Julia node per
attribute. Unlike `EzXML.AttributeNode`, the value is kept literally (`&` is not an
entity reference).
"""
function xml_attribute!(n::EzXML.Node, name::AbstractString, value::AbstractString)
    n[name] = value
    n
end

function to_xml(node::ExprType)
    xml = base_xml(node)
    if hasproperty(node, :attributes) && !isempty(node.attributes)
        xml["attr"] = join(unique(node.attributes), " ")
    end
    xml
end

function xml_display_segment(xml)
    # Syntax metadata and source attributes are selectable in XML but not part of
    # display paths.
    xml.name * join([
        "[@$(attr.name)=$(xpath_literal(attr.content))]" for
        attr in EzXML.attributes(xml) if attr.name ∉ (
            "_ajid",
            "_ajfile",
            "_ajline",
            "_ajkeywords",
            "_ajwherebounds",
            "_ajrefkind",
            "syntax"
        )
    ])
end

to_path(node::ExprType) = xml_display_segment(to_xml(node))
