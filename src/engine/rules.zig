//! Every built-in utility. The first rule that recognises a class wins, so
//! keywords come before the families that take a value.

const std = @import("std");
const ParsedClass = @import("types.zig").ParsedClass;
const context = @import("rules/context.zig");
const tables = @import("data/tables.zig");
const box = @import("rules/box.zig");
const colors = @import("rules/colors.zig");
const effects = @import("rules/effects.zig");
const icon = @import("rules/icon.zig");
const interactivity = @import("rules/interactivity.zig");
const layout = @import("rules/layout.zig");
const mask = @import("rules/mask.zig");
const motion = @import("rules/motion.zig");
const typography = @import("rules/typography.zig");

pub const Context = context.Context;
pub const Error = context.Error;
pub const Rule = context.Rule;

pub const all = [_]Rule{
    arbitraryProperty,
    motion.themeAnimation,
    keywords,
    icon.icon,
    box.spacing,
    box.sizing,
    box.minMaxSizing,
    layout.alignment,
    typography.fontSize,
    typography.textAlign,
    typography.keywords,
    typography.fontVariants,
    typography.font,
    typography.letterSpacing,
    typography.leading,
    typography.lineClamp,
    typography.lists,
    typography.decoration,
    typography.indent,
    typography.tabSize,
    typography.emphasis,
    typography.wordSpacing,
    effects.boxShadow,
    effects.insetShadow,
    effects.textShadow,
    mask.masks,
    effects.backgroundKeywords,
    effects.backgroundAttachmentAndClip,
    effects.opacity,
    effects.outline,
    effects.blend,
    effects.filter,
    effects.ring,
    colors.gradients,
    colors.placeholder,
    box.borderStyle,
    box.borderSide,
    box.borderWidth,
    box.borderSpacing,
    box.borderRadius,
    colors.colors,
    colors.gradientStops,
    box.space,
    box.divide,
    layout.container,
    layout.keywords,
    layout.position,
    layout.visibility,
    layout.inset,
    layout.zIndex,
    layout.aspectRatio,
    layout.overflow,
    layout.contain,
    layout.columns,
    layout.flex,
    layout.gap,
    layout.grid,
    motion.keywords,
    motion.transform,
    motion.origin,
    motion.perspective,
    motion.timing,
    motion.animation,
    interactivity.keywords,
    interactivity.arbitraryKeywords,
    interactivity.accentAndCaret,
    interactivity.scrollSpacing,
    interactivity.svg,
    interactivity.scrollbar,
    interactivity.forms,
    typography.content,
    layout.display,
};

/// The utilities that mean something with a value below zero.
const signed = std.StaticStringMap(void).initComptime(.{
    .{"m"},         .{"mx"},            .{"my"},           .{"mt"},                .{"mr"},          .{"mb"},          .{"ml"},
    .{"ms"},        .{"me"},            .{"mbs"},          .{"mbe"},               .{"inset"},       .{"inset-x"},     .{"inset-y"},
    .{"inset-s"},   .{"inset-e"},       .{"inset-bs"},     .{"inset-be"},          .{"top"},         .{"right"},       .{"bottom"},
    .{"left"},      .{"start"},         .{"end"},          .{"scroll-m"},          .{"scroll-mx"},   .{"scroll-my"},   .{"scroll-mt"},
    .{"scroll-mr"}, .{"scroll-mb"},     .{"scroll-ml"},    .{"scroll-ms"},         .{"scroll-me"},   .{"scroll-mbs"},  .{"scroll-mbe"},
    .{"space-x"},   .{"space-y"},       .{"translate"},    .{"translate-x"},       .{"translate-y"}, .{"translate-z"}, .{"rotate"},
    .{"rotate-x"},  .{"rotate-y"},      .{"rotate-z"},     .{"skew"},              .{"skew-x"},      .{"skew-y"},      .{"scale"},
    .{"scale-x"},   .{"scale-y"},       .{"scale-z"},      .{"hue-rotate"},        .{"z"},           .{"order"},       .{"backdrop-hue-rotate"},
    .{"col"},       .{"col-start"},     .{"col-end"},      .{"row"},               .{"row-start"},   .{"row-end"},     .{"outline-offset"},
    .{"tracking"},  .{"indent"},        .{"bg-linear"},    .{"bg-conic"},          .{"mask-linear"}, .{"mask-conic"},  .{"underline-offset"},
    .{"delay"},     .{"animate-delay"}, .{"word-spacing"}, .{"stroke-dashoffset"}, .{"align"},
});

/// Whether `class` has a sign its utility cannot have, or nothing for it to
/// apply to, as in `-flex`.
pub fn isWronglySigned(class: *const ParsedClass) bool {
    const name = std.mem.cutPrefix(u8, class.base, "-") orelse return false;
    if (class.value != null and signed.has(class.utility)) return false;
    // The angle in `-bg-linear-45` is part of the value of `bg`.
    for ([_][]const u8{ "bg-linear-", "bg-conic-", "mask-linear-", "mask-conic-" }) |family| {
        const angle = std.mem.cutPrefix(u8, name, family) orelse continue;
        if (angle.len > 0 and std.ascii.isDigit(angle[0])) return false;
    }
    return true;
}

/// `[property:value]`
fn arbitraryProperty(ctx: *Context) Error!bool {
    if (ctx.class.base.len == 0 or ctx.class.base[0] != '[') return false;
    return ctx.maybe(ctx.class.utility, ctx.arbitrary());
}

fn keywords(ctx: *Context) Error!bool {
    return ctx.emitStyle(tables.static_utilities.get(ctx.class.base));
}
