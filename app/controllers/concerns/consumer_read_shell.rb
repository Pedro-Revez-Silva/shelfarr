# frozen_string_literal: true

module ConsumerReadShell
  POLICY = [
    "default-src 'none'", "script-src 'self'", "style-src 'self' 'unsafe-inline' blob:", "font-src 'self' blob: data:",
    "img-src 'self' https: blob: data:", "media-src 'self'", "connect-src 'self'", "frame-src 'self'", "manifest-src 'self'",
    "form-action 'self'", "base-uri 'self'", "frame-ancestors 'self'", "object-src 'none'", "worker-src 'self'"
  ].join("; ").freeze
  COPIED_DEFAULT_HEADERS = %w[X-Content-Type-Options X-Frame-Options Referrer-Policy].freeze
  FONTS = %w[Newsreader-Regular.ttf Newsreader-SemiBold.ttf].freeze
  BUNDLE = %w[web/preview.js web/preview.css].freeze
  ENGINES = %w[consumer_reader_engine.js consumer_pdf_engine.js].freeze

  private

  def read_in_web_app?
    request.format.html? && request.headers["Turbo-Frame"].blank? && flash.empty? &&
      WebPreview::Access.current.allows?(Current.user) && WarmEntry.preview_built?
  end

  def offline_shell_in_web_app?
    WebPreview::Access.current.everyone? && WarmEntry.preview_built?
  end

  def render_read_shell(cache_control: "private, no-store")
    headers.merge!(read_shell_headers(cache_control))
    render html: read_shell_document.html_safe
  end

  def read_shell_headers(cache_control)
    Rails.application.config.action_dispatch.default_headers.to_h.slice(*COPIED_DEFAULT_HEADERS)
      .merge("Content-Security-Policy" => POLICY, "Cache-Control" => cache_control)
  end

  def read_shell_document
    render_to_string(template: "consumer/read_shell", layout: false, formats: [ :html ], locals: { boot: read_shell_boot })
  end

  def read_shell_boot
    { version: 1, runtime: "read", base: request.script_name.to_s, library: consumer_library_path, downloads: consumer_downloads_path,
      account: consumer_offline_account_path, publications: consumer_offline_publications_path, sign_in: new_session_path,
      mount: web_preview_path, api: web_preview_api_session_path.delete_suffix("/session"), preview_downloads: web_preview_downloads_path,
      continuity_cookie: OfflineContinuity.cookie_name("#{request.script_name}/read"),
      reader_engine: helpers.asset_path("consumer_reader_engine.js"),
      page_engine: { engine: helpers.asset_path("consumer_pdf_engine.js"), **helpers.consumer_pdf_resources } }
  end

  def read_shell_assets
    pdf = Consumer::LibraryHelper.pdf_resource_paths
    [ *BUNDLE, *FONTS, *ENGINES, *pdf ].map { |path| helpers.asset_path(path) }.uniq
  end
end
