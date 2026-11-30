const std = @import("std");
const storage = @import("storage");
const Item = storage.Item;
const ScopeItems = storage.ScopeItems;
const Snapshot = storage.Snapshot;
const LibraryLease = Snapshot.LibraryLease;

// Win32 asks for virtual item values independently of model commits.
// Holding a ref-counted LibraryLease keeps all row slices and strings alive
// with zero per-item copying, even after the model publishes a newer snapshot.
pub const PublishedList = struct {
    allocator: std.mem.Allocator,
    lease: LibraryLease,
    references: usize = 1,
    scope_id: []const u8,
    rows: ScopeItems,
    slot_bufs: [2][48]u8 = undefined,
    slot_lens: [2]u8 = .{ 0, 0 },
    slot_wbufs: [2][48]u16 = undefined,
    slot_wlens: [2]u8 = .{ 0, 0 },

    pub fn capture(memory: std.mem.Allocator, snapshot: *Snapshot, scope_id: []const u8, labels: [2][]const u8) !*PublishedList {
        const lease = try snapshot.retainLibrary();
        errdefer lease.release();
        const resolved_scope: []const u8 = if (scope_id.len == 0)
            ""
        else if (lease.findProfile(scope_id)) |profile|
            profile.id
        else
            return error.ProfileMissing;
        const rows = try lease.itemsFor(resolved_scope);
        const result = try memory.create(PublishedList);
        result.* = .{
            .allocator = memory,
            .lease = lease,
            .scope_id = resolved_scope,
            .rows = rows,
        };
        for (labels, 0..) |label, i| {
            const len = @min(label.len, result.slot_bufs[i].len);
            @memcpy(result.slot_bufs[i][0..len], label[0..len]);
            result.slot_lens[i] = @intCast(len);
            const wlen = std.unicode.utf8ToUtf16Le(&result.slot_wbufs[i], label[0..len]) catch 0;
            result.slot_wlens[i] = @intCast(wlen);
        }
        return result;
    }

    pub fn slotOwner(self: *const PublishedList, slot: u8) ?*const Item {
        const idx = self.rows.findSlot(slot) orelse return null;
        return self.rows.atPtr(idx);
    }

    pub fn matches(self: *const PublishedList, scope_id: []const u8, rows: ScopeItems, labels: [2][]const u8) bool {
        const equal = std.mem.eql;
        return ScopeItems.eqlShallow(self.rows, rows) and
            equal(u8, self.scope_id, scope_id) and
            equal(u8, self.slotLabel(1), labels[0]) and equal(u8, self.slotLabel(2), labels[1]);
    }

    pub fn retain(self: *PublishedList) *PublishedList {
        self.references += 1;
        return self;
    }

    pub fn release(self: *PublishedList) void {
        self.references -= 1;
        if (self.references != 0) return;
        const allocator = self.allocator;
        self.lease.release();
        allocator.destroy(self);
    }

    pub fn slotLabel(self: *const PublishedList, slot: u8) []const u8 {
        if (slot == 0 or slot > 2) return "";
        const index = slot - 1;
        return self.slot_bufs[index][0..self.slot_lens[index]];
    }

    pub fn slotLabelWide(self: *const PublishedList, slot: u8) []const u16 {
        if (slot == 0 or slot > 2) return &.{};
        const index = slot - 1;
        return self.slot_wbufs[index][0..self.slot_wlens[index]];
    }
};
