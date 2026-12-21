const std = @import("std");
const client = @import("backend_client.zig");
const activity = @import("activity_state.zig");

test "frame encode and decode round-trip" {
    const alloc = std.testing.allocator;

    // A request frame round-trips through encode -> parse -> inspect.
    const encoded = try client.encodeFrame(alloc, 7, "connection.test", .{ .connection = .{
        .host = "example.invalid",
        .port = 1433,
        .database = "preview_db",
        .username = "preview_user",
        .password = "hunter2",
    } });
    defer alloc.free(encoded);
    var parsed = try client.parseFrame(alloc, encoded);
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 1), obj.get("v").?.integer);
    try std.testing.expectEqual(@as(u32, 7), client.inspectFrame(parsed.value).id.?);
    try std.testing.expectEqualStrings("connection.test", obj.get("method").?.string);
    try std.testing.expectEqualStrings("hunter2", obj.get("params").?.object.get("password").?.string);

    // A response frame round-trips through parse -> inspect.
    const Response = struct { v: u32 = 1, id: u32, result: struct { ok: bool } };
    const encoded_resp = try std.json.Stringify.valueAlloc(alloc, Response{ .id = 7, .result = .{ .ok = true } }, .{});
    defer alloc.free(encoded_resp);
    var parsed_resp = try client.parseFrame(alloc, encoded_resp);
    defer parsed_resp.deinit();
    const frame = client.inspectFrame(parsed_resp.value);
    try std.testing.expectEqual(client.FrameKind.response, frame.kind);
    try std.testing.expectEqual(@as(u32, 7), frame.id.?);
    try std.testing.expectEqual(true, frame.ok.?);
}

test "mcp_start params encode the supplied port and API key" {
    const alloc = std.testing.allocator;
    const token = "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789_-AbCdEfG";
    const encoded = try client.encodeFrame(alloc, 9, "mcp.start", .{ .mcp_start = .{ .port = 9123, .token = token } });
    defer alloc.free(encoded);
    var parsed = try client.parseFrame(alloc, encoded);
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqualStrings("mcp.start", obj.get("method").?.string);
    const params = obj.get("params").?.object;
    try std.testing.expectEqual(@as(i64, 9123), params.get("port").?.integer);
    try std.testing.expectEqualStrings(token, params.get("token").?.string);
    try std.testing.expectEqual(@as(usize, 2), params.count());
}

test "correlation id matches the pending request" {
    var pending: client.Pending = .{};
    try std.testing.expect(pending.enqueue(1));
    try std.testing.expect(pending.enqueue(2));
    // Resolve out of order by id.
    try std.testing.expect(pending.resolve(2));
    try std.testing.expect(!pending.resolve(2)); // already resolved
    try std.testing.expect(pending.resolve(1));
    // A stale id never matches.
    try std.testing.expect(!pending.resolve(9));
    try std.testing.expect(pending.enqueue(5));
    try std.testing.expect(!pending.resolve(1));
    try std.testing.expect(pending.resolve(5));
}

test "status machine starts at starting and reaches ready" {
    const alloc = std.testing.allocator;
    var status = client.Status.starting;
    var parsed = try client.parseFrame(alloc, "{\"v\":1,\"event\":\"ready\",\"data\":{\"state\":\"ready\",\"cap\":\"querygate-v1\"}}");
    defer parsed.deinit();
    const frame = client.inspectFrame(parsed.value);
    try std.testing.expect(client.applyFrame(&status, frame));
    try std.testing.expectEqual(client.Status.ready, status);
    // A repeat ready is not a transition.
    try std.testing.expect(!client.applyFrame(&status, frame));
}

test "shutdown with no child process reaches stopped" {
    var c = client.Client.init(std.testing.allocator, std.testing.io);
    defer c.deinit();
    // A failed launch leaves child == null in a non-terminal state; shutdown
    // must still reach a terminal state so the window can close.
    c.state = client.Status.launch_failed;
    c.shutdown() catch {};
    try std.testing.expectEqual(client.Status.stopped, c.status());
    try std.testing.expect(client.isTerminal(c.status()));
}

