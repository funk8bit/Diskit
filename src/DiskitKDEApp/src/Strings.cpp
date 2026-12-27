#include "Strings.h"
#include <QCoreApplication>
#include <QLocale>
#include <QRegularExpression>
#include <algorithm>
#include <cstring>

QString Strings::filesystemError(int code) const {
    return format(QStringLiteral("issues.filesystem-error"),
                  {QString::number(code), QString::fromLocal8Bit(std::strerror(code))});
}

Strings::Strings(QObject *parent, const QLocale &locale, const QString &translationPath)
    : QObject(parent), m_numberLocale(locale) {
    if (!m_english.load(QStringLiteral(":/diskit/translations/diskit_en.qm")))
        qFatal("Missing embedded English catalog");
    if (m_locale.load(locale, QStringLiteral("diskit"), QStringLiteral("_"), translationPath))
        QCoreApplication::installTranslator(&m_locale);
}

QString Strings::text(const QString &key, int count) const {
    const auto translate = [&](const char *encoded) {
        auto result = m_locale.translate("Diskit", encoded, nullptr, count);
        if (result.isEmpty()) result = m_english.translate("Diskit", encoded, nullptr, count);
        return result.isEmpty() ? key : result;
    };
    // Catalog keys are short ASCII (45 characters at most): copy them to the
    // stack rather than into a new UTF-8 array per lookup.
    constexpr qsizetype capacity = 128;
    if (key.size() < capacity
        && std::all_of(key.cbegin(), key.cend(), [](QChar c) { return c.unicode() < 0x80; })) {
        char ascii[capacity];
        *std::transform(key.cbegin(), key.cend(), ascii, [](QChar c) { return char(c.unicode()); }) = '\0';
        return translate(ascii);
    }
    return translate(key.toUtf8().constData());
}

QString Strings::actionText(const QString &key, bool mnemonic) const {
    const auto source = text(key);
    QString result;
    for (qsizetype i = 0; i < source.size(); ++i) {
        const auto character = source[i];
        if (character == QLatin1Char('_') && i + 1 < source.size()) {
            if (source[i + 1] == QLatin1Char('_')) {
                result += QLatin1Char('_');
                ++i;
            } else if (mnemonic) {
                result += QLatin1Char('&');
            }
        } else {
            // Literal ampersands must not become native Qt mnemonics.
            if (mnemonic && character == QLatin1Char('&')) result += character;
            result += character;
        }
    }
    return result;
}

QString Strings::message(const QVariantMap &value) const {
    auto arguments = value.value(QStringLiteral("arguments")).toMap();
    const auto nested = value.value(QStringLiteral("messages")).toMap();
    for (auto it = nested.cbegin(); it != nested.cend(); ++it)
        arguments.insert(it.key(), message(it.value().toMap()));
    int pluralCount = -1;
    if (value.contains(QStringLiteral("count"))) {
        const auto count = value.value(QStringLiteral("count")).toULongLong();
        // Qt accepts only int. The supported catalog rules distinguish small
        // counts and then repeat modulo 100; preserve that class, not magnitude.
        pluralCount = count <= INT_MAX ? int(count) : int(100 + count % 100);
    }
    auto pattern = text(value.value(QStringLiteral("key")).toString(), pluralCount);
    if (value.contains(QStringLiteral("count"))) {
        static const QRegularExpression countToken(QStringLiteral("%(?:1\\$)?llu"));
        pattern.replace(countToken, value.value(QStringLiteral("count")).toString());
    }
    // Single-pass substitution: filenames containing braces remain literal.
    static const QRegularExpression tokens(QStringLiteral("\\{([a-z][a-zA-Z0-9]*)\\}"));
    auto matches = tokens.globalMatch(pattern);
    // Appended from views of the pattern and the match, not per-token copies.
    QString result;
    if (matches.hasNext()) result.reserve(pattern.size());
    qsizetype offset = 0;
    while (matches.hasNext()) {
        const auto match = matches.next();
        result += QStringView(pattern).sliced(offset, match.capturedStart() - offset);
        // The argument the token names, found by a scan of the few arguments
        // without a key copy, else the token as written.
        const auto name = match.capturedView(1);
        auto argument = arguments.cbegin();
        while (argument != arguments.cend() && QStringView(argument.key()) != name) ++argument;
        if (argument == arguments.cend()) result += match.capturedView();
        // A value of user text, {name} (a file, folder or volume name),
        // {path}, {root} (a volume's root path) or {type} (a file type, an
        // extension), between first-strong isolates, so right-to-left
        // text in it stays one run beside the text around it.
        else if (const auto value = argument.value().toString();
                 (name == u"name" || name == u"path" || name == u"root" || name == u"type") && !value.isEmpty())
            result += QChar(0x2068) + value + QChar(0x2069);
        else result += value;
        offset = match.capturedEnd();
    }
    if (!offset) return pattern; // No token: the pattern itself, shared.
    result += QStringView(pattern).sliced(offset);
    return result;
}

