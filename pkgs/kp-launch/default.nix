# A compiled parent for one Python service that talks to KeePassXC, see
# kp-launch.rs. In KeePassXC's access dialog, remember the service by two
# processes: the Python interpreter and this launcher. systemd (the user
# manager) can't be a third: it holds CAP_WAKE_ALARM, so KeePassXC can't
# read its /proc/PID/exe. That leaves a deliberate attack: anyone can run
# the launcher, and whoever starts it can ptrace its child. The launcher
# refuses to run in a user namespace, which shuts the easier tricks
# (private mounts over the script, ptrace by namespace owner).
# nixos-config builds kp-portal's launcher from this file too.
{
  pkgs,
  name,
  argv,
}:
assert builtins.all (a: builtins.match ''.*["\\].*'' a == null) argv;
  pkgs.runCommandCC name {
    nativeBuildInputs = [pkgs.rustc];
    buildInputs = [pkgs.glibc.static];
    src = ./kp-launch.rs;
    argv = "pub const ARGV: &[&str] = &${builtins.toJSON argv};\n";
    passAsFile = ["argv"];
    KP_LAUNCH_NAME = name;
  } ''
    export OUT_DIR=$PWD
    cp "$argvPath" argv.rs
    rustc --edition 2024 -C opt-level=2 -C target-feature=+crt-static -o ${name} "$src"
    install -Dm755 ${name} $out/bin/${name}
  ''
