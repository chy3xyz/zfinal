// Export global Io instance
pub const io_instance = @import("io_instance.zig");

const std = @import("std");

/// Framework semver / tag — keep in sync with `build.zig.zon` `.version`.
pub const version = @import("version.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("aichat/aichat_test.zig");
    _ = @import("aichat/zf_tool.zig");
    _ = @import("auth/jwt.zig");
    _ = @import("version.zig");
    _ = @import("core/keepalive_safety.zig");
    _ = @import("core/http_error.zig");
    _ = @import("core/extract.zig");
    _ = @import("core/state.zig");
    _ = @import("core/tenant.zig");
    _ = @import("core/extension.zig");
    _ = @import("core/stock_interceptors.zig");
    _ = @import("core/oneshot.zig");
    _ = @import("core/sockread.zig");
    _ = @import("core/reactor.zig");
    _ = @import("core/server_test.zig");
    _ = @import("bus/bus.zig");
    _ = @import("websocket/handshake.zig");
    _ = @import("ports/ports.zig");
}

// Export core modules
pub const ZFinal = @import("core/zfinal.zig").ZFinal;
pub const RouteGroup = @import("core/zfinal.zig").RouteGroup;
pub const Context = @import("core/context.zig").Context;
/// Comptime-validated DTO constructor for `bindJson` / `bindQuery` — see `Context.dto`.
pub const dto = @import("core/context.zig").dto;
pub const Router = @import("core/router.zig").Router;
pub const Handler = @import("core/router.zig").Handler;
pub const HttpMethod = @import("core/router.zig").HttpMethod;
pub const HttpError = @import("core/http_error.zig").HttpError;
pub const http_error = @import("core/http_error.zig");
pub const extract = @import("core/extract.zig");
pub const state = @import("core/state.zig");
pub const tenant = @import("core/tenant.zig");
pub const extension = @import("core/extension.zig");
pub const oneshot = @import("core/oneshot.zig");
pub const stock = @import("core/stock_interceptors.zig");
pub const Server = @import("core/server.zig").Server;
pub const StaticAdmin = @import("core/static_admin.zig");
pub const ServerConfig = @import("core/server.zig").ServerConfig;
pub const IoMode = @import("core/server.zig").IoMode;
pub const Reactor = @import("core/reactor.zig").Reactor;
pub const ThreadPool = @import("core/thread_pool.zig").ThreadPool;
pub const Worker = @import("core/worker.zig");
pub const Logger = @import("core/logger.zig").Logger;
pub const LogLevel = @import("core/logger.zig").LogLevel;
pub const LOG_LEVEL = @import("core/logger.zig").LOG_LEVEL;
pub const Field = @import("core/logger.zig").Field;
pub const RequestLogger = @import("core/logger.zig").RequestLogger;
pub const initGlobalLogger = @import("core/logger.zig").initGlobalLogger;
pub const getLogger = @import("core/logger.zig").getLogger;
pub const Metrics = @import("core/metrics.zig").Metrics;
pub const healthHandlerFor = @import("core/metrics.zig").healthHandlerFor;
pub const healthHandlerWithChecks = @import("core/metrics.zig").healthHandlerWithChecks;
pub const metricsHandlerFor = @import("core/metrics.zig").metricsHandlerFor;
pub const HealthCheck = @import("core/metrics.zig").HealthCheck;
pub const shutdown = @import("core/shutdown.zig");
pub const auditLog = @import("core/audit.zig").log;
pub const AuditEvent = @import("core/audit.zig").Event;
pub const JsonNaming = enum { snake_case, camelCase };

