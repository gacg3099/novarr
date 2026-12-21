# Novarr

Sonarr/Radarr-style wanted list for Debrid Media Manager sponsors:
quality profiles, poster search, and grabs to Real-Debrid / TorBox
(plus AllDebrid, Premiumize, Offcloud, Debrid-Link and put.io).

Native Windows PowerShell 5.1, no Docker, no installs. The server is
a single PowerShell script with a single-file HTML UI; the optional
tray launcher is a small Go program.

## Source layout

- `novagrab.ps1` - the Novarr server (v1.6.7). Wanted list, scoring,
  monitor, debrid grabs, setup wizard, local login.
- `novagrab-ui.html` - the web UI served by the script.
- `novagrab-config.example.ps1` - placeholder config template.
  Copy it to `novagrab-config.ps1` locally and fill in your own keys;
  never commit your real config (see `.gitignore`).
- `install-autostart.ps1` - optional: start the tray launcher at logon.
- `launcher-source/main.go` - source for the `NovaGrab.exe` tray
  launcher. Build with Go:
  `GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go build -ldflags "-H windowsgui -s -w" -o NovaGrab.exe .`
  (run inside `launcher-source/`).
- `README.txt` - full documentation and version history.

Filenames still say "novagrab" from before the rename to Novarr;
that is intentional so existing installs keep working.

## Running from source

1. Put `novagrab.ps1`, `novagrab-ui.html` and
   `novagrab-config.example.ps1` in one folder.
2. Either run the first-run setup wizard (start the script and open
   http://127.0.0.1:8897/), or copy the example config to
   `novagrab-config.ps1` and fill in your keys locally.
3. Start it: `powershell -ExecutionPolicy Bypass -File .\novagrab.ps1`
   or double-click a `NovaGrab.exe` built from `launcher-source/`.

Dry-run is ON by default: Novarr records what it would grab and never
calls a debrid service until you type `ENABLE LIVE GRABS` in the UI.

Keys are stored only on your PC (local config / setup record), are
masked in the UI, and are redacted from logs.

## Releases

End users should grab the packaged zip from the GitHub Releases page;
this repository holds the source that release is built from.

## License

No license has been chosen yet.
