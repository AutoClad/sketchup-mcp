# frozen_string_literal: true

# Drives SU_MCP::Server's loop outside SketchUp, with stand-ins for the few
# SketchUp APIs it touches, and prints one JSON object of observations for
# tests/test_bridge_server.py to assert on. Plain Ruby, no gems.
#
# Usage: ruby tests/bridge_harness.rb su_mcp/su_mcp/main.rb

require 'socket'
require 'json'

module UI
  def self.start_timer(*) = 1
  def self.stop_timer(*) = nil
end

console = Object.new
def console.show; end
def console.write(msg)
  ($bridge_log ||= []) << msg
  # SketchUp's console window can pump the event loop while it is written
  # to; a test sets this to stand in for that.
  $on_console_write&.call(msg)
end
SKETCHUP_CONSOLE = console

def file_loaded?(*) = true
def file_loaded(*) = nil

# No Sketchup::Overlay, as in a SketchUp from before 2023: the lease badge
# then defines no overlay, and nothing here starts the badge.
module Sketchup
  class AppObserver; end
end
$LOADED_FEATURES << 'sketchup.rb'

# The server reads where it listens from the environment as it loads.
ENV.delete('SKETCHUP_MCP_BIND')
ENV.delete('SKETCHUP_MCP_PORT')

load ARGV.fetch(0)

# A small limit, so the oversized request is a small one.
SU_MCP::Server.send(:remove_const, :MAX_REQUEST_BYTES)
SU_MCP::Server.const_set(:MAX_REQUEST_BYTES, 4096)

# A port nothing listens on.
PORT = TCPServer.open('127.0.0.1', 0) { |s| s.addr[1] }
server = SU_MCP::Server.new
server.instance_variable_set(:@port, PORT)
server.start

def tick(server) = server.send(:tick)

def request(code, id: 1)
  "#{JSON.generate({ jsonrpc: '2.0', method: 'tools/call', id: id,
                     params: { name: 'eval_ruby', arguments: { code: code } } })}\n"
end

# Ticks until the client has a full reply line (or the deadline), reading as it goes.
def reply_for(server, client, within: 3)
  buffer = +''
  deadline = Time.now + within
  while Time.now < deadline
    tick(server)
    chunk = client.read_nonblock(65_536, exception: false)
    return buffer if chunk.nil? # closed
    buffer << chunk if chunk.is_a?(String)
    return buffer if buffer.include?("\n")

    sleep 0.02
  end
  buffer
end

# The reply's text, or nil if there's no whole reply.
def text_of(reply)
  reply.empty? ? nil : JSON.parse(reply).dig('result', 'content', 0, 'text')
rescue JSON::ParserError
  nil
end

# Reads past anything the server sent (an error reply, say) to see whether
# the connection has been closed.
def closed_by_server?(client)
  loop do
    chunk = client.read_nonblock(65_536, exception: false)
    return true if chunk.nil?
    return false if chunk == :wait_readable
  end
rescue StandardError
  true
end

def run_until(server, seconds)
  deadline = Time.now + seconds
  while Time.now < deadline
    tick(server)
    sleep 0.02
  end
end

def clients(server) = server.instance_variable_get(:@clients)

out = {}

# 1. A client that connects and says nothing must not hold up the next one,
#    and a client keeps its connection for further requests (the MCP server
#    sends a whole session's requests down one socket).
silent = TCPSocket.new('127.0.0.1', PORT)
good = TCPSocket.new('127.0.0.1', PORT)
good.write(request('6 * 7'))
out['served_while_silent_waits'] = text_of(reply_for(server, good))
good.write(request('2 + 3', id: 2))
out['second_request_on_same_socket'] = text_of(reply_for(server, good))

# 2. A client still sending is served once its request is complete.
slow = TCPSocket.new('127.0.0.1', PORT)
line = request('1 + 1')
line.each_char.each_slice(8) do |piece|
  slow.write(piece.join)
  run_until(server, 0.05)
end
out['slow_sender_served'] = text_of(reply_for(server, slow))

# 3. A syntax error in eval still gets an answer, and the socket stays usable.
broken = TCPSocket.new('127.0.0.1', PORT)
broken.write(request('def x('))
parsed = reply_for(server, broken).then { |r| r.empty? ? {} : JSON.parse(r) }
out['syntax_error_answered'] = !parsed['error'].nil?
broken.write(request(':ok', id: 3))
out['usable_after_syntax_error'] = text_of(reply_for(server, broken))

