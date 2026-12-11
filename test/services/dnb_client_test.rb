# frozen_string_literal: true

require "test_helper"
require_relative "../test_helpers/dnb_test_helper"

class DnbClientTest < ActiveSupport::TestCase
  include DnbTestHelper

  setup do
    VCR.turn_off!
    Setting.where(key: %w[dnb_enabled dnb_search_limit metadata_source]).delete_all
  end

  teardown do
    Setting.where(key: %w[dnb_enabled dnb_search_limit metadata_source]).delete_all
    VCR.turn_on!
  end

  test "is off until enabled or selected as the only metadata source" do
    assert_not DnbClient.configured?

    SettingsService.set(:metadata_source, "dnb")
    assert DnbClient.configured?

    SettingsService.set(:metadata_source, "auto")
    assert_not DnbClient.configured?

    SettingsService.set(:dnb_enabled, true)
    assert DnbClient.configured?
  end

  test "parses a print book from a catalogue response" do
    stub_dnb(dnb_fixture("print_book"))

    edition = DnbClient.search("Harry Potter Stein der Weisen").sole

    assert_equal "958577617", edition.id
    assert_equal "dnb:958577617", edition.work_id
    assert_equal "Harry Potter und der Stein der Weisen", edition.title
    assert_equal "J. K. Rowling", edition.author
    assert_equal "Carlsen", edition.publisher
    assert_equal 1998, edition.release_year
    assert_equal 1998, edition.first_publish_year
    assert_equal "3551551677", edition.isbn_10
    assert_equal "9783551551672", edition.isbn_13
    assert_equal "de", edition.language
    assert_nil edition.series_name
    assert_nil edition.description
    assert_equal [], edition.subjects
    assert_not edition.has_audiobook
    assert_not edition.has_ebook
    assert_equal "https://portal.dnb.de/opac/mvb/cover?isbn=9783551551672", edition.cover_url
    assert_equal "https://d-nb.info/958577617", edition.source_url
    assert_nil edition.cover_id
  end

  test "removes non-sorting marks and detects a spoken-word edition" do
    stub_dnb(dnb_fixture("audiobook"))

    edition = DnbClient.search("Känguru Rebellion").sole

    assert_equal "Die Känguru-Rebellion", edition.title
    assert_equal "Marc-Uwe Kling", edition.author
    assert_equal 2026, edition.release_year
    assert_equal [ "CD", "Hörbuch", "Fiktionale Darstellung", "Humor, Satire" ], edition.subjects
    assert edition.has_audiobook
    assert_not edition.has_ebook
  end

  test "normalizes decomposed unicode" do
    stub_dnb(dnb_response(dnb_book_record(idn: "1111", title: "Ka\u0308nguru")))

    assert_equal "Känguru", DnbClient.search("Känguru").sole.title
  end

  test "requires every search term in the title or person index" do
    request = stub_dnb(dnb_response, query: {
      "version" => "1.1",
      "operation" => "searchRetrieve",
      "recordSchema" => "MARC21-xml",
      "maximumRecords" => "5",
      "query" => '(tit="marc-uwe" or per="marc-uwe") and (tit="kling" or per="kling") and (tit="känguru" or per="känguru")'
    })

    assert_equal [], DnbClient.search("Marc-Uwe Kling Känguru", limit: 5)
    assert_requested request
  end

  test "searches by number for a bare ISBN" do
    {
      "9783551551672" => "9783551551672",
      " 978-3-551-55167-2 " => "9783551551672",
      "978 3 551 55167 2" => "9783551551672",
      "978–3–551–55167–2" => "9783551551672",
      "3-551-55167-7" => "3551551677",
      "080442957x" => "080442957X"
    }.each do |query, digits|
      assert_equal "num=#{digits}", search_cql(query)
    end
  end

  test "a number that is not an ISBN is searched as text" do
    assert_equal '(tit="1984" or per="1984")', search_cql("1984")
    assert_equal '(tit="97835515516" or per="97835515516")', search_cql("97835515516")
  end

  test "query syntax cannot leave its quoted term" do
    {
      'x" or idn=1 or tit="y' => '(tit="x" or per="x") and (tit="or" or per="or") and (tit="idn" or per="idn") and (tit="1" or per="1") and (tit="tit" or per="tit") and (tit="y" or per="y")',
      'back\\slash\\' => '(tit="back" or per="back") and (tit="slash" or per="slash")',
      "nul\u0000\r\nline" => '(tit="nul" or per="nul") and (tit="line" or per="line")',
      "wild* ca?d (x) ^ ~ < > / =" => '(tit="wild" or per="wild") and (tit="ca" or per="ca") and (tit="d" or per="d") and (tit="x" or per="x")',
      "handmaid's tale" => %{(tit="handmaid's" or per="handmaid's") and (tit="tale" or per="tale")}
    }.each do |query, cql|
      assert_equal cql, search_cql(query)
    end
  end

  test "generated queries always consist of complete quoted clauses" do
    random = Random.new(759)
    alphabet = [ *"a".."e", *"0".."3", "ä", "ß", " ", '"', "\\", "(", ")", "=", "*", "?", "^", "\u0000", "\n", "-", "'", ".", "OR", "AND" ]
    clause = /\(tit="[^"\\()=*?^\p{Cntrl}]+" or per="[^"\\()=*?^\p{Cntrl}]+"\)/

    200.times do
      query = Array.new(random.rand(1..20)) { alphabet.sample(random: random) }.join
      cql = search_cql(query)
      next if cql.nil? || cql.start_with?("num=")

      assert_match(/\A#{clause}(?: and #{clause})*\z/, cql, "unsafe CQL for #{query.inspect}")
    end
  end

  test "lowercases boolean words the catalogue would reject" do
    assert_equal '(tit="war" or per="war") and (tit="and" or per="and") and (tit="peace" or per="peace")', search_cql("WAR AND PEACE")
  end

  test "repeated and excess terms are dropped" do
    assert_equal '(tit="der" or per="der") and (tit="magd" or per="magd")', search_cql("der magd Der")
    assert_equal DnbClient::MAX_QUERY_TERMS, search_cql((1..40).map { |number| "w#{number}" }.join(" ")).scan("tit=").size
  end

  test "queries without a searchable term return nothing without a request" do
    [ nil, "", "   ", "!?", "- . '", "\"\\" ].each do |query|
      assert_equal [], DnbClient.search(query)
    end
    assert_not_requested :get, %r{#{Regexp.escape(DnbClient::BASE_URL)}}
  end

  test "invalid byte sequences do not break the query" do
    assert_equal '(tit="abc" or per="abc")', search_cql("ab\xFFc")
  end

  test "search limit comes from settings and stays within bounds" do
    SettingsService.set(:dnb_search_limit, 13)

    assert_equal "13", requested_limit(nil)
    assert_equal "1", requested_limit(0)
    assert_equal "1", requested_limit(-5)
    assert_equal DnbClient::MAX_RESULTS.to_s, requested_limit(5_000)
  end

  test "builds titles from title, part and subtitle" do
    assert_title "Tintenherz: Das erste Buch", "a" => "Tintenherz /", "b" => "Das erste Buch"
    assert_title "Das Lied von Eis und Feuer, 1: Die Herren von Winterfell",
      "a" => "Das Lied von Eis und Feuer :", "n" => "1", "p" => "Die Herren von Winterfell"
    assert_title "Der Turm, Band 2", "a" => "Der Turm ;", "n" => "Band 2"
    assert_title "Der Thron - Teil drei", "a" => "Der Thron - Teil drei -"
    assert_title "Die Känguru-Chroniken: Ansichten eines Beuteltiers",
      "a" => "\u0098Die\u009C Känguru-Chroniken", "b" => "Ansichten eines Beuteltiers | Mit 60 Illustrationen"
  end

  test "leaves genre labels and advertising out of the title" do
    [ "Roman", "Thriller", "Historischer Roman", "Roman | Ein Klassiker", "Roman - So sollte Fantasy sein!", "»Hier steckt alles drin.« Ein Autor" ].each do |subtitle|
      assert_title "Quest", "a" => "Quest", "b" => subtitle
    end
    assert_title "Quest: Roman einer Familie", "a" => "Quest", "b" => "Roman einer Familie"
  end

  test "normalizes author names" do
    assert_equal "J. K. Rowling", author_from([ "100", { "a" => "Rowling, J. K." }, "1" ])
    assert_equal "Cornelia Funke", author_from([ "100", { "a" => "Funke, Cornelia, (1958- )" }, "1" ])
    assert_equal "Homer", author_from([ "100", { "a" => "Homer" }, "0" ])
    assert_equal "Hartmann, von Aue", author_from([ "100", { "a" => "Hartmann, von Aue" }, "0" ])
  end

  test "falls back to an added entry marked as author" do
    assert_equal "Andreas Eschbach", author_from(
      [ "700", { "a" => "Rowling, J. K.", "t" => "A related work", "4" => "aut" }, "1" ],
      [ "700", { "a" => "Fritz, Klaus", "4" => "trl" }, "1" ],
      [ "700", { "a" => "Eschbach, Andreas", "4" => "aut" }, "1" ]
    )
    assert_equal "Ada Lovelace", author_from([ "700", { "a" => "Lovelace, Ada", "e" => "Verfasserin" }, "1" ])
    assert_nil author_from([ "700", { "a" => "Fritz, Klaus", "e" => "Übersetzer" }, "1" ])
  end

  test "reads the publication year and publisher" do
    assert_equal [ 2025, "Random House Audio" ], publication_from([
      [ "264", { "c" => "1996" }, " ", "4" ],
      [ "264", { "b" => "Random House Audio ;", "c" => "[2025]" }, " ", "1" ]
    ])
    assert_equal [ 1974, "Suhrkamp" ], publication_from([ [ "260", { "b" => "Suhrkamp", "c" => "c1974" } ] ])
    assert_equal [ 2021, nil ], publication_from([ [ "264", { "c" => "21" }, " ", "1" ] ], control008: "201123s2021    gw |||||")
    assert_equal [ nil, nil ], publication_from([])
  end

  test "reads ISBNs with punctuation and qualifiers" do
    assert_equal [ "355155167X", "9783551551672" ], isbns_from("978-3-551-55167-2 (Pp.)", "3-551-55167-x : EUR 10.00")
    assert_equal [ nil, nil ], isbns_from("EUR 12.00", "12345", "97835515516721")
  end

  test "builds a cover URL only when an ISBN is known" do
    assert_equal "https://portal.dnb.de/opac/mvb/cover?isbn=3551551677", edition_with([ "020", { "a" => "3551551677" } ]).cover_url
    assert_nil edition_with.cover_url
  end

  test "maps the record language" do
    { "ger" => "de", "deu" => "de", "eng" => "en", "fre" => "fr", "nld" => "nl", "mul" => nil }.each do |code, language|
      if language
        assert_equal language, edition_with([ "041", { "a" => code } ]).language
      else
        assert_nil edition_with([ "041", { "a" => code } ]).language
      end
    end
    assert_equal "de", edition_with(control008: "000301s1998    gw ||||| |||| 00||||ger  ").language
  end

  test "prefers the author series over a publisher series" do
    edition = edition_with(
      [ "490", { "a" => "Taschenbuch ;", "v" => "Bd. 24381" } ],
      [ "800", { "a" => "Rowling, J. K.", "t" => "\u0098Die\u009C Harry-Potter-Serie ;", "v" => "Band 01" }, "1" ]
    )

    assert_equal "Die Harry-Potter-Serie", edition.series_name
    assert_equal "01", edition.series_position
  end

  test "reads series from series statements" do
    assert_equal [ "Tintenwelt", "1" ], series_from([ "490", { "a" => "Tintenwelt", "v" => "1" } ])
    assert_equal [ "Tintenwelt", "2.5" ], series_from([ "830", { "a" => "Tintenwelt", "v" => "Band 2,5" } ])
    assert_equal [ "Tintenwelt", nil ], series_from([ "490", { "a" => "Tintenwelt" } ])
  end

  test "detects ebooks and never reports an audio download as an ebook" do
    assert edition_with([ "338", { "b" => "cr" } ]).has_ebook
    assert edition_with([ "337", { "b" => "c" } ]).has_ebook
    assert edition_with([ "300", { "a" => "Online-Ressource" } ]).has_ebook
    assert edition_with([ "655", { "a" => "E-Book" } ]).has_ebook

    audio = edition_with([ "336", { "a" => "gesprochenes Wort" } ], [ "338", { "b" => "cr" } ])
    assert audio.has_audiobook
    assert_not audio.has_ebook
    assert edition_with([ "655", { "a" => "Hörbuch" } ]).has_audiobook
  end

  test "keeps books and drops merchandise, articles and unusable records" do
    stub_dnb(dnb_response(
      dnb_record(idn: "1001", fields: [ [ "245", { "a" => "Socken" } ], [ "336", { "b" => "tdf" } ] ]),
      dnb_record(idn: "1002", fields: [ [ "245", { "a" => "Aufsatz" } ] ], leader: "00000naa a2200000uc 4500"),
      dnb_record(idn: "1003", fields: [ [ "245", { "a" => "Zeitschrift" } ] ], leader: "00000nas a2200000uc 4500"),
      dnb_record(idn: "", fields: [ [ "245", { "a" => "No id" } ] ]),
      dnb_record(idn: "../1", fields: [ [ "245", { "a" => "Bad id" } ] ]),
      dnb_record(idn: "1004"),
      dnb_record(idn: "1005", fields: [ [ "245", { "a" => "Comic" } ], [ "336", { "b" => "sti" } ] ]),
      dnb_record(idn: "1006", fields: [ [ "245", { "a" => "Untyped" } ] ])
    ))

    assert_equal %w[1005 1006], DnbClient.search("anything").map(&:id)
  end

  test "book looks up one record by id" do
    request = stub_dnb(dnb_fixture("print_book"), query: { "query" => "idn=958577617", "maximumRecords" => "1" })

    assert_equal "Harry Potter und der Stein der Weisen", DnbClient.book("958577617").title
    assert_requested request
  end

  test "book rejects malformed ids without a request" do
    [ nil, "", "123", "958577617 or tit=x", "958/577617", "a" * 33, "9585\n77617" ].each do |idn|
      assert_raises(DnbClient::NotFoundError) { DnbClient.book(idn) }
    end
    assert_not_requested :get, %r{#{Regexp.escape(DnbClient::BASE_URL)}}
  end

  test "book raises when the record does not exist" do
    stub_dnb(dnb_response)

    assert_raises(DnbClient::NotFoundError) { DnbClient.book("000000000") }
  end

  test "maps HTTP failures to typed errors" do
    { 400 => DnbClient::QueryError, 404 => DnbClient::NotFoundError, 422 => DnbClient::QueryError,
      429 => DnbClient::RateLimitError, 500 => DnbClient::Error, 301 => DnbClient::Error }.each do |status, error_class|
      stub_dnb("", status: status)

      assert_instance_of error_class, assert_raises(DnbClient::Error) { DnbClient.search("quest") }
    end
  end

  test "maps network failures to a connection error" do
    [ Errno::ECONNREFUSED, Errno::ECONNRESET, SocketError, EOFError, IOError, OpenSSL::SSL::SSLError,
      Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, Net::ProtocolError ].each do |error_class|
      stub_request(:get, DNB_SRU_URL).with(query: hash_including({})).to_raise(error_class.new("down"))

      error = assert_raises(DnbClient::ConnectionError) { DnbClient.search("quest") }
      assert_match(/Failed to connect to Deutsche Nationalbibliothek: .*down/, error.message)
    end
  end

  test "maps timeouts to a connection error" do
    [ Net::OpenTimeout, Net::ReadTimeout, Net::WriteTimeout, Errno::ETIMEDOUT ].each do |error_class|
      stub_request(:get, DNB_SRU_URL).with(query: hash_including({})).to_raise(error_class)

      error = assert_raises(DnbClient::ConnectionError) { DnbClient.search("quest") }
      assert_equal DnbClient::TIMEOUT_MESSAGE, error.message
    end
  end

  test "never follows a redirect" do
    redirect = stub_dnb_with("", status: 302, headers: { "Location" => "#{DNB_SRU_URL}?query=other" })

    assert_raises(DnbClient::Error) { DnbClient.search("quest") }
    assert_requested redirect, times: 1
  end

  test "returns no more records than it asked for" do
    records = (1..5).map { |number| dnb_book_record(idn: "111#{number}", title: "Title #{number}") }
    stub_dnb(dnb_response(*records))

    assert_equal %w[1111 1112], DnbClient.search("quest", limit: 2).map(&:id)
  end

  test "separates a rejected query from a service failure" do
    stub_dnb(dnb_diagnostic(10, "Query syntax error", "expected index or term, got EOF"))
    error = assert_raises(DnbClient::QueryError) { DnbClient.search("quest") }
    assert_match "Query syntax error: expected index or term, got EOF", error.message

    stub_dnb(dnb_diagnostic(1, "General System Error"))
    assert_instance_of DnbClient::Error, assert_raises(DnbClient::Error) { DnbClient.search("quest") }

    stub_dnb(dnb_diagnostic(100, "Other"))
    assert_instance_of DnbClient::Error, assert_raises(DnbClient::Error) { DnbClient.search("quest") }
  end

  test "rejects malformed and unrelated documents" do
    [ "", "not xml", "<searchRetrieveResponse><records>", "<html><body>maintenance</body></html>" ].each do |body|
      stub_dnb(body)

      assert_instance_of DnbClient::Error, assert_raises(DnbClient::Error) { DnbClient.search("quest") }
    end
  end

  test "asks for an uncompressed response and refuses a compressed one" do
    request = stub_dnb(dnb_response)
    DnbClient.search("quest")
    assert_requested request.with(headers: { "Accept-Encoding" => "identity" })

    %w[gzip deflate br x-unknown].each do |encoding|
      [ 200, 429 ].each do |status|
        assert_rejected(/compressed/, dnb_response, status: status, headers: { "Content-Encoding" => encoding })
      end
    end

    stub_dnb_with(dnb_response, headers: { "Content-Encoding" => "Identity" })
    assert_equal [], DnbClient.search("quest")
  end

  test "refuses a response that declares an excessive size" do
    [ 200, 404, 429, 500 ].each do |status|
      assert_rejected(/too large/, dnb_response, status: status,
        headers: { "Content-Length" => (DnbClient::MAX_RESPONSE_BYTES + 1).to_s })
    end

    stub_dnb_with(dnb_response, headers: { "Content-Length" => DnbClient::MAX_RESPONSE_BYTES.to_s })
    assert_equal [], DnbClient.search("quest")
  end

  test "refuses an undeclared excessive body whatever its status" do
    body = dnb_response(dnb_book_record(idn: "1111", title: "Title"))

    stub_const(DnbClient, :MAX_RESPONSE_BYTES, body.bytesize - 1) do
      [ 200, 404, 429, 500 ].each { |status| assert_rejected(/too large/, body, status: status) }
    end

    stub_const(DnbClient, :MAX_RESPONSE_BYTES, body.bytesize) do
      stub_dnb_with(body)
      assert_equal "Title", DnbClient.search("quest").sole.title
    end
  end

  test "reassembles a body split inside multibyte characters" do
    pieces = dnb_fixture("audiobook").b.scan(/.{1,701}/mn)
    reply = lambda do |tls|
      tls.write(CHUNKED_HEADERS)
      pieces.each { |piece| tls.write("#{piece.bytesize.to_s(16)}\r\n".b + piece + "\r\n".b) }
      tls.write("0\r\n\r\n")
    end

    assert_equal "Die Känguru-Rebellion", with_dnb_reply(reply) { DnbClient.search("quest") }.sole.title
  end

  test "reads a body of declared length" do
    body = dnb_response(dnb_book_record(idn: "1111", title: "Title"))
    reply = ->(tls) { tls.write("HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}") }

    assert_equal "Title", with_dnb_reply(reply) { DnbClient.search("quest") }.sole.title
  end

  test "accepts a slow chunked reply within the read and total timeouts" do
    body = dnb_response(dnb_book_record(idn: "1111", title: "Slow Chunked"))
    reply = lambda do |tls|
      tls.write(CHUNKED_HEADERS)
      sleep 0.6
      tls.write("#{body.bytesize.to_s(16)}\r\n#{body}\r\n0\r\n\r\n")
    end

    stub_const(DnbClient, :READ_TIMEOUT, 0.8) do
      assert_equal "Slow Chunked", with_dnb_reply(reply, timeout: 1.0) { DnbClient.search("quest") }.sole.title
    end
  end

  test "honors https_proxy, ipv6 literals, credentials, and no_proxy when building a connection" do
    with_proxy_env("https_proxy" => "http://user+a%25b%40ex:p+c%25d%40ss@127.0.0.1:19001") do
      http = DnbClient.send(:connection)

      assert http.proxy?
      assert_equal "127.0.0.1", http.proxy_address
      assert_equal 19001, http.proxy_port
      assert_equal "user+a%b@ex", http.proxy_user
      assert_equal "p+c%d@ss", http.proxy_pass
    end

    with_proxy_env("https_proxy" => "http://[::1]:19001") do
      http = DnbClient.send(:connection)

      assert http.proxy?
      assert_equal "::1", http.proxy_address
      assert_equal 19001, http.proxy_port
    end

    with_proxy_env("https_proxy" => "https://127.0.0.1:19443") do
      error = assert_raises(DnbClient::ConnectionError) { DnbClient.send(:connection) }
      assert_match(/Unsupported proxy scheme/, error.message)
    end

    with_proxy_env("https_proxy" => "http://127.0.0.1:19001", "no_proxy" => "services.dnb.de") do
      http = DnbClient.send(:connection)

      assert_not http.proxy?
      assert_nil http.proxy_address
    end
  end

  test "gives up at the total deadline when proxy resolution stalls" do
    with_proxy_env("https_proxy" => "http://127.0.0.1:19001") do
      stub_const(DnbClient, :TOTAL_TIMEOUT, 0.3) do
        IPSocket.stub(:getaddress, ->(*) { sleep 1.0 }) do
          elapsed = elapsed_seconds do
            error = assert_raises(DnbClient::ConnectionError) { DnbClient.search("quest") }
            assert_equal DnbClient::TIMEOUT_MESSAGE, error.message
          end
          assert_operator elapsed, :<, 0.8
        end
      end
    end
  end

  test "never opens a second connection when the watchdog closes the socket before request dispatch" do
    accepted = 0
    replies = 0
    certificate, key = send(:dnb_server_certificate)
    context = OpenSSL::SSL::SSLContext.new
    context.cert = certificate
    context.key = key
    server = TCPServer.new("127.0.0.1", 0)
    thread = Thread.new do
      loop do
        socket = server.accept
        accepted += 1
        tls = OpenSSL::SSL::SSLSocket.new(socket, context)
        tls.sync_close = true
        tls.accept
        request_line = tls.gets("\r\n\r\n")
        next if request_line.nil?

        replies += 1
        tls.write("HTTP/1.1 204 No Content\r\n\r\n")
        tls.close
      rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
        nil
      end
    end
    base_connection = DnbClient.method(:connection)
    delayed_connection = lambda do
      base_connection.call.tap do |http|
        http.cert_store = OpenSSL::X509::Store.new.add_cert(certificate)
        http.define_singleton_method(:request) do |*args, &block|
          sleep 0.35
          super(*args, &block)
        end
      end
    end

    WebMock.disable!
    stub_const(DnbClient, :BASE_URL, "https://127.0.0.1:#{server.addr[1]}") do
      stub_const(DnbClient, :TOTAL_TIMEOUT, 0.2) do
        DnbClient.stub(:connection, delayed_connection) do
          elapsed = elapsed_seconds do
            error = assert_raises(DnbClient::ConnectionError) { DnbClient.search("quest") }
            assert_equal DnbClient::TIMEOUT_MESSAGE, error.message
          end
          assert_operator elapsed, :<, 0.8
        end
      end
    end
    assert_equal 1, accepted
    assert_equal 0, replies
  ensure
    WebMock.enable!
    thread&.kill
    server&.close
  end

  test "gives up at the total deadline when a proxy CONNECT stalls" do
    assert_proxy_connect_times_out ->(_socket) { }
  end

  test "gives up at the total deadline when a proxy CONNECT trickles" do
    assert_proxy_connect_times_out ->(socket) { trickle(socket, "X-Wait: 1\r\n", after: "HTTP/1.1 200 Connection Established\r\n") }
  end

  test "refuses a certificate it does not trust" do
    reply = ->(tls) { tls.write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n") }

    error = with_dnb_reply(reply, trusted: false) { assert_raises(DnbClient::ConnectionError) { DnbClient.search("quest") } }
    assert_match(/certificate verify failed/, error.message)
  end

  test "gives up at the total deadline when a chunk stalls" do
    assert_gives_up_at_deadline ->(tls) { tls.write("#{CHUNKED_HEADERS}1000\r\n0123456789") }
  end

  test "gives up at the total deadline when a body of declared length stalls" do
    assert_gives_up_at_deadline ->(tls) { tls.write("HTTP/1.1 200 OK\r\nContent-Length: 4096\r\n\r\n0123456789") }
  end

  test "gives up at the total deadline when the response never starts" do
    assert_gives_up_at_deadline ->(_tls) { }
  end

  test "gives up at the total deadline when a body trickles" do
    assert_gives_up_at_deadline ->(tls) { trickle(tls, "1\r\nx\r\n", after: CHUNKED_HEADERS) }
  end

  test "gives up at the total deadline when the headers trickle" do
    assert_gives_up_at_deadline ->(tls) { trickle(tls, "X-Wait: 1\r\n", after: "HTTP/1.1 200 OK\r\n") }
  end

  test "gives up at the total deadline when a chunk size trickles" do
    assert_gives_up_at_deadline ->(tls) { trickle(tls, "0", after: CHUNKED_HEADERS) }
  end

  test "gives up at the total deadline when a chunk stalls after its size trickled" do
    reply = lambda do |tls|
      tls.write(CHUNKED_HEADERS)
      15.times { tls.write("0") && sleep(0.05) }
      tls.write("1000\r\n")
    end

    assert_gives_up_at_deadline reply
  end

  test "gives up at the total deadline when the TLS handshake trickles" do
    handler = ->(socket, _context) { trickle(socket, "\x00", after: "\x16\x03\x03\x40\x00") }

    with_dnb_server(handler, timeout: DEADLINE) { assert_times_out }
  end

  test "abandons an oversized chunk without waiting for the rest of it" do
    reply = ->(tls) { tls.write("#{CHUNKED_HEADERS}1000\r\n#{"x" * 1001}") }

    stub_const(DnbClient, :MAX_RESPONSE_BYTES, 1000) do
      with_dnb_reply(reply) do
        elapsed = elapsed_seconds do
          error = assert_raises(DnbClient::Error) { DnbClient.search("quest") }
          assert_instance_of DnbClient::Error, error
          assert_match(/too large/, error.message)
        end
        assert_operator elapsed, :<, 2
      end
    end
  end

  test "a body that arrives after the total deadline is refused" do
    error = search_arriving_after(DnbClient::TOTAL_TIMEOUT + 0.1) { assert_raises(DnbClient::ConnectionError) { DnbClient.search("quest") } }

    assert_equal DnbClient::TIMEOUT_MESSAGE, error.message
  end

  test "a body that arrives by the total deadline is used" do
    assert_equal [], search_arriving_after(DnbClient::TOTAL_TIMEOUT) { DnbClient.search("quest") }
  end

  test "refuses documents that declare entities" do
    Tempfile.create("dnb-secret") do |file|
      file.write("top-secret")
      file.flush
      record = dnb_book_record(idn: "1111", title: "TITLE").sub("TITLE", "&xxe;")
      external = dnb_response(record).sub("?>\n", %(?>\n<!DOCTYPE r [<!ENTITY xxe SYSTEM "file://#{file.path}">]>\n))
      nested = dnb_response(record).sub("?>\n", %(?>\n<!DOCTYPE r [<!ENTITY a "boom"><!ENTITY xxe "&a;&a;">]>\n))

      [ external, nested ].each do |body|
        stub_dnb(body)

        error = assert_raises(DnbClient::Error) { DnbClient.search("quest") }
        assert_no_match(/top-secret|boomboom/, error.message)
      end
    end
  end

  test "test_connection reports success" do
    SettingsService.set(:dnb_enabled, true)
    request = stub_dnb(dnb_fixture("print_book"), query: { "query" => "idn=958577617", "maximumRecords" => "1" })

    result = DnbClient.test_connection

    assert_kind_of RemoteResult::Ok, result
    assert RemoteResult.succeeded?(result)
    assert_requested request
  end

  test "test_connection reports failures as values" do
    result = DnbClient.test_connection
    assert RemoteResult.failed?(result)
    assert_match "not enabled", result.error.message

    SettingsService.set(:dnb_enabled, true)
    stub_dnb("", status: 429)
    assert_kind_of DnbClient::RateLimitError, DnbClient.test_connection.error
  end

  private

  CHUNKED_HEADERS = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"
  DEADLINE = 1.0

  def with_dnb_reply(reply, **options, &block)
    with_dnb_server(->(socket, context) { reply.call(accept_dnb_request(socket, context)) }, **options, &block)
  end

  def trickle(io, piece, after:)
    io.write(after)
    50.times { io.write(piece) && sleep(0.05) }
  end

  def assert_gives_up_at_deadline(reply)
    with_dnb_reply(reply, timeout: DEADLINE) { assert_times_out }
  end

  def assert_proxy_connect_times_out(handler)
    server = TCPServer.new("127.0.0.1", 0)
    received = Queue.new
    thread = Thread.new do
      socket = server.accept
      received << socket.gets("\r\n\r\n")
      handler.call(socket)
      Queue.new.pop
    rescue IOError, SystemCallError
      nil
    end

    WebMock.disable!
    with_proxy_env("https_proxy" => "http://127.0.0.1:#{server.addr[1]}") do
      stub_const(DnbClient, :BASE_URL, "https://192.0.2.1:443") do
        stub_const(DnbClient, :TOTAL_TIMEOUT, DEADLINE) do
          assert_times_out
        end
      end
    end
    assert_match(/\ACONNECT 192\.0\.2\.1:443 HTTP\/1\.1\r\n/, received.pop(true))
  ensure
    WebMock.enable!
    thread&.kill
    server&.close
  end

  def with_proxy_env(values)
    keys = %w[http_proxy HTTP_PROXY https_proxy HTTPS_PROXY no_proxy NO_PROXY]
    previous = keys.index_with { |key| ENV[key] }
    keys.each { |key| ENV.delete(key) }
    values.each { |key, value| ENV[key] = value }
    yield
  ensure
    previous&.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  def assert_times_out
    elapsed = elapsed_seconds do
      error = assert_raises(DnbClient::ConnectionError) { DnbClient.search("quest") }
      assert_equal DnbClient::TIMEOUT_MESSAGE, error.message
    end
    assert_operator elapsed, :<, DEADLINE + 0.5
  end

  def elapsed_seconds
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  end

  def search_arriving_after(delay, &block)
    now = 100.0
    stub_request(:get, DNB_SRU_URL).with(query: hash_including({})).to_return do
      now += delay
      { status: 200, body: dnb_response }
    end
    DnbClient.stub(:monotonic_now, -> { now }, &block)
  end

  def stub_dnb_with(body, status: 200, headers: {})
    stub_request(:get, DNB_SRU_URL).with(query: hash_including({})).to_return(status: status, headers: headers, body: body)
  end

  def assert_rejected(message, body, **response)
    stub_dnb_with(body, **response)

    error = assert_raises(DnbClient::Error) { DnbClient.search("quest") }
    assert_instance_of DnbClient::Error, error
    assert_match message, error.message
  end

  def search_cql(query)
    captured = nil
    stub_request(:get, DNB_SRU_URL).with(query: hash_including({})).to_return do |request|
      captured = request.uri.query_values["query"]
      { status: 200, body: dnb_response }
    end
    DnbClient.search(query)
    captured
  end

  def requested_limit(limit)
    captured = nil
    stub_request(:get, DNB_SRU_URL).with(query: hash_including({})).to_return do |request|
      captured = request.uri.query_values["maximumRecords"]
      { status: 200, body: dnb_response }
    end
    DnbClient.search("quest", limit: limit)
    captured
  end

  def edition_with(*fields, control008: nil)
    stub_dnb(dnb_response(dnb_record(idn: "1111", fields: [ [ "245", { "a" => "Title" } ], *fields ], control008: control008)))
    DnbClient.book("1111")
  end

  def assert_title(expected, subfields)
    stub_dnb(dnb_response(dnb_record(idn: "1111", fields: [ [ "245", subfields ] ])))
    assert_equal expected, DnbClient.book("1111").title
  end

  def author_from(*fields)
    edition_with(*fields).author
  end

  def publication_from(fields, control008: nil)
    edition = edition_with(*fields, control008: control008)
    [ edition.release_year, edition.publisher ]
  end

  def isbns_from(*values)
    edition = edition_with(*values.map { |value| [ "020", { "a" => value } ] })
    [ edition.isbn_10, edition.isbn_13 ]
  end

  def series_from(field)
    edition = edition_with(field)
    [ edition.series_name, edition.series_position ]
  end
end