test "isTerminal marks only stopped and backend_exited" {
    try std.testing.expect(client.isTerminal(client.Status.stopped));
    try std.testing.expect(client.isTerminal(client.Status.backend_exited));
    try std.testing.expect(!client.isTerminal(client.Status.starting));
    try std.testing.expect(!client.isTerminal(client.Status.ready));
    try std.testing.expect(!client.isTerminal(client.Status.occupied));
    try std.testing.expect(!client.isTerminal(client.Status.launch_failed));
    try std.testing.expect(!client.isTerminal(client.Status.startup_timeout));
    try std.testing.expect(!client.isTerminal(client.Status.protocol_failed));
    try std.testing.expect(!client.isTerminal(client.Status.stop_failed));
}

test "parseActivity decodes a completed activity frame" {
    const alloc = std.testing.allocator;
    var parsed = try client.parseFrame(alloc, "{\"v\":1,\"event\":\"activity\",\"data\":{\"at\":1,\"outcome\":\"completed\",\"duration_ms\":38,\"row_count\":5,\"truncated\":false,\"sql\":\"SELECT 1\",\"sql_truncated\":true}}");
    defer parsed.deinit();
    const a = client.parseActivity(parsed.value).?;
    try std.testing.expectEqual(@as(i64, 1), a.at_ms);
    try std.testing.expectEqual(activity.Operation.query, a.operation);
    try std.testing.expectEqual(activity.Outcome.completed, a.outcome);
    try std.testing.expectEqual(@as(u32, 38), a.duration_ms);
    try std.testing.expectEqual(@as(u32, 5), a.row_count);
    try std.testing.expectEqual(false, a.truncated);
    try std.testing.expectEqual(@as(?activity.Reason, null), a.reason);
    try std.testing.expectEqualStrings("SELECT 1", a.sqlText());
    try std.testing.expect(a.sql_truncated);
}

test "parseActivity decodes a rejected activity frame with reason code" {
    const alloc = std.testing.allocator;
    var parsed = try client.parseFrame(alloc, "{\"v\":1,\"event\":\"activity\",\"data\":{\"at\":2,\"outcome\":\"rejected\",\"reason_code\":\"POLICY_REJECTED\",\"duration_ms\":9,\"row_count\":0,\"truncated\":false}}");
    defer parsed.deinit();
    const a = client.parseActivity(parsed.value).?;
    try std.testing.expectEqual(activity.Outcome.rejected, a.outcome);
    try std.testing.expectEqual(activity.Reason.policy_rejected, a.reason.?);
}

test "parseActivity returns null for malformed data" {
    const alloc = std.testing.allocator;

    const missing_data = "{\"v\":1,\"event\":\"activity\"}";
    var p1 = try client.parseFrame(alloc, missing_data);
    defer p1.deinit();
    try std.testing.expectEqual(@as(?activity.Activity, null), client.parseActivity(p1.value));

    const data_not_object = "{\"v\":1,\"event\":\"activity\",\"data\":5}";
    var p2 = try client.parseFrame(alloc, data_not_object);
    defer p2.deinit();
    try std.testing.expectEqual(@as(?activity.Activity, null), client.parseActivity(p2.value));

    const missing_at = "{\"v\":1,\"event\":\"activity\",\"data\":{\"outcome\":\"completed\",\"duration_ms\":1}}";
    var p3 = try client.parseFrame(alloc, missing_at);
    defer p3.deinit();
    try std.testing.expectEqual(@as(?activity.Activity, null), client.parseActivity(p3.value));

    const unknown_outcome = "{\"v\":1,\"event\":\"activity\",\"data\":{\"at\":1,\"outcome\":\"weird\",\"duration_ms\":1}}";
    var p4 = try client.parseFrame(alloc, unknown_outcome);
    defer p4.deinit();
    try std.testing.expectEqual(@as(?activity.Activity, null), client.parseActivity(p4.value));

    const missing_duration = "{\"v\":1,\"event\":\"activity\",\"data\":{\"at\":1,\"outcome\":\"completed\"}}";
    var p5 = try client.parseFrame(alloc, missing_duration);
    defer p5.deinit();
    try std.testing.expectEqual(@as(?activity.Activity, null), client.parseActivity(p5.value));

    const unknown_reason = "{\"v\":1,\"event\":\"activity\",\"data\":{\"at\":1,\"outcome\":\"rejected\",\"reason_code\":\"BOGUS\",\"duration_ms\":1}}";
    var p6 = try client.parseFrame(alloc, unknown_reason);
    defer p6.deinit();
    const a = client.parseActivity(p6.value).?;
    try std.testing.expectEqual(activity.Outcome.rejected, a.outcome);
    try std.testing.expectEqual(@as(?activity.Reason, null), a.reason);
}

