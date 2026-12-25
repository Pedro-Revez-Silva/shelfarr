source "https://rubygems.org"

gem "rails", "~> 8.1.4", ">= 8.1.4.1"
# Rack 3.2.8 and older keep a folded Content-ID break in a multipart name,
# take the boundary from a substring match, and scan the load path for unknown charsets.
gem "rack", ">= 3.2.9"
# websocket-driver 0.8.2 buffers data after close and accepts draft handshakes by default.
gem "websocket-driver", ">= 0.9.1", require: false
# Loofah CSS tokenizer. 1.0.7 leaves a bad URL open after an escaped backslash.
gem "crass", ">= 1.0.10"
# HTML scrubber. 2.25.2 turns an escaped CSS url() and some SVG hrefs into live references.
gem "loofah", ">= 2.25.3"
# HTML parser. 1.19.4 leaves < and > unescaped in serialized attribute values.
gem "nokogiri", ">= 1.19.5"
# msgpack before 1.8.7 sizes a container from an uncapped header count.
gem "msgpack", ">= 1.8.7"
# Safe-list sanitizer. 1.7.1 shares one scrubber across concurrent sanitize calls.
gem "rails-html-sanitizer", ">= 1.7.2"
gem "propshaft"
# sqlite3 2.9.6 can truncate a SQL string of 4 GiB or larger.
gem "sqlite3", ">= 2.10.2"
gem "puma", ">= 8.1.3"
gem "importmap-rails"
gem "turbo-rails"
gem "stimulus-rails"
gem "tailwindcss-rails"

gem "bcrypt", "~> 3.1.7"

# Windows does not include zoneinfo files, so bundle the tzinfo-data gem
gem "tzinfo-data", platforms: %i[ windows jruby ]

gem "solid_cache"
gem "solid_queue"
gem "solid_cable"

gem "bootsnap", ">= 1.27.1", require: false

gem "kamal", ">= 2.13.0", require: false
# Kamal's SSH client. 7.3.7 and older leave a later ProxyJump hop unescaped.
gem "net-ssh", "~> 7.3", ">= 7.3.8", require: false

# Add HTTP asset caching/compression and X-Sendfile acceleration to Puma [https://github.com/basecamp/thruster/]
gem "thruster", require: false

# 2.0.3 rejects caller-supplied operation and MiniMagick option names.
# ruby-vips is a soft dependency; variants and cover probes load libvips.
gem "image_processing", "~> 2.0.3"
gem "ruby-vips", "~> 2.3.0"

gem "faraday"
gem "faraday-multipart"
# Addressable 2.9.0 mis-normalizes dotted paths and can display a misleading host.
gem "addressable", ">= 2.9.1"
# Public and private suffix boundaries for credential-bearing redirects
gem "public_suffix", "~> 7.0"
gem "resolv", "~> 0.8.1"
gem "oj"
gem "rubyzip", ">= 3.9.0", require: "zip"
gem "bencode"
gem "id3tag"
gem "psych", ">= 5.5.4"
gem "rdoc", ">= 8.2.0", require: false
gem "rotp"
gem "rqrcode"
# OmniAuth 2.1.4 builds OAuth callback URLs from a client-supplied host.
gem "omniauth", ">= 2.4.3"
gem "omniauth-rails_csrf_protection"
gem "omniauth_openid_connect"

group :development, :test do
  gem "dotenv-rails"
  gem "faker"
  gem "debug", platforms: %i[ mri windows ], require: "debug/prelude"

  gem "bundler-audit", require: false

  gem "brakeman", require: false

  gem "rubocop-rails-omakase", require: false
end

group :development do
  gem "web-console"
  gem "lefthook", require: false
end

group :test do
  gem "capybara"
  gem "selenium-webdriver"
  gem "webmock"
  gem "vcr"
  gem "minitest", "~> 5.25"
  gem "simplecov", ">= 1.3.3", require: false
  gem "mutant", require: false
  gem "mutant-minitest", require: false
end
