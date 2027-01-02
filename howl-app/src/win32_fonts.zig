//! Native installed-font catalogue. DirectWrite supplies local face identity
//! and coverage; the caller owns selection policy and Wattle owns rendering.
const std = @import("std");
const c = @import("win32_font_abi");

const family_limit: u32 = 2048;
const face_limit: u32 = 256;
/// Maximum UTF-8 local font path storage, including caller headroom.
pub const path_limit = 4096;

/// The four physical styles supported by the path-based presentation recipe.
pub const Style = enum(u2) { regular, italic, bold, bold_italic };
/// A local font file and its exact collection index. The caller owns the path buffer.
pub const File = struct { path: []const u8, collection_index: u32 };
/// Native catalogue admission, metadata and bounded path failures.
pub const Error = error{ FontCatalogue, FontCatalogueLimit, FontMetadata, FontPath, FontMissing };

fn succeeded(status: c.HRESULT) bool {
    return status >= 0;
}

// zig-audit: acknowledge anytype
// reason: Every DirectWrite COM interface has the same reference-retirement contract and its own typed vtable.
fn release(object: anytype) void {
    // zig-audit: acknowledge discard
    // reason: The remaining COM reference count is owned by the system catalogue.
    _ = object.*.lpVtbl.*.Release.?(object);
}

fn weight(style: Style) c.DWRITE_FONT_WEIGHT {
    return if (style == .bold or style == .bold_italic) c.DWRITE_FONT_WEIGHT_BOLD else c.DWRITE_FONT_WEIGHT_NORMAL;
}

fn slant(style: Style) c.DWRITE_FONT_STYLE {
    return if (style == .italic or style == .bold_italic) c.DWRITE_FONT_STYLE_ITALIC else c.DWRITE_FONT_STYLE_NORMAL;
}

/// Owns a snapshot reference to the system's installed fonts.
pub const Catalogue = struct {
    collection: *c.IDWriteFontCollection,
    count: u32,

    /// The shared system factory supplies the current installed collection.
    pub fn open() Error!Catalogue {
        var factory: [*c]c.IDWriteFactory = null;
        // zig-audit: acknowledge ptr_cast
        // reason: DWriteCreateFactory returns the interface named by IID_IDWriteFactory through an IUnknown out parameter.
        if (!succeeded(c.DWriteCreateFactory(c.DWRITE_FACTORY_TYPE_SHARED, &c.IID_IDWriteFactory, @ptrCast(&factory))) or factory == null)
            return error.FontCatalogue;
        defer release(factory);
        var collection: [*c]c.IDWriteFontCollection = null;
        if (!succeeded(factory.*.lpVtbl.*.GetSystemFontCollection.?(factory, &collection, 0)) or collection == null)
            return error.FontCatalogue;
        errdefer release(collection);
        const count = collection.*.lpVtbl.*.GetFontFamilyCount.?(collection);
        if (count == 0 or count > family_limit) return error.FontCatalogueLimit;
        return .{ .collection = collection, .count = count };
    }

    /// Releases the catalogue reference after all borrowed enumeration work.
    pub fn close(self: *Catalogue) void {
        release(self.collection);
        self.* = undefined;
    }

    /// Returns one owned family reference at a bounded installed index.
    pub fn family(self: Catalogue, index: u32) Error!Family {
        if (index >= self.count) return error.FontMetadata;
        var value: [*c]c.IDWriteFontFamily = null;
        if (!succeeded(self.collection.lpVtbl.*.GetFontFamily.?(self.collection, index, &value)) or value == null)
            return error.FontMetadata;
        return .{ .value = value };
    }

    /// Looks up the exact named installed family, with ordinary absence explicit.
    pub fn named(self: Catalogue, name: []const u8) Error!?Family {
        var wide: [256]u16 = undefined;
        if (name.len == 0 or name.len >= wide.len or std.mem.indexOfScalar(u8, name, 0) != null) return error.FontMetadata;
        const count = std.unicode.utf8ToUtf16Le(&wide, name) catch return error.FontMetadata;
        wide[count] = 0;
        var index: u32 = undefined;
        var exists: c.WINBOOL = 0;
        if (!succeeded(self.collection.lpVtbl.*.FindFamilyName.?(self.collection, &wide, &index, &exists))) return error.FontMetadata;
        return if (exists != 0) try self.family(index) else null;
    }

    /// Finds a physical face covering every required scalar, with colour and
    /// collection-index admission controlled by the caller.
    pub fn covering(self: Catalogue, style: Style, scalars: []const u32, color: bool, index_zero: bool, path: []u8) Error!?File {
        for (0..self.count) |index| {
            var candidate = try self.family(@intCast(index));
            defer candidate.close();
            if (try candidate.covering(style, scalars, color, index_zero, path)) |file| return file;
        }
        return null;
    }
};

