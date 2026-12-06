#include "scalar.hh"
#include "simdjson.h"
#include "yyjson.h"

#include <fstream>
#include <iostream>
#include <memory>

struct Digest {
    int64_t count = 0;
    int64_t sum = 0;

    void add(int64_t id, std::string_view name, bool ok, size_t len) {
        count++;
        sum += id + ok + 3 * int64_t(name.size()) + static_cast<unsigned char>(name.front())
            + static_cast<unsigned char>(name.back()) + 7 * int64_t(len);
    }

    void sample(double x) { sum += int64_t(x * 8); }

    void typed(const Row &r) {
        add(r.id, r.name, r.ok, r.values.size());
        for (double x : r.values) sample(x);
    }

    void scalar(const Node &r) {
        const auto &xs = r.get("values").children;
        add(convert_number<int64_t>(r.get("id").text), r.get("name").text, r.get("ok").flag, xs.size());
        for (const auto &x : xs) sample(x.real);
    }

    void dom(simdjson::dom::element r) {
        auto xs = r["values"].get_array().value();
        add(r["id"].get_int64().value(), r["name"].get_string().value(), r["ok"].get_bool().value(), xs.size());
        for (auto x : xs) sample(x.get_double().value());
    }

    void yy(yyjson_val *r) {
        auto *xs = member(r, "values");
        add(yyjson_get_sint(member(r, "id")), name(r), yyjson_get_bool(member(r, "ok")), yyjson_arr_size(xs));
        yyjson_arr_iter iterator = yyjson_arr_iter_with(xs);
        while (auto *x = yyjson_arr_iter_next(&iterator)) sample(yyjson_get_num(x));
    }

    static yyjson_val *member(yyjson_val *r, const char *key) {
        auto *v = yyjson_obj_get(r, key);
        if (!v) throw std::runtime_error("missing yyjson key");
        return v;
    }

    static std::string_view name(yyjson_val *r) {
        auto *v = member(r, "name");
        return {yyjson_get_str(v), yyjson_get_len(v)};
    }
};

static Row yy_row(yyjson_val *r) {
    Row result{yyjson_get_sint(Digest::member(r, "id")), std::string(Digest::name(r)),
               yyjson_get_bool(Digest::member(r, "ok")), {}};
    auto *xs = Digest::member(r, "values");
    result.values.reserve(yyjson_arr_size(xs));
    yyjson_arr_iter iterator = yyjson_arr_iter_with(xs);
    while (auto *x = yyjson_arr_iter_next(&iterator)) result.values.push_back(yyjson_get_num(x));
    return result;
}

template <class T> static Row simd_row(T &r) {
    Row result{r["id"].get_int64().value(), std::string(r["name"].get_string().value()),
               r["ok"].get_bool().value(), {}};
    for (auto x : r["values"].get_array()) result.values.push_back(x.get_double().value());
    return result;
}

int main(int argc, char **argv) {
    if (argc != 5) return 64;
    std::string_view backend = argv[1];
    const bool typed = std::string_view(argv[2]) == "typed";
    const bool lines = std::string_view(argv[3]) == "lines";
    std::ifstream file(argv[4], std::ios::binary | std::ios::ate);
    if (!file) return 66;
    const auto size = static_cast<size_t>(file.tellg());
    std::string data(size + simdjson::SIMDJSON_PADDING, '\0');
    file.seekg(0);
    if (!file.read(data.data(), static_cast<std::streamsize>(size))) return 74;

    Digest digest;
    simdjson::dom::parser dom;
    simdjson::ondemand::parser ondemand;

    auto parse = [&](std::string_view input) {
        if (backend == "scalar") {
            Scalar parser(input);
            if (typed) {
                for (const auto &r : parser.typed(lines)) digest.typed(r);
            } else {
                const auto root = parser.tree();
                if (lines) digest.scalar(root);
                else for (const auto &r : root.get("items").children) digest.scalar(r);
            }
        } else if (backend == "yyjson") {
            std::unique_ptr<yyjson_doc, decltype(&yyjson_doc_free)> doc(
                yyjson_read(input.data(), input.size(), 0), yyjson_doc_free);
            if (!doc) throw std::runtime_error("yyjson parse failed");
            auto *root = yyjson_doc_get_root(doc.get());
            if (lines) {
                if (typed) digest.typed(yy_row(root));
                else digest.yy(root);
            } else {
                auto *items = Digest::member(root, "items");
                yyjson_arr_iter it = yyjson_arr_iter_with(items);
                if (typed) {
                    std::vector<Row> output;
                    output.reserve(yyjson_arr_size(items));
                    while (auto *r = yyjson_arr_iter_next(&it)) output.push_back(yy_row(r));
                    for (const auto &r : output) digest.typed(r);
                } else {
                    while (auto *r = yyjson_arr_iter_next(&it)) digest.yy(r);
                }
            }
        } else if (typed) {
            auto root = ondemand.iterate(simdjson::padded_string_view(
                input.data(), input.size(), data.data() + data.size() - input.data())).value();
            if (lines) digest.typed(simd_row(root));
            else {
                std::vector<Row> output;
                for (auto r : root["items"].get_array()) output.push_back(simd_row(r));
                for (const auto &r : output) digest.typed(r);
            }
        } else {
            auto root = dom.parse(input.data(), input.size(), false).value();
            if (lines) digest.dom(root);
            else for (auto r : root["items"].get_array()) digest.dom(r);
        }
    };

    if (lines) {
        size_t start = 0;
        while (start < size) {
            const size_t end = data.find('\n', start);
            if (end >= size) return 65;
            parse(std::string_view(data.data() + start, end - start));
            start = end + 1;
        }
    } else {
        parse(std::string_view(data.data(), size));
    }
    std::cout << digest.count << " " << digest.sum << "\n";
}
