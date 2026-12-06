/* Linux libssh boundary; single connection child, serial calls on its TUI
 * thread. The daemon only owns the raw listener/accepted descriptor. */
#ifndef THIN_SSH_TRANSPORT_H
#define THIN_SSH_TRANSPORT_H
#include <stddef.h>
int thin_ssh_listen(const char *address, const char *home);
int thin_ssh_accept(int listener);
/* Owns fd. Signed authentication notifies the parent on stdout; only a PTY
 * shell returns 0. A forwarding-only child serves until the peer disconnects. */
int thin_ssh_init(int fd, const char *home, int owner_pid);
int thin_ssh_active(void);
const char *thin_ssh_peer_ip(char *out, size_t cap);
ptrdiff_t thin_ssh_read(void *out, size_t length);
ptrdiff_t thin_ssh_write(const void *data, size_t length);
int thin_ssh_wait(int want_write, int ms);
int thin_ssh_notification_fd(int fd);
void thin_ssh_size(unsigned *columns, unsigned *rows);
void thin_ssh_width_events(unsigned *initial, unsigned *changes);
int thin_ssh_finish(int code);
void thin_ssh_close(void);
#endif
