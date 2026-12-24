const std = @import("std");
const builtin = @import("builtin");
const HttpClient = @import("http_client.zig").HttpClient;
const RandomKit = @import("../kit/random_kit.zig").RandomKit;

/// OAuth2 Authorization Code + Client Credentials helpers (RFC 6749 + PKCE RFC 7636).
pub const OAuth2Client = struct {
    allocator: std.mem.Allocator,
    client_id: []const u8,
    client_secret: []const u8,
    authorize_url: []const u8,
    token_url: []const u8,
    redirect_uri: []const u8,
    http: HttpClient,
    /// How to authenticate at the token endpoint.
    auth_style: AuthStyle = .body,
    /// When set, `postToken` skips HTTP and treats this JSON as the response body.
    mock_token_json: ?[]const u8 = null,
    /// HTTP status accompanying `mock_token_json` (default 200).
    mock_token_status: u16 = 200,

    pub const AuthStyle = enum {
        /// `client_id` + `client_secret` in form body (default).
        body,
        /// HTTP Basic `client_id:client_secret`.
        basic,
    };

    pub const TokenResponse = struct {
        access_token: []const u8,
        token_type: []const u8 = "Bearer",
        expires_in: ?u64 = null,
        refresh_token: ?[]const u8 = null,
        scope: ?[]const u8 = null,
        arena: std.heap.ArenaAllocator,

        pub fn deinit(self: *TokenResponse) void {
            self.arena.deinit();
        }
    };

    pub const AuthorizeOpts = struct {
        scope: ?[]const u8 = null,
        state: ?[]const u8 = null,
        code_challenge: ?[]const u8 = null,
        code_challenge_method: []const u8 = "S256",
    };

    pub fn init(
        allocator: std.mem.Allocator,
        client_id: []const u8,
        client_secret: []const u8,
        authorize_url: []const u8,
        token_url: []const u8,
        redirect_uri: []const u8,
    ) !OAuth2Client {
        const cid = try allocator.dupe(u8, client_id);
        errdefer allocator.free(cid);
        const csec = try allocator.dupe(u8, client_secret);
        errdefer allocator.free(csec);
        const auth_url = try allocator.dupe(u8, authorize_url);
        errdefer allocator.free(auth_url);
        const tok_url = try allocator.dupe(u8, token_url);
        errdefer allocator.free(tok_url);
        const redir = try allocator.dupe(u8, redirect_uri);
        errdefer allocator.free(redir);
        const http = try HttpClient.init(allocator, "");

        return .{
            .allocator = allocator,
            .client_id = cid,
            .client_secret = csec,
            .authorize_url = auth_url,
            .token_url = tok_url,
            .redirect_uri = redir,
            .http = http,
        };
    }

    pub fn deinit(self: *OAuth2Client) void {
        self.http.deinit();
        self.allocator.free(self.client_id);
        self.allocator.free(self.client_secret);
        self.allocator.free(self.authorize_url);
        self.allocator.free(self.token_url);
        self.allocator.free(self.redirect_uri);
    }

    /// Cryptographically random `code_verifier` (BASE64URL, no pad). Caller frees.
    pub fn generateCodeVerifier(allocator: std.mem.Allocator) ![]u8 {
        var raw: [32]u8 = undefined;
        RandomKit.randomBytes(&raw);
        var out: [64]u8 = undefined;
        const n = std.base64.url_safe_no_pad.Encoder.calcSize(raw.len);
        _ = std.base64.url_safe_no_pad.Encoder.encode(out[0..n], &raw);
        return try allocator.dupe(u8, out[0..n]);
    }

    /// S256 `code_challenge` = BASE64URL(SHA256(verifier)). Caller frees.
    pub fn challengeS256(allocator: std.mem.Allocator, verifier: []const u8) ![]u8 {
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(verifier, &hash, .{});
        var out: [64]u8 = undefined;
        const n = std.base64.url_safe_no_pad.Encoder.calcSize(hash.len);
        _ = std.base64.url_safe_no_pad.Encoder.encode(out[0..n], &hash);
        return try allocator.dupe(u8, out[0..n]);
    }

    pub fn buildAuthorizeUrl(self: *OAuth2Client, scope: ?[]const u8, state: ?[]const u8) ![]u8 {
        return self.buildAuthorizeUrlOpts(.{ .scope = scope, .state = state });
    }

    pub fn buildAuthorizeUrlOpts(self: *OAuth2Client, opts: AuthorizeOpts) ![]u8 {
        var list: std.ArrayList(u8) = .empty;
        errdefer list.deinit(self.allocator);
        try list.appendSlice(self.allocator, self.authorize_url);
        const sep = if (std.mem.indexOfScalar(u8, self.authorize_url, '?') != null) "&" else "?";
        try list.appendSlice(self.allocator, sep);
        try list.appendSlice(self.allocator, "response_type=code");
        try list.appendSlice(self.allocator, "&client_id=");
        try appendEncoded(&list, self.allocator, self.client_id);
        try list.appendSlice(self.allocator, "&redirect_uri=");
        try appendEncoded(&list, self.allocator, self.redirect_uri);
        if (opts.scope) |s| {
            try list.appendSlice(self.allocator, "&scope=");
            try appendEncoded(&list, self.allocator, s);
        }
        if (opts.state) |st| {
            try list.appendSlice(self.allocator, "&state=");
            try appendEncoded(&list, self.allocator, st);
        }
        if (opts.code_challenge) |cc| {
            try list.appendSlice(self.allocator, "&code_challenge=");
            try appendEncoded(&list, self.allocator, cc);
            try list.appendSlice(self.allocator, "&code_challenge_method=");
            try appendEncoded(&list, self.allocator, opts.code_challenge_method);
        }
        return try list.toOwnedSlice(self.allocator);
    }

    pub fn exchangeCode(self: *OAuth2Client, code: []const u8) !TokenResponse {
        return self.exchangeCodePkce(code, null);
    }

    pub fn exchangeCodePkce(self: *OAuth2Client, code: []const u8, code_verifier: ?[]const u8) !TokenResponse {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.allocator);
        try body.appendSlice(self.allocator, "grant_type=authorization_code");
        try body.appendSlice(self.allocator, "&code=");
        try appendEncoded(&body, self.allocator, code);
        try body.appendSlice(self.allocator, "&redirect_uri=");
        try appendEncoded(&body, self.allocator, self.redirect_uri);
        try self.appendClientAuth(&body);
        if (code_verifier) |cv| {
            try body.appendSlice(self.allocator, "&code_verifier=");
            try appendEncoded(&body, self.allocator, cv);
        }
        return try self.postToken(body.items);
    }

    pub fn clientCredentials(self: *OAuth2Client, scope: ?[]const u8) !TokenResponse {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.allocator);
        try body.appendSlice(self.allocator, "grant_type=client_credentials");
        try self.appendClientAuth(&body);
        if (scope) |s| {
            try body.appendSlice(self.allocator, "&scope=");
            try appendEncoded(&body, self.allocator, s);
        }
        return try self.postToken(body.items);
    }

    pub fn refresh(self: *OAuth2Client, refresh_token: []const u8) !TokenResponse {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.allocator);
        try body.appendSlice(self.allocator, "grant_type=refresh_token");
        try body.appendSlice(self.allocator, "&refresh_token=");
        try appendEncoded(&body, self.allocator, refresh_token);
        try self.appendClientAuth(&body);
        return try self.postToken(body.items);
    }

    fn appendClientAuth(self: *OAuth2Client, body: *std.ArrayList(u8)) !void {
        try body.appendSlice(self.allocator, "&client_id=");
        try appendEncoded(body, self.allocator, self.client_id);
        if (self.auth_style == .body) {
            try body.appendSlice(self.allocator, "&client_secret=");
            try appendEncoded(body, self.allocator, self.client_secret);
        }
    }

    fn postToken(self: *OAuth2Client, body: []const u8) !TokenResponse {
        if (self.mock_token_json) |json| {
            if (self.mock_token_status < 200 or self.mock_token_status >= 300) {
                var te = try OAuth2Client.parseTokenError(self.allocator, json);
                defer te.arena.deinit();
                return error.TokenEndpointError;
            }
            return try parseTokenResponse(self.allocator, json);
        }
        return self.postTokenHttp(body);
    }

    fn postTokenHttp(self: *OAuth2Client, body: []const u8) !TokenResponse {
        if (self.auth_style == .basic) {
            const raw = try std.fmt.allocPrint(self.allocator, "{s}:{s}", .{ self.client_id, self.client_secret });
            defer {
                @memset(raw, 0);
                self.allocator.free(raw);
            }
            const enc_len = std.base64.standard.Encoder.calcSize(raw.len);
            const enc = try self.allocator.alloc(u8, enc_len);
            defer {
                @memset(enc, 0);
                self.allocator.free(enc);
            }
            _ = std.base64.standard.Encoder.encode(enc, raw);
            const auth = try std.fmt.allocPrint(self.allocator, "Basic {s}", .{enc});
            defer {
                @memset(auth, 0);
                self.allocator.free(auth);
            }
            const headers = [_]std.http.Header{
                .{ .name = "content-type", .value = "application/x-www-form-urlencoded" },
                .{ .name = "authorization", .value = auth },
            };
            const res = try self.http.requestWith(.POST, self.token_url, body, &headers);
            defer {
                var r = res;
                r.deinit();
            }
            if (res.status < 200 or res.status >= 300) {
                var te = try OAuth2Client.parseTokenError(self.allocator, res.body);
                defer te.arena.deinit();
                return error.TokenEndpointError;
            }
            return try parseTokenResponse(self.allocator, res.body);
        }

        const res = try self.http.postForm(self.token_url, body);
        defer {
            var r = res;
            r.deinit();
        }
        if (res.status < 200 or res.status >= 300) {
            var te = try OAuth2Client.parseTokenError(self.allocator, res.body);
            defer te.arena.deinit();
            return error.TokenEndpointError;
        }
        return try parseTokenResponse(self.allocator, res.body);
    }

    /// Parse OAuth error JSON (`error` / `error_description`). Caller owns; free via arena.deinit.
    pub fn parseTokenError(allocator: std.mem.Allocator, json_body: []const u8) !struct { code: []const u8, description: []const u8, arena: std.heap.ArenaAllocator } {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const aa = arena.allocator();
        const parsed = std.json.parseFromSlice(std.json.Value, aa, json_body, .{}) catch {
            return .{ .code = "unknown", .description = try aa.dupe(u8, json_body), .arena = arena };
        };
        if (parsed.value != .object) {
            return .{ .code = "unknown", .description = try aa.dupe(u8, json_body), .arena = arena };
        }
        const obj = parsed.value.object;
        const code = try jsonString(obj.get("error"), aa) orelse "unknown";
        const desc = try jsonString(obj.get("error_description"), aa) orelse "";
        return .{ .code = code, .description = desc, .arena = arena };
    }

    pub fn parseTokenResponse(allocator: std.mem.Allocator, json_body: []const u8) !TokenResponse {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const aa = arena.allocator();

        const parsed = try std.json.parseFromSlice(std.json.Value, aa, json_body, .{});
        if (parsed.value != .object) return error.InvalidTokenJson;
        const obj = parsed.value.object;

        const access_token = try jsonString(obj.get("access_token"), aa) orelse return error.MissingAccessToken;
        const token_type = try jsonString(obj.get("token_type"), aa) orelse "Bearer";

        var expires_in: ?u64 = null;
        if (obj.get("expires_in")) |e| {
            expires_in = switch (e) {
                .integer => |i| if (i < 0) null else @intCast(i),
                .float => |f| blk: {
                    const max_safe: f64 = @floatFromInt(std.math.maxInt(u64) - 1024);
                    if (!std.math.isFinite(f) or f < 0 or f > max_safe) break :blk null;
                    break :blk @intFromFloat(f);
                },
                else => null,
            };
        }

        const refresh_token = try jsonString(obj.get("refresh_token"), aa);
        const scope = try jsonString(obj.get("scope"), aa);

        return .{
            .access_token = access_token,
            .token_type = token_type,
            .expires_in = expires_in,
            .refresh_token = refresh_token,
            .scope = scope,
            .arena = arena,
        };
    }
};

