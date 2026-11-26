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
default; `--no-9p` turns it off).

## Config (two lines in `~/.adme/config.toml`)

The editor exports `ADME_9P_PATH` / `ADME_CLI_CMD` into every `run`'s
`sh -c`, so the outer shell expands them — but tmux popups only get a
server env whitelist, so the values must be expanded ON THE tmux COMMAND
LINE (the scripts accept `--sock`/`--cli` for exactly this):

```toml
[keys.normal]
"<space> a b" = { run = "tmux display-popup -E sh \"$HOME/.adme/contrib/adme-ai-bind\" --sock \"$ADME_9P_PATH\" --cli \"$ADME_CLI_CMD\"" }
"<space> a i" = { run = "sh \"$HOME/.adme/contrib/adme-ai-send\" --sock \"$ADME_9P_PATH\" --cli \"$ADME_CLI_CMD\"" }
```

(Copy the two scripts somewhere on your machine first, e.g.
`mkdir -p ~/.adme/contrib && cp contrib/adme-ai-* ~/.adme/contrib/`.)

- `<space> a b` opens the fzf picker in a `tmux display-popup -E` (the
  script re-wraps it when already inside tmux; from a plain terminal it
  runs fzf in place).
- `<space> a i` is non-interactive: select text with `v` first (an empty
  selection is an error that says so), then the reply streams into
  `+output`.

## Notes

- The scripts never assume they inherit the editor's env: pass
  `--sock`/`--cli` (as above) or export `ADME_9P_PATH` / `ADME_CLI_CMD`
  yourself.
- Bindings are per adme instance (socket path), like ad's per-PID model;
  nothing in the default key table calls these scripts.