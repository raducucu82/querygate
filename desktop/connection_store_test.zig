const std = @import("std");
const store = @import("connection_store.zig");
const connection = @import("connection_preview.zig");

const id_a = "0123456789abcdef0123456789abcdef";
const id_b = "fedcba9876543210fedcba9876543210";

fn sampleDraft(name: []const u8) store.Draft {
    return .{
        .name = name,
        .host = "127.0.0.1",
        .port = "11433",
        .database = "QueryGateTest",
        .username = "qg_test",
    };
}

test "newId produces valid unique 32-char lowercase hex ids" {
    const alloc = std.testing.allocator;
    const a = try store.newId(std.testing.io, alloc);
    defer alloc.free(a);
    const b = try store.newId(std.testing.io, alloc);
    defer alloc.free(b);
    try std.testing.expect(store.isValidId(a));
    try std.testing.expect(store.isValidId(b));
    try std.testing.expect(!std.mem.eql(u8, a, b));
    try std.testing.expect(!store.isValidId("not-a-valid-id"));
    try std.testing.expect(!store.isValidId("0123456789ABCDEF0123456789ABCDEF"));
    try std.testing.expect(!store.isValidId("0123456789abcdef0123456789abcde"));
}

test "normalizeName trims, requires content and rejects control characters" {
    const alloc = std.testing.allocator;
    const trimmed = try store.normalizeName(alloc, "  Prod Reporting \t");
    defer alloc.free(trimmed);
    try std.testing.expectEqualStrings("Prod Reporting", trimmed);

    try std.testing.expectError(error.InvalidName, store.normalizeName(alloc, "   "));
    try std.testing.expectError(error.InvalidName, store.normalizeName(alloc, "bad\nname"));

    var long: [store.max_name_len + 1]u8 = @splat('x');
    try std.testing.expectError(error.InvalidName, store.normalizeName(alloc, &long));
}

test "makeProfile validates fields and builds settings" {
    const alloc = std.testing.allocator;
    var profile = try store.makeProfile(alloc, id_a, sampleDraft("  Reporting  "));
    defer profile.deinit(alloc);
    try std.testing.expectEqualStrings(id_a, profile.id);
    try std.testing.expectEqualStrings("Reporting", profile.name);
    try std.testing.expectEqual(@as(u16, 11433), profile.port);
    const settings = try profile.settings();
    try std.testing.expectEqualStrings("127.0.0.1", settings.host.text());
    try std.testing.expectEqualStrings("QueryGateTest", settings.database.text());
    try std.testing.expectEqualStrings("qg_test", settings.username.text());

    var bad = sampleDraft(" ");
    try std.testing.expectError(error.InvalidName, store.makeProfile(alloc, id_a, bad));
    bad = sampleDraft("Ok");
    bad.port = "0";
    try std.testing.expectError(error.InvalidPort, store.makeProfile(alloc, id_a, bad));
    try std.testing.expectError(error.InvalidId, store.makeProfile(alloc, "short", bad));
}

test "model JSON round-trips profiles and selected id without secrets" {
    const alloc = std.testing.allocator;
    var model = store.Model.init(alloc);
    defer model.deinit();
    var first = try store.makeProfile(alloc, id_a, sampleDraft("Reporting"));
    errdefer first.deinit(alloc);
    var second = try store.makeProfile(alloc, id_b, sampleDraft("Staging"));
    errdefer second.deinit(alloc);
    try model.add(first);
    try model.add(second);
    try model.setSelected(id_b);

    const json = try model.toJson();
    defer alloc.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "password") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"v\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"selected_id\":\"" ++ id_b ++ "\"") != null);

    var parsed = try store.Model.parseJson(alloc, json);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.count());
    try std.testing.expectEqualStrings(id_b, parsed.selected_id.?);
    try std.testing.expectEqualStrings("Reporting", parsed.byId(id_a).?.name);
    try std.testing.expectEqual(@as(u16, 11433), parsed.byId(id_b).?.port);
}

