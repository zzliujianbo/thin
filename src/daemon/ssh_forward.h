#ifndef THIN_SSH_FORWARD_H
#define THIN_SSH_FORWARD_H

#include <libssh/libssh.h>

/* One SSH session per connection process. The owner installs a message callback,
 * starts only after signed authentication, calls pump after event polling,
 * and closes before freeing the event/session. Keep polling with a finite
 * timeout (also when there is no TUI channel) to service deadlines. */
int thin_forward_start(ssh_session s, ssh_event ev, int allowed);
int thin_forward_pump(void);
void thin_forward_close(void);
int thin_forward_message(ssh_session s, ssh_message msg);
/* True only after a successful direct open or reverse listener confirmation. */
int thin_forward_established(void);

#endif
