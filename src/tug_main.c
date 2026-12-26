#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <fcntl.h>
#include <errno.h>
#include <time.h>
#include <unistd.h>
#include <pthread.h>
#include <signal.h>
#include <termios.h>
#include <sys/ioctl.h>
#include <sys/select.h>
#include <sys/resource.h>

#include "tug.h"

#if defined(__APPLE__)
int _NSGetExecutablePath(char *buf, uint32_t *bufsize);
#endif

#ifdef TUG_EMBEDDED
/* payload baked into the binary by generated/payload.s (.incbin) */
extern const unsigned char tug_bbl_start[],    tug_bbl_end[];
extern const unsigned char tug_kernel_start[], tug_kernel_end[];
extern const unsigned char tug_initrd_start[], tug_initrd_end[];
#endif

/* ------------------------------------------------------------------ raw tty */

static struct termios oldtty;
static int  old_fd0_flags;
static int  tty_inited;

static void term_exit(void)
{
    if (tty_inited) {
        tcsetattr(0, TCSANOW, &oldtty);
        fcntl(0, F_SETFL, old_fd0_flags);
    }
}

/* Raw mode, ISIG cleared: ^C is forwarded to the guest (bash SIGINT), never
 * delivered to tug. The reader thread implements the Ctrl-A x / Ctrl-C escapes. */
static void term_init(void)
{
    struct termios tty;
    if (isatty(0)) {
        memset(&tty, 0, sizeof(tty));
        tcgetattr(0, &tty);
        oldtty = tty;
        old_fd0_flags = fcntl(0, F_GETFL);
        tty.c_iflag &= ~(IGNBRK|BRKINT|PARMRK|ISTRIP|INLCR|IGNCR|ICRNL|IXON);
        tty.c_oflag |= OPOST;
        tty.c_lflag &= ~(ECHO|ECHONL|ICANON|IEXTEN|ISIG);
        tty.c_cflag &= ~(CSIZE|PARENB);
        tty.c_cflag |= CS8;
        tty.c_cc[VMIN] = 1;
        tty.c_cc[VTIME] = 0;
        tcsetattr(0, TCSANOW, &tty);
        tty_inited = 1;
        atexit(term_exit);
    }
}

/* ------------------------------------------------------------ host callbacks */

static void on_console_out(void *ctx, const uint8_t *data, int len)
{
    int off = 0;
    ssize_t w = 1;
    (void)ctx;
    while (off < len && w > 0) {
        w = write(1, data + off, (size_t)(len - off));
        if (w > 0)
            off += (int)w;
    }
}

static void on_exited(void *ctx, int status)
{
    (void)ctx; (void)status;
    /* tug_run returns the status to main; nothing to do here */
}

/* ------------------------------------------------------------- input reader */

/* force-quit tug after this many consecutive ^C (the last one is the confirm) */
#define CTRLC_ARM_COUNT  3
#define CTRLC_WINDOW_MS  2000

static volatile sig_atomic_t g_winch   = 1;   /* apply size at startup */
static volatile sig_atomic_t g_running = 1;
static volatile sig_atomic_t g_term    = 0;

struct key_filter {
    int      escape;
    int      ctrlc_count;
    int      ctrlc_armed;
    uint64_t ctrlc_last;
    int      quit;
};

static uint64_t now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static void on_winch(int sig) { (void)sig; g_winch = 1; }
static void on_term(int sig) { (void)sig; g_term = 1; }

static void apply_winsize(tug *t)
{
    struct winsize ws;
    int w = 80, h = 25;
    if (ioctl(0, TIOCGWINSZ, &ws) == 0 && ws.ws_col >= 4 && ws.ws_row >= 4) {
        w = ws.ws_col;
        h = ws.ws_row;
    }
    tug_resize(t, w, h);
}

