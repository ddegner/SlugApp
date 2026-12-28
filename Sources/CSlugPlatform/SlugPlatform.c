#define _GNU_SOURCE
#include "SlugPlatform.h"
#include <sys/file.h>
#include <sys/xattr.h>
#include <unistd.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <fcntl.h>
#include <errno.h>
#ifdef __APPLE__
#include <sys/mount.h>
#include <sys/attr.h>
#include <copyfile.h>
#include <CommonCrypto/CommonDigest.h>
#else
#include <sys/vfs.h>
#include <linux/magic.h>
#include <openssl/evp.h>
#include <vips/vips.h>
#include <libraw/libraw.h>
#endif

int slug_lock(int fd) { return flock(fd, LOCK_EX | LOCK_NB); }

int slug_digest(const void *data, size_t length, uint8_t out[32]) {
#ifdef __APPLE__
    return length <= UINT32_MAX && CC_SHA256(data, (CC_LONG)length, out) != NULL;
#else
    return EVP_Digest(data, length, out, NULL, EVP_sha256(), NULL);
#endif
}

int slug_supported_volume(int dir) {
    struct statfs s;
    if (fstatfs(dir, &s)) return 0;
#ifdef __APPLE__
    return !strcmp(s.f_fstypename, "apfs") && !(s.f_flags & MNT_RDONLY);
#else
    return s.f_type == BTRFS_SUPER_MAGIC || s.f_type == EXT4_SUPER_MAGIC;
#endif
}

// Trash and Put Back both require an empty destination.
int slug_relocate(int from, const char *name, int to, const char *target) {
#ifdef __APPLE__
    return renameatx_np(from, name, to, target, RENAME_EXCL);
#else
    return renameat2(from, name, to, target, RENAME_NOREPLACE);
#endif
}

// A swap keeps the displaced inode available until readback succeeds.
int slug_exchange(int dir, const char *stage, const char *target, int exists) {
#ifdef __APPLE__
    return renameatx_np(dir, stage, dir, target, exists ? RENAME_SWAP : RENAME_EXCL);
#else
    return renameat2(dir, stage, dir, target, exists ? RENAME_EXCHANGE : RENAME_NOREPLACE);
#endif
}

static int attributes(int fd, int original, int preserve_time, int copying) {
    struct stat st;
    if (fstat(original, &st) || (st.st_mode & (S_ISUID | S_ISGID))) return -1;
    if (!copying && (st.st_uid != geteuid() || !(st.st_mode & S_IWUSR))) return -1;
    if (st.st_uid == geteuid()) {
        if (fchown(fd, st.st_uid, st.st_gid) || fchmod(fd, st.st_mode & 0777)) return -1;
    } else {
        // Never grant other users access to a private copy of someone else's file.
        if (fchmod(fd, 0600)) return -1;
    }
#ifdef __APPLE__
    copyfile_flags_t flags = COPYFILE_XATTR;
    if (st.st_uid == geteuid()) flags |= COPYFILE_ACL;
    if (fcopyfile(original, fd, NULL, flags)) return -1;
    if (!preserve_time) return 0;
    struct attrlist attrs = { .bitmapcount = ATTR_BIT_MAP_COUNT, .commonattr = ATTR_CMN_CRTIME };
    if (fsetattrlist(fd, &attrs, &st.st_birthtimespec, sizeof(st.st_birthtimespec), 0)) return -1;
    struct timespec times[2] = {st.st_atimespec, st.st_mtimespec};
#else
    char names[65536];
    ssize_t n = flistxattr(original, names, sizeof names);
    if (n < 0) return -1;
    for (char *key=names; key<names+n; key+=strlen(key)+1) {
        if (st.st_uid != geteuid() && strncmp(key, "user.", 5)) continue;
        unsigned char value[65536];
        ssize_t len = fgetxattr(original, key, value, sizeof value);
        if (len < 0 || fsetxattr(fd, key, value, (size_t)len, 0)) return -1;
    }
    if (!preserve_time) return 0;
    struct timespec times[2] = {st.st_atim, st.st_mtim};
#endif
    return futimens(fd, times);
}

int slug_attributes(int fd, int original, int preserve_time) {
    return attributes(fd, original, preserve_time, 0);
}

int slug_copy_attributes(int fd, int original) {
    return attributes(fd, original, 1, 1);
}

#ifdef __APPLE__
int slug_preview(const void *data, size_t length, int raw, int size, void **bytes, size_t *count) {return -1;}
void slug_free(void *buffer) { free(buffer); }
#else
// Keep the camera rendering when it has enough detail. Camera thumbnails
// often omit the orientation recorded in the RAW container.
static int save_preview(VipsImage *image, int flip, int size, void **bytes, size_t *count) {
    VipsImage *rotated = NULL;
    VipsAngle angle = flip == 6 ? VIPS_ANGLE_D90 : flip == 3 ? VIPS_ANGLE_D180 :
                      flip == 5 ? VIPS_ANGLE_D270 : VIPS_ANGLE_D0;
    if (angle != VIPS_ANGLE_D0) {
        // A rotated output needs random access to a sequential JPEG decoder.
        VipsImage *ready = vips_image_copy_memory(image);
        if (!ready) return -1;
        int failed = vips_rot(ready, &rotated, angle, NULL);
        g_object_unref(ready);
        if (failed) return -1;
    }
    void *encoded = NULL;
    size_t length = 0;
    int failed = vips_jpegsave_buffer(rotated ? rotated : image, &encoded, &length,
                                      "Q", size <= 512 ? 78 : 88, "strip", TRUE, NULL);
    if (rotated) g_object_unref(rotated);
    if (failed || !length || length > (8 << 20)) {
        g_free(encoded);
        return -1;
    }
    *bytes = encoded;
    *count = length;
    return 0;
}

