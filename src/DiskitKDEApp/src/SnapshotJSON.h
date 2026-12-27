#pragma once
#include <QByteArray>
#include <QVariantMap>

// Preserve unsigned bridge integers beyond JavaScript's exact range as decimal
// strings before Qt's JSON decoder can round them. QML may approximate ratios,
// but labels, native ABI arguments and identifiers retain the exact value.
QVariantMap decodeSnapshotJSON(const QByteArray &json);
