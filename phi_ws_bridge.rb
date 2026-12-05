# phi_ws_bridge.rb -- WebSocket -> TCP bridge for phi_dm.
#
# Ruby standard library only, written for old environments
# (Ruby 1.8.7 / FreeBSD 8 era). It serves PLAIN ws:// only:
# old OpenSSL (0.9.8) cannot do TLS 1.2, so terminate TLS in
# front of this bridge (e.g. Cloudflare) or serve the client
# page over http://.
#
# Usage:
#   ruby phi_ws_bridge.rb [--listen PORT] [--target HOST:PORT]
# Defaults: listen 20017-side bridge port 8080, target 127.0.0.1:20017.

require "socket"
require "digest/sha1"
require "base64"

GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

def log(msg)
  $stderr.puts("phi_ws_bridge: #{msg}")
  $stderr.flush
end

class WSConn
  def initialize(sock, initial)
    @sock = sock
    @buf = initial || ""
    @send_lock = Mutex.new
  end

  def read_exact(n)
    while @buf.length < n
      chunk = @sock.recv(65536)
      raise "websocket closed" if chunk.nil? || chunk.empty?
      @buf += chunk
    end
    out = @buf[0, n]
    @buf = @buf[n, @buf.length - n] || ""
    out
  end

  # Returns one message payload, or nil on close.
  def read_message
    payload = ""
    loop do
      hdr = read_exact(2).unpack("C*")
      fin = (hdr[0] & 0x80) != 0
      opcode = hdr[0] & 0x0F
      masked = (hdr[1] & 0x80) != 0
      length = hdr[1] & 0x7F
      if length == 126
        length = read_exact(2).unpack("n")[0]
      elsif length == 127
        hi, lo = read_exact(8).unpack("NN")
        length = hi * 4294967296 + lo
      end
      mask = masked ? read_exact(4).unpack("C*") : nil
      data = length > 0 ? read_exact(length) : ""
      if mask
        bytes = data.unpack("C*")
        bytes.each_index { |i| bytes[i] = bytes[i] ^ mask[i % 4] }
        data = bytes.pack("C*")
      end
      if opcode == 0x8 # close
        return nil
      elsif opcode == 0x9 # ping -> pong
        send_frame(0xA, data)
        next
      elsif opcode == 0xA # pong
        next
      end
      payload += data
      return payload if fin
    end
  end

  def send_frame(opcode, data)
    n = data.length
    hdr = [0x80 | opcode]
    if n < 126
      hdr << n
      head = hdr.pack("C*")
    elsif n < 65536
      head = [0x80 | opcode, 126, n].pack("CCn")
    else
      head = [0x80 | opcode, 127, n / 4294967296, n % 4294967296].pack("CCNN")
    end
    @send_lock.synchronize { @sock.write(head + data) }
  end
end

def read_http_request(sock)
  data = ""
  until data.include?("\r\n\r\n")
    chunk = sock.recv(4096)
    return [nil, "", ""] if chunk.nil? || chunk.empty?
    data += chunk
    return [nil, "", ""] if data.length > 65536
  end
  head, leftover = data.split("\r\n\r\n", 2)
  lines = head.split("\r\n")
  headers = {}
  lines[1, lines.length - 1].each do |line|
    if line.include?(":")
      k, v = line.split(":", 2)
      headers[k.strip.downcase] = v.strip
    end
  end
  [headers, leftover || "", lines[0] || ""]
end

def handle_client(sock, addr, target_host, target_port, ports_lo, ports_hi)
  headers, leftover, request_line = read_http_request(sock)
  if headers.nil? || !headers.key?("sec-websocket-key")
    sock.close rescue nil
    return
  end
  # Gateway routing: /<dm-host>/<dm-port>, "/" = default target.
  path = (request_line.split(" ")[1] || "/").split("?")[0]
  parts = path.split("/").reject { |s| s.empty? }
  if parts.length == 2
    cand_port = parts[1].to_i
    if cand_port >= ports_lo && cand_port <= ports_hi
      target_host = parts[0]
      target_port = cand_port
    else
      log("rejected dial to #{parts[0]}:#{cand_port} (port out of range)")
      sock.close rescue nil
      return
    end
  end
  accept = Base64.encode64(Digest::SHA1.digest(headers["sec-websocket-key"] + GUID)).strip
  sock.write("HTTP/1.1 101 Switching Protocols\r\n" \
             "Upgrade: websocket\r\n" \
             "Connection: Upgrade\r\n" \
             "Sec-WebSocket-Accept: #{accept}\r\n\r\n")
  ws = WSConn.new(sock, leftover)
  tcp = TCPSocket.new(target_host, target_port)
  log("connected #{addr} -> #{target_host}:#{target_port}")
  t = Thread.new do
    begin
      loop do
        data = tcp.recv(65536)
        break if data.nil? || data.empty?
        ws.send_frame(0x2, data)
      end
    rescue => e
    end
    begin
      sock.close
    rescue => e
    end
  end
  begin
    loop do
      msg = ws.read_message
      break if msg.nil?
      tcp.write(msg) unless msg.empty?
    end
  rescue => e
  end
  begin
    tcp.close
  rescue => e
  end
  log("closed #{addr}")
end

listen = 8080
target_host = "127.0.0.1"
target_port = 20017
ports_lo = 20017
ports_hi = 20099
args = ARGV.dup
until args.empty?
  a = args.shift
  case a
  when "--listen"
    listen = args.shift.to_i
  when "--target"
    h, p = args.shift.split(":")
    target_host = h
    target_port = p.to_i
  when "--ports"
    lo, hi = args.shift.split("..")
    ports_lo = lo.to_i
    ports_hi = hi.to_i
  end
end

server = TCPServer.new("0.0.0.0", listen)
log("listening on #{listen} (ws) -> #{target_host}:#{target_port}, dial ports #{ports_lo}..#{ports_hi}")
loop do
  client = server.accept
  peer = client.peeraddr[3] rescue "?"
  Thread.new(client) { |c| handle_client(c, peer, target_host, target_port, ports_lo, ports_hi) }
end
