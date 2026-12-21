Novarr v1.5.0 - first-run setup wizard + local login (2026-12-20)
==============================================================
Standalone wanted / scoring / grab helper.
Native Windows PowerShell 5.1, pure ASCII, no Docker, no installs.

What it does
------------
- Wanted list: shows and movies (title, year, type, season/episode
  scope, profile).
- Poster picker (v1.3): start typing a title in the Wanted form and
  pick from TMDB results with poster, year, type and overview - like
  Sonarr/Radarr. Picking fills title, year, type, scope, TMDB ID and
  poster, then looks up IMDb (and TVDB for shows) IDs for exact DMM
  matching. The poster shows in the Wanted list. Needs a free TMDB
  API key: themoviedb.org -> Settings -> API, then set TmdbApiKey in
  novagrab-config.ps1 LOCALLY and restart Novarr. The key is used
  server-side only (never in the browser or logs); searches are
  cached and throttled. Without a key, manual entry works as before.
- Profiles: quality list (in preference order), allowed release types,
  language, max size GB, HDR preference (Any / Prefer / Require /
  Avoid), preferred and reject groups, grab target (RD / TorBox /
  Both), minimum score. CAM / TS / HDCAM (and HDTS / TELESYNC /
  TELECINE) are ALWAYS rejected - no profile can allow them.
- Explainable scoring: every candidate gets a score plus plain-English
  reasons and hard-reject reasons, parsed from the release name
  (quality, source, codec, HDR/DV, language, group, season/episode,
  year) and size/seeders.
- Score Test page: paste a release name plus a magnet or hash and see
  exactly how it scores against a profile before trusting the monitor.
- Monitor: manual "Monitor Now" plus an interval timer in the server.
  It searches only provider index APIs YOU configure (see below),
  scores everything, skips blocklisted / already-grabbed hashes, and
  picks the best accepted candidate per wanted item.
- Already-have / upgrade check: optional Nova library JSON path in the
  config. If you already have a copy meeting the profile it skips; if
  your copy is below the profile's top quality it treats it as an
  upgrade and keeps looking.
- Queue, history and blocklist are saved in novagrab-state.json beside
  the script.

Dry-run first (important)
-------------------------
Dry-run is ON by default in the config AND in the UI. In dry-run,
Novarr records what it WOULD grab and never calls Real-Debrid or
TorBox. Run it that way first and check the queue/history look sane.
The first time you turn dry-run OFF in the UI you must type
ENABLE LIVE GRABS to confirm. Only then can grabs happen, via
Real-Debrid and/or TorBox according to each profile's target:
- Real-Debrid: POST torrents/addMagnet, then the required
  POST torrents/selectFiles/{id} with files=all.
- TorBox: optional checkcached lookup, then POST
  torrents/createtorrent (magnet, name, seed, allow_zip,
  add_only_if_cached from config).
Rate limits (HTTP 429) are backed off and retried; keys and magnets
are redacted from logs.

Install
-------
1. Unzip so the files land in a folder of your choice, for example C:\Novarr\ :
     novagrab.ps1
     novagrab-ui.html
     novagrab-config.example.ps1
     README.txt
2. Copy novagrab-config.example.ps1 to novagrab-config.ps1 in the
   same folder.
3. Edit novagrab-config.ps1 LOCALLY and fill in your Real-Debrid
   and/or TorBox API keys. Never paste real keys in chat. Leave
   DryRun = $true for the first runs.
4. Start it (PowerShell, in C:\Novarr):
     .\novagrab.ps1
   If script execution is blocked, use:
     powershell -ExecutionPolicy Bypass -File .\novagrab.ps1
5. Open http://127.0.0.1:8897/ in your browser.
6. Add a wanted item and a profile, try Score Test with a pasted
   release name, then Monitor Now - still in dry-run - and read the
   queue/history before ever going live.

Providers (index APIs)
----------------------
RECOMMENDED - DMM sponsor preset (new in v1.2):
Debrid Media Manager sponsors get a Torznab feed from DMM itself, so
no Prowlarr/Jackett is needed. The example config ships a ready block:
  Name = "dmm-sponsor", Type = "torznab",
  BaseUrl = "https://debridmediamanager.com/api/torznab/rd/cached"
