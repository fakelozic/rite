local case, source, extra = ...
if case == 'capture' then
    local out, err = require('capture').run(source, extra)
    local size = tonumber(extra)
    assert(#out == size // 2 and #err == size // 2)
    assert(size == 0 or (out:sub(1, 1) == 'x' and err:sub(-1) == 'x'))
    print(size)
else
    local cjson = require('cjson')
    cjson.decode_array_with_array_mt(true)
    cjson.encode_number_precision(16)
    cjson.encode_keep_buffer(false)
    local function decode()
        local input <close> = assert(io.open(source, 'rb'))
        return cjson.decode(input:read('*a'))
    end
    local value = decode()
    if case == 'api' then
        assert(#value.items == 1 or (value.items[1].id == 0 and value.items[#value.items].id == #value.items - 1))
        print(#value.items)
    else
        assert(value[1].tags[2] == 'bé' and #value[1].kids == 0)
        print(#value)
        print(assert(utf8.len(cjson.encode(value))))
    end
end
