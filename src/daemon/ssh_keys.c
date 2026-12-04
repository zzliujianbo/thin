/* Linux. File discovery is independent of HOME, ssh_config and sshd_config. */
#define _GNU_SOURCE
#include "ssh_keys.h"
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <netdb.h>
#include <netinet/in.h>
#include <pwd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/random.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

static int overrides(const char **auth, const char **host) {
    *auth = getenv("THIN_SSH_AUTHORIZED_KEYS");
    *host = getenv("THIN_SSH_HOST_KEY");
    if (!*auth && !*host) return 0;
    return *auth && *host && **auth == '/' && **host == '/' && strcmp(*auth, *host) ? 1 : -1;
}

static int owned_dir(int fd, mode_t forbidden) {
    struct stat st;
    return fstat(fd, &st) == 0 && S_ISDIR(st.st_mode) && st.st_uid == geteuid() && !(st.st_mode & forbidden);
}

/* Walk from / using anchored fds. All ancestors must be root/self owned
 * without write access for others. For explicit paths only, /tmp is allowed
 * if sticky/root-owned AND the next component is a private self-owned dir. */
static int directory(char *path, int explicit_path) {
    if (*path != '/') return -1;
    int fd = open("/", O_DIRECTORY | O_CLOEXEC | O_RDONLY);
    struct stat st;
    if (fd < 0) return -1;
    if (fstat(fd, &st) || st.st_uid != 0 || (st.st_mode & 022)) goto bad;
    char *save = NULL;
    int first = 1, need_private = 0;
    for (char *p = strtok_r(path, "/", &save); p; p = strtok_r(NULL, "/", &save)) {
        if (!strcmp(p, ".") || !strcmp(p, "..")) goto bad;
        int next = openat(fd, p, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
        if (next < 0) goto bad;
        close(fd); fd = next;
        if (fstat(fd, &st) || (st.st_uid != 0 && st.st_uid != geteuid())) goto bad;
        if (need_private && (st.st_uid != geteuid() || (st.st_mode & 077))) goto bad;
        need_private = 0;
        if (st.st_mode & 022) {
            if (!explicit_path || !first || strcmp(p, "tmp") || st.st_uid != 0 || !(st.st_mode & S_ISVTX)) goto bad;
            need_private = 1;
        }
        first = 0;
    }
    if (!need_private && owned_dir(fd, 022)) return fd;
bad:
    close(fd); return -1;
}

struct location { char name[NAME_MAX + 1]; int dir; };

static int absolute_file(const char *path, int explicit_path, struct location *out) {
    const char *slash = strrchr(path, '/');
    if (path[0] != '/' || !slash || !slash[1] || strlen(path) >= PATH_MAX ||
        strlen(slash + 1) > NAME_MAX || !strcmp(slash + 1, ".") || !strcmp(slash + 1, "..")) return -1;
    strcpy(out->name, slash + 1);
    char parent[PATH_MAX];
    size_t n = slash == path ? 1 : (size_t)(slash - path);
    memcpy(parent, path, n); parent[n] = 0;
    out->dir = directory(parent, explicit_path);
    return out->dir < 0 ? -1 : 0;
}

static int locate(int host_key, int create, const char *user, struct location *out, int *generate) {
    const char *auth, *host;
    int configured = overrides(&auth, &host);
    *generate = 0;
    if (configured < 0) return -1;
    struct passwd pw, *account = NULL;
    char scratch[16384];
    if (getpwuid_r(geteuid(), &pw, scratch, sizeof scratch, &account) || !account ||
        !pw.pw_name || !*pw.pw_name || (user && strcmp(user, pw.pw_name))) return -1;
    /* Explicit host keys are operator-provisioned, including when root. */
    if (configured) return absolute_file(host_key ? host : auth, 1, out);
    if (host_key && geteuid() == 0) return absolute_file("/etc/ssh/ssh_host_ed25519_key", 0, out);
    if (!pw.pw_dir || strlen(pw.pw_dir) >= PATH_MAX) return -1;
    int home = directory(pw.pw_dir, 0);
    if (home < 0) return -1;
    const char *sub = host_key ? ".thin" : ".ssh";
    *generate = host_key && create;
    if (*generate && mkdirat(home, sub, 0700) && errno != EEXIST) { close(home); return -1; }
    out->dir = openat(home, sub, O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    close(home);
    if (out->dir < 0) return -1;
    if (!owned_dir(out->dir, host_key ? 077 : 022)) { close(out->dir); return -1; }
    strcpy(out->name, host_key ? "ssh_host_ed25519_key" : "authorized_keys");
    return 0;
}

static char *read_key(const struct location *loc, int secret, size_t *length) {
    /* O_NONBLOCK prevents a substituted FIFO from hanging before fstat. */
    int fd = openat(loc->dir, loc->name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) return NULL;
    struct stat a, b;
    char *data = NULL;
    if (fstat(fd, &a) || !S_ISREG(a.st_mode) || a.st_uid != geteuid() || a.st_nlink != 1 ||
        (a.st_mode & (secret ? 077 : 022)) || a.st_size <= 0 || a.st_size > (secret ? 65536 : 1048576)) goto done;
    size_t n = (size_t)a.st_size;
    data = malloc(n + 1);
    if (!data) goto done;
    size_t pos = 0;
    while (pos < n) {
        ssize_t got = read(fd, data + pos, n - pos);
        if (got < 0 && errno == EINTR) continue;
        if (got <= 0) break;
        pos += (size_t)got;
    }
    if (pos != n || memchr(data, 0, n) || fstat(fd, &b) || a.st_size != b.st_size ||
        a.st_mtim.tv_sec != b.st_mtim.tv_sec || a.st_mtim.tv_nsec != b.st_mtim.tv_nsec ||
        a.st_ctim.tv_sec != b.st_ctim.tv_sec || a.st_ctim.tv_nsec != b.st_ctim.tv_nsec) {
        explicit_bzero(data, n); free(data); data = NULL;
    } else { data[n] = 0; *length = n; }
done:
    close(fd); return data;
}

static enum ssh_keytypes_e plain_type(const char *name) {
    if (!strcmp(name, "ssh-ed25519")) return SSH_KEYTYPE_ED25519;
    if (!strcmp(name, "ssh-rsa")) return SSH_KEYTYPE_RSA;
    if (!strcmp(name, "ecdsa-sha2-nistp256")) return SSH_KEYTYPE_ECDSA_P256;
    if (!strcmp(name, "ecdsa-sha2-nistp384")) return SSH_KEYTYPE_ECDSA_P384;
    if (!strcmp(name, "ecdsa-sha2-nistp521")) return SSH_KEYTYPE_ECDSA_P521;
    return SSH_KEYTYPE_UNKNOWN;
}

/* Only exact, flag-only options. In particular never search past a quoted
 * argument (possibly containing spaces, commas or a decoy public key). */
static int options(char *word, int *forward, int *pty) {
    char *opt;
    while ((opt = strsep(&word, ","))) {
        if (!strcmp(opt, "no-port-forwarding")) *forward = 0;
        else if (!strcmp(opt, "no-pty")) *pty = 0;
        else if (strcmp(opt, "no-agent-forwarding") && strcmp(opt, "no-X11-forwarding") && strcmp(opt, "no-user-rc")) return 0;
    }
    return 1;
}

/* candidate==NULL is private to listener preflight (at least one usable line). */
static int authorized(const char *user, ssh_key candidate, int *forward, int *pty) {
    struct location loc;
    int generate;
    if (locate(0, 0, user, &loc, &generate)) return 0;
    size_t length = 0;
    char *text = read_key(&loc, 0, &length);
    close(loc.dir);
    if (!text) return 0;
    char *save = NULL;
    int match = 0;
    for (char *line = strtok_r(text, "\n", &save); line; line = strtok_r(NULL, "\n", &save)) {
        size_t n = strlen(line);
        if (n && line[n-1] == '\r') line[n-1] = 0;
        char *rest = NULL, *word = strtok_r(line, " \t", &rest);
        if (!word || *word == '#') continue;
        int f = 1, p = 1;
        enum ssh_keytypes_e type = plain_type(word);
        if (type == SSH_KEYTYPE_UNKNOWN) {
            if (!options(word, &f, &p) || !(word = strtok_r(NULL, " \t", &rest))) continue;
            type = plain_type(word);
        }
        if (type == SSH_KEYTYPE_UNKNOWN || (candidate && type != ssh_key_type(candidate))) continue;
        char *b64 = strtok_r(NULL, " \t", &rest), *canonical = NULL;
        ssh_key key = NULL;
        if (b64 && strlen(b64) <= 16384 && ssh_pki_import_pubkey_base64(b64, type, &key) == SSH_OK && key &&
            ssh_key_type(key) == type && (!candidate || ssh_key_cmp(candidate, key, SSH_KEY_CMP_PUBLIC) == 0) &&
            ssh_pki_export_pubkey_base64(key, &canonical) == SSH_OK && canonical && !strcmp(b64, canonical)) {
            *forward = f; *pty = p; match = 1;
        }
        if (canonical) ssh_string_free_char(canonical);
        ssh_key_free(key);
        if (match) break; /* first applicable matching line, never union permissions */
    }
    free(text); return match;
}

int thin_ssh_auth_key(const char *user, ssh_key candidate, int *can_forward, int *can_pty) {
    if (can_forward) *can_forward = 0;
    if (can_pty) *can_pty = 0;
    return user && candidate && can_forward && can_pty && authorized(user, candidate, can_forward, can_pty);
}

static int no_passphrase(const char *prompt, char *buf, size_t len, int echo, int verify, void *arg) {
    (void)prompt; (void)buf; (void)len; (void)echo; (void)verify; (void)arg;
    return -1;
}

static int generate_host(const struct location *loc) {
    ssh_key key = NULL;
    char *encoded = NULL;
    int rc = -1, fd = -1;
    char tmp[64];
#if LIBSSH_VERSION_INT >= SSH_VERSION_INT(0, 12, 0)
    if (ssh_pki_generate_key(SSH_KEYTYPE_ED25519, NULL, &key) != SSH_OK) goto out;
#else
    if (ssh_pki_generate(SSH_KEYTYPE_ED25519, 0, &key) != SSH_OK) goto out;
#endif
    if (ssh_pki_export_privkey_base64(key, NULL, NULL, NULL, &encoded) != SSH_OK || !encoded) goto out;
    unsigned long long random;
    ssize_t got;
    do { got = getrandom(&random, sizeof random, 0); } while (got < 0 && errno == EINTR);
    if (got != sizeof random) goto out;
    snprintf(tmp, sizeof tmp, ".ssh-host-%016llx", random);
    fd = openat(loc->dir, tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0) goto out;
    size_t size = strlen(encoded), pos = 0;
    while (pos < size) {
        ssize_t n = write(fd, encoded + pos, size - pos);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) goto cleanup;
        pos += (size_t)n;
    }
    if (fsync(fd)) goto cleanup;
    if (renameat2(loc->dir, tmp, loc->dir, loc->name, RENAME_NOREPLACE) == 0) {
        rc = fsync(loc->dir); goto out;
    }
    if (errno == EEXIST) rc = 0; /* read and validate the winner, below */
cleanup:
    if (unlinkat(loc->dir, tmp, 0)) rc = -1;
out:
    if (fd >= 0) close(fd);
    if (encoded) { explicit_bzero(encoded, strlen(encoded)); ssh_string_free_char(encoded); }
    ssh_key_free(key); return rc;
}

int thin_ssh_load_host(int create, ssh_key *key) {
    if (!key) return -1;
    *key = NULL;
    struct location loc;
    int generate;
    if (locate(1, create, NULL, &loc, &generate)) return -1;
    struct stat st;
    if (generate && fstatat(loc.dir, loc.name, &st, AT_SYMLINK_NOFOLLOW) &&
        (errno != ENOENT || generate_host(&loc))) { close(loc.dir); return -1; }
    size_t length = 0;
    char *encoded = read_key(&loc, 1, &length);
    close(loc.dir);
    if (!encoded) return -1;
    int rc = ssh_pki_import_privkey_base64(encoded, NULL, no_passphrase, NULL, key);
    explicit_bzero(encoded, length); free(encoded);
    if (rc == SSH_OK && *key && ssh_key_type(*key) == SSH_KEYTYPE_ED25519 && ssh_key_is_private(*key)) return 0;
    ssh_key_free(*key); *key = NULL; return -1;
}

int thin_ssh_listen(const char *address, const char *home_argument_ignored) {
    (void)home_argument_ignored;
    char host[256], service[6];
    const char *port = NULL; size_t n;
    if (!address) return -1;
    if (*address == '[') {
        const char *end = strchr(address, ']');
        if (!end || end[1] != ':') return -1;
        n = (size_t)(end-address-1); port = end+2;
        if (!n || n >= sizeof host) return -1;
        memcpy(host, address+1, n);
    } else {
        const char *end = strrchr(address, ':');
        if (!end || strchr(address, ':') != end) return -1;
        n = (size_t)(end-address); port = end+1;
        if (!n || n >= sizeof host) return -1;
        memcpy(host, address, n);
    }
    host[n] = 0;
    n = strlen(port);
    if (!n || n > 5) return -1;
    unsigned number = 0;
    for (size_t i=0; i<n; ++i) { if (port[i]<'0'||port[i]>'9') return -1; number=number*10+(unsigned)(port[i]-'0'); }
    if (!number || number>65535) return -1;
    memcpy(service, port, n+1);
    struct addrinfo hints = {0}, *addr = NULL;
    hints.ai_family = AF_UNSPEC; hints.ai_socktype = SOCK_STREAM;
    hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV;
    if (getaddrinfo(host, service, &hints, &addr)) return -1;
    int fd = socket(addr->ai_family, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    int one = 1;
    if (fd >= 0) {
        if (setsockopt(fd,SOL_SOCKET,SO_REUSEADDR,&one,sizeof one) ||
            (addr->ai_family == AF_INET6 && setsockopt(fd,IPPROTO_IPV6,IPV6_V6ONLY,&one,sizeof one)) ||
            bind(fd,addr->ai_addr,addr->ai_addrlen) || listen(fd,32)) { close(fd); fd=-1; }
    }
    freeaddrinfo(addr);
    if (fd < 0) return -1;
    ssh_key key = NULL;
    int f, p;
    int ok = ssh_init() == SSH_OK && authorized(NULL, NULL, &f, &p) && thin_ssh_load_host(1, &key) == 0;
    ssh_key_free(key);
    if (!ok) { close(fd); return -1; }
    return fd;
}

int thin_ssh_accept(int listener) {
    int fd = accept4(listener,NULL,NULL,SOCK_NONBLOCK|SOCK_CLOEXEC);
    if (fd >= 0) return fd;
    if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR || errno == ECONNABORTED ||
        errno == EMFILE || errno == ENFILE || errno == ENOMEM || errno == ENOBUFS ||
        errno == ENETDOWN || errno == EPROTO || errno == ENOPROTOOPT || errno == EHOSTDOWN ||
        errno == ENONET || errno == EHOSTUNREACH || errno == EOPNOTSUPP || errno == ENETUNREACH) return -2;
    return -1;
}