# 4. An oversized request is dropped.
big = TCPSocket.new('127.0.0.1', PORT)
big.write('x' * 10_000)
run_until(server, 0.3)
out['oversized_dropped'] = closed_by_server?(big)

# 5. A client reading a large reply slowly but steadily gets all of it. The
#    server writes a reply with a blocking write, so the tick that answers
#    doesn't return until the client has taken the lot: the client reads in
#    a thread of its own, as a real one reads in a process of its own. The
#    reply is larger than the kernel's buffers for a local connection, so
#    the write does have to wait for the reader.
steady = TCPSocket.new('127.0.0.1', PORT)
steady.write(request('"y" * 20_000_000'))
got = +''
reader = Thread.new do
  loop do
    chunk = steady.readpartial(262_144)
    got << chunk
    break if chunk.include?("\n")

    sleep 0.005
  end
rescue EOFError, IOError, SystemCallError
  nil
end
started = Time.now
tick(server) while reader.alive? && Time.now - started < 60
reader.join(5)
out['steady_reader_seconds'] = (Time.now - started).round(2)
out['steady_reader_got_whole_reply'] = (text_of(got)&.length == 20_000_000)

# 6. While a request is running (here, ticking the server itself, as a
#    nested event loop in SketchUp does), another client's tool call is
#    answered "busy" and not run, and server_status is answered.
other = TCPSocket.new('127.0.0.1', PORT)
$ran_inside = false
$nested_probe = lambda do
  other.write(request('$ran_inside = true', id: 10))
  busy = reply_for(server, other)
  other.write("#{JSON.generate({ jsonrpc: '2.0', method: 'tools/call', id: 11,
                                 params: { name: 'server_status', arguments: {} } })}\n")
  status = reply_for(server, other)
  [busy, status]
end
outer = TCPSocket.new('127.0.0.1', PORT)
outer.write(request('$nested = $nested_probe.call; :outer_done', id: 12))
out['outer_finished'] = text_of(reply_for(server, outer))
busy, status = $nested || ['', '']
out['nested_call_refused_busy'] = busy.empty? ? nil : JSON.parse(busy).dig('error', 'message').to_s.include?('busy')
out['nested_call_not_run'] = !$ran_inside
out['status_answered_while_busy'] = status.empty? ? nil : text_of(status).to_s.include?('in flight')

# 6a. A result that can't be written as JSON is answered as an error, and
#     the client keeps its connection.
odd = TCPSocket.new('127.0.0.1', PORT)
odd.write(request('"\\xFF".dup.force_encoding("UTF-8")', id: 30))
unwritable = reply_for(server, odd)
out['unwritable_result_answered_as_error'] =
  unwritable.empty? ? nil : JSON.parse(unwritable).key?('error') || JSON.parse(unwritable).dig('result', 'isError')
odd.write(request(':still_here', id: 31))
out['client_kept_after_unwritable_result'] = text_of(reply_for(server, odd))
odd.close

# 6b. A client that has its reply may send its next request at once, and the
#     server may tick again while it is still writing to the console about
#     the last one (the console's window pumps the event loop on Windows).
#     That next request is run, not refused as busy.
first = TCPSocket.new('127.0.0.1', PORT)
second = TCPSocket.new('127.0.0.1', PORT)
run_until(server, 0.1)
$after_reply = nil
$on_console_write = lambda do |msg|
  next unless msg.include?('Response sent') && $after_reply.nil?

  $after_reply = :asking
  second.write(request(':second_ran', id: 21))
  $after_reply = reply_for(server, second)
end
first.write(request(':first_ran', id: 20))
out['first_of_two_served'] = text_of(reply_for(server, first))
$on_console_write = nil
answer = $after_reply.is_a?(String) && !$after_reply.empty? ? JSON.parse($after_reply) : {}
out['request_right_after_a_reply_refused_busy'] = answer.dig('error', 'message').to_s.include?('busy')
out['request_right_after_a_reply_served'] = answer['error'] ? nil : text_of($after_reply)
[first, second].each { |s| s.close rescue nil }

# 7. Clients that hang up are let go: one request per connection, with the
#    connection closed once the reply has come, leaves nothing behind.
[silent, good, slow, broken, big, steady, other, outer].each { |s| s.close rescue nil }
once = TCPSocket.new('127.0.0.1', PORT)
once.write(request('"once"'))
out['one_shot_served'] = text_of(reply_for(server, once))
once.close
run_until(server, 0.3)
out['clients_left'] = clients(server).size
server.stop
puts JSON.generate(out)