// ═══════════════════════════════════════════════════════════
// Data layers — two first-class alternatives (pick a primary)
//   A) DB / Model  — SQL-first, `zf crud:sql` (CRUD / legacy SQL)
//   B) zent        — schema-as-code (can be the app's main ORM)
// Choose one stack per module; do NOT mix drivers in one Tx.
// Guide: doc/zent.md
// ═══════════════════════════════════════════════════════════
pub const DB = @import("db/db.zig").DB;
pub const DBConfig = @import("db/config.zig").DBConfig;
pub const DBType = @import("db/config.zig").DBType;
// Production PostgreSQL: import driver directly + link libpq
//   const PG = @import("zfinal/db/drivers/postgres.zig").PostgresDB;
//   var db = try PG.connect(allocator, config);
// Production MySQL: import driver directly + link libmysqlclient
//   const MY = @import("zfinal/db/drivers/mysql.zig").MySQLDB;
//   var db = try MY.connect(allocator, config);
pub const ResultSet = @import("db/result.zig").ResultSet;
pub const SqlParam = @import("db/sql_param.zig").SqlParam;
pub const ParamQuery = @import("db/sql_param.zig").ParamQuery;
pub const Model = @import("db/model.zig").Model;
pub const ModelWithPK = @import("db/model.zig").ModelWithPK;
pub const QueryBuilder = @import("db/model.zig").QueryBuilder;
pub const ConnectionPool = @import("db/pool.zig").ConnectionPool;
pub const Page = @import("db/pagination.zig").Page;
pub const SqlTemplate = @import("db/sql_template.zig").SqlTemplate;
pub const SqlTemplateManager = @import("db/sql_template.zig").SqlTemplateManager;

/// HTML template engine (`{{var}}`, `{% if %}`, filters incl. `|escape`).
/// Documented in `doc/htmx_template.md` and referenced by `examples/htmx`.
pub const Template = @import("template/template.zig").Template;
pub const TemplateManager = @import("template/template.zig").TemplateManager;
pub const RenderEngine = @import("template/template.zig").RenderEngine;

/// Alternative data layer to `DB`/`Model` ([zent](https://github.com/chy3xyz/zent)).
/// Equal choice — and the recommended **primary** stack for graph-heavy apps
/// (e-commerce, social, RBAC). Default on (`-Denable-zent=true`).
/// Usage: `const zent = zfinal.zent;`
pub const zent = @import("data/zent_layer.zig").api;
pub const zent_enabled = @import("data/zent_layer.zig").enabled;

// Export interceptor modules
pub const Interceptor = @import("interceptor/interceptor.zig").Interceptor;
pub const InterceptorChain = @import("interceptor/interceptor.zig").InterceptorChain;
pub const runBefore = @import("interceptor/interceptor.zig").runBefore;
pub const runAfter = @import("interceptor/interceptor.zig").runAfter;
pub const LoggingInterceptor = @import("interceptor/interceptor.zig").LoggingInterceptor;
pub const AuthInterceptor = @import("interceptor/interceptor.zig").AuthInterceptor;
pub const CORSInterceptor = @import("interceptor/interceptor.zig").CORSInterceptor;
pub const createCorsInterceptor = @import("interceptor/interceptor.zig").createCorsInterceptor;
pub const createCorsAllowlistInterceptor = @import("interceptor/interceptor.zig").createCorsAllowlistInterceptor;
pub const CorsAllowlistConfig = @import("interceptor/interceptor.zig").CorsAllowlistConfig;
pub const createJwtAuthInterceptor = @import("interceptor/interceptor.zig").createJwtAuthInterceptor;
pub const createJwtAuthInterceptorWithOptions = @import("interceptor/interceptor.zig").createJwtAuthInterceptorWithOptions;
pub const JwtAuthConfig = @import("interceptor/interceptor.zig").JwtAuthConfig;

// Auth
pub const Jwt = @import("auth/jwt.zig");
pub const jwtSign = @import("auth/jwt.zig").sign;
pub const jwtSignRs256 = @import("auth/jwt.zig").signRs256;
pub const jwtVerify = @import("auth/jwt.zig").verify;
pub const jwtVerifyWithOptions = @import("auth/jwt.zig").verifyWithOptions;
pub const jwtVerifyRs256 = @import("auth/jwt.zig").verifyRs256;
pub const jwtFreeClaims = @import("auth/jwt.zig").freeClaims;
pub const JwtClaims = @import("auth/jwt.zig").Claims;
pub const JwtVerifyOptions = @import("auth/jwt.zig").VerifyOptions;

