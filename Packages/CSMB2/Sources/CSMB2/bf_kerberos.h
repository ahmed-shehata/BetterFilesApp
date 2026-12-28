// Logs in to a Mac with Kerberos, the way Apple's own apps do. Every Mac has a
// Kerberos server for its own accounts, and IAKERB reaches it through the SMB
// connection itself, so nothing but the SMB port has to be open.

#ifndef BF_KERBEROS_H
#define BF_KERBEROS_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct bf_kerberos bf_kerberos;

/// Whether the server's greeting (its SPNEGO token) offers IAKERB.
bool bf_kerberos_offered(const uint8_t *greeting, size_t length);

/// Macs know their file sharing service by two names: `other_service` picks the second.
bf_kerberos *bf_kerberos_new(const char *user, const char *password, bool other_service);
void bf_kerberos_free(bf_kerberos *login);

/// Takes the server's last token (none at first) and makes the next one to
/// send, valid until the next call. Returns false if the login failed.
bool bf_kerberos_step(bf_kerberos *login, const void *token, size_t length,
                      const uint8_t **next, size_t *next_length);
/// True once both sides have proved who they are.
bool bf_kerberos_done(bf_kerberos *login);
/// Copies the start of the session key. Returns how many bytes it copied, or 0.
size_t bf_kerberos_key(bf_kerberos *login, uint8_t *key, size_t size);
/// The Mac doesn't know this user, or the password is wrong.
bool bf_kerberos_rejected(bf_kerberos *login);
/// What went wrong, for a person who knows Kerberos.
const char *bf_kerberos_problem(bf_kerberos *login);

#endif
