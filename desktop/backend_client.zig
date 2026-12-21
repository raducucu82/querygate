const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const connection = @import("connection_preview.zig");
const activity = @import("activity_state.zig");

/// Subprocess supervisor and framed-JSON client for the QueryGate backend.
///
/// The backend is a Python process driven over newline-delimited JSON on its
/// inherited stdin/stdout (stderr carries diagnostics only). Requests carry a
/// monotonically increasing `id`; responses and errors echo that id; a single
/// unsolicited `ready` event signals the process is up. See backend/querygate.
///
/// The password is never logged and appears only inside `connection.test` /
/// `connection.set` params on the pipe (R14). The persistent MCP API key
/// appears only inside `mcp.start` params on the pipe. `backend_client.zig`
/// is std-only.

pub const Status = enum {
    starting,
    ready,
    occupied,
    launch_failed,
    startup_timeout,
    protocol_failed,
    backend_exited,
    stopped,
    stop_failed,
};

/// A status from which a close request can proceed: the backend is already
/// done, so there is nothing left to shut down.
pub fn isTerminal(state: Status) bool {
    return state == .stopped or state == .backend_exited;
}

/// `<exe_dir>\backend\querygate-backend.exe` (caller frees).
pub fn sidecarPath(alloc: Allocator, exe_dir: []const u8) ![]u8 {
    return std.fs.path.join(alloc, &.{ exe_dir, "backend", "querygate-backend.exe" });
}

pub const TestResult = enum { ok, connect_failed, auth_failed };

pub const McpInfo = struct {
    /// Borrowed from the owning `Client`; do not free.
    token: []u8,
    port: u16,
};

pub const FrameKind = enum { event, response, failure, invalid };

/// A classified protocol frame. String fields borrow from the parsed `Value`
/// they were inspected from and are valid only for that value's lifetime.
pub const Frame = struct {
    kind: FrameKind = .invalid,
    id: ?u32 = null,
    event: ?[]const u8 = null,
    ok: ?bool = null,
    token: ?[]const u8 = null,
    port: ?u16 = null,
    code: ?[]const u8 = null,
    message: ?[]const u8 = null,
};

pub const Params = union(enum) {
    none,
    connection: struct {
        host: []const u8,
        port: u16,
        database: []const u8,
        username: []const u8,
        password: []const u8,
    },
    mcp_start: struct {
        port: u16,
        token: []const u8,
    },
};

// -- Pure, testable frame helpers ---------------------------------------

/// Parses one JSON line into a value tree. Caller deinits the result.
pub fn parseFrame(alloc: Allocator, line: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, alloc, line, .{});
}

/// Serializes a protocol request frame (no trailing newline) to caller-owned
/// memory.
pub fn encodeFrame(alloc: Allocator, id: u32, method: []const u8, params: Params) ![]u8 {
    var out = std.Io.Writer.Allocating.init(alloc);
    defer out.deinit();
    var j = std.json.Stringify{ .writer = &out.writer, .options = .{} };
    try j.beginObject();
    try j.objectField("v");
    try j.write(@as(u32, 1));
    try j.objectField("id");
    try j.write(id);
    try j.objectField("method");
    try j.write(method);
    try j.objectField("params");
    switch (params) {
        .none => {
            try j.beginObject();
            try j.endObject();
        },
        .connection => |c| {
            try j.beginObject();
            try j.objectField("host");
            try j.write(c.host);
            try j.objectField("port");
            try j.write(c.port);
            try j.objectField("database");
            try j.write(c.database);
            try j.objectField("username");
            try j.write(c.username);
            try j.objectField("password");
            try j.write(c.password);
            try j.endObject();
        },
        .mcp_start => |m| {
            try j.beginObject();
            try j.objectField("port");
            try j.write(m.port);
            try j.objectField("token");
            try j.write(m.token);
            try j.endObject();
        },
    }
    try j.endObject();
    return try alloc.dupe(u8, out.written());
}

