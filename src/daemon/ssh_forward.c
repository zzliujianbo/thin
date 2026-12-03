#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include "ssh_forward.h"

#include <libssh/callbacks.h>
#include <libssh/server.h>
#include <arpa/inet.h>
#include <errno.h>
#include <netdb.h>
#include <poll.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

/* All libssh and socket ownership stays on the connection's polling thread. */
enum { LISTENERS = 16, FLOWS = 64, CHUNK = 16384, ADDRS = 8,
       CONNECT_MS = 1500, HANDSHAKE_MS = 15000 };
struct listener {
    char name[INET6_ADDRSTRLEN]; /* original wire identity, including "" */
    int port, fd[2], n;
};
struct buffer { unsigned char bytes[CHUNK]; size_t pos, len; };
struct flow {
    ssh_channel ch;
    struct ssh_channel_callbacks_struct cb;
    int fd, opening, closing, peer_closed, tcp_eof, sent_eof, shut_wr;
    int64_t deadline;
    unsigned events;
    char name[INET6_ADDRSTRLEN], origin[INET6_ADDRSTRLEN];
    int port, origin_port;
    struct buffer to_tcp, to_ssh;
};
static struct {
    ssh_session session;
    ssh_event event;
    int ep, allowed, wide, fatal, established;
    size_t first_flow;
    struct listener listeners[LISTENERS];
    struct flow flows[FLOWS];
} fwd;

static int64_t now_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) abort();
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

/* A message callback borrows its message only until return. 0.10.6 cannot
 * retain an open request for asynchronous confirmation. Bound *all* DNS and
 * nonblocking connect attempts by one deadline, before accepting the channel.
 * Keep at most one libc resolver request alive even if NSS outlives that wait.
 * Its inputs have process lifetime; it never owns an SSH object or socket. */
static struct {
    int busy;
    char host[256];
    struct addrinfo hints;
    struct gaicb req;
} dns;
static void reap_dns(void) {
    if (dns.busy && gai_error(&dns.req) != EAI_INPROGRESS) {
        if (dns.req.ar_result) freeaddrinfo(dns.req.ar_result);
        dns.busy = 0;
    }
}

