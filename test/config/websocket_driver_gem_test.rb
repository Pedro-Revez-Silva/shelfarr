# frozen_string_literal: true

require "test_helper"
require "base64"
require "websocket/driver"

class WebsocketDriverGemTest < ActiveSupport::TestCase
  class RecordingSocket
    attr_reader :output

    def initialize
      @output = +""
    end

    def write(data)
      @output << data
      data.bytesize
    end
  end

  test "activates websocket-driver 0.9.1 or newer, rejects a draft handshake, and drops data after close" do
    spec = Gem.loaded_specs.fetch("websocket-driver")

    assert_operator spec.version, :>=, Gem::Version.new("0.9.1")

    draft_socket = RecordingSocket.new
    draft = WebSocket::Driver.server(draft_socket)
    draft_errors = []
    draft.on(:connect) { draft.start }
    draft.on(:error) { |error| draft_errors << error.message }
    draft.parse(http_request)

    assert_match "HTTP/1.1 400", draft_socket.output
    refute_match "101", draft_socket.output
    assert_equal [ "Unsupported WebSocket version: 13" ], draft_errors

    socket = RecordingSocket.new
    messages = []
    errors = []
    driver = WebSocket::Driver.server(socket, max_length: 64)
    driver.on(:connect) { driver.start }
    driver.on(:message) { |event| messages << event.data }
    driver.on(:error) { |error| errors << error.message }
    driver.parse(http_request(
      "Sec-WebSocket-Key" => Base64.strict_encode64("0123456789abcdef"),
      "Sec-WebSocket-Version" => "13"
    ))

    assert_match "HTTP/1.1 101", socket.output

    driver.parse([ 0x88, 0x80, 1, 2, 3, 4 ].pack("C*"))
    delegate = driver.instance_variable_get(:@delegate)

    assert_equal :closed, delegate.state
    assert_nil delegate.instance_variable_get(:@reader)

    driver.parse("x" * 200)

    assert_empty messages
    assert_empty errors
    assert_nil delegate.instance_variable_get(:@reader)
  end

  private

  def http_request(headers = {})
    lines = [
      "GET / HTTP/1.1",
      "Host: example.org",
      "Connection: Upgrade",
      "Upgrade: websocket"
    ]
    headers.each { |name, value| lines << "#{name}: #{value}" }
    lines << ""
    lines << ""
    lines.join("\r\n")
  end
end
