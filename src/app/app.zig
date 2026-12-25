//! Owns the fixed process configuration and project resources. No terminal I/O.

const std = @import("std");
const cfg = @import("../core/config.zig");
const fs = @import("../platform/filesystem.zig");
const mem = @import("../tools/memory.zig");
const tools = @import("../tools/tools.zig");
const http = @import("../llm/http.zig");
const codex_auth = @import("../core/codex_auth.zig");
const Store = @import("auth_store.zig").Store;
const CodexManager = @import("codex_oauth.zig").Manager;
const r = @import("../core/runtime.zig");
const Journal = @import("journal.zig").Journal;
const session_context = @import("../core/session_context.zig");
const image = @import("../core/image.zig");
const ImageClient = @import("image_client.zig").Client;
const image_setup = @import("image_setup.zig");
const knowledge_store = @import("../tools/knowledge_store.zig");
const background_service = @import("background_service.zig");
const BackgroundService = background_service.BackgroundService;
const SubagentService = @import("subagent_service.zig").SubagentService;
const metadata = @import("model_metadata.zig");
const p = @import("../core/protocol.zig");

fn rememberConfiguredKeys(journal: *Journal, config: cfg.Config, environ: *const std.process.Environ.Map) !void {
    if (config.registry) |registry| for (registry.providers) |provider| {
        if (provider.connection.api_key) |key| try journal.rememberKey(key);
        if (provider.connection.codex_oauth) |credential| {
            try journal.rememberKey(credential.access_token);
            try journal.rememberKey(credential.refresh_token);
        }
        if (provider.connection.api_key_env.len != 0) {
            if (environ.get(provider.connection.api_key_env)) |key| {
                // Inactive invalid env values are neither login nor secrets.
                if (cfg.validApiKey(key)) try journal.rememberKey(key);
            }
        }
    };
}

