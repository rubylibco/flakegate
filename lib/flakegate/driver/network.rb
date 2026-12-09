# typed: true
# frozen_string_literal: true

require "socket"

module Flakegate
  module Driver
    # Network notes the hosts a test connects to that are not this machine or
    # its private network (where CI's database and cache services are). A
    # test that talks to a real service fails whenever the service or the
    # network does, and network problems are the main cause of flaky tests
    # failing together (Parry et al., "Systemic Flakiness", EASE 2025).
    # Connections a library such as WebMock or VCR answers never reach a
    # socket, so they are not noted.
    module Network
      class << self
        def start
          @hosts = {}
          require_relative "network_hooks"
          @on = true
        end

        # stop ends noting and returns the hosts noted, as "host:port".
        def stop
          @on = false
          (@hosts || {}).keys
        end

        def note(host, port)
          return unless @on

          name = host.to_s
          return if name.empty? || local?(name)

          @hosts["#{name}:#{port}"] = true
        end

        private

        def local?(host)
          @local ||= {}
          return @local[host] if @local.key?(host)

          @local[host] = begin
            addrs = Addrinfo.getaddrinfo(host, nil, nil, :STREAM)
            !addrs.empty? && addrs.all? { |a| a.ipv4_loopback? || a.ipv6_loopback? || a.ipv4_private? || a.ipv6_linklocal? || a.ipv6_unique_local? }
          rescue SocketError, SystemCallError
            false # it does not resolve: not this machine's, and the test depends on DNS
          end
        end
      end
    end
  end
end
