#define _GNU_SOURCE
#include "SlugPlatform.h"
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
#include "SlugBuild.h"
#include <sys/vfs.h>
#include <linux/magic.h>
#include <pthread.h>
#include <acl/libacl.h>
#include <openssl/evp.h>
#include <vips/vips.h>
#include <libraw/libraw.h>
#include "SonyHIF.h"
#endif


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

// Check the actual open file. A directory may allow rename even when the
// photographer did not grant permission to write this particular member.
int slug_can_replace(int original) {
    struct stat st;
    if (fstat(original, &st) || !S_ISREG(st.st_mode) || st.st_nlink != 1 ||
        (st.st_mode & (S_ISUID | S_ISGID))) return 0;
    if (st.st_uid == geteuid()) return (st.st_mode & S_IWUSR) != 0;
#ifdef __linux__
    const char *shared = getenv("SLUG_SHARED_ARCHIVE");
    // A user namespace can report unrelated unmapped owners as "nobody".
    // Never transfer their access to that placeholder on a replacement.
    return shared && !strcmp(shared, "1") && geteuid() != 0 &&
           st.st_uid != 65534 && st.st_gid != 65534 &&
           faccessat(original, "", R_OK | W_OK, AT_EMPTY_PATH | AT_EACCESS) == 0;
#else
    return 0;
#endif
}

#ifdef __linux__
static const char access_acl[] = "system.posix_acl_access";

int slug_use_host_acl(int original) {
    struct stat st;
    const char *enabled = getenv("SLUG_HOST_ACL");
    return enabled && !strcmp(enabled, "1") && !fstat(original, &st) &&
           st.st_uid == geteuid() && fgetxattr(original, access_acl, NULL, 0) > 0;
}

int slug_open_unnamed(int dir) {
    return openat(dir, ".", O_TMPFILE | O_RDWR | O_CLOEXEC, 0600);
}

int slug_link_unnamed(int dir, int fd, const char *name) {
    // Linking via our own descriptor avoids requiring CAP_DAC_READ_SEARCH.
    char path[64];
    snprintf(path, sizeof path, "/proc/self/fd/%d", fd);
    return linkat(AT_FDCWD, path, dir, name, AT_SYMLINK_FOLLOW);
}

// The archive account owns the replacement. Keep the former owner's access
// as a named user. Never widen a masked ACL entry when adding that user.
static int add_entry(acl_t *acl, acl_tag_t tag, const void *id, int bits) {
    acl_entry_t entry;
    acl_permset_t perms;
    if (acl_create_entry(acl, &entry) || acl_set_tag_type(entry, tag) ||
        (id && acl_set_qualifier(entry, id)) || acl_get_permset(entry, &perms) ||
        acl_clear_perms(perms)) return -1;
    for (int bit = 1; bit <= 4; bit <<= 1)
        if ((bits & bit) && acl_add_perm(perms, bit)) return -1;
    return acl_set_permset(entry, perms);
}

static int shared_access(int fd, int original, const struct stat *st) {
    struct stat dest;
    if (fstat(fd, &dest) || dest.st_uid != geteuid() || !S_ISREG(dest.st_mode) ||
        dest.st_nlink != 1) return -1;
    // An ordinary account can keep a group it belongs to. Otherwise retain
    // the original group as a named ACL entry, without granting the new group access.
    int moved = dest.st_gid != st->st_gid && fchown(fd, (uid_t)-1, st->st_gid) < 0;
    if (moved && errno != EPERM) return -1;
    acl_t src = acl_get_fd(original), dst = acl_init(6);
    int result = -1, found;
    if (!src || !dst || add_entry(&dst, ACL_USER_OBJ, NULL, 6) ||
        add_entry(&dst, ACL_USER, &st->st_uid, (st->st_mode >> 6) & 7) ||
        add_entry(&dst, ACL_OTHER, NULL, st->st_mode & 7) ||
        (moved && add_entry(&dst, ACL_GROUP_OBJ, NULL, 0))) goto finish;
    acl_entry_t entry;
    for (int which = ACL_FIRST_ENTRY; (found = acl_get_entry(src, which, &entry)) == 1; which = ACL_NEXT_ENTRY) {
        acl_tag_t tag;
        acl_permset_t perms;
        if (acl_get_tag_type(entry, &tag) || acl_get_permset(entry, &perms)) goto finish;
        if (tag != ACL_USER && tag != ACL_GROUP && tag != ACL_GROUP_OBJ) continue;
        int bits = 0;
        for (int bit = 1; bit <= 4; bit <<= 1) {
            int allowed = acl_get_perm(perms, bit);
            if (allowed < 0) goto finish;
            if (allowed) bits |= bit;
        }
        bits &= (st->st_mode >> 3) & 7;
        if (tag == ACL_GROUP_OBJ) {
            if (add_entry(&dst, moved ? ACL_GROUP : ACL_GROUP_OBJ, moved ? &st->st_gid : NULL, bits)) goto finish;
        } else {
            void *id = acl_get_qualifier(entry);
            if (!id) goto finish;
            if ((tag == ACL_USER && *(uid_t *)id == 65534) ||
                (tag == ACL_GROUP && *(gid_t *)id == 65534)) {
                acl_free(id);
                goto finish;
            }
            int skip = tag == ACL_USER && (*(uid_t *)id == st->st_uid || *(uid_t *)id == geteuid());
            int failed = !skip && add_entry(&dst, tag, id, bits);
            acl_free(id);
            if (failed) goto finish;
        }
    }
    if (found == 0 && !acl_calc_mask(&dst) && !acl_valid(dst)) result = acl_set_fd(fd, dst);
finish:
    if (dst) acl_free(dst);
    if (src) acl_free(src);
    return result;
}
#endif