/// Classifies a parsed frame value and extracts its fields (borrowed).
pub fn inspectFrame(value: std.json.Value) Frame {
    var frame = Frame{};
    switch (value) {
        .object => |obj| {
            if (obj.get("id")) |id| frame.id = integerToU32(id);
            if (obj.get("event")) |ev| {
                frame.kind = .event;
                if (ev == .string) frame.event = ev.string;
            } else if (obj.get("error")) |err| {
                frame.kind = .failure;
                if (err == .object) {
                    if (err.object.get("code")) |code| {
                        if (code == .string) frame.code = code.string;
                    }
                    if (err.object.get("message")) |msg| {
                        if (msg == .string) frame.message = msg.string;
                    }
                }
            } else if (obj.get("result")) |res| {
                frame.kind = .response;
                if (res == .object) {
                    if (res.object.get("ok")) |ok| {
                        if (ok == .bool) frame.ok = ok.bool;
                    }
                    if (res.object.get("token")) |tok| {
                        if (tok == .string) frame.token = tok.string;
                    }
                    if (res.object.get("port")) |p| frame.port = integerToU16(p);
                }
            }
        },
        else => {},
    }
    return frame;
}

fn integerToU32(v: std.json.Value) ?u32 {
    return switch (v) {
        .integer => |i| if (i >= 0 and i <= std.math.maxInt(u32)) @intCast(i) else null,
        else => null,
    };
}

fn integerToU16(v: std.json.Value) ?u16 {
    return switch (v) {
        .integer => |i| if (i >= 0 and i <= std.math.maxInt(u16)) @intCast(i) else null,
        else => null,
    };
}

/// Parses an unsolicited `activity` frame's `data` object into an `Activity`.
///
/// Reads from the whole frame value (whose top level is the `{"v":1,...}`
/// object), not from a `Frame`. Required fields are `at` (integer),
/// `outcome` ("completed"/"rejected"), and `duration_ms` (non-negative
/// integer); missing or mistyped required fields yield null. A negative `at`
/// timestamp is rejected as malformed (age math treats timestamps as
/// non-negative epoch milliseconds). `row_count`,
/// `truncated`, and `reason_code` default to `0`/`false`/`null`. Legacy
/// frames without `operation` represent SQL queries.
pub fn parseActivity(value: std.json.Value) ?activity.Activity {
    const frame_obj = switch (value) {
        .object => |o| o,
        else => return null,
    };
    const data = frame_obj.get("data") orelse return null;
    const data_obj = switch (data) {
        .object => |o| o,
        else => return null,
    };

    const at = data_obj.get("at") orelse return null;
    const at_ms: i64 = switch (at) {
        .integer => |i| i,
        else => return null,
    };
    if (at_ms < 0) return null;

    const operation: activity.Operation = if (data_obj.get("operation")) |op|
        switch (op) {
            .string => |name| std.meta.stringToEnum(activity.Operation, name) orelse return null,
            else => return null,
        }
    else
        .query;

    const outcome_val = data_obj.get("outcome") orelse return null;
    const outcome: activity.Outcome = switch (outcome_val) {
        .string => |s| if (std.mem.eql(u8, s, "completed"))
            .completed
        else if (std.mem.eql(u8, s, "rejected"))
            .rejected
        else
            return null,
        else => return null,
    };

    const duration_val = data_obj.get("duration_ms") orelse return null;
    const duration_ms: u32 = integerToU32(duration_val) orelse return null;

    var reason: ?activity.Reason = null;
    if (data_obj.get("reason_code")) |rc| {
        if (rc == .string) reason = activity.reasonFromCode(rc.string);
    }

    var row_count: u32 = 0;
    if (data_obj.get("row_count")) |rv| {
        row_count = integerToU32(rv) orelse return null;
    }

    var truncated: bool = false;
    if (data_obj.get("truncated")) |tv| {
        switch (tv) {
            .bool => |b| truncated = b,
            else => return null,
        }
    }

    var entry: activity.Activity = .{
        .at_ms = at_ms,
        .operation = operation,
        .outcome = outcome,
        .reason = reason,
        .duration_ms = duration_ms,
        .row_count = row_count,
        .truncated = truncated,
    };
    if (operation == .query) {
        if (data_obj.get("sql")) |preview| {
            if (preview == .string and preview.string.len <= entry.sql.len and
                std.unicode.utf8ValidateSlice(preview.string))
            {
                @memcpy(entry.sql[0..preview.string.len], preview.string);
                entry.sql_len = @intCast(preview.string.len);
                if (data_obj.get("sql_truncated")) |flag| {
                    if (flag == .bool) entry.sql_truncated = flag.bool;
                }
            }
        }
    }
    return entry;
}

