#include "yyjson.h"

#include <bit>
#include <chrono>
#include <cstdint>
#include <cstdlib>
#include <emmintrin.h>
#include <iostream>
#include <memory>
#include <string>
#include <string_view>
#include <vector>

using View = std::string_view;
using Clock = std::chrono::steady_clock;

static const char *scalar_end(const char *p, const char *end) {
    while (p != end) {
        const auto c = static_cast<unsigned char>(*p);
        if (c < 32 || c == '"' || c == '\\') break;
        ++p;
    }
    return p;
}

static const char *vector_end(const char *p, const char *end) {
    const auto quote = _mm_set1_epi8('"');
    const auto slash = _mm_set1_epi8('\\');
    const auto ceiling = _mm_set1_epi8(31);
    while (end - p >= 16) {
        const auto bytes = _mm_loadu_si128(reinterpret_cast<const __m128i *>(p));
        const auto control = _mm_cmpeq_epi8(_mm_max_epu8(bytes, ceiling), ceiling);
        const auto escape = _mm_or_si128(control,
            _mm_or_si128(_mm_cmpeq_epi8(bytes, quote), _mm_cmpeq_epi8(bytes, slash)));
        const auto hits = static_cast<unsigned>(_mm_movemask_epi8(escape));
        if (hits) return p + std::countr_zero(hits);
        p += 16;
    }
    return scalar_end(p, end);
}

static void escape(std::string &out, unsigned char c) {
    switch (c) {
        case '"': out += "\\\""; return;
        case '\\': out += "\\\\"; return;
        case '\n': out += "\\n"; return;
        case '\r': out += "\\r"; return;
        case '\t': out += "\\t"; return;
        case 8: out += "\\b"; return;
        case 12: out += "\\f"; return;
        default: {
            constexpr char hex[] = "0123456789abcdef";
            const char escaped[] = {'\\', 'u', '0', '0', hex[c >> 4], hex[c & 15]};
            out.append(escaped, sizeof escaped);
        }
    }
}

template <const char *(*scan)(const char *, const char *)>
static void write(std::string &out, const std::vector<View> &in, bool pretty) {
    out.clear();
    out += '[';
    for (size_t i = 0; i < in.size(); i++) {
        if (i != 0) out += ',';
        if (pretty) out += "\n  ";
        out += '"';
        auto *p = in[i].data();
        const auto *end = p + in[i].size();
        while (p != end) {
            const auto *next = scan(p, end);
            out.append(p, next - p);
            if (next == end) break;
            escape(out, static_cast<unsigned char>(*next));
            p = next + 1;
        }
        out += '"';
    }
    if (pretty && !in.empty()) out += '\n';
    out += ']';
}

static void require(bool ok) {
    if (!ok) {
        std::cerr << "writer input or output failed validation\n";
        std::exit(1);
    }
}

int main(int argc, char **argv) {
    require(argc == 3);
    std::unique_ptr<yyjson_doc, decltype(&yyjson_doc_free)> input(
        yyjson_read_file(argv[2], 0, nullptr, nullptr), yyjson_doc_free);
    require(bool(input));
    std::unique_ptr<yyjson_mut_doc, decltype(&yyjson_mut_doc_free)> reference(
        yyjson_mut_doc_new(nullptr), yyjson_mut_doc_free);
    require(bool(reference));
    auto *array = yyjson_mut_arr(reference.get());
    yyjson_mut_doc_set_root(reference.get(), array);
    yyjson_arr_iter iter = yyjson_arr_iter_with(yyjson_obj_get(yyjson_doc_get_root(input.get()), "items"));
    std::vector<View> strings;
    size_t decoded_bytes = 0;
    while (auto *row = yyjson_arr_iter_next(&iter)) {
        auto *name = yyjson_obj_get(row, "name");
        const auto s = View(yyjson_get_str(name), yyjson_get_len(name));
        strings.push_back(s);
        decoded_bytes += s.size();
        require(yyjson_mut_arr_append(array, yyjson_mut_strn(reference.get(), s.data(), s.size())));
    }
    for (bool pretty : {false, true}) {
        size_t size;
        const auto format = pretty ? YYJSON_WRITE_PRETTY_TWO_SPACES : YYJSON_WRITE_NOFLAG;
        std::unique_ptr<char, decltype(&std::free)> expected(
            yyjson_mut_write(reference.get(), format, &size), std::free);
        require(bool(expected));
        std::string out;
        out.reserve(size);
        for (int run = 0; run <= 7; ++run) {
            auto test = [&](const char *name, auto writer) {
                const auto start = Clock::now();
                writer(out, strings, pretty);
                const auto elapsed = std::chrono::duration_cast<std::chrono::nanoseconds>(Clock::now() - start);
                require(out == View(expected.get(), size));
                std::cout << "case=" << argv[1] << " mode=" << (pretty ? "pretty" : "compact")
                    << " backend=" << name << " run=" << run << " ns=" << elapsed.count()
                    << " strings=" << strings.size() << " decoded_bytes=" << decoded_bytes
                    << " encoded_bytes=" << size << '\n';
            };
            if (run % 2 == 0) {
                test("scalar", write<scalar_end>);
                test("sse2", write<vector_end>);
            } else {
                test("sse2", write<vector_end>);
                test("scalar", write<scalar_end>);
            }
        }
    }
}
