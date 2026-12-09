# frozen_string_literal: true

class WebPreview::ShellController < ApplicationController
  include WebPreviewAccess
  include WebPreviewReaderShells

  CONTENT_SECURITY_POLICY = [
    "default-src 'none'", "script-src 'self'", "style-src 'self'", "font-src 'self'", "img-src 'self' https: data:",
    "connect-src 'self'", "manifest-src 'self'", "form-action 'self'", "base-uri 'self'", "frame-ancestors 'self'", "object-src 'none'"
  ].join("; ").freeze
  SIGN_IN_WARNING = /\AYou used a backup code\. You have \d+ codes remaining\.\z/

  def index
    redirect_to web_preview_library_path, status: :see_other
  end

  def show
    headers["Cache-Control"] = "private, no-store"
    headers["Content-Security-Policy"] = CONTENT_SECURITY_POLICY
    @boot = {
      version: 1,
      account: web_preview_account_id,
      mount: web_preview_path,
      api: web_preview_api_session_path.delete_suffix("/session"),
      classic_library: consumer_library_path,
      reader_formats: Consumer::ReaderFormats::SUPPORTED,
      offline: web_preview_offline_boot,
      read: { base: request.script_name.to_s, account: consumer_offline_account_path, publications: consumer_offline_publications_path,
        downloads: consumer_downloads_path, continuity_cookie: read_offline_continuity_cookie }
    }
    warning = flash[:warning]
    @boot[:sign_in_warning] = warning if warning.is_a?(String) && SIGN_IN_WARNING.match?(warning)
    @boot[:beta_label] = helpers.release_channel.label if helpers.release_channel.beta?
    render layout: false
  end

  def reader
    render_reader_shell("reader")
  end

  def downloads
    render_reader_shell("downloads")
  end

  def moved_reader
    redirect_to web_preview_reader_path(params[:id]), status: :found
  end

  def moved_downloads
    redirect_to web_preview_downloads_path, status: :found
  end

  private

  def render_reader_shell(view)
    headers.merge!(reader_shell_headers(view))
    render html: reader_shell_document(view).html_safe
  end

  def web_preview_not_found
    return render(file: Rails.public_path.join("404.html"), status: :not_found, layout: false) unless Current.user

    release = helpers.tag.meta(name: "shelfarr-base", content: request.script_name.to_s) + helpers.javascript_importmap_tags("web_preview_access_refused")
    page = Rails.public_path.join("404.html").read.sub("</head>", "#{release}</head>")
    render html: page.html_safe, status: :not_found
  end

  def web_preview_signed_out
    request_authentication
  end
end
