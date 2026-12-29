int slug_release_build(void);
const char *slug_release_version(void);
int slug_access_lock(int fd, int exclusive);
#include <stdint.h>
int slug_volume_id(int fd, uint8_t uuid[16], uint64_t *tree);
#ifdef __linux__
int slug_launch_podman(char **args);
int slug_request_access_acl(int source, int stage);
#endif
