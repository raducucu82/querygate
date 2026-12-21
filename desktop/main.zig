const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const kit = nanoui.kit;
const activity = @import("activity_state.zig");
const connection = @import("connection_preview.zig");
const backend = @import("backend_client.zig");
const store = @import("connection_store.zig");
const vault = @import("credential_vault.zig");
const settings_store = @import("settings_store.zig");
const mcp_key = @import("mcp_key.zig");
const clipboard = @import("clipboard.zig");
const json_highlight = @import("json_highlight.zig");
const json_display = @import("json_display.zig");
const app_version = @import("app_version.zig");

const theme: ui.Theme = .{
    .dark = true,
    .background = .hex(0x171612),
    .surface = .hex(0x211f19),
    .surface_hover = .hex(0x302c22),
    .text = .hex(0xf4eee2),
    .muted = .hex(0xb6ab99),
    .border = .hex(0x3c362d),
    .accent = .hex(0xebaf54),
    .accent_hover = .hex(0xf4bf6c),
    .accent_text = .hex(0x271a09),
    .track = .hex(0x373329),
    .knob = .hex(0xf4eee2),
    .danger = .hex(0x963c30),
    .success = .hex(0xa6c37c),
    .warning = .hex(0xefaa72),
    .shadow = .{ .a = 0.4 },
};
const rust: ui.Color = .hex(0xe58972);
const sidebar_color: ui.Color = .hex(0x1d1b16);

const python_path = ".venv\\Scripts\\python.exe";

extern "user32" fn SetWindowTextW(?*anyopaque, [*:0]const u16) callconv(.winapi) c_int;

const Page = enum {
    Overview,
    Connections,
    Activity,
    Settings,
};

const PasswordInput = struct {
    buffer: ui.TextBuffer = .{},

    fn field(self: *PasswordInput, c: *ui.Context, placeholder: []const u8) ui.TextFieldResult {
        // NanoUI filters committed input, but its IME preedit path bypasses
        // filters. Ignore preedit here so only committed password characters
        // reach the buffer. Display masking comes from `.password = true`;
        // do NOT use `.filter` here — a filter rewrites the stored password.
        const ops = c.input.ops;
        defer c.input.ops = ops;
        for (ops) |op| {
            if (op != .set_marked) continue;
            if (c.alloc().alloc(ui.TextOp, ops.len)) |filtered| {
                var len: usize = 0;
                for (ops) |candidate| {
                    if (candidate == .set_marked) continue;
                    filtered[len] = candidate;
                    len += 1;
                }
                c.input.ops = filtered[0..len];
            } else |_| {
                c.input.ops = &.{};
            }
            break;
        }
        return inputField(c, "Password", &self.buffer, .{
            .placeholder = placeholder,
            .password = true,
        });
    }

    fn present(self: *const PasswordInput) bool {
        return self.buffer.text().len != 0;
    }

    fn clear(self: *PasswordInput, c: *ui.Context) void {
        self.buffer.clear();
        clearEditHistory(c, &self.buffer);
    }

    fn reset(self: *PasswordInput, c: *ui.Context) void {
        self.clear(c);
        self.buffer.want_focus = false;
    }
};

const ConnectionForm = struct {
    open: bool = false,
    editing_id: ?[]u8 = null,
    name: ui.TextBuffer = .{},
    host: ui.TextBuffer = .{},
    port: ui.TextBuffer = .{},
    database: ui.TextBuffer = .{},
    username: ui.TextBuffer = .{},
    feedback: ?Feedback = null,

    fn clearEditing(self: *ConnectionForm, alloc: std.mem.Allocator) void {
        if (self.editing_id) |id| alloc.free(id);
        self.editing_id = null;
    }

    fn beginAdd(self: *ConnectionForm, c: *ui.Context) void {
        for ([_]*ui.TextBuffer{ &self.name, &self.host, &self.port, &self.database, &self.username }) |buffer| {
            clearEditHistory(c, buffer);
            buffer.clear();
        }
        self.port.set("1433");
        self.feedback = null;
        self.open = true;
        self.name.focus();
    }

    fn beginEdit(self: *ConnectionForm, alloc: std.mem.Allocator, profile: *const store.Profile, c: *ui.Context) !void {
        self.clearEditing(alloc);
        for ([_]*ui.TextBuffer{ &self.name, &self.host, &self.port, &self.database, &self.username }) |buffer| {
            clearEditHistory(c, buffer);
            buffer.clear();
        }
        self.editing_id = try alloc.dupe(u8, profile.id);
        self.name.set(profile.name);
        self.host.set(profile.host);
        self.port.set(c.print("{d}", .{profile.port}));
        self.database.set(profile.database);
        self.username.set(profile.username);
        self.feedback = null;
        self.open = true;
        self.name.focus();
    }

    fn settings(self: *const ConnectionForm) connection.ValidationError!connection.Settings {
        return (connection.Input{
            .host = self.host.text(),
            .port = self.port.text(),
            .database = self.database.text(),
            .username = self.username.text(),
        }).settings();
    }
};

const Feedback = struct {
    message: []const u8,
    color: ui.Color = rust,
};