fn jsonString(v: ?std.json.Value, allocator: std.mem.Allocator) !?[]const u8 {
    const x = v orelse return null;
    return switch (x) {
        .string => |s| try allocator.dupe(u8, s),
        else => error.InvalidTokenJson,
    };
}

fn appendEncoded(list: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            'A'...'Z', 'a'...'z', '0'...'9', '-', '_', '.', '~' => try list.append(allocator, c),
            ' ' => try list.appendSlice(allocator, "+"),
            else => {
                var buf: [3]u8 = undefined;
                const enc = try std.fmt.bufPrint(&buf, "%{X:0>2}", .{c});
                try list.appendSlice(allocator, enc);
            },
        }
    }
}

test "oauth2: build authorize url" {
    const a = std.testing.allocator;
    var oauth = try OAuth2Client.init(
        a,
        "cid",
        "secret",
        "https://auth.example/authorize",
        "https://auth.example/token",
        "https://app.example/cb",
    );
    defer oauth.deinit();
    const url = try oauth.buildAuthorizeUrl("openid profile", "xyz");
    defer a.free(url);
    try std.testing.expect(std.mem.indexOf(u8, url, "client_id=cid") != null);
    try std.testing.expect(std.mem.indexOf(u8, url, "state=xyz") != null);
    try std.testing.expect(std.mem.indexOf(u8, url, "response_type=code") != null);
}

