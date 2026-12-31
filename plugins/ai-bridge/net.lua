-- 本机 HTTP 桥的套接字层。只用 ws2_32 的非阻塞调用，每次 tick 做常数级工作后立刻返回，
-- 让插件消息泵保持应答：桥需要随时收请求，宿主没有可等待的套接字句柄，只能按固定间隔轮询。
local ffi = require "ffi"

ffi.cdef [[
typedef struct { uint16_t family; uint16_t port; uint8_t addr[4]; uint8_t zero[8]; } island_sockaddr_in;
typedef struct { uint32_t count; uintptr_t items[64]; } island_fd_set;
typedef struct { int32_t sec; int32_t usec; } island_timeval;
typedef struct { uint16_t version; uint16_t high; uint16_t max_sockets; uint16_t max_udp;
                 char *vendor; char description[257]; char status[129]; } island_wsadata;
uintptr_t socket(int af, int type, int protocol);
int bind(uintptr_t s, const void *name, int namelen);
int listen(uintptr_t s, int backlog);
uintptr_t accept(uintptr_t s, void *address, int *address_length);
int recv(uintptr_t s, void *buf, int len, int flags);
int send(uintptr_t s, const void *buf, int len, int flags);
int closesocket(uintptr_t s);
int ioctlsocket(uintptr_t s, uint32_t command, uint32_t *value);
int select(int count, void *read, void *write, void *except, const void *timeout);
uint16_t htons(uint16_t value);
int32_t WSAStartup(uint16_t version, island_wsadata *data);
int WSACleanup(void);
int32_t WSAGetLastError(void);
]]

local ws2 = ffi.load("ws2_32")

local INVALID = ffi.cast("uintptr_t", -1)
local WOULD_BLOCK = 10035
local FIONBIO = 0x8004667E

local MAX_CONNECTIONS = 12
local MAX_BUFFER = 131072
local IDLE_MS = 4000
local READ_CHUNK = 8192

local REASONS = {
    [200] = "OK", [400] = "Bad Request", [401] = "Unauthorized", [404] = "Not Found",
    [405] = "Method Not Allowed", [408] = "Request Timeout", [409] = "Conflict", [413] = "Payload Too Large",
    [429] = "Too Many Requests", [500] = "Internal Server Error",
    [501] = "Not Implemented", [503] = "Service Unavailable",
}

local M = {}
local Server = {}
Server.__index = Server

local function fail_reason(reason)
    if reason == "too_large" then return 413 end
    if reason == "unsupported" then return 501 end
    return 400
end

local function write_all(conn, data)
    local sent = 0
    local total = #data
    for _ = 1, 16 do
        local count = ws2.send(conn.sock, data:sub(sent + 1), total - sent, 0)
        if count <= 0 then return false end
        sent = sent + count
        if sent >= total then return true end
    end
    return false
end

