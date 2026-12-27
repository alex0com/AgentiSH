// agentios's bridge to iSH's kernel. Boot, the console and the pty driver follow iSH's
// app/AppDelegate.m, app/Terminal.m and app/TerminalViewController.m; spawning with host pipes
// follows create_piped_stdio in kernel/init.c.

#include <arpa/inet.h>
#include <errno.h>
#include <netdb.h>
#include <os/log.h>
#include <pthread.h>
#include <resolv.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "ISHBridge.h"

#include "debug.h"
#include "fs/devices.h"
#include "fs/fd.h"
#include "fs/path.h"
#include "fs/real.h"
#include "fs/sock.h"
#include "fs/tty.h"
#include "kernel/calls.h"
#include "kernel/fs.h"
#include "kernel/init.h"
#include "kernel/signal.h"
#include "kernel/task.h"
#include "tools/fakefs.h"

static os_log_t ish_log(void) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ log = os_log_create("local.agentios.app", "ish"); });
    return log;
}

// MARK: Task threads

// iSH interrupts a task blocked in a host call (nanosleep, read…) with SIGUSR1, for example to
// kill it. A new task's thread inherits the creating thread's signal mask, and the app creates
// tasks from GCD and Swift concurrency threads, which block signals. Unblock SIGUSR1 while the
// thread is created so every task (and everything it forks) can be interrupted.
static void start_task(struct task *task) {
    sigset_t unblock, old;
    sigemptyset(&unblock);
    sigaddset(&unblock, SIGUSR1);
    pthread_sigmask(SIG_UNBLOCK, &unblock, &old);
    task_start(task);
    pthread_sigmask(SIG_SETMASK, &old, NULL);
}

// MARK: Root filesystem

struct import_progress {
    void (*callback)(void *context, double fraction);
    void *context;
};

static void import_progress_callback(void *cookie, double progress, const char *message, bool *cancel_out) {
    struct import_progress *p = cookie;
    if (p->callback != NULL)
        p->callback(p->context, progress);
    *cancel_out = false;
}

int ish_import_rootfs(const char *archive_path, const char *root_dir,
                      void (*progress)(void *context, double fraction), void *context,
                      char *error, size_t error_size) {
    struct import_progress p = {progress, context};
    struct fakefsify_error err = {0};
    if (!fakefs_import(archive_path, root_dir, &err, (struct progress) {&p, import_progress_callback})) {
        snprintf(error, error_size, "%s (line %d, code %d)", err.message ? err.message : "import failed", err.line, err.code);
        free(err.message);
        return -1;
    }
    return 0;
}

// MARK: Exits

static ish_exit_callback exit_callback;
static void *exit_callback_context;

void ish_set_exit_callback(ish_exit_callback callback, void *context) {
    exit_callback_context = context;
    exit_callback = callback;
}

// Called with pids_lock held, on the exiting task's thread.
static void bridge_handle_exit(struct task *task, int status) {
    // Report children of init: processes the app started, and orphans init adopted.
    if (task->parent == NULL || task->parent->pid != 1)
        return;
    if (exit_callback != NULL)
        exit_callback(task->pid, status, exit_callback_context);
}

static void bridge_handle_die(const char *message) {
    os_log_fault(ish_log(), "iSH kernel died: %{public}s", message);
    abort();
}

// MARK: Console

// pid 1's console. Nothing reads it, so its output only goes to the log.
static int console_write(struct tty *tty, const void *buf, size_t len, bool blocking) {
    os_log_debug(ish_log(), "console: %{public}.*s", (int) len, (const char *) buf);
    return (int) len;
}

static struct tty_driver_ops console_ops = {
    .write = console_write,
};
DEFINE_TTY_DRIVER(bridge_console_driver, &console_ops, TTY_CONSOLE_MAJOR, 64);

// MARK: Boot

static bool booted = false;

static int write_guest_file(const char *path, const char *text) {
    struct fd *fd = generic_open(path, O_WRONLY_ | O_CREAT_ | O_TRUNC_, 0644);
    if (IS_ERR(fd))
        return (int) PTR_ERR(fd);
    ssize_t written = fd->ops->write(fd, text, strlen(text));
    fd_close(fd);
    return written < 0 ? (int) written : 0;
}

