//! Reading, shortening and printing CSS.

const std = @import("std");

pub const ast = @import("ast.zig");
pub const parser = @import("parser.zig");
pub const printer = @import("printer.zig");
pub const tokenizer = @import("tokenizer.zig");

pub const parse = parser.parse;
pub const parseDeclarations = parser.parseDeclarations;
pub const minify = printer.minify;
pub const minifyDeclarations = printer.minifyDeclarations;
pub const format = printer.format;

test {
    std.testing.refAllDecls(@This());
}
