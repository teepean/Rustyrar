# Linux context-menu integration

RustyRAR does not register a context menu on Linux by itself
(`context_menu::status()` reports `supported: false`). Use the first-party
integration shipped under `scripts/` instead.

## Install

```sh
./scripts/install-linux-context-menu.sh
```

The script installs (under `~/.local`, no sudo):

- `~/.local/bin/rustyrar-context` — helper that dispatches menu actions to
  `rustyrar-desktop` (`extract --here/--to-folder`, `test`, `create`, `add`).
- Dolphin servicemenus in `~/.local/share/kio/servicemenus/`:
  - `rustyrar-archive.desktop` — on archives: Open with RustyRAR, Extract Here,
    Extract to folder, Test Archive.
  - `rustyrar-items.desktop` — on files/folders: Compress to ZIP, Compress to 7Z,
    Compress to RAR (only when a `rar` binary is on PATH), Add to archive...
- A `nautilus-python` extension in
  `~/.local/share/nautilus-python/extensions/rustyrar.py`.

Dolphin requires the servicemenu files to be executable; the script sets the
executable bit. Restart Dolphin / GNOME Files after installing.

## Requirements

- `rustyrar-desktop` (and optionally `rustyrar`) on `PATH`.
- For the Dolphin integration: KDE Plasma 6.
- For the Nautilus integration: `nautilus-python` (and `python3-gi`).
- For "Compress to RAR": a `rar` binary (WinRAR's `Rar.exe` is Windows-only;
  on Linux install the `rar` package or point `RUSTYRAR_CLI` at a compatible tool).

## Multi-selection

Dolphin passes the full selection (`%F`); the helper loops over every selected
archive for extract/test and creates one archive containing all selected items
for the compress actions. Nautilus likewise passes the full selection.

## Environment overrides

- `RUSTYRAR_APP` — desktop binary name (default `rustyrar-desktop`).
- `RUSTYRAR_CLI` — CLI binary name (default `rustyrar`).

## Uninstall

Remove the installed files:

```sh
rm -f ~/.local/bin/rustyrar-context
rm -f ~/.local/share/kio/servicemenus/rustyrar-*.desktop
rm -f ~/.local/share/nautilus-python/extensions/rustyrar.py
```
