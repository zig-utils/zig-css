//! Types shared by the parser, the rules and the generator.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Declaration = struct {
    property: []const u8,
    value: []const u8,
};

/// A class name split into its parts.
pub const ParsedClass = struct {
    /// The class exactly as it was written.
    raw: []const u8,
    /// The class without variants and the important marker.
    base: []const u8 = "",
    variants: []const []const u8 = &.{},
    utility: []const u8,
    value: ?[]const u8 = null,
    important: bool = false,
    /// The value was written in brackets, as in `w-[10px]`.
    arbitrary: bool = false,
    /// The value in brackets was followed by a modifier, as in `bg-[#fff]/50`.
    modified: bool = false,
    /// The modifier after the value was in brackets, as in `bg-[#fff]/[0.5]`.
    modifier_arbitrary: bool = false,
    /// The hint in front of an arbitrary value, as in `text-[color:var(--x)]`.
    type_hint: ?[]const u8 = null,
};

/// Declarations in the order they were first set; setting a property again
/// replaces its value in place.
pub const DeclarationList = struct {
    items: std.ArrayList(Declaration) = .empty,

    pub fn set(self: *DeclarationList, allocator: Allocator, property: []const u8, value: []const u8) Allocator.Error!void {
        for (self.items.items) |*existing| {
            if (std.mem.eql(u8, existing.property, property)) {
                existing.value = value;
                return;
            }
        }
        try self.items.append(allocator, .{ .property = property, .value = value });
    }
};

/// What a utility means, before variants are applied.
pub const Style = struct {
    declarations: DeclarationList = .{},
    /// Appended after the selector, as in `space-x-4`.
    child_selector: ?[]const u8 = null,
    /// Appended directly to the selector, as in `placeholder-gray-400`.
    pseudo_element: ?[]const u8 = null,
    /// Where it goes among other utilities, when its name does not tell.
    rank: ?i8 = null,
    /// Emit with no specificity, so any other utility overrides it.
    defaults: bool = false,
};
