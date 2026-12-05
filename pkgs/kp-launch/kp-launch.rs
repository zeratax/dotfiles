// Starts one Python service and stays its parent, so KeePassXC (with
// keepassxc#13610) can remember the service as "python3 started by this
// launcher, started by systemd" instead of by the interpreter, which every
// Python script shares. The command line is compiled in (argv.rs) and our
// own argv is ignored, so each launcher only ever runs its one service.
// Linked statically, so LD_PRELOAD and friends can't act on it before the
// environment is scrubbed.
use std::ffi::{c_int, c_long, c_ulong};
use std::fs::File;
use std::os::fd::{AsRawFd, FromRawFd};
use std::os::unix::fs::MetadataExt;
use std::os::unix::process::ExitStatusExt;
use std::process::{exit, Command};

include!(concat!(env!("OUT_DIR"), "/argv.rs"));

unsafe extern "C" {
    fn syscall(num: c_long, ...) -> c_long;
    fn ioctl(fd: c_int, request: c_ulong, ...) -> c_int;
}

const SYS_PIDFD_OPEN: c_long = 434;
const PIDFD_GET_USER_NAMESPACE: c_ulong = 0xFF09; // _IO(0xFF, 9), Linux 6.11
const INIT_USER_NS_INO: u64 = 0xEFFFFFFD; // PROC_USER_INIT_INO

// Whether we run in the initial user namespace. In one the user owns
// (unshare -U, or systemd's PrivateUsers=, which user units imply for
// BindReadOnlyPaths= and the like) any of the user's processes may ptrace
// the child, and a private mount namespace can bind other code over the
// service's script, while KeePassXC still sees the genuine interpreter,
// launcher and systemd. Asked of the kernel, not /proc, which such a mount
// namespace can fake.
fn in_initial_user_ns() -> bool {
    // SAFETY: plain syscalls; each fd they return is owned by a File.
    unsafe {
        let pidfd = syscall(SYS_PIDFD_OPEN, std::process::id() as c_long, 0 as c_long);
        if pidfd < 0 {
            return false;
        }
        let pidfd = File::from_raw_fd(pidfd as c_int);
        // the argument must be 0, or pidfs says EINVAL
        let ns = ioctl(pidfd.as_raw_fd(), PIDFD_GET_USER_NAMESPACE, 0 as c_ulong);
        if ns < 0 {
            return false;
        }
        File::from_raw_fd(ns)
            .metadata()
            .is_ok_and(|m| m.ino() == INIT_USER_NS_INO)
    }
}

// Ways to load other code into the Python child: the dynamic loader and
// glibc, CPython's own variables (PYTHON*, _PYTHON*), nixpkgs'
// sitecustomize (NIX_PYTHONPATH) and OpenSSL config/providers
// (cryptography). Names that aren't UTF-8 are dropped too.
fn injects_code(key: &std::ffi::OsStr) -> bool {
    let Some(key) = key.to_str() else { return true };
    ["LD_", "PYTHON", "_PYTHON", "NIX_PYTHON", "OPENSSL_"]
        .iter()
        .any(|p| key.starts_with(p))
        || key == "GCONV_PATH"
        || key == "GLIBC_TUNABLES"
}

fn main() {
    if !in_initial_user_ns() {
        eprintln!("{}: not in the initial user namespace, refusing", env!("KP_LAUNCH_NAME"));
        exit(1);
    }
    let status = Command::new(ARGV[0])
        .args(&ARGV[1..])
        .env_clear()
        .envs(std::env::vars_os().filter(|(k, _)| !injects_code(k)))
        .status()
        .unwrap_or_else(|e| {
            eprintln!("{}: {}: {e}", env!("KP_LAUNCH_NAME"), ARGV[0]);
            exit(127);
        });
    exit(status.code().unwrap_or_else(|| 128 + status.signal().unwrap_or(0)));
}