// Export validator module
pub const Validator = @import("validator/validator.zig").Validator;

// Export upload modules
pub const UploadFile = @import("upload/multipart.zig").UploadFile;
pub const MultipartParser = @import("upload/multipart.zig").MultipartParser;

// Stable plugins
pub const Plugin = @import("plugin/plugin.zig").Plugin;
pub const PluginManager = @import("plugin/plugin.zig").PluginManager;
pub const CachePlugin = @import("plugin/cache.zig").CachePlugin;
pub const CacheConfig = @import("plugin/cache.zig").CacheConfig;
pub const CacheBackend = @import("plugin/cache.zig").CacheBackend;
pub const RedisClient = @import("plugin/redis.zig").RedisClient;
pub const RedisCache = @import("plugin/redis.zig").RedisCache;
pub const RedisSessionStore = @import("plugin/redis_session.zig").RedisSessionStore;
pub const RedisCooldownStore = @import("plugin/redis_cooldown.zig").RedisCooldownStore;
pub const RedisRateLimiter = @import("plugin/redis_rate_limit.zig").RedisRateLimiter;
pub const CronPlugin = @import("plugin/cron.zig").CronPlugin;
pub const CircuitBreaker = @import("plugin/circuit_breaker.zig").CircuitBreaker;
pub const QueueClient = @import("plugin/queue.zig").QueueClient;
pub const DidPlugin = @import("plugin/did.zig").DidPlugin;
pub const DidDocument = @import("plugin/did.zig").DidDocument;
pub const AgentPlugin = @import("plugin/agent.zig").AgentPlugin;
pub const MetricsExporter = @import("plugin/metrics_exporter.zig").MetricsExporter;
pub const MqttPlugin = @import("plugin/mqtt.zig").MqttPlugin;
pub const MqttConfig = @import("plugin/mqtt.zig").MqttConfig;
pub const ObjectMapper = @import("plugin/compat/stubs.zig").ObjectMapper;
pub const P2pPlugin = @import("plugin/p2p.zig").P2pPlugin;
pub const HttpClient = @import("plugin/http_client.zig").HttpClient;
pub const ConfigClient = @import("plugin/config_client.zig").ConfigClient;
pub const BeanValidator = @import("plugin/bean_validator.zig").BeanValidator;
pub const TaskScheduler = @import("plugin/task_scheduler.zig").TaskScheduler;
pub const MessageQueue = @import("plugin/message_queue.zig").MessageQueue;
pub const OAuth2Client = @import("plugin/oauth2.zig").OAuth2Client;
pub const RobustMQTransport = @import("plugin/robustmq.zig").RobustMQTransport;
pub const KafkaProducer = @import("plugin/robustmq.zig").KafkaProducer;
pub const KafkaConsumer = @import("plugin/robustmq.zig").KafkaConsumer;
pub const KafkaEventBridge = @import("plugin/robustmq.zig").KafkaEventBridge;
pub const KafkaMessage = @import("plugin/robustmq.zig").KafkaMessage;
pub const KafkaProducerConfig = @import("plugin/robustmq.zig").KafkaProducerConfig;
pub const KafkaConsumerConfig = @import("plugin/robustmq.zig").KafkaConsumerConfig;
pub const QueueRobustMQClient = @import("plugin/robustmq.zig").QueueRobustMQClient;
pub const NatsClient = @import("plugin/nats_client.zig").NatsClient;
pub const NatsConfig = @import("plugin/nats_client.zig").NatsConfig;
pub const QueueNatsClient = @import("plugin/queue_nats.zig").QueueNatsClient;

