// SPDX-License-Identifier: MPL-2.0
// Native Zig bridge executable used by Stapeln.NativeBridge.

const std = @import("std");

const Service = struct {
    name: []const u8,
    kind: []const u8 = "unknown",
    port: ?i32 = null,
    depends_on: ?std.json.Value = null,
};

const Stack = struct {
    id: u64,
    name: []const u8,
    description: ?[]const u8 = null,
    services: []Service = &[_]Service{},
    /// The canvas document, kept exactly as sent. The bridge never reads it.
    design: ?std.json.Value = null,
    created_at: []const u8,
    updated_at: []const u8,
};

/// No defaults: a file without both fields is not a store, so it is refused.
const Store = struct {
    next_id: u64,
    stacks: []Stack,
};

const ServiceInput = struct {
    name: ?[]const u8 = null,
    kind: ?[]const u8 = null,
    port: ?i32 = null,
    depends_on: ?std.json.Value = null,
};

const CreatePayload = struct {
    name: ?[]const u8 = null,
    description: ?[]const u8 = null,
    services: ?[]ServiceInput = null,
    design: ?std.json.Value = null,
};

const UpdateAttrs = struct {
    name: ?[]const u8 = null,
    description: ?[]const u8 = null,
    services: ?[]ServiceInput = null,
    design: ?std.json.Value = null,
};

const UpdatePayload = struct {
    id: u64 = 0,
    attrs: UpdateAttrs = .{},
};

const IdPayload = struct {
    id: u64 = 0,
};

const Finding = struct {
    id: []const u8,
    severity: []const u8,
    message: []const u8,
    hint: []const u8,
};

const ValidationResult = struct {
    score: i32,
    findings: []Finding,
    stack: Stack,
};

const EmptyPayload = struct {};

/// The largest store this program will read. It must never save a larger one,
/// because it could not be opened again.
const max_store_bytes = 64 * 1024 * 1024;

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa.allocator());
    defer arena.deinit();
    const allocator = arena.allocator();

    const args = try std.process.argsAlloc(allocator);
    if (args.len < 3) {
        try writeError("invalid_arguments");
        return;
    }

    const op = args[1];
    const payload_json = args[2];

    // The caller says where the store is. A built-in default would be a second
    // opinion about where the user's data lives.
    const configured_path = std.process.getEnvVarOwned(allocator, "STAPELN_NATIVE_STORE") catch
        return writeError("store_path_missing");

    // Links are followed once, here, so that reads, the lock and the rename all
    // use the real file.
    const store_path = try followLinks(allocator, configured_path);

    if (std.mem.eql(u8, op, "create_stack")) {
        const payload = parsePayload(CreatePayload, allocator, payload_json) catch
            return writeError("invalid_payload");
        const stack = createStack(allocator, store_path, payload) catch |err| return writeFailure(err);
        return writeOk(.{ .ok = stack });
    }

    if (std.mem.eql(u8, op, "update_stack")) {
        const payload = parsePayload(UpdatePayload, allocator, payload_json) catch
            return writeError("invalid_payload");
        const stack = updateStack(allocator, store_path, payload) catch |err| return writeFailure(err);
        return writeOk(.{ .ok = stack });
    }

    const store = readStore(allocator, store_path) catch |err| return writeFailure(err);

    if (std.mem.eql(u8, op, "list_stacks")) {
        _ = parsePayload(EmptyPayload, allocator, payload_json) catch return writeError("invalid_payload");
        return writeOk(.{ .ok = store.stacks });
    }

    if (std.mem.eql(u8, op, "get_stack")) {
        const payload = parsePayload(IdPayload, allocator, payload_json) catch return writeError("invalid_payload");
        const index = findStackIndex(store.stacks, payload.id) orelse return writeError("not_found");
        return writeOk(.{ .ok = store.stacks[index] });
    }

    if (std.mem.eql(u8, op, "validate_stack")) {
        const payload = parsePayload(IdPayload, allocator, payload_json) catch return writeError("invalid_payload");
        const index = findStackIndex(store.stacks, payload.id) orelse return writeError("not_found");
        return writeOk(.{ .ok = try validateStack(allocator, store.stacks[index]) });
    }

    try writeError("unsupported_operation");
}