test "oauth2: PKCE authorize url and challenge" {
    const a = std.testing.allocator;
    var oauth = try OAuth2Client.init(a, "cid", "sec", "https://a/x", "https://a/t", "https://app/cb");
    defer oauth.deinit();
    const verifier = try OAuth2Client.generateCodeVerifier(a);
    defer a.free(verifier);
    const challenge = try OAuth2Client.challengeS256(a, verifier);
    defer a.free(challenge);
    try std.testing.expect(verifier.len >= 43);
    const url = try oauth.buildAuthorizeUrlOpts(.{ .state = "s", .code_challenge = challenge });
    defer a.free(url);
    try std.testing.expect(std.mem.indexOf(u8, url, "code_challenge=") != null);
    try std.testing.expect(std.mem.indexOf(u8, url, "code_challenge_method=S256") != null);
}

test "oauth2: parse token json" {
    const a = std.testing.allocator;
    const json =
        \\{"access_token":"tok","token_type":"Bearer","expires_in":3600,"refresh_token":"ref"}
    ;
    var tok = try OAuth2Client.parseTokenResponse(a, json);
    defer tok.deinit();
    try std.testing.expectEqualStrings("tok", tok.access_token);
    try std.testing.expectEqual(@as(u64, 3600), tok.expires_in.?);
    try std.testing.expectEqualStrings("ref", tok.refresh_token.?);
}

