#include "bf_kerberos.h"

#include <GSS/GSS.h>
#include <stdlib.h>
#include <string.h>

// "Whichever realm this Mac calls its own."
#define LOCAL_REALM "WELLKNOWN:COM.APPLE.LKDC"

struct bf_kerberos {
    gss_cred_id_t credential;
    gss_name_t server;
    gss_ctx_id_t context;
    gss_buffer_desc output;
    bool done;
    bool rejected;
    char problem[100];
};

bool bf_kerberos_offered(const uint8_t *greeting, size_t length) {
    // 1.3.6.1.5.2.5
    static const uint8_t iakerb[] = { 0x06, 0x06, 0x2b, 0x06, 0x01, 0x05, 0x02, 0x05 };
    return greeting && memmem(greeting, length, iakerb, sizeof iakerb) != NULL;
}

static void describe(bf_kerberos *login, OM_uint32 minor) {
    int code = (int)minor;
    const char *text = "error";
    switch (code) {
    case -1765328378: text = "unknown user"; login->rejected = true; break;
    case -1765328360: case -1765328353: text = "wrong password"; login->rejected = true; break;
    case -1765328377: text = "unknown service"; break;
    case -1765328347: text = "clocks too far apart"; break;
    }
    snprintf(login->problem, sizeof login->problem, "%s (%d)", text, code);
}

bf_kerberos *bf_kerberos_new(const char *user, const char *password, bool other_service) {
    bf_kerberos *login = calloc(1, sizeof *login);
    if (!login) return NULL;
    OM_uint32 minor = 0;

    const char *text = other_service ? "cifs@" LOCAL_REALM : "cifs@localhost";
    gss_buffer_desc service = { .value = (void *)text, .length = strlen(text) };
    if (gss_import_name(&minor, &service, GSS_C_NT_HOSTBASED_SERVICE, &login->server) != GSS_S_COMPLETE) {
        describe(login, minor);
        return login;
    }

    CFStringRef plain = CFStringCreateWithCString(NULL, user, kCFStringEncodingUTF8);
    CFStringRef secret = CFStringCreateWithCString(NULL, password, kCFStringEncodingUTF8);
    CFStringRef name = plain ? CFStringCreateWithFormat(NULL, NULL, CFSTR("%@@%@"), plain, CFSTR(LOCAL_REALM)) : NULL;
    if (plain) CFRelease(plain);

    if (name && secret) {
        gss_name_t client = GSSCreateName(name, GSS_C_NT_USER_NAME, NULL);
        const void *keys[] = { kGSSICPassword }, *values[] = { secret };
        CFDictionaryRef options = CFDictionaryCreate(NULL, keys, values, 1, &kCFTypeDictionaryKeyCallBacks,
                                                     &kCFTypeDictionaryValueCallBacks);
        if (client) {
            // Doesn't talk to anyone yet.
            gss_aapl_initial_cred(client, GSS_IAKERB_MECHANISM, options, &login->credential, NULL);
            gss_release_name(&minor, &client);
        }
        CFRelease(options);
    }
    if (name) CFRelease(name);
    if (secret) CFRelease(secret);
    if (!login->credential) strlcpy(login->problem, "No Kerberos credential", sizeof login->problem);
    return login;
}

void bf_kerberos_free(bf_kerberos *login) {
    if (!login) return;
    OM_uint32 minor;
    gss_release_buffer(&minor, &login->output);
    if (login->context) gss_delete_sec_context(&minor, &login->context, GSS_C_NO_BUFFER);
    // Also removes the tickets and password iOS kept for it.
    if (login->credential) gss_destroy_cred(&minor, &login->credential);
    if (login->server) gss_release_name(&minor, &login->server);
    free(login);
}

bool bf_kerberos_step(bf_kerberos *login, const void *token, size_t length,
                      const uint8_t **next, size_t *next_length) {
    *next = NULL;
    *next_length = 0;
    if (!login->credential) return false;
    OM_uint32 minor = 0, flags = 0;
    gss_release_buffer(&minor, &login->output);
    gss_buffer_desc input = { .value = (void *)token, .length = length };
    OM_uint32 major = gss_init_sec_context(&minor, login->credential, &login->context, login->server,
                                           GSS_SPNEGO_MECHANISM, GSS_C_MUTUAL_FLAG | GSS_C_INTEG_FLAG | GSS_C_SEQUENCE_FLAG,
                                           GSS_C_INDEFINITE, GSS_C_NO_CHANNEL_BINDINGS, length ? &input : GSS_C_NO_BUFFER,
                                           NULL, &login->output, &flags, NULL);
    if (GSS_ERROR(major)) {
        describe(login, minor);
        return false;
    }
    login->done = major == GSS_S_COMPLETE && (flags & GSS_C_MUTUAL_FLAG);
    *next = login->output.value;
    *next_length = login->output.length;
    return true;
}

bool bf_kerberos_done(bf_kerberos *login) { return login->done; }
bool bf_kerberos_rejected(bf_kerberos *login) { return login->rejected; }
const char *bf_kerberos_problem(bf_kerberos *login) { return login->problem; }

size_t bf_kerberos_key(bf_kerberos *login, uint8_t *key, size_t size) {
    OM_uint32 minor;
    gss_buffer_set_t found = GSS_C_NO_BUFFER_SET;
    size_t copied = 0;
    if (gss_inquire_sec_context_by_oid(&minor, login->context, GSS_C_INQ_SSPI_SESSION_KEY, &found) == GSS_S_COMPLETE
        && found && found->count > 0) {
        copied = found->elements[0].length < size ? found->elements[0].length : size;
        memcpy(key, found->elements[0].value, copied);
    }
    if (found) gss_release_buffer_set(&minor, &found);
    return copied;
}
