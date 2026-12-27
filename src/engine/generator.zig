//! Class names in, CSS out.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Error = Allocator.Error;
const Config = @import("config.zig").Config;
const Icons = @import("icons.zig").Icons;
const parser = @import("parser.zig");
const rules = @import("rules.zig");
const stylesheet = @import("stylesheet.zig");
const tables = @import("data/tables.zig");
const theme_types = @import("theme.zig");
const types = @import("types.zig");
const variants = @import("variants.zig");

pub const base_layer = "tc-base";
pub const utilities_layer = "tc-utilities";
/// What the variables of utilities start with.
const variable_prefix = "--tc-";

/// One class applied to one selector.
pub const Rule = struct {
    selector: []const u8,
    declarations: []const types.Declaration,
    /// The at-rules around it, outermost first.
    at_rules: []const []const u8,
    rank: Rank,
};

/// Where a rule goes among those with the same at-rules: `px-4` has to follow
/// `p-4`, and `pl-4` both, whichever was found first.
const Rank = struct {
    /// Position among the states an element can be in.
    state: usize,
    selector: i8,
    /// Within a selector; differs only for shortcuts.
    declarations: i8,

    fn lessThan(_: void, a: Rule, b: Rule) bool {
        if (a.rank.state != b.rank.state) return a.rank.state < b.rank.state;
        if (a.rank.selector != b.rank.selector) return a.rank.selector < b.rank.selector;
        return a.rank.declarations < b.rank.declarations;
    }
};

