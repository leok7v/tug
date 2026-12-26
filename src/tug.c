#include <stdio.h>
#include <stdlib.h>
#include <limits.h>
#include <string.h>
#include <inttypes.h>
#include <fcntl.h>
#include <sys/file.h>   /* flock: guard the data disk against two tug instances */
#include <errno.h>
#include <unistd.h>
#include <time.h>
#include <pthread.h>
#include <netinet/in.h>

#include "tug.h"
#include "cutils.h"
#include "iomem.h"
#include "virtio.h"  /* also pulls in fs.h: fs_disk_init for the -S 9p share */
#include "machine.h"
#ifdef CONFIG_SLIRP
#include "slirp/libslirp.h"
#endif

extern void (*tug_poweroff_hook)(void);

#define TUG_SECTOR_SIZE 512
#define TUG_IN_RING     8192     /* host->guest input ring (bytes) */
#define MAX_EXEC_CYCLE  500000
#define TUG_KEY_POWER   116
#define MAX_SLEEP_TIME  10       /* ms: caps run-loop latency for tug_input/stop */

typedef struct {
    int fd;
    int64_t nb_sectors;
} TugBlockFile;

struct tug {
    VirtMachine  *vm;
    tug_host      host;
    tug_settings  cfg;             /* shallow copy; blob/string pointers must outlive us */

    /* host -> guest input ring (tug_input writes, run loop drains) */
    pthread_mutex_t in_mtx;
    uint8_t         in[TUG_IN_RING];
    int             in_head, in_tail;

    /* terminal size (tug_resize) */
    int   cols, rows;
    volatile int resize_pending;
    volatile int power_pending;

    /* control / lifecycle */
    volatile int stop_flag;        /* tug_stop -> tug_run returns asap */
    volatile int powered_off;      /* guest shuthost -> tug_run returns */
    int          exit_status;

    int blk_fd;                    /* data-disk fd, fsync'd + closed in tug_free */

    CharacterDevice *console;
    EthernetDevice  *net;
    BlockDevice     *blk;
    FSDevice        *fs;
};

/* single live instance, for the global power-off hook */
static tug *g_current;

/* ----------------------------------------------------------- block device */

static int64_t tug_bf_get_sector_count(BlockDevice *bs)
{
    TugBlockFile *bf = bs->opaque;
    return bf->nb_sectors;
}

static int tug_bf_read_async(BlockDevice *bs, uint64_t sector_num, uint8_t *buf,
                             int n, BlockDeviceCompletionFunc *cb, void *opaque)
{
    TugBlockFile *bf = bs->opaque;
    size_t len = (size_t)n * TUG_SECTOR_SIZE;
    off_t off = (off_t)sector_num * TUG_SECTOR_SIZE;
    ssize_t r = n > 0 && bf->fd >= 0 ? pread(bf->fd, buf, len, off) : -1;
    if (r >= 0 && (size_t)r < len)
        memset(buf + r, 0, len - r);
    return n <= 0 || r >= 0 ? 0 : -1;
}

static int tug_bf_write_async(BlockDevice *bs, uint64_t sector_num,
                              const uint8_t *buf, int n,
                              BlockDeviceCompletionFunc *cb, void *opaque)
{
    TugBlockFile *bf = bs->opaque;
    size_t len = (size_t)n * TUG_SECTOR_SIZE;
    off_t off = (off_t)sector_num * TUG_SECTOR_SIZE;
    ssize_t w = n > 0 && bf->fd >= 0 ? pwrite(bf->fd, buf, len, off) : -1;
    return n <= 0 || w == (ssize_t)len ? 0 : -1;
}

static int tug_locked_disk_fd(const char *filename)
{
    int fd = open(filename, O_RDWR);
    if (fd < 0) {
        fprintf(stderr, "tug: cannot open data disk %s: %s\n",
                filename, strerror(errno));
    } else if (flock(fd, LOCK_EX | LOCK_NB) < 0) {
        fprintf(stderr, "tug: data disk %s is already in use by another tug "
                "instance (refusing to open it twice).\n", filename);
        close(fd);
        fd = -1;
    }
    return fd;
}

