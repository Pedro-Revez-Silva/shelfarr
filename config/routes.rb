Rails.application.routes.draw do
  resource :session do
    get :verify_otp, on: :member
    post :submit_otp, on: :member
  end
  get "sign_up", to: "registrations#new", as: :sign_up
  post "sign_up", to: "registrations#create"

  get "auth/oidc/callback", to: "auth/omniauth_callbacks#oidc"
  get "auth/oidc/link", to: "auth/oidc_links#show", as: :oidc_link_handoff
  get "auth/oidc/link/result", to: "auth/oidc_links#result", as: :oidc_link_result
  get "auth/failure", to: "auth/omniauth_callbacks#failure"

  root "dashboard#index"

  get "search", to: "search#index"
  get "search/details", to: "search#details"
  get "search/modal/close", to: "search#close_modal", as: :search_modal_close
  get "search/results", to: "search#results"
  get "search/results/stream", to: "search#stream_results"
  get "search/results/snapshot", to: "search#snapshot_results"

  get "discover", to: "discover#index", as: :discover
  get "discover/lists", to: "discover#lists", as: :discover_lists
  get "discover/lists/:id", to: "discover#list", as: :discover_list
  get "discover/authors", to: "discover#authors", as: :discover_authors
  get "discover/authors/:id", to: "discover#author", as: :discover_author

  namespace :hardcover do
    resource :connection, only: [ :create, :destroy ] do
      post :authorize
      get :callback
      post :device
      get :device, action: :show_device
      post :device_poll
    end
    resources :subscriptions, only: [ :index, :create, :show, :update, :destroy ] do
      member do
        post :request_items
        post :refresh
        post :pause
        post :resume
        match "items/:item_id", action: :update_item, as: :item, via: [ :post, :patch ]
      end
    end
  end

  resources :library, only: [ :index, :show, :destroy ] do
    member do
      get :download
      post :retry_post_processing
    end
  end

  resource :profile, only: [ :show, :edit, :update ] do
    get :password, on: :member
    patch :update_password, on: :member
    post :link_oidc, on: :member
    delete :unlink_oidc, on: :member
    post :api_tokens, to: "profiles#create_api_token"
    delete "api_tokens/:id", to: "profiles#revoke_api_token", as: :api_token
    get :two_factor, on: :member
    post :enable_two_factor, on: :member
    delete :disable_two_factor, on: :member
    post :regenerate_backup_codes, on: :member
  end

  resources :kobo_accounts, only: [ :index, :create, :show, :destroy ] do
    post :poll, on: :member
    post :sync, on: :member
    resources :shares, only: [ :create, :destroy ], controller: "kobo_account_shares"
  end

  resources :kobo_shared_libraries, only: [ :index, :show ], path: "kobo_shared"
  resources :kobo_account_books, only: [ :show ], path: "kobo_books" do
    member do
      post :prepare
      post :deliver
      post :status
      get :cover
    end
  end

  resources :kobo_devices, only: [ :index, :create, :show, :update, :destroy ] do
    post :rotate, on: :member
    post :send_book, on: :member
    post :use_kobo_place, on: :member
    post :send_shelfarr_place, on: :member
  end

  scope "kobo/:kobo_token", controller: :kobo, defaults: { format: :json } do
    get "v1/initialization", action: :initialization
    post "v1/auth/device", action: :auth
    post "v1/auth/refresh", action: :auth
    get "v1/library/sync", action: :sync
    get "v1/library/tags", action: :tags
    post "v1/library/tags", action: :create_tag
    match "v1/library/tags/:tag_id", action: :update_tag, via: [ :put, :delete ]
    post "v1/library/tags/:tag_id/items", action: :add_tag_items
    post "v1/library/tags/:tag_id/Items", action: :add_tag_items
    post "v1/library/tags/:tag_id/items/delete", action: :remove_tag_items
    get "v1/library/:entitlement_id/metadata", action: :metadata
    match "v1/library/:entitlement_id/state", action: :state, via: [ :get, :put ]
    get "download/:entitlement_id/:revision_id", action: :download
    get ":entitlement_id/:width/:height/:greyscale/image.jpg", action: :cover
    get ":entitlement_id/:width/:height/:quality/:greyscale/image.jpg", action: :cover
    %w[v1/user/profile v1/user/wishlist v1/user/loyalty/benefits v1/deals v1/affiliate].each do |path|
      get path, action: :optional_store_resource
    end
    post "v1/analytics/gettests", action: :optional_store_resource
    post "v1/analytics/event", action: :optional_store_resource
    match "*unmatched", action: :unsupported, via: :all
    match "", action: :unsupported, via: :all
  end

  resources :notifications, only: [ :index ] do
    member do
      post :mark_read
    end
    collection do
      post :mark_all_read
      delete :clear_all
    end
  end

  resources :requests, only: [ :index, :show, :new, :create, :destroy ] do
    member do
      get :download
      post :manual_magnet
      post :manual_nzb
      post :retry
    end
  end

  resources :uploads, only: [ :index, :new, :create, :show ]

  namespace :api, defaults: { format: :json } do
    namespace :consumer do
      namespace :v1 do
        post "auth/device", to: "auth#device"
        post "auth/token", to: "auth#token"
        post "auth/revoke", to: "accounts#revoke"
        get "me", to: "accounts#show"
        get "server", to: "server#show", as: :server, format: true, constraints: { format: "json" }
        get "continue", to: "library#continue"
        get "discover", to: "discover#index"
        resources :requests, only: [ :index, :show, :create, :destroy ]
        get "library/:id/assets/:asset_id", to: "library#asset", as: :asset
        get "library/:id/assets/:asset_id/reading_order", to: "library#reading_order", as: :asset_reading_order
        get "library/:id/assets/:asset_id/read_along", to: "library#read_along", as: :asset_read_along
        get "library/:id/assets/:asset_id/read_along/resources/*path", to: "library#read_along_resource", as: :asset_read_along_resource, format: false
        get "library/:id/assets/:asset_id/read_along/audio/:audio_asset_id", to: "library#read_along_audio", as: :asset_read_along_audio
        post "library/:id/assets/:asset_id/transfer_grant", to: "library#transfer_grant", as: :asset_transfer_grant
        get "library/:id/assets/:asset_id/transfer", to: "transfers#show", as: :asset_transfer
        resources :library, only: [ :index, :show ] do
          get :progress, to: "progress#show", on: :member
          put :progress, to: "progress#update", on: :member
          put :reading_status, to: "reading_status#update", on: :member
        end
      end
    end
    namespace :v1 do
      get "search", to: "search#index"
      resources :requests, only: [ :index, :create, :show, :destroy ] do
        member do
          get :search_results
          post :grab
          post :blocklist_and_next
          post :retry
        end
      end
      resources :users, only: [ :create ]
    end
  end

  get "apps/android", to: "android_apps#show", as: :android_app, format: false
  get "apps/android/:channel", to: "android_app_files#feed", as: :android_app_feed,
    format: true, constraints: { channel: /release|development/, format: "json" }
  get "apps/android/:channel/:file", to: "android_app_files#apk", as: :android_app_apk,
    format: false, constraints: { channel: /release|development/, file: /[1-9]\d{0,9}-[0-9a-f]{64}\.apk/ }

  get "manifest.webmanifest", to: "web_app_manifests#show", as: :web_app_manifest, format: false
  get "consumer/connect", to: "consumer/connections#show", as: :consumer_connect
  post "consumer/connect", to: "consumer/connections#create"
  get "read-offline-worker.js", to: "consumer/offline#worker", as: :consumer_offline_worker, format: false
  get "read", to: "consumer/library#index", as: :consumer_library
  get "read/offline", to: "consumer/offline#shell", as: :consumer_offline_shell, format: false
  get "read/offline/account", to: "consumer/offline#account", as: :consumer_offline_account, defaults: { format: :json }
  get "read/offline/publications", to: "consumer/offline#publications", as: :consumer_offline_publications, defaults: { format: :json }
  get "read/downloads", to: "consumer/offline#downloads", as: :consumer_downloads, format: false
  get "read/:id", to: "consumer/library#show", as: :consumer_publication
  get "read/:id/assets/:asset_id", to: "consumer/library#asset", as: :consumer_asset
  get "read/:id/assets/:asset_id/reading_order", to: "consumer/library#reading_order", as: :consumer_asset_reading_order
  get "read/:id/assets/:asset_id/read_along", to: "consumer/library#read_along", as: :consumer_read_along
  get "read/:id/assets/:asset_id/read_along/resources/*path", to: "consumer/library#read_along_resource", as: :consumer_read_along_resource, format: false
  get "read/:id/assets/:asset_id/read_along/audio/:audio_asset_id", to: "consumer/library#read_along_audio", as: :consumer_read_along_audio
  put "read/:id/progress", to: "consumer/library#progress", as: :consumer_progress
  put "read/:id/reading_status", to: "consumer/library#reading_status", as: :consumer_reading_status

  get "preview", to: "web_preview/shell#index", as: :web_preview
  get "preview/library", to: "web_preview/shell#show", as: :web_preview_library
  get "preview/library/uploads", to: "web_preview/shell#show", as: :web_preview_uploads
  get "preview/library/:id", to: "web_preview/shell#show", as: :web_preview_publication, constraints: { id: /[1-9]\d{0,18}/ }
  get "preview/library/:id/read", to: "web_preview/shell#moved_reader", constraints: { id: /[1-9]\d{0,18}/ }
  get "preview/library/downloads", to: "web_preview/shell#moved_downloads"
  get "preview/read/downloads", to: "web_preview/shell#downloads", as: :web_preview_downloads
  get "preview/library_files/:id/download", to: "web_preview/library_downloads#show", as: :web_preview_library_download, constraints: { id: /[1-9]\d{0,18}/ }
  get "preview/read/offline-worker.js", to: "web_preview/offline_worker#show", as: :web_preview_offline_worker, format: false
  get "preview/read/:id", to: "web_preview/shell#reader", as: :web_preview_reader, constraints: { id: /[1-9]\d{0,18}/ }
  get "preview/discover", to: "web_preview/shell#show", as: :web_preview_discover
  get "preview/books/:source/:source_id", to: "web_preview/shell#show", as: :web_preview_book,
    constraints: { source: /hardcover|google_books|openlibrary|comic_vine/, source_id: /[A-Za-z0-9_-]{1,64}/ }
  get "preview/requests", to: "web_preview/shell#show", as: :web_preview_requests
  get "preview/requests/:id", to: "web_preview/shell#show", as: :web_preview_request, constraints: { id: /[1-9]\d{0,18}/ }
  get "preview/account", to: "web_preview/shell#show", as: :web_preview_account
  get "preview/account/:section", to: "web_preview/shell#show", as: :web_preview_account_section, constraints: { section: /security|devices|connections|about/ }
  get "preview/account/devices/kobo/:id", to: "web_preview/shell#show", as: :web_preview_kobo_reader, constraints: { id: /[1-9]\d{0,18}/ }
  get "preview/account/devices/kobo-accounts/:id", to: "web_preview/shell#show", as: :web_preview_kobo_account, constraints: { id: /[1-9]\d{0,18}/ }
  get "preview/account/devices/kobo-shared/:id", to: "web_preview/shell#show", as: :web_preview_kobo_shared, constraints: { id: /[1-9]\d{0,18}/ }
  get "preview/account/devices/kobo-books/:id", to: "web_preview/shell#show", as: :web_preview_kobo_book, constraints: { id: /[1-9]\d{0,18}/ }
  get "preview/find", to: "web_preview/shell#show", as: :web_preview_find
  get "preview/find/lists", to: "web_preview/shell#show", as: :web_preview_find_lists
  get "preview/find/lists/:id", to: "web_preview/shell#show", as: :web_preview_find_list, constraints: { id: /[1-9]\d{0,18}/ }
  get "preview/find/authors", to: "web_preview/shell#show", as: :web_preview_find_authors
  get "preview/find/authors/:id", to: "web_preview/shell#show", as: :web_preview_find_author, constraints: { id: /[1-9]\d{0,18}/ }
  get "preview/find/following", to: "web_preview/shell#show", as: :web_preview_following
  get "preview/find/following/:id", to: "web_preview/shell#show", as: :web_preview_following_item, constraints: { id: /[1-9]\d{0,18}/ }
  get "preview/notifications", to: "web_preview/shell#show", as: :web_preview_notifications
  scope "preview/api/v1", module: :web_preview, as: :web_preview_api, defaults: { format: :json } do
    get "session", to: "sessions#show"
    get "continue", to: "library#continue"
    get "library", to: "library#index"
    get "library/:id", to: "library#show"
    put "library/:id/reading_status", to: "library#reading_status"
    post "library/:id/retry_post_processing", to: "library#retry_post_processing"
    post "library/:id/removal", to: "library#remove"
    get "library/:id/audio_chapters", to: "admin/audio_chapters#show"
    post "library/:id/audio_chapters/:asset_id/match", to: "admin/audio_chapters#match"
    put "library/:id/audio_chapters/:asset_id", to: "admin/audio_chapters#update"
    get "auth/bootstrap", to: "bootstrap#show"
    get "library/:id/reader", to: "reader#show", as: :reader
    get "library/:id/progress", to: "reader#progress", as: :progress
    put "library/:id/progress", to: "reader#save_progress"
    get "library/:id/assets/:asset_id/reading_order", to: "reader#reading_order", as: :reading_order
    get "accounts/:account/library/:id/assets/:asset_id", to: "media#show", as: :media
    get "accounts/:account/library/:id/assets/:asset_id/read_along", to: "read_along#manifest", as: :read_along
    get "accounts/:account/library/:id/assets/:asset_id/read_along/resources/*path", to: "read_along#resource", as: :read_along_resource, format: false
    get "accounts/:account/library/:id/assets/:asset_id/read_along/audio/:audio_asset_id", to: "read_along#audio", as: :read_along_audio
    get "discover", to: "discover#index"
    get "find/shelves", to: "hardcover_browse#shelves", as: :find_shelves
    get "find/lists", to: "hardcover_browse#lists", as: :find_lists
    get "find/authors", to: "hardcover_browse#authors", as: :find_authors
    get "following", to: "following#index", as: :following
    post "following", to: "following#create"
    constraints id: /[1-9]\d{0,18}/ do
      get "find/lists/:id", to: "hardcover_browse#list", as: :find_list
      get "find/authors/:id", to: "hardcover_browse#author", as: :find_author
      get "following/:id", to: "following#show", as: :following_item
      post "following/:id/confirm", to: "following#confirm", as: :following_confirm
      put "following/:id/settings", to: "following#settings", as: :following_settings
      post "following/:id/request", to: "following#request_items", as: :following_request
      post "following/:id/check", to: "following#check", as: :following_check
      post "following/:id/pause", to: "following#pause", as: :following_pause
      post "following/:id/resume", to: "following#resume", as: :following_resume
      post "following/:id/stop", to: "following#stop", as: :following_stop
      post "following/:id/items/:item_id", to: "following#item", as: :following_book, constraints: { item_id: /[1-9]\d{0,18}/ }
    end
    get "uploads", to: "uploads#index", as: :uploads
    post "uploads", to: "uploads#create"
    get "uploads/requests/:request_id", to: "uploads#request_context", as: :upload_request_context
    constraints source: /hardcover|google_books|openlibrary|comic_vine/, source_id: /[A-Za-z0-9_-]{1,64}/ do
      get "books/:source/:source_id", to: "books#show", as: :book
      post "books/:source/:source_id/requests", to: "books#create_request", as: :book_requests
      get "books/:source/:source_id/collection", to: "books#collection", as: :book_collection
      post "books/:source/:source_id/collection/requests", to: "books#create_collection_request", as: :book_collection_requests
    end
    post "requests/bulk/retry", to: "requests#bulk_retry", as: :requests_bulk_retry
    post "requests/bulk/cancel", to: "requests#bulk_cancel", as: :requests_bulk_cancel
    post "requests/bulk/retry_all", to: "requests#bulk_retry_all", as: :requests_bulk_retry_all
    post "requests/:id/selection", to: "requests#selection", as: :request_selection
    post "requests/:id/search", to: "requests#search", as: :request_search
    post "requests/:id/cancel", to: "requests#cancel", as: :request_cancel
    get "requests", to: "requests#index", as: :requests
    get "requests/:id", to: "requests#show", as: :request
    post "requests/:id/retry", to: "requests#retry", as: :request_retry
    post "requests/:id/remove", to: "requests#remove", as: :request_remove
    post "requests/:id/withdraw", to: "requests#withdraw", as: :request_withdraw
    post "requests/:id/manual", to: "requests#manual", as: :request_manual
    get "notifications", to: "notifications#index", as: :notifications
    post "notifications/read", to: "notifications#mark_all_read", as: :notifications_read
    post "notifications/clear", to: "notifications#clear", as: :notifications_clear
    post "notifications/:id/read", to: "notifications#mark_read", as: :notification_read
    get "account", to: "accounts#show", as: :account
    put "account/profile", to: "accounts#profile", as: :account_profile
    post "account/password", to: "accounts#password", as: :account_password
    post "account/two_factor/setup", to: "account_security#setup_two_factor", as: :account_two_factor_setup
    post "account/two_factor/enable", to: "account_security#enable_two_factor", as: :account_two_factor_enable
    post "account/two_factor/disable", to: "account_security#disable_two_factor", as: :account_two_factor_disable
    post "account/two_factor/backup_codes", to: "account_security#backup_codes", as: :account_backup_codes
    post "account/api_tokens", to: "account_security#create_api_token", as: :account_api_tokens
    post "account/api_tokens/:id/revoke", to: "account_security#revoke_api_token", as: :account_api_token_revoke
    post "account/oidc/link", to: "account_security#link_oidc", as: :account_oidc_link
    get "account/oidc/outcome", to: "account_security#oidc_outcome", as: :account_oidc_outcome
    post "account/oidc/unlink", to: "account_security#unlink_oidc", as: :account_oidc_unlink
    get "account/hardcover", to: "hardcover_connections#show", as: :hardcover_connection
    post "account/hardcover/api_key", to: "hardcover_connections#create", as: :hardcover_api_key
    post "account/hardcover/authorize", to: "hardcover_connections#authorize", as: :hardcover_authorize
    post "account/hardcover/device", to: "hardcover_connections#device", as: :hardcover_device
    post "account/hardcover/device/poll", to: "hardcover_connections#device_poll", as: :hardcover_device_poll
    post "account/hardcover/device/cancel", to: "hardcover_connections#cancel_device", as: :hardcover_device_cancel
    post "account/hardcover/disconnect", to: "hardcover_connections#disconnect", as: :hardcover_disconnect
    get "account/kobo_readers", to: "kobo_readers#index", as: :kobo_readers
    post "account/kobo_readers", to: "kobo_readers#create"
    get "account/kobo_accounts", to: "kobo_accounts#index", as: :kobo_accounts
    post "account/kobo_accounts", to: "kobo_accounts#create"
    constraints id: /[1-9]\d{0,18}/ do
      get "account/kobo_readers/:id", to: "kobo_readers#show", as: :kobo_reader
      put "account/kobo_readers/:id", to: "kobo_readers#update", as: nil
      post "account/kobo_readers/:id/connection_address", to: "kobo_readers#connection_address", as: :kobo_reader_connection_address
      post "account/kobo_readers/:id/revoke", to: "kobo_readers#revoke", as: :kobo_reader_revoke
      post "account/kobo_readers/:id/send", to: "kobo_readers#send_book", as: :kobo_reader_send
      post "account/kobo_readers/:id/places/kobo", to: "kobo_readers#use_kobo_place", as: :kobo_reader_kobo_place
      post "account/kobo_readers/:id/places/shelfarr", to: "kobo_readers#send_shelfarr_place", as: :kobo_reader_shelfarr_place
      get "library/:id/kobo", to: "kobo_readers#book", as: :library_kobo
      get "account/kobo_accounts/:id", to: "kobo_accounts#show", as: :kobo_account
      post "account/kobo_accounts/:id/poll", to: "kobo_accounts#poll", as: :kobo_account_poll
      post "account/kobo_accounts/:id/refresh", to: "kobo_accounts#refresh", as: :kobo_account_refresh
      post "account/kobo_accounts/:id/shares", to: "kobo_accounts#share", as: :kobo_account_shares
      post "account/kobo_accounts/:id/shares/:share_id/remove", to: "kobo_accounts#unshare", as: :kobo_account_share_remove, constraints: { share_id: /[1-9]\d{0,18}/ }
      post "account/kobo_accounts/:id/disconnect", to: "kobo_accounts#disconnect", as: :kobo_account_disconnect
      get "kobo_catalogues/:id", to: "kobo_books#catalogue", as: :kobo_catalogue
      get "kobo_books/:id", to: "kobo_books#show", as: :kobo_book
      post "kobo_books/:id/prepare", to: "kobo_books#prepare", as: :kobo_book_prepare
      post "kobo_books/:id/deliver", to: "kobo_books#deliver", as: :kobo_book_deliver
    end
  end

  get "preview/admin", to: "web_preview/shell#show", as: :web_preview_admin
  get "preview/admin/settings", to: "web_preview/shell#show", as: :web_preview_admin_settings
  get "preview/server", to: "web_preview/shell#show", as: :web_preview_server
  get "preview/server/setup", to: "web_preview/shell#show", as: :web_preview_server_setup
  get "preview/admin/setup_wizard", to: "web_preview/shell#show", as: :web_preview_admin_setup_wizard
  get "preview/server/system/activity", to: "web_preview/shell#show", as: :web_preview_server_activity
  get "preview/server/people/users/new", to: "web_preview/shell#show", as: :web_preview_server_new_person
  get "preview/server/people/users/:id", to: "web_preview/shell#show", as: :web_preview_server_person, constraints: { id: /[1-9]\d{0,18}/ }
  get "preview/server/:category", to: "web_preview/shell#show", as: :web_preview_server_category,
    constraints: { category: /policy|sources|downloads|library|notifications|people|system/ }
  scope "preview/api/v1/admin", module: "web_preview/admin", as: :web_preview_api_admin, defaults: { format: :json } do
    get "overview", to: "overview#show"
    get "activity", to: "activity#index", as: :activity
    get "setup", to: "setup#show"
    put "setup/steps/:step", to: "setup#update", as: :setup_step, constraints: { step: /[a-z_]{1,40}/ }
    post "setup/skip", to: "setup#skip", as: :setup_skip
    post "setup/restart", to: "setup#restart", as: :setup_restart
    get "setup/agent", to: "setup_agent#show", as: :setup_agent
    post "setup/agent/sessions", to: "setup_agent#create_session", as: :setup_agent_sessions
    delete "setup/agent/sessions/:id", to: "setup_agent#destroy_session", as: :setup_agent_session, constraints: { id: /[1-9]\d{0,18}/ }
    post "setup/agent/handoffs/:public_id/fulfill", to: "setup_agent#fulfill_handoff", as: :setup_agent_handoff_fulfill, constraints: { public_id: /shh_[A-Za-z0-9]{1,40}/ }
    post "setup/agent/handoffs/:public_id/cancel", to: "setup_agent#cancel_handoff", as: :setup_agent_handoff_cancel, constraints: { public_id: /shh_[A-Za-z0-9]{1,40}/ }
    post "overview/health_check", to: "overview#health_check", as: :health_check
    post "overview/update_check", to: "overview#update_check", as: :update_check
    get "settings", to: "settings#show"
    put "settings/groups/:group", to: "settings#update", as: :settings_group, constraints: { group: /[a-z_]{1,40}/ }
    post "settings/probes/:probe", to: "settings#probe", as: :settings_probe, constraints: { probe: /[a-z_]{1,40}/ }
    get "settings/library", to: "library#show", as: :settings_library
    post "settings/library/sync", to: "library#sync", as: :settings_library_sync
    get "settings/telegram_chats", to: "telegram_chats#index", as: :telegram_chats
    post "settings/telegram_chats", to: "telegram_chats#create"
    post "settings/telegram_chats/:id/pause", to: "telegram_chats#pause", as: :telegram_chat_pause
    post "settings/telegram_chats/:id/resume", to: "telegram_chats#resume", as: :telegram_chat_resume
    delete "settings/telegram_chats/:id", to: "telegram_chats#destroy", as: :telegram_chat
    get "downloads", to: "downloads#show"
    post "downloads/clients", to: "downloads#create_client", as: :download_clients
    put "downloads/clients/:id", to: "downloads#update_client", as: :download_client
    delete "downloads/clients/:id", to: "downloads#destroy_client"
    post "downloads/clients/:id/test", to: "downloads#test_client", as: :download_client_test
    post "downloads/clients/:id/move", to: "downloads#move_client", as: :download_client_move
    post "downloads/rules", to: "downloads#create_rule", as: :download_rules
    put "downloads/rules/:id", to: "downloads#update_rule", as: :download_rule
    delete "downloads/rules/:id", to: "downloads#destroy_rule"
    get "audible", to: "audible_backup#show", as: :audible
    get "audible/catalogue", to: "audible_backup#catalogue", as: :audible_catalogue
    get "audible/revision", to: "audible_backup#revision", as: :audible_revision
    put "audible/companion", to: "audible_backup#update_connection", as: :audible_companion
    post "audible/test", to: "audible_backup#test", as: :audible_test
    post "audible/sign_in", to: "audible_backup#start_sign_in", as: :audible_sign_in
    post "audible/sign_in/complete", to: "audible_backup#complete_sign_in", as: :audible_sign_in_complete
    post "audible/sync", to: "audible_backup#sync", as: :audible_sync
    post "audible/existing_backup", to: "audible_backup#back_up_existing", as: :audible_existing_backup
    post "audible/existing_backup/dismiss", to: "audible_backup#dismiss_existing_backup", as: :audible_existing_backup_dismiss
    put "audible/automation", to: "audible_backup#update_automation", as: :audible_automation
    post "audible/items/:item_id/backup", to: "audible_backup#back_up_item", as: :audible_item_backup, constraints: { item_id: /[1-9]\d{0,18}/ }
    post "uploads/:id/retry", to: "uploads#retry", as: :upload_retry
    get "uploads/:id/matches", to: "uploads#matches", as: :upload_matches
    post "uploads/:id/match", to: "uploads#match", as: :upload_match
    delete "uploads/:id", to: "uploads#destroy", as: :upload
    get "acquisition_providers", to: "acquisition_providers#show", as: :acquisition_providers
    post "acquisition_providers", to: "acquisition_providers#create"
    constraints id: /[1-9]\d{0,18}/ do
      put "acquisition_providers/:id", to: "acquisition_providers#update", as: :acquisition_provider
      delete "acquisition_providers/:id", to: "acquisition_providers#destroy", as: nil
      post "acquisition_providers/:id/test", to: "acquisition_providers#test", as: :acquisition_provider_test
    end
    get "users", to: "users#index", as: :users
    post "users", to: "users#create"
    constraints id: /[1-9]\d{0,18}/ do
      get "users/:id", to: "users#show", as: :user
      put "users/:id", to: "users#update", as: nil
      put "users/:id/password", to: "users#password", as: :user_password
      post "users/:id/remove", to: "users#remove", as: :user_remove
    end
  end

  post "mcp", to: "mcp#create", as: :mcp
  get "mcp", to: "mcp#show"
  delete "mcp", to: "mcp#destroy"

  namespace :integrations, defaults: { format: :json } do
    post "telegram/webhook", to: "telegram_webhooks#create"
  end

  namespace :admin do
    root "dashboard#index"
    post "check_updates", to: "dashboard#check_updates"
    post "run_health_check", to: "dashboard#run_health_check"
    resources :users
    resources :uploads, only: [ :index, :new, :create, :show, :destroy ] do
      member do
        post :retry
        post :match_and_retry
      end
    end
    resource :setup_wizard, only: [ :show, :update ], controller: "setup_wizard" do
      post :skip
      post :restart
    end
    get "setup_wizard/agent", to: "agent_setup#show", as: :setup_wizard_agent
    post "setup_wizard/agent/sessions", to: "agent_setup#create_session", as: :setup_wizard_agent_sessions
    delete "setup_wizard/agent/sessions/:id", to: "agent_setup#destroy_session", as: :setup_wizard_agent_session, constraints: { id: /[1-9]\d{0,18}/ }
    constraints public_id: /shh_[A-Za-z0-9]{1,40}/ do
      get "setup_wizard/secret_handoffs/:public_id", to: "agent_setup#handoff", as: :setup_wizard_secret_handoff
      post "setup_wizard/secret_handoffs/:public_id", to: "agent_setup#fulfill", as: nil
      post "setup_wizard/secret_handoffs/:public_id/cancel", to: "agent_setup#cancel", as: :setup_wizard_secret_handoff_cancel
    end
    resources :download_clients do
      member do
        post :test
        post :move_up
        post :move_down
      end
    end
    resources :acquisition_providers do
      member do
        post :test
      end
    end
    resources :owned_library_connections, only: [ :index, :create, :update ] do
      member do
        post :test
        post :auth_start
        post :auth_complete
        post :sync
        post :backup_existing
        post :dismiss_existing_backup
        patch :automation, action: :update_automation
        post "items/:item_id/backup", action: :backup, as: :backup_item
      end
    end
    resources :download_routing_rules, except: [ :show ]
    resources :settings, only: [ :index, :update ] do
      collection do
        patch :bulk_update
        post :test_indexer
        post :test_prowlarr
        post :sync_audiobookshelf_library
        post :test_audiobookshelf
        post :test_flaresolverr
        post :test_zlibrary
        post :test_gutenberg
        post :test_librivox
        post :test_ebooks_com
        post :test_hardcover
        post :test_google_books
        post :test_open_library
        post :test_comic_vine
        post :test_oidc
        post :test_webhook
        post :test_discord
        post :test_telegram
        post :setup_telegram_webhook
        post :approve_telegram_chat
        post "telegram_chats/:id/pause", to: "settings#pause_telegram_chat", as: :pause_telegram_chat
        post "telegram_chats/:id/resume", to: "settings#resume_telegram_chat", as: :resume_telegram_chat
        delete "telegram_chats/:id", to: "settings#delete_telegram_chat", as: :delete_telegram_chat
      end
    end
    resource :bulk_operations, only: [] do
      post :retry_selected
      post :cancel_selected
      post :retry_all
    end
    resources :activity_logs, only: [ :index ]
    resources :requests, only: [] do
      resources :search_results, only: [ :index ] do
        member do
          post :select
        end
        collection do
          post :refresh
        end
      end
    end
  end

  get "up" => "rails/health#show", as: :rails_health_check
end