const Desktop = struct {
    client: backend.Client,
    profiles: store.Model,
    settings: settings_store.Settings = .{},
    api_key: ?[]u8 = null,
    api_key_error: ?[]const u8 = null,
    window: *nanoui.Window = undefined,
    page: Page = .Overview,
    form: ConnectionForm = .{},
    password: PasswordInput = .{},
    settings_port: ui.TextBuffer = .{},
    settings_feedback: ?Feedback = null,
    regenerate_popup: bool = false,
    config_copied: bool = false,
    config_expanded: bool = false,
    full_access_popup: bool = false,
    remove_popup: bool = false,
    pending_delete_id: ?[]u8 = null,
    active_id: ?[]u8 = null,
    closing: bool = false,
    last_status: backend.Status = .starting,
    status_feedback: ?Feedback = null,
    connections_feedback: ?Feedback = null,
    startup_warning: ?[]const u8 = null,
    last_activity_revision: usize = 0,
    last_connected_client_count: u32 = 0,
    frame_tick: u32 = 0,

    fn deinit(self: *Desktop) void {
        const alloc = self.client.alloc;
        self.form.clearEditing(alloc);
        if (self.pending_delete_id) |id| alloc.free(id);
        if (self.active_id) |id| alloc.free(id);
        self.pending_delete_id = null;
        self.active_id = null;
        if (self.api_key) |key| {
            @memset(key, 0);
            alloc.free(key);
        }
        self.api_key = null;
        self.profiles.deinit();
        self.client.deinit();
        for ([_]*ui.TextBuffer{ &self.form.name, &self.form.host, &self.form.port, &self.form.database, &self.form.username, &self.password.buffer, &self.settings_port }) |buffer| {
            buffer.deinit();
        }
    }

    fn loadApiKey(self: *Desktop) void {
        const alloc = self.client.alloc;
        const stored = vault.readApiKey(alloc) catch {
            self.api_key_error = "Could not read the MCP API key from Windows Credential Manager.";
            return;
        };
        if (stored) |key| {
            if (mcp_key.isValid(key)) {
                self.api_key = key;
                self.api_key_error = null;
                return;
            }
            alloc.free(key);
            self.api_key_error = "The stored MCP API key is invalid. Regenerate it in Settings.";
            return;
        }
        const generated = mcp_key.generate(self.client.io, alloc) catch {
            self.api_key_error = "Could not generate the MCP API key.";
            return;
        };
        vault.writeApiKey(alloc, generated) catch {
            alloc.free(generated);
            self.api_key_error = "Could not save the MCP API key in Windows Credential Manager.";
            return;
        };
        self.api_key = generated;
        self.api_key_error = null;
    }

    fn view(self: *Desktop, c: *ui.Context) void {
        const layout = ui.div(c).row().sizeFull().bg(theme.background);
        defer layout.end();
        self.sidebar(c);

        {
            const body = ui.div(c).column().grow().hFull().scrollY().p(26).gap(16);
            defer body.end();
            const heading = ui.div(c).row().wFull().itemsCenter();
            ui.text(c, @tagName(self.page), .{ .size = 32, .weight = .bold });
            ui.spacer(c);
            label(c, "READ-ONLY", theme.accent);
            heading.end();

            switch (self.page) {
                .Overview => {
                    self.controls(c);
                    self.metrics(c);
                    self.activityPanels(c);
                },
                .Connections => self.connections(c),
                .Activity => self.recentActivity(c, self.client.activity.count()),
                .Settings => self.settingsPage(c),
            }
        }

        if (kit.dialog(c, "full-access-unavailable", &self.full_access_popup, .{
            .title = "Full access is unavailable",
            .description = "Full access could allow writes and other database changes. This release is read-only. Nothing was started or changed.",
            .ok = "Close",
            .cancel = "",
            .close_button = false,
        })) |dialog| {
            _ = dialog.end();
        }
        if (kit.dialog(c, "remove-connection", &self.remove_popup, .{
            .title = "Delete saved connection?",
            .description = "This removes the saved connection and its password from Windows Credential Manager. If it is in use, the read-only MCP server stops.",
            .ok = "Delete",
            .ok_variant = .danger,
            .overlay_closable = false,
        })) |dialog| {
            const result = dialog.end();
            if (result == .ok) {
                if (self.pending_delete_id) |id| self.deleteProfile(id);
            }
        }
        if (!self.remove_popup) {
            if (self.pending_delete_id) |id| self.client.alloc.free(id);
            self.pending_delete_id = null;
        }
        if (kit.dialog(c, "regenerate-api-key", &self.regenerate_popup, .{
            .title = "Regenerate MCP API key?",
            .description = "The current key stops working immediately. If the MCP server is running it stops, and you must update the OpenCode config with the new key.",
            .ok = "Regenerate",
            .ok_variant = .danger,
            .overlay_closable = false,
        })) |dialog| {
            const result = dialog.end();
            if (result == .ok) self.regenerateApiKey();
        }
    }

    fn sidebar(self: *Desktop, c: *ui.Context) void {
        const panel = ui.div(c).column().w(180).hFull().p(16).gap(10).bg(sidebar_color);
        defer panel.end();

        ui.text(c, "QueryGate", .{ .size = 22, .weight = .bold });
        label(c, "LOCAL DATABASE GATEWAY", theme.muted);
        const divider = ui.div(c).wFull().h(1).bg(theme.border);
        divider.end();
        for (std.enums.values(Page)) |page| {
            if (kit.button(c, @tagName(page), .{
                .variant = if (self.page == page) .outline else .ghost,
                .selected = self.page == page,
                .full_width = true,
                .disabled = self.remove_popup or self.regenerate_popup,
            }).clicked and self.page != page) {
                self.closeInput(c);
                self.page = page;
            }
        }
        ui.spacer(c);
        label(c, "READ-ONLY GATEWAY", theme.accent);
        label(c, backendStatusText(self.client.status()), theme.muted);
        label(c, c.print("QueryGate v{s}", .{app_version.value}), theme.muted);
    }

    fn controls(self: *Desktop, c: *ui.Context) void {
        const panel = card(c).wFull();
        defer panel.end();

        const running = self.client.mcp != null and self.client.status() == .ready;
        const tint = if (running) theme.success else theme.muted;
        {
            const header = ui.div(c).row().wFull().itemsCenter().gap(10);
            defer header.end();
            ui.text(c, "MCP server", .{ .size = 18, .weight = .semibold });
            ui.spacer(c);
            const badge = ui.div(c).rounded(6).px(9).py(4).bg(tint.alpha(0.13));
            defer badge.end();
            label(c, if (running) "READ-ONLY  /  RUNNING" else "STOPPED", tint);
        }
        {
            const row = ui.div(c).row().wFull().itemsCenter().gap(16);
            defer row.end();
            {
                const count = ui.div(c).column().gap(2);
                defer count.end();
                if (running) {
                    ui.text(c, c.print("{d}", .{self.client.connected_client_count}), .{ .size = 52, .weight = .bold, .color = theme.accent });
                    ui.text(c, "Connected clients", .{ .size = 16, .weight = .semibold });
                    label(c, "Clients with an open MCP stream", theme.muted);
                } else {
                    ui.text(c, "MCP stopped", .{ .size = 22, .weight = .semibold });
                }
            }
            ui.spacer(c);
            const actions = ui.div(c).column().w(176).gap(8);
            defer actions.end();
            const port = if (self.client.mcp) |info| info.port else self.settings.mcp_port;
            label(c, c.print("127.0.0.1:{d}", .{port}), theme.muted);
            if (running) {
                if (kit.button(c, "Stop MCP", .{ .variant = .outline, .full_width = true }).clicked) {
                    self.config_copied = false;
                    self.config_expanded = false;
                    self.client.stopMcp() catch |err| self.setFeedback(err);
                }
            } else if (kit.button(c, "Start read-only", .{ .variant = .primary, .full_width = true }).clicked) {
                self.startReadOnly(c);
            }
            if (kit.button(c, "Start full access…", .{ .variant = .danger, .full_width = true }).clicked) self.full_access_popup = true;
            label(c, "Unavailable", rust);
        }

        const selected = self.profiles.selected();
        if (selected) |profile| {
            ui.text(c, c.print("Selected connection: {s}", .{profile.name}), .{ .size = 15, .weight = .semibold, .wrap = true });
            ui.text(c, c.print("{s}:{d}  /  {s}  /  {s}", .{ profile.host, profile.port, profile.database, profile.username }), .{ .size = 13, .color = theme.muted, .wrap = true });
            if (self.profiles.count() > 1) {
                label(c, c.print("{d} saved connections — change the selection on the Connections page.", .{self.profiles.count()}), theme.muted);
            }
        } else {
            label(c, "No saved connection selected.", theme.muted);
        }
        ui.text(c, if (selected != null)
            "Read-only queries against the selected SQL Server connection. No writes are permitted."
        else
            "Add a SQL Server connection to start the read-only MCP server.", .{ .size = 12, .color = theme.muted, .wrap = true });
        if (self.client.status() == .ready) {
            if (self.client.mcp) |mcp| self.openCodeConfig(c, mcp);
        }
        if (self.status_feedback) |feedback| {
            ui.text(c, feedback.message, .{ .size = 12, .color = feedback.color, .wrap = true });
        }
    }

    fn clearCopied(context: ?*anyopaque) callconv(.c) void {
        const self: *Desktop = @ptrCast(@alignCast(context.?));
        self.config_copied = false;
        self.requestFrame();
    }

    fn configSpans(c: *ui.Context, json: []const u8) []const ui.Span {
        const raw = json_highlight.scan(c.alloc(), json) catch return &.{};
        const spans = c.alloc().alloc(ui.Span, raw.len) catch return &.{};
        for (raw, 0..) |span, i| {
            spans[i] = .{
                .start = @intCast(span.start),
                .end = @intCast(span.end),
                .color = switch (span.kind) {
                    .key => theme.accent,
                    .string => theme.success,
                    .literal => theme.warning,
                },
            };
        }
        return spans;
    }

    fn openCodeConfig(self: *Desktop, c: *ui.Context, mcp: backend.McpInfo) void {
        const json = c.print(
            "{{\n" ++
                "  \"$schema\": \"https://opencode.ai/config.json\",\n" ++
                "  \"mcp\": {{\n" ++
                "    \"servers\": {{\n" ++
                "      \"querygate\": {{\n" ++
                "        \"type\": \"remote\",\n" ++
                "        \"url\": \"http://127.0.0.1:{d}/mcp\",\n" ++
                "        \"oauth\": false,\n" ++
                "        \"headers\": {{\n" ++
                "          \"Authorization\": \"Bearer {s}\"\n" ++
                "        }}\n" ++
                "      }}\n" ++
                "    }}\n" ++
                "  }}\n" ++
                "}}", .{ mcp.port, mcp.token });
        {
            const divider = ui.div(c).wFull().h(1).bg(theme.border);
            divider.end();
        }
        if (kit.collapsible(c, "opencode-config", "OpenCode MCP config", &self.config_expanded)) |section| {
            defer section.end();
            {
                const header = ui.div(c).row().wFull().itemsCenter().gap(10);
                defer header.end();
                label(c, "opencode.json", theme.muted);
                ui.spacer(c);
                if (kit.button(c, if (self.config_copied) "Copied" else "Copy JSON", .{ .variant = .outline, .size = .sm }).clicked) {
                    clipboard.writeText(self.client.alloc, json) catch {
                        self.status_feedback = .{ .message = "Could not copy to the clipboard." };
                        return;
                    };
                    self.config_copied = true;
                    nanoui.App.after(1800, self, Desktop.clearCopied);
                    self.requestFrame();
                }
            }
            {
                const code = ui.div(c).column().wFull().p(14).rounded(8).bg(theme.background).border(theme.border);
                defer code.end();
                code.c.node(code.index).style.selectable = true;
                // NanoUI's scroll_x bar is paint-only in 0.16 (no drag handling),
                // so render the full JSON as wrapped, indented lines instead.
                const shown = json_display.indentNonBreaking(c.alloc(), json) catch json;
                ui.richText(c, shown, configSpans(c, shown), .{ .size = 12, .mono = true, .line_height = 18, .color = theme.text, .wrap = true });
            }
            label(c, "Paste into opencode.json. Stable across restarts; regenerate the API key in Settings to rotate it.", theme.muted);
        }
    }

    fn setFeedback(self: *Desktop, err: anyerror) void {
        self.status_feedback = .{ .message = switch (err) {
            error.PortOccupied => "The MCP port is already in use.",
            error.NoConnection => "Add a connection before starting.",
            error.InvalidRequest => "The MCP port or API key is invalid.",
            error.Timeout => "The backend did not respond in time.",
            error.BackendExited => "The backend process exited unexpectedly.",
            error.WriteFailed => "The backend process exited unexpectedly.",
            else => "Backend error.",
        } };
    }

    fn closeInput(self: *Desktop, c: *ui.Context) void {
        self.form.clearEditing(self.client.alloc);
        self.password.reset(c);
        self.form.open = false;
        self.form.feedback = null;
        self.status_feedback = null;
    }

    fn saveProfiles(self: *Desktop) bool {
        const alloc = self.client.alloc;
        const path = vault.connectionStorePath(alloc) catch return false;
        defer alloc.free(path);
        self.profiles.save(self.client.io, path) catch return false;
        return true;
    }

    fn reloadProfiles(self: *Desktop) void {
        const alloc = self.client.alloc;
        const path = vault.connectionStorePath(alloc) catch return;
        defer alloc.free(path);
        const loaded = store.Model.load(alloc, self.client.io, path) catch return;
        self.profiles.deinit();
        self.profiles = loaded;
    }

    fn setActiveId(self: *Desktop, id: []const u8) !void {
        const copy = try self.client.alloc.dupe(u8, id);
        if (self.active_id) |old| self.client.alloc.free(old);
        self.active_id = copy;
    }

    fn clearActive(self: *Desktop) !void {
        if (self.active_id == null and self.client.settings == null and self.client.mcp == null) return;
        self.client.clearConnection() catch |err| {
            if (!backend.isTerminal(self.client.status())) return err;
        };
        if (self.active_id) |id| self.client.alloc.free(id);
        self.active_id = null;
    }

    fn openAddForm(self: *Desktop, c: *ui.Context) void {
        self.form.clearEditing(self.client.alloc);
        self.form.beginAdd(c);
        self.password.reset(c);
        self.connections_feedback = null;
    }

    fn openEditForm(self: *Desktop, profile: *const store.Profile, c: *ui.Context) void {
        self.form.beginEdit(self.client.alloc, profile, c) catch {
            self.connections_feedback = .{ .message = "Out of memory." };
            return;
        };
        self.password.reset(c);
        self.connections_feedback = null;
        self.status_feedback = null;
    }

    fn requestDelete(self: *Desktop, id: []const u8) void {
        const copy = self.client.alloc.dupe(u8, id) catch return;
        if (self.pending_delete_id) |old| self.client.alloc.free(old);
        self.pending_delete_id = copy;
        self.remove_popup = true;
    }

    fn selectProfile(self: *Desktop, id: []const u8) void {
        if (self.profiles.selected_id) |selected| {
            if (std.mem.eql(u8, selected, id)) return;
        }
        self.clearActive() catch |err| {
            self.connections_feedback = .{ .message = backendErrorMessage(err) };
            return;
        };
        self.profiles.setSelected(id) catch {
            self.connections_feedback = .{ .message = "Could not select the saved connection." };
            return;
        };
        if (!self.saveProfiles()) {
            self.connections_feedback = .{ .message = "Could not save the connections file." };
            return;
        }
        self.connections_feedback = null;
        self.status_feedback = null;
    }

    fn deleteProfile(self: *Desktop, id: []const u8) void {
        const alloc = self.client.alloc;
        const is_active = if (self.active_id) |active| std.mem.eql(u8, active, id) else false;
        if (is_active) {
            self.clearActive() catch |err| {
                self.connections_feedback = .{ .message = backendErrorMessage(err) };
                return;
            };
        }
        vault.delete(alloc, id) catch {
            self.connections_feedback = .{ .message = "Could not delete the saved password from Windows Credential Manager." };
            return;
        };
        if (self.profiles.remove(id)) |removed_value| {
            var removed = removed_value;
            removed.deinit(alloc);
        }
        self.profiles.ensureSelection() catch {};
        if (!self.saveProfiles()) {
            self.connections_feedback = .{ .message = "Could not save the connections file." };
            return;
        }
        self.connections_feedback = null;
        self.status_feedback = null;
    }

    fn startReadOnly(self: *Desktop, c: *ui.Context) void {
        const alloc = self.client.alloc;
        const profile = self.profiles.selected() orelse {
            self.page = .Connections;
            if (self.profiles.count() == 0) self.openAddForm(c);
            return;
        };
        if (self.active_id) |active| {
            if (std.mem.eql(u8, active, profile.id) and self.client.settings != null) {
                self.startMcp();
                return;
            }
        }
        const password = vault.read(alloc, profile.id) catch {
            self.status_feedback = .{ .message = "Could not read the saved password from Windows Credential Manager." };
            return;
        };
        if (password == null) {
            self.status_feedback = null;
            self.page = .Connections;
            self.openEditForm(profile, c);
            self.form.feedback = .{ .message = "Enter the password to continue." };
            return;
        }
        defer alloc.free(password.?);
        const settings = profile.settings() catch {
            self.status_feedback = .{ .message = "The saved connection is invalid. Edit it on the Connections page." };
            return;
        };
        self.client.setConnection(settings, password.?) catch |err| {
            self.setFeedback(err);
            return;
        };
        self.setActiveId(profile.id) catch {
            self.status_feedback = .{ .message = "Could not track the active connection." };
            return;
        };
        self.status_feedback = null;
        self.startMcp();
    }

    fn startMcp(self: *Desktop) void {
        const key = self.api_key orelse {
            self.status_feedback = .{ .message = self.api_key_error orelse "The MCP API key is not available. Regenerate it in Settings." };
            return;
        };
        self.config_copied = false;
        self.config_expanded = false;
        if (self.client.startMcp(self.settings.mcp_port, key)) |_| {} else |err| self.setFeedback(err);
    }

    fn settingsPage(self: *Desktop, c: *ui.Context) void {
        {
            const panel = card(c).wFull();
            defer panel.end();
            ui.text(c, "MCP server port", .{ .size = 18, .weight = .semibold });
            label(c, "Loopback port for the read-only MCP endpoint. Changing it stops a running MCP server and updates the OpenCode config URL.", theme.muted);
            {
                const row = ui.div(c).row().wFull().gap(10).itemsEnd();
                defer row.end();
                {
                    const field = ui.div(c).column().w(140);
                    defer field.end();
                    _ = inputField(c, "MCP port", &self.settings_port, .{ .filter = numericCharacter });
                }
                if (kit.button(c, "Save port", .{ .variant = .primary, .disabled = self.regenerate_popup }).clicked) {
                    self.saveSettingsPort();
                }
                label(c, c.print("Current: {d}", .{self.settings.mcp_port}), theme.muted);
            }
        }
        {
            const panel = card(c).wFull();
            defer panel.end();
            ui.text(c, "MCP API key", .{ .size = 18, .weight = .semibold });
            label(c, "Persistent key stored in Windows Credential Manager for this Windows user. OpenCode sends it as Authorization: Bearer <key>; it is not a database credential.", theme.muted);
            if (self.api_key) |key| {
                {
                    const box = ui.div(c).row().wFull().p(12).rounded(8).bg(theme.background).border(theme.border);
                    defer box.end();
                    box.c.node(box.index).style.selectable = true;
                    ui.text(c, key, .{ .size = 14, .mono = true, .color = theme.text, .wrap = true });
                }
                {
                    const actions = ui.div(c).row().gap(10).itemsCenter().wrapRows(8);
                    defer actions.end();
                    if (kit.button(c, "Copy key", .{ .variant = .outline, .disabled = self.regenerate_popup }).clicked) {
                        clipboard.writeText(self.client.alloc, key) catch {
                            self.settings_feedback = .{ .message = "Could not copy the API key to the clipboard." };
                            return;
                        };
                        self.settings_feedback = .{ .message = "MCP API key copied.", .color = theme.success };
                    }
                    if (kit.button(c, "Regenerate API key", .{ .variant = .outline, .disabled = self.regenerate_popup }).clicked) {
                        self.regenerate_popup = true;
                    }
                }
            } else {
                label(c, self.api_key_error orelse "No MCP API key is available.", rust);
                if (kit.button(c, "Regenerate API key", .{ .variant = .outline, .disabled = self.regenerate_popup }).clicked) {
                    self.regenerate_popup = true;
                }
            }
            label(c, "OpenCode config is shown on Overview while the MCP server is running. Regenerating stops a running MCP server and requires updating OpenCode with the new key.", theme.muted);
        }
        {
            const panel = card(c).wFull();
            defer panel.end();
            ui.text(c, "About", .{ .size = 18, .weight = .semibold });
            ui.text(c, c.print("QueryGate v{s}", .{app_version.value}), .{ .size = 15, .weight = .semibold });
            label(c, "Read-only SQL Server gateway for OpenCode. Windows x64.", theme.muted);
        }
        if (self.settings_feedback) |feedback| {
            ui.text(c, feedback.message, .{ .size = 12, .color = feedback.color, .wrap = true });
        }
    }

    fn saveSettingsPort(self: *Desktop) void {
        const alloc = self.client.alloc;
        const port = settings_store.parsePort(self.settings_port.text()) catch {
            self.settings_feedback = .{ .message = "Enter a numeric port between 1 and 65535." };
            return;
        };
        if (port == self.settings.mcp_port) {
            self.settings_feedback = .{ .message = "MCP port is unchanged.", .color = theme.muted };
            return;
        }
        if (self.client.mcp != null) {
            self.client.stopMcp() catch |err| {
                self.settings_feedback = .{ .message = backendErrorMessage(err) };
                return;
            };
        }
        const path = vault.settingsStorePath(alloc) catch {
            self.settings_feedback = .{ .message = "Could not locate the settings file." };
            return;
        };
        defer alloc.free(path);
        const next = settings_store.Settings{ .mcp_port = port };
        settings_store.save(next, alloc, self.client.io, path) catch {
            self.settings_feedback = .{ .message = "Could not save the settings file." };
            return;
        };
        self.settings = next;
        self.config_copied = false;
        self.config_expanded = false;
        self.settings_feedback = .{ .message = "MCP port saved. Use Start read-only on Overview to restart on the new port.", .color = theme.success };
    }

    fn regenerateApiKey(self: *Desktop) void {
        const alloc = self.client.alloc;
        if (self.client.mcp != null) {
            self.client.stopMcp() catch |err| {
                self.settings_feedback = .{ .message = backendErrorMessage(err) };
                return;
            };
        }
        const fresh = mcp_key.generate(self.client.io, alloc) catch {
            self.settings_feedback = .{ .message = "Could not generate a new MCP API key." };
            return;
        };
        vault.writeApiKey(alloc, fresh) catch {
            alloc.free(fresh);
            self.settings_feedback = .{ .message = "Could not save the new MCP API key in Windows Credential Manager." };
            return;
        };
        if (self.api_key) |old| {
            @memset(old, 0);
            alloc.free(old);
        }
        self.api_key = fresh;
        self.api_key_error = null;
        self.config_copied = false;
        self.config_expanded = false;
        self.status_feedback = null;
        self.settings_feedback = .{ .message = "MCP API key regenerated. Update your OpenCode config with the new key.", .color = theme.success };
    }

    fn connections(self: *Desktop, c: *ui.Context) void {
        if (self.form.open) {
            self.connectionForm(c);
            return;
        }
        const panel = card(c).wFull();
        defer panel.end();
        {
            const header = ui.div(c).row().wFull().itemsCenter();
            defer header.end();
            ui.text(c, "Saved connections", .{ .size = 18, .weight = .semibold });
            ui.spacer(c);
            if (kit.button(c, "Add connection", .{ .variant = .primary, .disabled = self.remove_popup }).clicked) {
                self.openAddForm(c);
            }
        }
        label(c, "Passwords are stored in Windows Credential Manager for this Windows user. Select a connection, then start read-only on Overview.", theme.muted);
        if (self.startup_warning) |warning| label(c, warning, rust);
        if (self.connections_feedback) |feedback| {
            ui.text(c, feedback.message, .{ .size = 12, .color = feedback.color, .wrap = true });
        }
        if (self.profiles.count() == 0) {
            ui.text(c, "No saved connections", .{ .size = 15, .weight = .semibold });
            label(c, "Add a SQL Server connection to enable read-only queries.", theme.muted);
            return;
        }
        for (self.profiles.itemsSlice()) |profile| {
            const is_selected = if (self.profiles.selected_id) |selected|
                std.mem.eql(u8, selected, profile.id)
            else
                false;
            const row = ui.div(c).column().wFull().gap(6).p(12).rounded(8).bg(if (is_selected) theme.surface_hover else theme.background).border(if (is_selected) theme.accent else theme.border);
            defer row.end();
            {
                const top = ui.div(c).row().wFull().itemsCenter().gap(8).wrapRows(6);
                defer top.end();
                ui.text(c, profile.name, .{ .size = 16, .weight = .semibold });
                if (is_selected) label(c, "SELECTED", theme.accent);
                ui.spacer(c);
                if (kit.button(c, "Select", .{
                    .variant = if (is_selected) .outline else .primary,
                    .selected = is_selected,
                    .disabled = is_selected or self.remove_popup,
                }).clicked) {
                    self.selectProfile(profile.id);
                }
                if (kit.button(c, "Edit", .{ .variant = .outline, .disabled = self.remove_popup }).clicked) {
                    self.openEditForm(&profile, c);
                }
                if (kit.button(c, "Delete", .{ .variant = .danger, .disabled = self.remove_popup }).clicked) {
                    self.requestDelete(profile.id);
                }
            }
            ui.text(c, c.print("{s}:{d}  /  {s}", .{ profile.host, profile.port, profile.database }), .{ .size = 14, .wrap = true });
            label(c, c.print("SQL Server Authentication  /  Username: {s}", .{profile.username}), theme.muted);
        }
    }

    fn connectionForm(self: *Desktop, c: *ui.Context) void {
        const panel = card(c).wFull();
        defer panel.end();
        const title = if (self.form.editing_id == null) "Add SQL Server connection" else "Edit SQL Server connection";
        ui.text(c, title, .{ .size = 18, .weight = .semibold });
        label(c, "Credentials are sent only to the bundled backend over the private pipe.", theme.muted);

        const name_changed = inputField(c, "Connection name", &self.form.name, .{ .placeholder = "e.g. Reporting" }).changed;
        var identity_changed = false;
        {
            const row = ui.div(c).row().wFull().gap(12);
            defer row.end();
            {
                const host = ui.div(c).column().w(0).grow();
                defer host.end();
                identity_changed = inputField(c, "Host", &self.form.host, .{ .placeholder = "example.invalid" }).changed;
            }
            const port = ui.div(c).column().w(114);
            defer port.end();
            identity_changed = inputField(c, "Port", &self.form.port, .{ .filter = numericCharacter }).changed or identity_changed;
        }
        identity_changed = inputField(c, "Database", &self.form.database, .{}).changed or identity_changed;
        {
            const auth = ui.div(c).column().gap(3);
            defer auth.end();
            label(c, "Authentication", theme.muted);
            ui.text(c, "SQL Server Authentication", .{ .size = 14 });
        }
        identity_changed = inputField(c, "Username", &self.form.username, .{}).changed or identity_changed;
        if (identity_changed) {
            self.password.clear(c);
            self.form.feedback = null;
        } else if (name_changed) {
            self.form.feedback = null;
        }
        _ = self.password.field(c, "Password");
        if (self.form.editing_id != null) {
            label(c, "Leave the password blank to keep the saved password.", theme.muted);
        }
        if (self.form.feedback) |feedback| {
            ui.text(c, feedback.message, .{ .size = 12, .color = feedback.color, .wrap = true });
        }

        const actions = ui.div(c).row().gap(10).wrapRows(8);
        defer actions.end();
        if (kit.button(c, "Cancel", .{}).clicked) {
            self.closeInput(c);
            return;
        }
        const test_clicked = kit.button(c, "Test connection", .{ .variant = .outline }).clicked;
        const save_clicked = kit.button(c, "Save connection", .{ .variant = .primary }).clicked;
        if (!test_clicked and !save_clicked) return;

        const alloc = self.client.alloc;
        const normalized_name = store.normalizeName(alloc, self.form.name.text()) catch |err| {
            self.form.feedback = .{ .message = switch (err) {
                error.InvalidName => "Enter a connection name (up to 100 characters).",
                error.OutOfMemory => "Out of memory.",
            } };
            return;
        };
        defer alloc.free(normalized_name);
        if (self.profiles.nameTaken(normalized_name, self.form.editing_id)) {
            self.form.feedback = .{ .message = "A saved connection with that name already exists." };
            return;
        }
        const settings = self.form.settings() catch |err| {
            self.form.feedback = .{ .message = switch (err) {
                error.InvalidHost => "Enter a host name or IP address (up to 255 bytes). Put the port in its own field.",
                error.InvalidPort => "Enter a numeric port between 1 and 65535.",
                error.InvalidDatabase => "Enter a database name (up to 255 bytes, no control characters).",
                error.InvalidUsername => "Enter a username (up to 255 bytes, no control characters).",
            } };
            return;
        };

        const typed = self.password.buffer.text();
        var stored_password: ?[]u8 = null;
        defer if (stored_password) |pw| alloc.free(pw);
        var password: []const u8 = typed;
        if (typed.len == 0) {
            const editing = self.form.editing_id orelse {
                self.form.feedback = .{ .message = "Enter a password to continue." };
                return;
            };
            stored_password = vault.read(alloc, editing) catch {
                self.form.feedback = .{ .message = "Could not read the saved password from Windows Credential Manager." };
                return;
            };
            if (stored_password == null) {
                self.form.feedback = .{ .message = "No saved password found. Enter the password to continue." };
                return;
            }
            password = stored_password.?;
        }

        if (test_clicked) {
            const result = self.client.testConnection(settings, password) catch |err| {
                self.form.feedback = .{ .message = backendErrorMessage(err) };
                return;
            };
            self.form.feedback = switch (result) {
                .ok => .{ .message = "Connection test passed.", .color = theme.success },
                .auth_failed => .{ .message = "Authentication failed. Check the username and password." },
                .connect_failed => .{ .message = "Could not connect to the server. Check the host, port and database." },
            };
            return;
        }

        const editing = self.form.editing_id;
        var generated_id: ?[]u8 = null;
        defer if (generated_id) |id| alloc.free(id);
        const profile_id: []const u8 = if (editing) |id| id else blk: {
            generated_id = store.newId(self.client.io, alloc) catch {
                self.form.feedback = .{ .message = "Out of memory." };
                return;
            };
            break :blk generated_id.?;
        };
        // Saves the typed password, or re-affirms the stored one on an edit
        // with a blank password (also refreshing the credential's username).
        vault.write(alloc, profile_id, settings.username.text(), password) catch |err| {
            self.form.feedback = .{ .message = switch (err) {
                error.InvalidPasswordLength => "The password is too long to store in Windows Credential Manager.",
                else => "Could not save the password in Windows Credential Manager.",
            } };
            return;
        };

        const draft = store.Draft{
            .name = normalized_name,
            .host = self.form.host.text(),
            .port = self.form.port.text(),
            .database = self.form.database.text(),
            .username = self.form.username.text(),
        };
        const new_profile = store.makeProfile(alloc, profile_id, draft) catch {
            if (editing == null) vault.delete(alloc, profile_id) catch {};
            self.form.feedback = .{ .message = "Check the connection fields and try again." };
            return;
        };
        var profile = new_profile;

        if (editing) |id| {
            if (self.active_id) |active| {
                if (std.mem.eql(u8, active, id)) self.clearActive() catch {};
            }
            self.profiles.replace(id, profile) catch {
                profile.deinit(alloc);
                self.form.feedback = .{ .message = "Could not update the saved connection." };
                return;
            };
        } else {
            // Adding selects the new profile, so any running/configured backend
            // for the previous selection must be stopped before switching.
            if (self.active_id != null or self.client.settings != null or self.client.mcp != null) {
                self.clearActive() catch |err| {
                    profile.deinit(alloc);
                    vault.delete(alloc, profile_id) catch {};
                    self.form.feedback = .{ .message = backendErrorMessage(err) };
                    return;
                };
            }
            self.profiles.add(profile) catch {
                profile.deinit(alloc);
                vault.delete(alloc, profile_id) catch {};
                self.form.feedback = .{ .message = "Out of memory." };
                return;
            };
            self.profiles.setSelected(profile_id) catch {
                if (self.profiles.remove(profile_id)) |removed_value| {
                    var removed = removed_value;
                    removed.deinit(alloc);
                }
                vault.delete(alloc, profile_id) catch {};
                self.form.feedback = .{ .message = "Out of memory." };
                return;
            };
        }

        if (!self.saveProfiles()) {
            if (editing == null) {
                if (self.profiles.remove(profile_id)) |removed_value| {
                    var removed = removed_value;
                    removed.deinit(alloc);
                }
                self.profiles.ensureSelection() catch {};
                vault.delete(alloc, profile_id) catch {};
            } else {
                self.reloadProfiles();
            }
            self.form.feedback = .{ .message = "Could not save the connections file." };
            return;
        }
        self.closeInput(c);
        self.connections_feedback = null;
    }

    fn shouldClose(context: *anyopaque, _: *nanoui.Window) bool {
        const self: *Desktop = @ptrCast(@alignCast(context));
        if (backend.isTerminal(self.client.status())) return true;
        if (self.closing) return false;
        self.closing = true;
        self.client.shutdown() catch {};
        return false;
    }

    fn refreshTitle(self: *Desktop) void {
        @setEvalBranchQuota(10000);
        const title = switch (self.client.status()) {
            inline else => |state| comptime titleCaption(titleText(state)),
        };
        if (self.window.surface) |surface| {
            _ = SetWindowTextW(surface.nativeHandle(), title);
            surface.requestFrame();
        }
    }

    fn requestFrame(self: *Desktop) void {
        if (self.window.surface) |surface| surface.requestFrame();
    }

    fn tick(context: ?*anyopaque) callconv(.c) void {
        const self: *Desktop = @ptrCast(@alignCast(context.?));
        self.client.poll();
        if (self.last_status != self.client.status()) {
            self.last_status = self.client.status();
            self.refreshTitle();
        }
        const rev = self.client.activity.revision;
        const client_count = self.client.connected_client_count;
        if (rev != self.last_activity_revision or client_count != self.last_connected_client_count) {
            self.last_activity_revision = rev;
            self.last_connected_client_count = client_count;
            self.requestFrame();
        }
        self.frame_tick +%= 1;
        if (self.frame_tick % 20 == 0 and (self.page == .Overview or self.page == .Activity)) {
            self.requestFrame();
        }
        if (self.closing and backend.isTerminal(self.client.status())) {
            self.window.close();
            return;
        }
        nanoui.App.after(50, self, tick);
    }

    fn metrics(self: *Desktop, c: *ui.Context) void {
        const stats = activity.stats(&self.client.activity);
        const row = ui.div(c).row().wFull().gap(12);
        defer row.end();
        metric(c, "Tool calls", c.print("{d}", .{stats.received}), theme.text);
        metric(c, "Rejected", c.print("{d}", .{stats.rejected}), rust);
        metric(c, "Avg. completed query", c.print("{d} ms", .{stats.average_ms}), theme.text);
    }

    fn activityPanels(self: *Desktop, c: *ui.Context) void {
        if (c.size.w < 925) {
            self.activityChart(c);
            self.recentActivity(c, 6);
            return;
        }

        const row = ui.div(c).row().wFull().gap(12).itemsStart();
        defer row.end();
        {
            const plot = ui.div(c).column().w(0).grow();
            defer plot.end();
            self.activityChart(c);
        }
        const recent_panel = ui.div(c).column().w(275);
        defer recent_panel.end();
        self.recentActivity(c, 6);
    }

    fn activityChart(self: *Desktop, c: *ui.Context) void {
        const panel = card(c).wFull();
        defer panel.end();
        {
            const heading = ui.div(c).row().wFull().itemsCenter().gap(14);
            defer heading.end();
            ui.text(c, "Tool activity", .{ .size = 18, .weight = .semibold });
            ui.spacer(c);
            label(c, "Completed", theme.accent);
            label(c, "Rejected", rust);
        }
        label(c, "Last 30 minutes  /  2-minute buckets", theme.muted);
        {
            const chart = ui.div(c).row().wFull().h(78).itemsEnd().gap(7).px(6).border(theme.border).rounded(5).bg(theme.background);
            defer chart.end();
            const buckets = activity.buckets(&self.client.activity, nowMs(self.client.io));
            const chart_height: f32 = 78;
            var max_total: u32 = 0;
            for (buckets) |bucket| {
                const total = bucket.completed + bucket.rejected;
                if (total > max_total) max_total = total;
            }
            const scale: f32 = if (max_total == 0) 0 else chart_height / @as(f32, @floatFromInt(max_total));
            for (buckets) |bucket| {
                const bar = ui.div(c).column().w(0).grow();
                defer bar.end();
                if (bucket.rejected > 0) {
                    const rejected_h = @max(@as(f32, @floatFromInt(bucket.rejected)) * scale, 1.0);
                    const rejected = ui.div(c).wFull().h(rejected_h).bg(rust);
                    rejected.end();
                }
                const completed_h = if (bucket.completed > 0)
                    @max(@as(f32, @floatFromInt(bucket.completed)) * scale, 1.0)
                else
                    0.0;
                const completed = ui.div(c).wFull().h(completed_h).bg(theme.accent);
                completed.end();
            }
        }
        const scale = ui.div(c).row().wFull();
        label(c, "30 min ago", theme.muted);
        ui.spacer(c);
        label(c, "Now", theme.muted);
        scale.end();
    }

    fn recentActivity(self: *Desktop, c: *ui.Context, limit: usize) void {
        const panel = card(c).wFull();
        defer panel.end();
        ui.text(c, "Recent activity", .{ .size = 18, .weight = .semibold });
        if (self.client.activity.count() == 0) {
            label(c, "No tool calls yet.", theme.muted);
            return;
        }
        const now = nowMs(self.client.io);
        const n = @min(limit, self.client.activity.count());
        for (0..n) |i| {
            const entry = self.client.activity.newest(i).?;
            const age_ms: i64 = @max(now - entry.at_ms, 0);
            const age_s: i64 = @divTrunc(age_ms, 1000);
            const time = if (age_s < 60)
                c.print("{d}s ago", .{age_s})
            else if (age_s < 3600)
                c.print("{d}m ago", .{@divTrunc(age_s, 60)})
            else
                c.print("{d}h ago", .{@divTrunc(age_s, 3600)});
            const sql = if (self.page == .Activity) entry.sqlText() else "";
            switch (entry.outcome) {
                .completed => {
                    const measurement = if (entry.operation == .query)
                        c.print("{d} ms · {d} rows", .{ entry.duration_ms, entry.row_count })
                    else
                        c.print("{d} ms", .{entry.duration_ms});
                    activityRow(c, entry.operation.label(), time, "Completed", measurement, theme.success, sql, entry.sql_truncated);
                },
                .rejected => {
                    const outcome = if (entry.reason) |reason| activity.reasonLabel(reason) else "Rejected";
                    activityRow(c, entry.operation.label(), time, outcome, "", rust, sql, entry.sql_truncated);
                },
            }
        }
    }
};