struct address { struct sockaddr_storage sa; socklen_t len; };
static int literal(struct address *a, const char *host, int port) {
    struct sockaddr_in v4 = { .sin_family = AF_INET, .sin_port = htons((uint16_t)port) };
    struct sockaddr_in6 v6 = { .sin6_family = AF_INET6, .sin6_port = htons((uint16_t)port) };
    if (inet_pton(AF_INET, host, &v4.sin_addr) == 1) {
        memcpy(&a->sa, &v4, sizeof(v4)); a->len = sizeof(v4); return 1;
    }
    if (inet_pton(AF_INET6, host, &v6.sin6_addr) == 1) {
        memcpy(&a->sa, &v6, sizeof(v6)); a->len = sizeof(v6); return 1;
    }
    return 0;
}
static int destinations(struct address *out, const char *host, int port, int64_t end) {
    if (literal(out, host, port)) return 1;
    if (!strcmp(host, "localhost")) {
        literal(out, "127.0.0.1", port); literal(out + 1, "::1", port); return 2;
    }
    reap_dns();
    if (dns.busy || strnlen(host, sizeof(dns.host)) >= sizeof(dns.host)) return 0;
    memset(&dns, 0, sizeof(dns));
    strcpy(dns.host, host);
    dns.hints.ai_socktype = SOCK_STREAM;
    dns.hints.ai_protocol = IPPROTO_TCP;
    dns.req.ar_name = dns.host;
    dns.req.ar_request = &dns.hints;
    /* Set the port on the copied results instead of lending stack to libc. */
    struct gaicb *list[] = { &dns.req };
    if (getaddrinfo_a(GAI_NOWAIT, list, 1, NULL) != 0) return 0;
    dns.busy = 1;
    int rc;
    while ((rc = gai_error(&dns.req)) == EAI_INPROGRESS) {
        int64_t ms = end - now_ms();
        if (ms <= 0) return 0;
        struct timespec ts = { ms / 1000, (ms % 1000) * 1000000 };
        const struct gaicb *wait[] = { &dns.req };
        gai_suspend(wait, 1, &ts);
    }
    int n = 0;
    if (!rc) for (struct addrinfo *p = dns.req.ar_result; p && n < ADDRS; p = p->ai_next) {
        if ((p->ai_family != AF_INET && p->ai_family != AF_INET6) || p->ai_addrlen > sizeof(out[n].sa)) continue;
        memcpy(&out[n].sa, p->ai_addr, p->ai_addrlen);
        if (p->ai_family == AF_INET) ((struct sockaddr_in *)&out[n].sa)->sin_port = htons((uint16_t)port);
        else ((struct sockaddr_in6 *)&out[n].sa)->sin6_port = htons((uint16_t)port);
        out[n++].len = p->ai_addrlen;
    }
    reap_dns();
    return n;
}
static int connect_tcp(const char *host, int port) {
    struct address addrs[ADDRS];
    int64_t end = now_ms() + CONNECT_MS;
    int count = destinations(addrs, host, port, end);
    /* Try candidates in resolver order. Do not race connects: opening two
     * successful TCP connections for one SSH request is externally visible. */
    for (int i = 0; i < count; i++) {
        int ms = (int)(end - now_ms());
        if (ms <= 0) break;
        int fd = socket(addrs[i].sa.ss_family, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
        if (fd < 0) continue;
        if (!connect(fd, (struct sockaddr *)&addrs[i].sa, addrs[i].len)) return fd;
        if (errno == EINPROGRESS) {
            struct pollfd p = { .fd = fd, .events = POLLOUT };
            ms /= count - i;
            int64_t until = now_ms() + ms;
            int rc;
            do { rc = poll(&p, 1, ms); ms = (int)(until - now_ms()); }
            while (rc < 0 && errno == EINTR && ms > 0);
            int err; socklen_t len = sizeof(err);
            if (rc > 0 && !getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) && !err) return fd;
        }
        close(fd);
    }
    return -1;
}

/* One stable event registration: libssh can dispatch global/message callbacks
 * inside channel calls. Never rearrange its poll handle array during dispatch.
 * The epoll descriptor is level-readable while any interested socket is ready;
 * the bounded pump services the actual sockets, not a second callback loop. */