fn createStack(allocator: std.mem.Allocator, store_path: []const u8, payload: CreatePayload) !Stack {
    const lock = try lockStore(allocator, store_path);
    defer lock.close();
    var store = try readStore(allocator, store_path);

    const now = try nowTimestamp(allocator);
    const new_id = if (store.next_id == 0) 1 else store.next_id;

    const stack = Stack{
        .id = new_id,
        .name = nonEmpty(payload.name) orelse try std.fmt.allocPrint(allocator, "stack-{d}", .{new_id}),
        .description = nonEmpty(payload.description),
        .services = try normalizeServices(allocator, payload.services),
        .design = payload.design,
        .created_at = now,
        .updated_at = now,
    };

    store.stacks = try appendStack(allocator, store.stacks, stack);
    store.next_id = new_id + 1;

    try writeStore(allocator, store_path, store, max_store_bytes);
    return stack;
}

fn updateStack(allocator: std.mem.Allocator, store_path: []const u8, payload: UpdatePayload) !Stack {
    const lock = try lockStore(allocator, store_path);
    defer lock.close();
    var store = try readStore(allocator, store_path);

    const index = findStackIndex(store.stacks, payload.id) orelse return error.NotFound;
    var current = store.stacks[index];

    if (nonEmpty(payload.attrs.name)) |name| {
        current.name = name;
    }

    if (nonEmpty(payload.attrs.description)) |description| {
        current.description = description;
    }

    if (payload.attrs.services) |services| {
        current.services = try normalizeServices(allocator, services);
    }

    if (payload.attrs.design) |design| {
        current.design = design;
    }

    current.updated_at = try nowTimestamp(allocator);
    store.stacks[index] = current;

    try writeStore(allocator, store_path, store, max_store_bytes);
    return current;
}

/// Every call is its own process, so a change must hold this lock from reading
/// the store to renaming the new one into place. Without it two changes at once
/// both start from the same store and the second drops the first. Readers need
/// no lock: a rename shows them either the old store or the new one. The lock is
/// a separate file because the store file itself is replaced. The system
/// releases it when the process ends, however it ends.
fn lockStore(allocator: std.mem.Allocator, store_path: []const u8) !std.fs.File {
    if (std.fs.path.dirname(store_path)) |parent| {
        std.fs.cwd().makePath(parent) catch return error.StoreWriteFailed;
    }
    const lock_path = try std.fmt.allocPrint(allocator, "{s}.lock", .{store_path});
    return std.fs.cwd().createFile(lock_path, .{ .truncate = false, .lock = .exclusive, .mode = 0o600 }) catch
        return error.StoreWriteFailed;
}

/// A rename replaces a link instead of the file it points to, so find that file
/// first. It may not exist yet. A link that loops is returned as it is, and
/// readStore then refuses it.
fn followLinks(allocator: std.mem.Allocator, store_path: []const u8) ![]const u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    var current = store_path;
    for (0..40) |_| {
        const target = std.fs.cwd().readLink(current, &buffer) catch return current;
        current = if (std.fs.path.isAbsolute(target))
            try allocator.dupe(u8, target)
        else
            try std.fs.path.join(allocator, &.{ std.fs.path.dirname(current) orelse ".", target });
    }
    return store_path;
}

fn writeFailure(err: anyerror) !void {
    return switch (err) {
        error.NotFound => writeError("not_found"),
        error.StoreUnreadable => writeError("store_unreadable"),
        error.StoreWriteFailed => writeError("store_write_failed"),
        error.StoreFull => writeError("store_full"),
        else => err,
    };
}