fn backendStatusText(status: backend.Status) []const u8 {
    return switch (status) {
        .starting => "Backend: starting…",
        .ready => "Backend: ready",
        .occupied => "Backend: port occupied",
        .launch_failed => "Backend: launch failed",
        .startup_timeout => "Backend: timed out",
        .protocol_failed => "Backend: protocol error",
        .backend_exited => "Backend: exited",
        .stopped => "Backend: stopped",
        .stop_failed => "Backend: stop failed",
    };
}

fn titleText(status: backend.Status) []const u8 {
    return switch (status) {
        .starting => "Starting backend…",
        .ready => "Ready",
        .occupied => "Port occupied",
        .launch_failed => "Backend launch failed",
        .startup_timeout => "Backend startup timed out",
        .protocol_failed => "Backend protocol error",
        .backend_exited => "Backend exited",
        .stopped => "Backend stopped",
        .stop_failed => "Backend stop failed",
    };
}

fn titleCaption(comptime text: []const u8) [:0]const u16 {
    return std.unicode.utf8ToUtf16LeStringLiteral("QueryGate - " ++ text);
}

fn backendErrorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.Timeout => "The backend did not respond in time.",
        error.BackendExited => "The backend process exited unexpectedly.",
        error.WriteFailed => "The backend process exited unexpectedly.",
        error.NotStarted => "The backend is not running.",
        else => "Backend error.",
    };
}

