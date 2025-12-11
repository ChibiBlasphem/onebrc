const std = @import("std");

const HASH_SIZE = 4096;
const NAMES_BUFFER_SIZE = 512 * 1024;
const NUM_THREADS = 10;

const Entry = struct {
    occupied: bool = false,
    hash: u32 = 0,
    name: []const u8 = &.{},
    min: i16 = 0,
    max: i16 = 0,
    sum: i64 = 0,
    count: u32 = 0,
};

const NameBuffer = struct {
    data: []u8,
    len: usize,

    pub fn init(allocator: std.mem.Allocator, size: usize) !NameBuffer {
        const buf = try allocator.alloc(u8, size);
        return .{ .data = buf, .len = 0 };
    }

    pub fn add(self: *NameBuffer, name: []const u8) []const u8 {
        const start = self.len;
        const end = start + name.len;

        std.mem.copyForwards(u8, self.data[start..end], name);

        self.len = end;
        return self.data[start..end];
    }
};

const StationsTable = struct {
    entries: []Entry,
    mask: usize,
    names: NameBuffer,

    pub fn init(allocator: std.mem.Allocator, capacity: usize, nameBufferSize: usize) !StationsTable {
        const pow2Cap = try std.math.ceilPowerOfTwo(usize, capacity);
        const entries = try allocator.alloc(Entry, pow2Cap);

        for (entries) |*e| e.* = Entry{};

        return StationsTable{
            .entries = entries,
            .mask = pow2Cap - 1,
            .names = try NameBuffer.init(allocator, nameBufferSize),
        };
    }

    pub fn getOrInsert(self: *StationsTable, name: []const u8) *Entry {
        const hash = @as(u32, @truncate(std.hash.Wyhash.hash(0, name)));

        var index = hash & self.mask;
        while (true) {
            var entry = &self.entries[index];

            if (!entry.occupied) {
                entry.occupied = true;
                entry.hash = hash;
                entry.name = self.names.add(name);

                entry.min = 30000;
                entry.max = -30000;
                entry.sum = 0;
                entry.count = 0;

                return entry;
            }

            if (entry.hash == hash and std.mem.eql(u8, entry.name, name)) {
                return entry;
            }

            index = (index + 1) & self.mask;
        }
    }

    pub fn collect(self: *StationsTable, allocator: std.mem.Allocator) ![]Entry {
        var list = try allocator.alloc(Entry, self.entries.len);
        var count: usize = 0;

        for (self.entries) |e| {
            if (e.occupied) {
                list[count] = e;
                count += 1;
            }
        }

        return list[0..count];
    }

    pub fn writeReport(self: *StationsTable, writer: anytype, allocator: std.mem.Allocator) !void {
        const stations = try self.collect(allocator);

        sortStations(stations);

        try writer.writeByte('{');
        var first = true;
        for (stations) |e| {
            if (!first) try writer.writeAll(", ");
            first = false;

            try writeResult(writer, e);
        }

        try writer.writeByte('}');
    }
};

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const path = "measurements.txt";
    var stationsTable = try StationsTable.init(allocator, HASH_SIZE * NUM_THREADS, NAMES_BUFFER_SIZE);

    try processMultiThread(allocator, path, &stationsTable);

    try stationsTable.writeReport(std.io.getStdOut().writer(), allocator);
    std.debug.print("\n\n", .{});
}

fn processMultiThread(allocator: std.mem.Allocator, path: []const u8, stationsTable: *StationsTable) !void {
    const cwd = std.fs.cwd();
    const file = try cwd.openFile(path, .{ .mode = .read_only });
    const fileSize = (try cwd.statFile(path)).size;

    const chunkSize = fileSize / NUM_THREADS;
    var offsets: [NUM_THREADS + 1]usize = undefined;

    offsets[0] = 0;
    for (1..NUM_THREADS) |i| {
        const raw = chunkSize * i;
        const safeRaw = if (raw >= fileSize) fileSize - 1 else raw;

        offsets[i] = try findNextNewline(file, safeRaw);
    }
    offsets[NUM_THREADS] = fileSize;

    var threads: [NUM_THREADS]std.Thread = undefined;
    var threadStations: [NUM_THREADS]StationsTable = undefined;

    for (&threads, 0..) |*t, i| {
        const threadFile = try cwd.openFile(path, .{ .mode = .read_only });

        const startOffset = offsets[i];
        const endOffset = offsets[i + 1];

        threadStations[i] = try StationsTable.init(allocator, HASH_SIZE, NAMES_BUFFER_SIZE);

        t.* = try std.Thread.spawn(.{}, processChunk, .{ &threadStations[i], threadFile, startOffset, endOffset });
    }

    for (&threads) |*t| {
        t.join();
    }

    mergeTables(stationsTable, threadStations[0..NUM_THREADS]);
}

