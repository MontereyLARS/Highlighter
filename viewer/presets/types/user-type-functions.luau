type function Optional(t)
    return types.unionof(t, types.singleton(nil))
end