static void write_resolv_conf(void) {
    struct __res_state res;
    if (res_ninit(&res) != 0)
        return;
    char conf[4096] = "";
    size_t used = 0;
    if (res.dnsrch[0] != NULL) {
        used += snprintf(conf + used, sizeof(conf) - used, "search");
        for (int i = 0; res.dnsrch[i] != NULL && used < sizeof(conf); i++)
            used += snprintf(conf + used, sizeof(conf) - used, " %s", res.dnsrch[i]);
        if (used < sizeof(conf))
            used += snprintf(conf + used, sizeof(conf) - used, "\n");
    }
    union res_sockaddr_union servers[NI_MAXSERV];
    int count = res_getservers(&res, servers, NI_MAXSERV);
    char address[NI_MAXHOST];
    for (int i = 0; i < count && used < sizeof(conf); i++) {
        if (servers[i].sin.sin_len == 0)
            continue;
        if (getnameinfo((struct sockaddr *) &servers[i].sin, servers[i].sin.sin_len, address, sizeof(address), NULL, 0, NI_NUMERICHOST) != 0)
            continue;
        used += snprintf(conf + used, sizeof(conf) - used, "nameserver %s\n", address);
    }
    res_ndestroy(&res);
    if (used == 0)
        return;
    write_guest_file("/etc/resolv.conf", conf);
}

void ish_update_dns(void) {
    if (!booted)
        return;
    struct task *old = current;
    current = pid_get_task(1);
    if (current != NULL)
        write_resolv_conf();
    current = old;
}

bool ish_is_booted(void) {
    return booted;
}

#define FAIL(code, ...) do { snprintf(error, error_size, __VA_ARGS__); return (code); } while (0)

int ish_boot(const char *root_dir, const char *projects_dir, const char *inittab, const char *temp_dir,
             char *error, size_t error_size) {
    if (booted)
        return 0;
    char data[MAX_PATH];
    snprintf(data, sizeof(data), "%s/data", root_dir);
    int err = mount_root(&fakefs, data);
    if (err < 0)
        FAIL(err, "Couldn't mount the root filesystem (%d).", err);

    // Needs to happen before the mknod calls below: they need a current task.
    err = become_first_process();
    if (err < 0)
        FAIL(err, "Couldn't create the first process (%d).", err);
    create_some_device_nodes();
    generic_setattrat(AT_PWD, "/", (struct attr) {.type = attr_mode, .mode = 0755}, false);

    do_mount(&procfs, "proc", "/proc", "", 0);
    do_mount(&devptsfs, "devpts", "/dev/pts", "", 0);

    // The app's projects folder, shared with the file tools and the Files app.
    generic_mkdirat(AT_PWD, "/projects", 0755);
    err = do_mount(&realfs, projects_dir, "/projects", "", 0);
    if (err < 0)
        FAIL(err, "Couldn't mount the projects folder (%d).", err);

    if (inittab != NULL)
        write_guest_file("/etc/inittab", inittab);
    write_resolv_conf();

    exit_hook = bridge_handle_exit;
    die_handler = bridge_handle_die;
    if (temp_dir != NULL) {
        static char socket_prefix[MAX_PATH];
        snprintf(socket_prefix, sizeof(socket_prefix), "%s/ishsock", temp_dir);
        sock_tmp_prefix = socket_prefix;
    }
    extern const char *uname_hostname_override;
    uname_hostname_override = "iphone";

    tty_drivers[TTY_CONSOLE_MAJOR] = &bridge_console_driver;
    set_console_device(TTY_CONSOLE_MAJOR, 1);
    err = create_stdio("/dev/console", TTY_CONSOLE_MAJOR, 1);
    if (err < 0)
        FAIL(err, "Couldn't open the console (%d).", err);

    static const char init_argv[] = "/sbin/init\0";
    static const char init_envp[] = "TERM=dumb\0";
    err = do_execve("/sbin/init", 1, init_argv, init_envp);
    if (err < 0)
        FAIL(err, "Couldn't start /sbin/init (%d).", err);
    start_task(current);
    current = NULL;
    booted = true;
    return 0;
}

// MARK: Processes

// do_execve takes NUL-separated strings ending with an extra NUL.
static char *pack_strings(const char *const *strings, size_t *count_out) {
    size_t size = 1;
    size_t count = 0;
    for (; strings != NULL && strings[count] != NULL; count++)
        size += strlen(strings[count]) + 1;
    char *packed = calloc(size + 1, 1);
    if (packed == NULL)
        return NULL;
    char *p = packed;
    for (size_t i = 0; i < count; i++) {
        size_t length = strlen(strings[i]);
        memcpy(p, strings[i], length);
        p += length + 1;
    }
    if (count_out != NULL)
        *count_out = count;
    return packed;
}

// A guest file descriptor that reads and writes a host descriptor (create_piped_stdio does this
// for the host's own stdio).
static struct fd *fd_for_host_descriptor(int host_fd) {
    struct fd *fd = adhoc_fd_create(&realfs_fdops);
    if (fd == NULL)
        return NULL;
    fd->real_fd = host_fd;
    fd->dir = NULL;
    return fd;
}

static int exec_current(const char *const *argv, const char *const *envp, int *pid_out) {
    size_t argc = 0;
    char *packed_argv = pack_strings(argv, &argc);
    char *packed_envp = pack_strings(envp, NULL);
    int err = _ENOMEM;
    if (packed_argv != NULL && packed_envp != NULL && argc > 0)
        err = do_execve(argv[0], argc, packed_argv, packed_envp);
    free(packed_argv);
    free(packed_envp);
    if (err < 0)
        return err;
    *pid_out = current->pid;
    start_task(current);
    return 0;
}

