#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/stat.h>

#include "cutils.h"
#include "fs.h"
#include "tug_fs_test.h"

struct tree {
    char root[256];
    char share[300];
    char outside[300];
};

static int file_put(const char * dir, const char * name, const char * text) {
    char path[512];
    int  fd;
    int  put;
    snprintf(path, sizeof(path), "%s/%s", dir, name);
    fd  = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    put = fd >= 0 && write(fd, text, strlen(text)) == (ssize_t)strlen(text);
    if (fd >= 0) { close(fd); }
    return put;
}

static int file_present(const char * dir, const char * name) {
    char        path[512];
    struct stat st;
    snprintf(path, sizeof(path), "%s/%s", dir, name);
    return lstat(path, &st) == 0;
}

static int tree_made(struct tree * t) {
    char link[512];
    int  made;
    mkdir("tmp", 0755);
    snprintf(t->root, sizeof(t->root), "tmp/fswall-XXXXXX");
    made = mkdtemp(t->root) != NULL;
    snprintf(t->share, sizeof(t->share), "%s/share", t->root);
    snprintf(t->outside, sizeof(t->outside), "%s/outside", t->root);
    made = made && mkdir(t->share, 0755) == 0 &&
           mkdir(t->outside, 0755) == 0;
    snprintf(link, sizeof(link), "%s/d", t->share);
    made = made && mkdir(link, 0755) == 0 &&
           file_put(t->outside, "secret.txt", "SECRET") &&
           file_put(t->outside, "f", "OUTSIDE-F") &&
           file_put(link, "f", "INSIDE");
    snprintf(link, sizeof(link), "%s/hostlink", t->share);
    made = made && symlink("../outside", link) == 0;
    snprintf(link, sizeof(link), "%s/hostfilelink", t->share);
    made = made && symlink("../outside/secret.txt", link) == 0;
    return made;
}

static FSFile * walked(FSDevice * fs, FSFile * root, int n, char ** names,
                       int * got) {
    FSQID    qids[8];
    FSFile * f = NULL;
    *got = fs->fs_walk(fs, &f, qids, root, n, names);
    return f;
}

static int read_text(FSDevice * fs, FSFile * f, char * buf, int size) {
    FSQID qid;
    int   n = fs->fs_open(fs, &qid, f, P9_O_RDONLY, NULL, NULL) == 0 ?
              fs->fs_read(fs, f, 0, (uint8_t *)buf, size - 1) : -1;
    buf[n > 0 ? n : 0] = '\0';
    return n;
}

static int verdict(const char * name, int passed, const char * detail) {
    printf("TEST %s: %s, %s\n", name, passed ? "PASS" : "FAIL", detail);
    return passed;
}

static int dotdot_refused(FSDevice * fs, FSFile * root) {
    char *   names[] = { ".." };
    char *   slash[] = { "../outside" };
    int      a;
    int      b;
    FSFile * fa = walked(fs, root, 1, names, &a);
    FSFile * fb = walked(fs, root, 1, slash, &b);
    char     detail[96];
    fs->fs_delete(fs, fa);
    fs->fs_delete(fs, fb);
    snprintf(detail, sizeof(detail), "walk of .. took %d, of ../outside "
             "took %d", a, b);
    return verdict("fs-dotdot", a == 0 && b == 0, detail);
}

static int host_link_refused(FSDevice * fs, FSFile * root) {
    char *   names[] = { "hostlink", "secret.txt" };
    char     text[64] = "";
    int      got;
    FSFile * f = walked(fs, root, 2, names, &got);
    int      n = got == 2 ? read_text(fs, f, text, sizeof(text)) : -1;
    char     detail[128];
    fs->fs_delete(fs, f);
    snprintf(detail, sizeof(detail), "walk took %d of 2, read %d bytes "
             "\"%s\"", got, n, text);
    return verdict("fs-host-link", got < 2 && strstr(text, "SECRET") == NULL,
                   detail);
}

