class SettingsService
  MIN_HEALTH_CHECK_INTERVAL = 60

  MANUAL_SAVE_SETTING_GROUPS = {
    indexer: %w[
      indexer_provider prowlarr_url prowlarr_api_key jackett_url jackett_api_key
      newznab_url newznab_api_key prowlarr_tags jackett_indexer_filter
    ],
    library_platform: %w[
      library_platform audiobookshelf_url audiobookshelf_api_key
      bookorbit_url bookorbit_username bookorbit_password
      grimmory_url grimmory_username grimmory_password
      audiobookshelf_audiobook_library_id audiobookshelf_ebook_library_id
      audiobookshelf_comicbook_library_id audiobookshelf_audiobook_scan_library_ids
      audiobookshelf_ebook_scan_library_ids audiobookshelf_comicbook_scan_library_ids
    ],
    anna_archive: %w[anna_archive_enabled anna_archive_url anna_archive_api_key],
    zlibrary: %w[zlibrary_enabled zlibrary_url zlibrary_email zlibrary_password zlibrary_remix_userid zlibrary_remix_userkey],
    hardcover: %w[
      hardcover_enabled hardcover_api_token hardcover_oauth_client_id hardcover_oauth_client_secret
      hardcover_oauth_redirect_uri hardcover_oauth_device_flow_enabled hardcover_allow_personal_access
    ],
    google_books: %w[google_books_enabled google_books_api_key],
    comic_vine: %w[comic_vine_enabled comic_vine_api_key],
    discord: %w[discord_enabled discord_webhook_url],
    oidc: %w[
      oidc_enabled oidc_auto_redirect oidc_provider_name oidc_issuer oidc_client_id
      oidc_client_secret oidc_scopes oidc_link_existing_users oidc_auto_create_users
      oidc_default_role
    ],
    webhook: %w[webhook_enabled webhook_url webhook_token],
    download: %w[allow_nonatomic_nfs_directory_publication],
    telegram: %w[
      telegram_enabled telegram_update_mode telegram_bot_token telegram_bot_username
      telegram_webhook_secret telegram_request_username
    ]
  }.freeze
  MANUAL_SAVE_SETTING_KEYS = MANUAL_SAVE_SETTING_GROUPS.values.flatten.uniq.freeze
  DEFAULT_ANNA_ARCHIVE_URL = "https://annas-archive.gl"
  PREFERRED_EAPI_HOSTS = %w[
    z-lib.gd
    z-lib.gl
    z-library.ec
    zlib.bz
    article.sk
    articles.sk
  ].freeze
  LEGACY_ZLIBRARY_URLS = %w[https://z-library.sk https://z-library.bz https://z-library.rs].freeze
  DEFAULT_ZLIBRARY_URLS = (
    PREFERRED_EAPI_HOSTS.map { |host| "https://#{host}" } + LEGACY_ZLIBRARY_URLS
  ).join("\n")
  ENV_OVERRIDE_PREFIX = "SHELFARR_SETTING_"
  FILE_SIZE_LIMIT_KEYS = %i[
    ebook_min_file_size ebook_max_file_size
    audiobook_min_file_size audiobook_max_file_size
  ].freeze
  FILE_SIZE_LIMIT_PAIRS = [
    %i[ebook_min_file_size ebook_max_file_size],
    %i[audiobook_min_file_size audiobook_max_file_size]
  ].freeze
  FILE_SIZE_UNITS = {
    "B" => 1,
    "KB" => 1024,
    "MB" => 1024 * 1024,
    "GB" => 1024 * 1024 * 1024
  }.freeze
  FILE_SIZE_PATTERN = /\A(\d+(?:\.\d+)?)(?:\s*(KB|MB|GB|B))?\z/i

  DOWNLOAD_TYPES = %w[torrent usenet direct].freeze
  COMPLETED_DOWNLOAD_IMPORT_MODES = %w[copy move hardlink reference].freeze
  LIBRARY_IMPORT_PERMISSION_KEYS = %i[library_import_file_mode library_import_folder_mode].freeze
  LIBRARY_IMPORT_MODE_FORMAT = /\A[0-7]{3,4}\z/
  LIBRARY_IMPORT_FOLDER_OWNER_BITS = 0o700
  LIBRARY_PLATFORMS = %w[audiobookshelf bookorbit grimmory].freeze
  INDEXER_SEARCH_SCOPES = %w[broad strict unrestricted custom].freeze
  INDEXER_SEARCH_SCOPE_OPTIONS = {
    "broad" => {
      label: "Broad (recommended)",
      description: "Search Shelfarr's book categories, then supplement with a category-less search that filters out non-book releases and keeps matches by quality."
    },
    "strict" => {
      label: "Strict",
      description: "Search only Shelfarr's default book categories."
    },
    "unrestricted" => {
      label: "Unrestricted",
      description: "Search without category filters and rely on non-book detection and match quality filtering."
    },
    "custom" => {
      label: "Custom",
      description: "Search only the custom category IDs configured below."
    }
  }.freeze
  DEFAULT_INDEXER_CATEGORY_IDS = {
    audiobook: [ 3030 ],
    ebook: [ 7020, 7000 ],
    comicbook: [ 7030 ],
    all_books: [ 3030, 7020, 7000, 7030 ]
  }.freeze
  DEFAULT_REQUEST_FORMATS = %w[ask audiobook ebook both].freeze
  DEFAULT_REQUEST_FORMAT_OPTIONS = [
    [ "Ask each time", "ask" ],
    [ "Audiobook", "audiobook" ],
    [ "Ebook", "ebook" ],
    [ "Both", "both" ]
  ].freeze
  DOWNLOAD_TYPE_OPTIONS = {
    "torrent" => {
      label: "Torrent",
      description: "Tracker and magnet-link releases"
    },
    "usenet" => {
      label: "Usenet",
      description: "NZB releases sent to a usenet client"
    },
    "direct" => {
      label: "Direct",
      description: "Integration downloads such as Anna's Archive, Z-Library, Project Gutenberg, and LibriVox"
    }
  }.freeze

  DEFINITIONS = {
    indexer_provider: { type: "string", default: "", category: "indexer", description: "Active indexer provider. Leave unset on upgrades to keep legacy Prowlarr configuration." },
    indexer_search_scope: { type: "string", default: "broad", category: "indexer", description: "How broadly Shelfarr should search indexer categories." },
    indexer_custom_audiobook_categories: { type: "string", default: "", category: "indexer", description: "Audiobook category IDs separated by commas, spaces, or new lines. Used when search scope is Custom. Leave blank to use Shelfarr defaults." },
    indexer_custom_ebook_categories: { type: "string", default: "", category: "indexer", description: "Ebook category IDs separated by commas, spaces, or new lines. Used when search scope is Custom. Leave blank to use Shelfarr defaults." },
    indexer_custom_comicbook_categories: { type: "string", default: "", category: "indexer", description: "Comics & Manga category IDs separated by commas, spaces, or new lines. Used when search scope is Custom. Leave blank to use Shelfarr defaults." },
    prowlarr_url: { type: "string", default: "", category: "indexer", description: "Base URL for the Prowlarr service. Use the Docker service name or a LAN IP (for example, http://prowlarr:9696)." },
    prowlarr_api_key: { type: "string", default: "", category: "indexer", description: "API key from Prowlarr Settings > General" },
    prowlarr_tags: { type: "string", default: "", category: "indexer", description: "Comma-separated tag IDs or names to filter Prowlarr indexers (leave empty for all indexers)" },
    jackett_url: { type: "string", default: "", category: "indexer", description: "Base URL for Jackett instance (e.g., http://localhost:9117)" },
    jackett_api_key: { type: "string", default: "", category: "indexer", description: "API key from Jackett dashboard" },
    jackett_indexer_filter: { type: "string", default: "all", category: "indexer", description: "Jackett indexer filter for Torznab queries. Use 'all' for every indexer, or a specific Jackett filter such as 'tag:books'." },
    newznab_url: { type: "string", default: "", category: "indexer", description: "Newznab-compatible API URL for NZBHydra2 or another Newznab provider (e.g., http://localhost:5076)" },
    newznab_api_key: { type: "string", default: "", category: "indexer", description: "API key from NZBHydra2 or your Newznab provider" },

    # Download Settings (clients are now managed separately via Admin > Download Clients)
    preferred_download_types: { type: "json", default: '["torrent","usenet","direct"]', category: "download", description: "Download types in preference order. Higher-ranked types are preferred when multiple result types are available." },
    download_check_interval: { type: "integer", default: 60, category: "download", description: "Seconds between download status checks" },
    download_enqueue_timeout_minutes: { type: "integer", default: 5, category: "download", description: "Minutes a download may stay queued in Shelfarr before being flagged as never dispatched to the download client" },
    post_processing_source_path_retries: { type: "integer", default: 10, category: "download", description: "Number of post-processing retries while waiting for completed download files to appear" },
    completed_download_import_mode: { type: "string", default: "copy", category: "download", description: "Choose Copy, Move, Hardlink, or Reference. Hardlink requires one container-visible filesystem; unsupported or cross-filesystem links fall back to copy. Reference creates a library symlink to the download path (for debrid/rclone mounts) and never copies bytes." },
    library_import_file_mode: { type: "string", default: "", category: "download", description: "Optional octal mode for files Shelfarr copies or moves into the library, for example 0664. The mode must include owner read permission so Shelfarr can verify and serve the file. Leave blank to leave file permissions unchanged. Hardlinked imports are skipped because they share the download file's inode, so chmod would change that download too; any library file with more than one link is skipped for the same reason. Unsupported hardlinks that fall back to a copy still use this mode. Reference symlinks are left unchanged. A chmod failure, such as on NFS or SMB, is logged and does not fail the import." },
    library_import_folder_mode: { type: "string", default: "", category: "download", description: "Optional octal mode for folders under the library root that contain an import, for example 0775. The mode must include owner read, write, and execute. It is applied after the import is published, not while directories are created. Leave blank to leave folder permissions unchanged. The configured library root is never changed. A chmod failure, such as on NFS or SMB, is logged and does not fail the import." },
    split_audiobook_bundle_imports: { type: "boolean", default: false, category: "download", description: "Split releases containing multiple self-contained M4B/AAX books into per-book folders. MP3, FLAC, and other chapter-based releases stay together." },
    remove_completed_usenet_downloads: { type: "boolean", default: true, category: "download", description: "Remove usenet downloads from client after successful import" },
    precreate_download_archives: { type: "boolean", default: false, category: "download", description: "Pre-create cached ZIP archives for eligible non-reference directory imports after library scan and completion notification so the first download is instant. When disabled, cached archives are created lazily in tmp/downloads. Reference-mode directory downloads cannot be cached and create a one-shot ZIP in the container's OS temp directory instead. Keep both locations disk-backed before downloading large books; tmpfs can OOM-kill the worker." },

    library_platform: { type: "string", default: "audiobookshelf", category: "audiobookshelf", description: "Library platform to sync and scan: audiobookshelf, bookorbit, or grimmory" },
    audiobookshelf_url: { type: "string", default: "", category: "audiobookshelf", description: "Base URL for Audiobookshelf. Use the Docker service name or a LAN IP (for example, http://audiobookshelf:13378)." },
    audiobookshelf_api_key: { type: "string", default: "", category: "audiobookshelf", description: "API token from Audiobookshelf user settings" },
    bookorbit_url: { type: "string", default: "", category: "audiobookshelf", description: "Base URL for BookOrbit (e.g., http://localhost:3000)" },
    bookorbit_username: { type: "string", default: "", category: "audiobookshelf", description: "BookOrbit username with library access and scan permissions" },
    bookorbit_password: { type: "string", default: "", category: "audiobookshelf", description: "BookOrbit password used to obtain an API access token" },
    grimmory_url: { type: "string", default: "", category: "audiobookshelf", description: "Base URL for Grimmory (e.g., http://localhost:5173)" },
    grimmory_username: { type: "string", default: "", category: "audiobookshelf", description: "Grimmory username with library access and refresh permissions" },
    grimmory_password: { type: "string", default: "", category: "audiobookshelf", description: "Grimmory password used to obtain an API access token" },
    audiobookshelf_audiobook_library_id: { type: "string", default: "", category: "audiobookshelf", description: "Library ID for audiobooks on the active library platform" },
    audiobookshelf_ebook_library_id: { type: "string", default: "", category: "audiobookshelf", description: "Library ID for ebooks on the active library platform" },
    audiobookshelf_comicbook_library_id: { type: "string", default: "", category: "audiobookshelf", description: "Library ID for Comics & Manga on the active library platform" },
    audiobookshelf_audiobook_scan_library_ids: { type: "string", default: "", category: "audiobookshelf", description: "Additional library IDs to scan for audiobook duplicate detection (comma-separated). Delivery still goes to the Audiobook Library above." },
    audiobookshelf_ebook_scan_library_ids: { type: "string", default: "", category: "audiobookshelf", description: "Additional library IDs to scan for ebook duplicate detection (comma-separated). Delivery still goes to the Ebook Library above." },
    audiobookshelf_comicbook_scan_library_ids: { type: "string", default: "", category: "audiobookshelf", description: "Additional library IDs to scan for Comics & Manga duplicate detection (comma-separated). Delivery still goes to the Comics & Manga Library above." },
    audiobookshelf_library_sync_interval: { type: "integer", default: 3600, category: "audiobookshelf", description: "Seconds between automatic library inventory sync jobs" },

    audiobook_output_path: { type: "string", default: "/audiobooks", category: "paths", description: "Directory for completed audiobooks" },
    ebook_output_path: { type: "string", default: "/ebooks", category: "paths", description: "Directory for completed ebooks" },
    comicbook_output_path: { type: "string", default: "/comics", category: "paths", description: "Directory for completed Comics & Manga" },
    audiobook_path_template: { type: "string", default: "{author}/{title}", category: "paths", description: "Folder structure for audiobooks. Leave blank to place files directly in the audiobook output directory. Variables include {author}, {authorSort}, {title}, {titleSort}, {year}, {publisher}, {language}, {series}, {seriesSort}, {seriesNum:00}, {narrator}. Optional suffix text is supported inside braces, e.g. {series/} or {series - }." },
    ebook_path_template: { type: "string", default: "{author}/{title}", category: "paths", description: "Folder structure for ebooks. Leave blank to place files directly in the ebook output directory. Variables include {author}, {authorSort}, {title}, {titleSort}, {year}, {publisher}, {language}, {series}, {seriesSort}, {seriesNum:00}, {narrator}. Optional suffix text is supported inside braces, e.g. {series/} or {series - }." },
    comicbook_path_template: { type: "string", default: "{series/}{title}", category: "paths", description: "Folder structure for Comics & Manga. Leave blank to place files directly in the comic output directory. Variables include {author}, {authorSort}, {title}, {titleSort}, {year}, {publisher}, {language}, {series}, {seriesSort}, {seriesNum:00}, {narrator}. Optional suffix text is supported inside braces, e.g. {series/} or {series - }." },
    audiobook_filename_template: { type: "string", default: "{author} - {title}", category: "paths", description: "Filename for audiobooks (extension added automatically). Variables include {author}, {authorSort}, {title}, {titleSort}, {year}, {publisher}, {language}, {series}, {seriesSort}, {seriesNum:00}, {narrator}. Optional suffix text is supported inside braces, e.g. {series - }." },
    ebook_filename_template: { type: "string", default: "{author} - {title}", category: "paths", description: "Filename for ebooks (extension added automatically). Variables include {author}, {authorSort}, {title}, {titleSort}, {year}, {publisher}, {language}, {series}, {seriesSort}, {seriesNum:00}, {narrator}. Optional suffix text is supported inside braces, e.g. {series - }." },
    comicbook_filename_template: { type: "string", default: "{series - }{seriesNum:00 - }{title}", category: "paths", description: "Filename for Comics & Manga (extension added automatically). Variables include {author}, {authorSort}, {title}, {titleSort}, {year}, {publisher}, {language}, {series}, {seriesSort}, {seriesNum:00}, {narrator}. Optional suffix text is supported inside braces, e.g. {series - }." },
    download_remote_path: { type: "string", default: "", category: "paths", description: "Download client path (host path, e.g., /mnt/media/Torrents/Completed)" },
    download_local_path: { type: "string", default: "/downloads", category: "paths", description: "Container path for downloads (e.g., /downloads)" },
    allow_nonatomic_nfs_directory_publication: {
      type: "boolean",
      default: false,
      category: "paths",
      env_overridable: true,
      description: "Allow directory imports, source cleanup, and library deletion on NFS filesystems that reject atomic no-replace renames. Enable only when Shelfarr is the sole writer: a concurrently created empty destination or quarantine name could otherwise be replaced."
    },

    setup_wizard_completed: { type: "boolean", default: false, category: "setup", description: "The first-run setup wizard has been finished or skipped" },
    immediate_search_enabled: { type: "boolean", default: true, category: "queue", description: "Start searching immediately when a request is created (instead of waiting for queue cycle)" },
    auto_approve_requests: { type: "boolean", default: false, category: "queue", description: "Automatically enqueue search immediately for requests created by non-admin users" },
    default_request_format: { type: "string", default: "ask", category: "queue", description: "Saved default for API compatibility. In Shelfarr, requesters choose the formats for each book." },
    queue_batch_size: { type: "integer", default: 5, category: "queue", description: "Number of requests to process per queue run" },
    rate_limit_delay: { type: "integer", default: 2, category: "queue", description: "Seconds between API calls" },
    max_retries: { type: "integer", default: 10, category: "queue", description: "Maximum retry attempts before flagging for attention" },

    retry_base_delay_hours: { type: "integer", default: 24, category: "queue", description: "Base delay in hours before retrying not_found requests" },
    retry_max_delay_days: { type: "integer", default: 7, category: "queue", description: "Maximum delay in days between retries" },

    open_library_enabled: { type: "boolean", default: true, category: "open_library", description: "Enable Open Library as a metadata provider" },
    open_library_search_limit: { type: "integer", default: 20, category: "open_library", description: "Maximum number of search results to return" },

    google_books_enabled: { type: "boolean", default: true, category: "google_books", description: "Enable Google Books as a metadata provider" },
    google_books_api_key: { type: "string", default: "", category: "google_books", description: "Optional Google Books API key. Leave blank to use anonymous public access; add a key for dedicated quota and more reliable requests." },
    google_books_search_limit: { type: "integer", default: 20, category: "google_books", description: "Maximum number of Google Books search results to return" },

    dnb_enabled: { type: "boolean", default: false, category: "dnb", description: "Enable the Deutsche Nationalbibliothek (German National Library) as a metadata provider. Best coverage for German-language books. No API key required." },
    dnb_search_limit: { type: "integer", default: 20, category: "dnb", description: "Maximum number of Deutsche Nationalbibliothek search results to return (1-100)" },

    comic_vine_enabled: { type: "boolean", default: true, category: "comic_vine", description: "Enable Comic Vine as a Comics & Manga metadata provider when an API key is configured" },
    comic_vine_api_key: { type: "string", default: "", category: "comic_vine", description: "Comic Vine API key for Comics & Manga metadata" },
    comic_vine_search_limit: { type: "integer", default: 10, category: "comic_vine", description: "Maximum number of Comic Vine search results to return" },

    health_check_interval: { type: "integer", default: 300, category: "health", description: "Seconds between system health checks (minimum: 60; default: 300)" },

    auto_select_enabled: { type: "boolean", default: false, category: "auto_select", description: "Automatically select the best search result without admin intervention" },
    auto_select_min_seeders: { type: "integer", default: 1, category: "auto_select", description: "Minimum seeders required for auto-selection (torrent only)" },
    auto_select_confidence_threshold: { type: "integer", default: 90, category: "auto_select", description: "Minimum confidence score (0-100) for auto-selection" },

    ebook_approved_formats: { type: "json", default: "[]", category: "format_preferences", description: "Comma-separated ebook formats that may be auto-selected (leave blank to allow any detected format)" },
    ebook_rejected_formats: { type: "json", default: "[]", category: "format_preferences", description: "Comma-separated ebook formats that should never be auto-selected" },
    ebook_preferred_formats: { type: "json", default: "[]", category: "format_preferences", description: "Comma-separated ebook formats in preference order, from best to worst" },
    ebook_min_file_size: { type: "string", default: "", category: "format_preferences", description: "Optional minimum ebook size. Leave blank to keep scoring unchanged. A number alone is megabytes; KB, MB, and GB also work. A smaller release is scored down and kept for manual review. Releases with no reported size are unchanged." },
    ebook_max_file_size: { type: "string", default: "", category: "format_preferences", description: "Optional maximum ebook size. Leave blank to keep scoring unchanged. A number alone is megabytes; KB, MB, and GB also work. A larger release is scored down and kept for manual review. Releases with no reported size are unchanged." },
    audiobook_approved_formats: { type: "json", default: "[]", category: "format_preferences", description: "Comma-separated audiobook formats that may be auto-selected (leave blank to allow any detected format)" },
    audiobook_rejected_formats: { type: "json", default: "[]", category: "format_preferences", description: "Comma-separated audiobook formats that should never be auto-selected" },
    audiobook_preferred_formats: { type: "json", default: "[]", category: "format_preferences", description: "Comma-separated audiobook formats in preference order, from best to worst" },
    audiobook_prefer_single_file: { type: "boolean", default: false, category: "format_preferences", description: "Prefer single-file audiobook releases (for example .m4b) over chapter-split releases when detected" },
    audiobook_prefer_higher_bitrate: { type: "boolean", default: false, category: "format_preferences", description: "Prefer higher bitrate audiobook releases when the bitrate can be inferred from the title" },
    audiobook_min_file_size: { type: "string", default: "", category: "format_preferences", description: "Optional minimum audiobook size. Leave blank to keep scoring unchanged. A number alone is megabytes; KB, MB, and GB also work. A smaller release is scored down and kept for manual review. Releases with no reported size are unchanged." },
    audiobook_max_file_size: { type: "string", default: "", category: "format_preferences", description: "Optional maximum audiobook size. Leave blank to keep scoring unchanged. A number alone is megabytes; KB, MB, and GB also work. A larger release is scored down and kept for manual review. Releases with no reported size are unchanged." },

    default_language: { type: "string", default: "en", category: "language", description: "Default language for new requests" },
    enabled_languages: { type: "json", default: '["en"]', category: "language", description: "Languages available for selection when creating requests" },
    metadata_prefer_default_language: { type: "boolean", default: false, category: "language", description: "Rank metadata search results in the default language above editions in other languages. Deutsche Nationalbibliothek and Google Books report the edition language; results without one count as another language." },
    min_match_confidence: { type: "integer", default: 50, category: "language", description: "Minimum confidence score (0-100) for keeping results from category-less indexer searches. When nothing clears it, the best few low-confidence results are kept for manual review instead of returning an empty search." },

    github_repo: { type: "string", default: "Pedro-Revez-Silva/shelfarr", category: "updates", description: "GitHub repository for update notifications" },

    auth_disabled: { type: "boolean", default: false, category: "security", description: "Disable password authentication (username-only login for trusted networks). Can also be set via DISABLE_AUTH env var." },
    session_max_age_days: { type: "integer", default: 30, category: "security", description: "Maximum session age in days before requiring re-login" },
    login_lockout_threshold: { type: "integer", default: 5, category: "security", description: "Failed login attempts before temporary lockout" },
    login_lockout_duration_minutes: { type: "integer", default: 15, category: "security", description: "Duration of login lockout in minutes" },
    api_token: { type: "string", category: "security", default: SecureRandom.base58(32), description: "Authentication token for the API" },
    allow_user_uploads: { type: "boolean", default: false, category: "security", description: "Allow non-admin users to upload book files directly" },

    anna_archive_enabled: { type: "boolean", default: false, category: "anna_archive", description: "Enable Anna's Archive as an additional search source for ebooks and audiobooks" },
    anna_archive_url: { type: "string", default: DEFAULT_ANNA_ARCHIVE_URL, category: "anna_archive", description: "Anna's Archive HTTPS base URLs to try. Shelfarr uses the first compatible public URL." },
    anna_archive_api_key: { type: "string", default: "", category: "anna_archive", description: "Member API key from Anna's Archive (requires donation)" },
    flaresolverr_url: { type: "string", default: "", category: "anna_archive", description: "FlareSolverr URL for bypassing DDoS protection (e.g., http://flaresolverr:8191). Isolate FlareSolverr from private and metadata networks." },

    zlibrary_enabled: { type: "boolean", default: false, category: "zlibrary", description: "Enable Z-Library as an additional ebook search and direct download source. This unofficial integration may break if the service changes." },
    zlibrary_url: { type: "string", default: DEFAULT_ZLIBRARY_URLS, category: "zlibrary", description: "Z-Library base URLs to try. Shelfarr probes each one and uses the first domain that serves the eAPI. Add or remove domains to match the mirrors that work for you." },
    zlibrary_email: { type: "string", default: "", category: "zlibrary", description: "Z-Library account email used for login" },
    zlibrary_password: { type: "string", default: "", category: "zlibrary", description: "Z-Library account password used for login" },
    zlibrary_remix_userid: { type: "string", default: "", category: "zlibrary", description: "Optional saved session: the remix_userid cookie from a browser signed in to Z-Library. Used only when Email or Password is blank, so clear Email to switch from password login." },
    zlibrary_remix_userkey: { type: "string", default: "", category: "zlibrary", description: "The remix_userkey cookie from the same browser session. Set it with the user ID to use the saved session." },

    librivox_enabled: { type: "boolean", default: false, category: "librivox", description: "Enable LibriVox as a free public-domain audiobook source" },
    librivox_url: { type: "string", default: "https://librivox.org", category: "librivox", description: "LibriVox base URL" },
    librivox_search_limit: { type: "integer", default: 20, category: "librivox", description: "Maximum number of LibriVox audiobook results to return" },

    gutenberg_enabled: { type: "boolean", default: false, category: "gutenberg", description: "Enable Project Gutenberg as a free public-domain ebook source" },
    gutenberg_url: { type: "string", default: "https://www.gutenberg.org", category: "gutenberg", description: "Project Gutenberg OPDS catalog base URL" },
    gutenberg_search_limit: { type: "integer", default: 10, category: "gutenberg", description: "Maximum number of Project Gutenberg ebook results to return" },

    ebooks_com_enabled: { type: "boolean", default: false, category: "ebooks_com", description: "Show DRM-free eBooks.com offers (Beta). Checkout and payment stay on eBooks.com. Confirm affiliate or partner permission before production use." },
    ebooks_com_country_code: { type: "string", default: "", category: "ebooks_com", description: "ISO 3166-1 two-letter buyer country code used for territorial availability, currency, and localized pricing (for example US, GB, or PT)." },
    ebooks_com_search_limit: { type: "integer", default: 5, category: "ebooks_com", description: "Maximum number of matching eBooks.com offers to show per request (1-10)." },

    hardcover_enabled: { type: "boolean", default: true, category: "hardcover", description: "Enable Hardcover as a metadata provider when an API token is configured" },
    hardcover_api_token: { type: "string", default: "", category: "hardcover", description: "API token from Hardcover account settings (hardcover.app/account/api)" },
    metadata_source: { type: "string", default: "auto", category: "hardcover", description: "Legacy metadata source selector. Auto uses all enabled providers; selecting a provider restricts metadata search to that provider." },
    metadata_provider_priority: { type: "string", default: "hardcover,openlibrary,google_books,dnb,comic_vine", category: "hardcover", description: "Comma-separated metadata provider priority used when merging duplicate search results. Available providers: hardcover, openlibrary, google_books, dnb, comic_vine." },
    hardcover_search_limit: { type: "integer", default: 10, category: "hardcover", description: "Maximum number of search results from Hardcover" },
    hardcover_oauth_client_id: { type: "string", default: "", category: "hardcover", description: "Client ID of the Hardcover developer app you registered for this Shelfarr instance. Lets each user connect their own Hardcover account for Want to Read and private lists.", env_overridable: true },
    hardcover_oauth_client_secret: { type: "string", default: "", category: "hardcover", description: "Client secret for a \"Web app (server-side)\" Hardcover app. Leave blank for a \"Mobile, desktop, or CLI\" (public) app.", env_overridable: true },
    hardcover_oauth_redirect_uri: { type: "string", default: "", category: "hardcover", description: "Optional. The exact redirect URI registered with Hardcover. Leave blank to use this Shelfarr address followed by /hardcover/connection/callback. Hardcover requires HTTPS except for localhost.", env_overridable: true },
    hardcover_oauth_device_flow_enabled: { type: "boolean", default: false, category: "hardcover", description: "Offer sign-in with a code at hardcover.app/link. Enable only if Device Authorization Grant is turned on for your Hardcover app; useful when Shelfarr has no HTTPS address." },
    hardcover_allow_personal_access: { type: "boolean", default: false, category: "hardcover", description: "Let users connect by pasting a personal Hardcover API key instead of signing in. Hardcover recommends OAuth for apps used by other people; only enable this for instances where every user trusts the administrator." },
    hardcover_sync_interval_hours: { type: "integer", default: 6, category: "hardcover", description: "Hours between automatic checks of followed Hardcover lists, Want to Read shelves, and authors (1-168)." },
    hardcover_max_requests_per_run: { type: "integer", default: 10, category: "hardcover", description: "Maximum automatic requests created for each user per sync interval, counting each format and all of the user's subscriptions. Additional books stay queued for the next interval; books users select themselves are not limited." },

    webhook_enabled: { type: "boolean", default: false, category: "webhook", description: "Send outbound webhook notifications for request lifecycle events", env_overridable: true },
    webhook_url: { type: "string", default: "", category: "webhook", description: "Webhook endpoint URL. Shelfarr sends a JSON payload for each enabled event.", env_overridable: true },
    webhook_token: { type: "string", default: "", category: "webhook", description: "Optional Bearer token for webhook authentication", env_overridable: true },
    webhook_events: { type: "string", default: "request_created,request_completed,request_failed,request_attention", category: "webhook", description: "Comma-separated webhook events to send", env_overridable: true },
    webhook_topic: { type: "string", default: "", category: "webhook", description: "Optional topic field included in webhook JSON payload (required by ntfy when posting to the server base URL)", env_overridable: true },

    discord_enabled: { type: "boolean", default: false, category: "discord", description: "Send native Discord webhook notifications for request lifecycle events" },
    discord_webhook_url: { type: "string", default: "", category: "discord", description: "Incoming Discord webhook URL for the channel that should receive notifications" },
    discord_events: { type: "string", default: "request_created,request_completed,request_failed,request_attention", category: "discord", description: "Comma-separated Discord notification events to send" },

    telegram_enabled: { type: "boolean", default: false, category: "telegram", description: "Enable the Telegram command integration" },
    telegram_update_mode: { type: "string", default: "polling", category: "telegram", description: "How Shelfarr receives Telegram updates. Polling works for local installs; webhook is optional for public HTTPS deployments." },
    telegram_bot_token: { type: "string", default: "", category: "telegram", description: "Bot token from BotFather. Required before accepting Telegram commands." },
    telegram_bot_username: { type: "string", default: "", category: "telegram", description: "Bot username without @. Commands addressed to other bots are ignored." },
    telegram_webhook_secret: { type: "string", default: "", category: "telegram", description: "Telegram webhook secret checked against X-Telegram-Bot-Api-Secret-Token" },
    telegram_allowed_chat_ids: { type: "string", default: "", category: "telegram", description: "Manual fallback allowlist for Telegram group chat IDs. Prefer approving groups with the pairing code below." },
    telegram_request_username: { type: "string", default: "", category: "telegram", description: "Shelfarr username used as the owner for Telegram group requests. Defaults to the first admin." },
    telegram_notification_events: { type: "string", default: "request_completed,request_failed,request_attention", category: "telegram", description: "Comma-separated request lifecycle events sent back to the authorized Telegram group that created the request" },

    oidc_enabled: { type: "boolean", default: false, category: "oidc", description: "Enable OpenID Connect (OIDC) single sign-on authentication", env_overridable: true },
    oidc_auto_redirect: { type: "boolean", default: false, category: "oidc", description: "Automatically start OIDC sign-in for unauthenticated users. Use /session/new?local=1 to access the local login form.", env_overridable: true },
    oidc_provider_name: { type: "string", default: "SSO", category: "oidc", description: "Display name for the OIDC provider (shown on login button)", env_overridable: true },
    oidc_issuer: { type: "string", default: "", category: "oidc", description: "OIDC issuer URL (e.g., https://auth.example.com/realms/master)", env_overridable: true },
    oidc_client_id: { type: "string", default: "", category: "oidc", description: "OIDC client ID from your identity provider", env_overridable: true },
    oidc_client_secret: { type: "string", default: "", category: "oidc", description: "OIDC client secret from your identity provider", env_overridable: true },
    oidc_scopes: { type: "string", default: "openid profile email", category: "oidc", description: "OIDC scopes to request (space-separated)", env_overridable: true },
    oidc_link_existing_users: { type: "boolean", default: false, category: "oidc", description: "When enabled, OIDC sign-in will link an unlinked local user whose username matches the OIDC preferred username or email prefix.", env_overridable: true },
    oidc_auto_create_users: { type: "boolean", default: false, category: "oidc", description: "Automatically create new users on first OIDC login", env_overridable: true },
    oidc_default_role: { type: "string", default: "user", category: "oidc", description: "Default role for auto-created OIDC users (user or admin)", env_overridable: true }
  }.freeze

  CATEGORIES = {
    "indexer" => "Indexer",
    "download" => "Download Settings",
    "audiobookshelf" => "Library Platform",
    "anna_archive" => "Anna's Archive",
    "zlibrary" => "Z-Library",
    "gutenberg" => "Project Gutenberg",
    "librivox" => "LibriVox",
    "ebooks_com" => "eBooks.com Store (Beta)",
    "hardcover" => "Hardcover",
    "google_books" => "Google Books",
    "dnb" => "Deutsche Nationalbibliothek",
    "comic_vine" => "Comic Vine",
    "paths" => "Output Paths",
    "queue" => "Queue Settings",
    "open_library" => "Open Library",
    "health" => "Health Monitoring",
    "auto_select" => "Auto-Selection",
    "format_preferences" => "Format Preferences",
    "language" => "Language & Matching",
    "updates" => "Updates",
    "security" => "Security",
    "webhook" => "Webhook Notifications",
    "discord" => "Discord Notifications",
    "telegram" => "Telegram Bot",
    "oidc" => "OIDC/SSO Authentication",
    "setup" => "Setup"
  }.freeze

  LABELS = {
    setup_wizard_completed: "Setup Wizard Completed",
    prowlarr_url: "Prowlarr URL",
    jackett_url: "Jackett URL",
    newznab_url: "Newznab URL",
    library_platform: "Active Library Platform",
    audiobookshelf_url: "Audiobookshelf URL",
    audiobookshelf_api_key: "Audiobookshelf API Key",
    bookorbit_url: "BookOrbit URL",
    bookorbit_username: "BookOrbit Username",
    bookorbit_password: "BookOrbit Password",
    grimmory_url: "Grimmory URL",
    grimmory_username: "Grimmory Username",
    grimmory_password: "Grimmory Password",
    ebooks_com_enabled: "Show DRM-free eBooks.com Offers",
    ebooks_com_country_code: "Buyer Country Code",
    ebooks_com_search_limit: "Offer Limit",
    allow_nonatomic_nfs_directory_publication: "Allow Non-Atomic NFS Directory Publication",
    auto_select_confidence_threshold: "Auto-Select Confidence Threshold",
    ebook_min_file_size: "Minimum Ebook Size",
    ebook_max_file_size: "Maximum Ebook Size",
    audiobook_min_file_size: "Minimum Audiobook Size",
    audiobook_max_file_size: "Maximum Audiobook Size",
    library_import_file_mode: "Library Import File Mode",
    library_import_folder_mode: "Library Import Folder Mode",
    precreate_download_archives: "Pre-create Download Archives",
    audiobookshelf_audiobook_library_id: "Audiobook Library",
    audiobookshelf_ebook_library_id: "Ebook Library",
    audiobookshelf_comicbook_library_id: "Comics & Manga Library",
    audiobookshelf_audiobook_scan_library_ids: "Additional Audiobook Libraries to Scan",
    audiobookshelf_ebook_scan_library_ids: "Additional Ebook Libraries to Scan",
    audiobookshelf_comicbook_scan_library_ids: "Additional Comics & Manga Libraries to Scan",
    audiobookshelf_library_sync_interval: "Library Sync Interval",
    zlibrary_remix_userid: "Z-Library User ID",
    zlibrary_remix_userkey: "Z-Library User Key",
    dnb_enabled: "Deutsche Nationalbibliothek Enabled",
    dnb_search_limit: "Deutsche Nationalbibliothek Search Limit",
    metadata_prefer_default_language: "Prefer Default Language in Search Results",
    hardcover_oauth_client_id: "Hardcover OAuth Client ID",
    hardcover_oauth_client_secret: "Hardcover OAuth Client Secret",
    hardcover_oauth_redirect_uri: "Hardcover OAuth Redirect URI",
    hardcover_oauth_device_flow_enabled: "Allow Sign-in With a Code",
    hardcover_allow_personal_access: "Allow Personal API Keys",
    hardcover_sync_interval_hours: "Reading List Sync Interval (hours)",
    hardcover_max_requests_per_run: "Automatic Requests per User per Run"
  }.freeze

  # Delivery/scan library settings keep ABS-era keys for compatibility, but the
  # labels must name the active platform so BookOrbit/Grimmory installs are not
  # misread as Audiobookshelf-only (#400).
  PLATFORM_SCOPED_LIBRARY_LABEL_KEYS = %i[
    audiobookshelf_audiobook_library_id
    audiobookshelf_ebook_library_id
    audiobookshelf_comicbook_library_id
    audiobookshelf_audiobook_scan_library_ids
    audiobookshelf_ebook_scan_library_ids
    audiobookshelf_comicbook_scan_library_ids
    audiobookshelf_library_sync_interval
  ].freeze

  class << self
    def label_for(key)
      key = key.to_sym
      base = LABELS.fetch(key, key.to_s.titleize)
      return base unless PLATFORM_SCOPED_LIBRARY_LABEL_KEYS.include?(key)

      platform = active_library_platform
      return base if platform == "audiobookshelf"

      "#{base} (#{LibraryPlatformClient.display_name(platform)})"
    end

    def env_override_name(key)
      "#{ENV_OVERRIDE_PREFIX}#{key.to_s.upcase}"
    end

    def env_managed?(key)
      key = key.to_sym
      DEFINITIONS[key]&.fetch(:env_overridable, false) == true && ENV.key?(env_override_name(key))
    end

    def env_managed_keys
      DEFINITIONS.keys.select { |key| env_managed?(key) }
    end

    # SHELFARR_SETTING_* variables that do not control any setting, either
    # because the key is unknown, the setting is not env-overridable, or the
    # variable name is not the exact uppercased form env_managed? looks up.
    def unrecognized_env_override_names
      ENV.keys.select do |env_name|
        next false unless env_name.start_with?(ENV_OVERRIDE_PREFIX)

        key = env_name.delete_prefix(ENV_OVERRIDE_PREFIX).downcase.to_sym
        DEFINITIONS[key]&.fetch(:env_overridable, false) != true || env_name != env_override_name(key)
      end
    end

    def secret_setting_key?(key)
      key = key.to_s
      key == "discord_webhook_url" || key.include?("password") || key.include?("api_key") || key.include?("token") || key.include?("secret") || key.include?("userkey")
    end

    def manual_save_setting_key?(key)
      secret_setting_key?(key) || MANUAL_SAVE_SETTING_KEYS.include?(key.to_s)
    end

    def get(key, default: nil)
      key = key.to_sym
      return env_override_value(key) if env_managed?(key)
      return preferred_download_types if key == :preferred_download_types

      value = raw_setting_value(key)
      if key == :completed_download_import_mode
        return COMPLETED_DOWNLOAD_IMPORT_MODES.include?(value) ? value : "copy"
      end
      return normalize_library_import_mode(key, value) if LIBRARY_IMPORT_PERMISSION_KEYS.include?(key)

      if key == :default_request_format
        normalized = value.to_s
        return DEFAULT_REQUEST_FORMATS.include?(normalized) ? normalized : "ask"
      end

      return [ value.to_i, MIN_HEALTH_CHECK_INTERVAL ].max if key == :health_check_interval && !value.nil?
      return value unless value.nil?

      definition = DEFINITIONS[key]
      definition ? definition[:default] : default
    end

    def set(key, value)
      key = key.to_sym
      definition = DEFINITIONS[key]

      raise ArgumentError, "Unknown setting: #{key}" unless definition

      if key == :completed_download_import_mode
        value = value.to_s
        unless COMPLETED_DOWNLOAD_IMPORT_MODES.include?(value)
          raise ArgumentError, "#{label_for(key)} must be one of: #{COMPLETED_DOWNLOAD_IMPORT_MODES.join(', ')}"
        end
      end

      value = library_import_mode_for_write!(key, value) if LIBRARY_IMPORT_PERMISSION_KEYS.include?(key)

      if key == :default_request_format
        value = value.to_s
        unless DEFAULT_REQUEST_FORMATS.include?(value)
          raise ArgumentError, "#{label_for(key)} must be one of: #{DEFAULT_REQUEST_FORMATS.join(', ')}"
        end
      end

      if key == :health_check_interval
        value = Integer(value, exception: false)
        if value.nil? || value < MIN_HEALTH_CHECK_INTERVAL
          raise ArgumentError,
            "#{label_for(key)} must be at least #{MIN_HEALTH_CHECK_INTERVAL} seconds"
        end
      end

      if key == :auto_select_confidence_threshold
        # Integer() without a radix reads a leading zero as octal.
        value = Integer(value.to_s, 10, exception: false)
        unless value&.between?(0, 100)
          raise ArgumentError, "#{label_for(key)} must be an integer from 0 to 100"
        end
      end

      if file_size_limit_key?(key)
        value = canonical_file_size_setting(value)
        if value.present? && parse_file_size_bytes(value).nil?
          raise ArgumentError, "#{label_for(key)} must be a file size such as 200 KB, 50 MB, or 1.5 GB. A number alone means megabytes."
        end
      end

      Setting.transaction do
        setting = Setting.find_or_initialize_by(key: key.to_s)
        previous_value = setting.persisted? ? setting.typed_value : definition[:default]
        setting.value_type = definition[:type]
        setting.category = definition[:category]
        setting.description = definition[:description]
        setting.typed_value = value
        setting.save!

        current_value = setting.typed_value
        StoreProviderRegistry.setting_changed!(
          key,
          previous_value: previous_value,
          current_value: current_value
        )
        current_value
      end
    end

    def for_category(category)
      DEFINITIONS.select { |_, v| v[:category] == category }.keys.each_with_object({}) do |key, hash|
        hash[key] = get(key)
      end
    end

    def configured?(key)
      value = get(key)
      return false if value.nil?
      return value.present? if value.is_a?(String)
      true
    end

    def all_by_category
      DEFINITIONS.keys.group_by { |key| DEFINITIONS[key][:category] }.transform_values do |keys|
        keys.each_with_object({}) do |key, hash|
          hash[key] = {
            value: get(key),
            definition: DEFINITIONS[key],
            env_managed: env_managed?(key),
            env_var: env_override_name(key)
          }
        end
      end
    end

    def seed_defaults!
      DEFINITIONS.each do |key, definition|
        next if Setting.exists?(key: key.to_s)

        Setting.create!(
          key: key.to_s,
          value: definition[:default].to_s,
          value_type: definition[:type],
          category: definition[:category],
          description: definition[:description]
        )
      end
    end

    def prowlarr_configured?
      configured?(:prowlarr_url) && configured?(:prowlarr_api_key)
    end

    def jackett_configured?
      configured?(:jackett_url) && configured?(:jackett_api_key)
    end

    def newznab_configured?
      configured?(:newznab_url) && configured?(:newznab_api_key)
    end

    def active_indexer_provider
      provider = get(:indexer_provider).to_s.strip
      return provider if %w[none prowlarr jackett newznab].include?(provider)

      return "prowlarr" if prowlarr_configured?

      "none"
    end

    def active_indexer_configured?
      case active_indexer_provider
      when "prowlarr"
        prowlarr_configured?
      when "jackett"
        jackett_configured?
      when "newznab"
        newznab_configured?
      else
        false
      end
    end

    def active_indexer_search_scope
      scope = get(:indexer_search_scope).to_s.strip.downcase
      INDEXER_SEARCH_SCOPES.include?(scope) ? scope : "broad"
    end

    def broad_indexer_search_scope?
      active_indexer_search_scope == "broad"
    end

    def unrestricted_indexer_search_scope?
      active_indexer_search_scope == "unrestricted"
    end

    def indexer_category_ids_for(book_type)
      return [] if unrestricted_indexer_search_scope?

      ids = if active_indexer_search_scope == "custom"
        custom_indexer_category_ids_for(book_type)
      else
        []
      end

      ids.presence || default_indexer_category_ids_for(book_type)
    end

    def download_client_configured?
      DownloadClient.enabled.exists?
    end

    def audiobookshelf_configured?
      library_platform_configured?
    end

    def library_platform_configured?
      case active_library_platform
      when "bookorbit"
        bookorbit_configured?
      when "grimmory"
        grimmory_configured?
      else
        audiobookshelf_credentials_configured?
      end
    end

    def audiobookshelf_credentials_configured?
      configured?(:audiobookshelf_url) && configured?(:audiobookshelf_api_key)
    end

    def bookorbit_configured?
      configured?(:bookorbit_url) && configured?(:bookorbit_username) && configured?(:bookorbit_password)
    end

    def grimmory_configured?
      configured?(:grimmory_url) && configured?(:grimmory_username) && configured?(:grimmory_password)
    end

    def active_library_platform
      platform = get(:library_platform).to_s.strip.downcase
      LIBRARY_PLATFORMS.include?(platform) ? platform : "audiobookshelf"
    end

    def library_id_for_book(book)
      case book.book_type
      when "audiobook"
        get(:audiobookshelf_audiobook_library_id)
      when "comicbook"
        get(:audiobookshelf_comicbook_library_id).presence || get(:audiobookshelf_ebook_library_id)
      else
        get(:audiobookshelf_ebook_library_id)
      end
    end

    def bookorbit_library_platform?
      active_library_platform == "bookorbit"
    end

    def grimmory_library_platform?
      active_library_platform == "grimmory"
    end

    def anna_archive_configured?
      get(:anna_archive_enabled, default: false) && configured?(:anna_archive_api_key)
    end

    def zlibrary_configured?
      return false unless get(:zlibrary_enabled, default: false) && configured?(:zlibrary_url)

      password_login = configured?(:zlibrary_email) && configured?(:zlibrary_password)
      saved_session = configured?(:zlibrary_remix_userid) && configured?(:zlibrary_remix_userkey)
      password_login || saved_session
    end

    def librivox_configured?
      get(:librivox_enabled, default: false) && configured?(:librivox_url)
    end

    def gutenberg_configured?
      get(:gutenberg_enabled, default: false) && configured?(:gutenberg_url)
    end

    def ebooks_com_configured?
      country_code = get(:ebooks_com_country_code).to_s.strip
      get(:ebooks_com_enabled, default: false) && EbooksComClient.valid_country_code?(country_code)
    end

    def flaresolverr_configured?
      configured?(:flaresolverr_url)
    end

    def oidc_configured?
      get(:oidc_enabled, default: false) &&
        configured?(:oidc_issuer) &&
        configured?(:oidc_client_id) &&
        configured?(:oidc_client_secret)
    end

    def oidc_auto_redirect?
      oidc_configured? &&
        !auth_disabled? &&
        get(:oidc_auto_redirect, default: false)
    end

    def hardcover_configured?
      configured?(:hardcover_api_token)
    end

    def comic_vine_configured?
      get(:comic_vine_enabled, default: true) && configured?(:comic_vine_api_key)
    end

    def dnb_configured?
      get(:dnb_enabled, default: false) || get(:metadata_source, default: "auto").to_s.strip == "dnb"
    end

    def metadata_provider_priority
      providers = normalize_metadata_providers(get(:metadata_provider_priority))
      providers = default_metadata_provider_priority if providers.empty?

      providers + (default_metadata_provider_priority - providers)
    end

    def enabled_metadata_providers
      legacy_source = get(:metadata_source, default: "auto").to_s.strip
      if metadata_provider_keys.include?(legacy_source) && legacy_source != "auto"
        return provider_enabled?(legacy_source) ? [ legacy_source ] : []
      end

      metadata_provider_priority.select { |provider| provider_enabled?(provider) }
    end

    def api_token
      setting = Setting.find_by(key: "api_token")
      return nil unless setting

      setting.typed_value.presence
    end

    def api_token_configured?
      api_token.present?
    end

    def auth_disabled?
      auth_disabled_by_environment? || get(:auth_disabled, default: false)
    end

    def auth_disabled_by_environment?
      ENV["DISABLE_AUTH"]&.downcase == "true"
    end

    def user_uploads_allowed?
      get(:allow_user_uploads, default: false)
    end

    def auto_approve_requests?
      get(:auto_approve_requests, default: false)
    end

    def default_request_formats
      format = get(:default_request_format)
      case format
      when "audiobook", "ebook"
        [ format ]
      when "both"
        %w[audiobook ebook]
      else
        []
      end
    end

    def preferred_download_types
      stored_preferred_types = Setting.find_by(key: "preferred_download_types")&.typed_value
      ordered_types = normalize_download_types(stored_preferred_types)

      if ordered_types.empty?
        legacy_type = normalize_download_types(Setting.find_by(key: "preferred_download_type")&.typed_value).first
        ordered_types = legacy_type ? [ legacy_type ] : []
      end

      ordered_types + (DOWNLOAD_TYPES - ordered_types)
    end

    def download_type_options
      preferred_download_types.map do |type|
        DOWNLOAD_TYPE_OPTIONS.fetch(type)
          .merge(value: type)
      end
    end

    def indexer_search_scope_options
      INDEXER_SEARCH_SCOPES.map do |scope|
        INDEXER_SEARCH_SCOPE_OPTIONS.fetch(scope)
          .merge(value: scope)
      end
    end

    def file_size_limit_key?(key)
      FILE_SIZE_LIMIT_KEYS.include?(key.to_sym)
    end

    def canonical_file_size_setting(value)
      text = value.to_s.strip.gsub(/\s+/, " ")
      return "" if text.blank?

      match = text.match(FILE_SIZE_PATTERN)
      return text unless match
      return text unless match[1].to_f.positive?

      "#{match[1]} #{(match[2] || "MB").upcase}"
    end

    def parse_file_size_bytes(value)
      match = value.to_s.strip.match(FILE_SIZE_PATTERN)
      return nil unless match

      amount = match[1].to_f
      unit = (match[2] || "MB").upcase
      bytes = amount * FILE_SIZE_UNITS.fetch(unit)
      return nil unless bytes.finite?

      bytes = bytes.round
      bytes.positive? ? bytes : nil
    end

    def file_size_limits_for(book_type)
      type = book_type.to_s
      return { min_bytes: nil, max_bytes: nil } unless %w[ebook audiobook].include?(type)

      {
        min_bytes: parse_file_size_bytes(get("#{type}_min_file_size")),
        max_bytes: parse_file_size_bytes(get("#{type}_max_file_size"))
      }
    end

    def format_preferences_for(book_type)
      type = book_type.to_s
      return default_format_preferences unless %w[audiobook ebook comicbook].include?(type)

      {
        approved_formats: normalized_list_setting("#{type}_approved_formats"),
        rejected_formats: normalized_list_setting("#{type}_rejected_formats"),
        preferred_formats: normalized_list_setting("#{type}_preferred_formats"),
        prefer_single_file: type == "audiobook" && get(:audiobook_prefer_single_file, default: false),
        prefer_higher_bitrate: type == "audiobook" && get(:audiobook_prefer_higher_bitrate, default: false)
      }
    end

    private

    def env_override_value(key)
      raw = ENV.fetch(env_override_name(key))
      Setting.new(value_type: DEFINITIONS.fetch(key)[:type], value: raw).typed_value
    end

    def provider_enabled?(provider)
      case provider.to_s
      when "hardcover"
        get(:hardcover_enabled, default: true) && hardcover_configured?
      when "google_books"
        get(:google_books_enabled, default: true)
      when "openlibrary"
        get(:open_library_enabled, default: true)
      when "dnb"
        dnb_configured?
      when "comic_vine"
        comic_vine_configured?
      else
        false
      end
    end

    def normalize_metadata_providers(value)
      Array(value).flat_map { |entry| entry.to_s.split(/[,\s]+/) }.filter_map do |provider|
        normalized = provider.strip.downcase
        normalized if metadata_provider_keys.include?(normalized)
      end.uniq
    end

    def default_metadata_provider_priority
      %w[hardcover openlibrary google_books dnb comic_vine]
    end

    def metadata_provider_keys
      %w[hardcover openlibrary google_books dnb comic_vine]
    end

    def raw_setting_value(key)
      setting = Setting.find_by(key: key.to_s)
      return setting.typed_value if setting

      DEFINITIONS[key.to_sym]&.dig(:default)
    end

    def normalize_download_types(values)
      Array(values).filter_map do |value|
        normalized = value.to_s.strip.downcase
        normalized if DOWNLOAD_TYPES.include?(normalized)
      end.uniq
    end

    def custom_indexer_category_ids_for(book_type)
      key = case book_type&.to_sym
      when :audiobook
        :indexer_custom_audiobook_categories
      when :ebook
        :indexer_custom_ebook_categories
      when :comicbook
        :indexer_custom_comicbook_categories
      else
        nil
      end

      if key
        normalize_category_ids(get(key))
      else
        (normalize_category_ids(get(:indexer_custom_audiobook_categories)) +
          normalize_category_ids(get(:indexer_custom_ebook_categories)) +
          normalize_category_ids(get(:indexer_custom_comicbook_categories))).uniq
      end
    end

    def default_indexer_category_ids_for(book_type)
      case book_type&.to_sym
      when :audiobook
        DEFAULT_INDEXER_CATEGORY_IDS[:audiobook]
      when :ebook
        DEFAULT_INDEXER_CATEGORY_IDS[:ebook]
      when :comicbook
        DEFAULT_INDEXER_CATEGORY_IDS[:comicbook]
      else
        DEFAULT_INDEXER_CATEGORY_IDS[:all_books]
      end
    end

    def normalize_category_ids(values)
      Array(values).flat_map { |value| value.to_s.split(/[,\s]+/) }.filter_map do |value|
        Integer(value.strip, exception: false)
      end.reject(&:zero?).uniq
    end

    def normalized_list_setting(key)
      Array(get(key)).filter_map do |value|
        normalized = value.to_s.strip.downcase
        normalized.presence
      end.uniq
    end

    public

    def library_import_mode_acceptable?(key, value)
      text = value.to_s.strip
      return false unless text.match?(LIBRARY_IMPORT_MODE_FORMAT)
      required = key.to_sym == :library_import_folder_mode ? LIBRARY_IMPORT_FOLDER_OWNER_BITS : 0o400
      (Integer(text, 8) & required) == required
    end

    def library_import_mode_requirement(key)
      if key.to_sym == :library_import_folder_mode
        "must be a 3 or 4 digit octal mode that includes owner read, write, and execute (for example 0775), or blank"
      else
        "must be a 3 or 4 digit octal mode that includes owner read (for example 0664), or blank"
      end
    end

    private

    def normalize_library_import_mode(key, value)
      text = value.to_s.strip
      return "" if text.empty?

      library_import_mode_acceptable?(key, text) ? text : ""
    end

    def library_import_mode_for_write!(key, value)
      text = value.to_s.strip
      return text if text.empty? || library_import_mode_acceptable?(key, text)

      raise ArgumentError, "#{label_for(key)} #{library_import_mode_requirement(key)}"
    end

    def default_format_preferences
      {
        approved_formats: [],
        rejected_formats: [],
        preferred_formats: [],
        prefer_single_file: false,
        prefer_higher_bitrate: false
      }
    end
  end
end
