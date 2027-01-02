//! Independent exact keyboard wire expectations from the qualified protocol cases.
const std = @import("std");

const keypad_enhanced =
    "\x1b[?31u" ++
    "\x1b[57413;;43u" ++
    "\x1b[57413;1:3u" ++
    "\x1b[57412;;45u" ++
    "\x1b[57412;1:3u" ++
    "\x1b[57411;;42u" ++
    "\x1b[57411;1:3u" ++
    "\x1b[57410;;47u" ++
    "\x1b[57410;1:3u" ++
    "\x1b[57360;129u" ++
    "\x1b[57360;129:3u" ++
    "\x1b[57399;129;48u" ++
    "\x1b[57399;129:3u" ++
    "\x1b[57400;129;49u" ++
    "\x1b[57400;129:3u" ++
    "\x1b[57401;129;50u" ++
    "\x1b[57401;129:3u" ++
    "\x1b[57402;129;51u" ++
    "\x1b[57402;129:3u" ++
    "\x1b[57403;129;52u" ++
    "\x1b[57403;129:3u" ++
    "\x1b[57404;129;53u" ++
    "\x1b[57404;129:3u" ++
    "\x1b[57405;129;54u" ++
    "\x1b[57405;129:3u" ++
    "\x1b[57406;129;55u" ++
    "\x1b[57406;129:3u" ++
    "\x1b[57407;129;56u" ++
    "\x1b[57407;129:3u" ++
    "\x1b[57408;129;57u" ++
    "\x1b[57408;129:3u" ++
    "\x1b[57409;129;46u" ++
    "\x1b[57409;129:3u" ++
    "\x1b[57400;129;49u" ++
    "\x1b[57400;129:2;49u" ++
    "\x1b[57400;129:3u" ++
    "\x1b[57443;131u" ++
    "\x1b[57443;129:3u" ++
    "\x1b[0;;65u" ++
    "\x1b[57360u" ++
    "\x1b[57360;1:3u" ++
    "\x1b[57443;3u" ++
    "\x1b[97;3;97u" ++
    "\x1b[97;3:3u" ++
    "\x1b[57443;1:3u" ++
    "\x1b[57443;3u" ++
    "\x1b[57441;4u" ++
    "\x1b[97:65;4;65u" ++
    "\x1b[97:65;4:3u" ++
    "\x1b[57441;3:3u" ++
    "\x1b[57443;1:3u" ++
    "\x1b[57443;3u" ++
    "\x1b[57410;3;47u" ++
    "\x1b[57410;3:3u" ++
    "\x1b[57443;1:3u" ++
    "\x1b[57443;3u" ++
    "\x1b[1092::97;3;1092u" ++
    "\x1b[1092::97;3:3u" ++
    "\x1b[57443;1:3u" ++
    "\x1b[57443;3u" ++
    "\x1b[57441;4u" ++
    "\x1b[1092:1060:97;4;1060u" ++
    "\x1b[1092:1060:97;4:3u" ++
    "\x1b[57441;3:3u" ++
    "\x1b[57443;1:3u";
const layout_enhanced =
    "\x1b[?31u" ++
    "\x1b[57442;5u" ++
    "\x1b[97;5u" ++
    "\x1b[97;5:3u" ++
    "\x1b[57442;1:3u" ++
    "\x1b[57441;2u" ++
    "\x1b[57447;2u" ++
    "\x1b[57441;2:3u" ++
    "\x1b[1;2A" ++
    "\x1b[1;2:3A" ++
    "\x1b[57447;1:3u" ++
    "\x1b[57419u" ++
    "\x1b[57419;1:3u" ++
    "\x1b[57414u" ++
    "\x1b[57414;1:3u" ++
    "\x1b[15~" ++
    "\x1b[15;1:2~" ++
    "\x1b[15;1:3~" ++
    "\x1b[57442;5u" ++
    "\x1b[57448;5u" ++
    "\x1b[57442;5:3u" ++
    "\x1b[97;5u" ++
    "\x1b[97;5:3u" ++
    "\x1b[57448;1:3u" ++
    "\x1b[98;;98u" ++
    "\x1b[98;1:2;98u" ++
    "\x1b[98;1:3u" ++
    "\x1b[57441;2u" ++
    "\x1b[97:65;2;65u" ++
    "\x1b[97:65;2:3u" ++
    "\x1b[57441;1:3u" ++
    "\x1b[57413;;43u" ++
    "\x1b[57413;1:3u" ++
    "\x1b[0;;129417u" ++
    "\x1b[0;;233u" ++
    "\x1b[0;;39:39u" ++
    "\x1b[97;;97u" ++
    "\x1b[97;1:3u" ++
    "\x1b[101;;101u" ++
    "\x1b[101;1:3u" ++
    "\x1b[57442;5u" ++
    "\x1b[57449;7u" ++
    "\x1b[0;;233u" ++
    "\x1b[57442;3:3u" ++
    "\x1b[57449;1:3u" ++
    "\x1b[1092::97;;1092u" ++
    "\x1b[1092::97;1:3u" ++
    "\x1b[57441;2u" ++
    "\x1b[1092:1060:97;2;1060u" ++
    "\x1b[1092:1060:97;2:3u" ++
    "\x1b[57441;1:3u" ++
    "\x1b[57442;5u" ++
    "\x1b[1092::97;5u" ++
    "\x1b[1092::97;5:3u" ++
    "\x1b[57442;1:3u";
const keypad_legacy = std.unicode.utf8ToUtf16LeStringLiteral("\x1b[?0u+-*/0123456789.11A\x1ba\x1bA\x1b/\x1bф\x1bФ");
const keypad_application = std.unicode.utf8ToUtf16LeStringLiteral("\x1b[?66;1$y\x1b[?0u\x1bOk\x1bOm\x1bOj\x1bOo\x1bOp\x1bOq\x1bOr\x1bOs\x1bOt\x1bOu\x1bOv\x1bOw\x1bOx\x1bOy\x1bOn\x1bOq\x1bOqA\x1ba\x1bA\x1bOo\x1bф\x1bФ");
const keypad_basic = blk: {
    @setEvalBranchQuota(4096);
    break :blk std.unicode.utf8ToUtf16LeStringLiteral("\x1b[?3u+-*/0123456789.11A\x1b[97;3u\x1b[97;3:3u\x1b[97;4u\x1b[97;4:3u\x1b[57410;3u\x1b[57410;3:3u\x1b[1092;3u\x1b[1092;3:3u\x1b[1092;4u\x1b[1092;4:3u");
};
const layout_legacy = std.unicode.utf8ToUtf16LeStringLiteral("\x1b[?0ubbA+🦉é''aeéфФ\x01");

/// Expected console payload for each keypad/Alt mode.
pub fn keypad(mode: @import("witness.zig").Mode) ![]const u8 {
    return switch (mode) {
        .enhanced => keypad_enhanced,
        .legacy => std.mem.sliceAsBytes(keypad_legacy[0..keypad_legacy.len]),
        .application => std.mem.sliceAsBytes(keypad_application[0..keypad_application.len]),
        .basic => std.mem.sliceAsBytes(keypad_basic[0..keypad_basic.len]),
        else => error.QualificationArguments,
    };
}

/// Expected console payload for the sided keys, dead keys, Unicode and layouts.
pub fn layout(enhanced: bool) []const u8 {
    return if (enhanced) layout_enhanced else std.mem.sliceAsBytes(layout_legacy[0..layout_legacy.len]);
}
