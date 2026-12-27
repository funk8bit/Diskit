#pragma once

#include <cmath>
#include <cstdint>
#include <limits>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

// A compact read-only JSON document for bridge snapshots and replies.
// Windows.Data.Json builds a COM object per value, which costs tens of
// milliseconds per large snapshot; this parses the UTF-8 bytes once into a
// flat node table and decodes strings only when they are read.
namespace diskit::json
{
    enum class Type : uint8_t { Null, Boolean, Number, String, Array, Object };

    class Document;

    // A JSON number as T when it is a whole value in T's range, which is
    // [lowest, 2^digits), both exact doubles; nullopt otherwise.
    template <typename T> std::optional<T> Integer(double number) noexcept
    {
        if (!(number >= static_cast<double>(std::numeric_limits<T>::lowest())) ||
            !(number < std::ldexp(1.0, std::numeric_limits<T>::digits)) ||
            std::floor(number) != number) return std::nullopt;
        return static_cast<T>(number);
    }

    // One value in a parsed document, valid while the document lives. A
    // default view is absent: lookups on missing keys, out-of-range indexes and
    // the wrong type return absent views, and absent views read as their
    // fallbacks, so callers state the fallback once at the read.
    class Value
    {
    public:
        Value() = default;

        // Whether the value is present at all (JSON null is present).
        explicit operator bool() const noexcept { return m_document != nullptr; }
        Type Kind() const noexcept;
        bool IsNumber() const noexcept { return Kind() == Type::Number; }
        bool IsString() const noexcept { return Kind() == Type::String; }
        bool IsBoolean() const noexcept { return Kind() == Type::Boolean; }
        bool IsArray() const noexcept { return Kind() == Type::Array; }
        bool IsObject() const noexcept { return Kind() == Type::Object; }

        // Object members; keys are ASCII.
        Value operator[](std::string_view key) const noexcept;
        bool Has(std::string_view key) const noexcept { return static_cast<bool>((*this)[key]); }

        double Number(double fallback = 0) const noexcept;
        // A number that is a whole value in T's range (json::Integer), else
        // the fallback, as for an absent value.
        template <typename T> T Integer(T fallback = 0) const noexcept
        {
            return json::Integer<T>(Number(std::numeric_limits<double>::quiet_NaN())).value_or(fallback);
        }
        bool Boolean(bool fallback = false) const noexcept;
        std::wstring String(std::wstring_view fallback = {}) const;
        // Compares a string value with ASCII text without decoding it.
        bool Equals(std::string_view ascii) const noexcept;

        // Array elements (and object member count).
        uint32_t Size() const noexcept;
        Value At(uint32_t index) const noexcept;
        // Object members by position: the key (a string) and its value.
        Value KeyAt(uint32_t index) const noexcept;
        Value ValueAt(uint32_t index) const noexcept;

        class Iterator
        {
        public:
            Iterator(Value const& array, uint32_t index) noexcept : m_array(array), m_index(index) {}
            Value operator*() const noexcept { return m_array.At(m_index); }
            Iterator& operator++() noexcept { ++m_index; return *this; }
            bool operator!=(Iterator const& other) const noexcept { return m_index != other.m_index; }

        private:
            Value const& m_array;
            uint32_t m_index;
        };
        Iterator begin() const noexcept { return { *this, 0 }; }
        Iterator end() const noexcept { return { *this, IsArray() ? Size() : 0 }; }

    private:
        friend class Document;
        Value(Document const* document, uint32_t node) noexcept : m_document(document), m_node(node) {}

        Document const* m_document{ nullptr };
        uint32_t m_node{ 0 };
    };

    class Document
    {
    public:
        // Returns null when the text is not one complete JSON value; numbers
        // follow RFC 8259's grammar and must be finite doubles.
        static std::shared_ptr<Document const> Parse(std::string text);
        // The same, parsed into `previous` when the caller holds its only
        // reference, keeping its arrays' capacity; `spare` then receives
        // its old text, emptied with its capacity kept. A shared `previous` is
        // left alone and a new document is made.
        static std::shared_ptr<Document const> Parse(
            std::string text, std::shared_ptr<Document const> previous, std::string& spare);
        Value Root() const noexcept { return m_nodes.empty() ? Value() : Value(this, 0); }
        size_t Bytes() const noexcept { return m_text.size(); }
        std::string_view Text() const noexcept { return m_text; }

    private:
        friend class Value;
        friend class Parser;

        struct Node
        {
            Type type{ Type::Null };
            bool escaped{ false };
            bool boolean{ false };
            // Strings: the raw bytes between the quotes. Containers: the
            // range of their children (objects: key, value pairs) in m_children.
            uint32_t offset{ 0 };
            uint32_t length{ 0 };
            double number{ 0 };
        };

        std::string m_text;
        std::vector<Node> m_nodes;
        std::vector<uint32_t> m_children;
        // The parser's scratch: the children of the containers still open.
        std::vector<uint32_t> m_pending;
    };
}