fn inputField(c: *ui.Context, title: []const u8, buffer: *ui.TextBuffer, options: ui.TextFieldOptions) ui.TextFieldResult {
    const field = ui.div(c).column().wFull().gap(3);
    defer field.end();
    label(c, title, theme.muted);
    var opts = options;
    opts.label = title;
    opts.width = .fill;
    return ui.textField(c, buffer, opts);
}

fn clearEditHistory(c: *ui.Context, buffer: *const ui.TextBuffer) void {
    if (c.edits.fetchRemove(buffer.last_id)) |edit| {
        var undo = edit.value.undo;
        undo.deinit(c.gpa);
    }
}

fn numericCharacter(cp: u21) ?u21 {
    return if (cp >= '0' and cp <= '9') cp else null;
}

fn label(c: *ui.Context, value: []const u8, color: ui.Color) void {
    ui.text(c, value, .{ .size = 12, .color = color });
}

fn card(c: *ui.Context) ui.Div {
    return ui.div(c).column().gap(9).p(16).rounded(10).bg(theme.surface).border(theme.border);
}

fn detail(c: *ui.Context, title: []const u8, description: []const u8) void {
    const panel = card(c).wFull();
    defer panel.end();
    ui.text(c, title, .{ .size = 18, .weight = .semibold });
    ui.text(c, description, .{ .size = 13, .color = theme.muted, .wrap = true });
}

