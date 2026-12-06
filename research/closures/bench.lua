local function factory(a, b, c, d)
    return function(x) return x + a + b + c + d end
end

local function run(n, chunk, filtering)
    local sum = 0
    for start = 0, n - 1, chunk do
        local f = factory(3, 5, 7, 9)
        local finish = math.min(start + chunk, n) - 1
        if filtering then
            for x = start, finish do
                if f(x) & 1 == 0 then sum = sum + x + 1 end
            end
        else
            for x = start, finish do sum = sum + f(x) end
        end
    end
    return sum
end

local n = assert(tonumber(arg[1]))
print(("repr=lua n=%d"):format(n))
for _, chunk in ipairs({n, 1024, 1}) do
    for _, filtering in ipairs({false, true}) do
        collectgarbage("collect")
        local start = os.clock()
        local sum = run(n, chunk, filtering)
        local elapsed = math.floor((os.clock() - start) * 1e9)
        local half = (n + 1) // 2
        assert(sum == (filtering and half * half or n * (n - 1) // 2 + 24 * n))
        print(("mode=%s chunk=%d ns=%d sum=%d"):format(
            filtering and "filter" or "map", chunk, elapsed, sum))
    end
end
