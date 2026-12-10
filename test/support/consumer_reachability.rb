# frozen_string_literal: true

class ConsumerReachability
  class << self
    attr_accessor :offline, :drop, :hold
    attr_reader :requests

    def reset!
      @requests = Queue.new
      self.offline = false
      self.drop = nil
      self.hold = nil
      @released = false
    end

    def release! = @released = true
    def released? = @released
  end
  reset!

  def initialize(app)
    @app = app
  end

  def call(env)
    path = env["SCRIPT_NAME"].to_s + env["PATH_INFO"].to_s
    self.class.requests << path
    wait_for_release(path) if self.class.hold&.match?(path)
    return unreachable(env) if self.class.offline || self.class.drop&.match?(path)

    @app.call(env)
  end

  private

  HOLD_LIMIT = 20

  def wait_for_release(path)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + HOLD_LIMIT
    until self.class.released? || self.class.hold.nil?
      expire(path) if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.05
    end
  end

  def expire(path)
    self.class.hold = nil
    raise "#{path} was held for #{HOLD_LIMIT} seconds and never released"
  end

  def unreachable(env)
    raise "The test server must support full hijacking" unless env["rack.hijack"]

    env["rack.hijack"].call.close
    [ 200, {}, [] ]
  end
end