static int attributes(int fd, int original, int preserve_time, int copying) {
    struct stat st;
    if (fstat(original, &st) || (st.st_mode & (S_ISUID | S_ISGID))) return -1;
    if (!copying && !slug_can_replace(original)) return -1;
    if (st.st_uid == geteuid()) {
        if (fchown(fd, st.st_uid, st.st_gid) || fchmod(fd, st.st_mode & 0777)) return -1;
    } else if (copying) {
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
        if (st.st_uid != geteuid() && strncmp(key, "user.", 5)) {
            if (copying || !strcmp(key, access_acl)) continue;
            return -1;
        }
        int is_acl = !strcmp(key, access_acl);
        if (is_acl && !copying && (fcntl(fd, F_GETFL) & O_TMPFILE) == O_TMPFILE) {
            if (slug_request_access_acl(original, fd)) return SLUG_ACL_ERROR;
            continue;
        }
        unsigned char value[65536];
        ssize_t len = fgetxattr(original, key, value, sizeof value);
        if (len < 0 || fsetxattr(fd, key, value, (size_t)len, 0)) return is_acl ? SLUG_ACL_ERROR : -1;
    }
    if (!copying && st.st_uid != geteuid() && shared_access(fd, original, &st)) return SLUG_ACL_ERROR;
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
int slug_preview(const void *data, size_t length, int raw, int orientation, int size, int quality, void **bytes, size_t *count) {return -1;}
void slug_free(void *buffer) { free(buffer); }
#else
// Keep the camera rendering when it has enough detail. Camera thumbnails
// often omit the orientation recorded in the RAW container.
static int save_preview(VipsImage *image, int flip, int quality, void **bytes, size_t *count) {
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
                                      "Q", quality, "strip", TRUE, NULL);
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
                          int size, int quality, void **bytes, size_t *count) {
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
        result = save_preview(thumb, flip, quality, bytes, count);
    g_object_unref(thumb);
    return result;
}

static int develop_preview(libraw_data_t *camera, int size, int quality, void **bytes, size_t *count) {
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
            result = save_preview(thumb, 0, quality, bytes, count);
            g_object_unref(thumb);
        }
        if (pixels) g_object_unref(pixels);
    }
    libraw_dcraw_clear_mem(rgb);
    return result;
}

static pthread_once_t preview_once = PTHREAD_ONCE_INIT;
static int preview_ready;
static void initialize_preview(void) {
    if (VIPS_INIT("slug-server")) return;
    vips_cache_set_max(0);
    vips_concurrency_set(2);
    preview_ready = 1;
}

int slug_hif_preview(int fd, int64_t length, const void *prefix, size_t prefix_length,
                     int size, int quality, void **bytes, size_t *count) {
    if (pthread_once(&preview_once, initialize_preview) || !preview_ready) return -1;
    VipsImage *image = slug_sony_hif(fd, length, size, prefix, prefix_length);
    int result = image ? save_preview(image, 0, quality, bytes, count) : -1;
    VIPS_UNREF(image);
    vips_error_clear();
    return result;
}

int slug_preview(const void *data, size_t length, int raw, int orientation, int size, int quality, void **bytes, size_t *count) {
    if (pthread_once(&preview_once, initialize_preview) || !preview_ready) return -1;
    int result = -1;
    if (orientation) {
        // TIFF 8 is LibRaw flip 5. A nonzero flip keeps the embedded
        // decoder from applying a second rotation based on the JPEG.
        int flip = orientation == 8 ? 5 : orientation;
        result = raster_preview(data, length, 1, flip, size, quality, bytes, count);
    } else if (!raw) {
        result = raster_preview(data, length, 0, 0, size, quality, bytes, count);
    } else {
        libraw_data_t *camera = libraw_init(0);
        if (!camera) return -1;
        camera->rawparams.max_raw_memory_mb = 512;
        if (!libraw_open_buffer(camera, (void *)data, length)) {
            if (!libraw_unpack_thumb(camera) && camera->thumbnail.tformat == LIBRAW_THUMBNAIL_JPEG) {
                result = raster_preview(camera->thumbnail.thumb, camera->thumbnail.tlength, 1,
                                        camera->sizes.flip, size, quality, bytes, count);
            }
            if (result) {
                vips_error_clear();
                result = develop_preview(camera, size, quality, bytes, count);
            }
        }
        libraw_close(camera);
    }
    vips_error_clear();
    return result;
}
void slug_free(void *buffer) { g_free(buffer); }
#endif
