# frozen_string_literal: true

class API::Consumer::V1::TransfersController < API::Consumer::V1::BaseController
  include ActionController::DataStreaming
  include ConsumerMediaResponse

  QUERY = /\Agrant=([^&;=]+)\z/

  skip_before_action :authenticate_consumer
  before_action :authenticate_grant
  rescue_from ActiveRecord::RecordNotFound, with: -> { render json: { error: "not_found" }, status: :not_found }

  def show
    serve_consumer_asset(consumer_book, params[:asset_id])
  end

  private

  def authenticate_grant
    headers["Cache-Control"] = "private, no-store"
    headers["Referrer-Policy"] = "no-referrer"
    grant = QUERY.match(request.query_string)&.captures&.first
    return if grant && Consumer::TransferGrant.verify(grant, book_id: params[:id], asset_id: params[:asset_id])

    render json: { error: "invalid_grant" }, status: :unauthorized
  end
end
