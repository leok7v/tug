#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

#include <unistd.h>
#include <netinet/in.h>
#include <sys/socket.h>

#include "tug.h"
#include "tug_fs_test.h"
#include "slirp/libslirp.h"

struct payload {
    uint8_t * bios;
    uint8_t * kernel;
    int       bios_len;
    int       kernel_len;
};

static uint8_t * file_read(const char * path, int * len) {
    FILE *    f    = fopen(path, "rb");
    uint8_t * buf  = NULL;
    long      size = 0;
    if (f) {
        fseek(f, 0, SEEK_END);
        size = ftell(f);
        fseek(f, 0, SEEK_SET);
        buf = size > 0 ? malloc((size_t)size) : NULL;
        if (buf && fread(buf, 1, (size_t)size, f) != (size_t)size) {
            free(buf);
            buf = NULL;
        }
        fclose(f);
    }
    *len = buf ? (int)size : 0;
    return buf;
}

static tug_settings settings_of(const struct payload * p) {
    tug_settings s;
    memset(&s, 0, sizeof(s));
    s.ram_mb     = 64;
    s.bios       = p->bios;
    s.bios_len   = p->bios_len;
    s.kernel     = p->kernel;
    s.kernel_len = p->kernel_len;
    return s;
}

static int verdict(const char * name, int passed, const char * detail) {
    printf("TEST %s: %s%s%s\n", name, passed ? "PASS" : "FAIL",
           detail[0] ? ", " : "", detail);
    return passed;
}

static int input_counted(const struct payload * p) {
    tug_settings s    = settings_of(p);
    tug_host     host = { NULL, NULL, NULL };
    tug *        t    = tug_new(&s, &host);
    static uint8_t bytes[10000];
    int  first  = t ? tug_input(t, bytes, (int)sizeof(bytes)) : -1;
    int  second = t ? tug_input(t, bytes, 1) : -1;
    char detail[128];
    snprintf(detail, sizeof(detail), "took %d of %d, then %d of 1",
             first, (int)sizeof(bytes), second);
    if (t) { tug_free(t); }
    return verdict("input-count", first == 8191 && second == 0, detail);
}

static int chosen(const char * only, const char * name) {
    return only == NULL || strcmp(only, name) == 0;
}

static int refused_ram(const struct payload * p, int ram_mb,
                       const char * name) {
    tug_settings s    = settings_of(p);
    tug_host     host = { NULL, NULL, NULL };
    tug *        t;
    char         detail[96];
    s.ram_mb = ram_mb;
    t = tug_new(&s, &host);
    snprintf(detail, sizeof(detail), "%d MiB of RAM, tug_new %s", ram_mb,
             t ? "accepted it" : "returned NULL");
    if (t) { tug_free(t); }
    return verdict(name, t == NULL, detail);
}

static int port_bindable(uint16_t port) {
    int s = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a;
    int bound;
    memset(&a, 0, sizeof(a));
    a.sin_family      = AF_INET;
    a.sin_port        = htons(port);
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    bound = s >= 0 && bind(s, (struct sockaddr *)&a, sizeof(a)) == 0;
    if (s >= 0) { close(s); }
    return bound;
}

static int forward_freed(const struct payload * p) {
    tug_settings s    = settings_of(p);
    tug_host     host = { NULL, NULL, NULL };
    uint16_t     port = 23457;
    int          free_before = port_bindable(port);
    int          held = 0;
    int          free_after;
    tug *        t;
    char         detail[128];
    s.forwards[0].host_port  = port;
    s.forwards[0].guest_port = 22;
    s.nforwards = 1;
    s.open      = 1;
    t = tug_new(&s, &host);
    held = t != NULL && !port_bindable(port);
    if (t) { tug_free(t); }
    free_after = port_bindable(port);
    snprintf(detail, sizeof(detail),
             "port %u free before %d, held while open %d, free after %d",
             port, free_before, held, free_after);
    return verdict("forward-freed", free_before && held && free_after,
                   detail);
}

static int safe_forward_refused(const struct payload * p) {
    tug_settings s    = settings_of(p);
    tug_host     host = { NULL, NULL, NULL };
    uint16_t     port = 23459;
    tug *        t;
    int          free_after;
    char         detail[128];
    s.forwards[0].host_port  = port;
    s.forwards[0].guest_port = 22;
    s.nforwards = 1;
    t = tug_new(&s, &host);
    free_after = port_bindable(port);
    snprintf(detail, sizeof(detail), "safe mode with a forward: tug_new %s, "
             "port %u free %d", t ? "accepted it" : "returned NULL", port,
             free_after);
    if (t) { tug_free(t); }
    return verdict("safe-forward-refused", t == NULL && free_after, detail);
}

