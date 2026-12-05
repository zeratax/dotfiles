# KeePassXC with keepassxreboot/keepassxc#13610 (remember Secret Service
# client authorizations across restarts, stacked on #14104), backported onto
# the 2.8.0 tag. The doc screenshots are left out (binary diffs). Drop once a
# release includes it. nixos-config imports this file for the KeePassXC its
# keepassxc-unlock pins, so on the same nixpkgs both are one store path.
keepassxc:
keepassxc.overrideAttrs (old: {
  patches = (old.patches or []) ++ [./keepassxc-2.8.0-pr13610.patch];
})
