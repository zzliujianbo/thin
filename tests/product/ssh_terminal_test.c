/* Offline callback contract; compile this translation unit with ssh_keys.c,
 * ssh_forward.c and libssh. No listener, SSH peer, key files or PID namespace. */
#define _GNU_SOURCE
#include <signal.h>
#include <sys/prctl.h>
#include <unistd.h>
#undef NDEBUG
#include <assert.h>

static int parent_checks, armed;
static pid_t fixture_parent(void) {
    ++parent_checks;
    if (parent_checks == 2) assert(armed == 1);
    return 1;
}
static int fixture_prctl(int op, int sig) {
    assert(parent_checks == 1 && op == PR_SET_PDEATHSIG && sig == SIGTERM);
    ++armed;
    return 0;
}
#define getppid fixture_parent
#define prctl fixture_prctl
#include "../../src/daemon/ssh_transport.c"
#undef prctl
#undef getppid

static void expect_size(unsigned w, unsigned h) {
    unsigned columns, rows;
    thin_ssh_size(&columns, &rows);
    assert(columns == w && rows == h);
}

int main(void) {
    /* Invalid fd stops at getpeername, *after* both owner checks, before keys. */
    assert(thin_ssh_init(-1, NULL, 1) == -1);
    assert(parent_checks == 2 && armed == 1);

    /* A fresh fixture for the PTY callbacks, independent of init cleanup. */
    memset(&g, 0, sizeof g);
    int channel_token;
    ssh_channel ch = (void *)&channel_token;
    g.authenticated = g.can_pty = 1;
    g.channel = ch;
    assert(pty(NULL, ch, NULL, 600, 300, 0, 0, NULL) == 0);
    expect_size(600, 300);
    assert(resize(NULL, ch, 0, 0, 0, 0, NULL) == 0);
    expect_size(0, 0);
    assert(resize(NULL, ch, 640, 250, 0, 0, NULL) == 0);
    expect_size(640, 250);
    g.pty = 0;
    assert(pty(NULL, ch, NULL, 0, 24, 0, 0, NULL) == 0);
    expect_size(0, 24);
    return 0;
}
