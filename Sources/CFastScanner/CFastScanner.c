#include "CFastScanner.h"

#include <sys/attr.h>
#include <sys/stat.h>
#include <sys/vnode.h>
#include <sys/types.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#ifndef SF_FIRMLINK
#define SF_FIRMLINK 0x00800000
#endif

#ifndef UF_HIDDEN
#define UF_HIDDEN 0x00008000
#endif

// 128 KB bulk attribute buffer per call
#define CFS_BULK_BUF_SIZE (128 * 1024)

static int cfs_scan_directory_fallback(int dirfd, cfs_entry_callback_t callback, void *context) {
    int dupfd = dup(dirfd);
    if (dupfd < 0) {
        return errno;
    }
    DIR *dir = fdopendir(dupfd);
    if (!dir) {
        int err = errno;
        close(dupfd);
        return err;
    }

    struct dirent *ent = NULL;
    while ((ent = readdir(dir)) != NULL) {
        const char *name = ent->d_name;
        if (name[0] == '.') {
            if (name[1] == '\0' || (name[1] == '.' && name[2] == '\0')) {
                continue;
            }
        }

        size_t nlen = strlen(name);
        if (nlen == 0 || nlen > UINT16_MAX) {
            continue;
        }

        struct stat st;
        if (fstatat(dupfd, name, &st, AT_SYMLINK_NOFOLLOW) != 0) {
            continue;
        }

        cfs_entry_t item;
        item.name = name;
        item.name_len = (uint16_t)nlen;
        if (S_ISREG(st.st_mode)) {
            item.obj_type = CFS_OBJ_REGULAR;
        } else if (S_ISDIR(st.st_mode)) {
            item.obj_type = CFS_OBJ_DIRECTORY;
        } else if (S_ISLNK(st.st_mode)) {
            item.obj_type = CFS_OBJ_SYMLINK;
        } else {
            item.obj_type = CFS_OBJ_OTHER;
        }

        uint8_t flags = 0;
        if (name[0] == '.' || (st.st_flags & UF_HIDDEN)) {
            flags |= CFS_FLAG_HIDDEN;
        }
        if (st.st_flags & SF_FIRMLINK) {
            flags |= CFS_FLAG_FIRMLINK;
        }
        item.flags = flags;
        item.size = (item.obj_type == CFS_OBJ_REGULAR) ? (int64_t)st.st_size : 0;
        item.mod_time = (int64_t)st.st_mtimespec.tv_sec;
        item.file_id = (uint64_t)st.st_ino;
        item.dev_id = (int32_t)st.st_dev;

        if (!callback(&item, context)) {
            break;
        }
    }

    closedir(dir); // closes dupfd
    return 0;
}

