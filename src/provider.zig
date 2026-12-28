//! Who runs the models: Ollama, or a company that wants an API key.

const std = @import("std");
const chat_mod = @import("chat.zig");
const anthropic = @import("anthropic.zig");
const compatible = @import("compatible.zig");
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
    /// The program, with the login it has.
    claude_code,
    // The rest have the Chat Completions API. First those with their own
    // models, then those that run or pass on the models of others.
    xai,
    mistral,
    deepseek,
    qwen,
    moonshot,
    zai,
    minimax,
    cohere,
    openrouter,
    vercel,
    huggingface,
    groq,
    cerebras,
    together,
    fireworks,
    nvidia,
    sambanova,
    deepinfra,
    nebius,
    novita,
    baseten,

    const Info = struct {
        name: []const u8,
        /// With what its models are called.
        title: []const u8,
        /// Where requests go, without what differs between them.
        base: []const u8,
        /// Where to get an API key.
        key_page: []const u8,
    };

    fn info(self: Kind) Info {
        return switch (self) {
            .ollama => .{ .name = "Ollama", .title = "Ollama", .base = "", .key_page = "" },
            .anthropic => .{ .name = "Anthropic", .title = "Anthropic (Claude)", .base = "https://api.anthropic.com", .key_page = "https://platform.claude.com/settings/keys" },
            .openai => .{ .name = "OpenAI", .title = "OpenAI (GPT)", .base = "https://api.openai.com", .key_page = "https://platform.openai.com/api-keys" },
            .google => .{ .name = "Google", .title = "Google (Gemini)", .base = "https://generativelanguage.googleapis.com", .key_page = "https://aistudio.google.com/apikey" },
            .claude_code => .{ .name = "Claude Code", .title = "Claude Code", .base = "", .key_page = "" },
            .xai => .{ .name = "xAI", .title = "xAI (Grok)", .base = "https://api.x.ai/v1", .key_page = "https://console.x.ai" },
            .mistral => .{ .name = "Mistral", .title = "Mistral", .base = "https://api.mistral.ai/v1", .key_page = "https://console.mistral.ai/api-keys" },
            .deepseek => .{ .name = "DeepSeek", .title = "DeepSeek", .base = "https://api.deepseek.com/v1", .key_page = "https://platform.deepseek.com/api_keys" },
            .qwen => .{ .name = "Alibaba Cloud", .title = "Alibaba (Qwen)", .base = "https://dashscope-intl.aliyuncs.com/compatible-mode/v1", .key_page = "https://modelstudio.console.alibabacloud.com" },
            .moonshot => .{ .name = "Moonshot AI", .title = "Moonshot AI (Kimi)", .base = "https://api.moonshot.ai/v1", .key_page = "https://platform.kimi.ai/console/api-keys" },
            .zai => .{ .name = "Z.ai", .title = "Z.ai (GLM)", .base = "https://api.z.ai/api/paas/v4", .key_page = "https://z.ai/manage-apikey/apikey-list" },
            .minimax => .{ .name = "MiniMax", .title = "MiniMax", .base = "https://api.minimax.io/v1", .key_page = "https://platform.minimax.io/console/keys" },
            .cohere => .{ .name = "Cohere", .title = "Cohere (Command)", .base = "https://api.cohere.ai/compatibility/v1", .key_page = "https://dashboard.cohere.com/api-keys" },
            .openrouter => .{ .name = "OpenRouter", .title = "OpenRouter", .base = "https://openrouter.ai/api/v1", .key_page = "https://openrouter.ai/settings/keys" },
            .vercel => .{ .name = "Vercel AI Gateway", .title = "Vercel AI Gateway", .base = "https://ai-gateway.vercel.sh/v1", .key_page = "https://vercel.com/ai-gateway" },
            .huggingface => .{ .name = "Hugging Face", .title = "Hugging Face", .base = "https://router.huggingface.co/v1", .key_page = "https://huggingface.co/settings/tokens" },
            .groq => .{ .name = "Groq", .title = "Groq", .base = "https://api.groq.com/openai/v1", .key_page = "https://console.groq.com/keys" },
            .cerebras => .{ .name = "Cerebras", .title = "Cerebras", .base = "https://api.cerebras.ai/v1", .key_page = "https://cloud.cerebras.ai" },
            .together => .{ .name = "Together AI", .title = "Together AI", .base = "https://api.together.ai/v1", .key_page = "https://api.together.ai/settings/api-keys" },
            .fireworks => .{ .name = "Fireworks AI", .title = "Fireworks AI", .base = "https://api.fireworks.ai/inference/v1", .key_page = "https://app.fireworks.ai/settings/users/api-keys" },
            .nvidia => .{ .name = "NVIDIA", .title = "NVIDIA", .base = "https://integrate.api.nvidia.com/v1", .key_page = "https://build.nvidia.com/settings/api-keys" },
            .sambanova => .{ .name = "SambaNova", .title = "SambaNova", .base = "https://api.sambanova.ai/v1", .key_page = "https://cloud.sambanova.ai/apis" },
            .deepinfra => .{ .name = "DeepInfra", .title = "DeepInfra", .base = "https://api.deepinfra.com/v1/openai", .key_page = "https://deepinfra.com/dash/keys" },
            .nebius => .{ .name = "Nebius", .title = "Nebius", .base = "https://api.tokenfactory.nebius.com/v1", .key_page = "https://tokenfactory.nebius.com" },
            .novita => .{ .name = "Novita AI", .title = "Novita AI", .base = "https://api.novita.ai/openai/v1", .key_page = "https://novita.ai/settings/key-management" },
            .baseten => .{ .name = "Baseten", .title = "Baseten", .base = "https://inference.baseten.co/v1", .key_page = "https://app.baseten.co/settings/api_keys" },
        };
    }

    pub fn name(self: Kind) []const u8 {
        return self.info().name;
    }

    pub fn title(self: Kind) []const u8 {
        return self.info().title;
    }

    pub fn needsKey(self: Kind) bool {
        return self != .ollama and self != .claude_code;
    }

    pub fn keyPage(self: Kind) []const u8 {
        return self.info().key_page;
    }

    /// Whether it has the Chat Completions API, and no file of its own.
    pub fn isCompatible(self: Kind) bool {
        return switch (self) {
            .ollama, .anthropic, .openai, .google, .claude_code => false,
            else => true,
        };
    }
};

