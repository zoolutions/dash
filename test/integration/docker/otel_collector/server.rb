require "socket"
require "fileutils"

dir = "/tmp/otel"
FileUtils.mkdir_p(dir)

server = TCPServer.new("0.0.0.0", 4318)

# Keep-alive, like a real collector: the shipper sends one flush's batches over one
# connection and closes it when done. Closing after each response without a
# `Connection: close` raced the next batch onto a dying socket, which the shipper
# could not retry (a POST) and dropped (#239).
loop do
  Thread.start(server.accept) do |client|
    while client.gets
      content_length = 0
      while (line = client.gets) && line != "\r\n"
        content_length = $1.to_i if line =~ /^Content-Length:\s*(\d+)/i
      end

      body = content_length > 0 ? client.read(content_length) : nil

      if body && !body.empty?
        File.write("#{dir}/#{Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond)}.json", body)
      end

      client.print "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"
    end
  ensure
    client.close
  end
end