static int guest_link_refused(FSDevice * fs, FSFile * root,
                              const struct tree * t) {
    FSQID    qid;
    char *   names[] = { "glink" };
    int      made = fs->fs_symlink(fs, &qid, root, "glink", "../outside",
                                   0) == 0;
    int      got;
    FSFile * f = walked(fs, root, 1, names, &got);
    int      created = got == 1 &&
                       fs->fs_create(fs, &qid, f, "planted", P9_O_RDWR,
                                     0644, 0) == 0;
    int      out = file_present(t->outside, "planted");
    char     detail[128];
    fs->fs_delete(fs, f);
    snprintf(detail, sizeof(detail), "symlink made %d, create through it "
             "%d, file outside %d", made, created, out);
    return verdict("fs-guest-link", !created && !out, detail);
}

static int rename_refused(FSDevice * fs, FSFile * root,
                          const struct tree * t) {
    FSQID    qid;
    char *   d[] = { "d" };
    char *   df[] = { "d", "f" };
    char     before[64] = "";
    char     after[64] = "";
    int      got;
    int      got_f;
    FSFile * fd = walked(fs, root, 1, d, &got);
    FSFile * ff = walked(fs, root, 2, df, &got_f);
    int      n1 = read_text(fs, ff, before, sizeof(before));
    int      moved = fs->fs_renameat(fs, root, "d", root, "d2") == 0 &&
                     fs->fs_symlink(fs, &qid, root, "d", "../outside",
                                    0) == 0;
    int      created = fs->fs_create(fs, &qid, fd, "planted2", P9_O_RDWR,
                                     0644, 0) == 0;
    int      n2 = read_text(fs, ff, after, sizeof(after));
    int      out = file_present(t->outside, "planted2");
    char     detail[192];
    fs->fs_delete(fs, fd);
    fs->fs_delete(fs, ff);
    snprintf(detail, sizeof(detail), "moved %d, read before %d \"%s\", "
             "create in old fid %d, file outside %d, reopen %d \"%s\"",
             moved, n1, before, created, out, n2, after);
    return verdict("fs-rename", moved && !created && !out &&
                   strstr(after, "OUTSIDE") == NULL, detail);
}

static int hard_link_refused(FSDevice * fs, FSFile * root) {
    char *   names[] = { "hostfilelink" };
    char *   hl[] = { "hl" };
    char     text[64] = "";
    int      got;
    int      got_hl;
    FSFile * f = walked(fs, root, 1, names, &got);
    int      linked = got == 1 && fs->fs_link(fs, root, f, "hl") == 0;
    FSFile * h = walked(fs, root, 1, hl, &got_hl);
    int      n = got_hl == 1 ? read_text(fs, h, text, sizeof(text)) : -1;
    char     detail[128];
    fs->fs_delete(fs, f);
    fs->fs_delete(fs, h);
    snprintf(detail, sizeof(detail), "hard link made %d, read through it "
             "%d bytes \"%s\"", linked, n, text);
    return verdict("fs-hard-link", strstr(text, "SECRET") == NULL, detail);
}

static int chosen(const char * only, const char * prefix) {
    return only == NULL || strncmp(only, prefix, strlen(prefix)) == 0;
}

int fs_wall_tests(const char * only, int * count) {
    struct tree t;
    FSQID       qid;
    FSFile *    root   = NULL;
    FSDevice *  fs     = NULL;
    int         passed = 0;
    if (chosen(only, "fs-") && tree_made(&t)) {
        fs = fs_disk_init(t.share);
    }
    if (fs && fs->fs_attach(fs, &root, &qid, 0, "root", "") == 0) {
        passed += dotdot_refused(fs, root);
        passed += host_link_refused(fs, root);
        passed += guest_link_refused(fs, root, &t);
        passed += hard_link_refused(fs, root);
        passed += rename_refused(fs, root, &t);
        *count += 5;
        fs->fs_delete(fs, root);
    }
    if (fs) {
        fs->fs_end(fs);
        free(fs);
    }
    return passed;
}