fn metric(c: *ui.Context, title: []const u8, value: []const u8, tint: ui.Color) void {
    const panel = card(c).w(0).grow();
    defer panel.end();
    label(c, title, theme.muted);
    ui.text(c, value, .{ .size = 28, .weight = .bold, .color = tint });
}

fn nowMs(io: std.Io) i64 {
    const ns = std.Io.Timestamp.now(io, .real).nanoseconds; // i96
    return @intCast(@divTrunc(ns, std.time.ns_per_ms));
}

fn activityRow(c: *ui.Context, operation: []const u8, time: []const u8, outcome: []const u8, duration: []const u8, color: ui.Color, sql: []const u8, sql_truncated: bool) void {
    const entry = ui.div(c).column().wFull().gap(3).px(8).py(6).rounded(5).bg(theme.background);
    defer entry.end();
    {
        const heading = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer heading.end();
        label(c, operation, theme.text);
        ui.spacer(c);
        label(c, time, theme.muted);
    }
    {
        const status = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer status.end();
        label(c, outcome, color);
        if (duration.len != 0) {
            ui.spacer(c);
            label(c, duration, theme.muted);
        }
    }
    if (sql.len != 0) {
        const preview = c.print("{s}{s}", .{ sql, if (sql_truncated) "…" else "" });
        ui.text(c, preview, .{ .size = 12, .mono = true, .color = theme.muted, .wrap = true });
    }
}

