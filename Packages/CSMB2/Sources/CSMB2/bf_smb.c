#include "bf_smb.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#include "smb2.h"
#include "libsmb2.h"
#include "libsmb2-raw.h"
#include "libsmb2-private.h"
#include "libsmb2-dcerpc.h"
#include "libsmb2-dcerpc-srvsvc.h"

// Give up when nothing has moved in either direction for this long.
#define STALL_SECONDS 45
#define CONNECT_SECONDS 20

struct bf_smb {
    struct smb2_context *ctx;
    struct smb2fh *file;
    atomic_bool aborted;
    uint32_t status;
    int error;
    char message[256];
    bool rejected;
    char kerberos_problem[256];
};

// libsmb2 keeps every connection in one unprotected list.
static pthread_mutex_t contexts = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t kerberos = PTHREAD_MUTEX_INITIALIZER;

struct call {
    bool done;
    int status;
    void *data;
    char message[256];  // Kept here because closing the connection replaces it.
};

static double now(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
}

static void finished(struct smb2_context *ctx, int status, void *data, void *context) {
    struct call *call = context;
    const char *text = status ? smb2_get_error(ctx) : NULL;
    strlcpy(call->message, text ? text : "", sizeof call->message);
    call->done = true;
    call->status = status;
    call->data = data;
}

bf_smb *bf_smb_new(void) { return calloc(1, sizeof(bf_smb)); }

void bf_smb_free(bf_smb *smb) {
    bf_smb_disconnect(smb);
    free(smb);
}

void bf_smb_abort(bf_smb *smb) { atomic_store(&smb->aborted, true); }

// Also finishes every unanswered call, so nothing points at a caller's stack
// or buffer afterwards.
void bf_smb_disconnect(bf_smb *smb) {
    if (!smb->ctx) return;
    pthread_mutex_lock(&contexts);
    smb2_destroy_context(smb->ctx);
    smb->ctx = NULL;
    // The server closes the file with the connection.
    free(smb->file);
    smb->file = NULL;
    pthread_mutex_unlock(&contexts);
}

bool bf_smb_is_connected(bf_smb *smb) { return smb->ctx != NULL; }
uint32_t bf_smb_status(bf_smb *smb) { return smb->status; }
int bf_smb_errno(bf_smb *smb) { return smb->error; }
const char *bf_smb_message(bf_smb *smb) { return smb->message; }
const char *bf_smb_kerberos_problem(bf_smb *smb) { return smb->kerberos_problem; }
bool bf_smb_used_kerberos(bf_smb *smb) { return smb->ctx && smb->ctx->used_kerberos; }

static void note(bf_smb *smb, int error) {
    smb->error = error;
    smb->status = smb->ctx ? (uint32_t)smb2_get_nterror(smb->ctx) : 0;
    const char *text = smb->ctx ? smb2_get_error(smb->ctx) : NULL;
    strlcpy(smb->message, text ? text : "", sizeof smb->message);
}

static int lost(bf_smb *smb, int error) {
    note(smb, error);
    bf_smb_disconnect(smb);
    return BF_SMB_LOST;
}

