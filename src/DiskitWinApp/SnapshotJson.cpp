#include "pch.h"
#include "SnapshotJson.h"

#include <charconv>
#include <cmath>
#include <cstring>

namespace diskit::json
{
    namespace
    {
        void AppendUtf8(std::wstring& out, char const* text, size_t length)
        {
            if (length == 0) return;
            bool ascii = true;
            for (size_t index = 0; index < length; ++index)
            {
                if (static_cast<unsigned char>(text[index]) >= 0x80) { ascii = false; break; }
            }
            size_t start = out.size();
            if (ascii)
            {
                out.resize(start + length);
                for (size_t index = 0; index < length; ++index) out[start + index] = static_cast<wchar_t>(text[index]);
                return;
            }
            int count = MultiByteToWideChar(CP_UTF8, 0, text, static_cast<int>(length), nullptr, 0);
            if (count <= 0) return;
            out.resize(start + static_cast<size_t>(count));
            MultiByteToWideChar(CP_UTF8, 0, text, static_cast<int>(length), out.data() + start, count);
        }

        int Hex(char character) noexcept
        {
            if (character >= '0' && character <= '9') return character - '0';
            if (character >= 'a' && character <= 'f') return character - 'a' + 10;
            if (character >= 'A' && character <= 'F') return character - 'A' + 10;
            return -1;
        }
    }

    class Parser
    {
    public:
        explicit Parser(Document& document) noexcept :
            m_document(document),
            m_cursor(document.m_text.data()),
            m_end(document.m_text.data() + document.m_text.size())
        {
        }

        bool Run()
        {
            SkipSpace();
            if (!ParseValue(0)) return false;
            SkipSpace();
            return m_cursor == m_end;
        }

    private:
        static constexpr int MaximumDepth = 256;

        void SkipSpace() noexcept
        {
            while (m_cursor < m_end &&
                (*m_cursor == ' ' || *m_cursor == '\n' || *m_cursor == '\r' || *m_cursor == '\t')) ++m_cursor;
        }

        uint32_t NewNode(Type type)
        {
            m_document.m_nodes.push_back(Document::Node{ type });
            return static_cast<uint32_t>(m_document.m_nodes.size() - 1);
        }

        bool ParseValue(int depth)
        {
            if (depth > MaximumDepth || m_cursor >= m_end) return false;
            switch (*m_cursor)
            {
            case '{': return ParseContainer(depth, true);
            case '[': return ParseContainer(depth, false);
            case '"': return ParseString(NewNode(Type::String));
            case 't': return ParseLiteral("true", Type::Boolean, true);
            case 'f': return ParseLiteral("false", Type::Boolean, false);
            case 'n': return ParseLiteral("null", Type::Null, false);
            default: return ParseNumber();
            }
        }

        bool ParseLiteral(char const* literal, Type type, bool value)
        {
            size_t length = std::strlen(literal);
            if (static_cast<size_t>(m_end - m_cursor) < length || std::memcmp(m_cursor, literal, length) != 0) return false;
            m_cursor += length;
            uint32_t node = NewNode(type);
            m_document.m_nodes[node].boolean = value;
            return true;
        }

        bool ParseNumber()
        {
            // RFC 8259's number grammar is scanned first and only that span is
            // converted: from_chars alone also takes `01`, `1.`, `-.5`, `inf`
            // and `nan`. A magnitude outside double's range is refused
            // (result_out_of_range), a limit RFC 8259 section 6 allows.
            char const* start = m_cursor;
            auto digits = [this] {
                char const* first = m_cursor;
                while (m_cursor < m_end && *m_cursor >= '0' && *m_cursor <= '9') ++m_cursor;
                return m_cursor != first;
            };
            if (*m_cursor == '-') ++m_cursor;
            if (m_cursor < m_end && *m_cursor == '0') ++m_cursor;
            else if (!digits()) return false;
            if (m_cursor < m_end && *m_cursor == '.')
            {
                ++m_cursor;
                if (!digits()) return false;
            }
            if (m_cursor < m_end && (*m_cursor == 'e' || *m_cursor == 'E'))
            {
                ++m_cursor;
                if (m_cursor < m_end && (*m_cursor == '+' || *m_cursor == '-')) ++m_cursor;
                if (!digits()) return false;
            }
            double value = 0;
            auto [next, error] = std::from_chars(start, m_cursor, value);
            if (error != std::errc() || next != m_cursor || !std::isfinite(value)) return false;
            uint32_t node = NewNode(Type::Number);
            m_document.m_nodes[node].number = value;
            return true;
        }