// Only decode in-memory raster formats. Never pass an archive filename to a loader.
static int raster_preview(const void *data, size_t length, int embedded, int flip,
                          int size, void **bytes, size_t *count) {
    const char *loader = vips_foreign_find_load_buffer(data, length);
    if (!loader) return -1;
    if (embedded) {
        // Some decoders return pixels even for a truncated JPEG. Allow
        // padding after the end marker but never accept a partial scan.
        if (strcmp(loader, "VipsForeignLoadJpegBuffer") || !memmem(data, length, "\xff\xd9", 2)) return -1;
    } else if (strcmp(loader, "VipsForeignLoadJpegBuffer") && strcmp(loader, "VipsForeignLoadHeifBuffer") &&
               strcmp(loader, "VipsForeignLoadTiffBuffer") && strcmp(loader, "VipsForeignLoadPngBuffer") &&
               strcmp(loader, "VipsForeignLoadWebpBuffer")) return -1;
    VipsImage *thumb = NULL;
    if (vips_thumbnail_buffer((void *)data, length, &thumb, size, "height", size,
        "size", VIPS_SIZE_DOWN, "export-profile", "srgb", "no-rotate", flip > 0,
        "fail-on", embedded ? VIPS_FAIL_ON_ERROR : VIPS_FAIL_ON_NONE, NULL)) return -1;
    int minimum = size < 1024 ? size : 1024;
    int result = -1;
    if (!embedded || thumb->Xsize >= minimum || thumb->Ysize >= minimum)
        result = save_preview(thumb, flip, size, bytes, count);
    g_object_unref(thumb);
    return result;
}

static int develop_preview(libraw_data_t *camera, int size, void **bytes, size_t *count) {
    // Bound both the sensor plane and working image before allocating either.
    // LibRaw's buffer limit by itself does not cover postprocessing.
    const libraw_image_sizes_t *s = &camera->sizes;
    const uint64_t max_pixels = 110000000;
    if (!s->raw_width || !s->raw_height || !s->width || !s->height ||
        (uint64_t)s->raw_width * s->raw_height > max_pixels ||
        (uint64_t)s->width * s->height > max_pixels) return -1;
    camera->params.half_size = 1;
    camera->params.use_camera_wb = 1;
    camera->params.output_color = 1; // sRGB
    camera->params.output_bps = 8;
    if (libraw_unpack(camera) || libraw_dcraw_process(camera)) return -1;

    int error = 0, result = -1;
    // LibRaw applies the camera orientation when producing this bitmap.
    libraw_processed_image_t *rgb = libraw_dcraw_make_mem_image(camera, &error);
    if (!rgb) return -1;
    if (!error && rgb->type == LIBRAW_IMAGE_BITMAP && rgb->colors == 3 && rgb->bits == 8 &&
        rgb->data_size == (uint64_t)rgb->width * rgb->height * 3) {
        VipsImage *pixels = vips_image_new_from_memory(rgb->data, rgb->data_size, rgb->width, rgb->height,
                                                      3, VIPS_FORMAT_UCHAR);
        VipsImage *thumb = NULL;
        if (pixels && !vips_thumbnail_image(pixels, &thumb, size, "height", size, "size", VIPS_SIZE_DOWN, NULL)) {
            result = save_preview(thumb, 0, size, bytes, count);
            g_object_unref(thumb);
        }
        if (pixels) g_object_unref(pixels);
    }
    libraw_dcraw_clear_mem(rgb);
    return result;
}

int slug_preview(const void *data, size_t length, int raw, int size, void **bytes, size_t *count) {
    static int initialized;
    if (!initialized) {
        if (VIPS_INIT("slug-server")) return -1;
        vips_cache_set_max(0);
        vips_concurrency_set(2);
        initialized = 1;
    }
    int result = -1;
    if (!raw) {
        result = raster_preview(data, length, 0, 0, size, bytes, count);
    } else {
        libraw_data_t *camera = libraw_init(0);
        if (!camera) return -1;
        camera->rawparams.max_raw_memory_mb = 512;
        if (!libraw_open_buffer(camera, (void *)data, length)) {
            if (!libraw_unpack_thumb(camera) && camera->thumbnail.tformat == LIBRAW_THUMBNAIL_JPEG) {
                result = raster_preview(camera->thumbnail.thumb, camera->thumbnail.tlength, 1,
                                        camera->sizes.flip, size, bytes, count);
            }
            if (result) {
                vips_error_clear();
                result = develop_preview(camera, size, bytes, count);
            }
        }
        libraw_close(camera);
    }
    vips_error_clear();
    return result;
}
void slug_free(void *buffer) { g_free(buffer); }
#endif
