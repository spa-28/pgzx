// Modified by the spa-28/pgzx maintainers from xataio/pgzx.
const pg = @import("pgzx_pgsys");

// Wrapper for postgres lists.
//
// Postgres lists are internally implemented as a growing array of pointers. Similar
// to zigs ArrayList.
//
// All allocations are done one the current postgres memory context.
pub fn PointerListOf(comptime T: type) type {
    return struct {
        const Self = @This();
        const Iterator = IteratorOf(T);
        const ReverseIterator = ReverseIteratorOf(T);

        list: ?*pg.List,

        pub fn init() Self {
            return Self.initFrom(null);
        }

        pub fn initFrom(from: ?*pg.List) Self {
            if (from) |l| {
                if (l.type != pg.T_List) {
                    @panic("Expected a pointer list");
                }
            }
            return Self{ .list = from };
        }

        pub fn itemsOf(list: ?*pg.List) []*T {
            return Self.initFrom(list).items();
        }

        pub fn init1(v: *T) Self {
            return Self.initFrom(pg.list_make1_impl(
                pg.T_List,
                .{ .ptr_value = v },
            ));
        }

        pub fn init2(v1: *T, v2: *T) Self {
            return Self.initFrom(pg.list_make2_impl(
                pg.T_List,
                .{ .ptr_value = v1 },
                .{ .ptr_value = v2 },
            ));
        }

        pub fn init3(v1: *T, v2: *T, v3: *T) Self {
            return Self.initFrom(pg.list_make3_impl(
                pg.T_List,
                .{ .ptr_value = v1 },
                .{ .ptr_value = v2 },
                .{ .ptr_value = v3 },
            ));
        }

        pub fn init4(v1: *T, v2: *T, v3: *T, v4: *T) Self {
            return Self.initFrom(pg.list_make4_impl(
                pg.T_List,
                .{ .ptr_value = v1 },
                .{ .ptr_value = v2 },
                .{ .ptr_value = v3 },
                .{ .ptr_value = v4 },
            ));
        }

        pub fn init5(v1: *T, v2: *T, v3: *T, v4: *T, v5: *T) Self {
            return Self.initFrom(pg.list_make5_impl(
                pg.T_List,
                .{ .ptr_value = v1 },
                .{ .ptr_value = v2 },
                .{ .ptr_value = v3 },
                .{ .ptr_value = v4 },
                .{ .ptr_value = v5 },
            ));
        }

        pub fn deinit(self: Self) void {
            pg.list_free(self.list);
        }

        pub fn deinitDeep(self: Self) void {
            pg.list_free_deep(self.list);
        }

        pub fn rawList(self: Self) ?*pg.List {
            return self.list;
        }

        pub fn copy(self: Self) Self {
            return Self.initFrom(pg.list_copy(self.list));
        }

        pub fn copyDeep(self: Self) Self {
            return Self.initFrom(pg.list_copy_deep(self.list));
        }

        pub fn sort(self: Self, cmp: fn (?*T, ?*T) c_int) void {
            pg.list_sort(self.list, struct {
                fn c_cmp(a: [*c]pg.ListCell, b: [*c]pg.ListCell) c_int {
                    const ptrA: ?*T = @ptrCast(@alignCast(pg.lfirst(a)));
                    const ptrB: ?*T = @ptrCast(@alignCast(pg.lfirst(b)));
                    return cmp(ptrA, ptrB);
                }
            }.c_cmp);
        }

        pub inline fn len(self: Self) usize {
            return @intCast(pg.list_length(self.list));
        }

        pub fn items(self: Self) []*T {
            if (self.list) |l| {
                const elements: [*c]*T = @ptrCast(@alignCast(l.*.elements));
                return elements[0..self.len()];
            }
            return &.{};
        }

        pub fn at(self: Self, n: usize) ?*T {
            if (n >= self.len()) {
                @panic("Index out of bounds");
            }
            const ptr = pg.list_nth(self.list, @intCast(n));
            return @ptrCast(@alignCast(ptr));
        }

        pub fn iterator(self: Self) Iterator {
            return Iterator.init(self.list);
        }

        pub fn iteratorFrom(from: ?*pg.List) Iterator {
            return Self.initFrom(from).iterator();
        }

        pub fn append(self: *Self, value: *T) void {
            var list: ?*pg.List = self.list;
            list = pg.lappend(list, value);
            self.list = list;
        }

        pub fn concatUnique(self: *Self, other: Self) void {
            self.list = pg.list_concat_unique(self.list, other.list);
        }

        pub fn concatUniquePtr(self: *Self, other: Self) void {
            self.list = pg.list_concat_unique_ptr(self.list, other.list);
        }

        pub fn reverseIterator(self: Self) ReverseIterator {
            return ReverseIterator.init(self.list);
        }

        pub fn reverseIteratorFrom(from: ?*pg.List) ReverseIterator {
            return Self.initFrom(from).reverseIterator();
        }

        pub fn member(self: Self, value: *T) bool {
            return pg.list_member(self.list, value);
        }

        pub fn memberPtr(self: Self, value: *T) bool {
            return pg.list_member_ptr(self.list, value);
        }

        pub fn deleteNth(self: *Self, n: usize) void {
            if (n >= self.len()) {
                @panic("Index out of bounds");
            }
            self.list = pg.list_delete_nth(self.list, @intCast(n));
        }

        pub fn deleteFirst(self: *Self) void {
            self.list = pg.list_delete_first(self.list);
        }

        pub fn deleteFirstN(self: *Self, n: usize) void {
            self.list = pg.list_delete_first_n(self.list, @intCast(n));
        }

        pub fn deleteLast(self: *Self) void {
            self.list = pg.list_delete_last(self.list);
        }

        pub fn delete(self: *Self, value: *T) void {
            self.list = pg.list_delete(self.list, value);
        }

        pub fn deletePointer(self: *Self, value: *T) void {
            self.list = pg.list_delete_ptr(self.list, value);
        }

        pub fn createUnion(self: Self, other: *Self) Self {
            return Self.initFrom(pg.list_union(self.list, other.list));
        }

        pub fn createUnionPtr(self: Self, other: Self) Self {
            return Self.initFrom(pg.list_union_ptr(self.list, other.list));
        }

        pub fn createIntersection(self: Self, other: Self) Self {
            return Self.initFrom(pg.list_intersection(self.list, other.list));
        }

        pub fn createIntersectionPtr(self: Self, other: Self) Self {
            return Self.initFrom(pg.list_intersection_ptr(self.list, other.list));
        }

        pub fn createDifference(self: Self, other: Self) Self {
            return Self.initFrom(pg.list_difference(self.list, other.list));
        }

        pub fn createDifferencePtr(self: Self, other: Self) Self {
            return Self.initFrom(pg.list_difference_ptr(self.list, other.list));
        }
    };
}