pub const Generator = struct {
    /// Owns everything generated; emptied by `reset`.
    arena: std.heap.ArenaAllocator,
    config: *const Config,
    icons: ?*Icons = null,
    /// Classes already looked at, with whether they produced anything.
    classes: std.StringHashMapUnmanaged(bool) = .empty,
    rules: std.ArrayList(Rule) = .empty,
    keyframes: std.array_hash_map.String(void) = .empty,
    /// The variables that utilities combine through.
    properties: std.array_hash_map.String(void) = .empty,

    pub fn init(gpa: Allocator, config: *const Config) Generator {
        return .{ .arena = .init(gpa), .config = config };
    }

    pub fn deinit(self: *Generator) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn reset(self: *Generator) void {
        _ = self.arena.reset(.retain_capacity);
        self.classes = .empty;
        self.rules = .empty;
        self.keyframes = .empty;
        self.properties = .empty;
    }

    /// Generate `class`. Returns whether it means anything.
    pub fn add(self: *Generator, class: []const u8) Error!bool {
        if (self.classes.get(class)) |known| return known;
        const arena = self.arena.allocator();
        const name = try arena.dupe(u8, class);
        const before = self.rules.items.len;
        if (!self.blocked(name)) {
            const parsed = try parser.parse(arena, name);
            if (self.config.shortcuts.getEntry(parsed.base)) |shortcut| {
                const trail: Trail = .{ .name = shortcut.key_ptr.*, .parent = null };
                try self.expand(try classSelector(arena, name), shortcut.value_ptr.*, parsed.variants, parsed.important, &trail);
            } else {
                try self.addUtility(parsed, null);
            }
        }
        const found = self.rules.items.len > before;
        try self.classes.put(arena, name, found);
        return found;
    }

    /// Make `.name` stand for `utilities`.
    pub fn addCompiled(self: *Generator, name: []const u8, utilities: []const []const u8) Error!void {
        // A page may already use the name, which means nothing until now.
        if (self.classes.get(name) orelse false) return;
        const arena = self.arena.allocator();
        const owned = try arena.dupe(u8, name);
        const before = self.rules.items.len;
        const copies = try arena.alloc([]const u8, utilities.len);
        for (copies, utilities) |*copy, utility| copy.* = try arena.dupe(u8, utility);
        const trail: Trail = .{ .name = owned, .parent = null };
        try self.expand(try classSelector(arena, owned), copies, &.{}, false, &trail);
        try self.classes.put(arena, owned, self.rules.items.len > before);
    }

    /// Give `selector` the styles of `class`. Returns whether it has any.
    pub fn addTo(self: *Generator, selector: []const u8, class: []const u8, important: bool) Error!bool {
        const arena = self.arena.allocator();
        const before = self.rules.items.len;
        const trail: Trail = .{ .name = "", .parent = null };
        const name = try arena.dupe(u8, class);
        try self.expand(try arena.dupe(u8, selector), try arena.dupe([]const u8, &.{name}), &.{}, important, &trail);
        return self.rules.items.len > before;
    }

    fn classSelector(arena: Allocator, name: []const u8) Error![]const u8 {
        return std.fmt.allocPrint(arena, ".{s}", .{try variants.escape(arena, name)});
    }

    /// The shortcuts being expanded, so that one naming itself ends.
    const Trail = struct {
        name: []const u8,
        parent: ?*const Trail,

        fn contains(self: *const Trail, name: []const u8) bool {
            var link: ?*const Trail = self;
            while (link) |current| : (link = current.parent) {
                if (std.mem.eql(u8, current.name, name)) return true;
            }
            return false;
        }
    };

    fn expand(
        self: *Generator,
        selector: []const u8,
        utilities: []const []const u8,
        outer: []const []const u8,
        important: bool,
        trail: *const Trail,
    ) Error!void {
        const arena = self.arena.allocator();
        for (utilities) |utility| {
            if (utility.len == 0 or self.blocked(utility)) continue;
            var parsed = try parser.parse(arena, utility);
            parsed.variants = try std.mem.concat(arena, []const u8, &.{ outer, parsed.variants });
            parsed.important = parsed.important or important;
            if (self.config.shortcuts.getEntry(parsed.base)) |nested| {
                const name = nested.key_ptr.*;
                if (trail.contains(name)) continue;
                const deeper: Trail = .{ .name = name, .parent = trail };
                try self.expand(selector, nested.value_ptr.*, parsed.variants, parsed.important, &deeper);
            } else {
                try self.addUtility(parsed, selector);
            }
        }
    }

    fn blocked(self: *const Generator, class: []const u8) bool {
        for (self.config.blocklist) |pattern| if (matchesWildcard(pattern, class)) return true;
        return false;
    }

    /// `as` is the selector to style when it is not the class itself.
    fn addUtility(self: *Generator, class: types.ParsedClass, as: ?[]const u8) Error!void {
        const arena = self.arena.allocator();
        var parsed = class;
        if (parsed.arbitrary) if (parsed.value) |value| if (std.mem.find(u8, value, "theme(") != null) {
            var unknown: std.ArrayList(stylesheet.Unknown) = .empty;
            var resolved: std.ArrayList(u8) = .empty;
            try stylesheet.resolveTheme(arena, self.config, value, &resolved, &unknown);
            if (unknown.items.len > 0) return;
            parsed.value = resolved.items;
        };
        var context: rules.Context = .{
            .arena = arena,
            .config = self.config,
            .theme = &self.config.theme,
            .class = &parsed,
            .icons = self.icons,
        };
        if (!try applyRule(&context, self.config.rules)) {
            if (rules.isWronglySigned(&parsed) or !try applyRule(&context, &rules.all)) return;
        }

        var applied: variants.Applied = .{
            .arena = arena,
            .config = self.config,
            .host = as orelse try classSelector(arena, parsed.raw),
        };
        for (parsed.variants) |variant| if (!try applied.apply(variant)) return;

        const style = &context.style;
        const declarations = style.declarations.items.items;
        if (parsed.important) for (declarations) |*declaration| {
            declaration.value = try std.fmt.allocPrint(arena, "{s} !important", .{declaration.value});
        };
        var selector = try applied.finish(style.pseudo_element orelse "", style.child_selector orelse "") orelse return;
        // `:where()` cannot hold a pseudo-element.
        if (style.defaults and std.mem.find(u8, selector, "::") == null)
            selector = try std.fmt.allocPrint(arena, ":where({s})", .{selector});

        const own_rank = style.rank orelse rank(&parsed);
        try self.rules.append(arena, .{
            .selector = selector,
            .declarations = declarations,
            .at_rules = try applied.atRules(),
            .rank = .{ .state = stateRank(parsed.variants), .selector = if (as == null) own_rank else 0, .declarations = own_rank },
        });
        for (declarations) |declaration| {
            if (std.mem.eql(u8, declaration.property, "animation")) try self.useKeyframes(declaration.value);
            // `[--tc-x:1]` is someone's own doing.
            if (std.mem.startsWith(u8, declaration.property, variable_prefix) and !std.mem.eql(u8, declaration.property, parsed.utility))
                try self.properties.put(arena, declaration.property, {});
        }
    }

    fn applyRule(context: *rules.Context, list: []const rules.Rule) Error!bool {
        for (list) |rule| {
            if (try rule(context)) return true;
            // A rule may have started before it found out.
            context.style = .{};
        }
        return false;
    }

    fn useKeyframes(self: *Generator, animation: []const u8) Error!void {
        var words = std.mem.tokenizeAny(u8, animation, " ,\t\n");
        while (words.next()) |word| {
            if (self.keyframesCss(word) != null) try self.keyframes.put(self.arena.allocator(), word, {});
        }
    }

    fn keyframesCss(self: *const Generator, name: []const u8) ?[]const u8 {
        return self.config.theme.keyframes.get(name) orelse tables.keyframes.get(name);
    }

    pub const Options = struct {
        /// Include the base styles.
        preflight: bool = true,
        /// Declare the variables utilities combine through, so that what is set
        /// on an element does not reach the ones inside it.
        properties: bool = true,
    };

    /// The complete stylesheet, owned by `gpa`.
    pub fn toCss(self: *Generator, gpa: Allocator, options: Options) Error![]u8 {
        var out: Output = .{ .gpa = gpa };
        errdefer out.text.deinit(gpa);
        try self.writeFonts(&out);

        const layered = self.config.layers.len > 0;
        if (layered) {
            try out.block();
            try out.text.appendSlice(gpa, "@layer ");
            for (self.config.layers, 0..) |layer, i| try out.text.print(gpa, "{s}{s}", .{ if (i > 0) ", " else "", layer });
            try out.text.append(gpa, ';');
        }
        if (options.preflight) for (self.config.preflights) |css| try self.writePreflight(&out, css);
        try self.writeVariables(&out);
        if (self.rules.items.len > 0 or self.keyframes.count() > 0) {
            if (layered) try out.open("@layer " ++ utilities_layer);
            try self.writeRules(&out, null);
            if (layered) try out.close();
        }
        if (options.properties) for (self.properties.keys()) |name| {
            try out.open(try std.fmt.allocPrint(self.arena.allocator(), "@property {s}", .{name}));
            try out.line();
            try out.text.appendSlice(gpa, "syntax: \"*\";");
            try out.line();
            try out.text.appendSlice(gpa, "inherits: false;");
            try out.close();
        };
        if (out.text.items.len > 0) try out.text.append(gpa, '\n');
        return out.text.toOwnedSlice(gpa);
    }

    /// The rules as they go inside a rule for `&`, each line after the first
    /// starting with `indent`. Keyframes are left out: they cannot be nested.
    pub fn toNestedCss(self: *Generator, gpa: Allocator, indent: []const u8) Error![]u8 {
        var out: Output = .{ .gpa = gpa, .indent = indent };
        errdefer out.text.deinit(gpa);
        try self.writeRules(&out, "&");
        return out.text.toOwnedSlice(gpa);
    }

    /// Emit the animation `name` as well, if there is one.
    pub fn addKeyframes(self: *Generator, name: []const u8) Error!void {
        if (self.keyframes.contains(name) or self.keyframesCss(name) == null) return;
        const arena = self.arena.allocator();
        try self.keyframes.put(arena, try arena.dupe(u8, name), {});
    }

    /// Declare the variables `other` uses as well.
    pub fn addProperties(self: *Generator, other: *const Generator) Error!void {
        const arena = self.arena.allocator();
        for (other.properties.keys()) |name| {
            if (!self.properties.contains(name)) try self.properties.put(arena, try arena.dupe(u8, name), {});
        }
    }

    fn writeFonts(self: *const Generator, out: *Output) Error!void {
        const fonts = &self.config.fonts;
        const gpa = out.gpa;
        if (fonts.google.len > 0) {
            try out.block();
            try out.text.appendSlice(gpa, "@import url('https://fonts.googleapis.com/css2?");
            for (fonts.google) |family| {
                try out.text.appendSlice(gpa, "family=");
                var words = std.mem.tokenizeAny(u8, family, &std.ascii.whitespace);
                var first = true;
                while (words.next()) |word| : (first = false) {
                    if (!first) try out.text.append(gpa, '+');
                    try out.text.appendSlice(gpa, word);
                }
                try out.text.append(gpa, '&');
            }
            try out.text.print(gpa, "display={s}');", .{fonts.display});
        }
        for (fonts.faces) |face| {
            const text = std.mem.trim(u8, face, &std.ascii.whitespace);
            if (text.len == 0) continue;
            try out.block();
            try out.text.appendSlice(gpa, text);
        }
    }

    /// The default sans stack is replaced by the theme's.
    fn writePreflight(self: *const Generator, out: *Output, css: []const u8) Error!void {
        const gpa = out.gpa;
        try out.open("@layer " ++ base_layer);
        try out.block();
        const stack = "font-family: ui-sans-serif";
        const text = std.mem.trim(u8, css, &std.ascii.whitespace);
        const sans = self.config.theme.font_family.get("sans");
        const at = std.mem.find(u8, text, stack);
        if (sans != null and at != null) {
            const end = std.mem.findScalarPos(u8, text, at.?, ';') orelse text.len;
            try out.text.appendSlice(gpa, text[0..at.?]);
            try out.text.appendSlice(gpa, "font-family: ");
            for (sans.?, 0..) |family, i| try out.text.print(gpa, "{s}{s}", .{ if (i > 0) ", " else "", family });
            try out.text.appendSlice(gpa, text[end..]);
        } else {
            try out.text.appendSlice(gpa, text);
        }
        try out.close();
    }

    fn writeVariables(self: *const Generator, out: *Output) Error!void {
        const gpa = out.gpa;
        const theme = &self.config.theme;
        if (theme.mode_tokens.len > 0) {
            try out.open(":root");
            for (theme.mode_tokens) |token| {
                try out.line();
                try out.text.print(gpa, "--color-{s}: {s};", .{ token.name, token.base });
            }
            try out.close();
            for (theme.modes.keys(), theme.modes.values()) |mode, selector| {
                const changes = for (theme.mode_tokens) |token| {
                    if (token.by_mode.contains(mode)) break true;
                } else false;
                if (!changes) continue;
                try out.open(selector);
                for (theme.mode_tokens) |token| if (token.by_mode.get(mode)) |value| {
                    try out.line();
                    try out.text.print(gpa, "--color-{s}: {s};", .{ token.name, value });
                };
                try out.close();
            }
        }
        if (!self.config.css_variables or theme.custom_colors.count() == 0) return;
        try out.open(":root");
        for (theme.custom_colors.keys(), theme.custom_colors.values()) |name, color| switch (color) {
            .single => |value| {
                try out.line();
                try out.text.print(gpa, "--{s}: {s};", .{ name, value });
            },
            .shades => |shades| for (shades.keys(), shades.values()) |shade, value| {
                try out.line();
                if (std.mem.eql(u8, shade, "DEFAULT")) {
                    try out.text.print(gpa, "--{s}: {s};", .{ name, value });
                } else {
                    try out.text.print(gpa, "--{s}-{s}: {s};", .{ name, shade, value });
                }
            },
        };
        try out.close();
    }

    const Group = struct {
        at_rules: []const []const u8,
        order: Order,
        rules: std.ArrayList(Rule) = .empty,
    };

    /// `host` is the selector these rules are nested in, if any.
    fn writeRules(self: *Generator, out: *Output, host: ?[]const u8) Error!void {
        var scratch: std.heap.ArenaAllocator = .init(out.gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();

        var groups: std.array_hash_map.String(Group) = .empty;
        for (self.rules.items) |rule| {
            const entry = try groups.getOrPut(arena, try std.mem.join(arena, "\n", rule.at_rules));
            if (!entry.found_existing) entry.value_ptr.* = .{ .at_rules = rule.at_rules, .order = .of(rule.at_rules) };
            try entry.value_ptr.rules.append(arena, rule);
        }
        const ordered = groups.values();
        std.mem.sort(Group, ordered, {}, struct {
            fn lessThan(_: void, a: Group, b: Group) bool {
                return a.order.lessThan(b.order);
            }
        }.lessThan);

        var keyframes_written = self.keyframes.count() == 0 or host != null;
        for (ordered) |group| {
            if (!keyframes_written and group.at_rules.len > 0) {
                try self.writeKeyframes(out);
                keyframes_written = true;
            }
            for (group.at_rules) |at_rule| try out.open(at_rule);
            try writeGroup(arena, out, group.rules.items, host);
            for (group.at_rules) |_| try out.close();
        }
        if (!keyframes_written) try self.writeKeyframes(out);
    }

    fn writeKeyframes(self: *const Generator, out: *Output) Error!void {
        for (self.keyframes.keys()) |name| {
            try out.block();
            try out.text.appendSlice(out.gpa, self.keyframesCss(name).?);
        }
    }

    /// Rules with the same selector are merged into one.
    fn writeGroup(arena: Allocator, out: *Output, list: []Rule, host: ?[]const u8) Error!void {
        std.mem.sort(Rule, list, {}, Rank.lessThan);
        var merged: std.array_hash_map.String(types.DeclarationList) = .empty;
        for (list) |rule| {
            const entry = try merged.getOrPut(arena, rule.selector);
            if (!entry.found_existing) entry.value_ptr.* = .{};
            for (rule.declarations) |declaration| try entry.value_ptr.set(arena, declaration.property, declaration.value);
        }
        for (merged.keys(), merged.values()) |selector, declarations| {
            const inside = host != null and std.mem.eql(u8, host.?, selector);
            if (!inside) try out.open(selector);
            for (declarations.items.items) |declaration| {
                try out.line();
                try out.text.print(out.gpa, "{s}: {s};", .{ declaration.property, declaration.value });
            }
            if (!inside) try out.close();
        }
    }
};

/// Indented CSS text.
const Output = struct {
    gpa: Allocator,
    text: std.ArrayList(u8) = .empty,
    depth: usize = 0,
    /// Put in front of every line but the first.
    indent: []const u8 = "",

    /// Begin something separated from its neighbours by a blank line.
    fn block(self: *Output) Error!void {
        if (self.text.items.len == 0) return;
        if (!std.mem.endsWith(u8, self.text.items, "{")) try self.text.append(self.gpa, '\n');
        try self.line();
    }

    fn line(self: *Output) Error!void {
        if (self.text.items.len == 0) return;
        try self.text.append(self.gpa, '\n');
        try self.text.appendSlice(self.gpa, self.indent);
        try self.text.appendNTimes(self.gpa, ' ', self.depth * 2);
    }

    fn open(self: *Output, prelude: []const u8) Error!void {
        try self.block();
        try self.text.print(self.gpa, "{s} {{", .{prelude});
        self.depth += 1;
    }

    fn close(self: *Output) Error!void {
        self.depth -= 1;
        try self.line();
        try self.text.append(self.gpa, '}');
    }
};

/// Where a group of at-rules goes: plain rules, then `min-width` from narrow to
/// wide and `max-width` from wide to narrow, so the closest one wins, then the
/// same for containers. Rules with any other condition follow, in that order
/// again, so that `md:print:p-1` beats both `md:p-1` and `print:p-1`.
const Order = struct {
    conditional: bool = false,
    kind: enum { none, min_width, max_width, container_from, container_below } = .none,
    width: f64 = 0,
    conditions: usize = 0,

    fn of(at_rules: []const []const u8) Order {
        var order: Order = .{};
        for (at_rules) |rule| {
            const query = std.mem.cutPrefix(u8, rule, "@media ") orelse if (std.mem.startsWith(u8, rule, "@container ")) rule else {
                order.conditional = true;
                order.conditions += 1;
                continue;
            };
            var excluded = false;
            var conditions = std.mem.splitSequence(u8, query, " and ");
            while (conditions.next()) |condition| {
                order.conditions += 1;
                if (std.mem.eql(u8, condition, "not all")) {
                    excluded = true;
                } else if (widthAfter(condition, "(min-width: ")) |width| {
                    const below = excluded or std.mem.startsWith(u8, condition, "not ");
                    order.narrow(if (below) .max_width else .min_width, if (below) -width else width);
                } else if (widthAfter(condition, "(max-width: ")) |width| {
                    order.narrow(.max_width, -width);
                } else if (widthAfter(condition, "(width >= ")) |width| {
                    const below = std.mem.find(u8, condition, "not (") != null;
                    order.narrow(if (below) .container_below else .container_from, if (below) -width else width);
                } else if (widthAfter(condition, "(width < ")) |width| {
                    order.narrow(.container_below, -width);
                } else order.conditional = true;
            }
        }
        return order;
    }

    /// The first width decides.
    fn narrow(self: *Order, kind: @FieldType(Order, "kind"), width: f64) void {
        if (self.kind != .none) return;
        self.kind = kind;
        self.width = width;
    }

    fn lessThan(a: Order, b: Order) bool {
        if (a.conditional != b.conditional) return b.conditional;
        if (a.kind != b.kind) return @backingInt(a.kind) < @backingInt(b.kind);
        if (a.width != b.width) return a.width < b.width;
        return a.conditions < b.conditions;
    }

    /// In pixels, with a rem of 16.
    fn widthAfter(rule: []const u8, feature: []const u8) ?f64 {
        const at = std.mem.find(u8, rule, feature) orelse return null;
        const rest = rule[at + feature.len ..];
        var end: usize = 0;
        while (end < rest.len and (std.ascii.isDigit(rest[end]) or rest[end] == '.')) end += 1;
        const number = std.fmt.parseFloat(f64, rest[0..end]) catch return null;
        const relative = std.mem.startsWith(u8, rest[end..], "rem") or std.mem.startsWith(u8, rest[end..], "em");
        return if (relative) number * 16 else number;
    }
};

/// Utilities, and whole classes where only some values are more specific than
/// what they belong to, by where they go.
const ranks: std.StaticStringMap(i8) = blk: {
    @setEvalBranchQuota(100_000);
    var entries: [foundations.len + axes.len + sides.len]struct { []const u8, i8 } = undefined;
    for (foundations ++ axes ++ sides, 0..) |name, i|
        entries[i] = .{ name, if (i < foundations.len) -1 else if (i < foundations.len + axes.len) 1 else 2 };
    break :blk .initComptime(entries);
};
/// Set several things that other utilities adjust.
const foundations = [_][]const u8{
    "container", "form", "outline-hidden", "sr-only", "not-sr-only",
};
/// Set part of what a shorthand sets.
const axes = [_][]const u8{
    "mx",               "my",                  "px",                "py",                   "inset-x",                   "inset-y",           "border-x",              "border-y",               "scroll-mx",         "scroll-my",           "scroll-px",
    "scroll-py",        "space-x",             "space-y",           "gap-x",                "gap-y",                     "overflow-x",        "overflow-y",            "leading",                "rounded-t",         "rounded-r",           "rounded-b",
    "rounded-l",        "rounded-s",           "rounded-e",         "translate-x",          "translate-y",               "scale-x",           "scale-y",               "skew-x",                 "skew-y",            "border-spacing-x",    "border-spacing-y",
    "w",                "h",                   "grow",              "shrink",               "basis",                     "flex-grow",         "flex-shrink",           "col-start",              "col-end",           "row-start",           "row-end",
    "items",            "justify",             "justify-self",      "self",                 "duration",                  "delay",             "ease",                  "animate-duration",       "animate-delay",     "animate-iteration",   "animate-running",
    "animate-paused",   "animate-normal",      "animate-reverse",   "animate-alternate",    "animate-alternate-reverse", "animate-fill-none", "animate-fill-forwards", "animate-fill-backwards", "animate-fill-both", "animate-ease-linear", "animate-ease-in",
    "animate-ease-out", "animate-ease-in-out", "overscroll-x-auto", "overscroll-x-contain", "overscroll-x-none",         "overscroll-y-auto", "overscroll-y-contain",  "overscroll-y-none",      "divide-x-reverse",  "divide-y-reverse",
};
/// Set part of what those set.
const sides = [_][]const u8{
    "scroll-ms",  "scroll-me",  "scroll-mbs", "scroll-mbe", "scroll-ps",       "scroll-pe",
    "scroll-pbs", "scroll-pbe", "inset-s",    "inset-e",    "inset-bs",        "inset-be",
    "border-bs",  "border-be",  "pbs",        "pbe",        "mbs",             "mbe",
    "mt",         "mr",         "mb",         "ml",         "ms",              "me",
    "pt",         "pr",         "pb",         "pl",         "ps",              "pe",
    "top",        "right",      "bottom",     "left",       "start",           "end",
    "border-t",   "border-r",   "border-b",   "border-l",   "border-s",        "border-e",
    "scroll-mt",  "scroll-mr",  "scroll-mb",  "scroll-ml",  "scroll-pt",       "scroll-pr",
    "scroll-pb",  "scroll-pl",  "rounded-tl", "rounded-tr", "rounded-bl",      "rounded-br",
    "rounded-ss", "rounded-se", "rounded-es", "rounded-ee", "space-x-reverse", "space-y-reverse",
};

fn rank(parsed: *const types.ParsedClass) i8 {
    if (std.mem.startsWith(u8, parsed.base, "i-")) return -1;
    if (!parsed.arbitrary) if (ranks.get(std.mem.trimStart(u8, parsed.base, "-"))) |exact| return exact;
    return ranks.get(parsed.utility) orelse 0;
}

/// States that often hold at once, the one that should win last.
const states = [_][]const u8{ "focus-within", "hover", "focus", "focus-visible", "active", "disabled" };

fn stateRank(names: []const []const u8) usize {
    var highest: usize = 0;
    for (names) |name| {
        const own = std.mem.cutPrefix(u8, name, "group-") orelse std.mem.cutPrefix(u8, name, "peer-") orelse name;
        for (states, 1..) |state, i| if (std.mem.eql(u8, state, own)) {
            highest = @max(highest, i);
        };
    }
    return highest;
}

/// `*` in `pattern` matches any run of characters.
pub fn matchesWildcard(pattern: []const u8, text: []const u8) bool {
    var p: usize = 0;
    var t: usize = 0;
    var star: ?usize = null;
    var resume_at: usize = 0;
    while (t < text.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            resume_at = t;
            p += 1;
        } else if (p < pattern.len and pattern[p] == text[t]) {
            p += 1;
            t += 1;
        } else if (star) |at| {
            p = at + 1;
            resume_at += 1;
            t = resume_at;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

const Theme = theme_types.Theme;

fn expectCss(config: *const Config, classes: []const []const u8, expected: []const u8) !void {
    var generator: Generator = .init(std.testing.allocator, config);
    defer generator.deinit();
    for (classes) |class| _ = try generator.add(class);
    const css = try generator.toCss(std.testing.allocator, .{ .preflight = false });
    defer std.testing.allocator.free(css);
    try std.testing.expectEqualStrings(expected, css);
}

test "specific utilities follow the shorthand" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const config: Config = .{ .theme = try .init(arena.allocator(), null) };
    try expectCss(&config, &.{ "pl-1", "-mt-1", "px-2", "p-4", "m-2", "nonsense" },
        \\.p-4 {
        \\  padding: 1rem;
        \\}
        \\
        \\.m-2 {
        \\  margin: 0.5rem;
        \\}
        \\
        \\.px-2 {
        \\  padding-left: 0.5rem;
        \\  padding-right: 0.5rem;
        \\}
        \\
        \\.pl-1 {
        \\  padding-left: 0.25rem;
        \\}
        \\
        \\.-mt-1 {
        \\  margin-top: -0.25rem;
        \\}
        \\
    );
}

fn expectOrder(classes: []const []const u8, selectors: []const []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const config: Config = .{ .theme = try .init(arena.allocator(), null), .dark_mode = .media };
    var generator: Generator = .init(std.testing.allocator, &config);
    defer generator.deinit();
    for (classes) |class| try std.testing.expect(try generator.add(class));
    const css = try generator.toCss(std.testing.allocator, .{ .preflight = false });
    defer std.testing.allocator.free(css);
    var last: usize = 0;
    for (selectors) |selector| {
        last = std.mem.findPos(u8, css, last, try std.mem.concat(arena.allocator(), u8, &.{ selector, " {" })) orelse {
            std.debug.print("{s} is missing or too early in:\n{s}", .{ selector, css });
            return error.WrongOrder;
        };
    }
}

test "what is more specific comes last" {
    try expectOrder(&.{ "shrink-0", "flex-1" }, &.{ ".flex-1", ".shrink-0" });
    try expectOrder(&.{ "col-start-2", "col-span-3" }, &.{ ".col-span-3", ".col-start-2" });
    try expectOrder(&.{ "w-4", "size-6" }, &.{ ".size-6", ".w-4" });
    try expectOrder(&.{ "duration-300", "transition" }, &.{ ".transition", ".duration-300" });
    try expectOrder(&.{ "space-x-reverse", "space-x-4" }, &.{ ".space-x-4 > :not([hidden]) ~ :not([hidden])", ".space-x-reverse > :not([hidden]) ~ :not([hidden])" });
    try expectOrder(&.{ "shadow-red-500", "shadow-lg" }, &.{ ".shadow-lg", ".shadow-red-500" });
    try expectOrder(&.{ "shadow-(--c)", "shadow-lg" }, &.{ ".shadow-lg", ".shadow-\\(--c\\)" });
    try expectOrder(&.{ "max-w-lg", "container" }, &.{ ".container", ".max-w-lg" });
    try expectOrder(&.{ "absolute", "p-1", "sr-only" }, &.{ ".sr-only", ".p-1" });
    try expectOrder(&.{ "absolute", "sr-only" }, &.{ ".sr-only", ".absolute" });
    try expectOrder(&.{ "disabled:p-1", "active:p-1", "hover:p-1", "p-1" }, &.{ ".p-1", ".hover\\:p-1:hover", ".active\\:p-1:active", ".disabled\\:p-1:disabled" });
    try expectOrder(&.{ "md:dark:p-1", "dark:p-1", "md:p-1" }, &.{ ".md\\:p-1", ".dark\\:p-1", ".md\\:dark\\:p-1" });
}

test "the closest breakpoint wins" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const config: Config = .{ .theme = try .init(arena.allocator(), null) };
    var generator: Generator = .init(std.testing.allocator, &config);
    defer generator.deinit();
    for ([_][]const u8{ "max-sm:p-1", "lg:p-1", "max-lg:p-1", "sm:p-1" }) |class| try std.testing.expect(try generator.add(class));
    const css = try generator.toCss(std.testing.allocator, .{ .preflight = false });
    defer std.testing.allocator.free(css);
    var last: usize = 0;
    for ([_][]const u8{ ".sm\\:p-1", ".lg\\:p-1", ".max-lg\\:p-1", ".max-sm\\:p-1" }) |selector| {
        const at = std.mem.find(u8, css, selector).?;
        try std.testing.expect(at > last);
        last = at;
    }
}

test "shortcuts nest, take variants and survive cycles" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var config: Config = .{ .theme = try .init(arena.allocator(), null) };
    try config.shortcuts.put(arena.allocator(), "btn", &.{ "px-2", "p-4", "hover:lift", "btn" });
    try config.shortcuts.put(arena.allocator(), "lift", &.{ "opacity-50", "btn" });
    try expectCss(&config, &.{ "btn", "focus:lift!" },
        \\.btn {
        \\  padding: 1rem;
        \\  padding-left: 0.5rem;
        \\  padding-right: 0.5rem;
        \\}
        \\
        \\.btn:hover {
        \\  opacity: 0.5;
        \\}
        \\
        \\.focus\:lift\!:focus {
        \\  opacity: 0.5 !important;
        \\  padding: 1rem !important;
        \\  padding-left: 0.5rem !important;
        \\  padding-right: 0.5rem !important;
        \\}
        \\
    );
}

