#include "dragonbox/dragonbox_to_chars.h"
#include "fast_float/fast_float.h"
#include "fp_to_chars.h"
#include "ryu/ryu.h"
#include "schubfach_64.h"

#include <array>
#include <bit>
#include <charconv>
#include <chrono>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iostream>
#include <string_view>
#include <vector>

using Clock = std::chrono::steady_clock;
using View = std::string_view;
constexpr int trials = 7;

static void require(bool ok, View message) {
    if (!ok) {
        std::cerr << message << '\n';
        std::exit(1);
    }
}

static char *ryu(double x, char *out) { return out + d2s_buffered_n(x, out); }
static char *dragon(double x, char *out) { return jkj::dragonbox::to_chars_n(x, out); }
static char *dragon_small(double x, char *out) {
    return jkj::dragonbox::to_chars_n(x, out, jkj::dragonbox::policy::cache::compact);
}
static char *grisu(double x, char *out) { return jkj::fp_to_chars_n(x, out); }
static char *schub(double x, char *out) { return schubfach::Dtoa(out, x); }
static char *standard_float(double x, char *out) {
    return std::to_chars(out, out + 64, x, std::chars_format::scientific).ptr;
}

static uint64_t magnitude(int64_t n) {
    const uint64_t mask = uint64_t(0) - (uint64_t(n) >> 63);
    return (uint64_t(n) ^ mask) - mask;
}

static char *digits1(int64_t n, char *out) {
    uint64_t value = magnitude(n);
    char temporary[20];
    char *end = temporary + sizeof temporary;
    char *p = end;
    do {
        *--p = char('0' + value % 10);
        value /= 10;
    } while (value != 0);
    if (n < 0) *--p = '-';
    return static_cast<char *>(std::memcpy(out, p, end - p)) + (end - p);
}

constexpr auto pair_table = [] {
    std::array<char, 200> table{};
    for (unsigned i = 0; i < 100; ++i) {
        table[2 * i] = char('0' + i / 10);
        table[2 * i + 1] = char('0' + i % 10);
    }
    return table;
}();

static void put_pair(char *p, unsigned n) {
    std::memcpy(p, &pair_table[2 * n], 2);
}

static char *digits2(int64_t n, char *out) {
    uint64_t value = magnitude(n);
    char temporary[20];
    char *end = temporary + sizeof temporary;
    char *p = end;
    while (value >= 100) {
        p -= 2;
        put_pair(p, value % 100);
        value /= 100;
    }
    p -= 2;
    put_pair(p, value);
    p += value < 10;
    if (n < 0) *--p = '-';
    return static_cast<char *>(std::memcpy(out, p, end - p)) + (end - p);
}

constexpr auto powers10 = [] {
    std::array<uint64_t, 20> out{1};
    for (unsigned i = 1; i < out.size(); ++i) out[i] = 10 * out[i - 1];
    return out;
}();

static void put_quad(char *p, unsigned n) {
    put_pair(p, n / 100);
    put_pair(p + 2, n % 100);
}

