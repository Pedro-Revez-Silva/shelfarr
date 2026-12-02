module Authentication
  extend ActiveSupport::Concern
  include OfflineContinuity

  included do
    before_action :require_authentication
    helper_method :authenticated?
  end

  class_methods do
    def allow_unauthenticated_access(**options)
      skip_before_action :require_authentication, **options
    end
  end

  private
    def authenticated?
      resume_session
    end

    def require_authentication
      resume_session || request_authentication
    end

    def resume_session(update_cookies: true)
      Current.session ||= find_session_by_cookie(update_cookies: update_cookies)
    end

    def find_session_by_cookie(update_cookies:)
      return nil unless cookies.signed[:session_id]

      session = Session.find_by(id: cookies.signed[:session_id])
      return update_cookies ? session_not_found : nil unless session

      max_age_days = SettingsService.get(:session_max_age_days, default: 30)
      if session.created_at < max_age_days.days.ago || session.user&.deleted?
        end_cookie_session(session) if update_cookies
        return nil
      end

      session
    end

    def session_not_found
      rotate_offline_continuity
      nil
    end

    def end_cookie_session(session)
      session.destroy
      cookies.delete(:session_id)
      rotate_offline_continuity
      nil
    end

    def request_authentication
      if User.active.none?
        redirect_to sign_up_path
        return
      end

      session[:return_to_after_authenticating] = request.url
      redirect_to new_session_path
    end

    def after_authentication_url
      return_to = session.delete(:return_to_after_authenticating)
      return return_to if return_to && return_to != root_url
      return web_preview_library_url if WebPreview::Access.current.allows?(Current.user) && WarmEntry.preview_built?

      root_url
    end

    def start_new_session_for(user)
      user.sessions.create!(user_agent: request.user_agent, ip_address: request.remote_ip).tap do |session|
        Current.session = session
        max_age_days = SettingsService.get(:session_max_age_days, default: 30)
        cookies.signed[:session_id] = {
          value: session.id,
          expires: max_age_days.days.from_now,
          httponly: true,
          same_site: :lax
          # Note: secure flag intentionally omitted for self-hosted HTTP access
          # If using HTTPS via reverse proxy, the proxy handles secure transport
        }
        rotate_offline_continuity(include_reader: true)
        OidcLinkFlow.rotate_sign_in_epoch(request.env)
      end
    end

    def terminate_session
      Current.session.destroy
      cookies.delete(:session_id)
      rotate_offline_continuity(include_reader: true)
      OidcLinkFlow.rotate_sign_in_epoch(request.env)
    end
end
