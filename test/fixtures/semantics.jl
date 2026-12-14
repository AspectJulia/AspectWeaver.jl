function semantic_fixture(; fail = false)
    init = quote
        events = Symbol[]
        state = Ref(0)
    end
    definition = :(function work()
        push!(events, :start)
        state[] += 1
        push!(events, :finish)
        $fail && throw(ArgumentError("fixture failure"))
        state[] + 40
    end)
    body = Expr(:block, definition, :(work()))
    (; init, body, observe = :((state = state[], events = copy(events))))
end
