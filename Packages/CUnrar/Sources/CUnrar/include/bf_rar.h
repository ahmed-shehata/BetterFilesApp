// Small C interface over the UnRAR library for BetterFiles: UTF-8 paths,
// passwords, progress and cancelling. Extraction only (UnRAR's licence does
// not allow creating RAR archives).
#ifndef BF_RAR_H
#define BF_RAR_H

#ifdef __cplusplus
extern "C" {
#endif

// Results are UnRAR's ERAR_* codes, plus the BF_RAR_* codes below.
#define BF_RAR_OK                0
#define BF_RAR_BAD_DATA         12
#define BF_RAR_BAD_ARCHIVE      13
#define BF_RAR_UNKNOWN_FORMAT   14
#define BF_RAR_EOPEN            15
#define BF_RAR_ECREATE          16
#define BF_RAR_MISSING_PASSWORD 22
#define BF_RAR_BAD_PASSWORD     24
#define BF_RAR_LARGE_DICT       25
#define BF_RAR_ABORTED        1000
#define BF_RAR_NOT_FIRST_VOLUME 1001
#define BF_RAR_MISSING_VOLUME 1002

typedef struct {
    const char *name;   // UTF-8 path inside the archive
    long long size;     // unpacked size in bytes
    int is_directory;
    int is_encrypted;
} bf_rar_entry;

// Return nonzero to stop.
typedef int (*bf_rar_entry_callback)(void *context, const bf_rar_entry *entry);
// Called as data is unpacked; return nonzero to abort.
typedef int (*bf_rar_progress_callback)(void *context, long long bytes);

int bf_rar_list(const char *archive, const char *password, int *headers_encrypted,
                bf_rar_entry_callback callback, void *context);
int bf_rar_extract(const char *archive, const char *destination, const char *password,
                   bf_rar_progress_callback callback, void *context);

#ifdef __cplusplus
}
#endif

#endif
