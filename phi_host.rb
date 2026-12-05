# phi_host.rb -- NeoPHI web client host for very old servers.
#
# One file, Ruby standard library only, Ruby 1.8.7 compatible:
#   * static HTTP server for the web client (dist/web files)
#   * WebSocket -> TCP bridge to phi_dm (plain ws)
# Serve the page over http:// so the page may open ws://
# (an https page cannot). No TLS anywhere: traffic is plain.
#
# Usage:
#   ruby phi_host.rb --root DIR [--http PORT] [--ws PORT]
#                    [--target HOST:PORT]
# Defaults: http 8000, ws 8080, target 127.0.0.1:20017.

require "socket"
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

# ---------------- WebSocket bridge ----------------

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

def ws_read_http_request(sock)
  data = ""
  until data.include?("\r\n\r\n")
    chunk = sock.recv(4096)
    return [nil, ""] if chunk.nil? || chunk.empty?
    data += chunk
    return [nil, ""] if data.length > 65536
  end
  head, leftover = data.split("\r\n\r\n", 2)
  headers = {}
  lines = head.split("\r\n")
  lines[1, lines.length - 1].each do |line|
    if line.include?(":")
      k, v = line.split(":", 2)
      headers[k.strip.downcase] = v.strip
    end
  end
  [headers, leftover || ""]
end

def ws_handle_client(sock, target_host, target_port)
  headers, leftover = ws_read_http_request(sock)
  if headers.nil? || !headers.key?("sec-websocket-key")
    sock.close rescue nil
    return
  end
  accept = Base64.encode64(Digest::SHA1.digest(headers["sec-websocket-key"] + GUID)).strip
  sock.write("HTTP/1.1 101 Switching Protocols\r\n" \
             "Upgrade: websocket\r\n" \
             "Connection: Upgrade\r\n" \
             "Sec-WebSocket-Accept: #{accept}\r\n\r\n")
  ws = WSConn.new(sock, leftover)
  tcp = TCPSocket.new(target_host, target_port)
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

def ws_server(listen, target_host, target_port)
  server = TCPServer.new("0.0.0.0", listen)
  log("ws bridge on #{listen} -> #{target_host}:#{target_port}")
  loop do
    client = server.accept
    Thread.new(client) { |c| ws_handle_client(c, target_host, target_port) }
  end
end

# ---------------- Static HTTP server ----------------

def http_handle_client(sock, root)
  request = ""
  until request.include?("\r\n")
    chunk = sock.recv(4096)
    break if chunk.nil? || chunk.empty?
    request += chunk
  end
  line = request.split("\r\n")[0] || ""
  method, raw_path = line.split(" ")
  if method != "GET" || raw_path.nil?
    sock.write("HTTP/1.0 405 Method Not Allowed\r\nContent-Length: 0\r\n\r\n")
    sock.close rescue nil
    return
  end
  path = raw_path.split("?")[0]
  path = path.gsub(/%([0-9A-Fa-f]{2})/) { [$1].pack("H2") }
  path = "/index.html" if path == "/"
  full = File.expand_path(File.join(root, path))
  unless full == root || full.start_with?(root + File::SEPARATOR)
    sock.write("HTTP/1.0 403 Forbidden\r\nContent-Length: 0\r\n\r\n")
    sock.close rescue nil
    return
  end
  unless File.file?(full)
    sock.write("HTTP/1.0 404 Not Found\r\nContent-Length: 0\r\n\r\n")
    sock.close rescue nil
    return
  end
  ext = File.extname(full).downcase
  type = MIME[ext] || "application/octet-stream"
  size = File.size(full)
  sock.write("HTTP/1.0 200 OK\r\nContent-Type: #{type}\r\n" \
             "Content-Length: #{size}\r\nConnection: close\r\n\r\n")
  File.open(full, "rb") do |f|
    while (chunk = f.read(65536))
      sock.write(chunk)
    end
  end
  sock.close rescue nil
end

def http_server(listen, root)
  server = TCPServer.new("0.0.0.0", listen)
  log("http on #{listen}, root #{root}")
  loop do
    client = server.accept
    Thread.new(client) { |c| http_handle_client(c, root) }
  end
end

# ---------------- main ----------------

root = nil
http_port = 8000
ws_port = 8080
target_host = "127.0.0.1"
target_port = 20017
args = ARGV.dup
until args.empty?
  a = args.shift
  case a
  when "--root"   then root = args.shift
  when "--http"   then http_port = args.shift.to_i
  when "--ws"     then ws_port = args.shift.to_i
  when "--target"
    h, p = args.shift.split(":")
    target_host = h
    target_port = p.to_i
  end
end
if root.nil?
  $stderr.puts("usage: ruby phi_host.rb --root DIR [--http PORT] [--ws PORT] [--target HOST:PORT]")
  exit 1
end
root = File.expand_path(root)

Thread.new { ws_server(ws_port, target_host, target_port) }
http_server(http_port, root)