        bool ParseString(uint32_t node)
        {
            ++m_cursor;
            char const* start = m_cursor;
            bool escaped = false;
            while (m_cursor < m_end && *m_cursor != '"')
            {
                auto character = static_cast<unsigned char>(*m_cursor);
                if (character < 0x20) return false;
                if (character == '\\')
                {
                    escaped = true;
                    if (++m_cursor >= m_end) return false;
                    if (*m_cursor == 'u')
                    {
                        if (m_end - m_cursor < 5) return false;
                        for (int digit = 1; digit <= 4; ++digit)
                        {
                            if (Hex(m_cursor[digit]) < 0) return false;
                        }
                        m_cursor += 4;
                    }
                    else if (!std::strchr("\"\\/bfnrt", *m_cursor))
                    {
                        return false;
                    }
                }
                ++m_cursor;
            }
            if (m_cursor >= m_end) return false;
            auto& entry = m_document.m_nodes[node];
            entry.escaped = escaped;
            entry.offset = static_cast<uint32_t>(start - m_document.m_text.data());
            entry.length = static_cast<uint32_t>(m_cursor - start);
            ++m_cursor;
            return true;
        }

        bool ParseContainer(int depth, bool object)
        {
            uint32_t node = NewNode(object ? Type::Object : Type::Array);
            char close = object ? '}' : ']';
            ++m_cursor;
            auto& pending = m_document.m_pending;
            size_t mark = pending.size();
            SkipSpace();
            if (m_cursor < m_end && *m_cursor == close)
            {
                ++m_cursor;
            }
            else
            {
                while (true)
                {
                    SkipSpace();
                    if (object)
                    {
                        if (m_cursor >= m_end || *m_cursor != '"') return false;
                        uint32_t key = NewNode(Type::String);
                        if (!ParseString(key)) return false;
                        pending.push_back(key);
                        SkipSpace();
                        if (m_cursor >= m_end || *m_cursor != ':') return false;
                        ++m_cursor;
                        SkipSpace();
                    }
                    pending.push_back(static_cast<uint32_t>(m_document.m_nodes.size()));
                    if (!ParseValue(depth + 1)) return false;
                    SkipSpace();
                    if (m_cursor >= m_end) return false;
                    if (*m_cursor == ',') { ++m_cursor; continue; }
                    if (*m_cursor == close) { ++m_cursor; break; }
                    return false;
                }
            }
            auto& children = m_document.m_children;
            auto& entry = m_document.m_nodes[node];
            entry.offset = static_cast<uint32_t>(children.size());
            entry.length = static_cast<uint32_t>(pending.size() - mark);
            if (object) entry.length /= 2;
            children.insert(children.end(), pending.begin() + static_cast<ptrdiff_t>(mark), pending.end());
            pending.resize(mark);
            return true;
        }

        Document& m_document;
        char const* m_cursor;
        char const* m_end;
    };

    std::shared_ptr<Document const> Document::Parse(std::string text)
    {
        std::string spare;
        return Parse(std::move(text), nullptr, spare);
    }

    std::shared_ptr<Document const> Document::Parse(
        std::string text, std::shared_ptr<Document const> previous, std::string& spare)
    {
        std::shared_ptr<Document> document;
        // The caller's reference is the only one, so no Value of it is read again.
        if (previous && previous.use_count() == 1)
        {
            document = std::const_pointer_cast<Document>(std::move(previous));
            spare = std::move(document->m_text);
            spare.clear();
            document->m_nodes.clear();
            document->m_children.clear();
            document->m_pending.clear();
        }
        else document = std::make_shared<Document>();
        document->m_text = std::move(text);
        // Bridge payloads hold roughly one value per 12 bytes.
        document->m_nodes.reserve(document->m_text.size() / 12 + 16);
        document->m_children.reserve(document->m_text.size() / 12 + 16);
        Parser parser(*document);
        if (!parser.Run()) return nullptr;
        return document;
    }

