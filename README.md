# NewFileBrowser (macOS)

macOS port of **Newfile&Browser** by Austin Young (GPL-2+, upstream v0.1.5,
ships in the LocationNavigate source tree) for Nextpad++: create new files
from up to 20 self-defined templates, and preview/run the current file in
an inner browser panel that can auto-refresh on save.

## What's in the port

- Templates: `template%d.dat` in the plugins config dir, `^!` cursor
  marker, per-template display name + language; the two defaults (HTML,
  Java) seed on first run; `NewfileBrowser.ini` keeps the same `[Setting]`
  keys. New files open as temp copies (with the language's extension) that
  are deleted at shutdown; saving one warns, exactly like Windows.
- Browser: the IE/IWebBrowser2 dock becomes a WKWebView panel. "Show in
  Browser" saves the current file and loads it; AutoShow reloads it on
  every save.
- Options dialog: template count (2–20), per-template name/type, edit
  template file, AutoShow.

## Deliberate v1.0.0 divergences

- `NPPM_SETCURRENTLANGTYPE` is host 1.1.5+ — on 1.1.4 the temp file's
  extension picks the language (same outcome for all stock types).
- Panel restore metadata points at "Only show Browser"; Windows pointed it
  at the save-and-navigate command (panel restore would save a file).
- Undo collection is re-enabled after the `^!` strip (upstream left new
  template files with undo disabled).
- Shortcuts: ⌃⇧N / ⌃⌥⇧N (templates 1–2), ⌃⌘E (Show in Browser; Windows
  Ctrl+E collides with ⌘E on macOS).
- "Check for update" dropped; menu titles refresh at next launch after
  config changes (Windows behavior too).

## Build

```sh
cmake -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build -j8
cmake --install build
```
