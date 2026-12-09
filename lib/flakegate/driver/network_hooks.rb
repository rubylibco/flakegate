# typed: false
# frozen_string_literal: true

# Loaded by network.rb when a run first notes connections: it wraps Ruby's
# socket constructors, whose many signatures the drivers have no RBI for.

# FlakegateTCPSocketNote notes TCPSocket.new and .open, which Net::HTTP uses.
module FlakegateTCPSocketNote
  def new(host, port, *rest, &block)
    Flakegate::Driver::Network.note(host, port)
    super
  end

  def open(host, port, *rest, &block)
    Flakegate::Driver::Network.note(host, port)
    super
  end

  # Keywords (connect_timeout:) pass on as keywords; Ruby 2.6 needs nothing.
  %i[new open].each { |m| ruby2_keywords(m) } if respond_to?(:ruby2_keywords, true)
end
TCPSocket.singleton_class.prepend(FlakegateTCPSocketNote)

# FlakegateSocketNote notes Socket#connect, which Socket.tcp uses.
module FlakegateSocketNote
  def connect(addr)
    info = addr.is_a?(Addrinfo) ? addr : (Addrinfo.new(addr) rescue nil) # rubocop:disable Style/RescueModifier
    Flakegate::Driver::Network.note(info.ip_address, info.ip_port) if info&.ip?
    super
  end
end
Socket.prepend(FlakegateSocketNote)
