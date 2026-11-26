#ifndef CFAST_SCANNER_H
#define CFAST_SCANNER_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Object type flags returned by CFastScanner
typedef enum {
    CFS_OBJ_REGULAR   = 1,
    CFS_OBJ_DIRECTORY = 2,
    CFS_OBJ_SYMLINK   = 3,
    CFS_OBJ_OTHER     = 4
} cfs_obj_type_t;

/// Entry flags bitmask
enum {
    CFS_FLAG_HIDDEN   = 1 << 0,
    CFS_FLAG_FIRMLINK = 1 << 1
};

/// Single directory entry metadata yielded during a bulk directory read
typedef struct {
    const char *name;       // Null-terminated UTF-8 entry name (valid during callback)
    uint16_t    name_len;   // Byte length of name (excluding null terminator)
    uint8_t     obj_type;   // cfs_obj_type_t
    uint8_t     flags;      // CFS_FLAG_* bitmask
    int64_t     size;       // Logical file size in bytes (0 for directories)
    int64_t     mod_time;   // Modification time (Unix epoch seconds)
    uint64_t    file_id;    // Inode / persistent file ID
    int32_t     dev_id;     // Device ID
} cfs_entry_t;

/// Callback invoked for each entry in a scanned directory.
/// Return false to abort scanning this directory early.
typedef bool (*cfs_entry_callback_t)(const cfs_entry_t *entry, void *context);

/// Scans a single directory at `dir_path` using macOS `getattrlistbulk` (with automatic
/// fallback to POSIX `readdir` + `fstatat` on filesystems that do not support bulk attributes).
/// Returns 0 on success, or errno on failure to open directory.
int cfs_scan_directory(
    const char *dir_path,
    cfs_entry_callback_t callback,
    void *context
);

/// Fast stat of a single path (no symlink follow) for incremental FSEvents updates.
/// Populates `out_entry` (with `name` set to NULL) and returns 0 on success, or errno on error.
int cfs_stat_path(
    const char *path,
    cfs_entry_t *out_entry
);

#ifdef __cplusplus
}
#endif

#endif /* CFAST_SCANNER_H */
