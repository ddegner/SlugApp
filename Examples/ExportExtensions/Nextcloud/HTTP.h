#include <stddef.h>

typedef struct {
    long status;
    unsigned char *bytes;
    size_t length;
} Reply;

// One fresh HTTPS request. No redirects, automatic login challenges or application retries.
Reply request_once(const char *url, const char *method, const char *headers[],
                   const char *body, int file, long long byteCount, const char *stop);