static int key_filter_ctrlc(struct key_filter *f, uint8_t *out)
{
    uint64_t tm = now_ms();
    if (tm - f->ctrlc_last > CTRLC_WINDOW_MS) {
        f->ctrlc_count = 0;
        f->ctrlc_armed = 0;
    }
    f->ctrlc_last = tm;
    f->quit = f->ctrlc_armed;
    if (!f->quit) {
        out[0] = 3;
        if (++f->ctrlc_count >= CTRLC_ARM_COUNT) {
            fputs("\r\n[tug] guest not responding to Ctrl-C? "
                  "press Ctrl-C again to quit tug (or Ctrl-A x).\r\n", stderr);
            fflush(stderr);
            f->ctrlc_armed = 1;
        }
    }
    return f->quit ? 0 : 1;
}

static int key_filter_byte(struct key_filter *f, uint8_t ch, uint8_t *out)
{
    int emitted = 0;
    if (f->escape) {
        f->escape = 0;
        f->quit = ch == 'x';
        if (ch == 1) {
            out[0] = 1;
            emitted = 1;
        }
    } else if (ch == 1) {
        f->escape = 1;
    } else if (ch == 3) {
        emitted = key_filter_ctrlc(f, out);
    } else {
        f->ctrlc_count = 0;
        f->ctrlc_armed = 0;
        out[0] = ch;
        emitted = 1;
    }
    return emitted;
}

static int stdin_read(int fd, uint8_t *in, int size)
{
    fd_set rfds;
    struct timeval tv = { 0, 100 * 1000 };
    int ready, n;
    FD_ZERO(&rfds);
    if (fd >= 0) FD_SET(fd, &rfds);
    ready = select(fd + 1, &rfds, NULL, NULL, &tv) > 0;
    n = ready ? (int)read(fd, in, size) : 0;
    return ready && n <= 0 ? -1 : n;
}

static void input_fed(tug *t, const uint8_t *data, int len)
{
    int off = 0;
    while (off < len && g_running) {
        int took = tug_input(t, data + off, len - off);
        off += took;
        if (took == 0) {
            struct timespec ts = { 0, 5 * 1000 * 1000 };
            nanosleep(&ts, NULL);
        }
    }
}

static void *reader_thread(void *arg)
{
    tug *t = arg;
    struct key_filter f = { 0 };
    int fd = 0;
    while (g_running) {
        uint8_t in[256], out[256];
        int n, i, j = 0;
        if (g_winch) { g_winch = 0; apply_winsize(t); }
        if (g_term) { g_term = 0; tug_power_button(t); }
        n = stdin_read(fd, in, sizeof(in));
        if (n < 0) fd = -1;
        for (i = 0; i < n && !f.quit; i++)
            j += key_filter_byte(&f, in[i], out + j);
        if (f.quit) {
            fputs("\r\n[tug] terminated\r\n", stderr);
            g_running = 0;
            tug_stop(t);
        } else if (j > 0) {
            input_fed(t, out, j);
        }
    }
    return NULL;
}

/* ------------------------------------------------------------------ helpers */

static uint8_t *load_file(const char *filename, int *plen)
{
    FILE *f = fopen(filename, "rb");
    uint8_t *buf = NULL;
    if (!f) {
        fprintf(stderr, "tug: cannot open %s: %s\n", filename, strerror(errno));
    } else {
        long size;
        fseek(f, 0, SEEK_END); size = ftell(f); fseek(f, 0, SEEK_SET);
        buf = size > 0 ? malloc(size) : NULL;
        if (!buf || fread(buf, 1, size, f) != (size_t)size) {
            fprintf(stderr, "tug: read error %s\n", filename);
            free(buf);
            buf = NULL;
        }
        fclose(f);
        *plen = buf ? (int)size : 0;
    }
    return buf;
}

static struct timespec t_start;
static int benchmark;