static BlockDevice *tug_block_device_init(tug *t, const char *filename)
{
    BlockDevice *bs = NULL;
    int fd = tug_locked_disk_fd(filename);
    if (fd >= 0) {
        TugBlockFile *bf = mallocz(sizeof(*bf));
        bf->fd = fd;
        bf->nb_sectors = lseek(fd, 0, SEEK_END) / TUG_SECTOR_SIZE;
        bs = mallocz(sizeof(*bs));
        bs->opaque = bf;
        bs->get_sector_count = tug_bf_get_sector_count;
        bs->read_async = tug_bf_read_async;
        bs->write_async = tug_bf_write_async;
        t->blk_fd = fd;
    }
    return bs;
}

/* ------------------------------------------------------------------ console */

static void tug_console_write(void *opaque, const uint8_t *buf, int len)
{
    tug *t = opaque;
    if (t->host.console_out)
        t->host.console_out(t->host.ctx, buf, len);
}

/* drain queued input into the guest console (called from the run loop) */
static int tug_console_read(void *opaque, uint8_t *buf, int len)
{
    tug *t = opaque;
    int n = 0;
    pthread_mutex_lock(&t->in_mtx);
    while (n < len && t->in_head != t->in_tail) {
        buf[n++] = t->in[t->in_head];
        t->in_head = (t->in_head + 1) % TUG_IN_RING;
    }
    pthread_mutex_unlock(&t->in_mtx);
    return n;
}

/* --------------------------------------------------------------- slirp NAT */
#ifdef CONFIG_SLIRP
static Slirp *slirp_state;

static void slirp_write_packet(EthernetDevice *net, const uint8_t *buf, int len)
{
    slirp_input(net->opaque, buf, len);
}
/* called back by the slirp library — must be external symbols */
int slirp_can_output(void *opaque)
{
    EthernetDevice *net = opaque;
    return net->device_can_write_packet(net);
}
void slirp_output(void *opaque, const uint8_t *pkt, int pkt_len)
{
    EthernetDevice *net = opaque;
    net->device_write_packet(net, pkt, pkt_len);
}
static void slirp_select_fill1(EthernetDevice *net, int *pfd_max,
                               fd_set *rfds, fd_set *wfds, fd_set *efds, int *pdelay)
{
    slirp_select_fill(net->opaque, pfd_max, rfds, wfds, efds);
}
static void slirp_select_poll1(EthernetDevice *net,
                               fd_set *rfds, fd_set *wfds, fd_set *efds, int select_ret)
{
    slirp_select_poll(net->opaque, rfds, wfds, efds, (select_ret <= 0));
}
/* user-mode NAT: guest 10.0.2.15, gateway/host 10.0.2.2, DNS 10.0.2.3 */
static EthernetDevice *tug_slirp_open(tug *t)
{
    EthernetDevice *net = mallocz(sizeof(*net));
    struct in_addr net_addr = { .s_addr = htonl(0x0a000200) };
    struct in_addr mask     = { .s_addr = htonl(0xffffff00) };
    struct in_addr host     = { .s_addr = htonl(0x0a000202) };
    struct in_addr dhcp     = { .s_addr = htonl(0x0a00020f) };
    struct in_addr dns      = { .s_addr = htonl(0x0a000203) };
    slirp_state = slirp_init(0, net_addr, mask, host, NULL, "", NULL, dhcp, dns, net);
    net->mac_addr[0] = 0x02; net->mac_addr[1] = 0x00; net->mac_addr[2] = 0x00;
    net->mac_addr[3] = 0x00; net->mac_addr[4] = 0x00; net->mac_addr[5] = 0x01;
    net->opaque = slirp_state;
    net->write_packet = slirp_write_packet;
    net->select_fill  = slirp_select_fill1;
    net->select_poll  = slirp_select_poll1;

    /* host_port:guest_port TCP forwards (e.g. 2222:22 for ssh). Bound to
     * 127.0.0.1 only — these never listen on the network. */
    {
        struct in_addr guest = { .s_addr = htonl(0x0a00020f) }; /* 10.0.2.15 */
        struct in_addr lo    = { .s_addr = htonl(0x7f000001) }; /* 127.0.0.1  */
        int i;
        for (i = 0; i < t->cfg.nforwards; i++) {
            int hp = t->cfg.forwards[i].host_port;
            int gp = t->cfg.forwards[i].guest_port;
            if (slirp_add_hostfwd(slirp_state, 0, lo, hp, guest, gp) < 0)
                fprintf(stderr, "tug: could not forward 127.0.0.1:%d -> guest:%d "
                        "(port in use?)\n", hp, gp);
            else
                fprintf(stderr, "tug: forwarding 127.0.0.1:%d -> guest:%d\n", hp, gp);
        }
    }
    return net;
}
#endif /* CONFIG_SLIRP */

