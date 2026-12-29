#include "SlugBuild.h"
#include <sys/file.h>

int slug_release_build(void) { return SLUG_RELEASE_BUILD; }

#define SLUG_STRING_LITERAL(value) #value
#define SLUG_STRING(value) SLUG_STRING_LITERAL(value)
const char *slug_release_version(void) { return SLUG_STRING(SLUG_RELEASE_VERSION); }

int slug_access_lock(int fd, int exclusive) {
    return flock(fd, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB);
}
