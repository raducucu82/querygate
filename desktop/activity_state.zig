const std = @import("std");

pub const Outcome = enum { completed, rejected };
pub const Operation = enum {
    query,
    list_connections,
    list_tables,
    describe_table,

    pub fn label(self: Operation) []const u8 {
        return switch (self) {
            .query => "SQL query",
            .list_connections => "List connections",
            .list_tables => "List tables",
            .describe_table => "Describe table",
        };
    }
};

pub const Reason = enum {
    invalid_limit,
    query_busy,
    policy_rejected,
    unsupported_syntax,
    result_limit,
    query_failed,
    invalid_identifier,
    unknown_object,
};

pub const max_sql_preview_bytes = 256;

/// In-memory desktop record of one MCP tool call, with an optional SQL preview.
pub const Activity = struct {
    at_ms: i64,
    operation: Operation = .query,
    outcome: Outcome,
    reason: ?Reason,
    duration_ms: u32,
    row_count: u32,
    truncated: bool,
    sql: [max_sql_preview_bytes]u8 = undefined,
    sql_len: u16 = 0,
    sql_truncated: bool = false,

    pub fn sqlText(self: *const Activity) []const u8 {
        return self.sql[0..self.sql_len];
    }
};

pub const max_entries: usize = 500;

/// Bounded in-memory circular buffer of `Activity` records. No allocation.
pub const ActivityLog = struct {
    entries: [max_entries]Activity = undefined,
    start: usize = 0,
    len: usize = 0,
    revision: usize = 0,

    pub fn append(self: *ActivityLog, entry: Activity) void {
        if (self.len < max_entries) {
            self.entries[self.len] = entry;
            self.len += 1;
        } else {
            self.entries[self.start] = entry;
            self.start = (self.start + 1) % max_entries;
        }
        self.revision +%= 1;
    }

    pub fn count(self: *const ActivityLog) usize {
        return self.len;
    }

    /// Returns the i-th most recent entry (0 = most recent), or null when
    /// `i >= count()`.
    pub fn newest(self: *const ActivityLog, i: usize) ?Activity {
        if (i >= self.len) return null;
        const idx = (self.start + self.len - 1 - i) % max_entries;
        return self.entries[idx];
    }

    pub fn clear(self: *ActivityLog) void {
        self.start = 0;
        self.len = 0;
        self.revision +%= 1;
    }
};

pub const Stats = struct { received: u32, rejected: u32, average_ms: u32 };

pub fn stats(log: *const ActivityLog) Stats {
    var completed: u32 = 0;
    var rejected: u32 = 0;
    var completed_queries: u32 = 0;
    var total_ms: u64 = 0;
    for (0..log.len) |i| {
        const entry = log.newest(i).?;
        switch (entry.outcome) {
            .completed => {
                completed += 1;
                if (entry.operation == .query) {
                    completed_queries += 1;
                    total_ms += entry.duration_ms;
                }
            },
            .rejected => rejected += 1,
        }
    }
    return .{
        .received = completed + rejected,
        .rejected = rejected,
        .average_ms = if (completed_queries == 0) 0 else @intCast(total_ms / completed_queries),
    };
}

pub const bucket_count: usize = 15;
pub const Bucket = struct { completed: u32, rejected: u32 };

/// Bins entries into 15 fixed 2-minute windows over the last 30 minutes.
/// Bucket 0 is the oldest window (28–30 min ago); bucket 14 the newest
/// (0–2 min ago).
pub fn buckets(log: *const ActivityLog, now_ms: i64) [bucket_count]Bucket {
    var result = std.mem.zeroes([bucket_count]Bucket);
    const window_ms: i64 = 2 * 60_000;
    const max_age_ms: i64 = 30 * 60_000;
    for (0..log.len) |i| {
        const entry = log.newest(i).?;
        var age = now_ms - entry.at_ms;
        if (age < 0) age = 0;
        if (age >= max_age_ms) continue;
        const window = @divFloor(age, window_ms);
        const index: usize = @intCast(14 - window);
        switch (entry.outcome) {
            .completed => result[index].completed += 1,
            .rejected => result[index].rejected += 1,
        }
    }
    return result;
}

/// Maps a QueryFailure code string to its `Reason`. Exact, case-sensitive;
/// any other string maps to null.
pub fn reasonFromCode(code: []const u8) ?Reason {
    if (std.mem.eql(u8, code, "INVALID_LIMIT")) return .invalid_limit;
    if (std.mem.eql(u8, code, "QUERY_BUSY")) return .query_busy;
    if (std.mem.eql(u8, code, "POLICY_REJECTED")) return .policy_rejected;
    if (std.mem.eql(u8, code, "UNSUPPORTED_SYNTAX")) return .unsupported_syntax;
    if (std.mem.eql(u8, code, "RESULT_LIMIT")) return .result_limit;
    if (std.mem.eql(u8, code, "QUERY_FAILED")) return .query_failed;
    if (std.mem.eql(u8, code, "INVALID_IDENTIFIER")) return .invalid_identifier;
    if (std.mem.eql(u8, code, "UNKNOWN_OBJECT")) return .unknown_object;
    return null;
}

pub fn reasonLabel(reason: Reason) []const u8 {
    return switch (reason) {
        .invalid_limit => "Invalid limit",
        .query_busy => "Query busy",
        .policy_rejected => "Rejected by policy",
        .unsupported_syntax => "Unsupported syntax",
        .result_limit => "Result limit exceeded",
        .query_failed => "Query failed",
        .invalid_identifier => "Invalid identifier",
        .unknown_object => "Unknown object",
    };
}
