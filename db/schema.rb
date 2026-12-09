ActiveRecord::Schema[8.1].define(version: 2026_12_09_120000) do
  create_table "acquisition_providers", force: :cascade do |t|
    t.boolean "allow_private_network", default: false, null: false
    t.string "api_key"
    t.datetime "created_at", null: false
    t.boolean "enabled", default: true, null: false
    t.string "name", null: false
    t.integer "priority", default: 0, null: false
    t.boolean "supports_audiobooks", default: true, null: false
    t.boolean "supports_comicbooks", default: false, null: false
    t.boolean "supports_ebooks", default: true, null: false
    t.integer "timeout_seconds", default: 30, null: false
    t.datetime "updated_at", null: false
    t.string "url", null: false
    t.index ["enabled"], name: "index_acquisition_providers_on_enabled"
    t.index ["name"], name: "index_acquisition_providers_on_name", unique: true
    t.index ["priority"], name: "index_acquisition_providers_on_priority"
  end

  create_table "activity_logs", force: :cascade do |t|
    t.string "action", null: false
    t.string "controller"
    t.datetime "created_at", null: false
    t.json "details", default: {}
    t.string "ip_address"
    t.integer "trackable_id"
    t.string "trackable_type"
    t.datetime "updated_at", null: false
    t.integer "user_id"
    t.index ["action"], name: "index_activity_logs_on_action"
    t.index ["created_at"], name: "index_activity_logs_on_created_at"
    t.index ["trackable_type", "trackable_id"], name: "index_activity_logs_on_trackable"
    t.index ["trackable_type", "trackable_id"], name: "index_activity_logs_on_trackable_type_and_trackable_id"
    t.index ["user_id"], name: "index_activity_logs_on_user_id"
  end

  create_table "agent_secret_handoffs", force: :cascade do |t|
    t.integer "user_id", null: false
    t.integer "api_token_id"
    t.string "public_id", null: false
    t.string "target_kind", null: false
    t.string "target_key", null: false
    t.integer "target_record_id"
    t.string "label", null: false
    t.string "hint"
    t.string "status", default: "pending", null: false
    t.datetime "expires_at", null: false
    t.datetime "fulfilled_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["api_token_id"], name: "index_agent_secret_handoffs_on_api_token_id"
    t.index ["public_id"], name: "index_agent_secret_handoffs_on_public_id", unique: true
    t.index ["status", "expires_at"], name: "index_agent_secret_handoffs_on_status_and_expires_at"
    t.index ["user_id"], name: "index_agent_secret_handoffs_on_user_id"
  end

  create_table "api_tokens", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.datetime "expires_at"
    t.datetime "last_used_at"
    t.string "name", null: false
    t.datetime "revoked_at"
    t.text "scopes", default: "[]", null: false
    t.string "token_digest", null: false
    t.string "token_prefix", null: false
    t.datetime "updated_at", null: false
    t.integer "user_id"
    t.string "issued_via"
    t.integer "replaces_api_token_id"
    t.string "connection_key"
    t.index ["revoked_at"], name: "index_api_tokens_on_revoked_at"
    t.index ["token_digest"], name: "index_api_tokens_on_token_digest", unique: true
    t.index ["token_prefix"], name: "index_api_tokens_on_token_prefix"
    t.index ["user_id", "connection_key"], name: "index_api_tokens_on_user_id_and_connection_key"
    t.index ["user_id"], name: "index_api_tokens_on_user_id"
  end

  create_table "audio_chapter_overrides", force: :cascade do |t|
    t.integer "book_id", null: false
    t.string "asset_id", null: false
    t.json "chapters", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["book_id", "asset_id"], name: "index_audio_chapter_overrides_on_book_id_and_asset_id", unique: true
  end

  create_table "books", force: :cascade do |t|
    t.integer "acquisition_reservation_owner_id"
    t.string "acquisition_reservation_owner_type"
    t.string "acquisition_reservation_token"
    t.string "author"
    t.integer "book_type", default: 0, null: false
    t.string "comic_vine_id"
    t.integer "content_kind", default: 0, null: false
    t.string "cover_url"
    t.datetime "created_at", null: false
    t.text "description"
    t.string "file_path"
    t.string "google_books_id"
    t.string "hardcover_id"
    t.string "isbn"
    t.string "issue_number"
    t.string "language", default: "en"
    t.datetime "metadata_backfill_checked_at"
    t.string "metadata_source", default: "openlibrary"
    t.string "narrator"
    t.string "open_library_edition_id"
    t.string "open_library_work_id"
    t.string "publisher"
    t.text "reference_target_roots"
    t.date "release_date"
    t.string "series"
    t.string "series_position"
    t.integer "series_start_year"
    t.string "title", null: false
    t.datetime "updated_at", null: false
    t.integer "year"
    t.index "LOWER(COALESCE(title, '')), id", name: "index_books_on_consumer_title", where: "file_path IS NOT NULL AND TRIM(file_path) <> ''"
    t.index ["acquisition_reservation_token"], name: "index_books_on_acquisition_reservation_token", unique: true, where: "acquisition_reservation_token IS NOT NULL"
    t.index ["book_type"], name: "index_books_on_book_type"
    t.index ["comic_vine_id"], name: "index_books_on_comic_vine_id"
    t.index ["content_kind"], name: "index_books_on_content_kind"
    t.index ["google_books_id"], name: "index_books_on_google_books_id"
    t.index ["hardcover_id"], name: "index_books_on_hardcover_id"
    t.index ["isbn"], name: "index_books_on_isbn"
    t.index ["metadata_backfill_checked_at"], name: "index_books_on_metadata_backfill_checked_at"
    t.index ["open_library_edition_id"], name: "index_books_on_open_library_edition_id"
    t.index ["open_library_work_id"], name: "index_books_on_open_library_work_id"
    t.index ["series_position"], name: "index_books_on_series_position"
  end

  create_table "consumer_device_grants", force: :cascade do |t|
    t.integer "user_id"
    t.string "client_name", null: false
    t.string "device_code_digest", null: false
    t.string "user_code_digest", null: false
    t.datetime "expires_at", null: false
    t.datetime "approved_at"
    t.datetime "denied_at"
    t.datetime "consumed_at"
    t.datetime "last_polled_at"
    t.integer "poll_interval", default: 5, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.text "scopes"
    t.integer "replaces_api_token_id"
    t.index ["device_code_digest"], name: "index_consumer_device_grants_on_device_code_digest", unique: true
    t.index ["expires_at"], name: "index_consumer_device_grants_on_expires_at"
    t.index ["user_code_digest"], name: "index_consumer_device_grants_on_user_code_digest", unique: true
    t.index ["user_id"], name: "index_consumer_device_grants_on_user_id"
  end

  create_table "consumer_progresses", force: :cascade do |t|
    t.integer "user_id", null: false
    t.integer "book_id", null: false
    t.string "asset_id", null: false
    t.json "locator"
    t.float "position_seconds"
    t.integer "version", default: 1, null: false
    t.string "client_mutation_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "observed_at"
    t.index ["book_id"], name: "index_consumer_progresses_on_book_id"
    t.index ["user_id", "book_id"], name: "index_consumer_progresses_on_user_id_and_book_id", unique: true
    t.index ["user_id"], name: "index_consumer_progresses_on_user_id"
  end

  create_table "consumer_reading_states", force: :cascade do |t|
    t.integer "user_id", null: false
    t.integer "book_id", null: false
    t.integer "status", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["book_id"], name: "index_consumer_reading_states_on_book_id"
    t.index ["user_id", "book_id"], name: "index_consumer_reading_states_on_user_id_and_book_id", unique: true
    t.index ["user_id"], name: "index_consumer_reading_states_on_user_id"
    t.check_constraint "status IN (0, 1, 2)", name: "consumer_reading_status"
  end

  create_table "download_clients", force: :cascade do |t|
    t.string "api_key"
    t.string "category"
    t.string "client_type", null: false
    t.datetime "created_at", null: false
    t.string "download_path"
    t.boolean "enabled", default: true, null: false
    t.string "name", null: false
    t.string "password"
    t.integer "priority", default: 0, null: false
    t.integer "torrent_verification_max_attempts", default: 10, null: false
    t.integer "torrent_verification_wait_time", default: 2, null: false
    t.datetime "updated_at", null: false
    t.string "url", null: false
    t.string "username"
    t.index ["client_type", "priority"], name: "index_download_clients_on_client_type_and_priority"
    t.index ["enabled"], name: "index_download_clients_on_enabled"
    t.index ["name"], name: "index_download_clients_on_name", unique: true
  end

  create_table "download_routing_rules", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.integer "download_client_id", null: false
    t.string "download_type", null: false
    t.boolean "enabled", default: true, null: false
    t.string "indexer_name", null: false
    t.string "normalized_indexer_name", null: false
    t.string "provider", null: false
    t.datetime "updated_at", null: false
    t.index ["download_client_id"], name: "index_download_routing_rules_on_download_client_id"
    t.index ["enabled"], name: "index_download_routing_rules_on_enabled"
    t.index ["provider", "normalized_indexer_name", "download_type"], name: "index_download_routing_rules_on_route", unique: true
  end

  create_table "downloads", force: :cascade do |t|
    t.boolean "configuration_failure", default: false, null: false
    t.datetime "created_at", null: false
    t.string "direct_book_path"
    t.text "direct_content_manifest"
    t.string "direct_destination_path"
    t.string "direct_output_root"
    t.string "direct_output_root_device"
    t.string "direct_output_root_inode"
    t.string "direct_publication_kind"
    t.string "direct_reservation_token"
    t.string "direct_staging_device"
    t.string "direct_staging_inode"
    t.string "direct_staging_parent_device"
    t.string "direct_staging_parent_inode"
    t.string "direct_staging_path"
    t.string "download_client_id"
    t.string "download_path"
    t.string "download_type"
    t.string "external_id"
    t.datetime "external_id_released_at"
    t.text "library_replacement_state"
    t.string "name"
    t.integer "not_found_count", default: 0, null: false
    t.text "post_processing_cleanup_state"
    t.string "post_processing_job_id"
    t.integer "progress", default: 0
    t.integer "request_id", null: false
    t.boolean "replace_library_file", default: false, null: false
    t.integer "search_result_id"
    t.bigint "size_bytes"
    t.integer "status", default: 0, null: false
    t.datetime "updated_at", null: false
    t.string "blocklisted_info_hash"
    t.string "blocklisted_release_guid"
    t.index ["direct_reservation_token"], name: "index_downloads_on_direct_reservation_token", unique: true, where: "direct_reservation_token IS NOT NULL"
    t.index ["direct_staging_path"], name: "index_downloads_on_direct_staging_path", where: "direct_staging_path IS NOT NULL"
    t.index ["download_client_id"], name: "index_downloads_on_download_client_id"
    t.index ["external_id"], name: "index_downloads_on_external_id"
    t.index ["request_id"], name: "index_downloads_on_request_id"
    t.index ["search_result_id"], name: "index_downloads_on_search_result_id"
    t.index ["status"], name: "index_downloads_on_status"
  end

  create_table "hardcover_connections", force: :cascade do |t|
    t.text "access_token", null: false
    t.datetime "access_token_expires_at"
    t.string "auth_method", null: false
    t.datetime "created_at", null: false
    t.string "granted_scopes"
    t.integer "hardcover_user_id", null: false
    t.string "hardcover_username"
    t.string "last_error"
    t.datetime "last_verified_at"
    t.integer "lock_version", default: 0, null: false
    t.text "refresh_token"
    t.datetime "refreshed_at"
    t.string "status", default: "active", null: false
    t.datetime "updated_at", null: false
    t.integer "user_id", null: false
    t.index ["hardcover_user_id"], name: "index_hardcover_connections_on_hardcover_user_id"
    t.index ["user_id"], name: "index_hardcover_connections_on_user_id", unique: true
  end

  create_table "hardcover_request_budgets", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "used", default: 0, null: false
    t.integer "user_id", null: false
    t.datetime "window_started_at", null: false
    t.index ["user_id"], name: "index_hardcover_request_budgets_on_user_id", unique: true
  end

  create_table "hardcover_subscription_items", force: :cascade do |t|
    t.integer "attempts", default: 0, null: false
    t.string "author"
    t.boolean "baseline", default: false, null: false
    t.json "book_types", default: [], null: false
    t.string "claim_token"
    t.datetime "claimed_at"
    t.string "cover_url"
    t.datetime "created_at", null: false
    t.text "description"
    t.datetime "entry_added_at"
    t.datetime "first_seen_at", null: false
    t.integer "hardcover_book_id", null: false
    t.integer "hardcover_subscription_id", null: false
    t.boolean "has_audiobook", default: false, null: false
    t.boolean "has_ebook", default: false, null: false
    t.datetime "last_attempt_at"
    t.text "last_error"
    t.datetime "last_seen_at"
    t.datetime "next_attempt_at"
    t.integer "position"
    t.date "release_date"
    t.integer "release_year"
    t.json "request_ids", default: [], null: false
    t.string "resolution"
    t.datetime "resolved_at"
    t.string "series_name"
    t.string "series_position"
    t.json "settled_book_types", default: [], null: false
    t.string "state", null: false
    t.string "title", null: false
    t.datetime "updated_at", null: false
    t.integer "users_count"
    t.boolean "wanted", default: false, null: false
    t.index ["hardcover_subscription_id", "hardcover_book_id"], name: "index_hardcover_items_on_subscription_and_book", unique: true
    t.index ["hardcover_subscription_id"], name: "idx_on_hardcover_subscription_id_c6db6b26d3"
    t.index ["state", "next_attempt_at"], name: "index_hardcover_items_on_state_and_next_attempt"
    t.index ["state", "release_date"], name: "index_hardcover_items_on_state_and_release_date"
  end

  create_table "hardcover_subscriptions", force: :cascade do |t|
    t.boolean "automatic", default: false, null: false
    t.datetime "automatic_enabled_at"
    t.datetime "baseline_established_at"
    t.json "book_types", default: [], null: false
    t.bigint "catalog_cursor_id"
    t.integer "consecutive_failures", default: 0, null: false
    t.datetime "created_at", null: false
    t.text "description"
    t.integer "entries_seen_count", default: 0, null: false
    t.boolean "entries_truncated", default: false, null: false
    t.json "exclusions", default: {}, null: false
    t.integer "hardcover_account_id"
    t.integer "hardcover_target_id"
    t.string "image_url"
    t.string "kind", null: false
    t.text "last_error"
    t.datetime "last_synced_at"
    t.datetime "next_sync_at"
    t.string "owner_username"
    t.string "pause_reason"
    t.boolean "personal", default: false, null: false
    t.string "slug"
    t.datetime "snapshot_completed_at"
    t.string "snapshot_state", default: "pending", null: false
    t.string "status", default: "draft", null: false
    t.datetime "sync_cursor_at"
    t.integer "sync_generation", default: 0, null: false
    t.integer "sync_window_before_id"
    t.datetime "sync_window_since"
    t.datetime "sync_window_until"
    t.string "target_key", null: false
    t.string "title", null: false
    t.datetime "updated_at", null: false
    t.integer "user_id", null: false
    t.index ["status", "next_sync_at"], name: "index_hardcover_subscriptions_on_status_and_next_sync_at"
    t.index ["user_id", "target_key"], name: "index_hardcover_subscriptions_on_user_id_and_target_key", unique: true
    t.index ["user_id"], name: "index_hardcover_subscriptions_on_user_id"
  end

  create_table "kobo_account_book_files", force: :cascade do |t|
    t.integer "kobo_account_book_id", null: false
    t.integer "requested_by_id"
    t.string "status", default: "fetching", null: false
    t.string "request_id", null: false
    t.string "kobo_revision_id"
    t.string "format"
    t.bigint "expected_size"
    t.bigint "size_bytes"
    t.string "sha256"
    t.string "epub_version"
    t.string "storage_key"
    t.text "file_device"
    t.text "file_inode"
    t.string "error"
    t.datetime "started_at"
    t.datetime "fetched_at"
    t.datetime "last_used_at"
    t.integer "lock_version", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["kobo_account_book_id", "status"], name: "idx_on_kobo_account_book_id_status_20bf05badb"
    t.index ["kobo_account_book_id"], name: "index_kobo_account_book_files_on_kobo_account_book_id"
    t.index ["requested_by_id"], name: "index_kobo_account_book_files_on_requested_by_id"
    t.index ["storage_key"], name: "index_kobo_account_book_files_on_storage_key"
  end

  create_table "kobo_account_books", force: :cascade do |t|
    t.integer "kobo_account_id", null: false
    t.string "entitlement_id", null: false
    t.string "revision_id"
    t.string "title", null: false
    t.text "author"
    t.string "media_type", default: "ebook", null: false
    t.string "ownership_type", default: "unknown", null: false
    t.boolean "archived", default: false, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "rights"
    t.string "download_format"
    t.bigint "download_size"
    t.datetime "rights_checked_at"
    t.index ["kobo_account_id", "entitlement_id"], name: "index_kobo_account_books_on_kobo_account_id_and_entitlement_id", unique: true
    t.index ["kobo_account_id"], name: "index_kobo_account_books_on_kobo_account_id"
  end

  create_table "kobo_account_shares", force: :cascade do |t|
    t.integer "kobo_account_id", null: false
    t.integer "recipient_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["kobo_account_id", "recipient_id"], name: "index_kobo_account_shares_on_kobo_account_id_and_recipient_id", unique: true
    t.index ["kobo_account_id"], name: "index_kobo_account_shares_on_kobo_account_id"
    t.index ["recipient_id"], name: "index_kobo_account_shares_on_recipient_id"
  end

  create_table "kobo_accounts", force: :cascade do |t|
    t.integer "user_id", null: false
    t.string "name", null: false
    t.string "status", default: "pending", null: false
    t.text "device_id", null: false
    t.text "serial_number", null: false
    t.text "activation_poll_url"
    t.text "activation_code"
    t.datetime "activation_expires_at"
    t.datetime "next_poll_at"
    t.text "kobo_user_id"
    t.text "kobo_user_key"
    t.text "kobo_email"
    t.text "access_token"
    t.text "refresh_token"
    t.string "sync_status", default: "idle", null: false
    t.string "sync_request_id"
    t.datetime "sync_started_at"
    t.datetime "last_synced_at"
    t.string "last_error"
    t.integer "lock_version", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["user_id"], name: "index_kobo_accounts_on_user_id"
  end

  create_table "kobo_deliveries", force: :cascade do |t|
    t.integer "kobo_device_id", null: false
    t.integer "book_id"
    t.string "entitlement_id", null: false
    t.string "revision_id", null: false
    t.integer "sync_revision", null: false
    t.json "publication", null: false
    t.json "reading_state"
    t.datetime "last_download_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.json "progress_bridge"
    t.boolean "progress_generation_ambiguous", default: false, null: false
    t.integer "kobo_account_book_id"
    t.integer "kobo_account_share_id"
    t.integer "kobo_account_book_file_id"
    t.integer "file_sync_revision"
    t.json "progress_outbound"
    t.integer "kobo_kepub_copy_id"
    t.index ["book_id"], name: "index_kobo_deliveries_on_book_id"
    t.index ["entitlement_id"], name: "index_kobo_deliveries_on_entitlement_id", unique: true
    t.index ["kobo_account_book_file_id"], name: "index_kobo_deliveries_on_kobo_account_book_file_id"
    t.index ["kobo_account_book_id"], name: "index_kobo_deliveries_on_kobo_account_book_id"
    t.index ["kobo_account_share_id"], name: "index_kobo_deliveries_on_kobo_account_share_id"
    t.index ["kobo_device_id", "book_id"], name: "index_kobo_deliveries_on_kobo_device_id_and_book_id", unique: true
    t.index ["kobo_device_id", "kobo_account_book_id"], name: "idx_on_kobo_device_id_kobo_account_book_id_cb630d6317", unique: true
    t.index ["kobo_device_id", "sync_revision"], name: "index_kobo_deliveries_on_kobo_device_id_and_sync_revision"
    t.index ["kobo_device_id"], name: "index_kobo_deliveries_on_kobo_device_id"
    t.index ["kobo_kepub_copy_id"], name: "index_kobo_deliveries_on_kobo_kepub_copy_id"
  end

  create_table "kobo_devices", force: :cascade do |t|
    t.integer "user_id", null: false
    t.string "name", null: false
    t.string "base_url", null: false
    t.string "token_digest", null: false
    t.integer "sync_revision", default: 0, null: false
    t.datetime "last_sync_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.boolean "store_coexistence", default: false, null: false
    t.boolean "share_progress", default: false, null: false
    t.string "store_status"
    t.datetime "store_checked_at"
    t.datetime "placeholder_auth_at"
    t.boolean "receive_progress", default: false, null: false
    t.index ["token_digest"], name: "index_kobo_devices_on_token_digest", unique: true
    t.index ["user_id"], name: "index_kobo_devices_on_user_id"
  end

  create_table "kobo_kepub_copies", force: :cascade do |t|
    t.string "converter", null: false
    t.string "source_sha256", null: false
    t.bigint "source_size", null: false
    t.string "sha256", null: false
    t.bigint "size_bytes", null: false
    t.string "storage_key", null: false
    t.text "file_device"
    t.text "file_inode"
    t.string "file_changed_at"
    t.integer "chapters", default: 0, null: false
    t.integer "spans", default: 0, null: false
    t.datetime "last_used_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["converter", "source_sha256"], name: "index_kobo_kepub_copies_on_converter_and_source_sha256"
    t.index ["storage_key"], name: "index_kobo_kepub_copies_on_storage_key", unique: true
  end

  create_table "kobo_local_entitlements", force: :cascade do |t|
    t.integer "kobo_device_id", null: false
    t.string "entitlement_id", null: false
    t.index ["kobo_device_id", "entitlement_id"], name: "idx_on_kobo_device_id_entitlement_id_17aca6c006", unique: true
    t.index ["kobo_device_id"], name: "index_kobo_local_entitlements_on_kobo_device_id"
  end

  create_table "kobo_tags", force: :cascade do |t|
    t.integer "kobo_device_id", null: false
    t.string "tag_id", null: false
    t.string "name", null: false
    t.json "items", default: [], null: false
    t.integer "sync_revision", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["kobo_device_id", "sync_revision"], name: "index_kobo_tags_on_kobo_device_id_and_sync_revision"
    t.index ["kobo_device_id", "tag_id"], name: "index_kobo_tags_on_kobo_device_id_and_tag_id", unique: true
  end

  create_table "library_items", force: :cascade do |t|
    t.string "asin"
    t.string "audiobookshelf_id", null: false
    t.string "author"
    t.datetime "created_at", null: false
    t.text "description"
    t.string "isbn"
    t.string "language"
    t.string "library_id", null: false
    t.string "library_platform", default: "audiobookshelf", null: false
    t.boolean "missing", default: false, null: false
    t.string "narrator"
    t.integer "published_year"
    t.string "publisher"
    t.string "series"
    t.string "series_position"
    t.string "subtitle"
    t.datetime "synced_at"
    t.string "title"
    t.datetime "updated_at", null: false
    t.index ["isbn"], name: "index_library_items_on_isbn"
    t.index ["library_id"], name: "index_library_items_on_library_id"
    t.index ["library_platform", "library_id", "audiobookshelf_id"], name: "idx_on_library_platform_library_id_audiobookshelf_i_c1fd6c7905", unique: true
    t.index ["library_platform"], name: "index_library_items_on_library_platform"
    t.index ["missing"], name: "index_library_items_on_missing"
    t.index ["synced_at"], name: "index_library_items_on_synced_at"
  end

  create_table "metadata_provider_statuses", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.integer "failure_count", default: 0, null: false
    t.string "last_error"
    t.datetime "last_failure_at"
    t.datetime "last_success_at"
    t.string "provider", null: false
    t.datetime "rate_limited_until"
    t.string "status", default: "unknown", null: false
    t.datetime "updated_at", null: false
    t.index ["provider"], name: "index_metadata_provider_statuses_on_provider", unique: true
  end

  create_table "notifications", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.text "message"
    t.integer "notifiable_id"
    t.string "notifiable_type"
    t.string "notification_type", null: false
    t.datetime "read_at"
    t.string "title", null: false
    t.datetime "updated_at", null: false
    t.integer "user_id", null: false
    t.index ["notifiable_type", "notifiable_id"], name: "index_notifications_on_notifiable"
    t.index ["user_id", "created_at"], name: "index_notifications_on_user_id_and_created_at"
    t.index ["user_id", "read_at"], name: "index_notifications_on_user_id_and_read_at"
    t.index ["user_id"], name: "index_notifications_on_user_id"
  end

  create_table "oidc_link_attempts", force: :cascade do |t|
    t.integer "user_id", null: false
    t.integer "session_id", null: false
    t.string "origin", null: false
    t.string "token_digest", null: false
    t.string "state_digest"
    t.string "nonce"
    t.string "receipt_digest"
    t.integer "outcome_session_id"
    t.string "provider_fingerprint", null: false
    t.string "status", default: "waiting", null: false
    t.string "reason"
    t.datetime "expires_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["expires_at"], name: "index_oidc_link_attempts_on_expires_at"
    t.index ["outcome_session_id"], name: "index_oidc_link_attempts_on_outcome_session_id"
    t.index ["receipt_digest"], name: "index_oidc_link_attempts_on_receipt_digest", unique: true
    t.index ["state_digest"], name: "index_oidc_link_attempts_on_state_digest", unique: true
    t.index ["token_digest"], name: "index_oidc_link_attempts_on_token_digest", unique: true
    t.index ["user_id"], name: "index_oidc_link_attempts_on_user_id"
  end

  create_table "owned_library_connections", force: :cascade do |t|
    t.boolean "allow_private_network", default: true, null: false
    t.datetime "auth_expires_at"
    t.text "auth_login_url"
    t.text "auth_session_id"
    t.boolean "automatic_backup_enabled", default: false, null: false
    t.datetime "automatic_backup_enabled_at"
    t.integer "automatic_backup_user_id"
    t.datetime "backlog_backup_decided_at"
    t.text "bridge_token"
    t.string "companion_version"
    t.datetime "created_at", null: false
    t.boolean "enabled", default: false, null: false
    t.text "last_sync_error"
    t.datetime "last_synced_at"
    t.string "name", null: false
    t.datetime "next_scheduled_sync_at"
    t.string "provider", null: false
    t.string "provider_version"
    t.boolean "scheduled_sync_enabled", default: false, null: false
    t.integer "scheduled_sync_interval_minutes", default: 1440, null: false
    t.string "sync_job_id"
    t.datetime "sync_started_at"
    t.string "sync_status", default: "idle", null: false
    t.integer "timeout_seconds", default: 30, null: false
    t.datetime "updated_at", null: false
    t.string "url", null: false
    t.index ["automatic_backup_user_id"], name: "index_owned_library_connections_on_automatic_backup_user_id"
    t.index ["enabled"], name: "index_owned_library_connections_on_enabled"
    t.index ["provider"], name: "index_owned_library_connections_on_provider", unique: true
    t.index ["scheduled_sync_enabled", "next_scheduled_sync_at"], name: "index_owned_library_connections_on_scheduled_sync_due"
    t.index ["sync_status"], name: "index_owned_library_connections_on_sync_status"
  end

  create_table "owned_library_items", force: :cascade do |t|
    t.datetime "absent_since"
    t.boolean "active", default: true, null: false
    t.json "authors", default: [], null: false
    t.datetime "backed_up_at"
    t.integer "book_id"
    t.string "cover_url"
    t.datetime "created_at", null: false
    t.boolean "downloaded", default: false, null: false
    t.integer "duration_seconds"
    t.string "external_id", null: false
    t.string "file_path"
    t.string "language"
    t.datetime "last_seen_at"
    t.string "media_type", default: "audiobook", null: false
    t.json "narrators", default: [], null: false
    t.integer "owned_library_connection_id", null: false
    t.string "ownership_type", default: "unknown", null: false
    t.json "provider_metadata", default: {}, null: false
    t.datetime "purchased_at"
    t.string "subtitle"
    t.string "title", null: false
    t.datetime "updated_at", null: false
    t.index ["book_id"], name: "index_owned_library_items_on_book_id"
    t.index ["owned_library_connection_id", "active"], name: "idx_on_owned_library_connection_id_active_59d197ebba"
    t.index ["owned_library_connection_id", "external_id"], name: "index_owned_library_items_on_connection_and_external_id", unique: true
    t.index ["owned_library_connection_id"], name: "index_owned_library_items_on_owned_library_connection_id"
    t.index ["ownership_type"], name: "index_owned_library_items_on_ownership_type"
    t.index ["title"], name: "index_owned_library_items_on_title"
  end

  create_table "owned_media_imports", force: :cascade do |t|
    t.string "artifact_path"
    t.boolean "automatic", default: false, null: false
    t.integer "companion_start_attempts", default: 0, null: false
    t.datetime "completed_at"
    t.datetime "created_at", null: false
    t.integer "created_book_id"
    t.string "destination_path"
    t.datetime "dispatched_at"
    t.text "error_message"
    t.string "external_job_id"
    t.string "library_path"
    t.integer "owned_library_item_id", null: false
    t.string "poll_token"
    t.integer "request_id"
    t.bigint "requested_by_id"
    t.boolean "separate_edition", default: false, null: false
    t.string "staged_device"
    t.string "staged_inode"
    t.datetime "started_at"
    t.string "status", default: "queued", null: false
    t.datetime "updated_at", null: false
    t.integer "upload_id"
    t.integer "upload_recovery_attempts", default: 0, null: false
    t.index ["created_book_id"], name: "index_owned_media_imports_on_created_book_id"
    t.index ["destination_path"], name: "index_owned_media_imports_on_active_destination", unique: true, where: "destination_path IS NOT NULL AND status != 'completed'"
    t.index ["external_job_id"], name: "index_owned_media_imports_on_external_job_id", unique: true, where: "external_job_id IS NOT NULL"
    t.index ["library_path"], name: "index_owned_media_imports_on_active_library_path", unique: true, where: "library_path IS NOT NULL AND status != 'completed'"
    t.index ["owned_library_item_id"], name: "index_owned_media_imports_on_item_active", unique: true, where: "status IN ('queued', 'starting', 'downloading', 'processing') OR (destination_path IS NOT NULL AND status != 'completed')"
    t.index ["owned_library_item_id"], name: "index_owned_media_imports_on_owned_library_item_id"
    t.index ["request_id"], name: "index_owned_media_imports_on_request_id"
    t.index ["requested_by_id"], name: "index_owned_media_imports_on_requested_by_id"
    t.index ["status"], name: "index_owned_media_imports_on_status"
    t.index ["upload_id"], name: "index_owned_media_imports_on_upload_id"
  end

  create_table "read_along_alignments", force: :cascade do |t|
    t.integer "ebook_book_id", null: false
    t.integer "audiobook_book_id", null: false
    t.integer "imported_by_id"
    t.string "ebook_asset_id", null: false
    t.string "ebook_sha256", null: false
    t.json "audio", null: false
    t.string "document_sha256", null: false
    t.string "tool"
    t.integer "cue_count", null: false
    t.binary "cues_gzip", null: false
    t.json "coverage", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["audiobook_book_id"], name: "index_read_along_alignments_on_audiobook_book_id"
    t.index ["ebook_book_id"], name: "index_read_along_alignments_on_ebook_book_id", unique: true
    t.index ["imported_by_id"], name: "index_read_along_alignments_on_imported_by_id"
  end

  create_table "request_events", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.json "details", default: {}
    t.integer "download_id"
    t.string "event_type", null: false
    t.integer "level", default: 0, null: false
    t.text "message"
    t.integer "request_id", null: false
    t.string "source", null: false
    t.datetime "updated_at", null: false
    t.boolean "user_visible", default: false, null: false
    t.index ["created_at"], name: "index_request_events_on_created_at"
    t.index ["download_id"], name: "index_request_events_on_download_id"
    t.index ["event_type"], name: "index_request_events_on_event_type"
    t.index ["request_id", "event_type", "source"], name: "index_request_events_on_unique_store_offer_state", unique: true, where: "event_type = 'store_offers_found' AND source = 'store_provider'"
    t.index ["request_id"], name: "index_request_events_on_request_id"
  end

  create_table "requests", force: :cascade do |t|
    t.boolean "attention_needed", default: false
    t.integer "book_id", null: false
    t.string "collection_id"
    t.string "collection_source"
    t.string "collection_title"
    t.datetime "completed_at"
    t.datetime "created_at", null: false
    t.string "created_via", default: "web", null: false
    t.string "external_chat_id"
    t.string "external_source"
    t.string "external_user_id"
    t.text "issue_description"
    t.string "language"
    t.datetime "next_retry_at"
    t.text "notes"
    t.string "request_scope", default: "single", null: false
    t.integer "retry_count", default: 0
    t.datetime "search_claimed_at"
    t.bigint "search_generation", default: 0, null: false
    t.integer "status", default: 0, null: false
    t.datetime "updated_at", null: false
    t.integer "user_id", null: false
    t.index ["attention_needed"], name: "index_requests_on_attention_needed"
    t.index ["book_id"], name: "index_requests_on_book_id"
    t.index ["collection_source", "collection_id"], name: "index_requests_on_collection_source_and_collection_id"
    t.index ["created_via"], name: "index_requests_on_created_via"
    t.index ["external_source", "external_user_id"], name: "index_requests_on_external_source_and_external_user_id"
    t.index ["next_retry_at"], name: "index_requests_on_next_retry_at"
    t.index ["request_scope"], name: "index_requests_on_request_scope"
    t.index ["status", "search_claimed_at"], name: "index_requests_on_status_and_search_claimed_at"
    t.index ["status"], name: "index_requests_on_status"
    t.index ["user_id", "status"], name: "index_requests_on_user_id_and_status"
    t.index ["user_id"], name: "index_requests_on_user_id"
  end

  create_table "search_results", force: :cascade do |t|
    t.integer "acquisition_provider_id"
    t.string "blocklist_reason"
    t.datetime "blocklisted_at"
    t.integer "confidence_score"
    t.datetime "created_at", null: false
    t.string "detected_language"
    t.string "download_url"
    t.string "guid", null: false
    t.string "indexer"
    t.integer "indexer_id"
    t.string "info_url"
    t.integer "leechers"
    t.string "magnet_url"
    t.json "provider_payload", default: {}
    t.string "provider_result_id"
    t.datetime "published_at"
    t.integer "request_id", null: false
    t.json "score_breakdown"
    t.integer "seeders"
    t.bigint "size_bytes"
    t.string "source", default: "prowlarr"
    t.integer "status", default: 0, null: false
    t.string "title", null: false
    t.datetime "updated_at", null: false
    t.string "info_hash"
    t.index ["acquisition_provider_id", "provider_result_id"], name: "index_search_results_on_provider_result"
    t.index ["acquisition_provider_id"], name: "index_search_results_on_acquisition_provider_id"
    t.index ["request_id", "blocklisted_at"], name: "index_search_results_on_request_id_and_blocklisted_at"
    t.index ["request_id", "guid"], name: "index_search_results_on_request_id_and_guid", unique: true
    t.index ["request_id"], name: "index_search_results_on_request_id"
    t.index ["status"], name: "index_search_results_on_status"
  end

  create_table "sessions", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "ip_address"
    t.datetime "updated_at", null: false
    t.string "user_agent"
    t.integer "user_id", null: false
    t.index ["user_id"], name: "index_sessions_on_user_id"
  end

  create_table "settings", force: :cascade do |t|
    t.string "category", default: "general"
    t.datetime "created_at", null: false
    t.text "description"
    t.string "key", null: false
    t.datetime "updated_at", null: false
    t.text "value"
    t.string "value_type", default: "string", null: false
    t.index ["category"], name: "index_settings_on_category"
    t.index ["key"], name: "index_settings_on_key", unique: true
  end

  create_table "store_offers", force: :cascade do |t|
    t.string "author"
    t.string "checkout_url"
    t.string "cover_url"
    t.datetime "created_at", null: false
    t.boolean "drm_free", default: true, null: false
    t.string "drm_type"
    t.string "external_id", null: false
    t.json "formats", default: [], null: false
    t.json "isbns", default: [], null: false
    t.string "language"
    t.string "localized_price"
    t.string "market", null: false
    t.decimal "price_amount", precision: 12, scale: 4
    t.string "price_currency"
    t.string "provider", null: false
    t.datetime "quoted_at"
    t.integer "request_id", null: false
    t.string "storefront_url", null: false
    t.string "title", null: false
    t.datetime "updated_at", null: false
    t.index ["provider"], name: "index_store_offers_on_provider"
    t.index ["request_id", "provider", "external_id"], name: "index_store_offers_on_request_provider_external_id", unique: true
    t.index ["request_id"], name: "index_store_offers_on_request_id"
  end

  create_table "system_healths", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.datetime "last_check_at"
    t.datetime "last_success_at"
    t.text "message"
    t.string "service", null: false
    t.integer "status", default: 0, null: false
    t.datetime "updated_at", null: false
    t.index ["service"], name: "index_system_healths_on_service", unique: true
    t.index ["status"], name: "index_system_healths_on_status"
  end

  create_table "telegram_chat_authorizations", force: :cascade do |t|
    t.datetime "approved_at"
    t.integer "approved_by_id"
    t.string "chat_id", null: false
    t.string "chat_title"
    t.string "code_digest"
    t.datetime "code_generated_at"
    t.datetime "created_at", null: false
    t.datetime "paused_at"
    t.string "requested_by_telegram_user_id"
    t.string "requested_by_telegram_username"
    t.datetime "updated_at", null: false
    t.index ["approved_at"], name: "index_telegram_chat_authorizations_on_approved_at"
    t.index ["approved_by_id"], name: "index_telegram_chat_authorizations_on_approved_by_id"
    t.index ["chat_id"], name: "index_telegram_chat_authorizations_on_chat_id", unique: true
    t.index ["code_generated_at"], name: "index_telegram_chat_authorizations_on_code_generated_at"
    t.index ["paused_at"], name: "index_telegram_chat_authorizations_on_paused_at"
  end

  create_table "telegram_updates", force: :cascade do |t|
    t.string "chat_id"
    t.string "command"
    t.datetime "created_at", null: false
    t.string "telegram_user_id"
    t.string "update_id", null: false
    t.datetime "updated_at", null: false
    t.index ["telegram_user_id", "created_at"], name: "index_telegram_updates_on_telegram_user_id_and_created_at"
    t.index ["update_id"], name: "index_telegram_updates_on_update_id", unique: true
  end

  create_table "uploads", force: :cascade do |t|
    t.integer "book_id"
    t.boolean "book_reservation_created_book", default: false, null: false
    t.string "book_reservation_token"
    t.integer "book_type"
    t.string "cleanup_source_path"
    t.string "content_sha256"
    t.string "content_type"
    t.datetime "created_at", null: false
    t.string "destination_configured_root"
    t.string "destination_path"
    t.string "destination_root"
    t.text "error_message"
    t.string "file_path"
    t.bigint "file_size"
    t.string "library_path"
    t.boolean "manual_match", default: false, null: false
    t.boolean "manual_match_created_book", default: false, null: false
    t.integer "match_confidence"
    t.string "original_filename"
    t.string "parsed_author"
    t.string "parsed_title"
    t.datetime "processed_at"
    t.integer "request_id"
    t.integer "status", default: 0, null: false
    t.datetime "updated_at", null: false
    t.integer "user_id", null: false
    t.index ["book_id"], name: "index_uploads_on_book_id"
    t.index ["book_reservation_token"], name: "index_uploads_on_book_reservation_token", unique: true, where: "book_reservation_token IS NOT NULL"
    t.index ["book_type"], name: "index_uploads_on_book_type"
    t.index ["destination_path"], name: "index_active_uploads_on_destination_path", unique: true, where: "destination_path IS NOT NULL AND status IN (0, 1, 3)"
    t.index ["library_path"], name: "index_active_uploads_on_library_path", unique: true, where: "library_path IS NOT NULL AND status IN (0, 1, 3)"
    t.index ["processed_at"], name: "index_uploads_on_processed_at"
    t.index ["request_id"], name: "index_uploads_on_request_id"
    t.index ["status"], name: "index_uploads_on_status"
    t.index ["user_id"], name: "index_uploads_on_user_id"
  end

  create_table "users", force: :cascade do |t|
    t.text "backup_codes"
    t.datetime "created_at", null: false
    t.datetime "deleted_at"
    t.integer "failed_login_count", default: 0, null: false
    t.datetime "last_failed_login_at"
    t.string "last_failed_login_ip"
    t.datetime "locked_until"
    t.string "name", default: "", null: false
    t.string "oidc_provider"
    t.string "oidc_uid"
    t.boolean "otp_required", default: false, null: false
    t.string "otp_secret"
    t.string "password_digest", null: false
    t.integer "role", default: 0, null: false
    t.datetime "telegram_link_token_created_at"
    t.string "telegram_link_token_digest"
    t.string "telegram_user_id"
    t.string "telegram_username"
    t.datetime "updated_at", null: false
    t.string "username", null: false
    t.integer "hardcover_sign_in_generation", default: 0, null: false
    t.index ["deleted_at"], name: "index_users_on_deleted_at"
    t.index ["oidc_provider", "oidc_uid"], name: "index_users_on_oidc_provider_and_uid_unique", unique: true, where: "deleted_at IS NULL AND oidc_provider IS NOT NULL AND oidc_uid IS NOT NULL"
    t.index ["role"], name: "index_users_on_role"
    t.index ["telegram_link_token_digest"], name: "index_users_on_telegram_link_token_digest"
    t.index ["telegram_user_id"], name: "index_users_on_telegram_user_id_unique", unique: true, where: "deleted_at IS NULL AND telegram_user_id IS NOT NULL"
    t.index ["username"], name: "index_users_on_username", unique: true, where: "deleted_at IS NULL"
  end

  add_foreign_key "activity_logs", "users"
  add_foreign_key "agent_secret_handoffs", "api_tokens", on_delete: :nullify
  add_foreign_key "agent_secret_handoffs", "users", on_delete: :cascade
  add_foreign_key "api_tokens", "users"
  add_foreign_key "audio_chapter_overrides", "books", on_delete: :cascade
  add_foreign_key "consumer_device_grants", "users"
  add_foreign_key "consumer_progresses", "books"
  add_foreign_key "consumer_progresses", "users"
  add_foreign_key "consumer_reading_states", "books"
  add_foreign_key "consumer_reading_states", "users"
  add_foreign_key "download_routing_rules", "download_clients"
  add_foreign_key "downloads", "requests"
  add_foreign_key "downloads", "search_results", on_delete: :nullify
  add_foreign_key "hardcover_connections", "users"
  add_foreign_key "hardcover_request_budgets", "users"
  add_foreign_key "hardcover_subscription_items", "hardcover_subscriptions"
  add_foreign_key "hardcover_subscriptions", "users"
  add_foreign_key "kobo_account_book_files", "kobo_account_books"
  add_foreign_key "kobo_account_book_files", "users", column: "requested_by_id", on_delete: :nullify
  add_foreign_key "kobo_account_books", "kobo_accounts"
  add_foreign_key "kobo_account_shares", "kobo_accounts"
  add_foreign_key "kobo_account_shares", "users", column: "recipient_id"
  add_foreign_key "kobo_accounts", "users"
  add_foreign_key "kobo_deliveries", "books"
  add_foreign_key "kobo_deliveries", "kobo_account_book_files"
  add_foreign_key "kobo_deliveries", "kobo_account_books"
  add_foreign_key "kobo_deliveries", "kobo_account_shares"
  add_foreign_key "kobo_deliveries", "kobo_devices"
  add_foreign_key "kobo_deliveries", "kobo_kepub_copies", on_delete: :nullify
  add_foreign_key "kobo_devices", "users"
  add_foreign_key "kobo_local_entitlements", "kobo_devices", on_delete: :cascade
  add_foreign_key "kobo_tags", "kobo_devices", on_delete: :cascade
  add_foreign_key "notifications", "users"
  add_foreign_key "oidc_link_attempts", "users", on_delete: :cascade
  add_foreign_key "owned_library_connections", "users", column: "automatic_backup_user_id", on_delete: :nullify
  add_foreign_key "owned_library_items", "books", on_delete: :nullify
  add_foreign_key "owned_library_items", "owned_library_connections"
  add_foreign_key "owned_media_imports", "books", column: "created_book_id", on_delete: :nullify
  add_foreign_key "owned_media_imports", "owned_library_items"
  add_foreign_key "owned_media_imports", "requests", on_delete: :nullify
  add_foreign_key "owned_media_imports", "uploads", on_delete: :nullify
  add_foreign_key "owned_media_imports", "users", column: "requested_by_id", on_delete: :nullify
  add_foreign_key "read_along_alignments", "books", column: "audiobook_book_id", on_delete: :cascade
  add_foreign_key "read_along_alignments", "books", column: "ebook_book_id", on_delete: :cascade
  add_foreign_key "read_along_alignments", "users", column: "imported_by_id", on_delete: :nullify
  add_foreign_key "request_events", "downloads"
  add_foreign_key "request_events", "requests"
  add_foreign_key "requests", "books"
  add_foreign_key "requests", "users"
  add_foreign_key "search_results", "acquisition_providers"
  add_foreign_key "search_results", "requests"
  add_foreign_key "sessions", "users"
  add_foreign_key "store_offers", "requests", on_delete: :cascade
  add_foreign_key "telegram_chat_authorizations", "users", column: "approved_by_id"
  add_foreign_key "uploads", "books"
  add_foreign_key "uploads", "requests"
  add_foreign_key "uploads", "users"
end
