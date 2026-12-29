#include "bf_smb.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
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

struct call {
    bool done;
    int status;
    uint32_t nt;
    void *data;
    char message[256];  // Kept here because closing the connection replaces it.
};

// Transfers keep many requests on the way at once. Waiting for each answer
// before asking for more is very slow when the server is far away.
#define PIECE (256 * 1024)
#define FIRST_PIECES 8
#define READ_PIECES 64   // 16 MB
#define WRITE_PIECES (BF_SMB_WRITE_WINDOW / PIECE)

struct piece {
    struct call call;
    uint8_t *data;
    uint32_t size;    // How much this piece should be.
    uint32_t done;    // How much of it has been read or written.
    uint32_t asked;   // The size of the request on its way.
    uint64_t offset;
};

struct bf_smb {
    struct smb2_context *ctx;
    struct smb2fh *file;
    // The transfer that's running: a ring of pieces in file order. The first is
    // the next to finish.
    struct piece *pieces;
    int first, count;
    uint32_t piece;   // The size of each, up to PIECE.
    int allowed;      // Grows as answers arrive, up to the most pieces.
    uint64_t next;    // Where the next piece starts.
    uint64_t end;     // The file's size, or UINT64_MAX if unknown.
    bool ended;
    bool held;        // The last piece isn't sent yet.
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

static double now(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
}

static void finished(struct smb2_context *ctx, int status, void *data, void *context) {
    struct call *call = context;
    const char *text = status ? smb2_get_error(ctx) : NULL;
    strlcpy(call->message, text ? text : "", sizeof call->message);
    call->done = true;
    call->status = status;
    call->nt = status ? (uint32_t)smb2_get_nterror(ctx) : 0;
    call->data = data;
}

bf_smb *bf_smb_new(void) { return calloc(1, sizeof(bf_smb)); }

static void free_pieces(bf_smb *smb) {
    if (smb->pieces) for (int i = 0; i < READ_PIECES; i++) free(smb->pieces[i].data);
    free(smb->pieces);
    smb->pieces = NULL;
    smb->first = smb->count = 0;
    smb->ended = smb->held = false;
}

void bf_smb_free(bf_smb *smb) {
    bf_smb_disconnect(smb);
    free_pieces(smb);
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
int bf_smb_socket(bf_smb *smb) { return smb->ctx ? (int)smb->ctx->fd : -1; }

void bf_smb_describe(bf_smb *smb, char *text, size_t size) {
    struct smb2_context *ctx = smb->ctx;
    if (!ctx) {
        strlcpy(text, "SMB, not connected", size);
        return;
    }
    snprintf(text, size, "SMB %x.%02x, reads up to %u KB, writes up to %u KB%s%s%s%s, %d credits, %d of %d requests on the way (%u KB each)",
             ctx->dialect >> 8, ctx->dialect & 0xff, ctx->max_read_size / 1024, ctx->max_write_size / 1024,
             ctx->supports_multi_credit ? "" : ", small requests only", ctx->sign ? ", signed" : "",
             ctx->seal ? ", encrypted" : "", ctx->used_kerberos ? ", Kerberos" : "",
             ctx->credits, smb->count, smb->allowed, smb->piece / 1024);
}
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

// Sends and receives what it can once the connection is made, waiting up to
// `milliseconds` for something to happen.
static int step(bf_smb *smb, int milliseconds) {
    struct pollfd poller = { .fd = smb2_get_fd(smb->ctx), .events = (short)smb2_which_events(smb->ctx) };
    int ready = poll(&poller, 1, milliseconds);
    if (ready < 0 && errno != EINTR) return lost(smb, errno);
    if (ready <= 0) return 0;
    errno = 0;
    return smb2_service_fd(smb->ctx, poller.fd, poller.revents) < 0 ? lost(smb, errno) : 0;
}

// Turns an answer into a result.
static int64_t outcome(bf_smb *smb, struct call *call) {
    if (call->status >= 0) return call->status;
    if (call->status == -ENETRESET || call->status == -ETIMEDOUT || (uint32_t)call->status == SMB2_STATUS_SHUTDOWN) {
        return lost(smb, -call->status);
    }
    note(smb, -call->status);
    smb->status = call->nt;
    return BF_SMB_REFUSED;
}

// Waits, and turns the answer into a result.
static int64_t answer(bf_smb *smb, int queued, struct call *call) {
    if (queued < 0) {
        note(smb, -queued);
        return BF_SMB_REFUSED;
    }
    int result = wait_for(smb, call, STALL_SECONDS, NULL);
    if (result < 0) return result;
    return outcome(smb, call);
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

// MARK: Transfers

static struct piece *piece_at(bf_smb *smb, int index) {
    return &smb->pieces[(smb->first + index) % READ_PIECES];
}

// How much can be asked for now. The server hands out credits, one for each 64 KB.
static uint32_t affordable(bf_smb *smb, uint32_t most) {
    int64_t credits = smb->ctx->credits;
    for (struct smb2_pdu *pdu = smb->ctx->outqueue; pdu; pdu = pdu->next) {
        credits -= pdu->header.credit_charge ? pdu->header.credit_charge : 1;
    }
    if (credits <= 0) return 0;
    if (!smb->ctx->supports_multi_credit) return most < 65536 ? most : 65536;
    int64_t size = credits * 65536;
    return size < most ? (uint32_t)size : most;
}

static int request(bf_smb *smb, struct piece *piece, bool write) {
    uint32_t limit = write ? smb->ctx->max_write_size : smb->ctx->max_read_size;
    uint32_t size = piece->size - piece->done;
    if (size > limit) size = limit;
    size = affordable(smb, size);
    if (size == 0) return lost(smb, 0);
    piece->asked = size;
    piece->call = (struct call){0};
    uint8_t *data = piece->data + piece->done;
    uint64_t offset = piece->offset + piece->done;
    int queued = write ? smb2_pwrite_async(smb->ctx, smb->file, data, size, offset, finished, &piece->call)
                       : smb2_pread_async(smb->ctx, smb->file, data, size, offset, finished, &piece->call);
    if (queued >= 0) return 0;
    note(smb, -queued);
    piece->call.done = true;
    piece->call.status = queued;
    return BF_SMB_REFUSED;
}

static int begin(bf_smb *smb, uint64_t offset, uint32_t limit) {
    NEEDS_CONNECTION(smb);
    if (!smb->file) return BF_SMB_LOST;
    free_pieces(smb);
    smb->pieces = calloc(READ_PIECES, sizeof(struct piece));
    if (!smb->pieces) return BF_SMB_LOST;
    // Each piece fits in one request, or they couldn't overlap.
    smb->piece = smb->ctx->supports_multi_credit ? PIECE : 65536;
    if (limit > 0 && limit < smb->piece) smb->piece = limit;
    smb->allowed = FIRST_PIECES;
    smb->next = offset;
    return 0;
}

// Adds an empty piece at the end of the ring.
static struct piece *add_piece(bf_smb *smb) {
    struct piece *piece = piece_at(smb, smb->count);
    if (!piece->data && !(piece->data = malloc(PIECE))) return NULL;
    piece->offset = smb->next;
    piece->size = smb->piece;
    piece->done = piece->asked = 0;
    smb->count++;
    return piece;
}

static void remove_first(bf_smb *smb, int most) {
    smb->first = (smb->first + 1) % READ_PIECES;
    smb->count--;
    if (smb->allowed < most) smb->allowed++;
}

int bf_smb_start_reading(bf_smb *smb, uint64_t offset) {
    NEEDS_CONNECTION(smb);
    int result = begin(smb, offset, smb->ctx->max_read_size);
    if (result < 0) return result;
    uint64_t size = 0;
    smb2_lseek(smb->ctx, smb->file, 0, SEEK_END, &size);
    smb->end = size ? size : UINT64_MAX;
    return 0;
}

int64_t bf_smb_read(bf_smb *smb, const void **data) {
    NEEDS_CONNECTION(smb);
    if (!smb->file || !smb->pieces) return BF_SMB_LOST;
    if (smb->ended) return 0;
    while (smb->count < smb->allowed && smb->next < smb->end) {
        uint32_t size = smb->end - smb->next < smb->piece ? (uint32_t)(smb->end - smb->next) : smb->piece;
        // With nothing on its way, no more credits will come: ask for what's possible.
        if (smb->count > 0 && affordable(smb, size) < size) break;
        struct piece *piece = add_piece(smb);
        if (!piece) return lost(smb, ENOMEM);
        piece->size = size;
        smb->next += size;
        int result = request(smb, piece, false);
        if (result < 0) return result;
    }
    if (smb->count == 0) return 0;

    struct piece *piece = piece_at(smb, 0);
    while (true) {
        int64_t count = answer(smb, 0, &piece->call);
        if (count < 0) return count;
        if (count > piece->asked) return lost(smb, 0);
        piece->done += (uint32_t)count;
        // The file is shorter than it was.
        if (count == 0) smb->ended = true;
        if (count == 0 || piece->done == piece->size) break;
        // Servers may send less than asked.
        int result = request(smb, piece, false);
        if (result < 0) return result;
    }
    // Its memory isn't used again before the next call.
    *data = piece->data;
    remove_first(smb, READ_PIECES);
    return piece->done;
}

int bf_smb_start_writing(bf_smb *smb, uint64_t offset) {
    NEEDS_CONNECTION(smb);
    return begin(smb, offset, smb->ctx->max_write_size);
}

// Checks on the first piece, sending the rest if the server took only some of it.
// Returns its size once all of it is written, or 0 if it isn't answered yet.
static int64_t first_written(bf_smb *smb, bool wait) {
    struct piece *piece = piece_at(smb, 0);
    while (wait || piece->call.done) {
        int64_t count = answer(smb, 0, &piece->call);
        if (count < 0) return count;
        if (count == 0 || count > piece->asked) return lost(smb, 0);
        piece->done += (uint32_t)count;
        if (piece->done == piece->size) {
            remove_first(smb, WRITE_PIECES);
            return piece->size;
        }
        int result = request(smb, piece, true);
        if (result < 0) return result;
    }
    return 0;
}

// Waits until all but the held piece are written.
static int64_t write_sent(bf_smb *smb) {
    int64_t total = 0;
    while (smb->count > (smb->held ? 1 : 0)) {
        int64_t count = first_written(smb, true);
        if (count < 0) return count;
        total += count;
    }
    return total;
}

static int send_held(bf_smb *smb) {
    if (!smb->held) return 0;
    smb->held = false;
    return request(smb, piece_at(smb, smb->count - 1), true);
}

int64_t bf_smb_write_space(bf_smb *smb, void **data, uint32_t *size) {
    NEEDS_CONNECTION(smb);
    if (!smb->file || !smb->pieces) return BF_SMB_LOST;
    int64_t total = 0;
    // Another piece is coming, so the held one isn't the last.
    if (smb->held) {
        struct piece *held = piece_at(smb, smb->count - 1);
        while (smb->count > 1 && affordable(smb, held->size) < held->size) {
            int64_t count = first_written(smb, true);
            if (count < 0) return count;
            total += count;
        }
    }
    // Leaves room for the new piece.
    while (smb->count - (smb->held ? 1 : 0) >= smb->allowed - 1 && smb->count > (smb->held ? 1 : 0)) {
        int64_t count = first_written(smb, true);
        if (count < 0) return count;
        total += count;
    }
    // Keep things moving, and collect what has been answered already.
    int result = step(smb, 0);
    if (result < 0) return result;
    while (smb->count > (smb->held ? 1 : 0)) {
        int64_t count = first_written(smb, false);
        if (count < 0) return count;
        if (count == 0) break;
        total += count;
    }
    struct piece *piece = piece_at(smb, smb->count);
    if (!piece->data && !(piece->data = malloc(PIECE))) return lost(smb, ENOMEM);
    *data = piece->data;
    *size = smb->piece;
    return total;
}

int bf_smb_write(bf_smb *smb, uint32_t count) {
    NEEDS_CONNECTION(smb);
    if (!smb->file || !smb->pieces || count == 0 || count > smb->piece) return BF_SMB_LOST;
    int result = send_held(smb);
    if (result < 0) return result;
    struct piece *piece = add_piece(smb);
    if (!piece) return lost(smb, ENOMEM);
    piece->size = count;
    smb->next += count;
    smb->held = true;
    return 0;
}

int64_t bf_smb_finish_writing(bf_smb *smb) {
    NEEDS_CONNECTION(smb);
    if (!smb->file || !smb->pieces) return BF_SMB_LOST;
    int64_t before = write_sent(smb);
    if (before < 0 || !smb->held) return before;
    int result = send_held(smb);
    if (result < 0) return result;
    int64_t last = write_sent(smb);
    return last < 0 ? last : before + last;
}

// Ends a transfer, waiting briefly for requests that are still on their way.
// If that takes too long it's quicker to connect again.
static void stop_transfer(bf_smb *smb) {
    if (!smb->pieces) return;
    if (smb->held) {
        smb->held = false;
        smb->count--;
    }
    double deadline = now() + 1;
    while (smb->ctx && smb->count > 0) {
        if (piece_at(smb, 0)->call.done) {
            smb->first = (smb->first + 1) % READ_PIECES;
            smb->count--;
        } else if (now() > deadline || atomic_load(&smb->aborted)) {
            bf_smb_disconnect(smb);
        } else {
            step(smb, 100);
        }
    }
    free_pieces(smb);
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
    stop_transfer(smb);
    struct smb2fh *file = smb->file;
    if (!file) return 0;
    NEEDS_CONNECTION(smb);
    // libsmb2 frees the handle when the answer arrives.
    smb->file = NULL;
    struct call call = {0};
    return (int)answer(smb, smb2_close_async(smb->ctx, file, finished, &call), &call);
}