QString Strings::bytes(const QVariant &input) const {
    // QML converts a decimal string to double when binding an integer parameter.
    // Keep its QVariant representation until native UInt64 parsing instead.
    const auto value = input.toULongLong();
    if (value > qulonglong(INT64_MAX))
        return format(QStringLiteral("size.bytes"), {m_numberLocale.toString(value)});
    return m_numberLocale.formattedDataSize(static_cast<qint64>(value), 1);
}

QString Strings::sumCounts(const QVariant &left, const QVariant &right) const {
    // Presentation-only decimal addition avoids JS precision loss and permits
    // a displayed sum beyond UInt64 without wrapping either input.
    const auto a = QString::number(left.toULongLong());
    const auto b = QString::number(right.toULongLong());
    QString result;
    int carry = 0;
    for (qsizetype i = a.size() - 1, j = b.size() - 1; i >= 0 || j >= 0 || carry; --i, --j) {
        const auto sum = carry + (i >= 0 ? a[i].digitValue() : 0) + (j >= 0 ? b[j].digitValue() : 0);
        result.prepend(QChar('0' + sum % 10));
        carry = sum / 10;
    }
    return result;
}

QString Strings::format(const QString &key, const QVariantList &arguments) const {
    // Catalog printf placeholders are data, never a native printf format string.
    // Match once so percent signs in filenames cannot become placeholders.
    const auto pattern = text(key);
    static const QRegularExpression tokens(QStringLiteral("%%|%(?:(\\d+)\\$)?(?:llu|s|\\.1f)"));
    auto matches = tokens.globalMatch(pattern);
    // Appended from views of the pattern and the match, not per-token copies,
    // as message().
    QString result;
    if (matches.hasNext()) result.reserve(pattern.size());
    qsizetype offset = 0;
    int next = 0;
    while (matches.hasNext()) {
        const auto match = matches.next();
        result += QStringView(pattern).sliced(offset, match.capturedStart() - offset);
        const auto token = match.capturedView();
        if (token == u"%%") result += QLatin1Char('%');
        else {
            const auto position = match.capturedView(1);
            const int index = position.isEmpty() ? next++ : position.toInt() - 1;
            if (index < 0 || index >= arguments.size()) result += token;
            else if (token.endsWith(u".1f"))
                result += m_numberLocale.toString(arguments[index].toDouble(), 'f', 1);
            else result += arguments[index].toString();
        }
        offset = match.capturedEnd();
    }
    if (!offset) return pattern; // No token: the pattern itself, shared.
    result += QStringView(pattern).sliced(offset);
    return result;
}

QString Strings::elapsed(const QVariant &milliseconds) const {
    const auto seconds = milliseconds.toULongLong() / 1000;
    const auto twoDigits = [this](qulonglong value) {
        return m_numberLocale.toString(value).rightJustified(2, m_numberLocale.zeroDigit().at(0));
    };
    return format(QStringLiteral("status.elapsed"), {message({{"key", QStringLiteral("status.elapsed-clock")},
        {"arguments", QVariantMap{{"hours", m_numberLocale.toString(seconds / 3600)},
            {"minutes", twoDigits((seconds / 60) % 60)}, {"seconds", twoDigits(seconds % 60)}}}})});
}

QString Strings::join(const QStringList &parts) const {
    QString result;
    for (const auto &part : parts) {
        if (part.isEmpty()) continue;
        result = result.isEmpty() ? part : message({{"key", QStringLiteral("list.join")},
            {"arguments", QVariantMap{{"first", result}, {"second", part}}}});
    }
    return result;
}

QString Strings::retainedDetails(const QVariantMap &details, const QString &metric) const {
    if (!details.contains("path")) return {};
    const auto row = details.value("item").toMap();
    const auto metricName = text(metric == "allocated" ? "metric.allocated" : "metric.reported");
    const auto line = [this](const QString &key, const QVariantMap &arguments) {
        return message({{"key", key}, {"arguments", arguments}});
    };
    // Name, kind and size, then the full path, as every hover callout (D14).
    const auto kind = row.value("kind").toString();
    const auto kindName = text(QStringLiteral("item.kind.%1").arg(
        QStringList{"file", "directory", "package", "link"}.contains(kind) ? kind : QStringLiteral("other")));
    QString result = row.value("name").toString() + '\n'
        + line("list.join-bullet", {{"first", kindName}, {"second",
            line("workspace.detail-size", {{"metric", metricName}, {"size", bytes(row.value("aggregateBytes"))}})}})
        + '\n' + details.value("path").toString();
    if (row.value("completeness").toString() != "complete") result += '\n' + text("tree.incomplete");
    if (metric == "reported") result += '\n' + text("metric.reported.help");
    return result;
}
