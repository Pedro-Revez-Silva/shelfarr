# frozen_string_literal: true

require "socket"
require "openssl"

module DnbTestHelper
  DNB_SRU_URL = "#{DnbClient::BASE_URL}#{DnbClient::SRU_PATH}"

  def dnb_fixture(name)
    file_fixture("dnb/#{name}.xml").read
  end

  def dnb_record(idn:, fields: [], leader: "00000nam a2200000 c 4500", control008: nil)
    controls = { "001" => idn, "008" => control008 }.compact.map do |tag, value|
      %(<controlfield tag="#{tag}">#{ERB::Util.html_escape(value)}</controlfield>)
    end
    data = fields.map { |tag, subfields, ind1 = " ", ind2 = " "| dnb_datafield(tag, subfields, ind1, ind2) }

    <<~XML
      <record><recordSchema>MARC21-xml</recordSchema><recordPacking>xml</recordPacking><recordData>
      <record xmlns="http://www.loc.gov/MARC21/slim" type="Bibliographic">
      <leader>#{leader}</leader>#{controls.join}#{data.join}
      </record></recordData></record>
    XML
  end

  def dnb_book_record(idn:, title:, author: "Writer, Ada", year: 2024, isbn: nil, language: "ger", extra: [])
    dnb_record(
      idn: idn,
      fields: [
        (isbn ? [ "020", { "a" => isbn } ] : nil),
        [ "041", { "a" => language } ],
        [ "100", { "a" => author, "4" => "aut" }, "1" ],
        [ "245", { "a" => title }, "1", "0" ],
        [ "264", { "b" => "Verlag", "c" => year.to_s }, " ", "1" ],
        [ "336", { "a" => "Text", "b" => "txt" } ],
        *extra
      ].compact
    )
  end

  def dnb_response(*records)
    <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <searchRetrieveResponse xmlns="http://www.loc.gov/zing/srw/"><version>1.1</version>
      <numberOfRecords>#{records.size}</numberOfRecords><records>#{records.join}</records>
      </searchRetrieveResponse>
    XML
  end

  def dnb_diagnostic(code, details, message = nil)
    <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <searchRetrieveResponse xmlns="http://www.loc.gov/zing/srw/"><version>1.1</version><diagnostics>
      <diag:diagnostic xmlns:diag="http://www.loc.gov/zing/srw/diagnostic/">
      <diag:uri>info:srw/diagnostic/1/#{code}</diag:uri><diag:details>#{details}</diag:details>
      <diag:message>#{message}</diag:message></diag:diagnostic></diagnostics></searchRetrieveResponse>
    XML
  end

  def stub_dnb(body, status: 200, query: {})
    stub_request(:get, DNB_SRU_URL)
      .with(query: hash_including(query))
      .to_return(status: status, headers: { "Content-Type" => "text/xml;charset=UTF-8" }, body: body)
  end

  def with_dnb_server(handler, trusted: true, timeout: nil)
    certificate, key = dnb_server_certificate
    context = OpenSSL::SSL::SSLContext.new
    context.cert = certificate
    context.key = key
    server = TCPServer.new("127.0.0.1", 0)
    thread = Thread.new do
      handler.call(server.accept, context)
      Queue.new.pop
    rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
      nil
    end
    connection = DnbClient.method(:connection)
    trusting_connection = lambda do
      connection.call.tap { |http| http.cert_store = OpenSSL::X509::Store.new.add_cert(certificate) if trusted }
    end

    WebMock.disable!
    stub_const(DnbClient, :BASE_URL, "https://127.0.0.1:#{server.addr[1]}") do
      stub_const(DnbClient, :TOTAL_TIMEOUT, timeout || DnbClient::TOTAL_TIMEOUT) do
        DnbClient.stub(:connection, trusting_connection) { yield }
      end
    end
  ensure
    WebMock.enable!
    thread&.kill
    server&.close
  end

  def accept_dnb_request(socket, context)
    OpenSSL::SSL::SSLSocket.new(socket, context).tap do |tls|
      tls.sync_close = true
      tls.accept
      tls.gets("\r\n\r\n")
    end
  end

  private

  def dnb_server_certificate
    key = OpenSSL::PKey::EC.generate("prime256v1")
    name = OpenSSL::X509::Name.parse("/CN=127.0.0.1")
    certificate = OpenSSL::X509::Certificate.new
    certificate.version = 2
    certificate.serial = 1
    certificate.subject = certificate.issuer = name
    certificate.public_key = key
    certificate.not_before = Time.now - 60
    certificate.not_after = Time.now + 3600
    certificate.add_extension(
      OpenSSL::X509::ExtensionFactory.new.create_extension("subjectAltName", "IP:127.0.0.1")
    )
    certificate.sign(key, "SHA256")
    [ certificate, key ]
  end

  def dnb_datafield(tag, subfields, ind1, ind2)
    codes = subfields.flat_map do |code, values|
      Array(values).map { |value| %(<subfield code="#{code}">#{ERB::Util.html_escape(value)}</subfield>) }
    end
    %(<datafield tag="#{tag}" ind1="#{ind1}" ind2="#{ind2}">#{codes.join}</datafield>)
  end
end
