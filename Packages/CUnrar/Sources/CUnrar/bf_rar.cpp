// BetterFiles wrapper around the UnRAR DLL interface (dll.hpp).
#include "rar.hpp"
#include "include/bf_rar.h"

namespace {

struct Context {
    const char *password = nullptr;
    bf_rar_progress_callback progress = nullptr;
    void *user = nullptr;
    bool aborted = false;
    bool missingVolume = false;
};

bool HasPassword(const Context &c) { return c.password != nullptr && *c.password != 0; }

int CALLBACK Callback(UINT msg, LPARAM userData, LPARAM p1, LPARAM p2) {
    Context *c = reinterpret_cast<Context *>(userData);
    switch (msg) {
    case UCM_CHANGEVOLUME:
    case UCM_CHANGEVOLUMEW:
        // Next part missing: stop rather than wait.
        if (p2 == RAR_VOL_ASK) { c->missingVolume = true; return -1; }
        return 1;
    case UCM_PROCESSDATA:
        if (c->progress != nullptr && c->progress(c->user, (long long)p2) != 0) {
            c->aborted = true;
            return -1;
        }
        return 1;
    case UCM_NEEDPASSWORDW:
        if (!HasPassword(*c)) return -1;
        UtfToWide(c->password, reinterpret_cast<wchar *>(p1), (size_t)p2);
        return 1;
    case UCM_NEEDPASSWORD:
        if (!HasPassword(*c)) return -1;
        strncpyz(reinterpret_cast<char *>(p1), c->password, (size_t)p2);
        return 1;
    case UCM_LARGEDICT:
        return 0; // Refuse huge dictionaries: they need more memory than a phone has.
    }
    return 0;
}

HANDLE Open(const char *archive, unsigned int mode, Context &c, int &result, unsigned int &flags) {
    std::wstring name;
    UtfToWide(archive, name);
    RAROpenArchiveDataEx data;
    memset(&data, 0, sizeof(data));
    data.ArcNameW = const_cast<wchar_t *>(name.c_str());
    data.OpenMode = mode;
    data.Callback = Callback;
    data.UserData = (LPARAM)&c;
    HANDLE handle = RAROpenArchiveEx(&data);
    result = (int)data.OpenResult;
    flags = data.Flags;
    return handle;
}

int Finish(int code, const Context &c) {
    if (c.aborted) return BF_RAR_ABORTED;
    if (c.missingVolume) return BF_RAR_MISSING_VOLUME;
    if (code == ERAR_END_ARCHIVE) return BF_RAR_OK;
    return code;
}

} // namespace

int bf_rar_list(const char *archive, const char *password, int *headers_encrypted,
                bf_rar_entry_callback callback, void *context) {
    Context c;
    c.password = password;
    int result = 0;
    unsigned int flags = 0;
    HANDLE handle = Open(archive, RAR_OM_LIST, c, result, flags);
    if (headers_encrypted != nullptr) *headers_encrypted = (flags & ROADF_ENCHEADERS) ? 1 : 0;
    if (handle == nullptr || result != ERAR_SUCCESS) {
        if (handle != nullptr) RARCloseArchive(handle);
        return Finish(result, c);
    }
    if ((flags & ROADF_VOLUME) && !(flags & ROADF_FIRSTVOLUME)) {
        RARCloseArchive(handle);
        return BF_RAR_NOT_FIRST_VOLUME;
    }
    RARHeaderDataEx *header = new RARHeaderDataEx();
    std::string name;
    int code;
    while ((code = RARReadHeaderEx(handle, header)) == ERAR_SUCCESS) {
        std::wstring wide(header->FileNameW);
        name.clear(); // WideToUtf appends
        WideToUtf(wide, name);
        bf_rar_entry entry;
        entry.name = name.c_str();
        entry.size = ((long long)header->UnpSizeHigh << 32) | (long long)header->UnpSize;
        entry.is_directory = (header->Flags & RHDF_DIRECTORY) ? 1 : 0;
        entry.is_encrypted = (header->Flags & RHDF_ENCRYPTED) ? 1 : 0;
        if (callback != nullptr && callback(context, &entry) != 0) {
            c.aborted = true;
            break;
        }
        if ((code = RARProcessFile(handle, RAR_SKIP, nullptr, nullptr)) != ERAR_SUCCESS) break;
    }
    delete header;
    RARCloseArchive(handle);
    return Finish(code, c);
}

int bf_rar_extract(const char *archive, const char *destination, const char *password,
                   bf_rar_progress_callback callback, void *context) {
    Context c;
    c.password = password;
    c.progress = callback;
    c.user = context;
    int result = 0;
    unsigned int flags = 0;
    HANDLE handle = Open(archive, RAR_OM_EXTRACT, c, result, flags);
    if (handle == nullptr || result != ERAR_SUCCESS) {
        if (handle != nullptr) RARCloseArchive(handle);
        return Finish(result, c);
    }
    if ((flags & ROADF_VOLUME) && !(flags & ROADF_FIRSTVOLUME)) {
        RARCloseArchive(handle);
        return BF_RAR_NOT_FIRST_VOLUME;
    }
    std::wstring dest;
    UtfToWide(destination, dest);
    RARHeaderDataEx *header = new RARHeaderDataEx();
    int code;
    while ((code = RARReadHeaderEx(handle, header)) == ERAR_SUCCESS) {
        // UnRAR checks every file's CRC32/BLAKE2 and reports ERAR_BAD_DATA on mismatch.
        code = RARProcessFileW(handle, RAR_EXTRACT, const_cast<wchar_t *>(dest.c_str()), nullptr);
        if (code != ERAR_SUCCESS) break;
    }
    delete header;
    RARCloseArchive(handle);
    return Finish(code, c);
}