fn parsePayload(comptime T: type, allocator: std.mem.Allocator, json: []const u8) !T {
    const parsed = try std.json.parseFromSlice(T, allocator, json, .{
        .ignore_unknown_fields = true,
        .parse_numbers = false, // keep numbers inside a design as they were written
    });
    return parsed.value;
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const input = value orelse return null;
    const trimmed = std.mem.trim(u8, input, " \n\r\t");
    if (trimmed.len == 0) return null;
    return trimmed;
}

fn nowTimestamp(allocator: std.mem.Allocator) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{d}", .{std.time.timestamp()});
}

fn normalizeServices(allocator: std.mem.Allocator, services_opt: ?[]ServiceInput) ![]Service {
    const services = services_opt orelse return &[_]Service{};
    if (services.len == 0) return &[_]Service{};

    const normalized = try allocator.alloc(Service, services.len);
    for (services, 0..) |service, idx| {
        normalized[idx] = Service{
            .name = nonEmpty(service.name) orelse "unnamed-service",
            .kind = nonEmpty(service.kind) orelse "unknown",
            .port = if (service.port != null and service.port.? > 0) service.port.? else null,
            .depends_on = service.depends_on,
        };
    }
    return normalized;
}

fn appendStack(allocator: std.mem.Allocator, stacks: []Stack, stack: Stack) ![]Stack {
    const out = try allocator.alloc(Stack, stacks.len + 1);
    std.mem.copyForwards(Stack, out[0..stacks.len], stacks);
    out[stacks.len] = stack;
    return out;
}

fn findStackIndex(stacks: []Stack, id: u64) ?usize {
    for (stacks, 0..) |stack, idx| {
        if (stack.id == id) {
            return idx;
        }
    }

    return null;
}

/// Loads the store. Only a missing file means "no stacks yet". A file that is
/// there but cannot be read or parsed is refused, because treating it as empty
/// would let the next write replace the user's data.
fn readStore(allocator: std.mem.Allocator, store_path: []const u8) !Store {
    const file = std.fs.cwd().openFile(store_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .{ .next_id = 1, .stacks = &.{} },
        else => return error.StoreUnreadable,
    };
    defer file.close();

    const data = file.readToEndAlloc(allocator, max_store_bytes) catch return error.StoreUnreadable;

    // An unknown field means a newer version wrote this store. Reading on would
    // drop that field at the next save, so refuse instead.
    const parsed = std.json.parseFromSlice(Store, allocator, data, .{
        .ignore_unknown_fields = false,
        .parse_numbers = false,
    }) catch return error.StoreUnreadable;

    return parsed.value;
}

/// Writes a temporary file beside the store, then renames it into place, so an
/// interrupted write leaves the previous store intact.
fn writeStore(allocator: std.mem.Allocator, store_path: []const u8, store: Store, limit: usize) !void {
    const data = try std.json.Stringify.valueAlloc(allocator, store, .{});
    if (data.len >= limit) return error.StoreFull;
    replaceFile(store_path, data) catch return error.StoreWriteFailed;
}

fn replaceFile(store_path: []const u8, data: []const u8) !void {
    const mode = if (std.fs.cwd().statFile(store_path)) |stat| stat.mode else |err| switch (err) {
        error.FileNotFound => std.fs.File.default_mode,
        else => return err,
    };

    var buffer: [4096]u8 = undefined;
    var atomic = try std.fs.cwd().atomicFile(store_path, .{
        .mode = mode,
        .make_path = true,
        .write_buffer = &buffer,
    });
    defer atomic.deinit();

    try atomic.file_writer.interface.writeAll(data);
    try atomic.flush();
    try atomic.file_writer.file.sync();
    try atomic.renameIntoPlace();
}

fn writeOk(value: anytype) !void {
    var buffer: [4096]u8 = undefined;
    var stdout = std.fs.File.stdout().writer(&buffer);
    try std.json.Stringify.value(value, .{}, &stdout.interface);
    try stdout.interface.flush();
}

fn writeError(reason: []const u8) !void {
    try writeOk(.{ .@"error" = reason });
}