static int wake_fd(socket_t fd, int events, void *unused) {
    (void)fd; (void)events; (void)unused;
    return 0;
}
static int watch_fd(int fd, unsigned old, unsigned next) {
    if (old == next) return 0;
    struct epoll_event ev = { .events = next };
    return epoll_ctl(fwd.ep, !next ? EPOLL_CTL_DEL : !old ? EPOLL_CTL_ADD : EPOLL_CTL_MOD, fd, &ev);
}
static void close_listener(struct listener *l) {
    while (l->n) close(l->fd[--l->n]); /* close removes epoll interest */
}
static int bind_one(const char *ip, int port, int *actual) {
    struct address a;
    if (!literal(&a, ip, port)) { errno = EINVAL; return -1; }
    int family = a.sa.ss_family;
    int fd = socket(family, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    int on = 1;
    if (setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof(on)) ||
        (family == AF_INET6 && setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &on, sizeof(on))) ||
        bind(fd, (struct sockaddr *)&a.sa, a.len) || listen(fd, 32) ||
        getsockname(fd, (struct sockaddr *)&a.sa, &a.len) || watch_fd(fd, 0, EPOLLIN)) {
        int saved = errno; close(fd); errno = saved; return -1;
    }
    *actual = ntohs(family == AF_INET ? ((struct sockaddr_in *)&a.sa)->sin_port : ((struct sockaddr_in6 *)&a.sa)->sin6_port);
    return fd;
}
static struct listener *new_listener(const char *name, int port) {
    struct listener *l = NULL;
    for (size_t i = 0; i < LISTENERS; i++) if (!fwd.listeners[i].n) { l = &fwd.listeners[i]; break; }
    if (!l || strnlen(name, sizeof(l->name)) >= sizeof(l->name)) return NULL;
    const char *ips[2] = {name, NULL};
    if (!strcmp(name, "localhost") || (!*name && !fwd.wide)) { ips[0] = "127.0.0.1"; ips[1] = "::1"; }
    else if (!fwd.wide && strcmp(name, "127.0.0.1") && strcmp(name, "::1")) return NULL;
    else if (fwd.wide && (!*name || !strcmp(name, "*"))) { ips[0] = "0.0.0.0"; ips[1] = "::"; }
    for (int i = 0; i < 2 && ips[i]; i++) {
        int fd = bind_one(ips[i], port, &port);
        if (fd >= 0) l->fd[l->n++] = fd;
        else if (!ips[1] || (errno != EAFNOSUPPORT && errno != EADDRNOTAVAIL && errno != EPROTONOSUPPORT)) {
            close_listener(l); return NULL;
        }
    }
    if (!l->n) return NULL;
    strcpy(l->name, name); l->port = port;
    return l;
}
static int global_forward(ssh_message msg) {
    int type = ssh_message_subtype(msg), ok = 0, port = 0;
    if (type == SSH_GLOBAL_REQUEST_TCPIP_FORWARD || type == SSH_GLOBAL_REQUEST_CANCEL_TCPIP_FORWARD) {
        const char *name = ssh_message_global_request_address(msg);
        port = ssh_message_global_request_port(msg);
        if (name && port >= 0 && port <= 65535) {
            if (type == SSH_GLOBAL_REQUEST_TCPIP_FORWARD) {
                struct listener *l = new_listener(name, port);
                if (l) { port = l->port; ok = 1; }
            } else for (size_t i = 0; i < LISTENERS; i++) {
                struct listener *l = &fwd.listeners[i];
                if (l->n && l->port == port && !strcmp(l->name, name)) { close_listener(l); ok = 1; break; }
            }
        }
    }
    int rc = ok ? ssh_message_global_request_reply_success(msg, (uint16_t)port) : ssh_message_reply_default(msg);
    if (rc != SSH_OK) fwd.fatal = 1;
    else if (ok && type == SSH_GLOBAL_REQUEST_TCPIP_FORWARD) fwd.established = 1;
    return 0; /* already answered; libssh frees the complete message */
}