/// Applies an incoming frame to the status machine. Returns true when the
/// status changed. Only the startup `ready` event is a transition here.
pub fn applyFrame(status: *Status, frame: Frame) bool {
    if (frame.kind == .event) {
        const event = frame.event orelse return false;
        if (std.mem.eql(u8, event, "ready")) {
            if (status.* == .starting) {
                status.* = .ready;
                return true;
            }
        }
    }
    return false;
}

// -- Pending-request correlator -----------------------------------------

pub const max_pending = 8;

/// Fixed-capacity registry of in-flight request ids, correlated by id.
pub const Pending = struct {
    entries: [max_pending]u32 = @splat(0),
    count: usize = 0,

    pub fn enqueue(self: *Pending, id: u32) bool {
        if (id == 0) return false;
        for (self.entries[0..self.count]) |existing| {
            if (existing == id) return false;
        }
        if (self.count >= max_pending) return false;
        self.entries[self.count] = id;
        self.count += 1;
        return true;
    }

    /// Removes and reports whether `id` was pending.
    pub fn resolve(self: *Pending, id: u32) bool {
        for (self.entries[0..self.count], 0..) |entry, i| {
            if (entry == id) {
                const tail = self.count - i - 1;
                if (tail > 0) {
                    std.mem.copyForwards(u32, self.entries[i..][0..tail], self.entries[i + 1 ..][0..tail]);
                }
                self.count -= 1;
                return true;
            }
        }
        return false;
    }

    pub fn remove(self: *Pending, id: u32) void {
        _ = self.resolve(id);
    }
};

// -- Error classification ------------------------------------------------

const ErrorCode = enum {
    auth_failed,
    connect_failed,
    no_connection,
    port_occupied,
    invalid_request,
    frame_too_large,
    internal,
    unknown,
};

fn errorCodeOf(code: ?[]const u8) ErrorCode {
    const c = code orelse return .unknown;
    if (std.mem.eql(u8, c, "AUTH_FAILED")) return .auth_failed;
    if (std.mem.eql(u8, c, "CONNECT_FAILED")) return .connect_failed;
    if (std.mem.eql(u8, c, "NO_CONNECTION")) return .no_connection;
    if (std.mem.eql(u8, c, "PORT_OCCUPIED")) return .port_occupied;
    if (std.mem.eql(u8, c, "INVALID_REQUEST")) return .invalid_request;
    if (std.mem.eql(u8, c, "FRAME_TOO_LARGE")) return .frame_too_large;
    if (std.mem.eql(u8, c, "INTERNAL")) return .internal;
    return .unknown;
}

const Resolved = struct {
    ok: bool = false,
    error_code: ?ErrorCode = null,
    token: ?[]u8 = null,
    port: ?u16 = null,

    fn deinit(self: *Resolved, alloc: Allocator) void {
        if (self.token) |t| alloc.free(t);
        self.token = null;
    }
};

const startup_timeout_ms: i64 = 15_000;
const default_timeout_ms: i64 = 10_000;
const test_timeout_ms: i64 = 30_000;
const poll_sleep_ms: i64 = 5;