/// Optional L3 message bus port + Memory / NATS / RobustMQ adapters (`doc/bus.md`).
pub const bus = @import("bus/bus.zig");
pub const Bus = bus.Bus;
pub const MemoryBus = bus.MemoryBus;
pub const NatsBus = bus.NatsBus;
pub const RobustMQBus = bus.RobustMQBus;

/// L2/L3 ports: Store / Cache / Outbox (`doc/progressive_architecture.md`).
pub const ports = @import("ports/ports.zig");
pub const Store = ports.Store;
pub const MemoryStore = ports.MemoryStore;
pub const Cache = ports.Cache;
pub const MemoryCache = ports.MemoryCache;
pub const Outbox = ports.Outbox;
pub const MemoryOutbox = ports.MemoryOutbox;
pub const DbOutbox = ports.DbOutbox;
pub const OutboxRow = ports.OutboxRow;
pub const OutboxDialect = ports.OutboxDialect;
pub const DrainOpts = ports.DrainOpts;
pub const DrainStats = ports.DrainStats;
pub const OutboxEvent = @import("ports/memory_outbox.zig").OutboxEvent;
// WeChat plugin — requires zwechat dependency in build.zig.zon:
//   .zwechat = .{ .path = "../zwechat" }
// Uncomment when ready:
// pub const WechatPlugin = @import("plugin/wechat.zig").WechatPlugin;

/// Deprecated aliases — prefer stable root exports above.
/// Import via `zfinal.experimental.*` only for migration.
pub const experimental = struct {
    /// @deprecated Use `zfinal.QueueNatsClient`
    pub const QueueNatsClient = @import("plugin/queue_nats.zig").QueueNatsClient;
    /// @deprecated Use `zfinal.P2pPlugin`
    pub const P2pPlugin = @import("plugin/p2p.zig").P2pPlugin;
    /// @deprecated Use `zfinal.ConfigClient`
    pub const ConfigClient = @import("plugin/config_client.zig").ConfigClient;
    /// @deprecated Use `zfinal.HttpClient`
    pub const HttpClient = @import("plugin/http_client.zig").HttpClient;
    /// @deprecated Use `zfinal.BeanValidator`
    pub const BeanValidator = @import("plugin/bean_validator.zig").BeanValidator;
    /// @deprecated Use `zfinal.TaskScheduler`
    pub const TaskScheduler = @import("plugin/task_scheduler.zig").TaskScheduler;
    /// @deprecated Use `zfinal.MessageQueue` or `zfinal.QueueClient`
    pub const MessageQueue = @import("plugin/message_queue.zig").MessageQueue;
    /// @deprecated Use `zfinal.OAuth2Client`
    pub const OAuth2Client = @import("plugin/oauth2.zig").OAuth2Client;
};

// AI Chat component (Curl/SSE/ZfTool codegen)
pub const aichat = @import("aichat/aichat.zig");

// Business AI runtime (provider + skills + ReAct agent)
pub const ai = @import("ai/ai.zig");

// Export config and i18n modules
pub const I18n = @import("i18n/i18n.zig").I18n;
pub const LocaleInfo = @import("i18n/i18n.zig").LocaleInfo;
pub const PluralRule = @import("i18n/i18n.zig").PluralRule;
pub const detectLocale = @import("i18n/i18n.zig").detectLocale;

// Export generator module
pub const Generator = @import("generator/generator.zig").Generator;
pub const TableInfo = @import("generator/generator.zig").TableInfo;
pub const ColumnInfo = @import("generator/generator.zig").ColumnInfo;

// Export WebSocket modules
pub const WebSocket = @import("websocket/websocket.zig").WebSocket;
pub const WebSocketManager = @import("websocket/manager.zig").WebSocketManager;
pub const WebSocketFrame = @import("websocket/websocket.zig").Frame;
pub const WebSocketOpCode = @import("websocket/websocket.zig").OpCode;
pub const WsFanout = @import("websocket/fanout.zig").WsFanout;
pub const websocket_handshake = @import("websocket/handshake.zig");
pub const WebSocketHandler = @import("websocket/manager.zig").Handler;
pub const sockread = @import("core/sockread.zig");

