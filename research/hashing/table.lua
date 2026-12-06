local n = assert(tonumber(arg[2]))
local deletes = n == 10000000 and 8 or 128
local function int_key(i) return i * 4096 + 1 end
local function str_key(i) return string.format("key/%08x", i) end
local key = arg[1] == "str" and str_key or int_key
local now = os.clock
local t = now()
local m = {}
for i = 0, n - 1 do m[key(i * 53 % n)] = i + 1 end
local ins = now() - t

t = now()
local hit = 0
for i = 0, n - 1 do hit = hit + (m[key(i * 31 % n)] or 0) end
local ht = now() - t

t = now()
local miss = 0
for i = 0, n - 1 do miss = miss + (m[key(n + i * 31 % n)] or 0) end
local mt = now() - t

local function iterate()
    local sum, count = 0, 0
    for _, v in pairs(m) do sum, count = sum + v, count + 1 end
    return sum, count
end

t = now()
local walk = iterate()
local it = now() - t

t = now()
for i = 0, deletes - 1 do m[key((i * n // deletes) * 53 % n)] = nil end
local dt = now() - t

t = now()
local after, count = iterate()
local at = now() - t
local expected = n * (n + 1) // 2
assert(hit == expected and miss == 0 and walk == expected and count == n - deletes)
for i = 0, deletes - 1 do expected = expected - (i * n // deletes + 1) end
assert(after == expected)
print(("insert=%.0f hit=%.0f miss=%.0f iterate=%.0f delete=%.0f after=%.0f sum=%d"):format(
    ins*1e9, ht*1e9, mt*1e9, it*1e9, dt*1e9, at*1e9, after))
