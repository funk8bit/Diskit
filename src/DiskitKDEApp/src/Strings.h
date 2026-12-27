#pragma once
#include <QObject>
#include <QTranslator>
#include <QVariantMap>
#include <QLocale>
#include <QStringList>

class Strings final : public QObject {
    Q_OBJECT
public:
    explicit Strings(QObject *parent = nullptr, const QLocale &locale = QLocale(),
                     const QString &translationPath = QStringLiteral(":/diskit/translations"));
    Q_INVOKABLE QString text(const QString &key, int count = -1) const;
    Q_INVOKABLE QString actionText(const QString &key, bool mnemonic = true) const;
    Q_INVOKABLE QString message(const QVariantMap &value) const;
    Q_INVOKABLE QString elapsed(const QVariant &milliseconds) const;
    Q_INVOKABLE QString filesystemError(int code) const;
    Q_INVOKABLE QString retainedDetails(const QVariantMap &details, const QString &metric) const;
    Q_INVOKABLE QString bytes(const QVariant &input) const;
    Q_INVOKABLE QString format(const QString &key, const QVariantList &arguments) const;
    Q_INVOKABLE QString sumCounts(const QVariant &left, const QVariant &right) const;
    // The non-empty parts as one list, each joined by the catalog's list.join.
    Q_INVOKABLE QString join(const QStringList &parts) const;
private:
    QTranslator m_english;
    QTranslator m_locale;
    QLocale m_numberLocale;
};
