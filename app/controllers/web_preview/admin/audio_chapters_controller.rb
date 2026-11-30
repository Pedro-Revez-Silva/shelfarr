class WebPreview::Admin::AudioChaptersController < WebPreview::Admin::BaseController
  include ConsumerWebPublication

  class Conflict < StandardError; end
  class SessionEnded < StandardError; end

  rescue_from Conflict, with: -> { render_error("chapters_changed", :conflict, message: "The chapter list changed. Reload it before trying again.") }
  rescue_from SessionEnded, with: -> { render_error("signed_out", :unauthorized) }
  rescue_from Consumer::LibraryAssets::Unavailable, with: -> { render_error("asset_unavailable", :gone) }
  rescue_from Consumer::AudioTimeline::Invalid, with: -> { render_error("invalid_chapters", :unprocessable_entity, message: "Use ordered, non-overlapping chapters within the audio file's duration.") }
  rescue_from Consumer::AudnexusChapters::InvalidEdition, with: -> { render_error("invalid_edition", :unprocessable_entity, message: "Enter a 10-character Audible ID and choose its marketplace.") }
  rescue_from Consumer::AudnexusChapters::Unavailable, with: -> { render_error("chapters_unavailable", :bad_gateway, message: "Audnexus could not provide reliable chapter data for that edition.") }

  def show
    book = audiobook
    files = Consumer::LibraryAssets.new(book).list
    file = params[:asset_id].present? ? files.find { |item| item.id == params[:asset_id] } : files.first
    selected = file && editor(book, file)
    confirm_editor!
    render json: { account: web_preview_account_id, files: files.map { |item| { id: item.id, filename: item.filename } },
      editor: selected }
  end

  def match
    book = audiobook
    file = selected_file(book)
    unless Consumer::LibraryAssets.new(book).list.one?
      return render_error("invalid_edition", :unprocessable_entity, message: "Audnexus matching is available for single-file audiobooks.")
    end

    current = editor(book, file)
    raise Conflict unless request.request_parameters["revision"] == current[:revision]

    confirm_editor!
    asin = request.request_parameters["asin"].presence || current[:asin]
    suggestions = Consumer::AudnexusChapters.new(asin: asin.is_a?(String) ? asin.strip.upcase : asin,
      region: request.request_parameters["region"]).suggest(current[:chapters])
    confirm_editor!
    render json: { account: web_preview_account_id, revision: current[:revision], chapters: suggestions }
  end

  def update
    book = audiobook
    file = selected_file(book)
    original = embedded_timeline(book, file)
    saved = nil
    book.with_lock do
      confirm_editor!
      current = editor(book, file, original: original)
      body = request.request_parameters
      raise Conflict unless body["revision"] == current[:revision]
      raise Consumer::AudioTimeline::Invalid unless body.key?("chapters")

      selected_file(book)
      record = AudioChapterOverride.find_or_initialize_by(book: book, asset_id: file.id)
      if body["chapters"].nil?
        record.destroy! if record.persisted?
      else
        record.chapters = Consumer::AudioTimeline.validated(body["chapters"], duration: current[:duration_seconds])
        record.save!
      end
      saved = editor(book, file, original: original)
    end
    render json: { account: web_preview_account_id, editor: saved }
  end

  private

  def audiobook
    book = web_book(params[:id])
    raise ActiveRecord::RecordNotFound unless book.audiobook?

    book
  end

  def selected_file(book)
    file = Consumer::LibraryAssets.new(book).find(params[:asset_id])
    raise Consumer::LibraryAssets::Unavailable unless file

    file
  end

  def embedded_timeline(book, file)
    timeline = Consumer::AudioTimeline.new(book).embedded(file)
    timeline unless RemoteResult.failed?(timeline)
  end

  def editor(book, file, original: embedded_timeline(book, file))
    saved = AudioChapterOverride.find_by(book: book, asset_id: file.id)
    chapters = saved&.chapters || original&.fetch(:chapters) || []
    duration = original&.fetch(:duration_seconds)
    revision = Digest::SHA256.hexdigest([ file.id, duration, chapters ].to_json)
    { asset_id: file.id, revision: revision, duration_seconds: duration, chapters: chapters,
      asin: original&.fetch(:asin), custom: saved.present? }
  end

  def confirm_editor!
    oldest = SettingsService.get(:session_max_age_days, default: 30).days.ago
    raise SessionEnded unless Current.session && Session.exists?(id: Current.session.id, created_at: oldest..)
    raise ActiveRecord::RecordNotFound unless (user = User.active.admin.find_by(id: Current.user.id)) && WebPreview::Access.current.allows?(user)
  end
end