Novarr appends /api itself - do not add /api to BaseUrl.
Setup: copy that block into novagrab-config.ps1, set ApiKey to your
DMM API key from Gatekeeper (gatekeeper.debridmediamanager.com; same
key as dmm_api_key in zurg config) LOCALLY - never paste it in chat -
restart Novarr and click Test beside dmm-sponsor. Enabled already
defaults to $true in the example block (v1.4.2), so there is no
second enable-and-restart step. While ApiKey is still the
placeholder the monitor skips dmm-sponsor with a warning - nothing
is searched and nothing can be grabbed - so the default is safe
until your real key is in. Test runs t=caps plus one tiny
key-check search
(DMM caps is unauthenticated, so caps alone cannot prove the key);
it grabs nothing and dry-run is unchanged.
Feed variants (change only the BaseUrl tail):
  /api/torznab/rd/cached     Real-Debrid cached only (preset default)
  /api/torznab/tb/cached     TorBox cached only - link your TorBox key
                             on debridmediamanager.com/torznab first
  /api/torznab/rd/tb/cached  cached on either (TorBox key linked)
  /api/torznab               everything, cached ranked first
Cached releases get CachedBonus (default 20) extra score points, so
an instantly-grabbable copy beats an equal uncached one; with
CachedOnly = $true known-uncached releases are hard-rejected. DMM
marks cached releases with seeders=100 (1 = not cached) and, on
multi-provider feeds, a cachedon attribute - Novarr reads both.
Wanted items can carry IMDb / TMDB / TVDB IDs (Wanted form). DMM
search uses imdbid for movies and shows and tvdbid for shows;
tmdbid is sent only to providers with SupportsTmdbId = $true.
DMM sponsor budget: about 20 searches/minute per key. Plain-English
errors name the host and the fix (bad key, lapsed sponsorship,
unlinked TorBox key, wrong feed path, rate limit) - never your key.
The monitor still only queries providers you put in
novagrab-config.ps1 (Providers list; dmm-sponsor enabled by
default, the other examples disabled until you configure them):
- torznab: a direct Torznab indexer base URL, or an optional Jackett
  Torznab feed (Copy Torznab Feed in Jackett, shape
  http://127.0.0.1:9117/api/v2.0/indexers/<indexer-id>/results/torznab/).
  Novarr appends /api and sends t=movie for movies, t=tvsearch
  (with season/ep for episode scope) for shows, plus apikey, q, cat,
  extended=1 and limit. Results are RSS XML with torznab:attr values;
  magneturl/infohash/size/seeders/language/category are parsed.
- newznab: a Newznab indexer base URL, same /api shape with
  newznab:attr values. NOTE: Newznab results are NZB download links,
  not magnets, so they are scored and reported but cannot be grabbed
  via Real-Debrid/TorBox; the monitor skips them with a plain note.
- json: your own JSON index API URL template. Placeholders {query}
  {title} {year} {type} {season} {episode} {cat} {apikey}. Must
  return an array, or {results:[...]} / {candidates:[...]}, items
  shaped {title, magnet, hash, sizeGB, seeders, language}.
- manual: no search; Score Test paste only (always available).
Categories default to standard movie (2000s) and TV (5000s) sets and
can be overridden per provider (MovieCategories / TvCategories).
Provider API keys live only in novagrab-config.ps1; never paste them
in chat, and they are redacted from logs.
Setup order: fill BaseUrl/UrlTemplate + ApiKey locally, restart
Novarr, click Test beside the provider in the UI (Torznab/Newznab
test uses t=caps; it grabs nothing and dry-run is unchanged), fix
anything it reports, then set Enabled = $true and restart again.
(dmm-sponsor already ships Enabled = $true; an enabled provider
whose ApiKey is still the placeholder is skipped with a warning
and never searches or grabs.)
Rate limits: ProviderMinIntervalSeconds spaces calls per provider and
HTTP 429 responses back off (honouring Retry-After) up to
MaxApiRetries. With no provider enabled the monitor simply reports
that; Score Test still works fully offline.

Upgrading (v1.2 -> v1.3, poster picker)
----------------------------
Stop Novarr (tray icon -> Exit, or Ctrl+C in its PowerShell
window), overwrite the four files (novagrab.ps1, novagrab-ui.html,
novagrab-config.example.ps1, README.txt) in C:\Novarr\, and
KEEP your novagrab-config.ps1, novagrab-state.json and NovaGrab.exe
untouched. Add one line to novagrab-config.ps1 (inside the config
block, near the other keys):
  TmdbApiKey = "your TMDB key"
then restart Novarr from the tray and hard-refresh the UI
(Ctrl+F5). Type a title in the Wanted form to test the picker.

Upgrading (v1 / v1.1 -> v1.2)
-----------------------------
Stop Novarr (Ctrl+C in its PowerShell window), overwrite the four
files (novagrab.ps1, novagrab-ui.html, novagrab-config.example.ps1,
README.txt) in C:\Novarr\, and KEEP your novagrab-config.ps1
and novagrab-state.json untouched - your wanted list, profiles,
queue and dry-run setting survive. Then copy just the dmm-sponsor
block from the new example into your config's Providers list, fill
the DMM key locally, restart Novarr, Test, then enable it.
Port stays 8897 (StackServer owns 8898). Nothing else restarts.

Command line
------------
  .\novagrab.ps1 -ScoreTest
      Scores built-in sample releases, prints JSON.
  .\novagrab.ps1 -ScoreTest -ScoreTestJson '{"title":"Example.Movie.2024.1080p.WEB-DL.x265-FLUX","sizeGB":4.2,"seeders":120}'
      Scores one candidate against your first profile (or pass
      "profile": {...} / "profileId": "..." in the JSON).
  .\novagrab.ps1 -MonitorOnce
      Runs one monitor pass (honours dry-run) and prints a JSON
      summary. Handy for testing before scheduling anything.

Task Scheduler (optional, later)
--------------------------------
Only after dry-run behaviour looks right: create a task that runs
  powershell -ExecutionPolicy Bypass -File C:\Novarr\novagrab.ps1
at logon (keeps the UI + interval monitor up), or a periodic
-MonitorOnce task if you do not want the server running. Do not
schedule live grabs until you have watched several dry-run passes.

Files it creates
----------------
  novagrab-state.json  wanted, profiles, queue, history, blocklist,
                       dry-run setting
  novagrab.log         plain log, keys/magnets redacted
  novagrab-launcher.log / novagrab-launcher.ini
                       tray launcher log + browser-on-start toggle
Back up novagrab-config.ps1 and novagrab-state.json together; the
config holds your keys, so keep that backup private.


NovaGrab.exe (tray launcher)
----------------------------
NovaGrab.exe lives in the same folder as novagrab.ps1
(C:\Novarr\). Double-click it and it:
- starts the PowerShell server hidden (no console window),
- puts a Novarr icon in the system tray (near the clock;
  you may need the ^ arrow to see it),
- opens the UI in your browser once the server answers.
Right-click the tray icon for: Open NovaGrab UI, Restart server,
Open browser on start (tick/untick, saved in
novagrab-launcher.ini), Open NovaGrab folder, and Exit
(stops the server it started; those two menu labels in the
unchanged exe still say NovaGrab). Double-clicking the tray icon
opens the UI. Launching NovaGrab.exe a second time just opens
the UI again - it never starts a second server (single-instance
mutex). If the server is already running from a PowerShell
window, the launcher adopts it and will not restart/stop that
copy; stop that window yourself first.
The launcher reads the port from novagrab-config.ps1 (8897) and
logs to novagrab-launcher.log. It contains no keys and no
config; novagrab.ps1, the UI, your config and state are
untouched.
UNSIGNED: NovaGrab.exe is not code-signed, so Windows
SmartScreen may warn on first run ("Windows protected your
PC"). That is expected for a home-built exe: click
"More info" then "Run anyway" only if the file came from this
zip. Source is in launcher-source\main.go if you ever want to
rebuild it.
Autostart (optional): run
  powershell -ExecutionPolicy Bypass -File .\install-autostart.ps1
once to start NovaGrab.exe at logon; add -Remove to undo.
Stop any manually started Novarr PowerShell window before
first using the exe, so only one server owns port 8897.
TRAY FIX (2026-12-20): the first exe could show the tray icon
but ignore right-clicks (the window/message thread was not
pinned). If that copy is running and has no Exit menu, end it
in Task Manager (NovaGrab.exe -> End task; the server keeps
running and the fixed launcher adopts it), then overwrite
NovaGrab.exe with this one and double-click it. Right-click
should now open the menu; novagrab-launcher.log records
"tray menu shown" each time.

Notes / limits (v1.3)
-------------------
- One best candidate per wanted item per monitor pass.
- Language: an untagged release is assumed OK for the profile
  language; an explicitly different language tag is rejected.
  MULTI / DUAL always pass.
- Size/seeders only count when the provider supplies them.
- The already-have check matches on normalized title (+ year, and
  season/episode for episode scope). Keep the library JSON fresh or
  leave the path empty to skip the check.

Wanted list at scale (v1.4, render fix v1.4.1)
---------------------------
The Wanted list pages at 10 / 25 / 50 per page, with search and
filters for type, status (have/complete, partial, missing, enabled,
disabled) and profile, sort by title or recently added, a counts
summary, and a Hide list / Show list toggle. Page size, filters,
sort and hidden state are remembered in your browser.

TV progress shows have / total episodes with a progress bar and
missing count. Have-count comes from your Nova library JSON
(NovaLibraryJsonPath). Total aired episodes comes from TMDB when the
wanted show has a TMDB ID (poster picker fills it); totals are cached
for 7 days and at most 20 stale shows refresh per progress load, so a
big list does not stall. No TMDB ID/key: set "Total episodes" on the
wanted form manually (0 = use TMDB). Movies show a Have / Missing
badge from the library check.

v1.4.1 fixes the v1.4 UI load error ("render is not defined", stuck on
Loading): the full page render (banner, status, providers, wanted
table with progress + pager, profiles, queue, history, blocklist) is
restored, and episode progress loads after the list paints.

v1.4.2: dmm-sponsor is Enabled = $true by default in the example
config, so future fresh configs work as soon as the real DMM key is
filled in - no enable step to forget. Safety: while the ApiKey is
still the placeholder, the monitor and Test skip the provider with a
plain warning; nothing is searched and nothing can be grabbed. The
Status line also calls out the placeholder-key skip.
IMPORTANT for existing installs: upgrades never rewrite your
novagrab-config.ps1. If your dmm-sponsor block still says
Enabled = $false, change it to $true once, by hand, save, and
restart Novarr from the tray - after that it stays on.

v1.4.3: the app is now called Novarr (title, header, messages,
status, logs and this README). Rename is in-app only on purpose:
filenames, the C:\Novarr\ folder, NovaGrab.exe,
novagrab-config.ps1, novagrab-state.json and internal names are
unchanged, so nothing about your install, config, state or tray
launcher breaks. Cumulative with v1.4.2 (dmm-sponsor Enabled =
$true by default in the example config, placeholder-key skip).
Install: tray Exit, overwrite the four files in
C:\Novarr\, KEEP novagrab-config.ps1,
novagrab-state.json and NovaGrab.exe untouched. If your existing
dmm-sponsor block still says Enabled = $false, change it to $true
once, by hand, save, then restart from the tray and Ctrl+F5.
Header should read Novarr v1.4.3.

v1.5.0: first-run setup wizard + local login, so anyone can use
Novarr without editing config files.
- First run: if Real-Debrid / TorBox / DMM sponsor keys are missing
  or still placeholders, opening Novarr shows a setup wizard. Enter
  your own Real-Debrid, TorBox and DMM sponsor keys (TMDB optional,
  for the poster picker), Test each key, create a login password
  (8+ characters), and Save. DMM + at least one debrid key are
  required. dmm-sponsor is enabled for you.
- Keys are saved only on this PC (local setup record in
  novagrab-state.json), overlaid on the config at startup. They are
  never sent back to the browser in full (masked ********last4 in
  Settings), never written to the log, and no key is embedded in
  the app. Treat novagrab-state.json like a config file: keep it
  private, do not share it.
- The login password is stored as a salted iterated hash (never in
  plain text). Sessions use a random HttpOnly cookie. While setup
  is unfinished the monitor does not search or grab.
- Existing configured installs skip the wizard entirely - nothing
  changes. Login stays off until you turn it on in the new
  Settings section (keys masked, Test + Save keys, enable / change
  / disable login, log out). Blank key field = keep current key.
- Forgot the password? Stop Novarr, open novagrab-state.json, set
  settings.auth.enabled to false, save, restart - then set a new
  password in Settings. (Anyone with file access to the PC can do
  this; the login guards the web page, not the files.)
Install: tray Exit, overwrite the four files in
C:\Novarr\, KEEP novagrab-config.ps1,
novagrab-state.json and NovaGrab.exe untouched, restart from the
tray, Ctrl+F5. Header should read Novarr v1.5.0 and, on an
already-configured install, no wizard should appear.

v1.5.1: re-grab if missing (Settings toggle, default ON).
- If a wanted title or episode drops out of your library (for
  example it falls off Real-Debrid / TorBox and disappears from
  the Nova library file), the hourly monitor searches for a
  replacement as before - and now a release Novarr grabbed before
  is allowed again, instead of being skipped forever by the
  history dedupe. The monitor note says why:
  "re-grab allowed: missing from library and previous grab was
  Xh ago (cooldown 24h)".
- Cooldown: the same hash can only re-grab once per
  RegrabCooldownHours (default 24, config only), so a grab that
  has not landed in the library yet cannot loop every hour. A
  queued/in-flight hash always blocks, and the blocklist always
  wins over re-grab.
- Re-grab only applies when the library confirms the title is
  missing. With no library file configured, or while the title is
  still present (including upgrade-wanted), the old dedupe rules
  apply unchanged. For a whole-show wanted item, "missing" means
  the title is absent from the library; episode-scope items are
  checked per episode.
- Turn it off any time in Settings -> Re-grab if missing, or set
  RegrabIfMissing = $false in novagrab-config.ps1 before first
  run (the Settings toggle is saved in novagrab-state.json and
  wins after that). No new config info is required for existing
  installs - the default is on.
Install: tray Exit, overwrite the four files in
C:\Novarr\, KEEP novagrab-config.ps1,
novagrab-state.json and NovaGrab.exe untouched, restart from the
tray, Ctrl+F5. Header should read Novarr v1.5.1 and Settings
should show the Re-grab if missing toggle set to On.


v1.6.0: all debrid grab targets.
Novarr can now grab to Real-Debrid, TorBox, AllDebrid, Premiumize,
Offcloud, Debrid-Link, and put.io. Add keys for only the services
you use, in the setup wizard, Settings (masked, with Test buttons),
or novagrab-config.ps1 placeholders. Unused services stay invisible
and never error. Profile Grab targets is now multi-select: tick
Any configured (every service with a key) or any mix of services.
Old RD / TorBox / Both profile targets keep working. Dry-run calls
no debrid API. Easynews is search-only in DMM and is not a grab
target. put.io needs an OAuth token (app.put.io/oauth); the others
use their account API keys.
Install: tray Exit, overwrite the 4 files in C:\Novarr\,
keep novagrab-config.ps1, novagrab-state.json, and NovaGrab.exe,
restart from tray, Ctrl+F5. Header should read Novarr v1.6.0.
No new config info needed for existing RD/TorBox users.


v1.6.1: release-date gate, fake-copy checks, already-have fixes.
- Unreleased movies are no longer searched or grabbed. The gate
  uses the TMDB release date from the poster picker, or looks it up
  by TMDB ID on the first monitor run and caches it on the wanted
  item, so existing wanted movies are covered with no re-adding.
  The monitor note (and History, once a day) says plainly that the
  movie is not released yet and when searching starts. Unknown
  date + future year also waits. Overrides: "Allow early" on the
  wanted item, "Allow early releases" on the profile, or
  ReleaseDateGraceDays in config (default 0 = release day).
- Fake/short copies: trailer/teaser/sample/fake names are always
  rejected, and a movie candidate with a known size under the
  floor for its quality is rejected (1080p under 700 MB, 720p
  under 350 MB, 2160p under 1.5 GB; profile "Min movie size GB"
  replaces the automatic floor). Reject reasons show in Score
  Test and in the monitor's no-accepted-candidate note.
- Already-have episode fixes: show year no longer hides existing
  episodes (premiere year vs episode year), nested
  episodes/seasons and SxxExx in paths/filenames are read, and
  title matching handles "The ...", "&" vs "and", apostrophes,
  subtitles, and filename tails. Whole-show wanted items check
  every candidate episode against the library, so existing
  episodes are skipped and only missing ones can grab.
- Fail-safe: if the library path is set but the file is missing,
  unreadable, or empty, the monitor skips all grabs with a plain
  warning instead of grabbing duplicates (RequireLibraryForGrabs
  in config, default on).
Install: tray Exit, overwrite the 4 files in C:\Novarr\,
keep novagrab-config.ps1, novagrab-state.json, and NovaGrab.exe,
restart from tray, Ctrl+F5. Header should read Novarr v1.6.1.
No new config info needed; the gate and fail-safe default on.

v1.6.2: strict language matching.
- Foreign language tags (Ger, Fre, Spa, Ita and many more),
  DL/dual and MULTi are now rejected when the profile language
  is English only, even when Eng is also in the name - a
  Ger.Eng.DL release no longer passes. Subtitle-only tags
  (Eng subs, MULTI SUBS) and WEB-DL do not count as audio
  language. Explicit English-only releases get a +10 bonus.
- Profiles get an "Allow dual/multi language" toggle, default
  off. Turn it on only if dual/multi audio is fine for you.
Install: tray Exit, overwrite the 4 files in C:\Novarr\,
keep novagrab-config.ps1, novagrab-state.json, and NovaGrab.exe,
restart from tray, Ctrl+F5. Header should read Novarr v1.6.2.
No new config info needed.

v1.6.3: single-instance guard.
- Only one Novarr can run at a time (named mutex). A duplicate
  copy exits immediately with a plain log line and never runs
  the monitor or grabs anything. If the web listener cannot
  start (port 8897 already in use), Novarr exits at once
  instead of carrying on. MonitorOnce respects the same lock;
  ScoreTest still runs anytime.
Install: tray Exit, overwrite the 4 files in C:\Novarr\,
keep novagrab-config.ps1, novagrab-state.json, and NovaGrab.exe,
restart from tray, Ctrl+F5. Header should read Novarr v1.6.3.
No new config info needed.

v1.6.4: Clear Queue feedback fix.
- Queue heading shows the live count. Clear Queue asks to
  confirm with the count, shows "Clearing..." immediately
  (it waits if a monitor run is in progress), then reports
  how many items were removed and Queue: 0. The server logs
  the clear and returns the removed count. History is kept.
Install: tray Exit, overwrite the 4 files in C:\Novarr\,
keep novagrab-config.ps1, novagrab-state.json, and NovaGrab.exe,
restart from tray, Ctrl+F5. Header should read Novarr v1.6.4.
No new config info needed.

v1.6.5: Clear Queue failed-to-fetch fix.
- The monitor now runs in a background runspace sharing the
  same state, so the web UI (state, Clear Queue, everything)
  stays responsive during a monitor run instead of requests
  timing out behind it. Only one monitor can run at a time;
  Monitor Now reports if one is already running and the page
  polls /api/monitor/status until it finishes.
- State saves are lock-serialized with unique temp files and
  an atomic swap; queue/history changes and Clear Queue take
  the same lock, so clearing during a run cannot be undone
  by the monitor saving afterwards.
- The UI fetch has a 15s timeout and retries idempotent
  requests (page loads, Clear Queue) with a plain status
  line instead of a bare "failed to fetch".
Install: tray Exit, overwrite the 4 files in C:\Novarr\,
keep novagrab-config.ps1, novagrab-state.json, and NovaGrab.exe,
restart from tray, Ctrl+F5. Header should read Novarr v1.6.5.
No new config info needed.

v1.6.6: Clear Queue timeout fix.
- Wanted progress (library scan + TMDB totals) no longer runs
  inline on the web server, where it blocked every other
  request behind it. It refreshes in the background and the
  page polls the cached result, so Clear Queue answers at once
  even right after a page load.
- Clear Queue itself is a minimal path with timing in the log
  (total / lock wait / save ms), and the page patches the queue
  locally instead of reloading all state afterwards. Slow
  requests over 1s are logged with their path and duration.
Install: tray Exit, overwrite the 4 files in C:\Novarr\,
keep novagrab-config.ps1, novagrab-state.json, and NovaGrab.exe,
restart from tray, Ctrl+F5. Header should read Novarr v1.6.6.
No new config info needed.

v1.6.7: already-have library fix.
- Project Nova writes nova-library.json as one object with separate
  shows, movies and unsorted arrays. Novarr was loading only the
  first array it found (movies), so every show was invisible to the
  already-have check and existing episodes could be grabbed again.
  All arrays are now merged, and the monitor log line shows the
  counts it loaded (shows=... movies=... unsorted=...).
- Season packs are skipped when that season is already in the
  library; multi-episode candidates are skipped when every listed
  episode is already in the library.
- A title/episode already grabbed under a different hash is not
  queued again while the library catches up (re-grab-if-missing
  cooldown still applies when it is confirmed missing).
- A copy whose quality cannot be read from the library no longer
  counts as an upgrade target.
Install: tray Exit, overwrite the 4 files in C:\Novarr\,
keep novagrab-config.ps1, novagrab-state.json, and NovaGrab.exe,
restart from tray, Ctrl+F5. Header should read Novarr v1.6.7.
No new config info needed. Clear Queue once after installing to
drop duplicate entries queued before this fix; then Monitor Now
and check the log library counts line.