/* ------------------------------------------------------------------ run loop */

static int tug_resize_taken(tug *t, int *cols, int *rows)
{
    int pending;
    pthread_mutex_lock(&t->in_mtx);
    pending = t->resize_pending;
    *cols = t->cols;
    *rows = t->rows;
    t->resize_pending = 0;
    pthread_mutex_unlock(&t->in_mtx);
    return pending;
}

static int tug_power_taken(tug *t)
{
    int pending;
    pthread_mutex_lock(&t->in_mtx);
    pending = t->power_pending;
    t->power_pending = 0;
    pthread_mutex_unlock(&t->in_mtx);
    return pending;
}

static void tug_step(tug *t)
{
    VirtMachine *m = t->vm;
    fd_set rfds, wfds, efds;
    int fd_max, ret, delay;
    struct timeval tv;

    delay = virt_machine_get_sleep_duration(m, MAX_SLEEP_TIME);
    FD_ZERO(&rfds); FD_ZERO(&wfds); FD_ZERO(&efds);
    fd_max = -1;

    /* feed any queued input + apply a pending resize when the guest can take it */
    if (m->console_dev && virtio_console_can_write_data(m->console_dev)) {
        int cols, rows;
        if (tug_resize_taken(t, &cols, &rows))
            virtio_console_resize_event(m->console_dev, cols, rows);
        uint8_t buf[128];
        int len = virtio_console_get_write_len(m->console_dev);
        len = min_int(len, (int)sizeof(buf));
        len = tug_console_read(t, buf, len);
        if (len > 0)
            virtio_console_write_data(m->console_dev, buf, len);
    }
#ifdef CONFIG_SLIRP
    if (m->net)
        m->net->select_fill(m->net, &fd_max, &rfds, &wfds, &efds, &delay);
#endif
    tv.tv_sec = delay / 1000;
    tv.tv_usec = (delay % 1000) * 1000;
    ret = select(fd_max + 1, &rfds, &wfds, &efds, &tv);
#ifdef CONFIG_SLIRP
    if (m->net)
        m->net->select_poll(m->net, &rfds, &wfds, &efds, ret);
#else
    (void)ret;
#endif
    if (tug_power_taken(t)) {
        vm_send_key_event(m, TRUE, TUG_KEY_POWER);
        vm_send_key_event(m, FALSE, TUG_KEY_POWER);
    }
    virt_machine_interp(m, MAX_EXEC_CYCLE);
}

/* ------------------------------------------------------------------ poweroff */

static void tug_on_poweroff(void)
{
    if (g_current) {
        g_current->powered_off = 1;
        g_current->exit_status = 0;
    }
}

/* ------------------------------------------------------------------ public API */

/* Free only the strings tug_new strdup'd into the (stack) VirtMachineParams.
 * NOT virt_machine_free_config(): that also frees p->files[].buf, which here
 * alias the caller-owned settings->bios/kernel/initrd. virt_machine_init() does
 * not retain these (upstream frees its config right after init), so calling this
 * is safe on both the success and error paths. */
static void tug_free_params(VirtMachineParams *p)
{
    free(p->machine_name);
    free(p->cmdline);
    free(p->tab_eth[0].driver);
    free(p->tab_fs[0].tag);
    free(p->input_device);
}

