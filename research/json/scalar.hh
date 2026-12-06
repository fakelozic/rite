// Scalar recursive descent for the generated corpus. Raw UTF-8 is assumed valid.
#pragma once

#include <charconv>
#include <cstdint>
#include <stdexcept>
#include <string>
#include <string_view>
#include <vector>

struct Row {
    int64_t id;
    std::string name;
    bool ok;
    std::vector<double> values;
};

struct Node {
    enum Kind { null, boolean, number, string, array, object };
    Kind kind;
    bool flag = false;
    double real = 0;
    std::string text;
    std::vector<Node> children;
    std::vector<std::string> keys;

    explicit Node(Kind k) : kind(k) {}

    const Node &get(std::string_view key) const {
        for (size_t i = 0; i < keys.size(); i++)
            if (keys[i] == key) return children[i];
        throw std::runtime_error("missing object member");
    }
};

template <class T> T convert_number(std::string_view text) {
    T result;
    const auto end = text.data() + text.size();
    const auto parsed = std::from_chars(text.data(), end, result);
    if (parsed.ec != std::errc{} || parsed.ptr != end)
        throw std::runtime_error("numeric conversion failed");
    return result;
}

class Scalar {
    std::string_view input;
    size_t at = 0;

    char peek() const { return at == input.size() ? '\0' : input[at]; }
    static bool digit(char c) { return c >= '0' && c <= '9'; }

    [[noreturn]] void fail() const {
        throw std::runtime_error("unexpected byte at " + std::to_string(at));
    }

    char take() {
        if (at == input.size()) fail();
        return input[at++];
    }

    void ws() {
        while (peek() == ' ' || peek() == '\n' || peek() == '\t' || peek() == '\r') at++;
    }

    void literal(std::string_view word) {
        if (input.substr(at, word.size()) != word) fail();
        at += word.size();
    }

    void digits() {
        if (!digit(peek())) fail();
        do { at++; } while (digit(peek()));
    }

    std::string_view number() {
        const size_t start = at;
        if (peek() == '-') at++;
        if (peek() == '0') at++;
        else digits();
        if (peek() == '.') {
            at++;
            digits();
        }
        if (peek() == 'e' || peek() == 'E') {
            at++;
            if (peek() == '+' || peek() == '-') at++;
            digits();
        }
        return input.substr(start, at - start);
    }

    unsigned hex4() {
        unsigned n = 0;
        for (int i = 0; i < 4; i++) {
            const char c = take();
            if (digit(c)) n = n * 16 + (c - '0');
            else if (c >= 'a' && c <= 'f') n = n * 16 + (c - 'a' + 10);
            else if (c >= 'A' && c <= 'F') n = n * 16 + (c - 'A' + 10);
            else fail();
        }
        return n;
    }

    void unicode(std::string &out) {
        unsigned cp = hex4();
        if (cp >= 0xd800 && cp <= 0xdbff) {
            literal("\\u");
            const unsigned low = hex4();
            if (low < 0xdc00 || low > 0xdfff) fail();
            cp = 0x10000 + ((cp - 0xd800) << 10) + (low - 0xdc00);
        } else if (cp >= 0xdc00 && cp <= 0xdfff) fail();
        if (cp >= 0x10000) {
            out.push_back(char(0xf0 | (cp >> 18)));
            out.push_back(char(0x80 | ((cp >> 12) & 63)));
        } else if (cp >= 0x800) {
            out.push_back(char(0xe0 | (cp >> 12)));
        }
        if (cp >= 0x800) out.push_back(char(0x80 | ((cp >> 6) & 63)));
        else if (cp >= 0x80) out.push_back(char(0xc0 | (cp >> 6)));
        out.push_back(char(cp < 0x80 ? cp : (0x80 | (cp & 63))));
    }

    std::string string() {
        if (take() != '"') fail();
        std::string out;
        size_t start = at;
        for (;;) {
            const auto c = static_cast<unsigned char>(take());
            if (c == '"') {
                out.append(input.substr(start, at - start - 1));
                return out;
            }
            if (c < 32) fail();
            if (c != '\\') continue;
            out.append(input.substr(start, at - start - 1));
            switch (take()) {
                case '"': out.push_back('"'); break;
                case '\\': out.push_back('\\'); break;
                case '/': out.push_back('/'); break;
                case 'b': out.push_back('\b'); break;
                case 'f': out.push_back('\f'); break;
                case 'n': out.push_back('\n'); break;
                case 'r': out.push_back('\r'); break;
                case 't': out.push_back('\t'); break;
                case 'u': unicode(out); break;
                default: fail();
            }
            start = at;
        }
    }

    template <class F> void container(char begin, char end, F entry) {
        ws();
        if (take() != begin) fail();
        ws();
        if (peek() != end) {
            for (;;) {
                entry();
                ws();
                if (peek() != ',') break;
                at++;
                ws();
            }
        }
        if (take() != end) fail();
    }

    template <class F> void object(F entry) {
        container('{', '}', [&] {
            auto key = string();
            ws();
            if (take() != ':') fail();
            ws();
            entry(std::move(key));
        });
    }

    bool boolean() {
        if (peek() == 't') {
            literal("true");
            return true;
        }
        literal("false");
        return false;
    }

    Row row() {
        Row result{};
        unsigned fields = 0;
        object([&](const std::string &key) {
            unsigned field;
            if (key == "id") {
                field = 1;
                result.id = convert_number<int64_t>(number());
            } else if (key == "name") {
                field = 2;
                result.name = string();
            } else if (key == "ok") {
                field = 4;
                result.ok = boolean();
            } else if (key == "values") {
                field = 8;
                container('[', ']', [&] { result.values.push_back(convert_number<double>(number())); });
            } else fail();
            if (fields & field) fail();
            fields |= field;
        });
        if (fields != 15) fail();
        return result;
    }

    Node node(unsigned depth) {
        if (depth == 512) fail();
        ws();
        switch (peek()) {
            case '{': {
                Node result(Node::object);
                object([&](std::string key) {
                    result.keys.push_back(std::move(key));
                    result.children.push_back(node(depth + 1));
                });
                return result;
            }
            case '[': {
                Node result(Node::array);
                container('[', ']', [&] { result.children.push_back(node(depth + 1)); });
                return result;
            }
            case '"': {
                Node result(Node::string);
                result.text = string();
                return result;
            }
            case 't': case 'f': {
                Node result(Node::boolean);
                result.flag = boolean();
                return result;
            }
            case 'n':
                literal("null");
                return Node(Node::null);
            default: {
                Node result(Node::number);
                result.text = number();
                result.real = convert_number<double>(result.text);
                return result;
            }
        }
    }

    void finish() {
        ws();
        if (at != input.size()) fail();
    }

public:
    explicit Scalar(std::string_view text) : input(text) {}

    Node tree() {
        auto result = node(0);
        finish();
        return result;
    }

    std::vector<Row> typed(bool lines) {
        std::vector<Row> result;
        if (lines) result.push_back(row());
        else object([&](const std::string &key) {
            if (key != "items") fail();
            container('[', ']', [&] { result.push_back(row()); });
        });
        finish();
        return result;
    }
};
