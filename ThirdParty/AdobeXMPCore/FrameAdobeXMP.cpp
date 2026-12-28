#include "FrameAdobeXMP.h"
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <new>
#include <stdexcept>
#include <string>

#define TXMP_STRING_TYPE std::string
#include "public/include/XMP.hpp"
#include "public/include/XMP.incl_cpp"

namespace {
constexpr size_t packetLimit = 16 * 1024 * 1024;
std::mutex sdkMutex;

void parse(SXMPMeta &meta, const uint8_t *bytes, size_t length) {
    if (!bytes || length == 0 || length > packetLimit) {
        throw std::invalid_argument("Invalid XMP packet extent");
    }
    meta.ParseFromBuffer(reinterpret_cast<const char *>(bytes), static_cast<XMP_StringLen>(length));
}

void copy(const std::string &value, FRAdobeXMPBuffer &output) {
    if (value.empty()) return;
    if (value.size() > packetLimit) throw std::length_error("XMP packet exceeds limit");
    auto *bytes = static_cast<uint8_t *>(std::malloc(value.size()));
    if (!bytes) throw std::bad_alloc();
    std::memcpy(bytes, value.data(), value.size());
    output = {bytes, value.size()};
}

bool sdkReady() {
    static const bool initialized = SXMPMeta::Initialize();
    return initialized;
}
}

int fr_adobe_xmp_merge(const uint8_t *standard, size_t standard_length,
                      const uint8_t *extended, size_t extended_length,
                      FRAdobeXMPBuffer *merged) {
    *merged = {};
    try {
        if (standard_length > packetLimit || extended_length > packetLimit - standard_length) return 1;
        std::lock_guard<std::mutex> lock(sdkMutex);
        if (!sdkReady()) return 1;
        SXMPMeta mainMeta;
        SXMPMeta extendedMeta;
        parse(mainMeta, standard, standard_length);
        parse(extendedMeta, extended, extended_length);
        SXMPUtils::MergeFromJPEG(&mainMeta, extendedMeta);
        std::string packet;
        // Noncompact RDF keeps literal text in elements, including attribute line breaks that
        // Foundation's XML serializer would otherwise round-trip as spaces.
        mainMeta.SerializeToBuffer(&packet, kXMP_OmitAllFormatting | kXMP_OmitPacketWrapper, 0);
        copy(packet, *merged);
        return 0;
    } catch (...) {
        fr_adobe_xmp_release(merged);
        return 1;
    }
}

int fr_adobe_xmp_package(const uint8_t *packet, size_t length,
                        FRAdobeXMPBuffer *standard, FRAdobeXMPBuffer *extended,
                        FRAdobeXMPBuffer *digest) {
    *standard = {};
    *extended = {};
    *digest = {};
    try {
        std::lock_guard<std::mutex> lock(sdkMutex);
        if (!sdkReady()) return 1;
        SXMPMeta meta;
        parse(meta, packet, length);
        meta.DeleteProperty(kXMP_NS_XMP_Note, "HasExtendedXMP");
        std::string standardPacket, extendedPacket, extendedDigest;
        SXMPUtils::PackageForJPEG(meta, &standardPacket, &extendedPacket, &extendedDigest);
        if (standardPacket.size() > packetLimit || extendedPacket.size() > packetLimit - standardPacket.size()) return 1;
        copy(standardPacket, *standard);
        copy(extendedPacket, *extended);
        copy(extendedDigest, *digest);
        return 0;
    } catch (...) {
        fr_adobe_xmp_release(standard);
        fr_adobe_xmp_release(extended);
        fr_adobe_xmp_release(digest);
        return 1;
    }
}

void fr_adobe_xmp_release(FRAdobeXMPBuffer *buffer) {
    std::free(buffer->bytes);
    *buffer = {};
}

int fr_adobe_xmp_compact(const uint8_t *packet, size_t length, FRAdobeXMPBuffer *compact) {
    *compact = {};
    try {
        std::lock_guard<std::mutex> lock(sdkMutex);
        if (!sdkReady()) return 1;
        SXMPMeta meta;
        parse(meta, packet, length);
        std::string encoded;
        meta.SerializeToBuffer(&encoded, kXMP_UseCompactFormat | kXMP_OmitPacketWrapper, 0, "", "", 0);
        copy(encoded, *compact);
        return 0;
    } catch (...) {
        fr_adobe_xmp_release(compact);
        return 1;
    }
}

// Adobe IPTC compatibility. Use the bundled RSA Data Security, Inc. MD5
// Message-Digest Algorithm on platforms without CryptoKit.
#include "third-party/zuid/interfaces/MD5.h"
void fr_adobe_iptc_digest(const uint8_t *bytes, uint32_t length, uint8_t output[16]) {
    MD5_CTX context;
    MD5Init(&context);
    if (length) MD5Update(&context, const_cast<uint8_t *>(bytes), length);
    MD5Final(output, &context);
}