static tug *tug_alloc(const tug_settings *settings, const tug_host *host)
{
    tug *t = mallocz(sizeof(*t));
    t->host = *host;
    t->cfg  = *settings;
    pthread_mutex_init(&t->in_mtx, NULL);
    t->blk_fd = -1;
    t->cols = 80;
    t->rows = 25;
    t->resize_pending = 1;
    return t;
}

static void tug_params_init(VirtMachineParams *p, tug *t)
{
    const tug_settings *settings = &t->cfg;
    CharacterDevice *dev = mallocz(sizeof(*dev));
    memset(p, 0, sizeof(*p));
    p->vmc = &riscv_machine_class;
    p->machine_name = strdup("riscv64");
    p->vmc->virt_machine_set_defaults(p);
    p->ram_size = (uint64_t)(settings->ram_mb > 0 ? settings->ram_mb : 256) << 20;
    p->rtc_real_time = TRUE;
    p->input_device = strdup("virtio");
    p->files[VM_FILE_BIOS].buf   = (uint8_t *)settings->bios;
    p->files[VM_FILE_BIOS].len   = settings->bios_len;
    p->files[VM_FILE_KERNEL].buf = (uint8_t *)settings->kernel;
    p->files[VM_FILE_KERNEL].len = settings->kernel_len;
    if (settings->initrd && settings->initrd_len > 0) {
        p->files[VM_FILE_INITRD].buf = (uint8_t *)settings->initrd;
        p->files[VM_FILE_INITRD].len = settings->initrd_len;
    }
    vm_add_cmdline(p, settings->cmdline ? settings->cmdline
                                        : "console=hvc0 virtio_net.napi_tx=false");
    dev->opaque = t;
    dev->write_data = tug_console_write;
    dev->read_data  = tug_console_read;
    p->console = dev;
    t->console = dev;
#ifdef CONFIG_SLIRP
    if (settings->open) {
        p->tab_eth[0].driver = strdup("user");
        p->tab_eth[0].net = tug_slirp_open(t);
        t->net = p->tab_eth[0].net;
        p->eth_count = p->tab_eth[0].net ? 1 : 0;
        slirp_set_host_loopback(slirp_state, 1);
    }
#endif
}

static int path_under(const char *path, const char *top)
{
    size_t n = strlen(top);
    return strncmp(path, top, n) == 0 &&
           (path[n] == '/' || path[n] == '\0' || strcmp(top, "/") == 0);
}

int tug_share_larger(const char *dir)
{
    char real[PATH_MAX], cwd[PATH_MAX], home[PATH_MAX];
    const char *h = getenv("HOME");
    int known = dir && realpath(dir, real) && getcwd(cwd, sizeof(cwd)) &&
                realpath(cwd, cwd);
    int is_home = known && h && realpath(h, home) && strcmp(real, home) == 0;
    return !known || strcmp(real, "/") == 0 || is_home ||
           !path_under(real, cwd);
}

static int tug_share_attach(VirtMachineParams *p, const char *dir)
{
    FSDevice *fs = dir ? fs_disk_init(dir) : NULL;
    if (fs) {
        fs_disk_set_walled(fs, 1);
        p->tab_fs[0].fs_dev = fs;
        p->tab_fs[0].tag = strdup("tugshare");
        p->fs_count = 1;
    } else if (dir) {
        fprintf(stderr, "tug: share dir '%s' must be an existing directory\n",
                dir);
    }
    return dir && !fs ? -1 : 0;
}

static int tug_disk_attach(tug *t, VirtMachineParams *p, const char *path)
{
    int wanted = path && path[0];
    BlockDevice *blk = wanted ? tug_block_device_init(t, path) : NULL;
    if (blk) {
        p->tab_drive[0].block_dev = blk;
        p->drive_count = 1;
    }
    return wanted && !blk ? -1 : 0;
}

static VirtMachine *tug_machine_init(tug *t, VirtMachineParams *p)
{
    VirtMachine *vm;
    g_current = t;
    tug_poweroff_hook = tug_on_poweroff;
    vm = virt_machine_init(p);
    if (vm) {
        if (vm->net)
            vm->net->device_set_carrier(vm->net, TRUE);
    } else {
        fprintf(stderr, "tug: virt_machine_init failed\n");
        g_current = NULL;
        tug_poweroff_hook = NULL;
        if (t->blk_fd >= 0) close(t->blk_fd);
    }
    return vm;
}