pub fn main(init: std.process.Init) !void {
    var desktop = Desktop{
        .client = backend.Client.init(init.gpa, init.io),
        .profiles = store.Model.init(init.gpa),
    };
    defer desktop.deinit();

    if (vault.connectionStorePath(init.gpa)) |path| {
        defer init.gpa.free(path);
        if (store.Model.load(init.gpa, init.io, path)) |loaded| {
            desktop.profiles.deinit();
            desktop.profiles = loaded;
        } else |_| {
            desktop.startup_warning = "Saved connections could not be loaded and were ignored.";
        }
    } else |_| {
        desktop.startup_warning = "Saved connections could not be located.";
    }
    if (vault.settingsStorePath(init.gpa)) |path| {
        defer init.gpa.free(path);
        if (settings_store.load(init.gpa, init.io, path)) |loaded| {
            desktop.settings = loaded;
        } else |_| {
            desktop.startup_warning = "Saved settings could not be loaded; using the default MCP port.";
        }
    } else |_| {
        desktop.startup_warning = "Saved settings could not be located; using the default MCP port.";
    }
    {
        var port_buf: [8]u8 = undefined;
        const port_text = std.fmt.bufPrint(&port_buf, "{d}", .{desktop.settings.mcp_port}) catch "8765";
        desktop.settings_port.set(port_text);
    }
    desktop.loadApiKey();

    const app = try nanoui.App.create(init, .{ .name = "QueryGate" });
    defer app.destroy();
    desktop.window = try app.newWindow(.{
        .title = "QueryGate",
        .icon = @embedFile("win/querygate.ico"),
        .width = 1040,
        .height = 780,
        .min_width = 760,
        .min_height = 500,
        .theme = theme,
        .should_close = .{ .ctx = &desktop, .func = Desktop.shouldClose },
        .content = .{ .view = .init(&desktop, Desktop.view) },
    });

    const exe_dir = std.process.executableDirPathAlloc(init.io, init.gpa) catch null;
    defer if (exe_dir) |d| init.gpa.free(d);
    const sidecar = if (exe_dir) |d| backend.sidecarPath(init.gpa, d) catch null else null;
    defer if (sidecar) |p| init.gpa.free(p);
    const has_sidecar = if (sidecar) |p| blk: {
        std.Io.Dir.accessAbsolute(init.io, p, .{}) catch break :blk false;
        break :blk true;
    } else false;
    if (has_sidecar) {
        // A failed launch is not fatal to the window: client.status() carries the
        // reason and it is surfaced in the title and sidebar below.
        desktop.client.startSidecar(sidecar.?, desktop.settings.mcp_port) catch {};
    } else {
        const cwd = try std.process.currentPathAlloc(init.io, init.gpa);
        defer init.gpa.free(cwd);
        desktop.client.start(python_path, cwd, desktop.settings.mcp_port) catch {};
    }
    desktop.last_status = desktop.client.status();
    desktop.refreshTitle();

    nanoui.App.after(50, &desktop, Desktop.tick);
    try app.run();
}
