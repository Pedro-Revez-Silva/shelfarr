module WebPreviewNavigation
  private

  def open_web_app
    return false unless request.get? && request.format.html? && request.headers["Turbo-Frame"].blank? && flash.empty?
    return false unless WebPreview::Access.current.allows?(Current.user) && WarmEntry.preview_built?

    destination = yield
    return false unless destination

    headers["Cache-Control"] = "private, no-store"
    redirect_to destination, status: :found
  end

  def web_app_query(*keys)
    request.query_parameters.slice(*keys.map(&:to_s)).select { |_, value| value.is_a?(String) }
  end

  def web_app_search_query
    query = web_app_query(:q)
    kind = ContentKinds.normalize(params[:content_kind], default: nil)
    kind ? query.merge(kind: kind) : query
  end

  def web_app_book(work_id, **details)
    return unless work_id.is_a?(String)

    source, source_id = Book.parse_work_id(work_id)
    identity = WebPreview::BookPage.work_id(source, source_id)
    unless identity
      return web_preview_find_path(q: details[:title].first(200)) if details[:title].is_a?(String) && details[:title].present?
      return
    end

    metadata = WebPreview::BookHandoff.store(user: Current.user, details: details.merge(work_id: identity))
    web_preview_book_path(source: source, source_id: source_id, metadata: metadata, content_kind: details[:content_kind])
  end
end
