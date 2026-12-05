# frozen_string_literal: true

module KoboLogFilter
  def filtered_path
    logged = super
    logged = logged.split("?", 2).first if kobo_reader_request?
    logged.gsub(%r{(/kobo/)[^/?]+}, '\1[FILTERED]')
  end

  def filtered_parameters
    return super unless kobo_reader_request?

    path_parameters.slice(:controller, :action, :format).stringify_keys
  end

  private

  def kobo_reader_request?
    path_info.to_s.match?(%r{(?:\A|/)kobo/[^/]+(?:/|\z)})
  end
end

ActionDispatch::Request.prepend(KoboLogFilter)
