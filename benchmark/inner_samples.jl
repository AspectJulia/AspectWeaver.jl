median(values) = sort(values)[cld(length(values), 2)]

function measure_inner_samples(f, inner, samples, warmup)
    for _ = 1:warmup
        f()
    end
    rows = NTuple{3, Float64}[]
    for _ = 1:samples
        GC.gc()
        m = @timed for _ = 1:inner
            f()
        end
        push!(
            rows,
            (m.time / inner, Base.gc_alloc_count(m.gcstats) / inner, m.bytes / inner)
        )
    end
    times = first.(rows)
    (median(times), minimum(times), median(getindex.(rows, 2)), median(getindex.(rows, 3)))
end