test "parseActivity rejects negative at timestamps" {
    const alloc = std.testing.allocator;

    const negative_one = "{\"v\":1,\"event\":\"activity\",\"data\":{\"at\":-1,\"outcome\":\"completed\",\"duration_ms\":1}}";
    var p1 = try client.parseFrame(alloc, negative_one);
    defer p1.deinit();
    try std.testing.expectEqual(@as(?activity.Activity, null), client.parseActivity(p1.value));

    const min_i64 = "{\"v\":1,\"event\":\"activity\",\"data\":{\"at\":-9223372036854775808,\"outcome\":\"completed\",\"duration_ms\":1}}";
    var p2 = try client.parseFrame(alloc, min_i64);
    defer p2.deinit();
    try std.testing.expectEqual(@as(?activity.Activity, null), client.parseActivity(p2.value));
}

test "sidecarPath joins the backend sidecar next to the exe" {
    const alloc = std.testing.allocator;
    const path = try client.sidecarPath(alloc, "C:\\Apps\\QueryGate");
    defer alloc.free(path);
    try std.testing.expectEqualStrings("C:\\Apps\\QueryGate\\backend\\querygate-backend.exe", path);
}

test "startSidecar reports launch_failed for a missing sidecar" {
    var c = client.Client.init(std.testing.allocator, std.testing.io);
    defer c.deinit();
    try std.testing.expectError(error.LaunchFailed, c.startSidecar("C:\\querygate-missing-sidecar\\querygate-backend.exe", 8765));
    try std.testing.expectEqual(client.Status.launch_failed, c.status());
}

test "processFrame routes an activity frame to the log without correlation" {
    var c = client.Client.init(std.testing.allocator, std.testing.io);
    defer c.deinit();
    c.state = client.Status.ready;
    try std.testing.expect(c.pending.enqueue(7));

    var parsed = try client.parseFrame(std.testing.allocator, "{\"v\":1,\"event\":\"activity\",\"data\":{\"at\":3,\"operation\":\"list_tables\",\"outcome\":\"completed\",\"duration_ms\":1}}");
    defer parsed.deinit();
    c.processFrame(parsed.value);

    try std.testing.expectEqual(@as(usize, 1), c.activity.count());
    try std.testing.expectEqual(activity.Operation.list_tables, c.activity.newest(0).?.operation);
    try std.testing.expectEqual(@as(usize, 1), c.activity.revision);
    try std.testing.expectEqual(client.Status.ready, c.status());
    try std.testing.expect(c.pending.resolve(7));
}

test "client count frame updates the count while MCP is running" {
    const alloc = std.testing.allocator;
    var c = client.Client.init(alloc, std.testing.io);
    defer c.deinit();
    c.mcp = .{ .port = 8765, .token = try alloc.dupe(u8, "fake") };
    for ([_]struct { data: []const u8, count: u32 }{
        .{ .data = "{\"count\":2}", .count = 2 },
        .{ .data = "{\"count\":-1}", .count = 2 },
        .{ .data = "{\"count\":0}", .count = 0 },
    }) |check| {
        const line = try std.fmt.allocPrint(alloc, "{{\"v\":1,\"event\":\"client_count\",\"data\":{s}}}", .{check.data});
        defer alloc.free(line);
        var parsed = try client.parseFrame(alloc, line);
        defer parsed.deinit();
        c.processFrame(parsed.value);
        try std.testing.expectEqual(check.count, c.connected_client_count);
    }
}