/// A PostgreSQL `T_IntList` of C integers.
pub const IntList = ScalarList(c_int, pg.T_IntList, pg.lappend_int, pg.list_nth_int);

/// A PostgreSQL `T_OidList` of object identifiers.
pub const OidList = ScalarList(pg.Oid, pg.T_OidList, pg.lappend_oid, pg.list_nth_oid);

fn ScalarList(comptime T: type, comptime tag: pg.NodeTag, comptime appendFn: anytype, comptime nthFn: anytype) type {
    return struct {
        const Self = @This();

        list: ?*pg.List,

        pub fn init() Self {
            return .{ .list = null };
        }

        /// Wrap a live PostgreSQL list without copying. NIL is an empty list.
        pub fn initFrom(list: ?*pg.List) error{WrongListType}!Self {
            if (list) |l| {
                if (l.type != tag) return error.WrongListType;
            }
            return .{ .list = list };
        }

        /// Free the underlying list. Do not call this on a borrowed list.
        pub fn deinit(self: Self) void {
            pg.list_free(self.list);
        }

        pub fn rawList(self: Self) ?*pg.List {
            return self.list;
        }

        pub fn len(self: Self) usize {
            return @intCast(pg.list_length(self.list));
        }

        /// Return null when the index is out of bounds.
        pub fn at(self: Self, n: usize) ?T {
            if (n >= self.len()) return null;
            return nthFn(self.list, @intCast(n));
        }

        pub fn append(self: *Self, value: T) void {
            self.list = appendFn(self.list, value);
        }

        /// Iterate in list order. Keep the underlying list alive and unmodified.
        pub fn iterator(self: Self) Iterator {
            return .{ .list = self };
        }

        pub const Iterator = struct {
            list: Self,
            index: usize = 0,

            pub fn next(self: *Iterator) ?T {
                const value = self.list.at(self.index) orelse return null;
                self.index += 1;
                return value;
            }
        };
    };
}

pub fn listItemsOf(comptime T: type, list: ?*pg.List) []*T {
    return PointerListOf(T).initFrom(list).items();
}

pub fn IteratorOf(comptime T: type) type {
    return IteratorOfWith(T, pg.list_head, pg.lnext);
}

pub fn ReverseIteratorOf(comptime T: type) type {
    return IteratorOfWith(T, pg.list_last_cell, lprev);
}

fn lprev(list: *pg.List, cell: *pg.ListCell) ?*pg.ListCell {
    const idx = pg.list_cell_number(list, cell);
    if (idx <= 0) {
        return null;
    }
    return pg.list_nth_cell(list, idx - 1);
}

