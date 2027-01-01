#pragma once

// LibRaw flip bits describe the stored pixels. A JPEG with its own
// orientation uses that tag instead of this camera fallback.
static inline int slug_raw_orientation(int flip) {
    static const unsigned char exif[] = {1, 2, 4, 3, 5, 8, 6, 7};
    return (unsigned)flip < sizeof(exif) ? exif[flip] : 0;
}
