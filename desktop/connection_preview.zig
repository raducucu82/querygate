const std = @import("std");

const SettingText = struct {
    bytes: [255]u8 = undefined,
    len: usize,

    fn init(value: []const u8) ?SettingText {
        if (std.mem.trim(u8, value, " \t\r\n").len == 0 or value.len > 255) return null;
        for (value) |byte| {
            if (std.ascii.isControl(byte)) return null;
        }
        var stored: SettingText = .{ .len = value.len };
        @memcpy(stored.bytes[0..value.len], value);
        return stored;
    }

    pub fn text(self: *const SettingText) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const Settings = struct {
    host: SettingText,
    port: u16,
    database: SettingText,
    username: SettingText,

    pub fn sameAs(self: *const Settings, other: Settings) bool {
        return self.port == other.port and
            std.mem.eql(u8, self.host.text(), other.host.text()) and
            std.mem.eql(u8, self.database.text(), other.database.text()) and
            std.mem.eql(u8, self.username.text(), other.username.text());
    }
};

pub const ValidationError = error{ InvalidHost, InvalidPort, InvalidDatabase, InvalidUsername };

pub const Input = struct {
    host: []const u8,
    port: []const u8,
    database: []const u8,
    username: []const u8,

    pub fn settings(self: Input) ValidationError!Settings {
        const host = SettingText.init(self.host) orelse return error.InvalidHost;
        if (std.mem.indexOfScalar(u8, self.host, ':') != null) {
            _ = std.Io.net.Ip6Address.parse(self.host, 0) catch return error.InvalidHost;
        } else {
            var has_alphanumeric = false;
            for (self.host) |byte| {
                has_alphanumeric = has_alphanumeric or std.ascii.isAlphanumeric(byte);
                if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '-' and byte != '_')
                    return error.InvalidHost;
            }
            if (!has_alphanumeric) return error.InvalidHost;
        }
        for (self.port) |byte| {
            if (!std.ascii.isDigit(byte)) return error.InvalidPort;
        }
        const port = std.fmt.parseInt(u16, self.port, 10) catch return error.InvalidPort;
        if (port == 0) return error.InvalidPort;
        return .{
            .host = host,
            .port = port,
            .database = SettingText.init(self.database) orelse return error.InvalidDatabase,
            .username = SettingText.init(self.username) orelse return error.InvalidUsername,
        };
    }
};
