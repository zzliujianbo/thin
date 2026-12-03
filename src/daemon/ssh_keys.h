#ifndef THIN_SSH_KEYS_H
#define THIN_SSH_KEYS_H

#include <libssh/libssh.h>

/* Re-read on every probe and signed request. Only a successful signed request
 * may establish a session and retain its returned permissions. */
int thin_ssh_auth_key(const char *user, ssh_key candidate, int *can_forward, int *can_pty);
int thin_ssh_load_host(int create, ssh_key *key);
int thin_ssh_listen(const char *address, const char *home_argument_ignored);
/* Accepted nonblocking fd, -2 for retryable admission errors, -1 otherwise. */
int thin_ssh_accept(int listener);

#endif