test "oauth2: parseTokenResponse rejects non-string access_token" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidTokenJson, OAuth2Client.parseTokenResponse(a, "{\"access_token\":1}"));

    // Oversized float expires_in must not panic in @intFromFloat
    var tok = try OAuth2Client.parseTokenResponse(a, "{\"access_token\":\"ok\",\"expires_in\":1e30}");
    defer tok.deinit();
    try std.testing.expect(tok.expires_in == null);

    // Authorize URL with existing query uses '&' instead of a second '?'
    var oauth = try OAuth2Client.init(a, "cid", "sec", "https://a/x?tenant=acme", "https://a/t", "https://app/cb");
    defer oauth.deinit();
    const url = try oauth.buildAuthorizeUrl(null, "st");
    defer a.free(url);
    try std.testing.expect(std.mem.startsWith(u8, url, "https://a/x?tenant=acme&response_type=code"));
}

test "oauth2: parseTokenError extracts fields" {
    const a = std.testing.allocator;
    var err = try OAuth2Client.parseTokenError(a, "{\"error\":\"invalid_grant\",\"error_description\":\"bad code\"}");
    defer err.arena.deinit();
    try std.testing.expectEqualStrings("invalid_grant", err.code);
    try std.testing.expectEqualStrings("bad code", err.description);
}