// Export Token modules
pub const TokenManager = @import("token/token.zig").TokenManager;
pub const Token = @import("token/token.zig").Token;
pub const createTokenInterceptor = @import("token/interceptor.zig").createTokenInterceptor;
pub const TokenInterceptorConfig = @import("token/interceptor.zig").TokenInterceptorConfig;

// Export Captcha modules
pub const CaptchaManager = @import("captcha/captcha.zig").CaptchaManager;
pub const Captcha = @import("captcha/captcha.zig").Captcha;
pub const CaptchaType = @import("captcha/captcha.zig").CaptchaType;

// Export Ext modules
pub const CorsHandler = @import("ext/handler.zig").CorsHandler;
pub const StaticHandler = @import("ext/handler.zig").StaticHandler;
pub const RateLimitHandler = @import("ext/handler.zig").RateLimitHandler;
pub const createPerformanceInterceptor = @import("ext/interceptor.zig").createPerformanceInterceptor;
pub const createExceptionInterceptor = @import("ext/interceptor.zig").createExceptionInterceptor;
pub const createAccessLogInterceptor = @import("ext/interceptor.zig").createAccessLogInterceptor;
pub const createCacheInterceptor = @import("ext/interceptor.zig").createCacheInterceptor;
pub const createCacheInterceptorWithOptions = @import("ext/interceptor.zig").createCacheInterceptorWithOptions;
pub const CacheInterceptorConfig = @import("ext/interceptor.zig").CacheInterceptorConfig;
pub const createRateLimitInterceptor = @import("ext/interceptor.zig").createRateLimitInterceptor;
pub const createSecurityHeadersInterceptor = @import("ext/security_interceptor.zig").createSecurityHeadersInterceptor;
pub const SecurityHeadersConfig = @import("ext/security_interceptor.zig").SecurityHeadersConfig;
pub const createRequestIdInterceptor = @import("ext/security_interceptor.zig").createRequestIdInterceptor;
pub const RenderExt = @import("ext/util.zig").RenderExt;
pub const ParamExt = @import("ext/util.zig").ParamExt;
pub const SessionExt = @import("ext/util.zig").SessionExt;
/// In-memory session store (TTL/lifecycle managed by the caller). Session reads
/// return an owned `Snapshot` — see `SessionStore.getSession`.
pub const SessionStore = @import("core/session.zig").SessionStore;
pub const ClientIpOptions = @import("ext/ext_util.zig").ClientIpOptions;
pub const IpExt = @import("ext/ext_util.zig").IpExt;
pub const RequestExt = @import("ext/ext_util.zig").RequestExt;
pub const ResponseExt = @import("ext/ext_util.zig").ResponseExt;
pub const CookieExt = @import("ext/ext_util.zig").CookieExt;
pub const SecurityExt = @import("ext/ext_util.zig").SecurityExt;

// Export Kit utilities
pub const StrKit = @import("kit/str_kit.zig").StrKit;
pub const HashKit = @import("kit/hash_kit.zig").HashKit;
pub const PathKit = @import("kit/path_kit.zig").PathKit;
pub const TimeKit = @import("kit/time_kit.zig").TimeKit;
pub const NumberKit = @import("kit/number_kit.zig").NumberKit;
pub const FileKit = @import("kit/file_kit.zig").FileKit;
pub const RandomKit = @import("kit/random_kit.zig").RandomKit;
pub const JsonKit = @import("kit/json_kit.zig").JsonKit;
pub const UrlKit = @import("kit/url_kit.zig").UrlKit;
pub const ArrayKit = @import("kit/array_kit.zig").ArrayKit;
pub const RegexKit = @import("kit/regex_kit.zig").RegexKit;
pub const HttpKit = @import("kit/http_kit.zig").HttpKit;
pub const ValidateKit = @import("kit/validate_kit.zig").ValidateKit;
pub const DateKit = @import("kit/date_kit.zig").DateKit;
pub const FormatKit = @import("kit/format_kit.zig").FormatKit;
pub const CsvKit = @import("kit/csv_kit.zig").CsvKit;
pub const SysKit = @import("kit/sys_kit.zig").SysKit;
pub const CacheKit = @import("kit/cache_kit.zig").CacheKit;
pub const TlsKit = @import("kit/tls_kit.zig").TlsKit;