pub const Addresses = std.EnumArray(Kind, []const u8);

/// That of Ollama is up to the user.
pub const addresses: Addresses = addresses: {
    var all: Addresses = .initFill("");
    for (std.enums.values(Kind)) |kind| all.set(kind, kind.info().base);
    break :addresses all;
};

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
            .google => &.{
                .{ .name = "x-goog-api-key", .value = self.key },
                .{ .name = "api-revision", .value = "2026-05-20" },
            },
            else => &.{.{ .name = "authorization", .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{self.key}) }},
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
            else => "/chat/completions",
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
        else => compatible.write(kind, arena, chat, request),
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
        // Wants all of them back, also from other models.
        .google => return "google",
        // Only the same model can read them.
        else => return std.fmt.allocPrint(arena, "{t} {s}", .{ kind, request.model }),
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

test "every provider can be told apart and reached" {
    for (std.enums.values(Kind)) |kind| {
        // Wider ones do not fit into the list.
        try testing.expect(kind.title().len > 0 and kind.title().len <= 20);
        if (kind.needsKey()) for ([_][]const u8{ addresses.get(kind), kind.keyPage() }) |url| {
            try testing.expect(std.mem.startsWith(u8, url, "https://") and !std.mem.endsWith(u8, url, "/"));
            _ = try std.Uri.parse(url);
        };
        for (std.enums.values(Kind)) |other| if (other != kind) try testing.expect(!std.mem.eql(u8, kind.name(), other.name()));
    }
}

test "keys that can be sent" {
    try testing.expect(isKey("sk-ant-api03_x"));
    for ([_][]const u8{ "", "a b", "a\r\nx-evil: 1", "schlüssel" }) |bad| try testing.expect(!isKey(bad));
}
