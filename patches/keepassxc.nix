# KeePassXC with keepassxreboot/keepassxc#13610 (remember Secret Service
# client authorizations across restarts, stacked on #14104), backported onto
# the 2.8.0 tag. The doc screenshots are left out (binary diffs). Drop once a
# release includes it. nixos-config imports this file for the KeePassXC its
# keepassxc-unlock pins, so on the same nixpkgs both are one store path.
#
# Local addition, not in the PR: for a general purpose tool (python, a shell)
# whose rule also matches a parent such as agent-kp-launch, the access dialog
# names that parent instead of warning "every use … by any program", and a
# known client of that kind starts with Remember checked. The "entry was used
# by" notifications show a short name (gh, python3.14 via agent-kp-launch)
# instead of the /nix/store path.
keepassxc:
keepassxc.overrideAttrs (old: {
  patches = (old.patches or []) ++ [./keepassxc-2.8.0-pr13610.patch];
})