fn findNextNewline(file: std.fs.File, offset: usize) !usize {
    var buf: [4 * 1024]u8 = undefined;
    var start = offset;

    while (true) {
        const n = try file.pread(&buf, start);
        if (n == 0) return error.NoNewlineFound;

        if (std.mem.indexOfScalar(u8, buf[0..n], '\n')) |rel| {
            return start + rel + 1;
        }

        start += n;
    }
}

fn processChunk(stations: *StationsTable, file: std.fs.File, startOffset: usize, endOffset: usize) !void {
    var buffer: [4 * 1024 * 1024]u8 = undefined;
    var leftover: [256]u8 = undefined;
    var leftoverSize: usize = 0;

    var offset = startOffset;

    while (offset < endOffset) {
        const toRead = @min(buffer.len, endOffset - offset);
        const n = try file.pread(buffer[0..toRead], offset);
        if (n == 0) break;

        offset += n;
        var start: usize = 0;

        // If we had a leftover from the previous chunk
        if (leftoverSize > 0) {
            if (std.mem.indexOfScalar(u8, buffer[0..n], '\n')) |rel| {
                const toCopy = rel;
                if (leftoverSize + toCopy > leftover.len)
                    @panic("line too long for leftover buffer");

                std.mem.copyForwards(u8, leftover[leftoverSize .. leftoverSize + toCopy], buffer[0..toCopy]);

                const line = leftover[0 .. leftoverSize + toCopy];
                processLine(stations, line);

                leftoverSize = 0;
                start = rel + 1;
            } else {
                if (leftoverSize + n > leftover.len)
                    @panic("line too long for leftover buffer");

                std.mem.copyForwards(u8, leftover[leftoverSize .. leftoverSize + n], buffer[0..n]);
                leftoverSize += n;
                continue;
            }
        }

        while (start < n) {
            if (std.mem.indexOfScalar(u8, buffer[start..n], '\n')) |rel| {
                const end = start + rel;
                const line = buffer[start..end];
                processLine(stations, line);
                start = end + 1;
            } else {
                break;
            }
        }

        // If chunk end in the middle of a line generate a leftover
        if (start < n) {
            const remainingLength = n - start;
            if (remainingLength > leftover.len)
                @panic("line too long for leftover buffer");

            std.mem.copyForwards(u8, leftover[0..remainingLength], buffer[start..n]);
            leftoverSize = remainingLength;
        }
    }
}

inline fn processLine(stations: *StationsTable, line: []const u8) void {
    if (line.len == 0) return;

    // parse name
    const pvPos = std.mem.indexOfScalar(u8, line, ';').?;
    const name = line[0..pvPos];

    // parse temperature
    var i = pvPos + 1;
    const neg = line[i] == '-';
    i += @intFromBool(neg);

    var acc: i16 = 0;
    while (line[i] != '.') : (i += 1) {
        acc = acc * 10 + digitAt(line, i);
    }
    acc = acc * 10 + digitAt(line, i + 1);
    const sign: i16 = 1 - @as(i16, @intFromBool(neg)) * 2;
    const value: i16 = acc * sign;

    var entry = stations.getOrInsert(name);

    entry.min = @min(entry.min, value);
    entry.max = @max(entry.max, value);
    entry.sum += value;
    entry.count += 1;
}

inline fn digitAt(line: []const u8, pos: usize) i16 {
    return @intCast(line[pos] ^ 0x30);
}

fn mergeTables(final: *StationsTable, threadTables: []StationsTable) void {
    for (threadTables) |*tbl| {
        const entries = tbl.entries;

        for (entries) |e| {
            if (!e.occupied) continue;

            var dst = final.getOrInsert(e.name);

            dst.min = @min(dst.min, e.min);
            dst.max = @max(dst.max, e.max);
            dst.sum += e.sum;
            dst.count += e.count;
        }
    }
}

fn sortStations(stations: []Entry) void {
    std.mem.sort(Entry, stations, {}, struct {
        pub fn lessThan(_: void, a: Entry, b: Entry) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);
}

fn writeResult(writer: anytype, e: Entry) !void {
    const min = @as(f32, @floatFromInt(e.min)) / 10.0;
    const max = @as(f32, @floatFromInt(e.max)) / 10.0;
    const avg = (@as(f32, @floatFromInt(e.sum)) / @as(f32, @floatFromInt(e.count))) / 10.0;

    try writer.print("{s}={d:.1}/{d:.1}/{d:.1}", .{ e.name, min, avg, max });
}
