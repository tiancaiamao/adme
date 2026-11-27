# contrib/

Small user-side scripts that ride on the editor's public seams (9p
filesystem + `[keys.normal]` run bindings) but are not part of the default
key table — 机制给全，绑定归用户 config. Ported from ad's `data/contrib`
convention (`~/.ad/bin/ai-*` originals; task B3-6).

## ai-bind / ai-send: bind the editor to an AI instance

- `adme-ai-bind` — pick a running AI instance (`ai ls --json` through fzf)
  and bind it to THIS adme instance. The binding is keyed by the 9p socket
  path (ad used AD_PID) and stored in `~/.adme/bindings/`.
- `adme-ai-send` — non-interactive: read the current dot selection over 9p
  (focus window's `/<wid>/xdata`), send it to the bound AI, stream the
  reply into the editor's `+output` window, and leave a status line via
  `9p write /ctl "echo ..."`.

Dependencies: `bash`, `jq`, `fzf` (bind only), `ai` on PATH, and a running
adme (B3-6: a real-tty `sh scripts/adme <file>` starts the 9p listener by
default; `--no-9p` turns it off). The `/index` focus row is parsed from the
RIGHT (`<wid> <path> <dirty> <focus>`): an empty or spaced path must not shift
the column (B3-8 fix).

## adme-copy: selection -> system clipboard

`adme-copy` reads the focus window's `/<wid>/xdata` over 9p and streams the
exact bytes to `pbcopy` (macOS). No AI binding and no `jq` needed. It has **no
default key**: Cmd/Ctrl+C belongs to the terminal / tmux copy mode, so bind a
normal-mode chord yourself:

```toml
[keys.normal]
"<space> y" = { run = "sh ~/.adme/contrib/adme-copy" }
```

Paste still uses B3-7's bracketed-paste path (`<C-v>` / Cmd+V): the editor
receives a `Paste` event and inserts the bytes, it does not re-interpret them
as keys. An empty selection is a clear error and leaves the clipboard alone.
Explicit `--sock PATH` / `--cli CMD` work outside the editor as with ai-send.

## Config (two lines in `~/.adme/config.toml`)

The editor exports `ADME_9P_PATH` / `ADME_CLI_CMD` into every `run` shell,
so both scripts work with **no arguments**. `adme-ai-bind` opens its own
`tmux display-popup -E` when inside tmux (and guards against recursion);
`adme-ai-send` stays non-interactive.

```toml
[keys.normal]
"<space> a b" = { run = "sh ~/.adme/contrib/adme-ai-bind" }
"<space> a i" = { run = "sh ~/.adme/contrib/adme-ai-send" }
```

Optional: put the scripts on `PATH`, then drop the `sh ~/.adme/contrib/`
prefix: `run = "adme-ai-bind"` / `run = "adme-ai-send"` — ad style.

(Copy the scripts somewhere on your machine first, e.g.
`mkdir -p ~/.adme/contrib && cp contrib/adme-ai-* contrib/adme-copy ~/.adme/contrib/`.)

- `<space> a b` picks an AI instance in the popup (in a plain terminal fzf
  runs in place). `<space> a i` selects text with `v` first — an empty
  selection is an error that says so — then streams the reply into
  `+output`.
- Explicit `--sock PATH` / `--cli CMD` still work when calling the scripts
  outside the editor (or from a shell without the exports).

## Notes

- Dependencies: `jq`, `fzf` (bind only), `ai` on PATH, plus a running adme
  (B3-6: a real-tty `sh scripts/adme <file>` starts the 9p listener by
  default; `--no-9p` turns it off).
- Bindings are per adme instance (socket path), like ad's per-PID model;
  nothing in the default key table calls these scripts.