static void tug_devices_freed(tug *t)
{
    if (t->fs) {
        t->fs->fs_end(t->fs);
        free(t->fs);
    }
    if (t->blk) {
        free(t->blk->opaque);
        free(t->blk);
    }
#ifdef CONFIG_SLIRP
    if (t->net) {
        slirp_cleanup(t->net->opaque);
        slirp_state = NULL;
        free(t->net);
    }
#endif
    free(t->console);
    pthread_mutex_destroy(&t->in_mtx);
    free(t);
}

tug *tug_new(const tug_settings *settings, const tug_host *host)
{
    VirtMachineParams params, *p = &params;
    tug *t = NULL;
    int closed = settings && !settings->open && settings->nforwards > 0;
    int larger = settings && settings->share_dir &&
                 !settings->share_confirmed &&
                 tug_share_larger(settings->share_dir);
    if (closed) {
        fprintf(stderr, "tug: a forward needs the network of the open mode "
                "(-o)\n");
    }
    if (larger) {
        fprintf(stderr, "tug: share %s is outside the working folder; "
                "the person at the keyboard must confirm it (-o)\n",
                settings->share_dir);
    }
    if (settings && host && settings->bios && settings->kernel && !closed &&
        !larger) {
        t = tug_alloc(settings, host);
        tug_params_init(p, t);
        if (tug_share_attach(p, settings->share_dir) == 0 &&
            tug_disk_attach(t, p, settings->disk_path) == 0)
            t->vm = tug_machine_init(t, p);
        t->fs  = p->tab_fs[0].fs_dev;
        t->blk = p->tab_drive[0].block_dev;
        tug_free_params(p);
        if (!t->vm) {
            tug_devices_freed(t);
            t = NULL;
        }
    }
    return t;
}

static int tug_running(const tug *t, long long left)
{
    return !t->powered_off && !t->stop_flag &&
           (t->cfg.budget <= 0 || left > 0);
}

int tug_run(tug *t)
{
    int status = -1;
    if (t) {
        long long left = t->cfg.budget;
        while (tug_running(t, left)) {
            tug_step(t);
            left--;
        }
        if (!t->powered_off && !t->stop_flag)
            t->exit_status = TUG_EXIT_BUDGET;
        if (t->host.exited)
            t->host.exited(t->host.ctx, t->exit_status);
        status = t->exit_status;
    }
    return status;
}

int tug_input(tug *t, const uint8_t *data, int len)
{
    int i = 0;
    if (t && data && len > 0) {
        pthread_mutex_lock(&t->in_mtx);
        while (i < len && (t->in_tail + 1) % TUG_IN_RING != t->in_head) {
            t->in[t->in_tail] = data[i++];
            t->in_tail = (t->in_tail + 1) % TUG_IN_RING;
        }
        pthread_mutex_unlock(&t->in_mtx);
    }
    return i;
}

void tug_resize(tug *t, int cols, int rows)
{
    if (t && cols >= 4 && rows >= 4) {
        pthread_mutex_lock(&t->in_mtx);
        t->cols = cols;
        t->rows = rows;
        t->resize_pending = 1;
        pthread_mutex_unlock(&t->in_mtx);
    }
}

void tug_power_button(tug *t)
{
    if (t) {
        pthread_mutex_lock(&t->in_mtx);
        t->power_pending = 1;
        pthread_mutex_unlock(&t->in_mtx);
    }
}

void tug_stop(tug *t)
{
    if (t)
        t->stop_flag = 1;
}

void tug_free(tug *t)
{
    if (t) {
        if (t->blk_fd >= 0) {
            fsync(t->blk_fd);
            close(t->blk_fd);
            t->blk_fd = -1;
        }
        if (g_current == t) {
            g_current = NULL;
            tug_poweroff_hook = NULL;
        }
        virt_machine_end(t->vm);
        tug_devices_freed(t);
    }
}