static void peer_close(ssh_session s, ssh_channel ch, void *userdata) {
    (void)s; (void)ch;
    struct flow *f = userdata;
    f->peer_closed = 1;
    f->deadline = now_ms() + HANDSHAKE_MS;
}
static struct flow *vacancy(void) {
    for (size_t i = 0; i < FLOWS; i++) if (!fwd.flows[i].ch) return &fwd.flows[i];
    return NULL;
}
static int init_flow(struct flow *f, int fd) {
    f->fd = fd;
    f->ch = ssh_channel_new(fwd.session);
    f->cb.userdata = f;
    f->cb.channel_close_function = peer_close;
    ssh_callbacks_init(&f->cb);
    if (f->ch && ssh_set_channel_callbacks(f->ch, &f->cb) == SSH_OK) return 0;
    if (f->ch) ssh_channel_free(f->ch);
    close(fd); f->ch = NULL; return -1;
}
static void drop_flow(struct flow *f) {
    if (f->fd >= 0) close(f->fd);
    ssh_remove_channel_callbacks(f->ch, &f->cb);
    ssh_channel_free(f->ch);
    memset(f, 0, sizeof(*f));
}
int thin_forward_established(void) { return fwd.established; }
int thin_forward_message(ssh_session s, ssh_message msg) {
    if (s != fwd.session || !fwd.allowed) return 1;
    if (ssh_message_type(msg) == SSH_REQUEST_GLOBAL) return global_forward(msg);
    if (ssh_message_type(msg) != SSH_REQUEST_CHANNEL_OPEN ||
        ssh_message_subtype(msg) != SSH_CHANNEL_DIRECT_TCPIP) return 1;
    const char *host = ssh_message_channel_request_open_destination(msg);
    int port = ssh_message_channel_request_open_destination_port(msg);
    struct flow *f = vacancy();
    if (!f || !host || !*host || port <= 0 || port > 65535) return 1;
    int fd = connect_tcp(host, port);
    if (fd < 0 || init_flow(f, fd)) return 1;
    if (ssh_message_channel_request_open_reply_accept_channel(msg, f->ch) != SSH_OK) fwd.fatal = 1;
    else fwd.established = 1;
    return 0;
}
static void accept_one(struct listener *l, int listener_fd) {
    struct sockaddr_storage from; socklen_t n = sizeof(from);
    int fd = accept4(listener_fd, (struct sockaddr *)&from, &n, SOCK_NONBLOCK | SOCK_CLOEXEC);
    if (fd < 0) {
        /* Empty queue, interrupted accept, or a per-connection network error.
         * Otherwise the pending connection can keep level-triggered epoll hot. */
        if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR && errno != ECONNABORTED &&
            errno != ECONNRESET && errno != ETIMEDOUT && errno != EPERM && errno != ENETDOWN &&
            errno != EPROTO && errno != ENOPROTOOPT && errno != EHOSTDOWN && errno != ENONET &&
            errno != EHOSTUNREACH && errno != EOPNOTSUPP && errno != ENETUNREACH) fwd.fatal = 1;
        return;
    }
    struct flow *f = vacancy();
    if (!f) { close(fd); return; }
    if (init_flow(f, fd)) return;
    const void *ip;
    if (from.ss_family == AF_INET) {
        struct sockaddr_in *a = (void *)&from; ip = &a->sin_addr; f->origin_port = ntohs(a->sin_port);
    } else {
        struct sockaddr_in6 *a = (void *)&from; ip = &a->sin6_addr; f->origin_port = ntohs(a->sin6_port);
    }
    if (!inet_ntop(from.ss_family, ip, f->origin, sizeof(f->origin))) { drop_flow(f); return; }
    strcpy(f->name, l->name); f->port = l->port;
    f->opening = 1; f->deadline = now_ms() + HANDSHAKE_MS;
}
static void start_close(struct flow *f) {
    close(f->fd); f->fd = -1; f->closing = 1; f->deadline = now_ms() + HANDSHAKE_MS;
}
static int transient(void) { return errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR; }
static void advance(struct buffer *b, size_t n) {
    b->pos += n; b->len -= n;
    if (!b->len) b->pos = 0;
}
static int service(struct flow *f) {
    if (f->opening) {
        int rc = ssh_channel_open_reverse_forward(f->ch, f->name, f->port, f->origin, f->origin_port);
        if (rc == SSH_AGAIN) return now_ms() < f->deadline ? 0 : -1;
        if (rc != SSH_OK) { drop_flow(f); return 0; }
        f->opening = 0;
    }
    if (f->closing) {
        int rc = ssh_channel_close(f->ch);
        if (rc == SSH_ERROR) return -1;
        if (rc == SSH_OK && f->peer_closed) { drop_flow(f); return 0; }
        /* Do not free/reuse a bound channel while the peer still owes CLOSE. */
        return now_ms() < f->deadline ? 0 : -1;
    }
    struct buffer *b = &f->to_tcp;
    int wrote_tcp = 0;
    if (!f->shut_wr && !b->len) {
        int n = ssh_channel_read_nonblocking(f->ch, b->bytes, CHUNK, 0);
        if (n > 0) b->len = (size_t)n;
        else if (n == SSH_EOF || ssh_channel_is_eof(f->ch)) {
            shutdown(f->fd, SHUT_WR); f->shut_wr = 1;
        } else if (n == SSH_ERROR) goto done;
    }
    if (b->len) {
        ssize_t n = send(f->fd, b->bytes + b->pos, b->len, MSG_NOSIGNAL);
        if (n > 0) { advance(b, (size_t)n); wrote_tcp = 1; }
        else if (n == 0 || !transient()) goto done;
    }
    if (f->peer_closed) {
        /* SSH CLOSE, unlike EOF, ends both directions. Drain already-received
         * SSH bytes to TCP before disposing the socket. */
        if (f->shut_wr || now_ms() >= f->deadline) goto done;
    } else {
        b = &f->to_ssh;
        if (!b->len && !f->tcp_eof) {
            ssize_t n = recv(f->fd, b->bytes, CHUNK, 0);
            if (n > 0) b->len = (size_t)n;
            else if (!n) f->tcp_eof = 1;
            else if (!transient()) goto done;
        }
        if (b->len && !(ssh_get_status(fwd.session) & SSH_WRITE_PENDING)) {
            size_t room = ssh_channel_window_size(f->ch);
            if (room > b->len) room = b->len;
            if (room) {
                int n = ssh_channel_write(f->ch, b->bytes + b->pos, (uint32_t)room);
                if (n > 0) advance(b, (size_t)n);
                else if (n == SSH_ERROR) goto done;
            }
        }
        if (f->tcp_eof && !f->sent_eof && !b->len) {
            int rc = ssh_channel_send_eof(f->ch);
            if (rc == SSH_ERROR) goto done;
            if (rc == SSH_OK) f->sent_eof = 1;
        }
        if (f->shut_wr && f->sent_eof) goto done;
    }
    /* The SSH socket can be drained while libssh still has buffered channel
     * data or EOF. After writing a chunk, wake once for another read instead
     * of imposing one outer poll timeout per chunk. An empty read disarms it. */
    unsigned next = (f->to_tcp.len || wrote_tcp ? EPOLLOUT : 0) |
                    (!f->peer_closed && !f->tcp_eof && !f->to_ssh.len ? EPOLLIN : 0);
    if (watch_fd(f->fd, f->events, next) < 0) return -1;
    f->events = next;
    return 0;
done:
    start_close(f);
    return 0;
}
int thin_forward_start(ssh_session s, ssh_event ev, int allowed) {
    if (fwd.session || !s || !ev) return -1;
    int ep = -1;
    if (allowed) {
        ep = epoll_create1(EPOLL_CLOEXEC);
        if (ep < 0) return -1;
        if (ssh_event_add_fd(ev, ep, POLLIN, wake_fd, NULL) != SSH_OK) { close(ep); return -1; }
    }
    fwd.session = s; fwd.event = ev; fwd.ep = ep; fwd.allowed = allowed;
    const char *wide = getenv("THIN_SSH_ALLOW_REMOTE_BIND");
    fwd.wide = wide && !strcmp(wide, "1");
    return 0;
}
int thin_forward_pump(void) {
    if (fwd.fatal) return -1;
    if (!fwd.session || !fwd.allowed) return 0;
    /* The caller may also use blocking libssh for its TUI. This polling slice
     * alone owns nonblocking mode and restores the original before return. */
    int blocking = ssh_is_blocking(fwd.session);
    ssh_set_blocking(fwd.session, 0);
    reap_dns();
    for (size_t i = 0; i < LISTENERS && !fwd.fatal; i++) {
        struct listener *l = &fwd.listeners[i];
        for (int j = 0; j < l->n && !fwd.fatal; j++) accept_one(l, l->fd[j]);
    }
    for (size_t i = 0; i < FLOWS && !fwd.fatal; i++) {
        struct flow *f = &fwd.flows[(fwd.first_flow + i) % FLOWS];
        if (f->ch && service(f) < 0) fwd.fatal = 1;
    }
    fwd.first_flow = (fwd.first_flow + 1) % FLOWS;
    ssh_set_blocking(fwd.session, blocking);
    return fwd.fatal ? -1 : 0;
}
void thin_forward_close(void) {
    if (!fwd.session) return;
    int blocking = ssh_is_blocking(fwd.session);
    ssh_set_blocking(fwd.session, 0);
    fwd.allowed = 0;
    for (size_t i = 0; i < LISTENERS; i++) close_listener(&fwd.listeners[i]);
    for (size_t i = 0; i < FLOWS; i++) if (fwd.flows[i].ch) drop_flow(&fwd.flows[i]);
    if (fwd.ep >= 0) { ssh_event_remove_fd(fwd.event, fwd.ep); close(fwd.ep); }
    ssh_set_blocking(fwd.session, blocking);
    reap_dns();
    memset(&fwd, 0, sizeof(fwd));
}