fn validateStack(allocator: std.mem.Allocator, stack: Stack) !ValidationResult {
    var findings: std.ArrayList(Finding) = .empty;
    var penalty: i32 = 0;

    if (stack.services.len == 0) {
        try findings.append(allocator, Finding{
            .id = "services.empty",
            .severity = "high",
            .message = "Stack has no services configured.",
            .hint = "Define at least one service before simulation or deployment.",
        });
        penalty += 20;
    }

    for (stack.services, 0..) |service, index| {
        if (std.mem.eql(u8, service.kind, "") or std.mem.eql(u8, service.kind, "unknown")) {
            try findings.append(allocator, Finding{
                .id = try std.fmt.allocPrint(allocator, "services.kind_missing.{d}", .{index + 1}),
                .severity = "medium",
                .message = try std.fmt.allocPrint(allocator, "Service #{d} has no kind.", .{index + 1}),
                .hint = "Set kind (for example web, worker, or db).",
            });
            penalty += 10;
        }

        if (service.port) |port| {
            if (port < 1 or port > 65535) {
                try findings.append(allocator, Finding{
                    .id = try std.fmt.allocPrint(allocator, "services.invalid_port.{d}", .{index + 1}),
                    .severity = "high",
                    .message = try std.fmt.allocPrint(allocator, "Service #{d} has invalid port {d}.", .{ index + 1, port }),
                    .hint = "Use a TCP/UDP port in range 1..65535.",
                });
                penalty += 20;
            }
        }
    }

    for (stack.services, 0..) |left, left_idx| {
        var right_idx: usize = left_idx + 1;
        while (right_idx < stack.services.len) : (right_idx += 1) {
            const right = stack.services[right_idx];

            if (std.mem.eql(u8, left.name, right.name)) {
                try findings.append(allocator, Finding{
                    .id = try std.fmt.allocPrint(allocator, "services.duplicate_name.{s}", .{left.name}),
                    .severity = "high",
                    .message = try std.fmt.allocPrint(allocator, "Service name `{s}` appears multiple times.", .{left.name}),
                    .hint = "Give each service a unique name.",
                });
                penalty += 20;
            }

            if (left.port != null and right.port != null and left.port.? == right.port.?) {
                try findings.append(allocator, Finding{
                    .id = try std.fmt.allocPrint(allocator, "services.duplicate_port.{d}", .{left.port.?}),
                    .severity = "medium",
                    .message = try std.fmt.allocPrint(allocator, "Multiple services use port {d}.", .{left.port.?}),
                    .hint = "Assign unique service ports where possible.",
                });
                penalty += 10;
            }
        }
    }

    var score: i32 = 100 - penalty;
    if (score < 0) score = 0;

    return ValidationResult{
        .score = score,
        .findings = try findings.toOwnedSlice(allocator),
        .stack = stack,
    };
}

test "an empty stack is reported and loses 20 points" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const report = try validateStack(arena.allocator(), .{
        .id = 1,
        .name = "empty",
        .created_at = "0",
        .updated_at = "0",
    });
    try std.testing.expectEqual(@as(i32, 80), report.score);
    try std.testing.expectEqualStrings("services.empty", report.findings[0].id);
}

test "duplicate names, duplicate ports and bad ports are each reported" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var services = [_]Service{
        .{ .name = "api", .kind = "web", .port = 70000 },
        .{ .name = "api", .kind = "web", .port = 70000 },
    };
    const report = try validateStack(arena.allocator(), .{
        .id = 1,
        .name = "clash",
        .services = &services,
        .created_at = "0",
        .updated_at = "0",
    });
    // Two invalid ports (20 each), one duplicate name (20), one duplicate port (10).
    try std.testing.expectEqual(@as(usize, 4), report.findings.len);
    try std.testing.expectEqual(@as(i32, 30), report.score);
}

const StoreFixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    path: []const u8,

    fn init() !StoreFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer arena.deinit();
        const dir = try tmp.dir.realpathAlloc(arena.allocator(), ".");
        const path = try std.fs.path.join(arena.allocator(), &.{ dir, "store.json" });
        return .{ .tmp = tmp, .arena = arena, .path = path };
    }

    fn deinit(self: *StoreFixture) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    /// The contents must be refused by readStore and still be there afterwards.
    fn expectRefused(self: *StoreFixture, contents: []const u8) !void {
        try self.tmp.dir.writeFile(.{ .sub_path = "store.json", .data = contents });
        try std.testing.expectError(error.StoreUnreadable, readStore(self.arena.allocator(), self.path));
        const after = try self.tmp.dir.readFileAlloc(self.arena.allocator(), "store.json", 4096);
        try std.testing.expectEqualStrings(contents, after);
    }
};

test "store: a missing file is an empty store" {
    var fixture = try StoreFixture.init();
    defer fixture.deinit();
    const store = try readStore(fixture.arena.allocator(), fixture.path);
    try std.testing.expectEqual(@as(u64, 1), store.next_id);
    try std.testing.expectEqual(@as(usize, 0), store.stacks.len);
}

test "store: a corrupt file is refused" {
    var fixture = try StoreFixture.init();
    defer fixture.deinit();
    try fixture.expectRefused("not json at all");
    // Valid JSON that is not a store must not be taken for an empty one.
    try fixture.expectRefused("{\"other\":true}");
}

test "store: a truncated file is refused" {
    var fixture = try StoreFixture.init();
    defer fixture.deinit();
    try fixture.expectRefused("{\"next_id\":2,\"stacks\":[{\"id\":1,\"na");
    try fixture.expectRefused("");
}

test "store: an unreadable file is refused" {
    var fixture = try StoreFixture.init();
    defer fixture.deinit();
    // A link to itself cannot be opened by any user, root included.
    try fixture.tmp.dir.symLink("store.json", "store.json", .{});
    try std.testing.expectError(error.StoreUnreadable, readStore(fixture.arena.allocator(), fixture.path));
}

test "store: a write replaces the file, keeps its mode and leaves no temporary file" {
    var fixture = try StoreFixture.init();
    defer fixture.deinit();
    const allocator = fixture.arena.allocator();

    const original = try fixture.tmp.dir.createFile("store.json", .{ .mode = 0o600 });
    try original.writeAll("{\"next_id\":1,\"stacks\":[]}");
    const inode = (try original.stat()).inode;
    original.close();

    var stacks = [_]Stack{.{ .id = 1, .name = "kept", .created_at = "0", .updated_at = "0" }};
    try writeStore(allocator, fixture.path, .{ .next_id = 2, .stacks = &stacks }, max_store_bytes);

    const store = try readStore(allocator, fixture.path);
    try std.testing.expectEqualStrings("kept", store.stacks[0].name);

    const stat = try fixture.tmp.dir.statFile("store.json");
    try std.testing.expect(stat.inode != inode); // renamed over, not truncated
    try std.testing.expectEqual(@as(std.fs.File.Mode, 0o600), stat.mode & 0o777);

    var dir = try std.fs.cwd().openDir(std.fs.path.dirname(fixture.path).?, .{ .iterate = true });
    defer dir.close();
    var entries = dir.iterate();
    var count: usize = 0;
    while (try entries.next()) |_| count += 1;
    try std.testing.expectEqual(@as(usize, 1), count);
}

fn createMany(store_path: []const u8, failures: *std.atomic.Value(usize)) void {
    for (0..5) |_| {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        _ = createStack(arena.allocator(), store_path, .{ .name = "one of many" }) catch {
            _ = failures.fetchAdd(1, .monotonic);
        };
    }
}

test "store: creates at the same time are all kept, each with its own id" {
    var fixture = try StoreFixture.init();
    defer fixture.deinit();

    var failures = std.atomic.Value(usize).init(0);
    var threads: [8]std.Thread = undefined;
    for (&threads) |*thread| {
        thread.* = try std.Thread.spawn(.{}, createMany, .{ fixture.path, &failures });
    }
    for (threads) |thread| thread.join();

    try std.testing.expectEqual(@as(usize, 0), failures.load(.monotonic));
    const store = try readStore(fixture.arena.allocator(), fixture.path);
    try std.testing.expectEqual(@as(usize, 40), store.stacks.len);
    for (store.stacks, 1..) |stack, id| try std.testing.expectEqual(id, stack.id);
}

