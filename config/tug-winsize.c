#include <fcntl.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <termios.h>
#include <unistd.h>
#include <linux/vm_sockets.h>

static int listener_bound(void) {
    int s = socket(AF_VSOCK, SOCK_STREAM, 0);
    struct sockaddr_vm a;
    memset(&a, 0, sizeof a);
    a.svm_family = AF_VSOCK;
    a.svm_cid    = VMADDR_CID_ANY;
    a.svm_port   = 5000;
    bool ready = s >= 0 &&
                 bind(s, (struct sockaddr *)&a, sizeof a) == 0 &&
                 listen(s, 4) == 0;
    if (!ready && s >= 0) { close(s); }
    return ready ? s : -1;
}

static int terminal_opened(void) {
    int t = open("/dev/hvc0", O_RDWR | O_NOCTTY);
    if (t < 0) { t = open("/dev/console", O_RDWR | O_NOCTTY); }
    return t;
}

static bool size_applied(int c) {
    char    b[64] = {0};
    int     cols  = 0;
    int     rows  = 0;
    ssize_t n     = read(c, b, sizeof b - 1);
    bool valid = n > 0 && sscanf(b, "%d %d", &cols, &rows) == 2 &&
                 cols > 0 && rows > 0;
    int t = valid ? terminal_opened() : -1;
    if (t >= 0) {
        struct winsize w;
        memset(&w, 0, sizeof w);
        w.ws_col = (unsigned short)cols;
        w.ws_row = (unsigned short)rows;
        ioctl(t, TIOCSWINSZ, &w);
        close(t);
    }
    return t >= 0;
}

int main(void) {
    int s = listener_bound();
    while (s >= 0) {
        int c = accept(s, NULL, NULL);
        if (c >= 0) {
            size_applied(c);
            close(c);
        }
    }
    return 1;
}
