#include "SnapshotJSON.h"
#include <QJsonDocument>
#include <QJsonObject>
#include <charconv>

QVariantMap decodeSnapshotJSON(const QByteArray &json) {
    // Copied only from the first wide integer on: a message without
    // one is parsed in place.
    QByteArray normalized;
    bool quoted = false;
    for (qsizetype i = 0; i < json.size();) {
        const auto start = i;
        if (json[i] == '"') {
            ++i;
            while (i < json.size()) {
                const auto ch = json[i++];
                if (ch == '\\' && i < json.size()) ++i;
                else if (ch == '"') break;
            }
        } else if (json[i] == '-' || (json[i] >= '0' && json[i] <= '9')) {
            while (i < json.size() && json[i] != ',' && json[i] != ']' && json[i] != '}'
                   && json[i] != ' ' && json[i] != '\n' && json[i] != '\r' && json[i] != '\t') ++i;
            qulonglong value = 0;
            const auto parsed = std::from_chars(json.constData() + start, json.constData() + i, value);
            if (json[start] != '0' && parsed.ec == std::errc() && parsed.ptr == json.constData() + i
                && value > 9007199254740991ULL) {
                if (!quoted) {
                    quoted = true;
                    normalized.reserve(json.size() + 2);
                    normalized.append(json.constData(), start);
                }
                normalized += '"';
                normalized.append(json.constData() + start, i - start);
                normalized += '"';
                continue;
            }
        } else {
            ++i;
        }
        if (quoted) normalized.append(json.constData() + start, i - start);
    }
    // Quoting must not repair malformed JSON (for example a wide unquoted key).
    // Only the uncommon wide-integer case needs this additional validation.
    if (quoted && !QJsonDocument::fromJson(json).isObject()) return {};
    const auto document = QJsonDocument::fromJson(quoted ? normalized : json);
    return document.isObject() ? document.object().toVariantMap() : QVariantMap{};
}