function Server:reply(conn, status, body)
    local head = string.format(
        "HTTP/1.1 %d %s\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: %d\r\n" ..
        "Connection: close\r\nCache-Control: no-store\r\n\r\n", status, REASONS[status] or "OK", #body)
    if not write_all(conn, head .. body) then self.on_error("响应发送失败") end
end

function Server:drop(index)
    local conn = self.conns[index]
    if not conn then return end
    ws2.closesocket(conn.sock)
    table.remove(self.conns, index)
end

function Server:close()
    for index = #self.conns, 1, -1 do self:drop(index) end
    if self.sock ~= nil and self.sock ~= INVALID then ws2.closesocket(self.sock) end
    self.sock = INVALID
    if self.started then ws2.WSACleanup() end
    self.started = false
end

local function ready(set, sock)
    for index = 0, tonumber(set.count) - 1 do
        if set.items[index] == sock then return true end
    end
    return false
end

function Server:accept_new()
    for _ = 1, 4 do
        local sock = ws2.accept(self.sock, nil, nil)
        if sock == INVALID then
            local err = ws2.WSAGetLastError()
            if err ~= WOULD_BLOCK then error("accept: " .. err) end
            return
        end
        if #self.conns >= MAX_CONNECTIONS then
            ws2.closesocket(sock)
        elseif ws2.ioctlsocket(sock, FIONBIO, ffi.new("uint32_t[1]", 1)) ~= 0 then
            ws2.closesocket(sock)
            error("无法设置非阻塞连接")
        else
            self.conns[#self.conns + 1] = { sock = sock, buf = "", opened = self.now }
        end
    end
end

-- 读一批数据；对端关闭或出错返回 false。
function Server:drain(conn)
    local buf = ffi.new("uint8_t[?]", READ_CHUNK)
    for _ = 1, 4 do
        local count = ws2.recv(conn.sock, buf, READ_CHUNK, 0)
        if count == 0 then return false end
        if count < 0 then return ws2.WSAGetLastError() == WOULD_BLOCK end
        conn.buf = conn.buf .. ffi.string(buf, count)
        if #conn.buf > MAX_BUFFER then return false end
        if count < READ_CHUNK then return true end
    end
    return true
end

function Server:tick(now)
    self.now = now
    local set = ffi.new("island_fd_set")
    local used = 1
    set.items[0] = self.sock
    for index, conn in ipairs(self.conns) do
        if index < 64 then
            set.items[used] = conn.sock
            used = used + 1
        end
    end
    set.count = used
    local timeout = ffi.new("island_timeval")
    timeout.sec, timeout.usec = 0, 0
    if ws2.select(0, set, nil, nil, timeout) < 0 then error("select: " .. ws2.WSAGetLastError()) end
    if ready(set, self.sock) then self:accept_new() end
    local index = 1
    while index <= #self.conns do
        local conn = self.conns[index]
        if now - conn.opened > IDLE_MS then
            self:reply(conn, 408, '{"error":"timeout"}')
            self:drop(index)
        elseif ready(set, conn.sock) then
            if not self:drain(conn) then
                self:drop(index)
            else
                local request, reason = self.parse(conn.buf)
                if request then
                    self:serve(conn, request)
                    self:drop(index)
                elseif reason ~= "incomplete" then
                    self:reply(conn, fail_reason(reason), '{"error":"bad_request"}')
                    self:drop(index)
                else
                    index = index + 1
                end
            end
        else
            index = index + 1
        end
    end
end

function Server:serve(conn, request)
    local ok, status, body = pcall(self.route, request)
    if not ok or type(status) ~= "number" or type(body) ~= "string" then
        self:reply(conn, 500, '{"error":"route_failed"}')
        if self.on_error then self.on_error(tostring(status)) end
        return
    end
    self:reply(conn, status, body)
end

function M.start(opts)
    local data = ffi.new("island_wsadata")
    if ws2.WSAStartup(0x0202, data) ~= 0 then return nil, "wsa" end
    local sock = ws2.socket(2, 1, 6) -- AF_INET, SOCK_STREAM, IPPROTO_TCP
    if sock == INVALID then
        ws2.WSACleanup()
        return nil, "socket"
    end
    -- 不复用其他进程的监听端口，端口已占用时明确报告绑定失败。
    local address = ffi.new("island_sockaddr_in")
    address.family = 2
    address.port = ws2.htons(opts.port)
    local loopback = opts.host == nil or opts.host == "127.0.0.1"
    address.addr[0] = loopback and 127 or 0
    address.addr[1], address.addr[2] = 0, 0
    address.addr[3] = loopback and 1 or 0
    if ws2.bind(sock, address, ffi.sizeof(address)) ~= 0 then
        ws2.closesocket(sock)
        ws2.WSACleanup()
        return nil, "bind"
    end
    if ws2.listen(sock, 16) ~= 0 then
        ws2.closesocket(sock)
        ws2.WSACleanup()
        return nil, "listen"
    end
    if ws2.ioctlsocket(sock, FIONBIO, ffi.new("uint32_t[1]", 1)) ~= 0 then
        ws2.closesocket(sock)
        ws2.WSACleanup()
        return nil, "无法设置非阻塞监听"
    end
    local server = setmetatable({
        sock = sock, conns = {}, started = true, now = 0,
        route = opts.route, parse = opts.parse, on_error = opts.on_error,
        port = opts.port, host = loopback and "127.0.0.1" or "0.0.0.0",
    }, Server)
    return server
end

return M