fn IteratorOfWith(comptime T: type, comptime fn_init: anytype, comptime fn_next: anytype) type {
    return struct {
        list: *pg.List,
        cell: ?*pg.ListCell,

        const Self = @This();

        pub fn init(list: ?*pg.List) Self {
            if (list) |l| {
                if (l.type != pg.T_List) {
                    @panic("Expected a pointer list");
                }
                return Self{ .list = l, .cell = fn_init(l) };
            } else {
                // Safety: The `list` element is not used when cell is null.
                return Self{ .list = undefined, .cell = null };
            }
        }

        pub fn next(self: *Self) ??*T {
            if (self.cell) |cell| {
                self.cell = fn_next(self.list, cell);
                const value: ?*T = @ptrCast(@alignCast(pg.lfirst(cell)));
                return value;
            }
            return null;
        }
    };
}

pub const TestSuite_PointerList = struct {
    const std = @import("std");

    pub fn testScalarListsCheckRawTags() !void {
        const pointers = pg.lappend(null, null);
        defer pg.list_free(pointers);
        const ints = pg.lappend_int(null, -23);
        defer pg.list_free(ints);
        const oids = pg.lappend_oid(null, std.math.maxInt(pg.Oid));
        defer pg.list_free(oids);

        try std.testing.expectEqual(@as(?c_int, -23), (try IntList.initFrom(ints)).at(0));
        try std.testing.expectEqual(@as(?pg.Oid, std.math.maxInt(pg.Oid)), (try OidList.initFrom(oids)).at(0));
        try std.testing.expectError(error.WrongListType, IntList.initFrom(oids));
        try std.testing.expectError(error.WrongListType, OidList.initFrom(ints));

        inline for (.{ IntList, OidList }) |List| {
            try std.testing.expectError(error.WrongListType, List.initFrom(pointers));
            const empty = try List.initFrom(null);
            try std.testing.expectEqual(@as(?*pg.List, null), empty.rawList());
            try std.testing.expectEqual(@as(usize, 0), empty.len());
            try std.testing.expect(empty.at(0) == null);
            var it = empty.iterator();
            try std.testing.expect(it.next() == null);
        }
    }

    pub fn testScalarListsGrowInOrder() !void {
        inline for (.{ .{ IntList, @as(c_int, -128) }, .{ OidList, @as(pg.Oid, std.math.maxInt(c_int) + 1) } }) |entry| {
            const start = entry[1];
            const T = @TypeOf(start);
            var list = entry[0].init();
            defer list.deinit();

            for (0..128) |i| list.append(start + @as(T, @intCast(i)));
            try std.testing.expectEqual(@as(usize, 128), list.len());
            try std.testing.expect(list.at(128) == null);
            try std.testing.expect(list.at(std.math.maxInt(usize)) == null);

            const imported = try entry[0].initFrom(list.rawList());
            var it = list.iterator();
            for (0..128) |i| {
                const expected = start + @as(T, @intCast(i));
                try std.testing.expectEqual(@as(?T, expected), imported.at(i));
                try std.testing.expectEqual(@as(?T, expected), it.next());
            }
            try std.testing.expect(it.next() == null);
        }
    }

    pub fn testIterator_emptyList() !void {
        var list = PointerListOf(i32).init();
        defer list.deinit();

        var it = list.iterator();
        try std.testing.expect(it.next() == null);
    }

    pub fn testAt() !void {
        var elems = &[_]i32{ 1, 2, 3 };
        var list = PointerListOf(i32).init3(
            @constCast(&elems[0]),
            @constCast(&elems[1]),
            @constCast(&elems[2]),
        );

        try std.testing.expect(list.at(0) == @constCast(&elems[0]));
        try std.testing.expect(list.at(1) == @constCast(&elems[1]));
        try std.testing.expect(list.at(2) == @constCast(&elems[2]));
    }

    pub fn testIterator_forward() !void {
        var elems = &[_]i32{ 1, 2, 3, 4, 5, 6 };
        var list = PointerListOf(i32).init5(
            @constCast(&elems[0]),
            @constCast(&elems[1]),
            @constCast(&elems[2]),
            @constCast(&elems[3]),
            @constCast(&elems[4]),
        );
        list.append(@constCast(&elems[5]));
        defer list.deinit();

        var it = list.iterator();
        var i: i32 = 1;
        while (it.next()) |elem| {
            try std.testing.expect(i <= 6);
            try std.testing.expect(elem != null);
            try std.testing.expect(elem.?.* == i);
            i += 1;
        }
    }

    pub fn testIterator_reverse() !void {
        var elems = &[_]i32{ 1, 2, 3, 4, 5, 6 };
        var list = PointerListOf(i32).init5(
            @constCast(&elems[0]),
            @constCast(&elems[1]),
            @constCast(&elems[2]),
            @constCast(&elems[3]),
            @constCast(&elems[4]),
        );
        list.append(@constCast(&elems[5]));
        defer list.deinit();

        var it = list.reverseIterator();
        var i: i32 = 6;
        while (it.next()) |elem| {
            try std.testing.expect(i > 0);
            try std.testing.expect(elem != null);
            try std.testing.expect(elem.?.* == i);
            i -= 1;
        }
    }
};