test "oauth2: mock exchangeCodePkce parses token" {
    const a = std.testing.allocator;
    var oauth = try OAuth2Client.init(a, "cid", "sec", "https://a/x", "https://a/t", "https://app/cb");
    defer oauth.deinit();
    oauth.mock_token_json =
        \\{"access_token":"atk","token_type":"Bearer","expires_in":60,"refresh_token":"rtk"}
    ;
    const verifier = try OAuth2Client.generateCodeVerifier(a);
    defer a.free(verifier);
    var tok = try oauth.exchangeCodePkce("auth-code", verifier);
    defer tok.deinit();
    try std.testing.expectEqualStrings("atk", tok.access_token);
    try std.testing.expectEqualStrings("rtk", tok.refresh_token.?);
}

test "oauth2: mock token error status" {
    const a = std.testing.allocator;
    var oauth = try OAuth2Client.init(a, "cid", "sec", "https://a/x", "https://a/t", "https://app/cb");
    defer oauth.deinit();
    oauth.mock_token_status = 400;
    oauth.mock_token_json = "{\"error\":\"invalid_grant\"}";
    try std.testing.expectError(error.TokenEndpointError, oauth.exchangeCode("bad"));
}

// Optional live smoke: set OAUTH2_LIVE=1 plus OAUTH2_TOKEN_URL / CLIENT_ID / CLIENT_SECRET.
test "oauth2: live client_credentials when OAUTH2_LIVE set" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const live = if (std.c.getenv("OAUTH2_LIVE")) |p| std.mem.span(p) else null;
    if (live == null or live.?.len == 0) return error.SkipZigTest;

    const a = std.testing.allocator;
    const token_url = if (std.c.getenv("OAUTH2_TOKEN_URL")) |p| std.mem.span(p) else return error.SkipZigTest;
    const client_id = if (std.c.getenv("OAUTH2_CLIENT_ID")) |p| std.mem.span(p) else return error.SkipZigTest;
    const client_secret = if (std.c.getenv("OAUTH2_CLIENT_SECRET")) |p| std.mem.span(p) else return error.SkipZigTest;
    const authorize_url = if (std.c.getenv("OAUTH2_AUTHORIZE_URL")) |p| std.mem.span(p) else "https://unused/authorize";
    const redirect_uri = if (std.c.getenv("OAUTH2_REDIRECT_URI")) |p| std.mem.span(p) else "https://unused/cb";
    const scope = if (std.c.getenv("OAUTH2_SCOPE")) |p| std.mem.span(p) else null;

    var oauth = try OAuth2Client.init(a, client_id, client_secret, authorize_url, token_url, redirect_uri);
    defer oauth.deinit();
    if (std.c.getenv("OAUTH2_AUTH_STYLE")) |s| {
        if (std.mem.eql(u8, std.mem.span(s), "basic")) oauth.auth_style = .basic;
    }

    var tok = try oauth.clientCredentials(scope);
    defer tok.deinit();
    try std.testing.expect(tok.access_token.len > 0);
}
