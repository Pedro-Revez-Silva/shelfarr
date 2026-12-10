# frozen_string_literal: true

#
class Consumer::OfflineController < ApplicationController
  include ConsumerWebPublication
  include ConsumerReadShell

  WORKER_SOURCE = Rails.root.join("app/javascript/consumer_offline_worker.js")
  OFFLINE_FONTS = %w[Newsreader-Regular.ttf Newsreader-SemiBold.ttf].freeze
  MAX_PUBLICATIONS = 50

  allow_unauthenticated_access only: %i[worker shell]
  skip_after_action :verify_same_origin_request, only: :worker
  before_action :private_response, only: %i[account publications downloads]

  def shell
    return render_read_shell(cache_control: "no-cache") if offline_shell_in_web_app?

    headers["Cache-Control"] = "no-cache"
    render layout: "consumer_offline"
  end

  def worker
    source = File.read(WORKER_SOURCE)
    web_app = offline_shell_in_web_app?
    shell = web_app ? read_shell_document : render_to_string(:shell, layout: "consumer_offline", formats: [ :html ])
    assets = web_app ? read_shell_assets : offline_asset_paths
    config = { version: Digest::SHA256.hexdigest([ source, shell, *assets ].join("\0")).first(24),
      shell: consumer_offline_shell_path, assets: assets }
    headers["Cache-Control"] = "no-cache"
    headers["X-Content-Type-Options"] = "nosniff"
    render plain: "self.SHELFARR_OFFLINE = #{config.to_json};\n#{source}", content_type: "text/javascript"
  end

  def account
    payload = { account: Current.user.id.to_s, csrf_token: form_authenticity_token,
      session_max_age_days: SettingsService.get(:session_max_age_days, default: 30).to_i }
    payload.merge!(continuity: confirm_read_offline_continuity, offline_expires_in: offline_window) if params[:continuity] == "1"
    render json: payload
  end

  def publications
    ids = params[:ids].is_a?(String) ? params[:ids].split(",").uniq : []
    if ids.empty? || ids.size > MAX_PUBLICATIONS || ids.any? { |id| !id.match?(/\A[1-9]\d{0,18}\z/) }
      return render json: { error: "invalid_publications" }, status: :unprocessable_entity
    end

    books = Book.acquired.where(book_type: Consumer::LibraryScope.types(nil, graphic: true), id: ids).to_a
    representations = Consumer::Publication.many(books, user: Current.user, routes: self, reader_formats: web_reader_formats, read_along: true,
      audio_timeline: params[:timeline] == "1" && ids.one?)
    render json: { account: Current.user.id.to_s, missing: ids - books.map { |book| book.id.to_s },
      publications: books.map { |book| web_publication(book, representations.fetch(book)) } }
  end

  def downloads
    return render_read_shell if read_in_web_app?

    render layout: "consumer"
  end

  private

  def require_authentication
    return super unless action_name == "account" && params[:continuity] == "1" && request.format.json?

    resume_session(update_cookies: false) || request_authentication
  end

  def request_authentication
    return super unless request.format.json?

    private_response
    render json: { error: "signed_out" }, status: :unauthorized
  end

  def offline_asset_paths
    imports = JSON.parse(Rails.application.importmap.to_json(resolver: helpers, cache_key: "json:#{request.script_name}")).fetch("imports").values
    pdf = Consumer::LibraryHelper.pdf_resource_paths.map { |path| helpers.asset_path(path) }
    [ helpers.stylesheet_path("consumer"), *OFFLINE_FONTS.map { |font| helpers.asset_path(font) }, *imports, *pdf ].uniq
  end

  def private_response
    headers["Cache-Control"] = "private, no-store"
  end
end