int cfs_scan_directory(
    const char *dir_path,
    cfs_entry_callback_t callback,
    void *context
) {
    if (!dir_path || !callback) {
        return EINVAL;
    }

    int dirfd = open(dir_path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (dirfd < 0) {
        return errno;
    }

    struct attrlist alist;
    memset(&alist, 0, sizeof(alist));
    alist.bitmapcount = ATTR_BIT_MAP_COUNT;
    alist.commonattr =
        ATTR_CMN_RETURNED_ATTRS |
        ATTR_CMN_ERROR |
        ATTR_CMN_NAME |
        ATTR_CMN_DEVID |
        ATTR_CMN_OBJTYPE |
        ATTR_CMN_MODTIME |
        ATTR_CMN_FLAGS |
        ATTR_CMN_FILEID;
    alist.fileattr = ATTR_FILE_DATALENGTH;

    char *buf = (char *)malloc(CFS_BULK_BUF_SIZE);
    if (!buf) {
        close(dirfd);
        return ENOMEM;
    }

    bool aborted = false;
    int result_err = 0;

    while (!aborted) {
        int retcount = getattrlistbulk(
            dirfd,
            &alist,
            buf,
            CFS_BULK_BUF_SIZE,
            0
        );

        if (retcount < 0) {
            int err = errno;
            if (err == ENOTSUP || err == EOPNOTSUPP || err == EINVAL) {
                free(buf);
                int fb_res = cfs_scan_directory_fallback(dirfd, callback, context);
                close(dirfd);
                return fb_res;
            }
            result_err = err;
            break;
        }

        if (retcount == 0) {
            break; // End of directory
        }

        const char *entry_ptr = buf;
        for (int i = 0; i < retcount; i++) {
            uint32_t rec_len = 0;
            memcpy(&rec_len, entry_ptr, sizeof(uint32_t));
            if (rec_len == 0) {
                break;
            }

            const char *cursor = entry_ptr + sizeof(uint32_t);
            attribute_set_t returned;
            memcpy(&returned, cursor, sizeof(attribute_set_t));
            cursor += sizeof(attribute_set_t);

            if (returned.commonattr & ATTR_CMN_ERROR) {
                uint32_t entry_err = 0;
                memcpy(&entry_err, cursor, sizeof(uint32_t));
                cursor += sizeof(uint32_t);
                if (entry_err != 0) {
                    entry_ptr += rec_len;
                    continue;
                }
            }

            const char *name_str = NULL;
            uint16_t name_len = 0;
            if (returned.commonattr & ATTR_CMN_NAME) {
                attrreference_t name_ref;
                memcpy(&name_ref, cursor, sizeof(attrreference_t));
                name_str = cursor + name_ref.attr_dataoffset;
                if (name_ref.attr_length > 0) {
                    // attr_length includes trailing NUL byte
                    size_t raw_len = strnlen(name_str, name_ref.attr_length);
                    if (raw_len <= UINT16_MAX) {
                        name_len = (uint16_t)raw_len;
                    }
                }
                cursor += sizeof(attrreference_t);
            }

            int32_t dev_id = 0;
            if (returned.commonattr & ATTR_CMN_DEVID) {
                dev_t d = 0;
                memcpy(&d, cursor, sizeof(dev_t));
                dev_id = (int32_t)d;
                cursor += sizeof(dev_t);
            }

            uint8_t obj_type = CFS_OBJ_OTHER;
            if (returned.commonattr & ATTR_CMN_OBJTYPE) {
                fsobj_type_t vtype = 0;
                memcpy(&vtype, cursor, sizeof(fsobj_type_t));
                cursor += sizeof(fsobj_type_t);
                switch (vtype) {
                    case VREG: obj_type = CFS_OBJ_REGULAR; break;
                    case VDIR: obj_type = CFS_OBJ_DIRECTORY; break;
                    case VLNK: obj_type = CFS_OBJ_SYMLINK; break;
                    default:   obj_type = CFS_OBJ_OTHER; break;
                }
            }

            int64_t mod_time = 0;
            if (returned.commonattr & ATTR_CMN_MODTIME) {
                struct timespec ts;
                memcpy(&ts, cursor, sizeof(struct timespec));
                mod_time = (int64_t)ts.tv_sec;
                cursor += sizeof(struct timespec);
            }

            uint32_t bsd_flags = 0;
            if (returned.commonattr & ATTR_CMN_FLAGS) {
                memcpy(&bsd_flags, cursor, sizeof(uint32_t));
                cursor += sizeof(uint32_t);
            }

            uint64_t file_id = 0;
            if (returned.commonattr & ATTR_CMN_FILEID) {
                memcpy(&file_id, cursor, sizeof(uint64_t));
                cursor += sizeof(uint64_t);
            }

            int64_t file_size = 0;
            if (returned.fileattr & ATTR_FILE_DATALENGTH) {
                off_t sz = 0;
                memcpy(&sz, cursor, sizeof(off_t));
                file_size = (int64_t)sz;
                cursor += sizeof(off_t);
            }

            if (name_str && name_len > 0) {
                if (!(name_str[0] == '.' && (name_len == 1 || (name_len == 2 && name_str[1] == '.')))) {
                    cfs_entry_t item;
                    item.name = name_str;
                    item.name_len = name_len;
                    item.obj_type = obj_type;
                    uint8_t fl = 0;
                    if (name_str[0] == '.' || (bsd_flags & UF_HIDDEN)) {
                        fl |= CFS_FLAG_HIDDEN;
                    }
                    if (bsd_flags & SF_FIRMLINK) {
                        fl |= CFS_FLAG_FIRMLINK;
                    }
                    item.flags = fl;
                    item.size = (obj_type == CFS_OBJ_REGULAR) ? file_size : 0;
                    item.mod_time = mod_time;
                    item.file_id = file_id;
                    item.dev_id = dev_id;

                    if (!callback(&item, context)) {
                        aborted = true;
                        break;
                    }
                }
            }

            entry_ptr += rec_len;
        }
    }

    free(buf);
    close(dirfd);
    return result_err;
}

int cfs_stat_path(const char *path, cfs_entry_t *out_entry) {
    if (!path || !out_entry) {
        return EINVAL;
    }
    struct stat st;
    if (lstat(path, &st) != 0) {
        return errno;
    }
    memset(out_entry, 0, sizeof(*out_entry));
    if (S_ISREG(st.st_mode)) {
        out_entry->obj_type = CFS_OBJ_REGULAR;
    } else if (S_ISDIR(st.st_mode)) {
        out_entry->obj_type = CFS_OBJ_DIRECTORY;
    } else if (S_ISLNK(st.st_mode)) {
        out_entry->obj_type = CFS_OBJ_SYMLINK;
    } else {
        out_entry->obj_type = CFS_OBJ_OTHER;
    }

    uint8_t flags = 0;
    if (st.st_flags & UF_HIDDEN) {
        flags |= CFS_FLAG_HIDDEN;
    }
    if (st.st_flags & SF_FIRMLINK) {
        flags |= CFS_FLAG_FIRMLINK;
    }
    out_entry->flags = flags;
    out_entry->size = (out_entry->obj_type == CFS_OBJ_REGULAR) ? (int64_t)st.st_size : 0;
    out_entry->mod_time = (int64_t)st.st_mtimespec.tv_sec;
    out_entry->file_id = (uint64_t)st.st_ino;
    out_entry->dev_id = (int32_t)st.st_dev;
    return 0;
}
