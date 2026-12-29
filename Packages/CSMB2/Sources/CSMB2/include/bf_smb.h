// BetterFiles' interface to libsmb2: one connection to one shared folder.
//
// Every call blocks. Use a connection from one thread at a time; only
// bf_smb_abort() may be called from elsewhere. Calls return 0 (or a count) if
// they worked, or a negative BF_SMB_ code. Paths have no leading slash.

#ifndef BF_SMB_H
#define BF_SMB_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define BF_SMB_REFUSED -1     // The server said no: see bf_smb_status().
#define BF_SMB_LOST -2        // The connection broke, or nothing arrived for too long.
#define BF_SMB_ABORTED -3
#define BF_SMB_UNREACHABLE -4 // Couldn't connect: see bf_smb_errno().

typedef struct bf_smb bf_smb;

typedef struct {
    bool is_directory;
    bool is_link;
    uint64_t size;
    /// Seconds since 1970, or 0.
    double modified;
} bf_smb_info;

typedef void (*bf_smb_entry)(void *context, const char *name, const bf_smb_info *info);

bf_smb *bf_smb_new(void);
void bf_smb_free(bf_smb *smb);
/// Stops whatever is running, from any thread. The connection can't be used again.
void bf_smb_abort(bf_smb *smb);

/// `server` is "host:port". `share` is a shared folder's name, or "IPC$" to list them.
int bf_smb_connect(bf_smb *smb, const char *server, const char *share,
                   const char *domain, const char *user, const char *password);
void bf_smb_disconnect(bf_smb *smb);
bool bf_smb_is_connected(bf_smb *smb);
/// The NT status of the last refusal.
uint32_t bf_smb_status(bf_smb *smb);
int bf_smb_errno(bf_smb *smb);
/// The socket, to look at its statistics, or -1.
int bf_smb_socket(bf_smb *smb);
/// What was agreed with the server and how a transfer is doing, for the log.
void bf_smb_describe(bf_smb *smb, char *text, size_t size);
/// A technical description of the last failure.
const char *bf_smb_message(bf_smb *smb);
/// Why logging in to a Mac with Kerberos failed, or empty if that wasn't tried
/// or it worked. The older way (NTLM) was tried after it.
const char *bf_smb_kerberos_problem(bf_smb *smb);
bool bf_smb_used_kerberos(bf_smb *smb);

int bf_smb_echo(bf_smb *smb, int seconds);
/// Lists shared folders. Needs a connection to "IPC$".
int bf_smb_list_shares(bf_smb *smb, bf_smb_entry entry, void *context);
int bf_smb_list(bf_smb *smb, const char *path, bf_smb_entry entry, void *context);
int bf_smb_stat(bf_smb *smb, const char *path, bf_smb_info *info);
int bf_smb_make_folder(bf_smb *smb, const char *path);
int bf_smb_delete_file(bf_smb *smb, const char *path);
int bf_smb_delete_folder(bf_smb *smb, const char *path);
/// Fails if the new name is taken.
int bf_smb_rename(bf_smb *smb, const char *path, const char *new_path);
int bf_smb_set_modified(bf_smb *smb, const char *path, double seconds);

// One open file at a time.
int bf_smb_open_for_reading(bf_smb *smb, const char *path);
/// Creates the file if needed. `empty` clears what's in it.
int bf_smb_open_for_writing(bf_smb *smb, const char *path, bool empty);

// Transfers ask for many pieces at once and hand them over in order. Closing the
// file ends them.
int bf_smb_start_reading(bf_smb *smb, uint64_t offset);
/// Points `data` at the next piece and returns its size. 0 is the end. The piece
/// is valid until the next call.
int64_t bf_smb_read(bf_smb *smb, const void **data);

/// Writes can arrive in any order, so if the connection drops there can be gaps
/// in the last part of the file, at most this long. The end of the file is only
/// sent after everything before it has arrived, so a file with its full size
/// is complete.
#define BF_SMB_WRITE_WINDOW 8388608 // 8 MB
int bf_smb_start_writing(bf_smb *smb, uint64_t offset);
/// Gives memory to fill for the next piece. Call bf_smb_write() with how much is
/// in it. Returns how much has been written since the last time, in order.
int64_t bf_smb_write_space(bf_smb *smb, void **data, uint32_t *size);
int bf_smb_write(bf_smb *smb, uint32_t count);
/// Waits for everything to be written. Returns how much was since the last time.
int64_t bf_smb_finish_writing(bf_smb *smb);
/// Asks the server to put everything written so far on its disk.
int bf_smb_flush(bf_smb *smb);
int bf_smb_close(bf_smb *smb);

#endif
