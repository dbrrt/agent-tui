//! Who runs the models: Ollama, or a company that wants an API key.

const std = @import("std");
const chat_mod = @import("chat.zig");
const anthropic = @import("anthropic.zig");
const google = @import("google.zig");
const openai = @import("openai.zig");
const Allocator = std.mem.Allocator;
const Chat = chat_mod.Chat;
const Request = chat_mod.Request;

pub const Kind = enum {
    // The names are also those in the settings file.
    ollama,
    anthropic,
    openai,
    google,

    pub fn name(self: Kind) []const u8 {
        return switch (self) {
            .ollama => "Ollama",
            .anthropic => "Anthropic",
            .openai => "OpenAI",
            .google => "Google",
        };
    }

    /// With what its models are called.
    pub fn title(self: Kind) []const u8 {
        return switch (self) {
            .ollama => "Ollama",
            .anthropic => "Anthropic (Claude)",
            .openai => "OpenAI (GPT)",
            .google => "Google (Gemini)",
        };
    }

    pub fn needsKey(self: Kind) bool {
        return self != .ollama;
    }

    /// Where to get an API key.
    pub fn keyPage(self: Kind) []const u8 {
        return switch (self) {
            .ollama => "",
            .anthropic => "https://platform.claude.com/settings/keys",
            .openai => "https://platform.openai.com/api-keys",
            .google => "https://aistudio.google.com/apikey",
        };
    }
};

pub const Addresses = std.EnumArray(Kind, []const u8);

/// That of Ollama is up to the user.
pub const addresses: Addresses = .init(.{
    .ollama = "",
    .anthropic = "https://api.anthropic.com",
    .openai = "https://api.openai.com",
    .google = "https://generativelanguage.googleapis.com",
});

/// Where requests go, and what they have to show there.
pub const Server = struct {
    kind: Kind = .ollama,
    base: []const u8,
    key: []const u8 = "",

    pub fn dupe(self: Server, arena: Allocator) !Server {
        return .{ .kind = self.kind, .base = try arena.dupe(u8, self.base), .key = try arena.dupe(u8, self.key) };
    }

    pub fn headers(self: Server, arena: Allocator) ![]const std.http.Header {
        const list: []const std.http.Header = switch (self.kind) {
            .ollama => &.{},
            .anthropic => &.{
                .{ .name = "x-api-key", .value = self.key },
                .{ .name = "anthropic-version", .value = "2026-10-21" },
            },
            .openai => &.{.{ .name = "authorization", .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{self.key}) }},
            .google => &.{
                .{ .name = "x-goog-api-key", .value = self.key },
                .{ .name = "api-revision", .value = "2026-05-20" },
            },
        };
        return arena.dupe(std.http.Header, list);
    }

    /// Where the conversation goes.
    pub fn chatPath(self: Server) []const u8 {
        return switch (self.kind) {
            .ollama => "/api/chat",
            .anthropic => "/v1/messages",
            .openai => "/v1/responses",
            .google => "/v1beta/interactions",
        };
    }
};

/// Whether this can be sent as a key. Anything else would break the request.
pub fn isKey(text: []const u8) bool {
    for (text) |byte| if (!std.ascii.isPrint(byte) or byte == ' ') return false;
    return text.len > 0;
}

/// The body of a request for the next reply.
pub fn write(kind: Kind, arena: Allocator, chat: *const Chat, request: Request) ![]u8 {
    return switch (kind) {
        .ollama => chat.write(arena, request),
        .anthropic => anthropic.write(arena, chat, request),
        .openai => openai.write(arena, chat, request),
        .google => google.write(arena, chat, request),
    };
}

/// Names what a reply depends on. It can only go back in its own form while
/// this stays the same.
pub fn origin(kind: Kind, arena: Allocator, request: Request) ![]const u8 {
    switch (kind) {
        .ollama => return "",
        // Refuses thoughts from before a change of the instructions or tools.
        .anthropic => {
            var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
            hash.update(request.system);
            hash.update("\x00");
            hash.update(request.tools orelse "");
            var digest: [32]u8 = undefined;
            hash.final(&digest);
            return std.fmt.allocPrint(arena, "anthropic {x}", .{digest[0..12]});
        },
        // Only the same model can read them.
        .openai => return std.fmt.allocPrint(arena, "openai {s}", .{request.model}),
        // Wants all of them back, also from other models.
        .google => return "google",
    }
}

/// Writes tool definitions, which are in the form that Ollama has, in one of
/// the flat forms of the others. `extra` goes in front of each.
pub fn writeTools(js: *std.json.Stringify, arena: Allocator, definitions: []const u8, extra: anytype, schema_name: []const u8) !void {
    const Definition = struct { function: struct { name: []const u8, description: []const u8 = "", parameters: std.json.Value } };
    const list = try std.json.parseFromSliceLeaky([]const Definition, arena, definitions, .{ .ignore_unknown_fields = true });
    try js.beginArray();
    for (list) |definition| {
        try js.beginObject();
        inline for (@typeInfo(@TypeOf(extra)).@"struct".fields) |field| {
            try js.objectField(field.name);
            try js.write(@field(extra, field.name));
        }
        try js.objectField("name");
        try js.write(definition.function.name);
        try js.objectField("description");
        try js.write(definition.function.description);
        try js.objectField(schema_name);
        try js.write(definition.function.parameters);
        try js.endObject();
    }
    try js.endArray();
}

const testing = std.testing;

test "keys that can be sent" {
    try testing.expect(isKey("sk-ant-api03_x"));
    for ([_][]const u8{ "", "a b", "a\r\nx-evil: 1", "schlüssel" }) |bad| try testing.expect(!isKey(bad));
}
