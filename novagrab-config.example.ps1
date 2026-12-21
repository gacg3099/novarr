# Novarr config example.
# EASIEST: skip this file - on first run Novarr shows a setup wizard
# in the browser (debrid / DMM sponsor / optional TMDB
# keys + a local login password). Keys are saved only on this PC,
# shown masked, never logged. This example remains for advanced
# options (port, interval, library path, extra providers).
# If you do use it: copy to novagrab-config.ps1, fill keys LOCALLY.
# Never paste real keys in chat.
# novagrab-config.ps1 is loaded by novagrab.ps1 at startup; restart
# Novarr after changing it.

$script:NGConfig = @{
    # Local web UI / API port. UI: http://127.0.0.1:8897/
    Port = 8897

    # DRY-RUN starts ON. While ON, Novarr only scores and records what
    # it WOULD grab - it never calls any debrid service.
    # This is the starting default; the UI toggle (with a typed confirm
    # the first time you go live) is saved in novagrab-state.json.
    DryRun = $true

    # Re-grab if missing (default ON, also a toggle in Settings):
    # if a wanted title/episode drops out of the library, a release
    # grabbed before may be grabbed again (blocklist still blocks).
    # RegrabCooldownHours stops the same hash re-grabbing over and
    # over while the library catches up after a grab.
    RegrabIfMissing = $true
    RegrabCooldownHours = 24

    # Release-date gate (movies): Novarr will not search for a movie
    # before its TMDB release date - anything claiming to be a WEB
    # copy before then is fake/short. ReleaseDateGraceDays opens the
    # gate that many days early (0 = release day). Per wanted item
    # "Allow early" and per profile "Allow early releases" override.
    ReleaseDateGraceDays = 0

    # Fail-safe: if NovaLibraryJsonPath is set but the file is
    # missing/unreadable/empty, the monitor skips all grabs instead
    # of assuming everything is missing. Set $false only if you
    # really want grabs with no already-have check.
    RequireLibraryForGrabs = $true

    # Automatic monitor interval in the server. 0 = manual only.
    MonitorIntervalMinutes = 60

    # Minimum seconds between calls to the same provider index API.
    ProviderMinIntervalSeconds = 5

    # Retries on HTTP 429 (rate limited), with backoff. Applies to
    # provider fetches and debrid calls.
    MaxApiRetries = 2

    # --- Debrid keys (placeholders - replace locally, never share) ---
    RealDebridApiKey = "PASTE_YOUR_REAL_DEBRID_API_KEY_HERE"
    TorBoxApiKey = "PASTE_YOUR_TORBOX_API_KEY_HERE"
    # Optional extra grab targets - fill only services you use;
    # placeholders are ignored quietly. Profile targets can pick
    # any mix, or "Any configured" for every service with a key.
    AllDebridApiKey = "PASTE_YOUR_ALLDEBRID_API_KEY_HERE"
    PremiumizeApiKey = "PASTE_YOUR_PREMIUMIZE_API_KEY_HERE"
    OffcloudApiKey = "PASTE_YOUR_OFFCLOUD_API_KEY_HERE"
    DebridLinkApiKey = "PASTE_YOUR_DEBRID_LINK_API_KEY_HERE"
    PutIoApiKey = "PASTE_YOUR_PUTIO_OAUTH_TOKEN_HERE"

    # Optional: TMDB API key for the poster picker (search-and-add with
    # posters, like Sonarr/Radarr). Get a free key at
    # themoviedb.org -> Settings -> API. Fill LOCALLY only; the key is
    # used server-side and never sent to the browser or logs. Leave the
    # placeholder and poster search stays off - manual entry still works.
    TmdbApiKey = "PASTE_YOUR_TMDB_API_KEY_HERE"

    # TorBox create options.
    TorBoxAllowZip = $false
    TorBoxAddOnlyIfCached = $false
    TorBoxSeed = 1

    # Optional: path to a Nova library JSON export for the already-have
    # / upgrade check. Leave empty to skip that check.
    # Accepted shapes: a JSON array, or {items:[...]} / {titles:[...]} /
    # {library:[...]}. Items: {title, year, type, season, episode,
    # quality} (name/resolution/path/file are also understood).
    # Example: NovaLibraryJsonPath = "C:\path\to\nova-library.json"
    NovaLibraryJsonPath = ""

    # --- Providers (index APIs you configure) ---
    # dmm-sponsor ships Enabled = $true so a fresh config works as
    # soon as the real DMM key is filled in. While ApiKey is still
    # the placeholder the monitor skips it with a warning - nothing
    # is searched and nothing can be grabbed. The other example
    # providers stay disabled until you configure them.
    # RECOMMENDED: the DMM sponsor preset below. Sponsors get a Torznab
    # feed from Debrid Media Manager itself - no Prowlarr/Jackett needed.
    #   1. Copy the dmm-sponsor block into novagrab-config.ps1.
    #   2. ApiKey = your DMM API key from Gatekeeper
    #      (gatekeeper.debridmediamanager.com, shown after sponsoring;
    #      same key as dmm_api_key in zurg config). Fill it LOCALLY only.
    #   3. Restart Novarr and click Test beside dmm-sponsor (caps +
    #      a tiny key-check search; grabs nothing). Enabled already
    #      defaults to $true; the placeholder key keeps it inert
    #      (skipped with a warning) until your real key is in.
    # Feed variants (change only the BaseUrl tail; Novarr appends
    # /api itself, do NOT add /api to BaseUrl):
    #   .../api/torznab/rd/cached   Real-Debrid cached only (preset)
    #   .../api/torznab/tb/cached   TorBox cached only (link your TorBox
    #                               key on debridmediamanager.com/torznab
    #                               first, or the feed refuses)
    #   .../api/torznab/rd/tb/cached cached on either (TorBox key linked)
    #   .../api/torznab             everything, cached ranked first
    # Cached releases score CachedBonus extra points; CachedOnly = $true
    # also hard-rejects known-uncached releases. DMM search budget is
    # about 20 searches/minute per key - the monitor interval is fine.
    # Wanted items may carry IMDb/TMDB/TVDB IDs: DMM uses imdbid
    # (movie + TV) and tvdbid (TV). tmdbid is only sent to providers
    # with SupportsTmdbId = $true (DMM does not document it).
    # Other options:
    #   torznab - a direct Torznab indexer, or an optional Jackett feed.
    #             Jackett feed shape (Copy Torznab Feed in Jackett):
    #             http://127.0.0.1:9117/api/v2.0/indexers/<indexer-id>/results/torznab/
    #             Novarr appends /api?t=movie|tvsearch&apikey=... itself.
    #   newznab - a Newznab indexer base URL (Novarr appends /api).
    #             Note: Newznab results are NZB links, not magnets, so
    #             they score but cannot be grabbed via debrid.
    #   json    - your own JSON index API URL template. Placeholders:
    #             {query} {title} {year} {type} {season} {episode}
    #             {cat} {apikey}. Must return an array, or
    #             {results:[...]} / {candidates:[...]}, items shaped
    #             {title, magnet, hash, sizeGB, seeders, language}.
    #   manual  - no search; Score Test paste only.
    # ApiKey values are placeholders: replace LOCALLY in
    # novagrab-config.ps1 only, never paste real keys in chat.
    # Categories default to the standard Newznab/Torznab movie (2000s)
    # and TV (5000s) sets; override per provider if your indexer differs.
    # For the other providers keep Enabled = $false until the URL/key
    # are really yours, then use Test in the Novarr UI (dry-run
    # test, grabs nothing) before enabling one for the monitor.
    # NOTE: an existing novagrab-config.ps1 is never rewritten by an
    # upgrade - if your dmm-sponsor block still says Enabled = $false,
    # change it to $true once, by hand, and restart Novarr.
    Providers = @(
        @{
            Name = "dmm-sponsor"
            Preset = "dmm-sponsor"
            Type = "torznab"
            Enabled = $true
            BaseUrl = "https://debridmediamanager.com/api/torznab/rd/cached"
            ApiKey = "PASTE_YOUR_DMM_SPONSOR_API_KEY_HERE"
            MovieCategories = "2000,2030,2040,2045"
            TvCategories = "5000,5030,5040,5045"
            Limit = 100
            CachedOnly = $true
            CachedBonus = 20
            ValidateKeyOnTest = $true
            SupportsTmdbId = $false
        }
        @{
            Name = "my-torznab"
            Type = "torznab"
            Enabled = $false
            BaseUrl = "https://example.invalid/torznab"
            ApiKey = "PASTE_YOUR_PROVIDER_API_KEY_HERE"
            MovieCategories = "2000,2010,2020,2030,2040,2045,2050,2060"
            TvCategories = "5000,5010,5020,5030,5040,5045,5050,5060,5070,5080"
            Limit = 100
        }
        @{
            Name = "my-newznab"
            Type = "newznab"
            Enabled = $false
            BaseUrl = "https://example.invalid"
            ApiKey = "PASTE_YOUR_PROVIDER_API_KEY_HERE"
            MovieCategories = "2000,2010,2020,2030,2040,2045,2050,2060"
            TvCategories = "5000,5010,5020,5030,5040,5045,5050,5060,5070,5080"
            Limit = 100
        }
        @{
            Name = "my-json-index"
            Type = "json"
            Enabled = $false
            UrlTemplate = "https://example.invalid/search?q={query}&type={type}&cat={cat}"
            ApiKey = "PASTE_YOUR_PROVIDER_API_KEY_HERE"
        }
        @{
            Name = "manual-paste"
            Type = "manual"
            Enabled = $false
        }
    )
}
