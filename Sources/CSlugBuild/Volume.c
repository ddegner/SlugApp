#include "SlugBuild.h"
#include <string.h>

#ifdef __APPLE__
#include <sys/attr.h>
#include <unistd.h>

int slug_volume_id(int fd, uint8_t uuid[16], uint64_t *tree) {
    struct attrlist attrs = { .bitmapcount = ATTR_BIT_MAP_COUNT,
                              .volattr = ATTR_VOL_INFO | ATTR_VOL_UUID };
    struct { uint32_t length; uint8_t uuid[16]; } result = {0};
    if (fgetattrlist(fd, &attrs, &result, sizeof(result), 0) || result.length != sizeof(result))
        return -1;
    memcpy(uuid, result.uuid, 16);
    *tree = 0;
    return 0;
}
#else
#include <linux/btrfs.h>
#include <linux/magic.h>
#include <sys/ioctl.h>
#include <sys/vfs.h>

int slug_volume_id(int fd, uint8_t uuid[16], uint64_t *tree) {
    struct statfs fs;
    if (fstatfs(fd, &fs)) return -1;
    *tree = 0;
    if (fs.f_type == BTRFS_SUPER_MAGIC) {
        // Inode numbers repeat across Btrfs subvolumes, including snapshots.
        struct btrfs_ioctl_fs_info_args volume = {0};
        struct btrfs_ioctl_get_subvol_info_args sub = {0};
        if (ioctl(fd, BTRFS_IOC_FS_INFO, &volume) < 0 ||
            ioctl(fd, BTRFS_IOC_GET_SUBVOL_INFO, &sub) < 0 || !sub.treeid) return -1;
        *tree = sub.treeid;
        memcpy(uuid, volume.fsid, 16);
        return 0;
    }
    // Linux FS_IOC_GETFSUUID. Keep the ABI usable with older build headers.
    struct slug_fsuuid2 { uint8_t length, bytes[16]; } volume = {0};
    if (!ioctl(fd, _IOR(0x15, 0, struct slug_fsuuid2), &volume) && volume.length == 16) {
        memcpy(uuid, volume.bytes, 16);
        return 0;
    }
    // Older ext4 kernels expose EXT4_IOC_GETFSUUID with a variable-size tail.
    struct slug_ext4_uuid { uint32_t length, flags; };
    struct { struct slug_ext4_uuid header; uint8_t bytes[16]; } ext = { .header.length = 16 };
    if (fs.f_type != EXT4_SUPER_MAGIC || ioctl(fd, _IOR('f', 44, struct slug_ext4_uuid), &ext)
        || ext.header.length != 16) return -1;
    memcpy(uuid, ext.bytes, 16);
    return 0;
}
#endif