// Runs the connection until `call` is answered. Returns 0 once it is, whatever
// the answer.
static int wait_for(bf_smb *smb, struct call *call, double seconds, bool *used_kerberos) {
    double last = now(), attempt = last;
    while (!call->done) {
        if (used_kerberos) *used_kerberos = smb->ctx->used_kerberos;
        if (atomic_load(&smb->aborted)) {
            bf_smb_disconnect(smb);
            return BF_SMB_ABORTED;
        }
        size_t count = 0;
        int next = -1;
        const t_socket *fds = smb2_get_fds(smb->ctx, &count, &next);
        struct pollfd polls[16];
        if (count > 16) count = 16;
        for (size_t i = 0; i < count; i++) {
            int on = 1;
            setsockopt(fds[i], SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
            polls[i] = (struct pollfd){ .fd = fds[i], .events = (short)smb2_which_events(smb->ctx) };
        }
        int ready = poll(polls, (nfds_t)count, 100);
        if (ready < 0 && errno != EINTR) return lost(smb, errno);
        if (ready <= 0) {
            if (now() - last > seconds) return lost(smb, ETIMEDOUT);
            // The server has several addresses and this one is slow: try the next too.
            if (next >= 0 && now() - attempt >= next / 1000.0) {
                attempt = now();
                if (smb2_service_fd(smb->ctx, -1, 0) < 0 && !call->done) return lost(smb, errno);
            }
            continue;
        }
        last = now();
        for (size_t i = 0; i < count; i++) {
            if (!polls[i].revents) continue;
            errno = 0;
            // While connecting, macOS and iOS say "hung up" when the server
            // refuses. As an error, libsmb2 finds out why and tries the next address.
            int events = polls[i].revents;
            if (smb->ctx->fd < 0 && (events & POLLHUP)) events = POLLERR;
            if (smb2_service_fd(smb->ctx, polls[i].fd, events) < 0 && !call->done) return lost(smb, errno);
            break;  // The list of sockets may have changed.
        }
    }
    if (used_kerberos) *used_kerberos = smb->ctx->used_kerberos;
    return 0;
}

// Waits, and turns the answer into a result.
static int64_t answer(bf_smb *smb, int queued, struct call *call) {
    if (queued < 0) {
        note(smb, -queued);
        return BF_SMB_REFUSED;
    }
    int result = wait_for(smb, call, STALL_SECONDS, NULL);
    if (result < 0) return result;
    if (call->status >= 0) return call->status;
    if (call->status == -ENETRESET || call->status == -ETIMEDOUT || (uint32_t)call->status == SMB2_STATUS_SHUTDOWN) {
        return lost(smb, -call->status);
    }
    note(smb, -call->status);
    return BF_SMB_REFUSED;
}

#define NEEDS_CONNECTION(smb) \
    if (atomic_load(&(smb)->aborted)) return BF_SMB_ABORTED; \
    if (!(smb)->ctx) return BF_SMB_LOST; \
    smb2_set_nterror((smb)->ctx, 0, "%s", "")

static int connect_once(bf_smb *smb, const char *server, const char *share, const char *domain,
                        const char *user, const char *password, int try_kerberos, bool *used_kerberos) {
    bf_smb_disconnect(smb);
    if (atomic_load(&smb->aborted)) return BF_SMB_ABORTED;
    pthread_mutex_lock(&contexts);
    smb->ctx = smb2_init_context();
    pthread_mutex_unlock(&contexts);
    if (!smb->ctx) return BF_SMB_LOST;
    smb2_set_security_mode(smb->ctx, SMB2_NEGOTIATE_SIGNING_ENABLED);
    if (domain[0]) smb2_set_domain(smb->ctx, domain);
    smb2_set_user(smb->ctx, user);
    smb2_set_password(smb->ctx, password);
    smb->ctx->try_kerberos = try_kerberos;

    struct call call = {0};
    int queued = smb2_connect_share_async(smb->ctx, server, share, user, finished, &call);
    if (queued < 0) {
        note(smb, -queued);
        smb->status = 0;
        bf_smb_disconnect(smb);
        return BF_SMB_UNREACHABLE;
    }
    int result = wait_for(smb, &call, CONNECT_SECONDS, used_kerberos);
    if (result == BF_SMB_LOST) return BF_SMB_UNREACHABLE;
    if (result < 0) return result;
    if (call.status != 0) {
        note(smb, -call.status);
        strlcpy(smb->message, call.message, sizeof smb->message);
        smb->rejected = smb->ctx->kerberos_rejected;
        bf_smb_disconnect(smb);
        return smb->status ? BF_SMB_REFUSED : BF_SMB_UNREACHABLE;
    }
    return 0;
}

int bf_smb_connect(bf_smb *smb, const char *server, const char *share,
                   const char *domain, const char *user, const char *password) {
    smb->kerberos_problem[0] = 0;
    if (password[0] && !domain[0]) {
        // iOS keeps one Kerberos login per user name, so take turns.
        while (pthread_mutex_trylock(&kerberos)) {
            if (atomic_load(&smb->aborted)) return BF_SMB_ABORTED;
            usleep(20000);
        }
        bool used = false;
        smb->rejected = false;
        int result = connect_once(smb, server, share, domain, user, password, 1, &used);
        if (result != 0 && result != BF_SMB_ABORTED && used && !smb->rejected
            && smb->status != SMB2_STATUS_BAD_NETWORK_NAME) {
            result = connect_once(smb, server, share, domain, user, password, 2, &used);
        }
        pthread_mutex_unlock(&kerberos);
        if (result == 0 || result == BF_SMB_ABORTED || !used) return result;
        // The login worked, but there's no such shared folder.
        if (smb->status == SMB2_STATUS_BAD_NETWORK_NAME) return result;
        // Try the other way to log in, which Macs offer too.
        strlcpy(smb->kerberos_problem, smb->message, sizeof smb->kerberos_problem);
    }
    bool used = false;
    return connect_once(smb, server, share, domain, user, password, 0, &used);
}

int bf_smb_echo(bf_smb *smb, int seconds) {
    NEEDS_CONNECTION(smb);
    struct call call = {0};
    if (smb2_echo_async(smb->ctx, finished, &call) < 0) return lost(smb, 0);
    int result = wait_for(smb, &call, seconds, NULL);
    if (result < 0) return result;
    return call.status == 0 ? 0 : lost(smb, -call.status);
}

int bf_smb_list_shares(bf_smb *smb, bf_smb_entry entry, void *context) {
    NEEDS_CONNECTION(smb);
    struct call call = {0};
    int result = (int)answer(smb, smb2_share_enum_async(smb->ctx, SHARE_INFO_1, finished, &call), &call);
    if (result < 0) return result;
    struct srvsvc_NetrShareEnum_rep *reply = call.data;
    if (!reply) return 0;
    struct srvsvc_SHARE_INFO_1_CONTAINER *shares = &reply->ses.ShareInfo.Level1;
    // Not skipping SHARE_TYPE_HIDDEN: Macs set it on the drives administrators can open.
    for (uint32_t i = 0; shares->Buffer && i < shares->EntriesRead; i++) {
        struct srvsvc_SHARE_INFO_1 *share = &shares->Buffer->share_info_1[i];
        if ((share->type & 0xFF) != SHARE_TYPE_DISKTREE || !share->netname.utf8) continue;
        bf_smb_info info = { .is_directory = true };
        entry(context, share->netname.utf8, &info);
    }
    smb2_free_data(smb->ctx, reply);
    return 0;
}

static bf_smb_info info_from(const struct smb2_stat_64 *st) {
    return (bf_smb_info){
        .is_directory = st->smb2_type == SMB2_TYPE_DIRECTORY,
        .is_link = st->smb2_type == SMB2_TYPE_LINK,
        .size = st->smb2_size,
        .modified = (double)st->smb2_mtime + st->smb2_mtime_nsec / 1e9,
    };
}

int bf_smb_list(bf_smb *smb, const char *path, bf_smb_entry entry, void *context) {
    NEEDS_CONNECTION(smb);
    struct call call = {0};
    int result = (int)answer(smb, smb2_opendir_async(smb->ctx, path, finished, &call), &call);
    if (result < 0) return result;
    struct smb2dir *dir = call.data;
    struct smb2dirent *item;
    while ((item = smb2_readdir(smb->ctx, dir))) {
        bf_smb_info info = info_from(&item->st);
        entry(context, item->name, &info);
    }
    smb2_closedir(smb->ctx, dir);
    return 0;
}

int bf_smb_stat(bf_smb *smb, const char *path, bf_smb_info *info) {
    NEEDS_CONNECTION(smb);
    struct call call = {0};
    struct smb2_stat_64 st = {0};
    int result = (int)answer(smb, smb2_stat_async(smb->ctx, path, &st, finished, &call), &call);
    if (result == 0) *info = info_from(&st);
    return result;
}

int bf_smb_make_folder(bf_smb *smb, const char *path) {
    NEEDS_CONNECTION(smb);
    struct call call = {0};
    return (int)answer(smb, smb2_mkdir_async(smb->ctx, path, finished, &call), &call);
}

int bf_smb_delete_file(bf_smb *smb, const char *path) {
    NEEDS_CONNECTION(smb);
    struct call call = {0};
    return (int)answer(smb, smb2_unlink_async(smb->ctx, path, finished, &call), &call);
}

int bf_smb_delete_folder(bf_smb *smb, const char *path) {
    NEEDS_CONNECTION(smb);
    struct call call = {0};
    return (int)answer(smb, smb2_rmdir_async(smb->ctx, path, finished, &call), &call);
}

int bf_smb_rename(bf_smb *smb, const char *path, const char *new_path) {
    NEEDS_CONNECTION(smb);
    struct call call = {0};
    return (int)answer(smb, smb2_rename_async(smb->ctx, path, new_path, finished, &call), &call);
}

static int open_file(bf_smb *smb, const char *path, int flags) {
    if (smb->file) bf_smb_close(smb);
    NEEDS_CONNECTION(smb);
    struct call call = {0};
    int result = (int)answer(smb, smb2_open_async(smb->ctx, path, flags, finished, &call), &call);
    if (result == 0) smb->file = call.data;
    return result;
}

int bf_smb_open_for_reading(bf_smb *smb, const char *path) { return open_file(smb, path, O_RDONLY); }

int bf_smb_open_for_writing(bf_smb *smb, const char *path, bool empty) {
    return open_file(smb, path, O_WRONLY | O_CREAT | (empty ? O_TRUNC : 0));
}

int64_t bf_smb_read(bf_smb *smb, void *buffer, uint32_t count, uint64_t offset) {
    NEEDS_CONNECTION(smb);
    if (!smb->file) return BF_SMB_LOST;
    struct call call = {0};
    return answer(smb, smb2_pread_async(smb->ctx, smb->file, buffer, count, offset, finished, &call), &call);
}

int64_t bf_smb_write(bf_smb *smb, const void *buffer, uint32_t count, uint64_t offset) {
    NEEDS_CONNECTION(smb);
    if (!smb->file) return BF_SMB_LOST;
    struct call call = {0};
    return answer(smb, smb2_pwrite_async(smb->ctx, smb->file, buffer, count, offset, finished, &call), &call);
}

static void set_info_done(struct smb2_context *ctx, int status, void *data, void *context) {
    finished(ctx, status == 0 ? 0 : -EIO, data, context);
}

static int set_modified(bf_smb *smb, double seconds) {
    NEEDS_CONNECTION(smb);
    // Zeros mean "leave as it is", which has to be 0 on the wire, so start from
    // what the file has now.
    struct call call = {0};
    struct smb2_stat_64 st = {0};
    int result = (int)answer(smb, smb2_fstat_async(smb->ctx, smb->file, &st, finished, &call), &call);
    if (result < 0) return result;

    struct smb2_file_basic_info basic = {
        .creation_time = { .tv_sec = (long)st.smb2_btime, .tv_usec = (long)(st.smb2_btime_nsec / 1000) },
        .last_access_time = { .tv_sec = (long)st.smb2_atime, .tv_usec = (long)(st.smb2_atime_nsec / 1000) },
        .last_write_time = { .tv_sec = (long)seconds, .tv_usec = (long)((seconds - (long)seconds) * 1e6) },
        .change_time = { .tv_sec = (long)st.smb2_ctime, .tv_usec = (long)(st.smb2_ctime_nsec / 1000) },
        .file_attributes = 0,
    };
    struct smb2_set_info_request request = {
        .info_type = SMB2_0_INFO_FILE,
        .file_info_class = SMB2_FILE_BASIC_INFORMATION,
        .input_data = &basic,
    };
    memcpy(request.file_id, smb2_get_file_id(smb->file), SMB2_FD_SIZE);
    call = (struct call){0};
    struct smb2_pdu *pdu = smb2_cmd_set_info_async(smb->ctx, &request, set_info_done, &call);
    if (!pdu) return BF_SMB_REFUSED;
    smb2_queue_pdu(smb->ctx, pdu);
    return (int)answer(smb, 0, &call);
}

int bf_smb_set_modified(bf_smb *smb, const char *path, double seconds) {
    // Reading the dates it has now needs more than write access.
    int result = open_file(smb, path, O_RDWR);
    if (result < 0) return result;
    result = set_modified(smb, seconds);
    uint32_t status = smb->status;
    bf_smb_close(smb);
    smb->status = status;
    return result;
}

int bf_smb_flush(bf_smb *smb) {
    NEEDS_CONNECTION(smb);
    if (!smb->file) return BF_SMB_LOST;
    struct call call = {0};
    return (int)answer(smb, smb2_fsync_async(smb->ctx, smb->file, finished, &call), &call);
}

int bf_smb_close(bf_smb *smb) {
    struct smb2fh *file = smb->file;
    if (!file) return 0;
    NEEDS_CONNECTION(smb);
    // libsmb2 frees the handle when the answer arrives.
    smb->file = NULL;
    struct call call = {0};
    return (int)answer(smb, smb2_close_async(smb->ctx, file, finished, &call), &call);
}
