
struct PointcutXPath <: Pointcut
    xpath::String
    file::String
    line::Int
end

@pointcut_macro PointcutXPath(xpath) = PointcutXPath(xpath)

function to_xpath(pc::PointcutXPath)
    pc.xpath
end