// -- Client --------------------------------------------------------------

pub const Client = struct {
    alloc: Allocator,
    io: Io,
    python: ?[]u8 = null,
    cwd: ?[]u8 = null,
    child: ?std.process.Child = null,
    reader: ?std.Thread = null,
    stderr_reader: ?std.Thread = null,

    state: Status = .starting,
    settings: ?connection.Settings = null,
    mcp: ?McpInfo = null,

    next_id: u32 = 1,
    pending: Pending = .{},
    resolved: ?Resolved = null,
    activity: activity.ActivityLog = .{},
    connected_client_count: u32 = 0,

    mutex: Io.Mutex = Io.Mutex.init,
    line_buf: std.ArrayList(u8) = .empty,
    read_buf: [4096]u8 = undefined,
    stderr_buf: [4096]u8 = undefined,
    eof: bool = false,

    pub fn init(alloc: Allocator, io: Io) Client {
        return .{
            .alloc = alloc,
            .io = io,
        };
    }

    pub fn deinit(self: *Client) void {
        self.stopChild();
        self.freeMcp();
        if (self.resolved) |*r| {
            r.deinit(self.alloc);
            self.resolved = null;
        }
        if (self.python) |p| self.alloc.free(p);
        if (self.cwd) |c| self.alloc.free(c);
        self.python = null;
        self.cwd = null;
        self.line_buf.deinit(self.alloc);
    }

    pub fn status(self: *Client) Status {
        return self.state;
    }

    /// Spawns `<python> -B -m backend.querygate.main --port <port>` and blocks
    /// (bounded) until the `ready` event arrives.
    pub fn start(self: *Client, python: []const u8, cwd: []const u8, port: u16) !void {
        const cw = try self.alloc.dupe(u8, cwd);
        errdefer self.alloc.free(cw);

        // Resolve the interpreter to an absolute path. Zig's `exe = .detect`
        // treats a relative argv[0] as a PATH lookup rather than cwd-relative,
        // so a relative python path would fail to spawn.
        const py = if (std.fs.path.isAbsolute(python))
            try self.alloc.dupe(u8, python)
        else
            try std.fs.path.join(self.alloc, &.{ cw, python });
        errdefer self.alloc.free(py);

        var port_buf: [16]u8 = undefined;
        const port_str = std.fmt.bufPrint(&port_buf, "{d}", .{port}) catch return error.OutOfMemory;
        const argv = [_][]const u8{ py, "-B", "-m", "backend.querygate.main", "--port", port_str };

        try self.launchChild(&argv, cw);

        if (self.python) |p| self.alloc.free(p);
        if (self.cwd) |c| self.alloc.free(c);
        self.python = py;
        self.cwd = cw;
    }

    /// Spawns `<exe_path> --port <port>` with cwd = the exe's directory, piped
    /// stdio, create_no_window, and awaits the `ready` event with the startup
    /// deadline. `exe_path` must be absolute. Spawn failure → .launch_failed
    /// and error.LaunchFailed. Does not touch `self.python`/`self.cwd`.
    pub fn startSidecar(self: *Client, exe_path: []const u8, port: u16) !void {
        var port_buf: [16]u8 = undefined;
        const port_str = std.fmt.bufPrint(&port_buf, "{d}", .{port}) catch return error.OutOfMemory;
        const argv = [_][]const u8{ exe_path, "--port", port_str };
        const cwd = std.fs.path.dirname(exe_path) orelse ".";
        try self.launchChild(&argv, cwd);
    }

    /// Spawns `argv[0]` (absolute) with `cwd`, piped stdio, create_no_window,
    /// and awaits the `ready` event within the startup deadline. Every status
    /// transition matches the original `start` behavior exactly.
    fn launchChild(self: *Client, argv: []const []const u8, cwd: []const u8) !void {
        self.state = .starting;
        const child = std.process.spawn(self.io, .{
            .argv = argv,
            .cwd = .{ .path = cwd },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .create_no_window = true,
        }) catch {
            self.state = .launch_failed;
            return error.LaunchFailed;
        };
        self.child = child;

        self.reader = std.Thread.spawn(.{}, readerThread, .{self}) catch {
            self.child.?.kill(self.io);
            self.child = null;
            self.state = .launch_failed;
            return error.LaunchFailed;
        };

        self.stderr_reader = std.Thread.spawn(.{}, stderrThread, .{self}) catch {
            self.stopChild();
            self.state = .launch_failed;
            return error.LaunchFailed;
        };

        const deadline = std.Io.Timestamp.now(self.io, .awake)
            .addDuration(std.Io.Duration.fromMilliseconds(startup_timeout_ms));
        while (self.state == .starting) {
            self.drainFrames();
            if (self.state != .starting) break;
            if (std.Io.Timestamp.now(self.io, .awake).compare(.gte, deadline)) {
                self.state = .startup_timeout;
                self.stopChild();
                return error.StartupTimeout;
            }
            std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(poll_sleep_ms), .awake) catch {};
        }
        if (self.state != .ready) {
            self.stopChild();
            return switch (self.state) {
                .backend_exited => error.LaunchFailed,
                .protocol_failed => error.ProtocolFailed,
                else => error.LaunchFailed,
            };
        }
    }

    /// Drains available stdout and resolves any matching response (non-blocking).
    pub fn poll(self: *Client) void {
        if (self.child == null) return;
        self.drainFrames();
        self.mutex.lockUncancelable(self.io);
        const eof = self.eof;
        self.mutex.unlock(self.io);
        if (eof) {
            switch (self.state) {
                .stopped, .stop_failed, .backend_exited => {},
                else => self.state = .backend_exited,
            }
        }
    }

    pub fn testConnection(self: *Client, settings: connection.Settings, password: []const u8) !TestResult {
        const id = self.requestId();
        try self.sendRequest(id, "connection.test", .{ .connection = connectionParams(settings, password) });
        var r = try self.awaitResponse(id, test_timeout_ms);
        defer r.deinit(self.alloc);
        if (r.ok) return .ok;
        return switch (r.error_code orelse .unknown) {
            .auth_failed => .auth_failed,
            else => .connect_failed,
        };
    }

    pub fn setConnection(self: *Client, settings: connection.Settings, password: []const u8) !void {
        const id = self.requestId();
        try self.sendRequest(id, "connection.set", .{ .connection = connectionParams(settings, password) });
        var r = try self.awaitResponse(id, default_timeout_ms);
        defer r.deinit(self.alloc);
        if (!r.ok) return error.BackendError;
        self.settings = settings;
    }

    pub fn clearConnection(self: *Client) !void {
        const id = self.requestId();
        try self.sendRequest(id, "connection.clear", .none);
        var r = try self.awaitResponse(id, default_timeout_ms);
        defer r.deinit(self.alloc);
        if (!r.ok) return error.BackendError;
        self.freeMcp();
        self.settings = null;
    }

    pub fn startMcp(self: *Client, requested_port: u16, api_key: []const u8) !McpInfo {
        const id = self.requestId();
        try self.sendRequest(id, "mcp.start", .{ .mcp_start = .{ .port = requested_port, .token = api_key } });
        var r = try self.awaitResponse(id, default_timeout_ms);
        defer r.deinit(self.alloc);
        if (!r.ok) {
            return switch (r.error_code orelse .unknown) {
                .port_occupied => error.PortOccupied,
                .no_connection => error.NoConnection,
                .invalid_request => error.InvalidRequest,
                else => error.BackendError,
            };
        }
        const token = r.token orelse return error.ProtocolFailed;
        const port = r.port orelse return error.ProtocolFailed;
        if (self.mcp) |m| self.alloc.free(m.token);
        self.mcp = .{ .token = token, .port = port };
        r.token = null; // ownership transferred to self.mcp
        return .{ .token = token, .port = port };
    }

    pub fn stopMcp(self: *Client) !void {
        const id = self.requestId();
        try self.sendRequest(id, "mcp.stop", .none);
        var r = try self.awaitResponse(id, default_timeout_ms);
        defer r.deinit(self.alloc);
        if (!r.ok) return error.BackendError;
        self.freeMcp();
    }

    pub fn shutdown(self: *Client) !void {
        if (self.child == null) {
            self.freeMcp();
            self.settings = null;
            self.state = .stopped;
            return;
        }
        const id = self.requestId();
        const frame = encodeFrame(self.alloc, id, "shutdown", .none) catch return error.OutOfMemory;
        defer self.alloc.free(frame);
        self.sendFrameBytes(frame) catch {};
        _ = self.pending.enqueue(id);
        var r = self.awaitResponse(id, default_timeout_ms) catch {
            self.pending.remove(id);
            self.stopChild();
            self.freeMcp();
            self.settings = null;
            self.state = .stopped;
            return;
        };
        r.deinit(self.alloc);
        self.freeMcp();
        self.settings = null;
        self.stopChild();
        self.state = .stopped;
    }

    // -- internals -------------------------------------------------------

    fn requestId(self: *Client) u32 {
        const id = self.next_id;
        self.next_id +%= 1;
        if (self.next_id == 0) self.next_id = 1;
        return id;
    }

    fn connectionParams(settings: connection.Settings, password: []const u8) @FieldType(Params, "connection") {
        return .{
            .host = settings.host.text(),
            .port = settings.port,
            .database = settings.database.text(),
            .username = settings.username.text(),
            .password = password,
        };
    }

    fn sendRequest(self: *Client, id: u32, method: []const u8, params: Params) !void {
        if (self.child == null) return error.NotStarted;
        const frame = try encodeFrame(self.alloc, id, method, params);
        defer self.alloc.free(frame);
        try self.sendFrameBytes(frame);
        _ = self.pending.enqueue(id);
    }

    fn sendFrameBytes(self: *Client, frame: []const u8) !void {
        const stdin = self.child.?.stdin orelse return error.NotStarted;
        try std.Io.File.writeStreamingAll(stdin, self.io, frame);
        try std.Io.File.writeStreamingAll(stdin, self.io, "\n");
    }

    fn awaitResponse(self: *Client, id: u32, timeout_ms: i64) !Resolved {
        const deadline = std.Io.Timestamp.now(self.io, .awake)
            .addDuration(std.Io.Duration.fromMilliseconds(timeout_ms));
        while (true) {
            self.drainFrames();
            if (self.resolved != null) {
                const r = self.resolved.?;
                self.resolved = null;
                return r;
            }
            if (self.state == .backend_exited) {
                self.pending.remove(id);
                return error.BackendExited;
            }
            if (std.Io.Timestamp.now(self.io, .awake).compare(.gte, deadline)) {
                self.pending.remove(id);
                return error.Timeout;
            }
            std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(poll_sleep_ms), .awake) catch {};
        }
    }

    fn drainFrames(self: *Client) void {
        var scratch: [4096]u8 = undefined;
        while (self.takeLine(&scratch)) |line| {
            self.handleLine(line);
        }
    }

    fn takeLine(self: *Client, out: []u8) ?[]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const items = self.line_buf.items;
        const nl = std.mem.indexOfScalar(u8, items, '\n') orelse return null;
        if (nl > out.len) {
            // Oversized frame: drop it so framing stays aligned.
            self.line_buf.replaceRange(self.alloc, 0, nl + 1, "") catch {};
            return null;
        }
        @memcpy(out[0..nl], items[0..nl]);
        self.line_buf.replaceRange(self.alloc, 0, nl + 1, "") catch {};
        return out[0..nl];
    }

    fn handleLine(self: *Client, line: []const u8) void {
        var parsed = std.json.parseFromSlice(std.json.Value, self.alloc, line, .{}) catch {
            if (self.state == .starting) self.state = .protocol_failed;
            return;
        };
        defer parsed.deinit();
        self.processFrame(parsed.value);
    }

    pub fn processFrame(self: *Client, value: std.json.Value) void {
        const frame = inspectFrame(value);
        if (frame.kind == .event) {
            if (frame.event) |ev| {
                if (std.mem.eql(u8, ev, "activity")) {
                    if (parseActivity(value)) |a| self.activity.append(a);
                    return;
                }
                if (std.mem.eql(u8, ev, "client_count")) {
                    const data = value.object.get("data") orelse return;
                    if (data != .object) return;
                    const count = data.object.get("count") orelse return;
                    self.connected_client_count = integerToU32(count) orelse return;
                    return;
                }
            }
        }
        self.dispatchFrame(frame);
    }

    fn dispatchFrame(self: *Client, frame: Frame) void {
        if (frame.kind == .event) {
            _ = applyFrame(&self.state, frame);
            return;
        }
        const id = frame.id orelse return;
        if (!self.pending.resolve(id)) return; // not one of our in-flight requests
        var r = Resolved{};
        switch (frame.kind) {
            .response => {
                r.ok = frame.ok orelse true;
                if (frame.token) |tok| r.token = self.alloc.dupe(u8, tok) catch null;
                r.port = frame.port;
            },
            .failure => {
                r.ok = false;
                r.error_code = errorCodeOf(frame.code);
            },
            else => {
                r.ok = false;
                r.error_code = .unknown;
            },
        }
        self.freeResolved();
        self.resolved = r;
    }

    fn freeResolved(self: *Client) void {
        if (self.resolved) |*r| {
            r.deinit(self.alloc);
            self.resolved = null;
        }
    }

    fn freeMcp(self: *Client) void {
        self.connected_client_count = 0;
        if (self.mcp) |m| {
            self.alloc.free(m.token);
            self.mcp = null;
        }
    }

    fn stopChild(self: *Client) void {
        if (self.child) |*ch| {
            // Terminate and reap; this also unblocks the readers' pending
            // reads so `join` returns promptly.
            ch.kill(self.io);
        }
        if (self.reader) |thread| {
            thread.join();
            self.reader = null;
        }
        if (self.stderr_reader) |thread| {
            thread.join();
            self.stderr_reader = null;
        }
        self.child = null;
    }
};