int ish_spawn(const char *const *argv, const char *const *envp,
              int stdin_fd, int stdout_fd, int stderr_fd, int *pid_out) {
    if (!booted)
        return _ENODEV;
    // A new child of init is the leader of its own session and process group (construct_task
    // calls task_setsid), so ish_kill_group(pid) stops everything it starts.
    int err = become_new_init_child();
    if (err < 0)
        return err;
    int host_fds[3] = {stdin_fd, stdout_fd, stderr_fd};
    for (int i = 0; i < 3; i++) {
        struct fd *fd = fd_for_host_descriptor(host_fds[i]);
        if (fd == NULL) {
            current = NULL;
            return _ENOMEM;
        }
        current->files->files[i] = fd;
    }
    err = exec_current(argv, envp, pid_out);
    current = NULL;
    return err;
}

int ish_kill_group(int pgid, int signal) {
    if (!booted)
        return _ENODEV;
    return send_group_signal(pgid, signal, SIGINFO_NIL);
}

// MARK: Pseudo-terminals

struct ish_pty {
    struct tty *tty;
    ish_pty_output_callback output;
    void *context;
};

// Set while pty_open_fake runs, so the driver's init can attach the session (spawns are serial).
static struct ish_pty *pending_pty;

static int pty_init(struct tty *tty) {
    tty->data = pending_pty;
    return 0;
}

// Called with tty->lock held; ish_pty_close clears tty->data under the same lock.
static int pty_write(struct tty *tty, const void *buf, size_t len, bool blocking) {
    struct ish_pty *pty = tty->data;
    if (pty != NULL && pty->output != NULL)
        pty->output(buf, len, pty->context);
    return (int) len;
}

static void pty_cleanup(struct tty *tty) {
    tty->data = NULL;
}

static struct tty_driver_ops pty_ops = {
    .init = pty_init,
    .write = pty_write,
    .cleanup = pty_cleanup,
};
// Not declared with DEFINE_TTY_DRIVER: pty_open_fake fills in its table.
static struct tty_driver bridge_pty_driver = {.ops = &pty_ops};

ish_pty *ish_pty_spawn(const char *const *argv, const char *const *envp, int cols, int rows,
                       ish_pty_output_callback output, void *context, int *pid_out, int *error_out) {
    *error_out = 0;
    if (!booted) {
        *error_out = _ENODEV;
        return NULL;
    }
    struct ish_pty *pty = calloc(1, sizeof(*pty));
    if (pty == NULL) {
        *error_out = _ENOMEM;
        return NULL;
    }
    pty->output = output;
    pty->context = context;

    int err = become_new_init_child();
    if (err < 0) {
        free(pty);
        *error_out = err;
        return NULL;
    }
    pending_pty = pty;
    struct tty *tty = pty_open_fake(&bridge_pty_driver);
    pending_pty = NULL;
    if (IS_ERR(tty)) {
        current = NULL;
        free(pty);
        *error_out = (int) PTR_ERR(tty);
        return NULL;
    }
    // pty_open_fake returns the tty with a reference, which the session keeps until
    // ish_pty_close, so writing input is safe even after the program exits.
    pty->tty = tty;
    lock(&tty->lock);
    tty_set_winsize(tty, (struct winsize_) {.col = cols, .row = rows});
    unlock(&tty->lock);

    char path[64];
    snprintf(path, sizeof(path), "/dev/pts/%d", tty->num);
    err = create_stdio(path, TTY_PSEUDO_SLAVE_MAJOR, tty->num);
    if (err == 0)
        err = exec_current(argv, envp, pid_out);
    current = NULL;
    if (err < 0) {
        ish_pty_close(pty);
        *error_out = err;
        return NULL;
    }
    return pty;
}

void ish_pty_write(ish_pty *pty, const char *bytes, size_t length) {
    if (pty == NULL || pty->tty == NULL)
        return;
    tty_input(pty->tty, bytes, length, false);
}

void ish_pty_resize(ish_pty *pty, int cols, int rows) {
    if (pty == NULL || pty->tty == NULL)
        return;
    lock(&pty->tty->lock);
    tty_set_winsize(pty->tty, (struct winsize_) {.col = cols, .row = rows});
    unlock(&pty->tty->lock);
}

void ish_pty_close(ish_pty *pty) {
    if (pty == NULL)
        return;
    struct tty *tty = pty->tty;
    if (tty != NULL) {
        lock(&tty->lock);
        tty->data = NULL;
        tty_hangup(tty);
        unlock(&tty->lock);
        lock(&ttys_lock);
        tty_release(tty);
        unlock(&ttys_lock);
    }
    free(pty);
}
