#pragma once
#include <stdint.h>
#include <stddef.h>
#include <sys/stat.h>
int slug_relocate(int from, const char *name, int to, const char *target);
int slug_exchange(int dir, const char *stage, const char *target, int exists);
int slug_copy_attributes(int file, int original);
int slug_can_replace(int original);
#ifdef __linux__
int slug_hif_preview(int fd, int64_t length, const void *prefix, size_t prefix_length,
                     int size, int quality, void **bytes, size_t *count);
int slug_use_host_acl(int original);
int slug_open_unnamed(int dir);
int slug_link_unnamed(int dir, int file, const char *name);
#endif
#define SLUG_ACL_ERROR (-2)
int slug_attributes(int file, int original, int preserve_time);
int slug_supported_volume(int dir);
int slug_digest(const void *data, size_t length, uint8_t out[32]);
int slug_preview(const void *data, size_t length, int raw, int orientation, int size, int quality, void **bytes, size_t *count);
void slug_free(void *buffer);