/// One owned installed family reference.
pub const Family = struct {
    value: *c.IDWriteFontFamily,

    /// Retires the family reference.
    pub fn close(self: *Family) void {
        release(self.value);
        self.* = undefined;
    }

    /// Writes a stable English family name when available, otherwise the first locale.
    pub fn name(self: Family, buffer: []u8) Error![]const u8 {
        var strings: [*c]c.IDWriteLocalizedStrings = null;
        if (!succeeded(self.value.lpVtbl.*.GetFamilyNames.?(self.value, &strings)) or strings == null) return error.FontMetadata;
        defer release(strings);
        if (strings.*.lpVtbl.*.GetCount.?(strings) == 0) return error.FontMetadata;
        var index: u32 = 0;
        var exists: c.WINBOOL = 0;
        if (!succeeded(strings.*.lpVtbl.*.FindLocaleName.?(strings, std.unicode.utf8ToUtf16LeStringLiteral("en-us"), &index, &exists))) return error.FontMetadata;
        if (exists == 0) index = 0;
        var length: u32 = 0;
        if (!succeeded(strings.*.lpVtbl.*.GetStringLength.?(strings, index, &length))) return error.FontMetadata;
        var wide: [256]u16 = undefined;
        if (length == 0 or length >= wide.len) return error.FontMetadata;
        if (!succeeded(strings.*.lpVtbl.*.GetString.?(strings, index, &wide, length + 1))) return error.FontMetadata;
        if (std.unicode.calcWtf8Len(wide[0..length]) > buffer.len) return error.FontMetadata;
        const count = std.unicode.utf16LeToUtf8(buffer, wide[0..length]) catch return error.FontMetadata;
        return buffer[0..count];
    }

    /// Finds an actual monospaced, nonsimulated style whose exact file can be
    /// represented by the current path-only configured font recipe.
    pub fn exact(self: Family, style: Style, path: []u8) Error!?File {
        var candidate: [*c]c.IDWriteFont = null;
        if (!succeeded(self.value.lpVtbl.*.GetFirstMatchingFont.?(self.value, weight(style), c.DWRITE_FONT_STRETCH_NORMAL, slant(style), &candidate)) or candidate == null)
            return error.FontMetadata;
        defer release(candidate);
        const physical = try font2(candidate);
        defer release(physical);
        if (physical.lpVtbl.*.IsMonospacedFont.?(physical) == 0 or physical.lpVtbl.*.GetSimulations.?(physical) != c.DWRITE_FONT_SIMULATIONS_NONE or
            physical.lpVtbl.*.GetWeight.?(physical) != weight(style) or physical.lpVtbl.*.GetStyle.?(physical) != slant(style)) return null;
        const file = (try localFile(candidate, path)) orelse return null;
        return if (file.collection_index == 0) file else null;
    }

    /// Examines matching physical faces in native preference order. Missing
    /// glyphs or nonlocal files leave the next installed face eligible.
    pub fn covering(self: Family, style: Style, scalars: []const u32, color: bool, index_zero: bool, path: []u8) Error!?File {
        if (scalars.len == 0) return null;
        if (scalars.len > 5120) return error.FontMetadata;
        var list: [*c]c.IDWriteFontList = null;
        if (!succeeded(self.value.lpVtbl.*.GetMatchingFonts.?(self.value, weight(style), c.DWRITE_FONT_STRETCH_NORMAL, slant(style), &list)) or list == null)
            return error.FontMetadata;
        defer release(list);
        const count = list.*.lpVtbl.*.GetFontCount.?(list);
        if (count > face_limit) return error.FontCatalogueLimit;
        for (0..count) |index| {
            var candidate: [*c]c.IDWriteFont = null;
            if (!succeeded(list.*.lpVtbl.*.GetFont.?(list, @intCast(index), &candidate)) or candidate == null) return error.FontMetadata;
            defer release(candidate);
            if (candidate.*.lpVtbl.*.GetSimulations.?(candidate) != c.DWRITE_FONT_SIMULATIONS_NONE) continue;
            if (color) {
                const physical = try font2(candidate);
                defer release(physical);
                if (physical.lpVtbl.*.IsColorFont.?(physical) == 0) continue;
            }
            for (scalars) |scalar| {
                var present: c.WINBOOL = 0;
                if (!succeeded(candidate.*.lpVtbl.*.HasCharacter.?(candidate, scalar, &present))) return error.FontMetadata;
                if (present == 0) break;
            } else {
                const file = (try localFile(candidate, path)) orelse continue;
                if (!index_zero or file.collection_index == 0) return file;
            }
        }
        return null;
    }
};