static void report_stats(void)
{
    if (benchmark) {
        struct timespec now;
        struct rusage ru;
        double secs;
        clock_gettime(CLOCK_MONOTONIC, &now);
        secs = (now.tv_sec - t_start.tv_sec) + (now.tv_nsec - t_start.tv_nsec) / 1e9;
        getrusage(RUSAGE_SELF, &ru);
#if defined(__APPLE__)
        double rss_mb = ru.ru_maxrss / (1024.0 * 1024.0);   /* bytes on Darwin */
#else
        double rss_mb = ru.ru_maxrss / 1024.0;              /* KiB on Linux */
#endif
        fprintf(stderr, "\n[tug] wall=%.3fs  peak_rss=%.1f MiB\n", secs, rss_mb);
    }
}

static const char *usage =
    "usage: tug [-m MB] [-a cmdline] [-d disk.img] [-L hport:gport] [-S dir] [-b] [-c slices] [-o] bbl.bin Image [initrd]\n";

static int forward_added(tug_settings *cfg, const char *arg)
{
    int hp = 0, gp = 0;
    int valid = sscanf(arg, "%d:%d", &hp, &gp) == 2 && hp > 0 && gp > 0 &&
                cfg->nforwards < 8;
    if (valid) {
        cfg->forwards[cfg->nforwards].host_port  = (uint16_t)hp;
        cfg->forwards[cfg->nforwards].guest_port = (uint16_t)gp;
        cfg->nforwards++;
    } else {
        fprintf(stderr, "tug: bad -L '%s' (want hostport:guestport)\n", arg);
    }
    return valid;
}

static int options_parsed(int argc, char **argv, tug_settings *cfg,
                          const char **disk_arg)
{
    int valid = 1;
    int c;
    while (valid && (c = getopt(argc, argv, "m:a:d:L:S:bc:o")) != -1) {
        switch (c) {
        case 'm': cfg->ram_mb = (int)strtoul(optarg, NULL, 0); break;
        case 'c': cfg->budget = strtoll(optarg, NULL, 0); break;
        case 'o': cfg->open = 1; break;
        case 'a': cfg->cmdline = optarg; break;
        case 'd': *disk_arg = optarg; break;
        case 'S': cfg->share_dir = optarg; break;
        case 'L': valid = forward_added(cfg, optarg); break;
        case 'b': benchmark = 1; break;
        default:
            fputs(usage, stderr);
            valid = 0;
        }
    }
    return valid;
}

#ifdef TUG_EMBEDDED
static int payload_embedded(tug_settings *cfg)
{
    cfg->bios       = tug_bbl_start;
    cfg->bios_len   = (int)(tug_bbl_end    - tug_bbl_start);
    cfg->kernel     = tug_kernel_start;
    cfg->kernel_len = (int)(tug_kernel_end - tug_kernel_start);
    cfg->initrd     = tug_initrd_start;
    cfg->initrd_len = (int)(tug_initrd_end - tug_initrd_start);
    return 1;
}

static const char *disk_beside_binary(char *path, size_t size)
{
    const char *found = NULL;
    char exe[4096];
    ssize_t n = -1;
#if defined(__APPLE__)
    uint32_t sz = sizeof(exe);
    if (_NSGetExecutablePath(exe, &sz) == 0) n = (ssize_t)strlen(exe);
#else
    n = readlink("/proc/self/exe", exe, sizeof(exe) - 1);
    if (n > 0) exe[n] = '\0';
#endif
    if (n > 0) {
        char *slash = strrchr(exe, '/');
        size_t dirlen = slash ? (size_t)(slash - exe + 1) : 0;
        snprintf(path, size, "%.*stug-data.img", (int)dirlen, exe);
        if (access(path, F_OK) == 0)
            found = path;
    }
    return found;
}

static const char *default_disk_path(char *beside, size_t size)
{
    const char *env = getenv("TUG_DISK");
    return env && env[0] ? env : disk_beside_binary(beside, size);
}
#else
static int payload_embedded(tug_settings *cfg)
{
    (void)cfg;
    return 0;
}

static const char *default_disk_path(char *beside, size_t size)
{
    (void)beside; (void)size;
    return NULL;
}
#endif

