# AGENTS.md

Reusable NixOS and home-manager modules for external-systems flakes, split
out of external-systems/home. Modules only: no machines, inventory, clan
vars, packages, overlays or fleet values. Every module is off until its
`hostSpec.*` (NixOS) or `homeSpec.*` (home-manager) option enables it.

## Where things are
- A module: one file in `flake-parts/nixosModules/` or `flake-parts/homeModules/` (import-tree, no import list). What `default` includes: `flake-parts/compositions.nix`.
- The eval checks: `tests/flake-module.nix`. `tests/fixtures/` is the machine with every toggle on (`checks.eval-all-enabled`); `tests/clan-stub.nix` stands in for clan.
- VM tests: `vm-tests/`, one per file; `tests/vm-tests.nix` gives every node `nixosModules.default` and the clan stub.
- What each module does: `README.md` and `documentation/docs/`.
- The standard files (`flake.nix`, `devenv.*`, `documentation/`, `.github/`, `.vscode/`) are the same in every org repo: `references/flake-standard.md` in the external-systems skill. CI changes are pkgs PRs, never made here.

## Tool loop
- The shell is devenv. If `DEVENV_ROOT` is unset, run commands with `devenv shell -- <cmd>`.
- `git add` new files before any `nix` command.
- `fmt`, then `check`. Both must pass before a change is done.
- After `nix flake update org-pkgs`, run `sync-locks` in the same commit.
- VM tests: `vm-test --list`, `vm-test <name>` (local KVM) or `vm-test <name> --remote` (remote builder); the exit code is the result, logs in `.vm-tests/<name>/`. See the external-systems skill's `references/vm-tests.md`.

## Rules
- Load the `nix-style` skill before editing any `.nix` file.
- No dev-only inputs: formatting and docs come from org-pkgs (nix-style skill).
- A new service module should come with a VM test in `vm-tests/`. VM tests run only by hand: never in `checks`. They stay hermetic: secrets are fakes built at build time, with `provisionSecrets = false` and explicit secret-file options.
- A new toggle gets turned on in `tests/fixtures/nixos.nix` so `checks.eval-all-enabled` covers it.
- Modules use plain `pkgs` and expose package options; never pin a nixpkgs branch here.
- No IP literals or account ids: they come from the values flake (external-systems/secrets or not-secrets).
- Work on a branch and open a PR. Never push to `main`. Push with `push`, never bare `git push`: the check is local (the `pre-push` hook runs `check`; GitHub Actions checks nothing) and `push` posts the status `local / flake-check` a merge needs.
