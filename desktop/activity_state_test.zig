const std = @import("std");
const activity = @import("activity_state.zig");

test "log appends and evicts oldest past the cap" {
    var log: activity.ActivityLog = .{};
    const n = activity.max_entries;
    for (1..n + 6) |i| {
        log.append(.{
            .at_ms = @intCast(i),
            .outcome = .completed,
            .reason = null,
            .duration_ms = 1,
            .row_count = 0,
            .truncated = false,
        });
    }
    try std.testing.expectEqual(n, log.count());
    try std.testing.expectEqual(@as(i64, n + 5), log.newest(0).?.at_ms);
    try std.testing.expectEqual(@as(i64, 6), log.newest(n - 1).?.at_ms);
}

test "stats aggregate received rejected and average" {
    var log: activity.ActivityLog = .{};
    log.append(.{ .at_ms = 1, .outcome = .completed, .reason = null, .duration_ms = 10, .row_count = 0, .truncated = false });
    log.append(.{ .at_ms = 2, .outcome = .completed, .reason = null, .duration_ms = 20, .row_count = 0, .truncated = false });
    log.append(.{ .at_ms = 3, .outcome = .completed, .reason = null, .duration_ms = 30, .row_count = 0, .truncated = false });
    log.append(.{ .at_ms = 4, .outcome = .rejected, .reason = .policy_rejected, .duration_ms = 0, .row_count = 0, .truncated = false });
    log.append(.{ .at_ms = 5, .outcome = .rejected, .reason = .query_busy, .duration_ms = 0, .row_count = 0, .truncated = false });
    log.append(.{ .at_ms = 6, .operation = .describe_table, .outcome = .completed, .reason = null, .duration_ms = 100, .row_count = 0, .truncated = false });
    const s = activity.stats(&log);
    try std.testing.expectEqual(@as(u32, 6), s.received);
    try std.testing.expectEqual(@as(u32, 2), s.rejected);
    try std.testing.expectEqual(@as(u32, 20), s.average_ms);

    var empty: activity.ActivityLog = .{};
    const e = activity.stats(&empty);
    try std.testing.expectEqual(@as(u32, 0), e.received);
    try std.testing.expectEqual(@as(u32, 0), e.average_ms);
}

test "buckets bin entries into 2-minute windows" {
    var log: activity.ActivityLog = .{};
    const now: i64 = 1_000_000;
    const min: i64 = 60_000;
    log.append(.{ .at_ms = now - 1 * min, .outcome = .completed, .reason = null, .duration_ms = 1, .row_count = 0, .truncated = false });
    log.append(.{ .at_ms = now - 5 * min, .outcome = .rejected, .reason = null, .duration_ms = 1, .row_count = 0, .truncated = false });
    log.append(.{ .at_ms = now - 31 * min, .outcome = .completed, .reason = null, .duration_ms = 1, .row_count = 0, .truncated = false });
    log.append(.{ .at_ms = now + 1 * min, .outcome = .completed, .reason = null, .duration_ms = 1, .row_count = 0, .truncated = false });

    const b = activity.buckets(&log, now);
    try std.testing.expectEqual(@as(u32, 2), b[14].completed);
    try std.testing.expectEqual(@as(u32, 0), b[14].rejected);
    try std.testing.expectEqual(@as(u32, 0), b[12].completed);
    try std.testing.expectEqual(@as(u32, 1), b[12].rejected);
    var total: u32 = 0;
    for (b) |bucket| {
        total += bucket.completed + bucket.rejected;
    }
    try std.testing.expectEqual(@as(u32, 3), total);
}

test "reasonFromCode and reasonLabel map all eight codes" {
    try std.testing.expectEqual(activity.Reason.policy_rejected, activity.reasonFromCode("POLICY_REJECTED").?);
    try std.testing.expectEqual(activity.Reason.invalid_limit, activity.reasonFromCode("INVALID_LIMIT").?);
    try std.testing.expectEqual(activity.Reason.query_busy, activity.reasonFromCode("QUERY_BUSY").?);
    try std.testing.expectEqual(activity.Reason.unsupported_syntax, activity.reasonFromCode("UNSUPPORTED_SYNTAX").?);
    try std.testing.expectEqual(activity.Reason.result_limit, activity.reasonFromCode("RESULT_LIMIT").?);
    try std.testing.expectEqual(activity.Reason.query_failed, activity.reasonFromCode("QUERY_FAILED").?);
    try std.testing.expectEqual(activity.Reason.invalid_identifier, activity.reasonFromCode("INVALID_IDENTIFIER").?);
    try std.testing.expectEqual(activity.Reason.unknown_object, activity.reasonFromCode("UNKNOWN_OBJECT").?);
    try std.testing.expectEqual(@as(?activity.Reason, null), activity.reasonFromCode("BOGUS"));
    try std.testing.expect(activity.reasonLabel(.policy_rejected).len > 0);
}
