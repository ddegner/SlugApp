#pragma once
#include <vips/vips.h>
VipsImage *slug_sony_hif(int fd, int64_t length, int size, const void *prefix, size_t prefix_length);