fn font2(font: *c.IDWriteFont) Error!*c.IDWriteFont2 {
    var physical: [*c]c.IDWriteFont2 = null;
    // zig-audit: acknowledge ptr_cast
    // reason: QueryInterface writes the exact IDWriteFont2 pointer specified by the IID into this out parameter.
    if (!succeeded(font.lpVtbl.*.QueryInterface.?(font, &c.IID_IDWriteFont2, @ptrCast(&physical))) or physical == null) return error.FontMetadata;
    return physical;
}

fn localFile(font: *c.IDWriteFont, buffer: []u8) Error!?File {
    var face: [*c]c.IDWriteFontFace = null;
    if (!succeeded(font.lpVtbl.*.CreateFontFace.?(font, &face)) or face == null) return error.FontMetadata;
    defer release(face);
    var count: u32 = 0;
    if (!succeeded(face.*.lpVtbl.*.GetFiles.?(face, &count, null))) return error.FontMetadata;
    if (count != 1) return null;
    var file: [*c]c.IDWriteFontFile = null;
    if (!succeeded(face.*.lpVtbl.*.GetFiles.?(face, &count, &file)) or file == null) return error.FontMetadata;
    defer release(file);
    var loader: [*c]c.IDWriteFontFileLoader = null;
    if (!succeeded(file.*.lpVtbl.*.GetLoader.?(file, &loader)) or loader == null) return error.FontMetadata;
    defer release(loader);
    var local: [*c]c.IDWriteLocalFontFileLoader = null;
    // zig-audit: acknowledge ptr_cast
    // reason: QueryInterface writes the exact local-file loader interface named by this IID.
    if (!succeeded(loader.*.lpVtbl.*.QueryInterface.?(loader, &c.IID_IDWriteLocalFontFileLoader, @ptrCast(&local))) or local == null) return null;
    defer release(local);
    // zig-audit: acknowledge anyopaque
    // reason: The native file loader lends its opaque reference key until the file is released.
    var key: ?*const anyopaque = null;
    var key_size: u32 = 0;
    if (!succeeded(file.*.lpVtbl.*.GetReferenceKey.?(file, &key, &key_size)) or key == null or key_size == 0) return error.FontMetadata;
    var length: u32 = 0;
    if (!succeeded(local.*.lpVtbl.*.GetFilePathLengthFromKey.?(local, key, key_size, &length))) return error.FontPath;
    var wide: [path_limit]u16 = undefined;
    if (length == 0 or length >= wide.len) return error.FontPath;
    if (!succeeded(local.*.lpVtbl.*.GetFilePathFromKey.?(local, key, key_size, &wide, length + 1))) return error.FontPath;
    if (std.unicode.calcWtf8Len(wide[0..length]) >= @min(buffer.len, path_limit)) return error.FontPath;
    const bytes = std.unicode.utf16LeToUtf8(buffer, wide[0..length]) catch return error.FontPath;
    const path = buffer[0..bytes];
    if (bytes == 0 or bytes >= path_limit or !std.fs.path.isAbsolute(path)) return error.FontPath;
    return .{ .path = path, .collection_index = face.*.lpVtbl.*.GetIndex.?(face) };
}

test "Win32 DirectWrite installed faces have real paths, exact styles and scalar coverage" {
    var catalogue = try Catalogue.open();
    defer catalogue.close();
    var family = (try catalogue.named("Consolas")) orelse return error.FontMissing;
    defer family.close();
    var name: [128]u8 = undefined;
    try std.testing.expectEqualStrings("Consolas", try family.name(&name));
    var regular_path: [path_limit]u8 = undefined;
    const regular = (try family.exact(.regular, &regular_path)) orelse return error.FontMissing;
    var bold_path: [path_limit]u8 = undefined;
    const bold = (try family.exact(.bold, &bold_path)) orelse return error.FontMissing;
    try std.testing.expect(!std.mem.eql(u8, regular.path, bold.path));
    try std.testing.expectEqual(@as(u32, 0), regular.collection_index);
    try std.testing.expectEqual(std.Io.File.Kind.file, (try std.Io.Dir.cwd().statFile(std.testing.io, regular.path, .{})).kind);
    var fallback: [path_limit]u8 = undefined;
    try std.testing.expect(try family.covering(.regular, &.{'A'}, false, false, &fallback) != null);
    try std.testing.expect(try catalogue.covering(.regular, &.{0x10ffff}, false, false, &fallback) == null);
    std.debug.print("DirectWrite families={d}, regular={s}, bold={s}\n", .{ catalogue.count, regular.path, bold.path });
}