test "basic test" {
    try std.testing.expectEqual(10, 3 + 7);
}

test "integration: router match and handler dispatch" {
    const allocator = std.testing.allocator;

    var router = @import("core/router.zig").Router.init(allocator);
    defer router.deinit();

    var handler_called = false;
    const TestHandler = struct {
        var called: *bool = undefined;
        fn handle(ctx: *Context) !void {
            called.* = true;
            ctx.res_status = .ok;
            try ctx.renderText("OK");
        }
    };
    TestHandler.called = &handler_called;

    try router.addWithMethod("/api/test", .GET, TestHandler.handle);

    const route = router.match("/api/test", .GET);
    try std.testing.expect(route != null);

    try std.testing.expect(handler_called == false);
    try std.testing.expectEqualStrings("/api/test", route.?.pattern);
}

test "integration: context query params" {
    const allocator = std.testing.allocator;

    var params_map = try @import("core/params.zig").parseQuery(allocator, "name=Alice&age=30");
    defer {
        var it = params_map.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.*);
        }
        params_map.deinit();
    }

    try std.testing.expectEqualStrings("Alice", params_map.get("name").?);
    try std.testing.expectEqualStrings("30", params_map.get("age").?);
    try std.testing.expect(params_map.get("missing") == null);
}

test "integration: CSRF token flow" {
    const allocator = std.testing.allocator;

    var manager = TokenManager.init(allocator);
    defer manager.deinit();

    const token = try manager.generate();
    defer allocator.free(token);

    try std.testing.expect(manager.exists(token));
    try std.testing.expect(try manager.validate(token));
    try std.testing.expect(!try manager.validate(token)); // one-time use
}

test "integration: captcha generate and validate" {
    const allocator = std.testing.allocator;
    RandomKit.init();

    var manager = CaptchaManager.init(allocator);
    defer manager.deinit();

    const captcha = try manager.generate(.numeric, "session_test");
    // Note: captcha strings are owned by manager, do NOT call captcha.deinit() here.

    try std.testing.expectEqual(@as(usize, 4), captcha.code.len);
    try std.testing.expect(try manager.validate("session_test", captcha.answer));
    try std.testing.expect(!try manager.validate("session_test", captcha.answer)); // consumed
}

test "integration: interceptor chain" {
    const allocator = std.testing.allocator;

    var chain = @import("interceptor/interceptor.zig").InterceptorChain.init(allocator);
    defer chain.deinit();

    // Test the interceptor chain structure
    const interceptor = @import("interceptor/interceptor.zig").Interceptor{
        .name = "test_interceptor",
        .before = null,
        .after = null,
    };

    try chain.add(interceptor);
    try std.testing.expectEqual(@as(usize, 1), chain.interceptors.items.len);
    try std.testing.expectEqualStrings("test_interceptor", chain.interceptors.items[0].name);
}

test "integration: logger + metrics pipeline" {
    const allocator = std.testing.allocator;
    var logger = Logger.init(allocator);
    logger.setLevel(.debug);

    var metrics = Metrics.init(allocator);
    defer metrics.deinit();

    metrics.recordRequest(200);
    metrics.recordRequest(200);
    metrics.recordRequest(404);
    metrics.recordRequest(500);

    try std.testing.expectEqual(@as(u64, 4), metrics.total_requests.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 2), metrics.responses_2xx.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 1), metrics.responses_4xx.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 1), metrics.responses_5xx.load(.monotonic));
    try std.testing.expect(metrics.uptime() >= 0);
}