test "variables stay on their element" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const config: Config = .{ .theme = try .init(arena.allocator(), null) };
    try expectCss(&config, &.{ "border-spacing-x-2", "border-spacing-1", "[--tc-own:1]" },
        \\.border-spacing-1 {
        \\  --tc-border-spacing-x: 0.25rem;
        \\  --tc-border-spacing-y: 0.25rem;
        \\  border-spacing: var(--tc-border-spacing-x, 0) var(--tc-border-spacing-y, 0);
        \\}
        \\
        \\.\[--tc-own\:1\] {
        \\  --tc-own: 1;
        \\}
        \\
        \\.border-spacing-x-2 {
        \\  --tc-border-spacing-x: 0.5rem;
        \\  border-spacing: var(--tc-border-spacing-x, 0) var(--tc-border-spacing-y, 0);
        \\}
        \\
        \\@property --tc-border-spacing-x {
        \\  syntax: "*";
        \\  inherits: false;
        \\}
        \\
        \\@property --tc-border-spacing-y {
        \\  syntax: "*";
        \\  inherits: false;
        \\}
        \\
    );
}

test "blocklist" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const config: Config = .{ .theme = try .init(arena.allocator(), null), .blocklist = &.{ "p-4", "bg-*-500" } };
    try expectCss(&config, &.{ "p-4", "bg-red-500", "flex" }, ".flex {\n  display: flex;\n}\n");
}

