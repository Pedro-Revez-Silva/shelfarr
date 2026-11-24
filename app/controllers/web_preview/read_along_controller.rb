# frozen_string_literal: true

class WebPreview::ReadAlongController < WebPreview::MediaController
  include ConsumerReadAlongResponse

  def manifest
    render_read_along_manifest(web_book(params[:id]), params[:asset_id], routes: :preview)
  end

  def resource
    serve_read_along_resource(web_book(params[:id]), params[:asset_id], params[:path])
  end

  def audio
    serve_read_along_audio(web_book(params[:id]), params[:asset_id], params[:audio_asset_id])
  end
end
