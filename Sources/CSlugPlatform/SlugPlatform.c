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
// Only decode in-memory raster formats. Never pass an archive filename to a loader.
int slug_preview(const void *data, size_t length, int raw, int size, void **bytes, size_t *count) {
    static int initialized;
    if (!initialized) {
        if (VIPS_INIT("slug-server")) return -1;
        vips_cache_set_max(0);
        vips_concurrency_set(2);
        initialized=1;
    }
    libraw_data_t *camera = NULL;
    VipsImage *thumb = NULL;
    int result = -1;
    if (raw) {
        camera = libraw_init(0);
        if (!camera || libraw_open_buffer(camera,(void *)data,length) || libraw_unpack_thumb(camera)
            || camera->thumbnail.tformat != LIBRAW_THUMBNAIL_JPEG) goto done;
        data=camera->thumbnail.thumb;
        length=camera->thumbnail.tlength;
    }
    const char *loader = vips_foreign_find_load_buffer(data,length);
    if (!loader || (strcmp(loader,"VipsForeignLoadJpegBuffer") &&
        strcmp(loader,"VipsForeignLoadHeifBuffer") && strcmp(loader,"VipsForeignLoadTiffBuffer") &&
        strcmp(loader,"VipsForeignLoadPngBuffer") && strcmp(loader,"VipsForeignLoadWebpBuffer"))) goto done;
    if (vips_thumbnail_buffer((void *)data,length,&thumb,size,"height",size,
        "size",VIPS_SIZE_DOWN,"export-profile","srgb",NULL)) goto done;
    result = vips_jpegsave_buffer(thumb,bytes,count,"Q",size <= 512 ? 78 : 88,"strip",TRUE,NULL);
done:
    if (thumb) g_object_unref(thumb);
    if (camera) libraw_close(camera);
    vips_error_clear();
    return result;
}
void slug_free(void *buffer) { g_free(buffer); }
#endif
