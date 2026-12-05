# frozen_string_literal: true

require "test_helper"

class ZLibraryClientTest < ActiveSupport::TestCase
  setup do
    SettingsService.set(:zlibrary_enabled, true)
    SettingsService.set(:zlibrary_url, "https://z-library.sk")
    SettingsService.set(:zlibrary_email, "reader@example.com")
    SettingsService.set(:zlibrary_password, "secret")
    SettingsService.set(:zlibrary_remix_userid, "")
    SettingsService.set(:zlibrary_remix_userkey, "")
    ZLibraryClient.reset_connection!
    stub_request(:get, %r{\Ahttps://[^/]+/eapi/info/domains\z})
      .to_return(
        status: 200,
        body: { success: 1 }.to_json,
        headers: { "Content-Type" => "application/json" }
      )
  end

  teardown do
    SettingsService.set(:zlibrary_enabled, false)
    SettingsService.set(:zlibrary_url, "https://z-library.sk")
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:zlibrary_remix_userid, "")
    SettingsService.set(:zlibrary_remix_userkey, "")
    ZLibraryClient.reset_connection!
  end

  test "configured? requires enable flag and credentials" do
    assert ZLibraryClient.configured?

    SettingsService.set(:zlibrary_enabled, false)
    assert_not ZLibraryClient.configured?
  end

  test "test_connection returns true when login succeeds" do
    VCR.turned_off do
      stub_zlibrary_login_success
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .to_return(status: 200, body: { success: 1, books: [] }.to_json, headers: json_headers)

      result = ZLibraryClient.test_connection
      assert_instance_of RemoteResult::Ok, result
      assert_equal true, result.value
    end
  end

  test "test_connection reports a search timeout as a connection failure" do
    VCR.turned_off do
      stub_zlibrary_login_success
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .to_raise(Faraday::TimeoutError.new("search timed out"))

      error = assert_raises(ZLibraryClient::ConnectionError) { ZLibraryClient.test_connection! }

      assert_match(/Failed to connect to Z-Library/, error.message)
      result = ZLibraryClient.test_connection
      assert_instance_of RemoteResult::Failed, result
      assert_instance_of ZLibraryClient::ConnectionError, result.error
    end
  end

  test "search returns parsed results" do
    VCR.turned_off do
      stub_zlibrary_login_success
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .to_return(
          status: 200,
          body: {
            success: 1,
            books: [
              {
                id: 999,
                hash: "deadbeef",
                name: "Test Book",
                author: "Author",
                year: "2024",
                extension: "epub",
                filesize: "12345",
                language: "English"
              }
            ]
          }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      results = ZLibraryClient.search("Test Book", language: "english")

      assert_equal 1, results.size
      assert_equal "999", results.first.id
      assert_equal "en", results.first.language
    end
  end

  test "login follows a 307 redirect and accepts the redirected login response" do
    VCR.turned_off do
      stub_request(:post, "https://z-library.sk/eapi/user/login")
        .with(body: "email=reader%40example.com&password=secret")
        .to_return(
          status: 307,
          headers: {
            "Location" => "https://z-library.sk/eapi/user/login/",
            "Set-Cookie" => "zlib_session=abc; Path=/"
          }
        )
      stub_request(:post, "https://z-library.sk/eapi/user/login/")
        .with(
          body: "email=reader%40example.com&password=secret",
          headers: { "Cookie" => "zlib_session=abc" }
        )
        .to_return(
          status: 200,
          body: { success: 1, user: { id: "12345", remix_userkey: "abc123" } }.to_json,
          headers: { "Content-Type" => "application/json" }
        )
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=abc123" })
        .to_return(
          status: 200,
          body: {
            success: 1,
            books: [ { id: 999, hash: "deadbeef", name: "Test Book", extension: "epub" } ]
          }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      auth = ZLibraryClient.send(:login)
      results = ZLibraryClient.search("Test Book")

      assert_equal "12345", auth[:remix_userid]
      assert_equal "abc123", auth[:remix_userkey]
      assert_equal "z-library.sk", auth[:domain]
      assert_equal "https://z-library.sk", auth[:base_url]
      assert_equal "999", results.first.id
    end
  end

  test "login follows a 308 redirect and replays the login body" do
    VCR.turned_off do
      stub_request(:post, "https://z-library.sk/eapi/user/login")
        .with(body: "email=reader%40example.com&password=secret")
        .to_return(status: 308, headers: { "Location" => "/eapi/user/login/permanent" })
      stub_request(:post, "https://z-library.sk/eapi/user/login/permanent")
        .with(body: "email=reader%40example.com&password=secret")
        .to_return(status: 200, body: zlibrary_login_success_body, headers: json_headers)

      auth = ZLibraryClient.send(:login)

      assert_equal "12345", auth[:remix_userid]
      assert_equal "https://z-library.sk", auth[:base_url]
    end
  end

  test "login follows a 302 without resending credentials" do
    VCR.turned_off do
      stub_request(:post, "https://z-library.sk/eapi/user/login")
        .with(body: "email=reader%40example.com&password=secret")
        .to_return(status: 302, headers: { "Location" => "https://z-library.sk/eapi/user/login/session" })
      stub_request(:get, "https://z-library.sk/eapi/user/login/session")
        .to_return(status: 200, body: zlibrary_login_success_body, headers: json_headers)
      replayed = stub_request(:post, "https://z-library.sk/eapi/user/login/session")

      auth = ZLibraryClient.send(:login)

      assert_equal "12345", auth[:remix_userid]
      assert_not_requested replayed
    end
  end

  test "login follows a 303 back to the same URL as a GET" do
    VCR.turned_off do
      stub_request(:post, "https://z-library.sk/eapi/user/login")
        .to_return(status: 303, headers: { "Location" => "/eapi/user/login" })
      stub_request(:get, "https://z-library.sk/eapi/user/login")
        .to_return(status: 200, body: zlibrary_login_success_body, headers: json_headers)

      assert_equal "12345", ZLibraryClient.send(:login)[:remix_userid]
    end
  end

  test "login rejects redirects across unlisted public and private suffixes" do
    %w[co.il github.io pages.dev].each do |suffix|
      SettingsService.set(:zlibrary_url, "https://books.example.#{suffix}")
      ZLibraryClient.reset_connection!

      VCR.turned_off do
        stub_request(:post, "https://books.example.#{suffix}/eapi/user/login")
          .to_return(status: 307, headers: { "Location" => "https://evil.other.#{suffix}/eapi/user/login" })
        untrusted = stub_request(:post, "https://evil.other.#{suffix}/eapi/user/login")
          .to_return(status: 200, body: zlibrary_login_success_body, headers: json_headers)

        error = assert_raises(ZLibraryClient::AuthenticationError) { ZLibraryClient.send(:login) }

        assert_match(/untrusted redirect/, error.message)
        assert_not_requested untrusted
      end
    end
  end

  test "saved sessions use and remember the origin reached by the domain probe" do
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:zlibrary_remix_userid, "12345")
    SettingsService.set(:zlibrary_remix_userkey, "saved-key")

    VCR.turned_off do
      stub_request(:get, "https://z-library.sk/eapi/info/domains")
        .to_return(status: 307, headers: { "Location" => "https://z-lib.gd/eapi/info/domains" })
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .to_return(status: 307, headers: { "Location" => "https://z-lib.gd/eapi/book/search" })
      search = stub_request(:post, "https://z-lib.gd/eapi/book/search")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=saved-key" })
        .to_return(status: 200, body: { success: 1, books: [] }.to_json, headers: json_headers)

      assert_empty ZLibraryClient.search("Test Book")
      ZLibraryClient.instance_variable_set(:@auth_cache, nil)
      assert_empty ZLibraryClient.search("Another Book")

      assert_requested search, times: 2
      assert_requested :get, "https://z-library.sk/eapi/info/domains", times: 1
      assert_not_requested :post, "https://z-library.sk/eapi/book/search"
    end
  end

  test "login follows a 307 to another configured Z-Library domain and searches there" do
    SettingsService.set(:zlibrary_url, "https://z-library.sk\nhttps://1lib.sk")

    VCR.turned_off do
      stub_request(:post, "https://z-library.sk/eapi/user/login")
        .with(body: "email=reader%40example.com&password=secret")
        .to_return(
          status: 307,
          headers: {
            "Location" => "https://1lib.sk/eapi/user/login",
            "Set-Cookie" => "zlib_session=secret; Path=/"
          }
        )
      stub_request(:post, "https://1lib.sk/eapi/user/login")
        .with { |request| request.body == "email=reader%40example.com&password=secret" && request.headers["Cookie"].nil? }
        .to_return(
          status: 200,
          body: { success: 1, user: { id: "777", remix_userkey: "from-1lib" } }.to_json,
          headers: json_headers
        )
      stub_request(:post, "https://1lib.sk/eapi/book/search")
        .to_return(
          status: 200,
          body: {
            success: 1,
            books: [ { id: 999, hash: "deadbeef", name: "Test Book", extension: "epub" } ]
          }.to_json,
          headers: json_headers
        )

      results = ZLibraryClient.search("Test Book")

      assert_equal "999", results.first.id
      assert_requested(:post, "https://1lib.sk/eapi/book/search") do |request|
        assert_equal "remix_userid=777; remix_userkey=from-1lib", request.headers["Cookie"]
      end
      assert_not_requested(:post, "https://z-library.sk/eapi/book/search")
    end
  end

  test "login follows a 307 to another host on the same registrable domain" do
    SettingsService.set(:zlibrary_url, "https://books.z-library.sk")

    VCR.turned_off do
      stub_request(:post, "https://books.z-library.sk/eapi/user/login")
        .to_return(status: 307, headers: { "Location" => "https://login.z-library.sk/eapi/user/login" })
      stub_request(:post, "https://login.z-library.sk/eapi/user/login")
        .with(body: "email=reader%40example.com&password=secret")
        .to_return(status: 200, body: zlibrary_login_success_body, headers: json_headers)

      auth = ZLibraryClient.send(:login)

      assert_equal "login.z-library.sk", auth[:domain]
      assert_equal "https://login.z-library.sk", auth[:base_url]
    end
  end

  test "login does not follow a redirect to a different site under a shared public suffix" do
    SettingsService.set(:zlibrary_url, "https://books.example.co.uk")

    VCR.turned_off do
      stub_request(:post, "https://books.example.co.uk/eapi/user/login")
        .to_return(status: 307, headers: { "Location" => "https://evil.other.co.uk/eapi/user/login" })
      other_site = stub_request(:post, "https://evil.other.co.uk/eapi/user/login")

      error = assert_raises ZLibraryClient::AuthenticationError do
        ZLibraryClient.send(:login)
      end

      assert_match(/untrusted redirect/, error.message)
      assert_not_requested other_site
    end
  end

  test "login does not send credentials to an untrusted redirect host" do
    VCR.turned_off do
      stub_request(:post, "https://z-library.sk/eapi/user/login")
        .to_return(status: 307, headers: { "Location" => "https://evil.example/eapi/user/login" })
      evil = stub_request(:post, "https://evil.example/eapi/user/login")
        .to_return(status: 200, body: zlibrary_login_success_body, headers: json_headers)

      error = assert_raises ZLibraryClient::AuthenticationError do
        ZLibraryClient.send(:login)
      end

      assert_match(/untrusted redirect/, error.message)
      assert_not_requested evil
    end
  end

  test "login does not follow an https to http redirect" do
    VCR.turned_off do
      stub_request(:post, "https://z-library.sk/eapi/user/login")
        .to_return(status: 307, headers: { "Location" => "http://z-library.sk/eapi/user/login" })
      downgrade = stub_request(:post, "http://z-library.sk/eapi/user/login")

      error = assert_raises ZLibraryClient::AuthenticationError do
        ZLibraryClient.send(:login)
      end

      assert_match(/untrusted redirect/, error.message)
      assert_not_requested downgrade
    end
  end

  test "login stops after the redirect hop cap" do
    VCR.turned_off do
      (0..5).each do |index|
        path = index.zero? ? "/eapi/user/login" : "/eapi/user/login/#{index}"
        stub_request(:post, "https://z-library.sk#{path}")
          .to_return(
            status: 307,
            headers: { "Location" => "https://z-library.sk/eapi/user/login/#{index + 1}" }
          )
      end
      beyond_cap = stub_request(:post, "https://z-library.sk/eapi/user/login/6")

      error = assert_raises ZLibraryClient::AuthenticationError do
        ZLibraryClient.send(:login)
      end

      assert_match(/too many redirects/, error.message)
      assert_requested(:post, "https://z-library.sk/eapi/user/login/5")
      assert_not_requested beyond_cap
    end
  end

  test "login stops when a redirect loops" do
    VCR.turned_off do
      stub_request(:post, "https://z-library.sk/eapi/user/login")
        .to_return(status: 307, headers: { "Location" => "https://z-library.sk/eapi/user/login" })

      error = assert_raises ZLibraryClient::AuthenticationError do
        ZLibraryClient.send(:login)
      end

      assert_match(/redirect loop/, error.message)
      assert_requested(:post, "https://z-library.sk/eapi/user/login", times: 1)
    end
  end

  test "login does not follow a location header on an authentication failure" do
    VCR.turned_off do
      stub_request(:post, "https://z-library.sk/eapi/user/login")
        .to_return(status: 401, headers: { "Location" => "https://z-library.sk/eapi/user/login/again" })
      followed = stub_request(:post, "https://z-library.sk/eapi/user/login/again")

      error = assert_raises ZLibraryClient::AuthenticationError do
        ZLibraryClient.send(:login)
      end

      assert_match(/HTTP 401/, error.message)
      assert_not_requested followed
    end
  end

  test "login probes each domain and uses the first one that returns eAPI json" do
    SettingsService.set(:zlibrary_url, "https://z-library.sk\nhttps://z-lib.gd")

    VCR.turned_off do
      stub_request(:get, "https://z-library.sk/eapi/info/domains")
        .to_return(status: 503, body: "unavailable")
      stub_request(:get, "https://z-lib.gd/eapi/info/domains")
        .to_return(status: 200, body: { success: 1, domains: [] }.to_json, headers: json_headers)
      stub_zlibrary_login_success
      stub_zlibrary_login_success("z-lib.gd")

      auth = ZLibraryClient.send(:login)

      assert_equal "z-lib.gd", auth[:domain]
      assert_not_requested(:post, "https://z-library.sk/eapi/user/login")
      assert_requested(:get, "https://z-library.sk/eapi/info/domains")
      assert_requested(:get, "https://z-lib.gd/eapi/info/domains")
    end
  end

  test "login caches a healthy domain instead of probing on every attempt" do
    SettingsService.set(:zlibrary_url, "https://z-library.sk\nhttps://z-lib.gd")

    VCR.turned_off do
      stub_request(:get, "https://z-library.sk/eapi/info/domains")
        .to_return(status: 503, body: "unavailable")
      stub_request(:get, "https://z-lib.gd/eapi/info/domains")
        .to_return(status: 200, body: { success: 1 }.to_json, headers: json_headers)
      stub_zlibrary_login_success
      stub_zlibrary_login_success("z-lib.gd")

      ZLibraryClient.send(:login)
      ZLibraryClient.instance_variable_set(:@auth_cache, nil)
      auth = ZLibraryClient.send(:login)

      assert_equal "z-lib.gd", auth[:domain]
      assert_requested(:get, "https://z-lib.gd/eapi/info/domains", times: 1)
      assert_requested(:get, "https://z-library.sk/eapi/info/domains", times: 1)
      assert_requested(:post, "https://z-lib.gd/eapi/user/login", times: 2)
    end
  end

  test "login treats a DiamWall page as a blocked domain and tries the next one" do
    SettingsService.set(:zlibrary_url, "https://z-library.sk\nhttps://z-lib.gd")

    VCR.turned_off do
      stub_request(:get, "https://z-library.sk/eapi/info/domains")
        .to_return(status: 200, body: diamwall_html, headers: { "Content-Type" => "text/html" })
      stub_request(:get, "https://z-lib.gd/eapi/info/domains")
        .to_return(status: 200, body: { success: 1 }.to_json, headers: json_headers)
      walled_login = stub_zlibrary_login_success
      stub_zlibrary_login_success("z-lib.gd")

      auth = ZLibraryClient.send(:login)

      assert_equal "z-lib.gd", auth[:domain]
      assert_not_requested walled_login
    end
  end

  test "login does not post credentials to a DiamWall redirect target" do
    SettingsService.set(:zlibrary_url, "https://z-library.sk\nhttps://z-lib.gd")

    VCR.turned_off do
      stub_request(:get, "https://z-library.sk/eapi/info/domains")
        .to_return(status: 200, body: { success: 1 }.to_json, headers: json_headers)
      stub_request(:get, "https://z-lib.gd/eapi/info/domains")
        .to_return(status: 200, body: { success: 1 }.to_json, headers: json_headers)
      stub_request(:post, "https://z-library.sk/eapi/user/login")
        .to_return(
          status: 307,
          body: diamwall_html,
          headers: {
            "Content-Type" => "text/html",
            "Location" => "https://z-library.sk/diamwall/challenge"
          }
        )
      challenge = stub_request(:post, "https://z-library.sk/diamwall/challenge")
      stub_zlibrary_login_success("z-lib.gd")

      auth = ZLibraryClient.send(:login)

      assert_equal "z-lib.gd", auth[:domain]
      assert_not_requested challenge
    end
  end

  test "login explains when every configured domain is bot-walled" do
    SettingsService.set(:zlibrary_url, "https://z-library.sk\nhttps://1lib.sk")

    VCR.turned_off do
      %w[z-library.sk 1lib.sk].each do |domain|
        stub_request(:get, "https://#{domain}/eapi/info/domains")
          .to_return(status: 200, body: diamwall_html, headers: { "Content-Type" => "text/html" })
        stub_request(:post, "https://#{domain}/eapi/user/login")
          .to_return(status: 200, body: diamwall_html, headers: { "Content-Type" => "text/html" })
      end

      error = assert_raises ZLibraryClient::AuthenticationError do
        ZLibraryClient.send(:login)
      end

      assert_match(/bot-walled/i, error.message)
      assert_match(/another domain/i, error.message)
      assert_not_requested(:post, "https://z-library.sk/eapi/user/login")
      assert_not_requested(:post, "https://1lib.sk/eapi/user/login")
      assert_not_requested(:get, %r{/eapi/user/profile\z})
    end
  end

  test "default z-library domains list the eAPI mirrors first" do
    hosts = SettingsService::DEFAULT_ZLIBRARY_URLS.split(/\s+/).map { |url| URI.parse(url).host }

    assert_equal %w[z-lib.gd z-lib.gl z-library.ec zlib.bz article.sk articles.sk], hosts.first(6)
  end

  test "login follows a redirect onto a known eAPI domain" do
    VCR.turned_off do
      stub_request(:get, "https://z-library.sk/eapi/info/domains")
        .to_return(status: 200, body: { success: 1 }.to_json, headers: json_headers)
      stub_request(:post, "https://z-library.sk/eapi/user/login")
        .with(body: "email=reader%40example.com&password=secret")
        .to_return(status: 307, headers: { "Location" => "https://z-lib.gd/eapi/user/login" })
      stub_request(:post, "https://z-lib.gd/eapi/user/login")
        .with(body: "email=reader%40example.com&password=secret")
        .to_return(status: 200, body: zlibrary_login_success_body, headers: json_headers)

      auth = ZLibraryClient.send(:login)

      assert_equal "z-lib.gd", auth[:domain]
      assert_equal "https://z-lib.gd", auth[:base_url]
    end
  end

  test "saved remix credentials authenticate without posting the password" do
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:zlibrary_remix_userid, "12345")
    SettingsService.set(:zlibrary_remix_userkey, "saved-key")

    VCR.turned_off do
      stub_request(:get, "https://z-library.sk/eapi/info/domains")
        .to_return(status: 200, body: { success: 1 }.to_json, headers: json_headers)
      login_post = stub_request(:post, "https://z-library.sk/eapi/user/login")
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=saved-key" })
        .to_return(
          status: 200,
          body: { success: 1, books: [] }.to_json,
          headers: json_headers
        )

      assert ZLibraryClient.configured?

      auth = ZLibraryClient.send(:login)
      ZLibraryClient.search("Test Book")

      assert_equal "12345", auth[:remix_userid]
      assert_equal "saved-key", auth[:remix_userkey]
      assert_equal "z-library.sk", auth[:domain]
      assert_not_requested login_post
    end
  end

  test "saved session uses an authenticated profile when the domain probe is bot-walled" do
    SettingsService.set(:zlibrary_url, "https://z-lib.sk")
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:zlibrary_remix_userid, "12345")
    SettingsService.set(:zlibrary_remix_userkey, "saved-key")

    VCR.turned_off do
      stub_request(:get, "https://z-lib.sk/eapi/info/domains")
        .to_return(status: 517, body: access_denied_html, headers: { "Content-Type" => "text/html" })
      profile = stub_request(:get, "https://z-lib.sk/eapi/user/profile")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=saved-key" })
        .to_return(
          status: 200,
          body: { success: 1, user: { id: 12345 } }.to_json,
          headers: json_headers
        )
      search = stub_request(:post, "https://z-lib.sk/eapi/book/search")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=saved-key" })
        .to_return(status: 200, body: { success: 1, books: [] }.to_json, headers: json_headers)
      login_post = stub_request(:post, "https://z-lib.sk/eapi/user/login")
      wall = stub_request(:any, %r{/diamwall/})

      assert_empty ZLibraryClient.search("Test Book")
      assert ZLibraryClient.test_connection!
      ZLibraryClient.instance_variable_set(:@auth_cache, nil)
      assert_empty ZLibraryClient.search("Another Book")

      assert_requested(:get, "https://z-lib.sk/eapi/info/domains", times: 1) do |request|
        request.headers["Cookie"].nil?
      end
      assert_requested profile, times: 2
      assert_requested search, times: 3
      assert_not_requested login_post
      assert_not_requested wall
    end
  end

  test "saved session still reports a bot wall when the authenticated profile is walled" do
    SettingsService.set(:zlibrary_url, "https://z-lib.sk")
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:zlibrary_remix_userid, "12345")
    SettingsService.set(:zlibrary_remix_userkey, "saved-key")

    VCR.turned_off do
      stub_request(:get, "https://z-lib.sk/eapi/info/domains")
        .to_return(status: 517, body: access_denied_html, headers: { "Content-Type" => "text/html" })
      profile = stub_request(:get, "https://z-lib.sk/eapi/user/profile")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=saved-key" })
        .to_return(
          status: 307,
          body: access_denied_html,
          headers: {
            "Content-Type" => "text/html",
            "Location" => "https://z-lib.sk/diamwall/challenge"
          }
        )
      challenge = stub_request(:any, "https://z-lib.sk/diamwall/challenge")
      login_post = stub_request(:post, "https://z-lib.sk/eapi/user/login")

      error = assert_raises(ZLibraryClient::AuthenticationError) { ZLibraryClient.search("Test Book") }

      assert_match(/bot-walled/i, error.message)
      assert_match(/z-lib\.sk/, error.message)
      assert_requested profile, times: 1
      assert_not_requested challenge
      assert_not_requested login_post
    end
  end

  test "saved session tries the next domain when the authenticated profile fails" do
    SettingsService.set(:zlibrary_url, "https://z-lib.sk\nhttps://z-lib.gd")
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:zlibrary_remix_userid, "12345")
    SettingsService.set(:zlibrary_remix_userkey, "saved-key")

    VCR.turned_off do
      %w[z-lib.sk z-lib.gd].each do |domain|
        stub_request(:get, "https://#{domain}/eapi/info/domains")
          .to_return(status: 517, body: access_denied_html, headers: { "Content-Type" => "text/html" })
      end
      stub_request(:get, "https://z-lib.sk/eapi/user/profile")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=saved-key" })
        .to_return(status: 500, body: "unavailable")
      stub_request(:get, "https://z-lib.gd/eapi/user/profile")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=saved-key" })
        .to_return(
          status: 200,
          body: { success: 1, user: { id: 12345 } }.to_json,
          headers: json_headers
        )
      walled_search = stub_request(:post, "https://z-lib.sk/eapi/book/search")
      search = stub_request(:post, "https://z-lib.gd/eapi/book/search")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=saved-key" })
        .to_return(status: 200, body: { success: 1, books: [] }.to_json, headers: json_headers)

      assert_empty ZLibraryClient.search("Test Book")

      assert_requested search, times: 1
      assert_not_requested walled_search
      assert_not_requested :post, "https://z-lib.sk/eapi/user/login"
      assert_not_requested :post, "https://z-lib.gd/eapi/user/login"
    end
  end

  test "saved session accepts a domain whose unauthenticated probe returns HTTP 517" do
    SettingsService.set(:zlibrary_url, "https://z-lib.sk")
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:zlibrary_remix_userid, "12345")
    SettingsService.set(:zlibrary_remix_userkey, "saved-key")

    VCR.turned_off do
      stub_request(:get, "https://z-lib.sk/eapi/info/domains")
        .to_return(status: 517, body: "Access Denied", headers: { "Content-Type" => "text/html" })
      profile = stub_request(:get, "https://z-lib.sk/eapi/user/profile")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=saved-key" })
        .to_return(
          status: 200,
          body: { success: 1, user: { id: "12345" } }.to_json,
          headers: json_headers
        )
      stub_request(:post, "https://z-lib.sk/eapi/book/search")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=saved-key" })
        .to_return(status: 200, body: { success: 1, books: [] }.to_json, headers: json_headers)

      assert_empty ZLibraryClient.search("Test Book")

      assert_requested profile, times: 1
      assert_not_requested :post, "https://z-lib.sk/eapi/user/login"
    end
  end

  test "saved session reports a bot wall when the profile probe returns HTTP 517" do
    SettingsService.set(:zlibrary_url, "https://z-lib.sk")
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:zlibrary_remix_userid, "12345")
    SettingsService.set(:zlibrary_remix_userkey, "saved-key")

    VCR.turned_off do
      stub_request(:get, "https://z-lib.sk/eapi/info/domains")
        .to_return(status: 517, body: access_denied_html, headers: { "Content-Type" => "text/html" })
      stub_request(:get, "https://z-lib.sk/eapi/user/profile")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=saved-key" })
        .to_return(status: 517, body: "Access Denied", headers: { "Content-Type" => "text/html" })

      error = assert_raises(ZLibraryClient::AuthenticationError) { ZLibraryClient.test_connection! }

      assert_match(/bot-walled/i, error.message)
      assert_no_match(/HTTP 517/, error.message)
      assert_not_requested :post, "https://z-lib.sk/eapi/user/login"
    end
  end

  test "connection test validates saved sessions against the authenticated profile" do
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:zlibrary_remix_userid, "12345")
    SettingsService.set(:zlibrary_remix_userkey, "dummy-saved-key")

    VCR.turned_off do
      profile = stub_request(:get, "https://z-library.sk/eapi/user/profile")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=dummy-saved-key" })

      [
        [ 401, {} ],
        [ 200, { success: 0, error: "Rejected dummy-saved-key" } ],
        [ 200, { success: 1, user: { id: "0" } } ],
        [ 200, { success: 1 } ]
      ].each do |status, body|
        profile.to_return(status: status, body: body.to_json, headers: json_headers)

        error = assert_raises(ZLibraryClient::AuthenticationError) { ZLibraryClient.test_connection! }
        assert_not_includes error.message, "dummy-saved-key"
      end

      profile.to_return(status: 200, body: { success: 1, user: { id: 12345 } }.to_json, headers: json_headers)
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .to_return(status: 200, body: { success: 1, books: [] }.to_json, headers: json_headers)

      assert ZLibraryClient.test_connection!
      assert_requested profile, times: 5
      assert_not_requested :post, "https://z-library.sk/eapi/user/login"
    end
  end

  test "login tries configured urls until one succeeds" do
    SettingsService.set(:zlibrary_url, "https://offline.example\nhttps://z-library.sk")

    VCR.turned_off do
      stub_request(:post, "https://offline.example/eapi/user/login")
        .to_raise(Faraday::SSLError.new("certificate verify failed"))
      stub_zlibrary_login_success

      auth = ZLibraryClient.send(:login)

      assert_equal "z-library.sk", auth[:domain]
      assert_requested(:post, "https://offline.example/eapi/user/login")
      assert_requested(:post, "https://z-library.sk/eapi/user/login")
    end
  end

  test "search stops login mirror rotation when its continuation is cancelled" do
    SettingsService.set(:zlibrary_url, "https://offline.example\nhttps://z-library.sk")
    continuation_checks = 0
    after_attempt = lambda do
      continuation_checks += 1
      false
    end

    VCR.turned_off do
      stub_request(:post, "https://offline.example/eapi/user/login")
        .to_return(status: 503, body: "unavailable")
      second_mirror = stub_request(:post, "https://z-library.sk/eapi/user/login")

      assert_raises ZLibraryClient::SearchCancelled do
        ZLibraryClient.search("Test Book", after_attempt: after_attempt)
      end

      assert_equal 1, continuation_checks
      assert_requested :get, "https://offline.example/eapi/info/domains"
      assert_not_requested :post, "https://offline.example/eapi/user/login"
      assert_not_requested second_mirror
    end
  end

  test "search uses the domain that accepted login" do
    SettingsService.set(:zlibrary_url, "https://offline.example, https://z-library.sk")

    VCR.turned_off do
      stub_request(:post, "https://offline.example/eapi/user/login")
        .to_return(status: 503, body: "unavailable")
      stub_zlibrary_login_success
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .to_return(
          status: 200,
          body: { success: 1, books: [] }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      ZLibraryClient.search("Test Book")

      assert_requested(:post, "https://z-library.sk/eapi/book/search")
      assert_not_requested(:post, "https://offline.example/eapi/book/search")
    end
  end

  test "search retries configured urls when cached domain fails" do
    SettingsService.set(:zlibrary_url, "https://z-library.sk\nhttps://z-library.bz")

    VCR.turned_off do
      stub_request(:post, "https://z-library.sk/eapi/user/login")
        .with(body: "email=reader%40example.com&password=secret")
        .to_return(
          status: 200,
          body: { success: 1, user: { id: "12345", remix_userkey: "abc123" } }.to_json,
          headers: { "Content-Type" => "application/json" }
        ).then
        .to_return(status: 503, body: "unavailable")
      stub_zlibrary_login_success("z-library.bz")
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .to_return(status: 503, body: "unavailable")
      stub_request(:post, "https://z-library.bz/eapi/book/search")
        .to_return(
          status: 200,
          body: { success: 1, books: [] }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      assert_equal "z-library.sk", ZLibraryClient.send(:login)[:domain]
      ZLibraryClient.search("Test Book")

      assert_requested(:post, "https://z-library.sk/eapi/book/search")
      assert_requested(:post, "https://z-library.bz/eapi/book/search")
    end
  end

  test "search retries alternate eAPI domain before HTML fallback" do
    SettingsService.set(:zlibrary_url, "https://z-library.sk\nhttps://z-library.bz")

    VCR.turned_off do
      stub_zlibrary_login_success
      stub_zlibrary_login_success("z-library.bz")

      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .to_return(
          status: 400,
          body: { success: 0, error: "Some errors occured." }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      bz_search = stub_request(:post, "https://z-library.bz/eapi/book/search")
        .to_return(
          status: 200,
          body: {
            success: 1,
            books: [
              {
                id: 123,
                hash: "feedbeef",
                name: "Recovered via API",
                author: "Author",
                extension: "epub"
              }
            ]
          }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      results = ZLibraryClient.search("Test Book")

      assert_equal "123", results.first.id
      assert_equal "Recovered via API", results.first.title
      assert_requested(bz_search)
      assert_not_requested(:get, %r{https://z-library\.sk/s/})
    end
  end

  test "search retries alternate eAPI domain when a text/html 200 carries a JSON challenge" do
    SettingsService.set(:zlibrary_url, "https://z-library.sk\nhttps://z-library.bz")

    VCR.turned_off do
      stub_zlibrary_login_success
      stub_zlibrary_login_success("z-library.bz")
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .to_return(
          status: 200,
          body: { error: "Checking your browser" }.to_json,
          headers: { "Content-Type" => "text/html; charset=UTF-8" }
        )
      bz_search = stub_request(:post, "https://z-library.bz/eapi/book/search")
        .to_return(
          status: 200,
          body: {
            success: 1,
            books: [ { id: 123, hash: "feedbeef", name: "Recovered via API", extension: "epub" } ]
          }.to_json,
          headers: json_headers
        )

      assert_equal [ "123" ], ZLibraryClient.search("Test Book").map(&:id)
      assert_requested bz_search
    end
  end

  test "search cancellation after alternate login prevents its search request" do
    SettingsService.set(:zlibrary_url, "https://z-library.sk\nhttps://z-library.bz")
    continuation_checks = 0
    after_attempt = -> { (continuation_checks += 1) < 5 }

    VCR.turned_off do
      stub_zlibrary_login_success
      stub_zlibrary_login_success("z-library.bz")
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .to_return(
          status: 400,
          body: { success: 0, error: "Some errors occured." }.to_json,
          headers: { "Content-Type" => "application/json" }
        )
      alternate_search = stub_request(:post, "https://z-library.bz/eapi/book/search")

      assert_raises ZLibraryClient::SearchCancelled do
        ZLibraryClient.search("Test Book", after_attempt: after_attempt)
      end

      assert_equal 5, continuation_checks
      assert_requested :post, "https://z-library.bz/eapi/user/login"
      assert_not_requested alternate_search
    end
  end

  test "search raises AuthenticationError when login fails" do
    VCR.turned_off do
      stub_zlibrary_login_failure

      assert_raises ZLibraryClient::AuthenticationError do
        ZLibraryClient.search("Test")
      end
    end
  end

  test "search passes language filter through request body" do
    VCR.turned_off do
      stub_zlibrary_login_success
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .with { |request| request.body.include?("languages%5B%5D=english") }
        .to_return(
          status: 200,
          body: { success: 1, books: [] }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      ZLibraryClient.search("Test", language: "english")

      assert_requested(:post, "https://z-library.sk/eapi/book/search")
    end
  end

  test "search falls back to HTML results when eAPI returns 400" do
    VCR.turned_off do
      stub_zlibrary_login_success
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .to_return(
          status: 400,
          body: { success: 0, error: "Some errors occured." }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      html_stub = stub_request(:get, "https://z-library.sk/s/Test%20Book?extensions%5B%5D=EPUB&extensions%5B%5D=PDF&languages%5B%5D=english")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=abc123" })
        .to_return(
          status: 200,
          body: zlibrary_search_html,
          headers: { "Content-Type" => "text/html" }
        )

      results = ZLibraryClient.search("Test Book", language: "english")

      assert_equal 1, results.size
      assert_equal "999", results.first.id
      assert_equal "deadbeef", results.first.hash
      assert_equal "Test Book", results.first.title
      assert_equal "Author One, Author Two", results.first.author
      assert_equal 2024, results.first.year
      assert_equal "epub", results.first.file_type
      assert_equal 1_572_864, results.first.file_size
      assert_equal "en", results.first.language
      assert_requested(html_stub)
    end
  end

  test "search returns eAPI books after login when the mirror denies a request without the android source" do
    VCR.turned_off do
      stub_zlibrary_login_success
      stub_request(:post, "https://z-library.sk/eapi/book/search").to_return do |request|
        cookie = request.headers["Cookie"].to_s
        accepted = request.headers["Source"] == "android" &&
          cookie == "remix_userid=12345; remix_userkey=abc123"
        if accepted
          {
            status: 200,
            body: {
              success: 1,
              books: [ { id: 999, hash: "deadbeef", name: "Test Book", extension: "epub" } ]
            }.to_json,
            headers: json_headers
          }
        else
          {
            status: 400,
            body: { success: 0, error: "Access denied" }.to_json,
            headers: json_headers
          }
        end
      end
      html_search = stub_request(:get, %r{\Ahttps://z-library\.sk/s/})
        .to_return(status: 517, body: access_denied_html, headers: { "Content-Type" => "text/html" })

      results = ZLibraryClient.search("test")

      assert_equal "999", results.first.id
      assert_equal "Test Book", results.first.title
      assert_not_requested html_search
    end
  end

  test "search reports an eAPI rejection when book search returns Access denied" do
    VCR.turned_off do
      stub_zlibrary_login_success
      search = stub_request(:post, "https://z-library.sk/eapi/book/search")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=abc123" })
        .to_return(
          status: 400,
          body: { success: 0, error: "Access denied" }.to_json,
          headers: json_headers
        )
      html_search = stub_request(:get, %r{\Ahttps://z-library\.sk/s/})
        .to_return(status: 517, body: access_denied_html, headers: { "Content-Type" => "text/html" })

      error = assert_raises(ZLibraryClient::Error) { ZLibraryClient.search("test") }

      refute_kind_of ZLibraryClient::SearchBotWallError, error
      assert_match(/eAPI rejected the search \(z-library\.sk\)/, error.message)
      assert_requested search
      assert_not_requested html_search
    end
  end

  test "search tries a healthy mirror after the primary and first alternate reject it" do
    configure_saved_zlibrary_session("https://z-library.ec\nhttps://z-lib.gd\nhttps://z-library.bz")

    VCR.turned_off do
      denied = { success: 0, error: "Access denied" }.to_json
      %w[z-library.ec z-lib.gd].each do |host|
        stub_request(:post, "https://#{host}/eapi/book/search")
          .to_return(status: 400, body: denied, headers: json_headers)
      end
      recovered = stub_request(:post, "https://z-library.bz/eapi/book/search")
        .with(headers: { "Cookie" => saved_zlibrary_cookie })
        .to_return(status: 200, body: { success: 1, books: [ { id: 5, hash: "abc", name: "Middlemarch" } ] }.to_json,
          headers: json_headers)
      html = stub_request(:get, %r{\Ahttps://(?:z-library\.ec|z-lib\.gd)/s/})

      assert_equal [ "5" ], ZLibraryClient.search("Middlemarch").map(&:id)
      assert_requested recovered
      assert_not_requested html
    end
  end

  test "search names the mirror that rejected a redirected request" do
    VCR.turned_off do
      stub_zlibrary_login_success
      target = "https://z-library.bz/eapi/book/search"
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .to_return(status: 307, headers: { "Location" => target })
      stub_request(:post, target)
        .to_return(status: 400, body: { success: 0, error: "Access denied" }.to_json, headers: json_headers)
      html = stub_request(:get, %r{\Ahttps://z-library\.sk/s/})
        .to_return(status: 517, body: access_denied_html, headers: { "Content-Type" => "text/html" })

      error = assert_raises(ZLibraryClient::ConnectionError) { ZLibraryClient.search("Middlemarch") }
      assert_equal "Z-Library eAPI rejected the search (z-library.bz)", error.message
      assert_not_requested html
    end
  end

  test "search refreshes a cached password session after eAPI rejects its old key" do
    VCR.turned_off do
      login = stub_zlibrary_login_success
      search_url = "https://z-library.sk/eapi/book/search"
      old_search = stub_request(:post, search_url)
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=abc123" })
        .to_return(status: 200, body: { success: 1, books: [] }.to_json, headers: json_headers).then
        .to_return(status: 400, body: { success: 0, error: "Access denied" }.to_json, headers: json_headers)
      assert_empty ZLibraryClient.search("Middlemarch")
      assert_requested login

      refresh = stub_request(:post, "https://z-library.sk/eapi/user/login")
        .to_return(status: 200, body: { success: 1, user: { id: "12345", remix_userkey: "new-key" } }.to_json,
          headers: json_headers)
      recovered = stub_request(:post, search_url)
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=new-key" })
        .to_return(status: 200, body: { success: 1, books: [ { id: 5, hash: "abc", name: "Middlemarch" } ] }.to_json,
          headers: json_headers)

      assert_equal [ "5" ], ZLibraryClient.search("Middlemarch").map(&:id)
      assert_requested old_search, times: 2
      assert_requested refresh, times: 2
      assert_requested recovered
    end
  end

  test "search does not log in again after a refreshed session is also rejected" do
    VCR.turned_off do
      login = stub_zlibrary_login_success
      search_url = "https://z-library.sk/eapi/book/search"
      denial = { status: 400, body: { success: 0, error: "Access denied" }.to_json, headers: json_headers }
      stub_request(:post, search_url)
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=abc123" })
        .to_return(status: 200, body: { success: 1, books: [] }.to_json, headers: json_headers).then
        .to_return(denial)
      assert_empty ZLibraryClient.search("Middlemarch")

      stub_request(:post, "https://z-library.sk/eapi/user/login")
        .to_return(status: 200, body: { success: 1, user: { id: "12345", remix_userkey: "new-key" } }.to_json,
          headers: json_headers)
      rejected = stub_request(:post, search_url)
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=new-key" })
        .to_return(denial)

      2.times do
        assert_raises(ZLibraryClient::SearchRejectedError) { ZLibraryClient.search("Middlemarch") }
      end

      assert_requested login, times: 2
      assert_requested rejected, times: 2
    end
  end

  test "search falls back to HTML results when eAPI returns HTML" do
    VCR.turned_off do
      stub_zlibrary_login_success
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .to_return(
          status: 200,
          body: "<!doctype html><html><body>Unavailable</body></html>",
          headers: { "Content-Type" => "text/html" }
        )

      html_stub = stub_request(:get, "https://z-library.sk/s/Test%20Book?extensions%5B%5D=EPUB&extensions%5B%5D=PDF")
        .to_return(
          status: 200,
          body: zlibrary_search_html,
          headers: { "Content-Type" => "text/html" }
        )

      assert_equal "999", ZLibraryClient.search("Test Book").first.id
      assert_requested(html_stub)
    end
  end

  test "search uses a JSON eAPI payload labeled text/html" do
    VCR.turned_off do
      stub_zlibrary_login_success
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .to_return(
          status: 200,
          body: {
            success: 1,
            books: [ { id: 111, hash: "cafebabe", name: "JSON Book", extension: "epub" } ]
          }.to_json,
          headers: { "Content-Type" => "text/html; charset=UTF-8" }
        )
      html_search = stub_request(:get, %r{\Ahttps://z-library\.sk/s/})
        .to_return(status: 200, body: zlibrary_search_html, headers: { "Content-Type" => "text/html" })

      results = ZLibraryClient.search("Test Book")

      assert_equal [ "111" ], results.map(&:id)
      assert_not_requested html_search
    end
  end

  [
    [ "a null book", [ nil ] ],
    [ "a book without a hash", [ { id: 5 } ] ],
    [ "no books", [] ],
    [ "a book with malformed metadata", [ { id: 123, hash: "feedbeef", year: false } ] ],
    [ "a book with an object id", [ { id: { value: 123 }, hash: "feedbeef" } ] ],
    [ "a book with a path in its hash", [ { id: 123, hash: "../beef" } ] ],
    [ "a book whose file lookup would be refused as a bot wall", [ { id: 123, hash: "feed-diamwall" } ] ],
    [ "a book whose key cannot form a URL", [ { id: 123, hash: "feed beef" } ] ],
    [ "a book whose id contains a colon", [ { id: "123:edition", hash: "feedbeef" } ] ]
  ].each do |label, books|
    test "search falls back to HTML results when a text/html eAPI payload has #{label}" do
      VCR.turned_off do
        stub_zlibrary_login_success
        stub_request(:post, "https://z-library.sk/eapi/book/search")
          .to_return(
            status: 200,
            body: { success: 1, books: books }.to_json,
            headers: { "Content-Type" => "text/html; charset=UTF-8" }
          )
        html_search = stub_request(:get, %r{\Ahttps://z-library\.sk/s/})
          .to_return(status: 200, body: zlibrary_search_html, headers: { "Content-Type" => "text/html" })

        assert_equal [ "999" ], ZLibraryClient.search("Test Book").map(&:id)
        assert_requested html_search
      end
    end
  end

  test "search falls back to HTML results when a text/html eAPI book has an undecodable id" do
    VCR.turned_off do
      stub_zlibrary_login_success
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .to_return(
          status: 200,
          body: '{"success":1,"books":[{"id":"\\udc00","hash":"badbeef"}]}',
          headers: { "Content-Type" => "text/html; charset=UTF-8" }
        )
      html_search = stub_request(:get, %r{\Ahttps://z-library\.sk/s/})
        .to_return(status: 200, body: zlibrary_search_html, headers: { "Content-Type" => "text/html" })

      assert_equal [ "999" ], ZLibraryClient.search("Test Book").map(&:id)
      assert_requested html_search
    end
  end

  test "search keeps the usable books from a partial text/html eAPI payload" do
    VCR.turned_off do
      stub_zlibrary_login_success
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .to_return(
          status: 200,
          body: <<~JSON.squish,
            {"success":1,"books":[
              {"id":"\\udc00","hash":"badbeef"},
              {"id":123,"hash":"feed-beef","name":"Found Book","extension":"epub"},
              {"id":456,"name":"No Hash"},
              null,
              {"id":789,"hash":"cafebabe","filesize":false},
              {"id":{"value":321},"hash":"deadbeef"},
              {"id":654,"hash":"beadfeed","name":"\\udc00"},
              {"id":987,"hash":"abcdef","filesize":"18446744073709551615"}
            ]}
          JSON
          headers: { "Content-Type" => "text/html; charset=UTF-8" }
        )
      html_search = stub_request(:get, %r{\Ahttps://z-library\.sk/s/})

      assert_equal [ [ "123", "feed-beef" ] ], ZLibraryClient.search("Test Book").map { |result| [ result.id, result.hash ] }
      assert_not_requested html_search
    end
  end

  test "search keeps text/html eAPI books whose keys form a requestable file URL" do
    VCR.turned_off do
      stub_zlibrary_login_success
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .to_return(
          status: 200,
          body: {
            success: 1,
            books: %w[_feed -feed .feed ~feed feed-diamwall ..].map.with_index(1) { |hash, id| { id: id, hash: hash } }
          }.to_json,
          headers: { "Content-Type" => "text/html; charset=UTF-8" }
        )
      html_search = stub_request(:get, %r{\Ahttps://z-library\.sk/s/})

      assert_equal %w[_feed -feed .feed ~feed], ZLibraryClient.search("Test Book").map(&:hash)
      assert_not_requested html_search
    end
  end

  test "search reads whole-number metadata sent as floats in a text/html eAPI payload" do
    VCR.turned_off do
      stub_zlibrary_login_success
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .to_return(
          status: 200,
          body: '{"success":1,"books":[{"id":123,"hash":"feedbeef","filesize":4.096e3,"year":2024.0}]}',
          headers: { "Content-Type" => "text/html; charset=UTF-8" }
        )

      result = ZLibraryClient.search("Test Book").sole

      assert_equal [ "123", 4096, 2024 ], [ result.id, result.file_size, result.year ]
    end
  end

  test "search keeps the HTML fallback when a redirect returns through another mirror" do
    SettingsService.set(:zlibrary_url, "https://z-library.sk\nhttps://z-library.bz")

    VCR.turned_off do
      stub_zlibrary_login_success
      stub_zlibrary_login_success("z-library.bz")
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .to_return(status: 307, headers: { "Location" => "https://z-library.bz/eapi/book/search" })
      stub_request(:post, "https://z-library.bz/eapi/book/search")
        .to_return(status: 307, headers: { "Location" => "https://z-library.sk/eapi/book/search/" })
      stub_request(:post, "https://z-library.sk/eapi/book/search/")
        .to_return(
          status: 200,
          body: { success: 1, books: [ { id: 123, hash: "feedbeef" } ] }.to_json,
          headers: { "Content-Type" => "text/html; charset=UTF-8" }
        )
      html_search = stub_request(:get, %r{\Ahttps://z-library\.(?:sk|bz)/s/})
        .to_return(status: 200, body: zlibrary_search_html, headers: { "Content-Type" => "text/html" })

      assert_equal [ "999" ], ZLibraryClient.search("Test Book").map(&:id)
      assert_requested html_search
    end
  end

  test "search keeps the HTML fallback after a redirect to a host with a terminal dot" do
    VCR.turned_off do
      stub_zlibrary_login_success
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .to_return(status: 307, headers: { "Location" => "https://z-library.sk./eapi/book/search/" })
      stub_request(:post, "https://z-library.sk./eapi/book/search/")
        .to_return(
          status: 200,
          body: { success: 1, books: [ { id: 123, hash: "feedbeef" } ] }.to_json,
          headers: { "Content-Type" => "text/html; charset=UTF-8" }
        )
      html_search = stub_request(:get, %r{\Ahttps://z-library\.sk/s/})
        .to_return(status: 200, body: zlibrary_search_html, headers: { "Content-Type" => "text/html" })

      assert_equal [ "999" ], ZLibraryClient.search("Test Book").map(&:id)
      assert_requested html_search
    end
  end

  [ "https://z-library.sk/eapi/book/search/", "https://Z-LIBRARY.SK:443/eapi/book/search/" ].each do |location|
    test "search uses a text/html eAPI payload after a same-origin redirect to #{location}" do
      VCR.turned_off do
        stub_zlibrary_login_success
        stub_request(:post, "https://z-library.sk/eapi/book/search")
          .to_return(status: 307, headers: { "Location" => location })
        stub_request(:post, "https://z-library.sk/eapi/book/search/")
          .to_return(
            status: 200,
            body: { success: 1, books: [ { id: 123, hash: "feedbeef", name: "Just a Moment" } ] }.to_json,
            headers: { "Content-Type" => "text/html; charset=UTF-8" }
          )
        html_search = stub_request(:get, %r{\Ahttps://z-library\.sk/s/})

        assert_equal [ "123" ], ZLibraryClient.search("Test Book").map(&:id)
        assert_not_requested html_search
      end
    end
  end

  [ "application/xhtml+xml", "text/plain", "text/html-snapshot" ].each do |content_type|
    test "search keeps the existing fallback for an eAPI payload labeled #{content_type}" do
      VCR.turned_off do
        stub_zlibrary_login_success
        stub_request(:post, "https://z-library.sk/eapi/book/search")
          .to_return(
            status: 200,
            body: { success: 1, books: [ { id: 123, hash: "feedbeef", name: "Just a Moment" } ] }.to_json,
            headers: { "Content-Type" => content_type }
          )
        html_search = stub_request(:get, %r{\Ahttps://z-library\.sk/s/})
          .to_return(status: 200, body: zlibrary_search_html, headers: { "Content-Type" => "text/html" })

        assert_equal [ "999" ], ZLibraryClient.search("Test Book").map(&:id)
        assert_requested html_search
      end
    end
  end

  test "search falls back to HTML results when eAPI returns generic error payload" do
    VCR.turned_off do
      stub_zlibrary_login_success
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .to_return(
          status: 200,
          body: { success: 0, error: "Some errors occured. Error identificator: ." }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      stub_request(:get, "https://z-library.sk/s/Test%20Book?extensions%5B%5D=EPUB&extensions%5B%5D=PDF")
        .to_return(
          status: 200,
          body: zlibrary_search_html,
          headers: { "Content-Type" => "text/html" }
        )

      assert_equal "999", ZLibraryClient.search("Test Book").first.id
    end
  end

  test "get_download_url validates returned URL scheme" do
    VCR.turned_off do
      stub_zlibrary_login_success
      stub_request(:get, "https://z-library.sk/eapi/book/999/deadbeef/file")
        .to_return(
          status: 200,
          body: {
            success: 1,
            file: { downloadLink: "file:///tmp/book.epub" }
          }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      assert_raises ZLibraryClient::Error do
        ZLibraryClient.get_download_url(id: "999", hash: "deadbeef")
      end
    end
  end

  test "get_download_url falls back to HTML book page when eAPI returns 400" do
    VCR.turned_off do
      stub_zlibrary_login_success
      stub_request(:get, "https://z-library.sk/eapi/book/999/deadbeef/file")
        .to_return(
          status: 400,
          body: { success: 0, error: "Some errors occured." }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      html_stub = stub_request(:get, "https://z-library.sk/book/999/deadbeef")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=abc123" })
        .to_return(
          status: 200,
          body: '<html><a class="btn btn-default addDownloadedBook" href="/dl/999/deadbeef/book.epub">Download</a></html>',
          headers: { "Content-Type" => "text/html" }
        )

      assert_equal "https://z-library.sk/dl/999/deadbeef/book.epub", ZLibraryClient.get_download_url(id: "999", hash: "deadbeef")
      assert_requested(html_stub)
    end
  end

  test "get_download_url falls back to HTML book page when eAPI returns HTML" do
    VCR.turned_off do
      stub_zlibrary_login_success
      stub_request(:get, "https://z-library.sk/eapi/book/999/deadbeef/file")
        .to_return(
          status: 200,
          body: "<html><body>Unavailable</body></html>",
          headers: { "Content-Type" => "text/html" }
        )

      html_stub = stub_request(:get, "https://z-library.sk/book/999/deadbeef")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=abc123" })
        .to_return(
          status: 200,
          body: '<html><a class="btn btn-default addDownloadedBook" href="/dl/999/deadbeef/book.epub">Download</a></html>',
          headers: { "Content-Type" => "text/html" }
        )

      assert_equal "https://z-library.sk/dl/999/deadbeef/book.epub", ZLibraryClient.get_download_url(id: "999", hash: "deadbeef")
      assert_requested(html_stub)
    end
  end

  test "get_download_url falls back to HTML book page when a text/html file response is malformed JSON" do
    VCR.turned_off do
      stub_zlibrary_login_success
      stub_request(:get, "https://z-library.sk/eapi/book/999/deadbeef/file")
        .to_return(
          status: 200,
          body: '{"success":1,"file":',
          headers: { "Content-Type" => "text/html; charset=UTF-8" }
        )
      html_stub = stub_request(:get, "https://z-library.sk/book/999/deadbeef")
        .to_return(
          status: 200,
          body: '<html><a class="btn btn-default addDownloadedBook" href="/dl/999/deadbeef/book.epub">Download</a></html>',
          headers: { "Content-Type" => "text/html" }
        )

      assert_equal "https://z-library.sk/dl/999/deadbeef/book.epub", ZLibraryClient.get_download_url(id: "999", hash: "deadbeef")
      assert_requested(html_stub)
    end
  end

  test "get_download_url uses a JSON file payload labeled text/html" do
    VCR.turned_off do
      stub_zlibrary_login_success
      stub_request(:get, "https://z-library.sk/eapi/book/999/deadbeef/file")
        .to_return(
          status: 200,
          body: {
            success: 1,
            file: { downloadLink: "https://z-library.sk/dl/999/deadbeef/book.epub" }
          }.to_json,
          headers: { "Content-Type" => "text/html; charset=UTF-8" }
        )
      book_page = stub_request(:get, "https://z-library.sk/book/999/deadbeef")
        .to_return(
          status: 200,
          body: '<html><a class="btn btn-default addDownloadedBook" href="/dl/999/deadbeef/from-html.epub">Download</a></html>',
          headers: { "Content-Type" => "text/html" }
        )

      assert_equal(
        "https://z-library.sk/dl/999/deadbeef/book.epub",
        ZLibraryClient.get_download_url(id: "999", hash: "deadbeef")
      )
      assert_not_requested book_page
    end
  end

  test "get_download_url uses a JSON file payload labeled text/html when it contains a challenge phrase" do
    VCR.turned_off do
      stub_zlibrary_login_success
      stub_request(:get, "https://z-library.sk/eapi/book/999/deadbeef/file")
        .to_return(
          status: 200,
          body: {
            success: 1,
            file: {
              description: "Just a Moment",
              downloadLink: "https://z-library.sk/dl/999/deadbeef/book.epub"
            }
          }.to_json,
          headers: { "Content-Type" => "text/html; charset=UTF-8" }
        )
      book_page = stub_request(:get, "https://z-library.sk/book/999/deadbeef")
        .to_return(
          status: 200,
          body: '<html><a class="btn btn-default addDownloadedBook" href="/dl/999/deadbeef/from-html.epub">Download</a></html>',
          headers: { "Content-Type" => "text/html" }
        )

      assert_equal(
        "https://z-library.sk/dl/999/deadbeef/book.epub",
        ZLibraryClient.get_download_url(id: "999", hash: "deadbeef")
      )
      assert_not_requested book_page
    end
  end

  test "get_download_url tries the alternate file endpoint when a text/html 403 carries a JSON challenge" do
    SettingsService.set(:zlibrary_url, "https://z-library.sk\nhttps://z-library.bz")
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:zlibrary_remix_userid, "12345")
    SettingsService.set(:zlibrary_remix_userkey, "saved-key")

    VCR.turned_off do
      stub_request(:get, "https://z-library.sk/eapi/book/999/deadbeef/file")
        .to_return(
          status: 403,
          body: { error: "Checking your browser" }.to_json,
          headers: { "Content-Type" => "text/html; charset=UTF-8" }
        )
      recovered = stub_request(:get, "https://z-library.bz/eapi/book/999/deadbeef/file")
        .to_return(
          status: 200,
          body: {
            success: 1,
            file: { downloadLink: "https://download.z-library.bz/books/test-book.epub" }
          }.to_json,
          headers: json_headers
        )

      assert_equal(
        "https://download.z-library.bz/books/test-book.epub",
        ZLibraryClient.get_download_url(id: "999", hash: "deadbeef")
      )
      assert_requested recovered
    end
  end

  test "get_download_url reads an alternate book page when its text/html file payload has no link" do
    SettingsService.set(:zlibrary_url, "https://z-library.sk\nhttps://z-library.bz")

    VCR.turned_off do
      stub_zlibrary_login_success
      stub_zlibrary_login_success("z-library.bz")
      ZLibraryClient.send(:login)

      stub_request(:get, "https://z-library.sk/eapi/book/999/deadbeef/file")
        .to_return { |request| { status: 307, headers: { "Location" => request.uri.to_s } } }
      stub_request(:get, "https://z-library.sk/book/999/deadbeef")
        .to_return { |request| { status: 307, headers: { "Location" => request.uri.to_s } } }
      stub_request(:get, "https://z-library.bz/eapi/book/999/deadbeef/file")
        .to_return(
          status: 200,
          body: { success: 1, file: {} }.to_json,
          headers: { "Content-Type" => "text/html; charset=UTF-8" }
        )
      recovered = stub_request(:get, "https://z-library.bz/book/999/deadbeef")
        .to_return(
          status: 200,
          body: '<html><a class="btn btn-default addDownloadedBook" href="/dl/999/deadbeef/book.epub">Download</a></html>',
          headers: { "Content-Type" => "text/html" }
        )

      assert_equal(
        "https://z-library.bz/dl/999/deadbeef/book.epub",
        ZLibraryClient.get_download_url(id: "999", hash: "deadbeef")
      )
      assert_requested recovered
    end
  end

  test "get_download_url uses a text/html file payload after a same-origin trailing-slash redirect" do
    VCR.turned_off do
      stub_zlibrary_login_success
      stub_request(:get, "https://z-library.sk/eapi/book/999/deadbeef/file")
        .to_return(status: 307, headers: { "Location" => "https://Z-LIBRARY.SK:443/eapi/book/999/deadbeef/file/" })
      stub_request(:get, "https://z-library.sk/eapi/book/999/deadbeef/file/")
        .to_return(
          status: 200,
          body: {
            success: 1,
            file: {
              description: "Just a Moment",
              downloadLink: "https://z-library.sk/dl/999/deadbeef/book.epub"
            }
          }.to_json,
          headers: { "Content-Type" => "text/html; charset=UTF-8" }
        )
      book_page = stub_request(:get, "https://z-library.sk/book/999/deadbeef")

      assert_equal "https://z-library.sk/dl/999/deadbeef/book.epub", ZLibraryClient.get_download_url(id: "999", hash: "deadbeef")
      assert_not_requested book_page
    end
  end

  test "get_download_url reads the book page when a text/html file payload has no link" do
    VCR.turned_off do
      stub_zlibrary_login_success
      stub_request(:get, "https://z-library.sk/eapi/book/999/deadbeef/file")
        .to_return(
          status: 200,
          body: { success: 1, file: {} }.to_json,
          headers: { "Content-Type" => "text/html; charset=UTF-8" }
        )
      book_page = stub_request(:get, "https://z-library.sk/book/999/deadbeef")
        .to_return(
          status: 200,
          body: '<html><a class="btn btn-default addDownloadedBook" href="/dl/999/deadbeef/book.epub">Download</a></html>',
          headers: { "Content-Type" => "text/html" }
        )

      assert_equal "https://z-library.sk/dl/999/deadbeef/book.epub", ZLibraryClient.get_download_url(id: "999", hash: "deadbeef")
      assert_requested book_page
    end
  end

  test "get_download_url reads the book page when a text/html file payload has a relative link" do
    VCR.turned_off do
      stub_zlibrary_login_success
      stub_request(:get, "https://z-library.sk/eapi/book/999/deadbeef/file")
        .to_return(
          status: 200,
          body: { success: 1, file: { downloadLink: "/dl/999/deadbeef/book.epub" } }.to_json,
          headers: { "Content-Type" => "text/html; charset=UTF-8" }
        )
      book_page = stub_request(:get, "https://z-library.sk/book/999/deadbeef")
        .to_return(
          status: 200,
          body: '<html><a class="btn btn-default addDownloadedBook" href="/dl/999/deadbeef/book.epub">Download</a></html>',
          headers: { "Content-Type" => "text/html" }
        )

      assert_equal "https://z-library.sk/dl/999/deadbeef/book.epub", ZLibraryClient.get_download_url(id: "999", hash: "deadbeef")
      assert_requested book_page
    end
  end

  test "get_download_url reads an alternate book page when its text/html file payload is an eAPI error" do
    SettingsService.set(:zlibrary_url, "https://z-library.sk\nhttps://z-library.bz")

    VCR.turned_off do
      stub_zlibrary_login_success
      stub_zlibrary_login_success("z-library.bz")
      ZLibraryClient.send(:login)

      stub_request(:get, "https://z-library.sk/eapi/book/999/deadbeef/file")
        .to_return { |request| { status: 307, headers: { "Location" => request.uri.to_s } } }
      stub_request(:get, "https://z-library.sk/book/999/deadbeef")
        .to_return { |request| { status: 307, headers: { "Location" => request.uri.to_s } } }
      stub_request(:get, "https://z-library.bz/eapi/book/999/deadbeef/file")
        .to_return(
          status: 200,
          body: { success: 0, error: "File lookup unavailable" }.to_json,
          headers: { "Content-Type" => "text/html; charset=UTF-8" }
        )
      recovered = stub_request(:get, "https://z-library.bz/book/999/deadbeef")
        .to_return(
          status: 200,
          body: '<html><a class="btn btn-default addDownloadedBook" href="/dl/999/deadbeef/book.epub">Download</a></html>',
          headers: { "Content-Type" => "text/html" }
        )

      assert_equal(
        "https://z-library.bz/dl/999/deadbeef/book.epub",
        ZLibraryClient.get_download_url(id: "999", hash: "deadbeef")
      )
      assert_requested recovered
    end
  end

  test "get_download_url uses a parsed JSON file payload whose unused field cannot be re-encoded" do
    VCR.turned_off do
      stub_zlibrary_login_success
      stub_request(:get, "https://z-library.sk/eapi/book/999/deadbeef/file")
        .to_return(
          status: 200,
          body: '{"success":1,"file":{"description":"\\udc00","downloadLink":"https://z-library.sk/dl/999/deadbeef/book.epub"}}',
          headers: { "Content-Type" => "application/json; charset=UTF-8" }
        )

      assert_equal(
        "https://z-library.sk/dl/999/deadbeef/book.epub",
        ZLibraryClient.get_download_url(id: "999", hash: "deadbeef")
      )
    end
  end

  test "get_download_url accepts an HTML book page whose title contains a challenge phrase" do
    VCR.turned_off do
      stub_zlibrary_login_success
      stub_request(:get, "https://z-library.sk/eapi/book/999/deadbeef/file")
        .to_return(
          status: 400,
          body: { success: 0, error: "Some errors occured." }.to_json,
          headers: json_headers
        )

      html = <<~HTML
        <html>
          <head><title>Just a Moment</title></head>
          <body>
            <h1>Just a Moment</h1>
            <p>attention required</p>
            <a class="btn btn-default addDownloadedBook" href="/dl/999/deadbeef/book.epub">Download</a>
          </body>
        </html>
      HTML
      html_stub = stub_request(:get, "https://z-library.sk/book/999/deadbeef")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=abc123" })
        .to_return(status: 200, body: html, headers: { "Content-Type" => "text/html" })

      assert_equal(
        "https://z-library.sk/dl/999/deadbeef/book.epub",
        ZLibraryClient.get_download_url(id: "999", hash: "deadbeef")
      )
      assert_requested html_stub
    end
  end

  test "get_download_url retries alternate eAPI domain before HTML fallback" do
    SettingsService.set(:zlibrary_url, "https://z-library.sk\nhttps://z-library.bz")

    VCR.turned_off do
      stub_zlibrary_login_success
      stub_zlibrary_login_success("z-library.bz")

      stub_request(:get, "https://z-library.sk/eapi/book/999/deadbeef/file")
        .to_return(
          status: 400,
          body: { success: 0, error: "Some errors occured." }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      bz_lookup = stub_request(:get, "https://z-library.bz/eapi/book/999/deadbeef/file")
        .to_return(
          status: 200,
          body: {
            success: 1,
            file: { downloadLink: "https://download.z-library.bz/books/test-book.epub" }
          }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      assert_equal "https://download.z-library.bz/books/test-book.epub", ZLibraryClient.get_download_url(id: "999", hash: "deadbeef")
      assert_requested(bz_lookup)
      assert_not_requested(:get, "https://z-library.sk/book/999/deadbeef")
    end
  end

  test "get_download_url allows hosts outside configured family" do
    VCR.turned_off do
      stub_zlibrary_login_success
      stub_request(:get, "https://z-library.sk/eapi/book/999/deadbeef/file")
        .to_return(
          status: 200,
          body: {
            success: 1,
            file: { downloadLink: "https://evil.example/book.epub" }
          }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      assert_equal "https://evil.example/book.epub", ZLibraryClient.get_download_url(id: "999", hash: "deadbeef")
    end
  end

  test "get_download_url replays a saved session after a same-url 307 sets a cookie" do
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:zlibrary_remix_userid, "12345")
    SettingsService.set(:zlibrary_remix_userkey, "saved-key")

    VCR.turned_off do
      file_url = "https://z-library.sk/eapi/book/999/deadbeef/file"
      stub_request(:get, file_url)
        .to_return(
          status: 307,
          body: diamwall_html,
          headers: {
            "Content-Type" => "text/html",
            "Location" => file_url,
            "Set-Cookie" => "__diamwall=token; Path=/"
          }
        ).then
        .to_return(
          status: 200,
          body: {
            success: 1,
            file: { downloadLink: "https://z-library.sk/dl/999/deadbeef/book.epub" }
          }.to_json,
          headers: json_headers
        )

      assert_equal(
        "https://z-library.sk/dl/999/deadbeef/book.epub",
        ZLibraryClient.get_download_url(id: "999", hash: "deadbeef")
      )
      assert_requested(:get, file_url, times: 1) do |request|
        request.headers["Cookie"] == "remix_userid=12345; remix_userkey=saved-key"
      end
      assert_requested(:get, file_url, times: 1) do |request|
        request.headers["Cookie"] == "__diamwall=token; remix_userid=12345; remix_userkey=saved-key"
      end
      assert_not_requested :get, "https://z-library.sk/book/999/deadbeef"
    end
  end

  test "get_download_url tries an alternate domain when the file endpoint stays bot-walled" do
    SettingsService.set(:zlibrary_url, "https://z-library.sk\nhttps://z-library.bz")
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:zlibrary_remix_userid, "12345")
    SettingsService.set(:zlibrary_remix_userkey, "saved-key")

    VCR.turned_off do
      stub_request(:get, "https://z-library.sk/eapi/book/999/deadbeef/file")
        .to_return { |request| { status: 307, headers: { "Location" => request.uri.to_s } } }
      recovered = stub_request(:get, "https://z-library.bz/eapi/book/999/deadbeef/file")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=saved-key" })
        .to_return(
          status: 200,
          body: {
            success: 1,
            file: { downloadLink: "https://download.z-library.bz/books/test-book.epub" }
          }.to_json,
          headers: json_headers
        )

      assert_equal(
        "https://download.z-library.bz/books/test-book.epub",
        ZLibraryClient.get_download_url(id: "999", hash: "deadbeef")
      )
      assert_requested recovered
      assert_not_requested :get, "https://z-library.sk/book/999/deadbeef"
    end
  end

  test "get_download_url falls back to the HTML book page when the file endpoint stays bot-walled" do
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:zlibrary_remix_userid, "12345")
    SettingsService.set(:zlibrary_remix_userkey, "saved-key")

    VCR.turned_off do
      stub_request(:get, "https://z-library.sk/eapi/book/999/deadbeef/file")
        .to_return { |request| { status: 307, headers: { "Location" => request.uri.to_s } } }
      book_url = "https://z-library.sk/book/999/deadbeef"
      stub_request(:get, book_url)
        .to_return(
          status: 307,
          headers: { "Location" => book_url, "Set-Cookie" => "dw=1; Path=/" }
        ).then
        .to_return(
          status: 200,
          body: '<html><a class="btn btn-default addDownloadedBook" href="/dl/999/deadbeef/book.epub">Download</a></html>',
          headers: { "Content-Type" => "text/html" }
        )

      assert_equal(
        "https://z-library.sk/dl/999/deadbeef/book.epub",
        ZLibraryClient.get_download_url(id: "999", hash: "deadbeef")
      )
      assert_requested(:get, book_url, times: 1) do |request|
        request.headers["Cookie"] == "dw=1; remix_userid=12345; remix_userkey=saved-key"
      end
    end
  end

  test "get_download_url uses the book page when a same-url file redirect rotates cookies" do
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:zlibrary_remix_userid, "12345")
    SettingsService.set(:zlibrary_remix_userkey, "saved-key")

    VCR.turned_off do
      file_url = "https://z-library.sk/eapi/book/999/deadbeef/file"
      nonce = 0
      stub_request(:get, file_url).to_return do
        nonce += 1
        {
          status: 307,
          body: "",
          headers: {
            "Location" => file_url,
            "Set-Cookie" => "__diamwall=nonce-#{nonce}; Path=/"
          }
        }
      end
      book = stub_request(:get, "https://z-library.sk/book/999/deadbeef")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=saved-key" })
        .to_return(
          status: 200,
          body: '<html><a class="btn btn-default addDownloadedBook" href="/dl/999/deadbeef/book.epub">Download</a></html>',
          headers: { "Content-Type" => "text/html" }
        )

      assert_equal(
        "https://z-library.sk/dl/999/deadbeef/book.epub",
        ZLibraryClient.get_download_url(id: "999", hash: "deadbeef")
      )
      assert_requested :get, file_url, times: ZLibraryClient::MAX_LOGIN_REDIRECTS + 1
      assert_requested book
    end
  end

  test "get_download_url does not follow an untrusted file redirect or treat it as a book-page wall" do
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:zlibrary_remix_userid, "12345")
    SettingsService.set(:zlibrary_remix_userkey, "saved-key")

    VCR.turned_off do
      stub_request(:get, "https://z-library.sk/eapi/book/999/deadbeef/file")
        .to_return(status: 307, headers: { "Location" => "https://evil.example/eapi/book/999/deadbeef/file" })
      evil = stub_request(:any, %r{\Ahttps://evil\.example/})
      book = stub_request(:get, "https://z-library.sk/book/999/deadbeef")

      error = assert_raises(ZLibraryClient::ConnectionError) do
        ZLibraryClient.get_download_url(id: "999", hash: "deadbeef")
      end

      assert_match(/untrusted redirect/, error.message)
      refute_kind_of ZLibraryClient::SearchBotWallError, error
      assert_not_requested evil
      assert_not_requested book
    end
  end

  test "get_download_url does not treat a long distinct file redirect chain as a bot wall" do
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:zlibrary_remix_userid, "12345")
    SettingsService.set(:zlibrary_remix_userkey, "saved-key")

    VCR.turned_off do
      (0..ZLibraryClient::MAX_LOGIN_REDIRECTS).each do |index|
        path = index.zero? ? "/eapi/book/999/deadbeef/file" : "/eapi/book/999/deadbeef/file/#{index}"
        stub_request(:get, "https://z-library.sk#{path}")
          .to_return(
            status: 307,
            headers: { "Location" => "https://z-library.sk/eapi/book/999/deadbeef/file/#{index + 1}" }
          )
      end
      beyond_cap = stub_request(:get, "https://z-library.sk/eapi/book/999/deadbeef/file/#{ZLibraryClient::MAX_LOGIN_REDIRECTS + 1}")
      book = stub_request(:get, "https://z-library.sk/book/999/deadbeef")

      error = assert_raises(ZLibraryClient::ConnectionError) do
        ZLibraryClient.get_download_url(id: "999", hash: "deadbeef")
      end

      assert_match(/too many redirects/, error.message)
      refute_kind_of ZLibraryClient::SearchBotWallError, error
      assert_not_requested beyond_cap
      assert_not_requested book
    end
  end

  test "get_download_url tries an alternate book page when both file endpoints stay bot-walled" do
    SettingsService.set(:zlibrary_url, "https://z-library.sk\nhttps://z-library.bz")

    VCR.turned_off do
      stub_zlibrary_login_success
      stub_zlibrary_login_success("z-library.bz")
      ZLibraryClient.send(:login)

      stub_request(:get, %r{\Ahttps://z-library\.(?:sk|bz)/eapi/book/999/deadbeef/file\z})
        .to_return { |request| { status: 307, headers: { "Location" => request.uri.to_s } } }
      walled_book = stub_request(:get, "https://z-library.sk/book/999/deadbeef")
        .to_return { |request| { status: 307, headers: { "Location" => request.uri.to_s } } }
      recovered = stub_request(:get, "https://z-library.bz/book/999/deadbeef")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=abc123" })
        .to_return(
          status: 200,
          body: '<html><a class="btn btn-default addDownloadedBook" href="/dl/999/deadbeef/book.epub">Download</a></html>',
          headers: { "Content-Type" => "text/html" }
        )

      assert_equal(
        "https://z-library.bz/dl/999/deadbeef/book.epub",
        ZLibraryClient.get_download_url(id: "999", hash: "deadbeef")
      )
      assert_requested recovered
      assert_not_requested walled_book
      assert_requested :get, "https://z-library.sk/eapi/book/999/deadbeef/file"
      assert_requested :get, "https://z-library.bz/eapi/book/999/deadbeef/file"
      assert_requested :post, "https://z-library.sk/eapi/user/login", times: 1
    end
  end

  test "get_download_url reads an alternate book page when the first file exchange is rejected" do
    SettingsService.set(:zlibrary_url, "https://z-library.sk\nhttps://z-library.bz")

    VCR.turned_off do
      stub_zlibrary_login_success
      stub_zlibrary_login_success("z-library.bz")
      ZLibraryClient.send(:login)

      file_url = "https://z-library.sk/eapi/book/999/deadbeef/file"
      stub_request(:get, file_url)
        .to_return(
          status: 307,
          headers: {
            "Location" => file_url,
            "Set-Cookie" => "dw=1; Path=/"
          }
        ).then
        .to_return(
          status: 400,
          body: { success: 0, error: "Some errors occured." }.to_json,
          headers: json_headers
        )
      stub_request(:get, "https://z-library.bz/eapi/book/999/deadbeef/file")
        .to_return { |request| { status: 307, headers: { "Location" => request.uri.to_s } } }
      stub_request(:get, "https://z-library.sk/book/999/deadbeef")
        .to_return { |request| { status: 307, headers: { "Location" => request.uri.to_s } } }
      recovered = stub_request(:get, "https://z-library.bz/book/999/deadbeef")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=abc123" })
        .to_return(
          status: 200,
          body: '<html><a class="btn btn-default addDownloadedBook" href="/dl/999/deadbeef/book.epub">Download</a></html>',
          headers: { "Content-Type" => "text/html" }
        )

      assert_equal(
        "https://z-library.bz/dl/999/deadbeef/book.epub",
        ZLibraryClient.get_download_url(id: "999", hash: "deadbeef")
      )
      assert_requested recovered
    end
  end

  test "get_download_url checkpoints file lookup, alternate mirrors, and HTML fallback" do
    SettingsService.set(:zlibrary_url, "https://z-library.sk\nhttps://z-library.bz")
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:zlibrary_remix_userid, "12345")
    SettingsService.set(:zlibrary_remix_userkey, "saved-key")
    continuation_checks = 0
    after_attempt = lambda do
      continuation_checks += 1
      true
    end

    VCR.turned_off do
      stub_request(:get, %r{\Ahttps://z-library\.(?:sk|bz)/eapi/book/999/deadbeef/file\z})
        .to_return { |request| { status: 307, headers: { "Location" => request.uri.to_s } } }
      stub_request(:get, "https://z-library.bz/book/999/deadbeef")
        .to_return { |request| { status: 307, headers: { "Location" => request.uri.to_s } } }
      stub_request(:get, "https://z-library.sk/book/999/deadbeef")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=saved-key" })
        .to_return(
          status: 200,
          body: '<html><a class="btn btn-default addDownloadedBook" href="/dl/999/deadbeef/book.epub">Download</a></html>',
          headers: { "Content-Type" => "text/html" }
        )

      assert_equal(
        "https://z-library.sk/dl/999/deadbeef/book.epub",
        ZLibraryClient.get_download_url(id: "999", hash: "deadbeef", after_attempt: after_attempt)
      )
    end

    # Domain probe, file wall, alternate probe, alternate file wall, alternate book wall, primary book page.
    assert_equal 6, continuation_checks
  end

  test "get_download_url does not refresh auth when every download mirror is bot-walled" do
    SettingsService.set(:zlibrary_url, "https://z-library.sk\nhttps://z-library.bz")

    VCR.turned_off do
      stub_zlibrary_login_success
      stub_zlibrary_login_success("z-library.bz")
      ZLibraryClient.send(:login)

      stub_request(:get, %r{\Ahttps://z-library\.(?:sk|bz)/eapi/book/999/deadbeef/file\z})
        .to_return { |request| { status: 307, headers: { "Location" => request.uri.to_s } } }
      stub_request(:get, %r{\Ahttps://z-library\.(?:sk|bz)/book/999/deadbeef\z})
        .to_return { |request| { status: 307, headers: { "Location" => request.uri.to_s } } }

      error = assert_raises(ZLibraryClient::ConnectionError) do
        ZLibraryClient.get_download_url(id: "999", hash: "deadbeef")
      end

      assert_kind_of ZLibraryClient::SearchBotWallError, error
      assert_match(/download lookup is bot-walled/i, error.message)
      assert_match(/z-library\.sk/, error.message)
      assert_requested :post, "https://z-library.sk/eapi/user/login", times: 1
      assert_requested :post, "https://z-library.bz/eapi/user/login", times: 1
      assert_requested :get, "https://z-library.sk/eapi/book/999/deadbeef/file", times: 1
      assert_requested :get, "https://z-library.bz/eapi/book/999/deadbeef/file", times: 1
      assert_requested :get, "https://z-library.sk/book/999/deadbeef", times: 1
      assert_requested :get, "https://z-library.bz/book/999/deadbeef", times: 1
    end
  end

  test "get_download_url does not follow a diamwall file redirect" do
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:zlibrary_remix_userid, "12345")
    SettingsService.set(:zlibrary_remix_userkey, "saved-key")

    VCR.turned_off do
      stub_request(:get, "https://z-library.sk/eapi/book/999/deadbeef/file")
        .to_return(
          status: 307,
          body: diamwall_html,
          headers: {
            "Content-Type" => "text/html",
            "Location" => "https://z-library.sk/diamwall/challenge"
          }
        )
      challenge = stub_request(:any, "https://z-library.sk/diamwall/challenge")
      html_stub = stub_request(:get, "https://z-library.sk/book/999/deadbeef")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=saved-key" })
        .to_return(
          status: 200,
          body: '<html><a class="btn btn-default addDownloadedBook" href="/dl/999/deadbeef/book.epub">Download</a></html>',
          headers: { "Content-Type" => "text/html" }
        )

      assert_equal(
        "https://z-library.sk/dl/999/deadbeef/book.epub",
        ZLibraryClient.get_download_url(id: "999", hash: "deadbeef")
      )
      assert_requested html_stub
      assert_not_requested challenge
    end
  end

  test "login cache is invalidated when credentials change" do
    VCR.turned_off do
      stub_zlibrary_login_success

      first_auth = ZLibraryClient.send(:login)
      SettingsService.set(:zlibrary_password, "new-secret")
      stub_request(:post, "https://z-library.sk/eapi/user/login")
        .with(body: "email=reader%40example.com&password=new-secret")
        .to_return(
          status: 200,
          body: { success: 1, user: { id: "54321", remix_userkey: "updated-key" } }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      second_auth = ZLibraryClient.send(:login)

      refute_equal first_auth, second_auth
      assert_equal "54321", second_auth[:remix_userid]
    end
  end

  test "configured? requires a valid url" do
    SettingsService.set(:zlibrary_url, "")
    assert_not ZLibraryClient.configured?
  end

  test "test_connection returns the url error for an invalid url" do
    SettingsService.set(:zlibrary_url, "not-a-url")
    result = ZLibraryClient.test_connection
    assert_instance_of RemoteResult::Failed, result
    assert_match(/http or https/, result.error.message)
  end

  test "test_connection returns the url error when url includes a path" do
    SettingsService.set(:zlibrary_url, "https://z-library.sk/login")
    result = ZLibraryClient.test_connection
    assert_instance_of RemoteResult::Failed, result
    assert_match(/path/, result.error.message)
  end

  test "test_connection returns the url error when any configured url is invalid" do
    SettingsService.set(:zlibrary_url, "https://z-library.sk\nnot-a-url")

    result = ZLibraryClient.test_connection
    assert_instance_of RemoteResult::Failed, result
    assert_kind_of ZLibraryClient::Error, result.error
    assert result.error.message.present?
  end

  test "test_connection returns the upstream login error" do
    VCR.turned_off do
      stub_request(:post, "https://z-library.sk/eapi/user/login")
        .with(body: "email=reader%40example.com&password=secret")
        .to_return(
          status: 200,
          body: { success: 0, error: "Invalid credentials" }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      result = ZLibraryClient.test_connection
      assert_instance_of RemoteResult::Failed, result
      assert_match(/Invalid credentials/, result.error.message)
    end
  end

  test "test_connection! raises the specific error returned by Z-Library" do
    VCR.turned_off do
      stub_request(:post, "https://z-library.sk/eapi/user/login")
        .with(body: "email=reader%40example.com&password=secret")
        .to_return(
          status: 200,
          body: { success: 0, error: "Invalid credentials" }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      error = assert_raises ZLibraryClient::AuthenticationError do
        ZLibraryClient.test_connection!
      end

      assert_match /Invalid credentials/, error.message
    end
  end

  test "login raises AuthenticationError with specific message when Z-Library returns error" do
    VCR.turned_off do
      stub_request(:post, "https://z-library.sk/eapi/user/login")
        .with(body: "email=reader%40example.com&password=secret")
        .to_return(
          status: 200,
          body: { success: 0, error: "Invalid email or password" }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      error = assert_raises ZLibraryClient::AuthenticationError do
        ZLibraryClient.send(:login)
      end

      assert_match /Invalid email or password/, error.message
    end
  end

  test "login raises AuthenticationError when Z-Library returns incomplete user data" do
    VCR.turned_off do
      stub_request(:post, "https://z-library.sk/eapi/user/login")
        .with(body: "email=reader%40example.com&password=secret")
        .to_return(
          status: 200,
          body: { success: 1, user: { id: "12345" } }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      error = assert_raises ZLibraryClient::AuthenticationError do
        ZLibraryClient.send(:login)
      end

      assert_match /incomplete|missing.*remix_userkey/i, error.message
    end
  end

  test "test_connection! reports a non-object login response without crashing" do
    VCR.turned_off do
      stub_request(:post, "https://z-library.sk/eapi/user/login")
        .to_return(
          status: 200,
          body: [ "unexpected" ].to_json,
          headers: { "Content-Type" => "application/json" }
        )

      error = assert_raises ZLibraryClient::AuthenticationError do
        ZLibraryClient.test_connection!
      end

      assert_match /invalid response/, error.message
    end
  end

  test "search reports a bot wall when a saved-session search redirects to itself" do
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:zlibrary_remix_userid, "12345")
    SettingsService.set(:zlibrary_remix_userkey, "saved-key")

    VCR.turned_off do
      stub_request(:get, "https://z-library.sk/eapi/user/profile")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=saved-key" })
        .to_return(
          status: 200,
          body: { success: 1, user: { id: 12345 } }.to_json,
          headers: json_headers
        )
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .to_return(status: 307, headers: { "Location" => "https://z-library.sk/eapi/book/search" })
      stub_request(:get, %r{\Ahttps://z-library\.sk/s/})
        .to_return { |request| { status: 307, headers: { "Location" => request.uri.to_s } } }

      error = assert_raises(ZLibraryClient::ConnectionError) { ZLibraryClient.search("Middlemarch") }

      assert_match(/search is bot-walled/i, error.message)
      assert_match(/z-library\.sk/, error.message)
      assert_no_match(/status 307/, error.message)
      assert_requested :get, %r{\Ahttps://z-library\.sk/s/Middlemarch}

      connection = assert_raises(ZLibraryClient::ConnectionError) { ZLibraryClient.test_connection! }
      assert_match(/search is bot-walled/i, connection.message)
    end
  end

  test "test_connection! does not repeat an exhausted bot-wall rotation" do
    SettingsService.set(:zlibrary_url, SettingsService::DEFAULT_ZLIBRARY_URLS)
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:zlibrary_remix_userid, "12345")
    SettingsService.set(:zlibrary_remix_userkey, "saved-key")
    domains = SettingsService::DEFAULT_ZLIBRARY_URLS.lines.map(&:strip).reject(&:blank?)

    VCR.turned_off do
      stub_request(:get, %r{\Ahttps://[^/]+/eapi/user/profile\z})
        .to_return(
          status: 200,
          body: { success: 1, user: { id: 12345 } }.to_json,
          headers: json_headers
        )
      stub_request(:post, %r{\Ahttps://[^/]+/eapi/book/search\z})
        .to_return { |request| { status: 307, headers: { "Location" => request.uri.to_s } } }
      stub_request(:get, %r{\Ahttps://[^/]+/s/})
        .to_return { |request| { status: 307, headers: { "Location" => request.uri.to_s } } }

      error = assert_raises(ZLibraryClient::ConnectionError) { ZLibraryClient.test_connection! }

      assert_match(/search is bot-walled/i, error.message)
      assert_requested :post, %r{\Ahttps://[^/]+/eapi/book/search\z}, times: domains.size
      assert_requested :get, %r{\Ahttps://[^/]+/eapi/info/domains\z}, times: domains.size
      assert_requested :get, %r{\Ahttps://[^/]+/s/}, times: domains.size
      assert_requested :get, %r{\Ahttps://[^/]+/eapi/user/profile\z}, times: 1
    end
  end

  test "search replays a saved session after a same-url 307 sets a cookie" do
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:zlibrary_remix_userid, "12345")
    SettingsService.set(:zlibrary_remix_userkey, "saved-key")

    VCR.turned_off do
      search_url = "https://z-library.sk/eapi/book/search"
      stub_request(:post, search_url)
        .to_return(
          status: 307,
          headers: { "Location" => search_url, "Set-Cookie" => "dw=1; Path=/" }
        ).then
        .to_return(
          status: 200,
          body: {
            success: 1,
            books: [ { id: 5, hash: "abc", name: "Middlemarch", extension: "epub" } ]
          }.to_json,
          headers: json_headers
        )
      results = ZLibraryClient.search("Middlemarch")

      assert_equal "5", results.first.id
      assert_equal "Middlemarch", results.first.title
      assert_requested(:post, search_url, times: 1) do |request|
        request.headers["Cookie"] == "remix_userid=12345; remix_userkey=saved-key"
      end
      assert_requested(:post, search_url, times: 1) do |request|
        request.headers["Cookie"] == "dw=1; remix_userid=12345; remix_userkey=saved-key"
      end
    end
  end

  test "search replays a cookie from a same-url challenge page" do
    SettingsService.set(:zlibrary_url, "https://1lib.sk")
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:zlibrary_remix_userid, "12345")
    SettingsService.set(:zlibrary_remix_userkey, "saved-key")

    VCR.turned_off do
      search_url = "https://1lib.sk/eapi/book/search"
      stub_request(:get, "https://1lib.sk/eapi/user/profile")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=saved-key" })
        .to_return(
          status: 200,
          body: { success: 1, user: { id: 12345 } }.to_json,
          headers: json_headers
        )
      stub_request(:get, "https://1lib.sk/eapi/info/domains")
        .to_return(status: 517, body: access_denied_html, headers: { "Content-Type" => "text/html" })
      stub_request(:post, search_url)
        .to_return(
          status: 307,
          body: diamwall_html,
          headers: {
            "Content-Type" => "text/html",
            "Location" => search_url,
            "Set-Cookie" => "__diamwall=token; Path=/"
          }
        ).then
        .to_return(
          status: 200,
          body: {
            success: 1,
            books: [ { id: 5, hash: "abc", name: "Middlemarch", extension: "epub" } ]
          }.to_json,
          headers: json_headers
        )

      results = ZLibraryClient.search("Middlemarch")

      assert_equal "5", results.first.id
      assert_equal "Middlemarch", results.first.title
      assert_requested(:post, search_url, times: 1) do |request|
        request.headers["Cookie"] == "remix_userid=12345; remix_userkey=saved-key"
      end
      assert_requested(:post, search_url, times: 1) do |request|
        request.headers["Cookie"] == "__diamwall=token; remix_userid=12345; remix_userkey=saved-key"
      end
    end
  end

  test "search tries the next domain when a saved-session search redirects to itself" do
    SettingsService.set(:zlibrary_url, "https://z-library.sk\nhttps://z-lib.gd")
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:zlibrary_remix_userid, "12345")
    SettingsService.set(:zlibrary_remix_userkey, "saved-key")

    VCR.turned_off do
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .to_return(status: 307, headers: { "Location" => "https://z-library.sk/eapi/book/search" })
      html = stub_request(:get, %r{\Ahttps://z-library\.sk/s/})
      recovered = stub_request(:post, "https://z-lib.gd/eapi/book/search")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=saved-key" })
        .to_return(
          status: 200,
          body: {
            success: 1,
            books: [ { id: 5, hash: "abc", name: "Middlemarch", extension: "epub" } ]
          }.to_json,
          headers: json_headers
        )

      results = ZLibraryClient.search("Middlemarch")

      assert_equal "5", results.first.id
      assert_requested recovered
      assert_not_requested html
    end
  end

  test "search uses another domain's HTML when the selected domain's HTML search is bot-walled" do
    configure_saved_zlibrary_session("https://z-library.ec\nhttps://z-lib.gd")

    VCR.turned_off do
      stub_request(:post, "https://z-library.ec/eapi/book/search")
        .to_return(status: 400, body: { success: 0, error: "Some errors occured." }.to_json, headers: json_headers)
      stub_request(:post, "https://z-lib.gd/eapi/book/search")
        .with(headers: { "Cookie" => saved_zlibrary_cookie })
        .to_return(status: 400, body: { success: 0, error: "Some errors occured." }.to_json, headers: json_headers)
      walled_html = stub_request(:get, %r{\Ahttps://z-library\.ec/s/})
        .to_return(status: 517, body: access_denied_html, headers: { "Content-Type" => "text/html" })
      recovered = stub_request(:get, "https://z-lib.gd/s/Middlemarch?extensions%5B%5D=EPUB&extensions%5B%5D=PDF")
        .with(headers: { "Cookie" => saved_zlibrary_cookie })
        .to_return(status: 200, body: zlibrary_search_html, headers: { "Content-Type" => "text/html" })
      login_post = stub_request(:post, %r{/eapi/user/login\z})

      results = ZLibraryClient.search("Middlemarch")

      assert_equal "999", results.first.id
      assert_equal "Test Book", results.first.title
      assert_requested recovered
      assert_requested walled_html
      assert_not_requested login_post
    end
  end

  test "search reports a bot wall only after every configured domain is exhausted" do
    configure_saved_zlibrary_session("https://z-library.ec\nhttps://z-lib.gd")

    VCR.turned_off do
      stub_request(:post, %r{\Ahttps://(?:z-library\.ec|z-lib\.gd)/eapi/book/search\z})
        .to_return(status: 400, body: { success: 0, error: "Some errors occured." }.to_json, headers: json_headers)
      stub_request(:get, %r{\Ahttps://(?:z-library\.ec|z-lib\.gd)/s/})
        .to_return(status: 517, body: access_denied_html, headers: { "Content-Type" => "text/html" })
      login_post = stub_request(:post, %r{/eapi/user/login\z})

      error = assert_raises(ZLibraryClient::SearchBotWallError) { ZLibraryClient.search("Middlemarch") }

      assert_match(/search is bot-walled/i, error.message)
      assert_match(/z-library\.ec/, error.message)
      assert_match(/z-lib\.gd/, error.message)
      assert_requested :get, %r{\Ahttps://z-library\.ec/s/}
      assert_requested :get, %r{\Ahttps://z-lib\.gd/s/}
      assert_not_requested login_post
    end
  end

  test "search tries a saved session on a domain whose eAPI probe returns HTTP 400" do
    configure_saved_zlibrary_session("https://z-library.ec\nhttps://z-lib.gd")

    VCR.turned_off do
      stub_request(:get, "https://z-lib.gd/eapi/info/domains")
        .to_return(status: 400, body: { success: 0, error: "Some errors occured." }.to_json, headers: json_headers)
      stub_request(:post, "https://z-library.ec/eapi/book/search")
        .to_return(status: 517, body: access_denied_html, headers: { "Content-Type" => "text/html" })
      walled_html = stub_request(:get, %r{\Ahttps://z-library\.ec/s/})
        .to_return(status: 517, body: access_denied_html, headers: { "Content-Type" => "text/html" })
      recovered = stub_request(:post, "https://z-lib.gd/eapi/book/search")
        .with(headers: { "Cookie" => saved_zlibrary_cookie })
        .to_return(
          status: 200,
          body: {
            success: 1,
            books: [ { id: 5, hash: "abc", name: "Middlemarch", extension: "epub" } ]
          }.to_json,
          headers: json_headers
        )
      login_post = stub_request(:post, %r{/eapi/user/login\z})

      results = ZLibraryClient.search("Middlemarch")

      assert_equal "5", results.first.id
      assert_requested :get, "https://z-lib.gd/eapi/info/domains"
      assert_requested recovered
      assert_not_requested walled_html
      assert_not_requested login_post
    end
  end

  test "search reuses a password session when an alternate domain probe is bot-walled" do
    SettingsService.set(:zlibrary_url, "https://z-library.ec\nhttps://z-lib.gd")

    VCR.turned_off do
      stub_zlibrary_login_success("z-library.ec")
      alternate_login = stub_zlibrary_login_success("z-lib.gd")
      stub_request(:get, "https://z-lib.gd/eapi/info/domains")
        .to_return(status: 200, body: diamwall_html, headers: { "Content-Type" => "text/html" })
      stub_request(:post, "https://z-library.ec/eapi/book/search")
        .to_return(status: 517, body: access_denied_html, headers: { "Content-Type" => "text/html" })
      walled_html = stub_request(:get, %r{\Ahttps://z-library\.ec/s/})
        .to_return(status: 517, body: access_denied_html, headers: { "Content-Type" => "text/html" })
      recovered = stub_request(:post, "https://z-lib.gd/eapi/book/search")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=abc123" })
        .to_return(
          status: 200,
          body: {
            success: 1,
            books: [ { id: 5, hash: "abc", name: "Middlemarch", extension: "epub" } ]
          }.to_json,
          headers: json_headers
        )

      assert_equal "5", ZLibraryClient.search("Middlemarch").first.id
      assert_equal "5", ZLibraryClient.search("Another").first.id

      assert_requested recovered, times: 2
      assert_requested :post, "https://z-library.ec/eapi/user/login", times: 1
      assert_not_requested alternate_login
      assert_not_requested walled_html
    end
  end

  test "search uses HTML on a domain whose eAPI probe returns HTTP 400" do
    configure_saved_zlibrary_session("https://z-library.ec\nhttps://z-lib.gd")

    VCR.turned_off do
      stub_request(:get, "https://z-lib.gd/eapi/info/domains")
        .to_return(status: 400, body: { success: 0, error: "Some errors occured." }.to_json, headers: json_headers)
      stub_request(:post, %r{\Ahttps://(?:z-library\.ec|z-lib\.gd)/eapi/book/search\z})
        .to_return(status: 517, body: access_denied_html, headers: { "Content-Type" => "text/html" })
      stub_request(:get, %r{\Ahttps://z-library\.ec/s/})
        .to_return(status: 517, body: access_denied_html, headers: { "Content-Type" => "text/html" })
      recovered = stub_request(:get, "https://z-lib.gd/s/Middlemarch?extensions%5B%5D=EPUB&extensions%5B%5D=PDF")
        .with(headers: { "Cookie" => saved_zlibrary_cookie })
        .to_return(status: 200, body: zlibrary_search_html, headers: { "Content-Type" => "text/html" })
      login_post = stub_request(:post, %r{/eapi/user/login\z})

      assert_equal "999", ZLibraryClient.search("Middlemarch").first.id
      assert_requested recovered
      assert_not_requested login_post
    end
  end

  test "search does not call a mirror whose domain probe times out" do
    configure_saved_zlibrary_session("https://z-library.ec\nhttps://z-lib.gd")

    VCR.turned_off do
      stub_request(:get, "https://z-lib.gd/eapi/info/domains")
        .to_raise(Faraday::TimeoutError.new("probe timed out"))
      stub_request(:post, "https://z-library.ec/eapi/book/search")
        .to_return { |request| { status: 307, headers: { "Location" => request.uri.to_s } } }
      stub_request(:get, %r{\Ahttps://z-library\.ec/s/})
        .to_return { |request| { status: 307, headers: { "Location" => request.uri.to_s } } }
      alternate_search = stub_request(:post, "https://z-lib.gd/eapi/book/search")

      error = assert_raises(ZLibraryClient::SearchBotWallError) { ZLibraryClient.search("Middlemarch") }

      assert_match(/z-library\.ec/, error.message)
      assert_no_match(/z-lib\.gd/, error.message)
      assert_not_requested alternate_search
    end
  end

  test "search logs a bot wall status, content type, and redacted excerpt" do
    configure_saved_zlibrary_session("https://z-library.ec")
    SettingsService.set(:zlibrary_remix_userkey, "saved-key-secret")

    VCR.turned_off do
      body = "<html><title>DiamWall</title><body>Checking your browser remix_userkey=saved-key-secret</body></html>"
      headers = { "Content-Type" => "text/html; charset=utf-8" }
      stub_request(:post, "https://z-library.ec/eapi/book/search")
        .to_return(status: 517, body: body, headers: headers)
      stub_request(:get, %r{\Ahttps://z-library\.ec/s/})
        .to_return(status: 517, body: body, headers: headers)

      error = nil
      log = capture_zlibrary_logs do
        error = assert_raises(ZLibraryClient::SearchBotWallError) { ZLibraryClient.search("Middlemarch") }
      end

      assert_match(/z-library\.ec/, error.message)
      assert_no_match(/saved-key-secret/, error.message)
      assert_match(/status=517/, log)
      assert_match(%r{text/html}, log)
      assert_match(/Checking your browser/, log)
      assert_match(%r{/eapi/book/search}, log)
      assert_match(/remix_userkey=\[redacted\]/, log)
      assert_no_match(/saved-key-secret/, log)
    end
  end

  test "search uses HTML on an alternate when its eAPI needs fallback and the first mirror is bot-walled" do
    SettingsService.set(:zlibrary_url, "https://z-library.sk\nhttps://z-lib.gd")
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:zlibrary_remix_userid, "12345")
    SettingsService.set(:zlibrary_remix_userkey, "saved-key")

    VCR.turned_off do
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .to_return(status: 307, headers: { "Location" => "https://z-library.sk/eapi/book/search" })
      stub_request(:post, "https://z-lib.gd/eapi/book/search")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=saved-key" })
        .to_return(
          status: 400,
          body: { success: 0, error: "Some errors occured." }.to_json,
          headers: json_headers
        )
      walled_html = stub_request(:get, %r{\Ahttps://z-library\.sk/s/})
        .to_return { |request| { status: 307, headers: { "Location" => request.uri.to_s } } }
      recovered = stub_request(:get, "https://z-lib.gd/s/Middlemarch?extensions%5B%5D=EPUB&extensions%5B%5D=PDF")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=saved-key" })
        .to_return(status: 200, body: zlibrary_search_html, headers: { "Content-Type" => "text/html" })

      results = ZLibraryClient.search("Middlemarch")

      assert_equal "999", results.first.id
      assert_equal "Test Book", results.first.title
      assert_requested recovered
      assert_not_requested walled_html
    end
  end

  test "malformed search redirects remain recoverable connection errors" do
    VCR.turned_off do
      stub_zlibrary_login_success
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .to_return(status: 307, headers: { "Location" => "https://[" })

      assert_raises(ZLibraryClient::ConnectionError) { ZLibraryClient.search("Middlemarch") }
      assert_raises(ZLibraryClient::ConnectionError) { ZLibraryClient.test_connection! }
    end
  end

  test "search tries alternate HTML even when both eAPI endpoints are bot-walled" do
    SettingsService.set(:zlibrary_url, "https://z-library.sk\nhttps://z-lib.gd")
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:zlibrary_remix_userid, "12345")
    SettingsService.set(:zlibrary_remix_userkey, "saved-key")

    VCR.turned_off do
      stub_request(:post, %r{\Ahttps://(?:z-library\.sk|z-lib\.gd)/eapi/book/search\z})
        .to_return { |request| { status: 307, headers: { "Location" => request.uri.to_s } } }
      walled_html = stub_request(:get, %r{\Ahttps://z-library\.sk/s/})
        .to_return { |request| { status: 307, headers: { "Location" => request.uri.to_s } } }
      recovered = stub_request(:get, "https://z-lib.gd/s/Middlemarch?extensions%5B%5D=EPUB&extensions%5B%5D=PDF")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=saved-key" })
        .to_return(status: 200, body: zlibrary_search_html, headers: { "Content-Type" => "text/html" })

      assert_equal "999", ZLibraryClient.search("Middlemarch").first.id
      assert_requested recovered
      assert_not_requested walled_html
    end
  end

  test "search uses current HTML when an alternate HTML search returns a JSON challenge" do
    SettingsService.set(:zlibrary_url, "https://z-library.sk\nhttps://z-lib.gd")
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:zlibrary_remix_userid, "12345")
    SettingsService.set(:zlibrary_remix_userkey, "saved-key")

    VCR.turned_off do
      stub_request(:post, %r{\Ahttps://(?:z-library\.sk|z-lib\.gd)/eapi/book/search\z})
        .to_return { |request| { status: 307, headers: { "Location" => request.uri.to_s } } }
      stub_request(:get, %r{\Ahttps://z-lib\.gd/s/})
        .to_return(
          status: 200,
          body: { error: "Checking your browser" }.to_json,
          headers: { "Content-Type" => "text/html; charset=UTF-8" }
        )
      current = stub_request(:get, "https://z-library.sk/s/Middlemarch?extensions%5B%5D=EPUB&extensions%5B%5D=PDF")
        .to_return(status: 200, body: zlibrary_search_html, headers: { "Content-Type" => "text/html" })

      assert_equal "999", ZLibraryClient.search("Middlemarch").first.id
      assert_requested current
    end
  end

  test "search uses current HTML when an alternate HTML search returns a success-shaped JSON challenge" do
    SettingsService.set(:zlibrary_url, "https://z-library.sk\nhttps://z-lib.gd")
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:zlibrary_remix_userid, "12345")
    SettingsService.set(:zlibrary_remix_userkey, "saved-key")

    VCR.turned_off do
      stub_request(:post, %r{\Ahttps://(?:z-library\.sk|z-lib\.gd)/eapi/book/search\z})
        .to_return { |request| { status: 307, headers: { "Location" => request.uri.to_s } } }
      stub_request(:get, %r{\Ahttps://z-lib\.gd/s/})
        .to_return(
          status: 200,
          body: {
            success: 1,
            books: [ { id: 111, hash: "cafebabe", name: "Challenge" } ],
            message: "Checking your browser"
          }.to_json,
          headers: { "Content-Type" => "text/html; charset=UTF-8" }
        )
      current = stub_request(:get, "https://z-library.sk/s/Middlemarch?extensions%5B%5D=EPUB&extensions%5B%5D=PDF")
        .to_return(status: 200, body: zlibrary_search_html, headers: { "Content-Type" => "text/html" })

      assert_equal "999", ZLibraryClient.search("Middlemarch").first.id
      assert_requested current
    end
  end

  %w[HTTP_500 timeout].each do |failure|
    test "search continues to working current HTML after alternate #{failure}" do
      SettingsService.set(:zlibrary_url, "https://z-library.sk\nhttps://z-lib.gd")
      SettingsService.set(:zlibrary_email, "")
      SettingsService.set(:zlibrary_password, "")
      SettingsService.set(:zlibrary_remix_userid, "12345")
      SettingsService.set(:zlibrary_remix_userkey, "saved-key")

      VCR.turned_off do
        stub_request(:post, %r{\Ahttps://(?:z-library\.sk|z-lib\.gd)/eapi/book/search\z})
          .to_return { |request| { status: 307, headers: { "Location" => request.uri.to_s } } }
        alternate = stub_request(:get, %r{\Ahttps://z-lib\.gd/s/})
        if failure == "timeout"
          alternate.to_raise(Faraday::TimeoutError.new("alternate unavailable"))
        else
          alternate.to_return(status: 500, body: "unavailable")
        end
        current = stub_request(:get, %r{\Ahttps://z-library\.sk/s/})
          .to_return(status: 200, body: zlibrary_search_html, headers: { "Content-Type" => "text/html" })

        assert_equal "999", ZLibraryClient.search("Middlemarch").first.id
        assert_requested alternate
        assert_requested current
      end
    end
  end

  test "search follows a 307 onto another Z-Library domain" do
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:zlibrary_remix_userid, "12345")
    SettingsService.set(:zlibrary_remix_userkey, "saved-key")

    VCR.turned_off do
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .to_return(status: 307, headers: { "Location" => "https://z-lib.gd/eapi/book/search" })
      recovered = stub_request(:post, "https://z-lib.gd/eapi/book/search")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=saved-key" })
        .to_return(
          status: 200,
          body: {
            success: 1,
            books: [ { id: 5, hash: "abc", name: "Middlemarch", extension: "epub" } ]
          }.to_json,
          headers: json_headers
        )

      assert_equal "5", ZLibraryClient.search("Middlemarch").first.id
      assert_equal "5", ZLibraryClient.search("Another").first.id

      assert_requested :post, "https://z-library.sk/eapi/book/search", times: 1
      assert_requested recovered, times: 2
    end
  end

  test "a redirected search does not cache old credentials under new settings" do
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:zlibrary_remix_userid, "12345")
    SettingsService.set(:zlibrary_remix_userkey, "key-a")

    VCR.turned_off do
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .with(headers: { "Cookie" => "remix_userid=12345; remix_userkey=key-a" })
        .to_return(status: 307, headers: { "Location" => "https://z-lib.gd/eapi/book/search" })
      stub_request(:post, "https://z-lib.gd/eapi/book/search")
        .to_return do
          SettingsService.set(:zlibrary_remix_userid, "54321")
          SettingsService.set(:zlibrary_remix_userkey, "key-b")
          {
            status: 200,
            body: {
              success: 1,
              books: [ { id: 5, hash: "abc", name: "Middlemarch", extension: "epub" } ]
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          }
        end
      refreshed = stub_request(:post, %r{\Ahttps://[^/]+/eapi/book/search\z})
        .with(headers: { "Cookie" => "remix_userid=54321; remix_userkey=key-b" })
        .to_return(
          status: 200,
          body: {
            success: 1,
            books: [ { id: 8, hash: "def", name: "Another", extension: "epub" } ]
          }.to_json,
          headers: json_headers
        )

      assert_equal "5", ZLibraryClient.search("Middlemarch").first.id
      cached = ZLibraryClient.instance_variable_get(:@auth_cache)
      assert_equal "12345", cached.dig(:auth, :remix_userid)
      refute_equal ZLibraryClient.send(:credential_signature), cached[:signature]

      assert_equal "8", ZLibraryClient.search("Another").first.id
      assert_requested refreshed, times: 1
    end
  end

  test "html search replays a cookie set by a same-url 307" do
    VCR.turned_off do
      stub_zlibrary_login_success
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .to_return(
          status: 400,
          body: { success: 0, error: "Some errors occured." }.to_json,
          headers: json_headers
        )
      html_url = "https://z-library.sk/s/Test%20Book?extensions%5B%5D=EPUB&extensions%5B%5D=PDF"
      stub_request(:get, html_url)
        .to_return(
          status: 307,
          headers: { "Location" => html_url, "Set-Cookie" => "dw=1; Path=/" }
        ).then
        .to_return(status: 200, body: zlibrary_search_html, headers: { "Content-Type" => "text/html" })

      results = ZLibraryClient.search("Test Book")

      assert_equal "999", results.first.id
      assert_requested(:get, html_url, times: 1) do |request|
        request.headers["Cookie"] == "dw=1; remix_userid=12345; remix_userkey=abc123"
      end
    end
  end

  test "html search returns a result whose title contains a challenge phrase" do
    VCR.turned_off do
      stub_zlibrary_login_success
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .to_return(
          status: 400,
          body: { success: 0, error: "Some errors occured." }.to_json,
          headers: json_headers
        )
      html_url = "https://z-library.sk/s/Just%20a%20Moment?extensions%5B%5D=EPUB&extensions%5B%5D=PDF"
      html = zlibrary_search_html
        .sub("<html>", "<html><head><title>Just a Moment</title></head>")
        .sub("<div slot=\"title\">Test Book</div>", "<div slot=\"title\">Just a Moment</div>")
        .sub("</z-bookcard>", "</z-bookcard><p>attention required</p>")
      stub_request(:get, html_url)
        .to_return(status: 200, body: html, headers: { "Content-Type" => "text/html" })

      results = ZLibraryClient.search("Just a Moment")

      assert_equal "999", results.first.id
      assert_equal "Just a Moment", results.first.title
    end
  end

  test "search does not follow a diamwall redirect and reports a bot wall" do
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:zlibrary_remix_userid, "12345")
    SettingsService.set(:zlibrary_remix_userkey, "saved-key")

    VCR.turned_off do
      stub_request(:post, "https://z-library.sk/eapi/book/search")
        .to_return(
          status: 307,
          body: diamwall_html,
          headers: {
            "Content-Type" => "text/html",
            "Location" => "https://z-library.sk/diamwall/challenge"
          }
        )
      stub_request(:get, %r{\Ahttps://z-library\.sk/s/})
        .to_return(
          status: 307,
          body: diamwall_html,
          headers: {
            "Content-Type" => "text/html",
            "Location" => "https://z-library.sk/diamwall/challenge"
          }
        )
      challenge = stub_request(:any, "https://z-library.sk/diamwall/challenge")

      error = assert_raises(ZLibraryClient::ConnectionError) { ZLibraryClient.search("Middlemarch") }

      assert_match(/search is bot-walled/i, error.message)
      assert_not_requested challenge
    end
  end

  test "test_connection! bounds and normalizes an upstream login error" do
    VCR.turned_off do
      stub_request(:post, "https://z-library.sk/eapi/user/login")
        .to_return(
          status: 200,
          body: { success: 0, error: "Invalid\ncredentials #{'x' * 300}" }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      error = assert_raises ZLibraryClient::AuthenticationError do
        ZLibraryClient.test_connection!
      end

      assert_includes error.message, "Invalid credentials"
      assert_not_includes error.message, "\n"
      assert_operator error.message.length, :<=, 260
    end
  end

  private

  def configure_saved_zlibrary_session(url)
    SettingsService.set(:zlibrary_url, url)
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:zlibrary_remix_userid, "12345")
    SettingsService.set(:zlibrary_remix_userkey, "saved-key")
  end

  def saved_zlibrary_cookie
    "remix_userid=12345; remix_userkey=saved-key"
  end

  def capture_zlibrary_logs
    output = StringIO.new
    capture_logger = ActiveSupport::Logger.new(output)
    Rails.logger.broadcast_to(capture_logger)
    yield
    output.string
  ensure
    Rails.logger.stop_broadcasting_to(capture_logger) if capture_logger
    capture_logger&.close
  end

  def diamwall_html
    "<!DOCTYPE html><html><title>DiamWall</title><body>Checking your browser before the challenge</body></html>"
  end

  def access_denied_html
    "<html><title>Access Denied</title><body>DiamWall</body></html>"
  end

  def zlibrary_login_success_body
    { success: 1, user: { id: "12345", remix_userkey: "abc123" } }.to_json
  end

  def json_headers
    { "Content-Type" => "application/json" }
  end

  def stub_zlibrary_login_success(domain = "z-library.sk")
    stub_request(:post, "https://#{domain}/eapi/user/login")
      .with(body: "email=reader%40example.com&password=secret")
      .to_return(
        status: 200,
        body: { success: 1, user: { id: "12345", remix_userkey: "abc123" } }.to_json,
        headers: { "Content-Type" => "application/json" }
      )
  end

  def stub_zlibrary_login_failure
    stub_request(:post, "https://z-library.sk/eapi/user/login")
      .to_return(status: 500, body: "server error")
  end

  def zlibrary_search_html
    <<~HTML
      <html>
        <div id="searchResultBox">
          <div class="book-item">
            <z-bookcard id="999"
                        href="/book/999/deadbeef/test-book"
                        year="2024"
                        language="English"
                        extension="EPUB"
                        filesize="1.5 MB">
              <div slot="title">Test Book</div>
              <div slot="author">Author One; Author Two</div>
            </z-bookcard>
          </div>
        </div>
      </html>
    HTML
  end
end
