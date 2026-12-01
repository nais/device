# Project instructions for AI coding agents

## Commands

### After all changes are made, run

- `mise run test`
- `mise run check`
- `go fix [changed_files]...`
- `mise run nix:check` if you changed `flake.nix`, `nix/` or `go.mod`

## Nix

- Layout, commands and how-tos: `nix/README.md`.
- After changing `go.mod` or `go.sum`, run `mise run nix:vendor-hash`. Never edit `nix/vendor-hash.txt` by hand.
- List checks and packages explicitly in `flake.nix` and `nix/packages.nix`; don't generate them from the file system.
- New VM tests follow `nix/tests/e2e.nix`: header saying what it proves and which machines exist, named subtests, logs dumped on failure.

## Tech stack

- go (look at go.mod for version)
- gRPC
- protobuf
- wireguard
- sqlite

## Code style

- Write obvious code instead of clever code.
- Favor self-explanatory code over code comments.
- If you really have to add a comment, make sure it's short and concise.
- Wrap errors with context: `fmt.Errorf("short description: %w", err)`.
- Use `testify/require` and `testify/assert` for tests. Prefer table-driven tests.
- Platform-specific code goes in files with build-tag suffixes (`_darwin.go`, `_linux.go`, `_windows.go`).

## Git

- Use [Conventional Commits](https://www.conventionalcommits.org/en/v1.0.0/) for all commit messages.
- Never commit unless explicitly told to.
- Never push unless explicitly told to.
