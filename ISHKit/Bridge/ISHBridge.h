// A small C interface to iSH's kernel for agentios. iSH's own headers are only included in the
// implementation, so nothing here depends on them.
//
// The kernel is a singleton: boot it once per process. Calls that create processes touch iSH's
// thread-local `current` task, so they must not run concurrently: call them from one serial queue.

#ifndef ISH_BRIDGE_H
#define ISH_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Unpacks a root filesystem archive (.tar.gz) into `root_dir`, which gets `data/` and `meta.db`.
/// `progress` (may be NULL) is called with 0…1. Returns 0, or -1 with a message in `error`.
int ish_import_rootfs(const char *archive_path, const char *root_dir,
                      void (*progress)(void *context, double fraction), void *context,
                      char *error, size_t error_size);

/// Boots the kernel on the root in `root_dir` (`data/` + `meta.db`), mounts `projects_dir` (a
/// folder on the device) at `/projects`, writes `/etc/inittab` with `inittab` when not NULL, and
/// starts `/sbin/init` as pid 1. `temp_dir` holds Unix socket files (NULL keeps iSH's default).
/// Returns 0 or a negative Linux errno; `error` gets a message.
int ish_boot(const char *root_dir, const char *projects_dir, const char *inittab, const char *temp_dir,
             char *error, size_t error_size);

/// Whether `ish_boot` succeeded.
bool ish_is_booted(void);

/// Called when a child of init exits. `status` is a wait status: exit code in bits 8–15, or the
/// signal number in the low 7 bits. Runs on the exiting task's thread with iSH's process lock
/// held: return quickly and don't call back into the kernel.
typedef void (*ish_exit_callback)(int pid, int status, void *context);
void ish_set_exit_callback(ish_exit_callback callback, void *context);

/// Rewrites `/etc/resolv.conf` from the device's DNS settings (call when the network changes).
void ish_update_dns(void);

/// Starts `argv` (NULL-terminated, `argv[0]` is the program's path) as a new child of init in its
/// own session and process group, with stdin, stdout and stderr connected to the given host file
/// descriptors. The kernel takes ownership of those descriptors and closes them when the
/// process (and anything that inherited them) is done; on failure they are left open.
/// Returns 0 and sets `pid_out`, or a negative Linux errno.
int ish_spawn(const char *const *argv, const char *const *envp,
              int stdin_fd, int stdout_fd, int stderr_fd, int *pid_out);

/// Sends `signal` to every process in the process group `pgid`. Returns 0 or a negative errno.
int ish_kill_group(int pgid, int signal);

/// A pseudo-terminal session: a program whose stdio is a pty the app reads and writes.
typedef struct ish_pty ish_pty;

/// Called with terminal output, on the writing task's thread. Copy the bytes; don't block.
typedef void (*ish_pty_output_callback)(const char *bytes, size_t length, void *context);

/// Starts `argv` on a new pty sized `cols`×`rows`. Returns NULL with `error_out` set to a negative
/// errno on failure. `context` is passed to `output` until `ish_pty_close`.
ish_pty *ish_pty_spawn(const char *const *argv, const char *const *envp, int cols, int rows,
                       ish_pty_output_callback output, void *context, int *pid_out, int *error_out);

/// Types `bytes` into the terminal.
void ish_pty_write(ish_pty *pty, const char *bytes, size_t length);

/// Tells the program the terminal's new size.
void ish_pty_resize(ish_pty *pty, int cols, int rows);

/// Hangs up the terminal (its programs get SIGHUP) and frees it. Output stops before this returns.
void ish_pty_close(ish_pty *pty);

#ifdef __cplusplus
}
#endif

#endif