static int payload_files_loaded(tug_settings *cfg, int nfiles, char **files)
{
    int len = 0;
    cfg->bios = load_file(files[0], &len);
    cfg->bios_len = len;
    if (cfg->bios) {
        cfg->kernel = load_file(files[1], &len);
        cfg->kernel_len = len;
    }
    if (cfg->kernel && nfiles >= 3) {
        cfg->initrd = load_file(files[2], &len);
        cfg->initrd_len = len;
    }
    return cfg->bios && cfg->kernel && (nfiles < 3 || cfg->initrd);
}

static void payload_files_freed(tug_settings *cfg, int nfiles)
{
    if (nfiles > 0) {
        free((void *)cfg->bios);
        free((void *)cfg->kernel);
        free((void *)cfg->initrd);
    }
}

static int payload_ready(tug_settings *cfg, int nfiles, char **files)
{
    int ready = nfiles == 0 && payload_embedded(cfg);
    if (!ready && nfiles >= 2) {
        ready = payload_files_loaded(cfg, nfiles, files);
    } else if (!ready) {
        fputs(usage, stderr);
    }
    return ready;
}

static const char *data_disk_path(const char *disk_arg, char *beside,
                                  size_t size)
{
    const char *path = NULL;
    if (!disk_arg) {
        path = default_disk_path(beside, size);
    } else if (disk_arg[0]) {
        path = disk_arg;
    }
    return path;
}

static int person_confirmed(const char *dir)
{
    FILE *tty = fopen("/dev/tty", "r+");
    char answer[16] = "";
    if (tty) {
        fprintf(tty, "tug: share %s, outside the working folder? [y/N] ",
                dir);
        fflush(tty);
        if (!fgets(answer, sizeof(answer), tty)) {
            answer[0] = '\0';
        }
        fclose(tty);
    }
    return answer[0] == 'y' || answer[0] == 'Y';
}

static void winch_watched(void)
{
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_winch;
    sigaction(SIGWINCH, &sa, NULL);
    sa.sa_handler = on_term;
    sigaction(SIGTERM, &sa, NULL);
}

static int guest_run(const tug_settings *cfg)
{
    tug_host host = { NULL, on_console_out, on_exited };
    int rc = 1;
    tug *t;
    term_init();
    t = tug_new(cfg, &host);
    if (t) {
        pthread_t reader;
        winch_watched();
        clock_gettime(CLOCK_MONOTONIC, &t_start);
        pthread_create(&reader, NULL, reader_thread, t);
        rc = tug_run(t);
        g_running = 0;
        pthread_join(reader, NULL);
        tug_free(t);
        term_exit();
        report_stats();
    } else {
        term_exit();
    }
    return rc;
}

/* ------------------------------------------------------------------ main */

int main(int argc, char **argv)
{
    char beside[4096];
    tug_settings cfg;
    const char *disk_arg = NULL;
    int rc = 1;
    memset(&cfg, 0, sizeof(cfg));
    cfg.ram_mb  = 256;
    cfg.cmdline = "console=hvc0 virtio_net.napi_tx=false";
    if (options_parsed(argc, argv, &cfg, &disk_arg) &&
        payload_ready(&cfg, argc - optind, argv + optind)) {
        cfg.disk_path = data_disk_path(disk_arg, beside, sizeof(beside));
        cfg.share_confirmed = cfg.open && cfg.share_dir &&
                              tug_share_larger(cfg.share_dir) &&
                              person_confirmed(cfg.share_dir);
        if (cfg.share_dir)
            fprintf(stderr, "tug: sharing host dir %s as 9p (guest: mount -t 9p "
                    "-o trans=virtio tugshare /mnt/share)\n", cfg.share_dir);
        rc = guest_run(&cfg);
        if (rc == TUG_EXIT_BUDGET)
            fprintf(stderr, "\n[tug] budget of %lld slices spent, guest "
                    "stopped\n", cfg.budget);
    }
    payload_files_freed(&cfg, argc - optind);
    return rc;
}
