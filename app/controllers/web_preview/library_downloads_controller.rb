# frozen_string_literal: true

class WebPreview::LibraryDownloadsController < ApplicationController
  include WebPreviewAccess
  include ConsumerWebPublication
  include LibraryFileDownload

  def show
    @book = web_book(params[:id])
    response.cache_control.replace(private: true, no_store: true)
    serve_library_book_download
  rescue ActiveRecord::RecordNotFound
    web_preview_not_found
  end

  private

  def download_book
    @book
  end

  def download_failure_location
    web_preview_publication_path(@book, download: "failed")
  end

  def web_preview_not_found
    render file: Rails.public_path.join("404.html"), status: :not_found, layout: false
  end

  def web_preview_signed_out
    request_authentication
  end
end