test "store: a linked store keeps its link and saves to the real file" {
    var fixture = try StoreFixture.init();
    defer fixture.deinit();
    const allocator = fixture.arena.allocator();

    // The target is relative to the link and does not exist yet.
    try fixture.tmp.dir.makeDir("durable");
    try fixture.tmp.dir.symLink("durable/real.json", "store.json", .{});

    for (0..2) |_| {
        const path = try followLinks(allocator, fixture.path);
        _ = try createStack(allocator, path, .{ .name = "linked" });
    }

    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("durable/real.json", try fixture.tmp.dir.readLink("store.json", &buffer));
    const store = try readStore(allocator, fixture.path);
    try std.testing.expectEqual(@as(usize, 2), store.stacks.len);
}

test "store: a design and service dependencies are kept through create and update" {
    var fixture = try StoreFixture.init();
    defer fixture.deinit();
    const allocator = fixture.arena.allocator();

    const design = "{\"canvas\":{\"zoom\":1.50,\"big\":12345678901234567890123},\"note\":\"Vörðr\"}";
    const create = "{\"name\":\"d\",\"design\":" ++ design ++
        ",\"services\":[{\"name\":\"api\",\"kind\":\"web\",\"depends_on\":[\"db\"]}]}";
    _ = try createStack(allocator, fixture.path, try parsePayload(CreatePayload, allocator, create));
    // Renaming the stack must not touch the rest.
    _ = try updateStack(allocator, fixture.path, .{ .id = 1, .attrs = .{ .name = "renamed" } });

    const store = try readStore(allocator, fixture.path);
    const saved = store.stacks[0];
    try std.testing.expectEqualStrings("renamed", saved.name);
    try std.testing.expectEqualStrings(design, try std.json.Stringify.valueAlloc(allocator, saved.design, .{}));
    try std.testing.expectEqualStrings(
        "[\"db\"]",
        try std.json.Stringify.valueAlloc(allocator, saved.services[0].depends_on, .{}),
    );

    const update = "{\"id\":1,\"attrs\":{\"design\":{\"canvas\":2}}}";
    const updated = try updateStack(allocator, fixture.path, try parsePayload(UpdatePayload, allocator, update));
    try std.testing.expectEqualStrings(
        "{\"canvas\":2}",
        try std.json.Stringify.valueAlloc(allocator, updated.design, .{}),
    );
}

test "store: a store with a field from a newer version is refused" {
    var fixture = try StoreFixture.init();
    defer fixture.deinit();
    try fixture.expectRefused("{\"next_id\":1,\"stacks\":[],\"later\":true}");
    try fixture.expectRefused("{\"next_id\":2,\"stacks\":[{\"id\":1,\"name\":\"a\",\"created_at\":\"0\",\"updated_at\":\"0\",\"later\":1}]}");
}

test "store: anything it saves can be read again, and a full store is refused" {
    var fixture = try StoreFixture.init();
    defer fixture.deinit();
    const allocator = fixture.arena.allocator();

    // Larger than the 4 MiB that reading used to allow.
    const text = try allocator.alloc(u8, 5 * 1024 * 1024);
    @memset(text, 'x');
    _ = try createStack(allocator, fixture.path, .{ .name = "large", .design = .{ .string = text } });
    const before = try readStore(allocator, fixture.path);
    try std.testing.expectEqual(@as(usize, 1), before.stacks.len);

    try std.testing.expectError(error.StoreFull, writeStore(allocator, fixture.path, before, 1024));
    const after = try readStore(allocator, fixture.path);
    try std.testing.expectEqual(@as(usize, text.len), after.stacks[0].design.?.string.len);
}