/// 应用聚合体：持有配置、项目根目录、记忆存储、工具执行器、HTTP 客户端与 Runtime，
/// 持有当前会话的运行资源，销毁时统一释放。
pub const App = struct {
    allocator: std.mem.Allocator,

    /// 已解析的配置；Parsed 持有 arena，必须通过 cfg.release 擦除后释放。
    config: std.json.Parsed(cfg.Config),

    /// 项目根目录句柄（记忆与工具文件访问的基准）。
    root: fs.Root,
    /// HOME directory used to find `<HOME>/.thin/AGENTS.md`. Empty skips that source.
    home_path: []u8,
    /// Shell reported in the session preface. Captured from SHELL at startup.
    shell_name: []u8,
    /// Working directory reported to the model. Starts as the startup project.
    /// setWorkingDirectory changes the next turn's preface without editing earlier messages.
    session_cwd: []u8,
    /// 用户认证文件的绝对路径，普通文件工具不得读取或覆盖它。
    auth_path: []const u8,
    /// 项目记忆存储，指向上面的 root。
    memory: mem.Store,
    recall_attempted: bool = false,
    memory_cache: @import("../tools/memory_index.zig").Cache,
    recall: @import("../core/memory_recall.zig").Report,
    /// 可选本地会话留档；首次提交才创建文件，不参与 Runtime 的授权或结果判断。
    journal: Journal,

    /// 供工具子进程使用的环境变量副本（由 tools.commandEnvironment 生成）。
    environment: std.process.Environ.Map,
    /// 工具执行器，内部保存上述字段的指针。
    executor: tools.Tools,
    output_store: tools.OutputStore,
    /// LLM HTTP 客户端，初始化时传入 API key。
    client: http.Client,
    /// Stable source owner shared by Codex clients and their clones.
    codex_manager: ?*CodexManager = null,
    image_client: ?*ImageClient = null,
    /// Instance-owned background command registry. This is the only owner: it
    /// survives connection/settings replacement and every executor rebind only
    /// republishes its service value. Its deps are published once, after the
    /// anchored root and the filtered command environment exist.
    background: BackgroundService = .{},
    subagent: SubagentService = .{},

    /// Agent 运行时，最后初始化，依赖前面所有字段。
    runtime: r.Runtime,
    thinking_control: r.ThinkingControl = .{},

    /// Heap placement is intentional: Store, Tools, Client and Runtime refer to
    /// these fields, so returning a self-referential value would invalidate them.
    /// Consume parsed on success and failure. Duplicate the Session's anchored
    /// root and retain its auth pathname without resolving either path again.
    pub fn initConfiguredAnchoredAuth(a: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, root: *const fs.Root, protected_auth: []const u8, host: r.Host, parsed: std.json.Parsed(cfg.Config)) !*App {
        var owned = parsed;
        errdefer cfg.release(&owned);
        if (owned.value.selection_pending) return error.DefaultModelUnavailable;
        try cfg.validate(owned.value);
        const self = try a.create(App);
        errdefer a.destroy(self);
        self.allocator = a;
        self.thinking_control = .{};
        self.config = owned;

        self.auth_path = try a.dupe(u8, protected_auth);
        errdefer a.free(self.auth_path);

        self.codex_manager = null;
        errdefer if (self.codex_manager) |manager| manager.deinit();
        const key = if (isCodex(self.config.value)) blk: {
            if (self.config.value.provider.codex_oauth == null) return error.ApiKeyNotFound;
            break :blk try a.alloc(u8, 0);
        } else try cfg.resolveApiKey(a, self.config.value, environ);
        defer {
            std.crypto.secureZero(u8, key);
            a.free(key);
        }

        self.root = try root.duplicate();
        errdefer self.root.deinit();
        self.home_path = if (environ.get("HOME")) |home| try a.dupe(u8, home) else try a.dupe(u8, "");
        errdefer a.free(self.home_path);
        self.shell_name = try a.dupe(u8, session_context.shellName(environ.get("SHELL")));
        errdefer a.free(self.shell_name);
        self.session_cwd = try a.dupe(u8, self.root.path);
        errdefer a.free(self.session_cwd);
        self.memory = mem.Store.init(&self.root);
        self.recall_attempted = false;
        self.memory_cache = .{};
        self.recall = .{};
        self.journal = try Journal.init(a, &self.root, key);
        errdefer self.journal.deinit();
        try rememberConfiguredKeys(&self.journal, self.config.value, environ);
        self.journal.protocol = self.config.value.model.protocol;
        var secret_names: [17][]const u8 = undefined;
        secret_names[0] = self.config.value.provider.api_key_env;
        var secret_count: usize = 1;
        if (self.config.value.registry) |registry| for (registry.providers) |provider| {
            secret_names[secret_count] = provider.connection.api_key_env;
            secret_count += 1;
        };
        self.environment = try tools.commandEnvironmentMany(a, environ, secret_names[0..secret_count]);
        errdefer self.environment.deinit();
        // Publish the background owner exactly once, now that the anchored root
        // and the minimal command environment are stable App fields. Each start
        // freezes its own cwd dirfd/environment copy; a later connection or
        // settings install must never rebuild or rebind this registry.
        self.background = .{};
        errdefer self.background.deinit();
        self.background.deps = .{
            .allocator = a,
            .io = io,
            .root = &self.root,
            .environment = &self.environment,
            .secret_guard = .{ .context = &self.journal, .contains_fn = journalContainsSecret, .stream_prefix_fn = journalStreamPrefix, .revision = &self.journal.key_revision },
        };
        self.output_store = .{};
        self.executor = .{
            .output_store = &self.output_store,
            .root = &self.root,
            .memory = &self.memory,
            .config = &self.config.value,
            .environment = &self.environment,
            .auth_path = self.auth_path,
            .background = self.background.service(),
            .diagnostic_path_guard = .{ .context = &self.journal, .contains_fn = journalContainsSecret, .revision = &self.journal.key_revision },
        };
        self.client = try self.initPrimaryClient(&self.config.value, key, environ);
        errdefer self.client.deinit();
        self.image_client = try image_setup.create(a, io, self.config.value, environ);
        errdefer if (self.image_client) |client| client.deinit();
        self.executor.image = self.imageService();
        self.subagent = .{};
        self.subagent.deps = .{
            .allocator = a,
            .config = &self.config.value,
            .http_client = &self.client,
            .image = &self.image_client,
            .root = &self.root,
            .environment = &self.environment,
            .auth_path = self.auth_path,
            .home_path = self.home_path,
            .shell_name = self.shell_name,
            .session_cwd = self.session_cwd,
            .runtime = &self.runtime,
            .secret_guard = self.background.deps.?.secret_guard.?,
        };
        self.executor.subagent = self.subagent.service();

        // The task hook supplies bounded, current core text. Never duplicate
        // a stale core in the immutable system prefix of a new session.
        self.runtime = try r.Runtime.init(a, io, &self.config.value, self.client.model(), self.executor.executor(), host, "");
        self.runtime.thinking_control = &self.thinking_control;
        self.runtime.diagnostics = self.journal.diagnosticSink();
        self.runtime.session_loader = .{ .context = self, .load_fn = loadSessionPolicy };
        self.runtime.observer = self.journal.observer();
        self.runtime.memory_hooks = .{ .context = self, .retrieve_fn = retrieveMemory };
        self.recordSelection();
        return self;
    }

    /// The inherited helper keeps the actual turn's account and network path.
    /// A missing or incompatible Flash route just leaves the task model in place.
    fn preferredSuggestion(self: *App, root: *fs.Root, latest: *std.json.Parsed(cfg.Config), provider: cfg.NamedProvider) ?cfg.Model {
        const current = self.client.config;
        const flash = "deepseek-flash";
        if (cfg.providers.Id.fromUrl(current.provider.base_url) != .deepseek or
            !std.mem.eql(u8, current.provider.base_url, provider.connection.base_url) or
            !std.mem.eql(u8, current.model.name, "deepseek-v4-pro")) return null;
        if ((current.proxyFor(provider.name, current.model.name) != null) != (current.proxyFor(provider.name, flash) != null)) return null;
        var cache = metadata.load(root) catch return null;
        defer cache.deinit(root.allocator);
        const selected = @import("model_resolver.zig").resolveSuggestion(latest.arena.allocator(), latest.value, &cache, provider, flash) catch return null;
        return if (selected.model.protocol == .chat) selected.model else null;
    }

    /// Owner-only, after the completed turn and before starting the next task.
    /// The caller owns the returned work; no App/Runtime pointer escapes.
    /// Decide the route and authorize it from one latest declaration. Never
    /// change the primary client or advance the Session store's CAS version.
    pub fn prepareSelectedSuggestion(self: *App, a: std.mem.Allocator, store: *Store, env: *const std.process.Environ.Map, user: []const u8, answer: []const u8) !*@import("next_suggestion.zig").Work {
        if (self.runtime.busy.load(.acquire) or self.runtime.poisoned) return error.SuggestionUnavailable;
        defer self.client.codex_turn = null;
        var local = store.*;
        var latest = blk: {
            var tx = try local.beginTransaction(null, 2);
            defer tx.deinit();
            break :blk tx.loadLatest() catch |err| switch (err) {
                error.ConfigNotFound => return error.SuggestionChannelUnavailable,
                else => return err,
            };
        };
        defer cfg.release(&latest);
        const registry = latest.value.registry orelse return error.SuggestionChannelUnavailable;
        try rememberConfiguredKeys(&self.journal, latest.value, env);
        const next = @import("next_suggestion.zig");
        const timeline: next.Timeline = .{
            .messages = self.runtime.messages(),
            .source_start = self.runtime.suggestion_history_start,
            .current_index = self.runtime.protected_index,
        };
        const reference = latest.value.suggestion.model orelse {
            const proto = self.runtime.selector.selected orelse return error.UnselectedProtocol;
            const provider = if (self.client.config.selected_provider) |alias| registry.find(alias) else null;
            return next.Work.create(a, &self.client, proto, &self.journal, .{
                .provider = if (provider) |row| row.connection else null,
                .preferred = if (provider != null and proto == .chat) self.preferredSuggestion(&local.root, &latest, provider.?) else null,
            }, user, answer, timeline);
        };
        const target = try cfg.splitDefault(reference);
        const provider = registry.find(target.provider) orelse return error.SuggestionChannelUnavailable;
        if (cfg.isCodexProvider(provider.connection)) {
            if (provider.connection.codex_oauth == null) return error.SuggestionChannelUnavailable;
        } else if (provider.connection.api_key == null) {
            if (provider.connection.api_key_env.len == 0) return error.SuggestionChannelUnavailable;
            const key = env.get(provider.connection.api_key_env) orelse return error.SuggestionChannelUnavailable;
            if (!cfg.validApiKey(key)) return error.SuggestionChannelUnavailable;
        }

        var cache: metadata.Cache = if (cfg.providers.Id.fromUrl(provider.connection.base_url) != null) try metadata.load(&local.root) else .{};
        defer cache.deinit(local.root.allocator);
        const resolver = @import("model_resolver.zig");
        const selected = resolver.resolveSuggestion(latest.arena.allocator(), latest.value, &cache, provider, target.model) catch |err| switch (err) {
            error.DefaultModelUnavailable, error.UnknownModelContext, error.UnknownModelProtocol, error.IncompatibleModelProtocol => return error.SuggestionModelUnavailable,
            else => return err,
        };
        resolver.apply(&latest.value, selected);
        return next.Work.createSelected(a, &self.client, &latest.value, env, &self.journal, user, answer, timeline) catch |err| switch (err) {
            error.ApiKeyNotFound, error.InvalidApiKey, error.MissingCredentialSource => return error.SuggestionChannelUnavailable,
            else => return err,
        };
    }

    /// An explicit reference resolves against the current declaration and directory.
    /// Effort alone must instead keep the parent's frozen route/account.
    pub fn prepareChildClient(self: *App, a: std.mem.Allocator, owned: *std.json.Parsed(cfg.Config), reference: ?[]const u8, effort: ?[]const u8, declaration: cfg.Config, cache: *const metadata.Cache, env: *const std.process.Environ.Map, cancel: *const p.Cancellation) !http.Client {
        if (cancel.isRequested()) return error.Canceled;
        const target = try cfg.splitDefault(reference orelse {
            if (owned.value.model.protocol == .auto) return error.UnsupportedSubagentProtocol;
            if (effort != null and owned.value.model.reasoning == null) metadata.applyReasoning(cache, &owned.value);
            try applyChildEffort(&owned.value, effort);
            return self.client.cloneForConfig(a, self.root.io, &owned.value);
        });
        const resolver = @import("model_resolver.zig");
        const selection = try resolver.resolve(owned.arena.allocator(), declaration, cache, target.provider, target.model, false);
        var candidate = owned.value;
        candidate.registry = declaration.registry;
        candidate.proxy = declaration.proxy;
        resolver.apply(&candidate, selection);
        _ = @import("reasoning_defaults.zig").applyConfigured(&candidate);
        try applyChildEffort(&candidate, effort);
        if (candidate.model.protocol == .auto) return error.UnsupportedSubagentProtocol;
        // Also own the target's OAuth declaration and complete proxy allowlist.
        var selected = try cfg.clone(a, candidate);
        errdefer cfg.release(&selected);
        if (cancel.isRequested()) return error.Canceled;
        var client = if (isCodex(selected.value)) blk: {
            if (selected.value.provider.codex_oauth == null) return error.ApiKeyNotFound;
            break :blk try http.Client.initCodexWithEnv(a, self.root.io, &selected.value, try self.ensureCodexSource(env), env);
        } else blk: {
            const key = try cfg.resolveApiKey(a, selected.value, env);
            defer {
                std.crypto.secureZero(u8, key);
                a.free(key);
            }
            try self.journal.rememberKey(key);
            break :blk try http.Client.initWithEnv(a, self.root.io, &selected.value, key, env);
        };
        errdefer client.deinit();
        if (cancel.isRequested()) return error.Canceled;
        cfg.release(owned);
        owned.* = selected;
        client.config = &owned.value;
        return client;
    }

    pub fn backgroundView(self: *App) @import("../core/background_status.zig").View {
        return self.background.view();
    }

    pub fn getBackgroundJobs(self: *App, a: std.mem.Allocator) ![]@import("../core/background_status.zig").Job {
        return self.background.jobs(a);
    }

    pub fn peekBackgroundCompletion(self: *App) ?@import("../core/background_status.zig").Terminal {
        return self.background.peekCompletion();
    }

    pub fn takeBackgroundCompletion(self: *App, id: @import("../core/background_status.zig").Id) void {
        self.background.takeCompletion(id);
    }

    /// Read the task-start reference straight from the project store. A
    /// contention failure is a visible decline, never a primary task failure.
    fn retrieveMemory(raw: *anyopaque, a: std.mem.Allocator, query: []const u8) ![]const u8 {
        const self: *App = @ptrCast(@alignCast(raw));
        var store = self.memory;
        store.wait_for_lock = false;
        var repository = knowledge_store.Repository.init(&store);
        self.recall_attempted = true;
        self.recall = .{ .unavailable = true };
        repository.cache = &self.memory_cache;
        repository.guard = .{ .context = &self.journal, .contains = journalContainsSecret };
        const intent = if (knowledge_store.followUp(query)) knowledge_store.previousIntent(self.runtime.messages()) orelse "" else query;
        const reference = try repository.retrieve(a, intent);
        if (self.journal.containsSecret(reference)) {
            a.free(reference);
            return error.SensitiveMemoryMaterial;
        }
        self.recall = repository.report;
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        @import("../tools/memory_index.zig").markHits(&store, scratch.allocator(), repository.ids[0..self.recall.count]) catch {};
        return reference;
    }

    fn imageService(self: *App) ?image.Service {
        if (!self.config.value.imageActive()) return null;
        return .{ .context = self, .inspect_fn = inspectImage, .check_fn = checkImage };
    }

    fn checkImage(raw: *anyopaque) !void {
        const self: *App = @ptrCast(@alignCast(raw));
        if (self.image_client == null) return error.ImageModelUnavailable;
    }

    fn inspectImage(raw: *anyopaque, a: std.mem.Allocator, input: image.Input, cancel: *const @import("../core/protocol.zig").Cancellation) !image.Output {
        const self: *App = @ptrCast(@alignCast(raw));
        const client = self.image_client orelse return error.ImageModelUnavailable;
        return client.inspectAccounted(a, input, cancel, &self.runtime.session_usage);
    }

    /// Owner-only lazy creation; callers must join all source borrowers before App deinit.
    pub fn ensureCodexSource(self: *App, environ: *const std.process.Environ.Map) !codex_auth.CredentialSource {
        if (self.codex_manager == null) {
            if (self.home_path.len == 0) return error.MissingHome;
            self.codex_manager = try CodexManager.init(self.allocator, self.root.io, self.home_path, environ);
        }
        return .{ .context = self, .acquire_fn = acquireCodexCredential };
    }

    fn acquireCodexCredential(ctx: ?*anyopaque, a: std.mem.Allocator, alias: []const u8, cancel: ?*const @import("../core/protocol.zig").Cancellation, timeout: u32) !codex_auth.RequestCredential {
        const self: *App = @ptrCast(@alignCast(ctx orelse return error.MissingCredentialSource));
        const manager = self.codex_manager orelse return error.MissingCredentialSource;
        // Inference classifies the shared timeout/cancellation errors, not
        // browser-login outcomes. A failed refresh has sent no model request.
        var credential = manager.source().acquire(a, alias, cancel, timeout) catch |err| switch (err) {
            error.OAuthTimeout => return error.Timeout,
            error.Cancelled => return error.Canceled,
            else => return err,
        };
        errdefer credential.deinit(a);
        try self.journal.rememberKey(credential.access_token);
        try self.journal.rememberKey(credential.redaction_refresh_token orelse return error.CodexSecretRegistrationUnavailable);
        return credential;
    }

    fn initPrimaryClient(self: *App, config: *const cfg.Config, key: []const u8, environ: *const std.process.Environ.Map) !http.Client {
        if (isCodex(config.*)) return http.Client.initCodexWithEnv(self.allocator, self.root.io, config, try self.ensureCodexSource(environ), environ);
        return http.Client.initWithEnv(self.allocator, self.root.io, config, key, environ);
    }

    fn journalStreamPrefix(raw: *anyopaque, text: []const u8) usize {
        const journal: *Journal = @ptrCast(@alignCast(raw));
        return journal.streamPrefix(text);
    }

    fn journalContainsSecret(raw: *anyopaque, text: []const u8) bool {
        const journal: *Journal = @ptrCast(@alignCast(raw));
        return journal.containsSecret(text);
    }

    pub const SettingsRefresh = enum { none, image_model, image_credential, suggestion_model, proxy_models };
    pub const SettingsReplacement = struct {
        config: ?std.json.Parsed(cfg.Config) = null,
        replace_image: bool,
        changes_tools: bool,
        image_client: ?*ImageClient = null,
        prefix: ?r.Runtime.ToolPrefix = null,

        pub fn deinit(self: *SettingsReplacement) void {
            if (self.image_client) |client| client.deinit();
            if (self.prefix) |*prefix| prefix.deinit();
            if (self.config) |*config| cfg.release(config);
        }
    };

    /// Prepare all fallible work before writing global settings. No requests,
    /// primary reconnect or canonical mutations occur here.
    pub fn prepareSettings(self: *App, declaration: cfg.Config, environ: *const std.process.Environ.Map) !SettingsReplacement {
        return self.prepareSettingsRefresh(declaration, environ, .none);
    }

    pub fn prepareSettingsRefresh(self: *App, declaration: cfg.Config, environ: *const std.process.Environ.Map, refresh: SettingsRefresh) !SettingsReplacement {
        if (self.runtime.busy.load(.acquire)) return error.Busy;
        if (self.runtime.poisoned) return error.UnsafeToContinue;
        // Restoring a missing image credential must not reconnect the primary.
        const proxy_refresh = refresh == .proxy_models;
        var result: SettingsReplacement = .{
            // An explicit proxy edit replaces the auxiliary owner so its next
            // request uses the new allowlist. The primary client/config stay
            // frozen; result.config keeps the active proxy below.
            .replace_image = refresh == .image_model or refresh == .image_credential or proxy_refresh or
                self.config.value.limits.request_timeout_ms != declaration.limits.request_timeout_ms or
                !optionalStringEqual(self.config.value.image.model, declaration.image.model),
            .changes_tools = self.config.value.imageActive() != declaration.imageActive(),
        };
        errdefer result.deinit();
        result.config = try @import("settings_selection.zig").activeClone(self.allocator, self.runtime.effectiveConfig(), declaration);
        if (result.replace_image) {
            try rememberConfiguredKeys(&self.journal, declaration, environ);
            result.image_client = try image_setup.create(self.allocator, self.root.io, declaration, environ);
            if (refresh == .image_model and declaration.imageActive() and result.image_client == null)
                return error.ImageModelUnavailable;
        }
        if (result.changes_tools and self.runtime.selector.effective() == .anthropic)
            result.prefix = try self.runtime.prepareToolPrefix();
        return result;
    }

    /// Called only after settings save.
    pub fn installSettings(self: *App, replacement: *SettingsReplacement) void {
        std.debug.assert(!self.runtime.busy.load(.acquire));
        self.runtime.invalidateRetry();
        self.thinking_control.clear();
        var previous_config = self.config;
        self.config = replacement.config.?;
        replacement.config = null;
        // Keep the used pool/authorization/proxy storage in its original slot.
        self.client.config = &self.config.value;
        self.runtime.config = &self.config.value;
        self.executor.config = &self.config.value;
        defer cfg.release(&previous_config);
        if (replacement.prefix) |*prefix| {
            self.runtime.installToolPrefix(prefix);
            replacement.prefix = null;
        }
        if (replacement.replace_image) {
            if (self.image_client) |client| client.deinit();
            self.image_client = replacement.image_client;
            replacement.image_client = null;
        }
        self.executor.image = self.imageService();
        // Rebinding republishes the same instance-owned registry; running jobs
        // keep their frozen cwd/environment and are never touched here.
        self.executor.background = self.background.service();
        self.runtime.executor = self.executor.executor();
        // Schema edits affect future estimates, not the latest server-reported
        // primary usage (including fresh-session zero or genuinely unknown).
    }

    /// Heap-placed until publication: the unused client borrows this config.
    /// No requests may use it before installConnection rebinds App's pointers.
    pub const ConnectionReplacement = struct {
        owner: *App,
        config: std.json.Parsed(cfg.Config),
        client: http.Client,
        image_client: ?*ImageClient = null,
        plan: r.Runtime.SelectionPlan,

        pub fn deinit(self: *ConnectionReplacement) void {
            const a = self.owner.allocator;
            self.client.deinit();
            if (self.image_client) |client| client.deinit();
            cfg.release(&self.config);
            a.destroy(self);
        }
    };

    /// Consumes parsed on every path. The current App and canonical history are
    /// unchanged on failure; extending known-key redaction is fail-closed.
    pub fn prepareConnection(self: *App, parsed: std.json.Parsed(cfg.Config), environ: *const std.process.Environ.Map) !*ConnectionReplacement {
        return self.prepareConnectionWithImageProxy(parsed, environ, parsed.value.proxy);
    }

    /// A sign-in restores the frozen primary route. The image service follows
    /// the latest proxy edits, which can differ from that frozen route.
    pub fn prepareConnectionWithImageProxy(self: *App, parsed: std.json.Parsed(cfg.Config), environ: *const std.process.Environ.Map, image_proxy: ?cfg.ProxyConfig) !*ConnectionReplacement {
        var owned = parsed;
        errdefer cfg.release(&owned);
        if (self.runtime.poisoned) return error.UnsafeToContinue;
        const plan = try self.runtime.planSelection(owned.value, true);
        if (!cfg.policyLimitsEqual(owned.value.limits, self.runtime.effectiveConfig().limits)) return error.ConnectionLimitsChanged;
        const key = if (isCodex(owned.value)) blk: {
            if (owned.value.provider.codex_oauth == null) return error.ApiKeyNotFound;
            break :blk try self.allocator.alloc(u8, 0);
        } else try cfg.resolveApiKey(self.allocator, owned.value, environ);
        defer {
            std.crypto.secureZero(u8, key);
            self.allocator.free(key);
        }
        if (key.len != 0) try self.journal.rememberKey(key);
        try rememberConfiguredKeys(&self.journal, owned.value, environ);
        const replacement = try self.allocator.create(ConnectionReplacement);
        errdefer self.allocator.destroy(replacement);
        replacement.owner = self;
        replacement.config = owned;
        replacement.plan = plan;
        replacement.client = try self.initPrimaryClient(&replacement.config.value, key, environ);
        errdefer replacement.client.deinit();
        var image_config = replacement.config.value;
        image_config.proxy = image_proxy;
        replacement.image_client = try image_setup.create(self.allocator, self.root.io, image_config, environ);
        errdefer if (replacement.image_client) |client| client.deinit();
        return replacement;
    }

    /// Publish the saved connection.
    pub fn installConnection(self: *App, replacement: *ConnectionReplacement) void {
        std.debug.assert(replacement.owner == self);
        self.runtime.applySelection(replacement.plan);
        self.thinking_control.clear();
        var previous = self.config;
        // Never relocate a used pool: destroy it in its original App slot.
        self.client.deinit();
        self.config = replacement.config;
        self.client = replacement.client;
        self.client.config = &self.config.value;
        self.runtime.config = &self.config.value;
        self.executor.config = &self.config.value;
        self.runtime.model = self.client.model();
        if (self.image_client) |client| client.deinit();
        self.image_client = replacement.image_client;
        self.executor.image = self.imageService();
        // A connection install rebinds the same background owner; existing
        // services keep their startup cwd/environment and cleanup policy.
        self.executor.background = self.background.service();
        self.runtime.executor = self.executor.executor();
        self.recordSelection();
        self.allocator.destroy(replacement);
        cfg.release(&previous);
    }

    /// Interactive owner pins the immutable ID before the first submission.
    /// Headless callers retain lazy ID generation and need not call this.
    pub fn pinSessionID(self: *App, id: [32]u8) !void {
        if (self.runtime.busy.load(.acquire)) return error.Busy;
        try self.journal.pinSessionID(id);
        self.client.session_id = id;
    }

    /// Point the session preface at a new working directory. The startup tool
    /// root stays put. The next run appends a context message when the resolved
    /// cwd, shell, project root, or AGENTS text differs. A change before the
    /// first run rebuilds the fresh prefix instead of appending an update.
    pub fn setWorkingDirectory(self: *App, cwd: []const u8) !void {
        if (self.runtime.busy.load(.acquire)) return error.Busy;
        var opened = try fs.Root.open(self.allocator, self.root.io, cwd);
        defer opened.deinit();
        const path = try self.allocator.dupe(u8, opened.path);
        self.allocator.free(self.session_cwd);
        self.session_cwd = path;
        self.subagent.deps.session_cwd = path;
    }

    fn loadSessionPolicy(ctx: *anyopaque, a: std.mem.Allocator) !session_context.Snapshot {
        const self: *App = @ptrCast(@alignCast(ctx));
        // Runtime loads the session preface once on entry to a prompt, before
        // compaction or normal model rounds (never between tool rounds).
        self.client.codex_turn = if (self.client.codex_source != null) .{} else null;
        const session_id: []const u8 = if (self.client.session_id) |value| value[0..] else "";
        return session_context.loadWithSession(a, self.root.io, self.home_path, self.session_cwd, self.shell_name, session_id);
    }

    /// Owner-only fixed-size publication; no allocation or disk wait after
    /// successful selection publication, and no borrowed old config bytes.
    pub fn recordSelection(self: *App) void {
        self.journal.protocol = self.config.value.model.protocol;
        self.journal.setSelection(@import("selection.zig").capture(self.config.value));
    }

    /// 按创建的逆序释放资源，最后销毁自身。
    /// 后台任务清理无法确认时返回 error.CleanupUnconfirmed（已打印具体 Job）；
    /// 无论成败都会释放自身，调用方只能据此决定退出码，不能继续复用实例。
    pub fn close(self: *App) !void {
        const a = self.allocator;
        var cleanup_error: ?anyerror = null;
        self.subagent.deinit();
        self.runtime.deinit();
        self.memory_cache.deinit();
        self.output_store.deinit();
        // The foreground task is joined above. Only then
        // notify every background service to cancel and join the whole set, so
        // no worker can borrow a root/environment that is about to be released.
        self.background.close() catch |err| {
            cleanup_error = err;
        };
        if (self.image_client) |client| client.deinit();
        self.journal.deinit();
        self.client.deinit();
        if (self.codex_manager) |manager| manager.deinit();
        self.environment.deinit();
        self.root.deinit();
        a.free(self.session_cwd);
        a.free(self.shell_name);
        a.free(self.home_path);
        a.free(self.auth_path);
        cfg.release(&self.config);
        a.destroy(self);
        if (cleanup_error) |err| return err;
    }

    /// teardown 专用：close() 的失败已打印，defer/析构路径不能传播错误。
    pub fn deinit(self: *App) void {
        self.close() catch {};
    }
};

fn applyChildEffort(config: *cfg.Config, effort: ?[]const u8) !void {
    const name = effort orelse return;
    const level = @import("../presentation/activity.zig").ReasoningEffort.fromName(name);
    const cap = @import("../core/thinking.zig").resolve(config.provider.base_url, config.model.name, config.model.reasoning);
    if (!cap.levels.contains(level)) return error.UnsupportedReasoningEffort;
    config.model.reasoning_effort = level.name(); // static logical name, not borrowed tool input
}

fn isCodexProvider(provider: cfg.Provider) bool {
    return provider.kind == .openai_codex and
        std.mem.eql(u8, provider.base_url, cfg.providers.Id.openai_codex.baseUrl());
}

fn isCodex(config: cfg.Config) bool {
    return isCodexProvider(config.provider);
}

fn optionalStringEqual(a: ?[]const u8, b: ?[]const u8) bool {
    if (a) |left| return if (b) |right| std.mem.eql(u8, left, right) else false;
    return b == null;
}

// 配置加载可经由符号链接，但文件工具必须保护最终实际文件，而非 HOME 的词法别名。
