# frozen_string_literal: true

require_relative "comparison"

module Migration
  module Volume
    module Contracts
      QUEUE_GROWTH = %w[solid_queue_jobs solid_queue_ready_executions solid_queue_scheduled_executions solid_queue_claimed_executions solid_queue_failed_executions
                        solid_queue_blocked_executions solid_queue_pauses].freeze
      TOKEN_USE = { "api_tokens" => %w[last_used_at updated_at] }.freeze
      API_TOKENS_AFTER_UPGRADE = [
        'CREATE TABLE "api_tokens" ("id" integer PRIMARY KEY AUTOINCREMENT NOT NULL, "created_at" datetime(6) NOT NULL, "expires_at" datetime(6), "last_used_at" datetime(6), ',
        '"name" varchar NOT NULL, "revoked_at" datetime(6), "scopes" text DEFAULT \'[]\' NOT NULL, "token_digest" varchar NOT NULL, "token_prefix" varchar NOT NULL, ',
        '"updated_at" datetime(6) NOT NULL, "user_id" integer, "issued_via" varchar, "replaces_api_token_id" integer, "connection_key" varchar, ',
        "CONSTRAINT \"fk_rails_f16b5e0447\"\nFOREIGN KEY (\"user_id\")\n  REFERENCES \"users\" (\"id\")\n)"
      ].join.freeze
      BOOKS_AFTER_UPGRADE = [
        'CREATE TABLE "books" ("id" integer PRIMARY KEY AUTOINCREMENT NOT NULL, "acquisition_reservation_owner_id" integer, ',
        '"acquisition_reservation_owner_type" varchar, "acquisition_reservation_token" varchar, "author" varchar, ',
        '"book_type" integer DEFAULT 0 NOT NULL, "comic_vine_id" varchar, "content_kind" integer DEFAULT 0 NOT NULL, "cover_url" varchar, ',
        '"created_at" datetime(6) NOT NULL, "description" text, "file_path" varchar, "google_books_id" varchar, "hardcover_id" varchar, ',
        '"isbn" varchar, "issue_number" varchar, "language" varchar DEFAULT \'en\', "metadata_backfill_checked_at" datetime(6), ',
        '"metadata_source" varchar DEFAULT \'openlibrary\', "narrator" varchar, "open_library_edition_id" varchar, "open_library_work_id" varchar, ',
        '"publisher" varchar, "reference_target_roots" text, "release_date" date, "series" varchar, "series_position" varchar, ',
        '"series_start_year" integer, "title" varchar NOT NULL, "updated_at" datetime(6) NOT NULL, "year" integer, "dnb_id" varchar)'
      ].join.freeze
      USERS_AFTER_UPGRADE = [
        'CREATE TABLE "users" ("id" integer PRIMARY KEY AUTOINCREMENT NOT NULL, "backup_codes" text, "created_at" datetime(6) NOT NULL, ',
        '"deleted_at" datetime(6), "failed_login_count" integer DEFAULT 0 NOT NULL, "last_failed_login_at" datetime(6), "last_failed_login_ip" varchar, ',
        '"locked_until" datetime(6), "name" varchar DEFAULT \'\' NOT NULL, "oidc_provider" varchar, "oidc_uid" varchar, ',
        '"otp_required" boolean DEFAULT FALSE NOT NULL, "otp_secret" varchar, "password_digest" varchar NOT NULL, "role" integer DEFAULT 0 NOT NULL, ',
        '"telegram_link_token_created_at" datetime(6), "telegram_link_token_digest" varchar, "telegram_user_id" varchar, "telegram_username" varchar, ',
        '"updated_at" datetime(6) NOT NULL, "username" varchar NOT NULL, "hardcover_sign_in_generation" integer DEFAULT 0 NOT NULL)'
      ].join.freeze
      DOWNLOADS_AFTER_UPGRADE = [
        'CREATE TABLE "downloads" ("id" integer PRIMARY KEY AUTOINCREMENT NOT NULL, "configuration_failure" boolean DEFAULT FALSE NOT NULL, ',
        '"created_at" datetime(6) NOT NULL, "direct_book_path" varchar, "direct_content_manifest" text, "direct_destination_path" varchar, ',
        '"direct_output_root" varchar, "direct_output_root_device" varchar, "direct_output_root_inode" varchar, "direct_publication_kind" varchar, ',
        '"direct_reservation_token" varchar, "direct_staging_device" varchar, "direct_staging_inode" varchar, "direct_staging_parent_device" varchar, ',
        '"direct_staging_parent_inode" varchar, "direct_staging_path" varchar, "download_client_id" varchar, "download_path" varchar, "download_type" varchar, ',
        '"external_id" varchar, "external_id_released_at" datetime(6), "library_replacement_state" text, "name" varchar, ',
        '"not_found_count" integer DEFAULT 0 NOT NULL, "post_processing_cleanup_state" text, "post_processing_job_id" varchar, "progress" integer DEFAULT 0, ',
        '"request_id" integer NOT NULL, "replace_library_file" boolean DEFAULT FALSE NOT NULL, "search_result_id" integer, "size_bytes" bigint, ',
        '"status" integer DEFAULT 0 NOT NULL, "updated_at" datetime(6) NOT NULL, "blocklisted_info_hash" varchar, "blocklisted_release_guid" varchar, ',
        "CONSTRAINT \"fk_rails_931cd419e2\"\nFOREIGN KEY (\"request_id\")\n  REFERENCES \"requests\" (\"id\")\n, ",
        "CONSTRAINT \"fk_rails_e0347d2ce1\"\nFOREIGN KEY (\"search_result_id\")\n  REFERENCES \"search_results\" (\"id\")\n ON DELETE SET NULL)"
      ].join.freeze
      SEARCH_RESULTS_AFTER_UPGRADE = [
        'CREATE TABLE "search_results" ("id" integer PRIMARY KEY AUTOINCREMENT NOT NULL, "acquisition_provider_id" integer, "blocklist_reason" varchar, ',
        '"blocklisted_at" datetime(6), "confidence_score" integer, "created_at" datetime(6) NOT NULL, "detected_language" varchar, "download_url" varchar, ',
        '"guid" varchar NOT NULL, "indexer" varchar, "indexer_id" integer, "info_url" varchar, "leechers" integer, "magnet_url" varchar, ',
        '"provider_payload" json DEFAULT \'{}\', "provider_result_id" varchar, "published_at" datetime(6), "request_id" integer NOT NULL, ',
        '"score_breakdown" json, "seeders" integer, "size_bytes" bigint, "source" varchar DEFAULT \'prowlarr\', "status" integer DEFAULT 0 NOT NULL, ',
        '"title" varchar NOT NULL, "updated_at" datetime(6) NOT NULL, "info_hash" varchar, ',
        "CONSTRAINT \"fk_rails_8d80d6d133\"\nFOREIGN KEY (\"acquisition_provider_id\")\n  REFERENCES \"acquisition_providers\" (\"id\")\n, ",
        "CONSTRAINT \"fk_rails_a84ed21e08\"\nFOREIGN KEY (\"request_id\")\n  REFERENCES \"requests\" (\"id\")\n)"
      ].join.freeze
      SOLID_QUEUE_JOBS_AFTER_UPGRADE = [
        'CREATE TABLE "solid_queue_jobs" ("id" integer PRIMARY KEY AUTOINCREMENT NOT NULL, "active_job_id" varchar, "arguments" text, "class_name" varchar NOT NULL, ',
        '"concurrency_key" varchar, "created_at" datetime(6) NOT NULL, "finished_at" datetime(6), "priority" integer DEFAULT 0 NOT NULL, "queue_name" varchar NOT NULL, ',
        '"scheduled_at" datetime(6), "updated_at" datetime(6) NOT NULL, "batch_id" bigint)'
      ].join.freeze
      UPGRADE_ADDED_COLUMNS = {
        "api_tokens" => %w[issued_via replaces_api_token_id connection_key],
        "books" => %w[dnb_id],
        "downloads" => %w[blocklisted_info_hash blocklisted_release_guid],
        "search_results" => %w[info_hash],
        "solid_queue_jobs" => %w[batch_id],
        "users" => %w[hardcover_sign_in_generation]
      }.freeze
      UPGRADE_DEFINITIONS = {
        "api_tokens" => API_TOKENS_AFTER_UPGRADE,
        "books" => BOOKS_AFTER_UPGRADE,
        "downloads" => DOWNLOADS_AFTER_UPGRADE,
        "search_results" => SEARCH_RESULTS_AFTER_UPGRADE,
        "solid_queue_jobs" => SOLID_QUEUE_JOBS_AFTER_UPGRADE,
        "users" => USERS_AFTER_UPGRADE
      }.freeze

      module_function

      def upgrade
        Allowances.new(mutable_columns: TOKEN_USE, new_row_tables: [ "schema_migrations" ] + QUEUE_GROWTH, new_tables: true, added_columns: UPGRADE_ADDED_COLUMNS,
                       new_tables_empty: false, volatile_files: [], definitions_after: UPGRADE_DEFINITIONS)
      end

      def same_schema
        Allowances.new(mutable_columns: TOKEN_USE, new_row_tables: QUEUE_GROWTH, new_tables: false, added_columns: {}, new_tables_empty: false, volatile_files: [], definitions_after: {})
      end

      def retained_activity
        same_schema.merge(new_tables: false)
      end

      def strict
        Allowances.none
      end
    end
  end
end