    Type Value::Kind() const noexcept
    {
        return m_document ? m_document->m_nodes[m_node].type : Type::Null;
    }

    Value Value::operator[](std::string_view key) const noexcept
    {
        if (!IsObject()) return {};
        auto const& node = m_document->m_nodes[m_node];
        auto const& text = m_document->m_text;
        for (uint32_t member = 0; member < node.length; ++member)
        {
            uint32_t keyIndex = m_document->m_children[node.offset + member * 2];
            auto const& keyNode = m_document->m_nodes[keyIndex];
            bool same = keyNode.escaped
                ? Value(m_document, keyIndex).Equals(key)
                : keyNode.length == key.size() &&
                    std::memcmp(text.data() + keyNode.offset, key.data(), key.size()) == 0;
            if (same) return Value(m_document, m_document->m_children[node.offset + member * 2 + 1]);
        }
        return {};
    }

    double Value::Number(double fallback) const noexcept
    {
        return IsNumber() ? m_document->m_nodes[m_node].number : fallback;
    }

    bool Value::Boolean(bool fallback) const noexcept
    {
        return IsBoolean() ? m_document->m_nodes[m_node].boolean : fallback;
    }

    std::wstring Value::String(std::wstring_view fallback) const
    {
        if (!IsString()) return std::wstring(fallback);
        auto const& node = m_document->m_nodes[m_node];
        char const* text = m_document->m_text.data() + node.offset;
        std::wstring result;
        if (!node.escaped)
        {
            AppendUtf8(result, text, node.length);
            return result;
        }
        result.reserve(node.length);
        size_t run = 0;
        for (size_t index = 0; index < node.length; ++index)
        {
            if (text[index] != '\\') continue;
            AppendUtf8(result, text + run, index - run);
            char escape = text[++index];
            switch (escape)
            {
            case 'b': result.push_back(L'\b'); break;
            case 'f': result.push_back(L'\f'); break;
            case 'n': result.push_back(L'\n'); break;
            case 'r': result.push_back(L'\r'); break;
            case 't': result.push_back(L'\t'); break;
            case 'u':
            {
                // UTF-16 code units, so surrogate pairs need no recombination.
                unsigned unit = 0;
                for (int digit = 1; digit <= 4; ++digit) unit = unit * 16 + static_cast<unsigned>(Hex(text[index + digit]));
                result.push_back(static_cast<wchar_t>(unit));
                index += 4;
                break;
            }
            default: result.push_back(static_cast<wchar_t>(escape)); break;
            }
            run = index + 1;
        }
        AppendUtf8(result, text + run, node.length - run);
        return result;
    }

    bool Value::Equals(std::string_view ascii) const noexcept
    {
        if (!IsString()) return false;
        auto const& node = m_document->m_nodes[m_node];
        if (!node.escaped)
        {
            return node.length == ascii.size() &&
                std::memcmp(m_document->m_text.data() + node.offset, ascii.data(), ascii.size()) == 0;
        }
        try
        {
            auto decoded = String();
            if (decoded.size() != ascii.size()) return false;
            for (size_t index = 0; index < ascii.size(); ++index)
            {
                if (decoded[index] != static_cast<wchar_t>(static_cast<unsigned char>(ascii[index]))) return false;
            }
            return true;
        }
        catch (...)
        {
            return false;
        }
    }

    uint32_t Value::Size() const noexcept
    {
        return IsArray() || IsObject() ? m_document->m_nodes[m_node].length : 0;
    }

    Value Value::At(uint32_t index) const noexcept
    {
        if (!IsArray() || index >= m_document->m_nodes[m_node].length) return {};
        return Value(m_document, m_document->m_children[m_document->m_nodes[m_node].offset + index]);
    }

    Value Value::KeyAt(uint32_t index) const noexcept
    {
        if (!IsObject() || index >= m_document->m_nodes[m_node].length) return {};
        return Value(m_document, m_document->m_children[m_document->m_nodes[m_node].offset + index * 2]);
    }

    Value Value::ValueAt(uint32_t index) const noexcept
    {
        if (!IsObject() || index >= m_document->m_nodes[m_node].length) return {};
        return Value(m_document, m_document->m_children[m_document->m_nodes[m_node].offset + index * 2 + 1]);
    }
}