/// Runs on a dedicated thread, blocking on the child's stdout and appending
/// bytes to the shared line buffer until end of stream.
fn readerThread(self: *Client) void {
    const stdout = self.child.?.stdout.?;
    var bufs: [1][]u8 = undefined;
    while (true) {
        bufs[0] = self.read_buf[0..];
        const n = std.Io.File.readStreaming(stdout, self.io, &bufs) catch break;
        if (n == 0) break;
        self.mutex.lockUncancelable(self.io);
        self.line_buf.appendSlice(self.alloc, self.read_buf[0..n]) catch {
            self.mutex.unlock(self.io);
            break;
        };
        self.mutex.unlock(self.io);
    }
    self.mutex.lockUncancelable(self.io);
    self.eof = true;
    self.mutex.unlock(self.io);
}

/// Runs on a dedicated thread, draining the child's stderr into a scratch
/// buffer and discarding it, so a chatty backend (tracebacks, logging) never
/// blocks on a full pipe.
fn stderrThread(self: *Client) void {
    const stderr = self.child.?.stderr.?;
    var bufs: [1][]u8 = undefined;
    while (true) {
        bufs[0] = self.stderr_buf[0..];
        const n = std.Io.File.readStreaming(stderr, self.io, &bufs) catch break;
        if (n == 0) break;
    }
}