static struct in_addr addr_of(uint32_t host) {
    struct in_addr a;
    a.s_addr = htonl(host);
    return a;
}

static int loopback_blocked(void) {
    Slirp * s = slirp_init(0, addr_of(0x0a000200), addr_of(0xffffff00),
                           addr_of(0x0a000202), NULL, "", NULL,
                           addr_of(0x0a00020f), addr_of(0x0a000203), NULL);
    int open_host  = slirp_loopback_refused(s, addr_of(0x0a000202));
    int blocked;
    int dns;
    int outside;
    char detail[160];
    slirp_set_host_loopback(s, 0);
    blocked = slirp_loopback_refused(s, addr_of(0x0a000202));
    dns     = slirp_loopback_refused(s, addr_of(0x0a000203));
    outside = slirp_loopback_refused(s, addr_of(0x08080808));
    slirp_cleanup(s);
    snprintf(detail, sizeof(detail), "refused with loopback on %d, off: "
             "10.0.2.2 %d, name server %d, 8.8.8.8 %d", open_host, blocked,
             dns, outside);
    return verdict("loopback-blocked", !open_host && blocked && !dns &&
                   !outside, detail);
}

static int share_opened(const struct payload * p, const char * dir,
                        int confirmed) {
    tug_settings s    = settings_of(p);
    tug_host     host = { NULL, NULL, NULL };
    tug *        t;
    s.open            = 1;
    s.share_dir       = dir;
    s.share_confirmed = confirmed;
    t = tug_new(&s, &host);
    if (t) { tug_free(t); }
    return t != NULL;
}

static int share_larger_confirmed(const struct payload * p) {
    const char * home = getenv("HOME");
    int root    = share_opened(p, "/", 0);
    int root_ok = share_opened(p, "/", 1);
    int home_no = home ? share_opened(p, home, 0) : 0;
    int below   = share_opened(p, "src", 0);
    char detail[160];
    snprintf(detail, sizeof(detail), "/ unconfirmed %d, / confirmed %d, "
             "home unconfirmed %d, src unconfirmed %d", root, root_ok,
             home_no, below);
    return verdict("share-larger-confirmed", !root && root_ok && !home_no &&
                   below, detail);
}

static int kernel_too_big(const struct payload * p) {
    return refused_ram(p, 3, "kernel-too-big");
}

static int ram_not_allocated(const struct payload * p) {
    return refused_ram(p, 1 << 30, "ram-not-allocated");
}

static int loopback_test(const struct payload * p) {
    (void)p;
    return loopback_blocked();
}

struct engine_test {
    const char * name;
    int (* run)(const struct payload * p);
};

static const struct engine_test tests[] = {
    { "input-count",            input_counted          },
    { "kernel-too-big",         kernel_too_big         },
    { "forward-freed",          forward_freed          },
    { "safe-forward-refused",   safe_forward_refused   },
    { "loopback-blocked",       loopback_test          },
    { "share-larger-confirmed", share_larger_confirmed },
    { "ram-not-allocated",      ram_not_allocated      },
};

static int engine_tests(const struct payload * p, const char * only,
                        int * count) {
    int passed = 0;
    size_t i;
    for (i = 0; i < sizeof(tests) / sizeof(tests[0]); i++) {
        if (chosen(only, tests[i].name)) {
            passed += tests[i].run(p);
            (*count)++;
        }
    }
    return passed;
}

int main(int argc, char ** argv) {
    struct payload p;
    const char * only = argc == 4 ? argv[3] : NULL;
    int passed = 0;
    int count  = 0;
    setvbuf(stdout, NULL, _IOLBF, 0);
    memset(&p, 0, sizeof(p));
    if (argc == 3 || argc == 4) {
        p.bios   = file_read(argv[1], &p.bios_len);
        p.kernel = file_read(argv[2], &p.kernel_len);
    }
    if (p.bios && p.kernel) {
        passed += engine_tests(&p, only, &count);
        passed += fs_wall_tests(only, &count);
    } else {
        fputs("usage: tug-test bbl.bin kernel [test]\n", stderr);
    }
    printf("TESTS: %d of %d passed\n", passed, count);
    free(p.bios);
    free(p.kernel);
    return count > 0 && passed == count ? 0 : 1;
}