test "a rule of your own comes first" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const own = struct {
        fn stack(ctx: *rules.Context) rules.Error!bool {
            return ctx.is("stack") and try ctx.maybe("row-gap", try ctx.spacing(ctx.value() orelse return false));
        }
    };
    const config: Config = .{ .theme = try .init(arena.allocator(), null), .rules = &.{own.stack} };
    try expectCss(&config, &.{"stack-4"}, ".stack-4 {\n  row-gap: 1rem;\n}\n");
}

test "layers, modes and variables" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const json =
        \\{"modes":{"dark":".dark"},"colors":{"surface":{"light":"#fff","dark":"#000"},"brand":"#123456"}}
    ;
    const overrides = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), json, .{});
    const config: Config = .{
        .theme = try .init(arena.allocator(), overrides),
        .layers = &.{ base_layer, utilities_layer },
        .css_variables = true,
    };
    try expectCss(&config, &.{"md:bg-surface"},
        \\@layer tc-base, tc-utilities;
        \\
        \\:root {
        \\  --color-surface: #fff;
        \\}
        \\
        \\.dark {
        \\  --color-surface: #000;
        \\}
        \\
        \\:root {
        \\  --surface: #fff;
        \\  --brand: #123456;
        \\}
        \\
        \\@layer tc-utilities {
        \\  @media (min-width: 768px) {
        \\    .md\:bg-surface {
        \\      background-color: var(--color-surface, #fff);
        \\    }
        \\  }
        \\}
        \\
    );
}