test "parseJson fills selection and rejects malformed data" {
    const alloc = std.testing.allocator;
    var fallback = try store.Model.parseJson(alloc,
        "{\"v\":1,\"selected_id\":\"ffffffffffffffffffffffffffffffff\",\"connections\":[{\"id\":\"" ++ id_a ++
            "\",\"name\":\"Reporting\",\"host\":\"127.0.0.1\",\"port\":1433,\"database\":\"db\",\"username\":\"user\"}]}");
    defer fallback.deinit();
    try std.testing.expectEqualStrings(id_a, fallback.selected_id.?);

    var empty = try store.Model.parseJson(alloc, "{\"v\":1,\"selected_id\":null,\"connections\":[]}");
    defer empty.deinit();
    try std.testing.expectEqual(@as(?[]u8, null), empty.selected_id);

    const bad_inputs = [_][]const u8{
        "not json",
        "[]",
        "{\"v\":2,\"connections\":[]}",
        "{\"v\":1}",
        "{\"v\":1,\"connections\":{}}",
        "{\"v\":1,\"connections\":[{\"id\":\"short\",\"name\":\"n\",\"host\":\"127.0.0.1\",\"port\":1433,\"database\":\"d\",\"username\":\"u\"}]}",
        "{\"v\":1,\"connections\":[{\"id\":\"" ++ id_a ++ "\",\"name\":\" n\",\"host\":\"127.0.0.1\",\"port\":1433,\"database\":\"d\",\"username\":\"u\"}]}",
        "{\"v\":1,\"connections\":[{\"id\":\"" ++ id_a ++ "\",\"name\":\"n\",\"host\":\"127.0.0.1\",\"port\":0,\"database\":\"d\",\"username\":\"u\"}]}",
        "{\"v\":1,\"connections\":[{\"id\":\"" ++ id_a ++ "\",\"name\":\"n\",\"host\":\"bad host\",\"port\":1433,\"database\":\"d\",\"username\":\"u\"}]}",
        "{\"v\":1,\"connections\":[{\"id\":\"" ++ id_a ++ "\",\"name\":\"n\",\"host\":\"127.0.0.1\",\"port\":1433,\"database\":\"d\"}]}",
    };
    for (bad_inputs) |bad| {
        try std.testing.expectError(error.InvalidConnectionsFile, store.Model.parseJson(alloc, bad));
    }
}

test "model selection, replacement, removal and name checks" {
    const alloc = std.testing.allocator;
    var model = store.Model.init(alloc);
    defer model.deinit();
    try model.add(try store.makeProfile(alloc, id_a, sampleDraft("Reporting")));
    try model.add(try store.makeProfile(alloc, id_b, sampleDraft("Staging")));
    try model.ensureSelection();
    try std.testing.expectEqualStrings(id_a, model.selected_id.?);
    try std.testing.expect(model.nameTaken("  reporting ", null));
    try std.testing.expect(!model.nameTaken("reporting", id_a));
    try model.setSelected(id_b);

    const replacement = try store.makeProfile(alloc, id_b, .{
        .name = "Staging 2",
        .host = "db.internal",
        .port = "1433",
        .database = "Other",
        .username = "reader",
    });
    try model.replace(id_b, replacement);
    try std.testing.expectEqualStrings("Staging 2", model.byId(id_b).?.name);
    try std.testing.expectEqualStrings("db.internal", model.byId(id_b).?.host);

    var removed = model.remove(id_b).?;
    removed.deinit(alloc);
    try std.testing.expectEqual(@as(?[]u8, null), model.selected_id);
    try model.ensureSelection();
    try std.testing.expectEqualStrings(id_a, model.selected_id.?);
    try std.testing.expectError(error.UnknownConnection, model.setSelected(id_b));
}

test "save and load round-trip through an atomic file in a new directory" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const path = try std.fs.path.join(alloc, &.{ buf[0..n], "nested", "connections.json" });
    defer alloc.free(path);

    var missing = try store.Model.load(alloc, io, path);
    defer missing.deinit();
    try std.testing.expectEqual(@as(usize, 0), missing.count());

    var model = store.Model.init(alloc);
    defer model.deinit();
    try model.add(try store.makeProfile(alloc, id_a, sampleDraft("Reporting")));
    try model.setSelected(id_a);
    try model.save(io, path);

    var loaded = try store.Model.load(alloc, io, path);
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 1), loaded.count());
    try std.testing.expectEqualStrings("Reporting", loaded.selected().?.name);
    try std.testing.expectEqualStrings(id_a, loaded.selected_id.?);

    // Overwriting an existing file succeeds and is cleaned up on failure paths.
    try model.save(io, path);
    var reloaded = try store.Model.load(alloc, io, path);
    defer reloaded.deinit();
    try std.testing.expectEqualStrings("Reporting", reloaded.selected().?.name);
}
