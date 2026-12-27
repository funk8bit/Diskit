// Swift's Foundation brings 32 MB of ICU data for dates, number formats,
// language-aware sorting and the like, none of which the bridge uses
// (linux-swift-bridge.cmake refuses a bridge that does). This empty ICU data
// file takes its place: the linker then leaves the real one out. Hidden, so
// that a system ICU of the same version never finds this one.
#include <cstdint>

struct EmptyICUData {
    std::uint16_t headerSize;
    std::uint8_t magic[2];
    std::uint16_t infoSize, reserved;
    std::uint8_t bigEndian, charset, charSize, reserved2;
    char format[4];
    std::uint8_t formatVersion[4], dataVersion[4];
    std::uint32_t padding[2];
    std::uint32_t entries;
};

extern "C" {
extern const EmptyICUData DISKIT_ICU_DATA __attribute__((visibility("hidden"), aligned(16)));
const EmptyICUData DISKIT_ICU_DATA = {
    32, {0xda, 0x27}, 20, 0, 0, 0, 2, 0, {'C', 'm', 'n', 'D'}, {1, 0, 0, 0}, {0, 0, 0, 0}, {0, 0}, 0};
}
