#ifndef FrameAdobeXMP_h
#define FrameAdobeXMP_h

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    uint8_t *bytes;
    size_t length;
} FRAdobeXMPBuffer;

void fr_adobe_iptc_digest(const uint8_t *bytes, uint32_t length, uint8_t output[16]);
int fr_adobe_xmp_merge(const uint8_t *standard, size_t standard_length,
                      const uint8_t *extended, size_t extended_length,
                      FRAdobeXMPBuffer *merged);
int fr_adobe_xmp_package(const uint8_t *packet, size_t length,
                        FRAdobeXMPBuffer *standard, FRAdobeXMPBuffer *extended,
                        FRAdobeXMPBuffer *digest);
int fr_adobe_xmp_compact(const uint8_t *packet, size_t length, FRAdobeXMPBuffer *compact);
void fr_adobe_xmp_release(FRAdobeXMPBuffer *buffer);

#ifdef __cplusplus
}
#endif
#endif
