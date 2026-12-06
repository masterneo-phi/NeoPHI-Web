# phi_host.rb -- NeoPHI web host + transfer gateway for old servers.
#
# One file, Ruby standard library only, Ruby 1.8.7 compatible.
# A single port serves both:
#   * static HTTP for the web client (dist/web files)
#   * WebSocket gateway to phi_dm servers (plain ws)
#
# Gateway: the web client connects to ws://<this host>/<dm-host>/<dm-port>
# and this process dials the DM over raw TCP. That is how server
# transfers (#ch-srv) to other people's DMs work from a browser:
# the client only ever talks to this gateway. A plain path "/"
# connects to the default --target instead.
# Safety: dialed ports are limited to --ports range (DM ports).
# --hosts a,b,c additionally limits dialed hosts (public bridge);
# omitted = any host, which server transfers (#ch-srv) rely on.
# --bind ADDR limits the listen address (e.g. 127.0.0.1 behind
# a TLS reverse proxy); omitted = 0.0.0.0 as before.
#
# Serve the page over http:// so the page may open ws://
# (an https page cannot). No TLS anywhere: traffic is plain.
#
# Usage:
#   ruby phi_host.rb --root DIR [--port PORT] [--bind ADDR]
#                    [--target HOST:PORT] [--ports A..B]
#                    [--hosts HOST,HOST,...]
# Defaults: port 8000, bind 0.0.0.0, target 127.0.0.1:20017,
# ports 20017..20099, hosts unrestricted.

require "socket"
require "thread"
require "digest/sha1"
require "base64"

GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

MIME = {
  ".html" => "text/html; charset=utf-8",
  ".js"   => "application/javascript",
  ".wasm" => "application/wasm",
  ".pck"  => "application/octet-stream",
  ".png"  => "image/png",
  ".jpg"  => "image/jpeg",
  ".ico"  => "image/x-icon",
  ".txt"  => "text/plain; charset=utf-8",
}

def log(msg)
  $stderr.puts("phi_host: #{msg}")
  $stderr.flush
end

# ---------------- shared request head ----------------

# Reads one HTTP request head. Returns
# [request_line, headers_hash, leftover] or nil.
def read_head(sock)
  data = ""
  until data.include?("\r\n\r\n")
    chunk = sock.recv(4096)
    return nil if chunk.nil? || chunk.empty?
    data += chunk
    return nil if data.length > 65536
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
  [lines[0] || "", headers, leftover || ""]
end

# ---------------- WebSocket ----------------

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
      if opcode == 0x8
        return nil
      elsif opcode == 0x9
        send_frame(0xA, data)
        next
      elsif opcode == 0xA
        next
      end
      payload += data
      return payload if fin
    end
  end

  def send_frame(opcode, data)
    n = data.length
    if n < 126
      head = [0x80 | opcode, n].pack("C*")
    elsif n < 65536
      head = [0x80 | opcode, 126, n].pack("CCn")
    else
      head = [0x80 | opcode, 127, n / 4294967296, n % 4294967296].pack("CCNN")
    end
    @send_lock.synchronize { @sock.write(head + data) }
  end
end

def ws_handle(sock, headers, leftover, target_host, target_port)
  accept = Base64.encode64(Digest::SHA1.digest(headers["sec-websocket-key"] + GUID)).strip
  sock.write("HTTP/1.1 101 Switching Protocols\r\n" \
             "Upgrade: websocket\r\n" \
             "Connection: Upgrade\r\n" \
             "Sec-WebSocket-Accept: #{accept}\r\n\r\n")
  ws = WSConn.new(sock, leftover)
  tcp = TCPSocket.new(target_host, target_port)
  log("ws -> #{target_host}:#{target_port}")
  Thread.new do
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
end

# ---------------- static HTTP ----------------

def http_handle(sock, request_line, root)
  method, raw_path = request_line.split(" ")
  if method != "GET" || raw_path.nil?
    sock.write("HTTP/1.0 405 Method Not Allowed\r\nContent-Length: 0\r\n\r\n")
    return
  end
  path = raw_path.split("?")[0]
  path = path.gsub(/%([0-9A-Fa-f]{2})/) { [$1].pack("H2") }
  path = "/index.html" if path == "/"
  full = File.expand_path(File.join(root, path))
  unless full == root || full.start_with?(root + File::SEPARATOR)
    sock.write("HTTP/1.0 403 Forbidden\r\nContent-Length: 0\r\n\r\n")
    return
  end
  unless File.file?(full)
    sock.write("HTTP/1.0 404 Not Found\r\nContent-Length: 0\r\n\r\n")
    return
  end
  ext = File.extname(full).downcase
  type = MIME[ext] || "application/octet-stream"
  size = File.size(full)
  cache = (ext == ".html" || ext == ".js") ? "Cache-Control: no-store\r\n" : ""
  sock.write("HTTP/1.0 200 OK\r\nContent-Type: #{type}\r\n" \
             "#{cache}Content-Length: #{size}\r\nConnection: close\r\n\r\n")
  File.open(full, "rb") do |f|
    while (chunk = f.read(65536))
      sock.write(chunk)
    end
  end
end

# ---------------- main ----------------

root = nil
port = 8000
bind_addr = "0.0.0.0"
hosts = nil
target_host = "127.0.0.1"
target_port = 20017
ports_lo = 20017
ports_hi = 20099
args = ARGV.dup
until args.empty?
  a = args.shift
  case a
  when "--root"   then root = args.shift
  when "--port"   then port = args.shift.to_i
  when "--bind"   then bind_addr = args.shift
  when "--hosts"
    hosts = (args.shift || "").split(",").map { |h| h.strip.downcase.sub(/\.\z/, "") }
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
if root.nil?
  $stderr.puts("usage: ruby phi_host.rb --root DIR [--port PORT] [--bind ADDR] [--target HOST:PORT] [--ports A..B] [--hosts HOST,HOST,...]")
  exit 1
end
root = File.expand_path(root)

server = TCPServer.new(bind_addr, port)
log("listening on #{bind_addr}:#{port} (http + ws gateway), root #{root}")
log("default target #{target_host}:#{target_port}, dial ports #{ports_lo}..#{ports_hi}")
log("dial hosts: #{(hosts.nil? ? 'any' : hosts.join(','))}")
loop do
  client = server.accept
  Thread.new(client) do |sock|
    begin
      head = read_head(sock)
      if head.nil?
        sock.close rescue nil
        next
      end
      request_line, headers, leftover = head
      if headers.key?("sec-websocket-key")
        # Gateway routing: /<dm-host>/<dm-port>, "/" = default.
        path = (request_line.split(" ")[1] || "/").split("?")[0]
        parts = path.split("/").reject { |s| s.empty? }
        th, tp = target_host, target_port
        if parts.length == 2
          cand_host = parts[0]
          cand_port = parts[1].to_i
          if cand_port >= ports_lo && cand_port <= ports_hi &&
             (hosts.nil? || hosts.include?(cand_host.downcase.sub(/\.\z/, "")))
            th, tp = cand_host, cand_port
          else
            log("rejected dial to #{cand_host}:#{cand_port} (port out of range or host not allowed)")
            sock.close rescue nil
            next
          end
        end
        ws_handle(sock, headers, leftover, th, tp)
      else
        http_handle(sock, request_line, root)
      end
    rescue => e
      log("error: #{e}")
    end
    begin
      sock.close
    rescue => e
    end
  end
end