static char *fixed_work(int64_t n, char *out) {
    const uint64_t value = magnitude(n);
    const unsigned lg = 63 - std::countl_zero(value | 1);
    const unsigned d = (lg * 1233) >> 12;
    const unsigned width = d + 1 + (value >= powers10[d + 1]);
    const unsigned negative = uint64_t(n) >> 63;
    char temporary[20];
    put_quad(temporary, value / 10'000'000'000'000'000ULL);
    put_quad(temporary + 4, (value / 1'000'000'000'000ULL) % 10'000);
    put_quad(temporary + 8, (value / 100'000'000ULL) % 10'000);
    put_quad(temporary + 12, (value / 10'000) % 10'000);
    put_quad(temporary + 16, value % 10'000);
    out[0] = '-';
    std::memcpy(out + negative, temporary + sizeof temporary - width, width);
    return out + negative + width;
}

static char *standard_int(int64_t n, char *out) {
    return std::to_chars(out, out + 64, n).ptr;
}

struct FloatCase { uint64_t bits, digits; };

template <class T> static std::vector<T> read_binary(const std::string &name) {
    std::ifstream file(name, std::ios::binary | std::ios::ate);
    require(bool(file), "open binary input");
    auto bytes = size_t(file.tellg());
    require(bytes % sizeof(T) == 0, "read binary input size");
    std::vector<T> data(bytes / sizeof(T));
    file.seekg(0);
    file.read(reinterpret_cast<char *>(data.data()), bytes);
    require(bool(file), "read binary input");
    return data;
}

static size_t significant_digits(View text) {
    text = text.substr(0, text.find_first_of("eE"));
    size_t count = 0, held_zeros = 0;
    for (char c : text) {
        if (c == '0') {
            if (count) held_zeros++;
        } else if (c >= '1' && c <= '9') {
            count += held_zeros + 1;
            held_zeros = 0;
        }
    }
    return count ? count : 1;
}

static double fast_parse(View text) {
    double value = 0;
    auto result = fast_float::from_chars(text.data(), text.data() + text.size(), value);
    // Subnormal values rounded to signed zero report range error in this API.
    require((result.ec == std::errc{} ||
             (result.ec == std::errc::result_out_of_range && value == 0)) &&
            result.ptr == text.data() + text.size(), "fast_float parse failed");
    return value;
}

static double std_parse(View text) {
    // Caller supplies NUL-terminated std::string storage.
    char *end;
    double value = std::strtod(text.data(), &end);
    require(end == text.data() + text.size(), "strtod parse failed");
    return value;
}

static void result(View operation, View backend, View corpus, int run,
                   size_t count, Clock::time_point start, uint64_t check) {
    const auto ns = std::chrono::duration_cast<std::chrono::nanoseconds>(Clock::now() - start).count();
    std::cout << "op=" << operation << " backend=" << backend << " corpus=" << corpus
        << " run=" << run << " count=" << count << " ns=" << ns << " check=" << check << '\n';
}

static uint64_t consume(const char *out, const char *end) {
    asm volatile("" : : "r"(out) : "memory");
    return uint64_t(end - out) + static_cast<unsigned char>(out[0]) +
        static_cast<unsigned char>(end[-1]);
}

template <char *(*format)(double, char *)>
static void float_run(View backend, View corpus, const std::vector<FloatCase> &input) {
    char out[64];
    for (auto x : input) {
        const View text(out, format(std::bit_cast<double>(x.bits), out) - out);
        if (std::bit_cast<uint64_t>(fast_parse(text)) != x.bits || significant_digits(text) != x.digits) {
            std::cerr << backend << " bits=" << std::hex << x.bits << " text=" << text << '\n';
            require(false, "not shortest or failed round-trip");
        }
    }
    for (int run = 0; run <= trials; ++run) {
        const auto start = Clock::now();
        uint64_t check = 0;
        for (auto x : input) check += consume(out, format(std::bit_cast<double>(x.bits), out));
        result("float", backend, corpus, run, input.size(), start, check);
    }
}

template <char *(*format)(int64_t, char *)>
static void int_run(View backend, View corpus, const std::vector<int64_t> &input) {
    char out[64], expected[64];
    for (auto x : input)
        require(View(out, format(x, out) - out) == View(expected, standard_int(x, expected) - expected),
                "int rendering differs from std::to_chars");
    for (int run = 0; run <= trials; ++run) {
        const auto start = Clock::now();
        uint64_t check = 0;
        for (auto x : input) check += consume(out, format(x, out));
        result("int", backend, corpus, run, input.size(), start, check);
    }
}

struct ParseCase { uint64_t bits; std::string text; };

template <double (*parse)(View)>
static void parse_run(View backend, View corpus, const std::vector<ParseCase> &input) {
    for (const auto &x : input) {
        if (std::bit_cast<uint64_t>(parse(x.text)) != x.bits) {
            std::cerr << backend << " bits=" << std::hex << x.bits << " text=" << x.text << '\n';
            require(false, "decimal parser returned wrong bits");
        }
    }
    for (int run = 0; run <= trials; ++run) {
        const auto start = Clock::now();
        uint64_t check = 0;
        for (const auto &x : input) check += std::bit_cast<uint64_t>(parse(x.text));
        result("parse", backend, corpus, run, input.size(), start, check);
    }
}

int main(int argc, char **argv) {
    require(argc == 2, "expected corpus directory");
    const std::string dir = argv[1];
    for (View case_name : {"short", "wide"}) {
        const auto floats = read_binary<FloatCase>(dir + "/float-" + std::string(case_name) + ".bin");
        float_run<ryu>("ryu", case_name, floats);
        float_run<grisu>("grisu-exact", case_name, floats);
        float_run<dragon>("dragonbox", case_name, floats);
        float_run<dragon_small>("dragonbox-compact", case_name, floats);
        float_run<schub>("schubfach", case_name, floats);
        float_run<standard_float>("cpp-to-chars", case_name, floats);
        const auto ints = read_binary<int64_t>(dir + "/int-" + std::string(case_name) + ".bin");
        int_run<digits1>("digit", case_name, ints);
        int_run<digits2>("digit-pair", case_name, ints);
        int_run<fixed_work>("fixed-work", case_name, ints);
        int_run<standard_int>("cpp-to-chars", case_name, ints);
    }
    for (View case_name : {"short", "wide", "hard"}) {
        std::ifstream file(dir + "/parse-" + std::string(case_name) + ".txt");
        require(bool(file), "open decimal input");
        std::vector<ParseCase> input;
        for (std::string line; std::getline(file, line); ) {
            uint64_t bits;
            const auto end = line.data() + 16;
            require(std::from_chars(line.data(), end, bits, 16).ptr == end, "read decimal oracle");
            input.push_back({bits, line.substr(17)});
        }
        parse_run<fast_parse>("fast-float", case_name, input);
        parse_run<std_parse>("strtod", case_name, input);
    }
}
