const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const assert = @import("../quirks.zig").inlineAssert;
const fontconfig = @import("fontconfig");
const freetype = @import("freetype");
const macos = @import("macos");
const opentype = @import("opentype.zig");
const options = @import("main.zig").options;
const Collection = @import("main.zig").Collection;
const DeferredFace = @import("main.zig").DeferredFace;
const Face = @import("main.zig").Face;
const Library = @import("main.zig").Library;
const Presentation = @import("main.zig").Presentation;
const Variation = @import("main.zig").face.Variation;
const global = @import("../global.zig");
const dwrite_fallback = @import("dwrite_fallback.zig");

const log = std.log.scoped(.discovery);

/// Discover implementation for the compile options.
pub const Discover = switch (options.backend) {
    .freetype => void, // no discovery
    .freetype_windows => Windows,
    .fontconfig_freetype => Fontconfig,
    .web_canvas => void, // no discovery
    .coretext,
    .coretext_freetype,
    .coretext_harfbuzz,
    .coretext_noshape,
    => CoreText,
};

/// Descriptor is used to search for fonts. The only required field
/// is "family". The rest are ignored unless they're set to a non-zero
/// value.
pub const Descriptor = struct {
    /// Font family to search for. This can be a fully qualified font
    /// name such as "Fira Code", "monospace", "serif", etc. Memory is
    /// owned by the caller and should be freed when this descriptor
    /// is no longer in use. The discovery structs will never store the
    /// descriptor.
    ///
    /// On systems that use fontconfig (Linux), this can be a full
    /// fontconfig pattern, such as "Fira Code-14:bold".
    family: ?[:0]const u8 = null,

    /// Specific font style to search for. This will filter the style
    /// string the font advertises. The "bold/italic" booleans later in this
    /// struct filter by the style trait the font has, not the string, so
    /// these can be used in conjunction or not.
    style: ?[:0]const u8 = null,

    /// A codepoint that this font must be able to render.
    codepoint: u32 = 0,

    /// Font size in points that the font should support. For conversion
    /// to pixels, we will use 72 DPI for Mac and 96 DPI for everything else.
    /// (If pixel conversion is necessary, i.e. emoji fonts)
    size: f32 = 0,

    /// True if we want to search specifically for a font that supports
    /// specific styles.
    bold: bool = false,
    italic: bool = false,
    monospace: bool = false,

    /// Variation axes to apply to the font. This also impacts searching
    /// for fonts since fonts with the ability to set these variations
    /// will be preferred, but not guaranteed.
    variations: []const Variation = &.{},

    /// Hash the descriptor with the given hasher.
    pub fn hash(self: Descriptor, hasher: anytype) void {
        const autoHash = std.hash.autoHash;
        const autoHashStrat = std.hash.autoHashStrat;
        autoHashStrat(hasher, self.family, .Deep);
        autoHashStrat(hasher, self.style, .Deep);
        autoHash(hasher, self.codepoint);
        autoHash(hasher, @as(u32, @bitCast(self.size)));
        autoHash(hasher, self.bold);
        autoHash(hasher, self.italic);
        autoHash(hasher, self.monospace);
        autoHash(hasher, self.variations.len);
        for (self.variations) |variation| {
            autoHash(hasher, variation.id);

            // This is not correct, but we don't currently depend on the
            // hash value being different based on decimal values of variations.
            autoHash(hasher, @as(i64, @intFromFloat(variation.value)));
        }
    }

    /// Returns a hash code that can be used to uniquely identify this
    /// action.
    pub fn hashcode(self: Descriptor) u64 {
        var hasher = std.hash.Wyhash.init(0);
        self.hash(&hasher);
        return hasher.final();
    }

    /// Deep copy of the struct. The given allocator is expected to
    /// be an arena allocator of some sort since the descriptor
    /// itself doesn't support fine-grained deallocation of fields.
    pub fn clone(self: *const Descriptor, alloc: Allocator) !Descriptor {
        // We can't do any errdefer cleanup in here. As documented we
        // expect the allocator to be an arena so any errors should be
        // cleaned up somewhere else.

        var copy = self.*;
        copy.family = if (self.family) |src| try alloc.dupeSentinel(u8, src, 0) else null;
        copy.style = if (self.style) |src| try alloc.dupeSentinel(u8, src, 0) else null;
        copy.variations = try alloc.dupe(Variation, self.variations);
        return copy;
    }

    /// Convert to Fontconfig pattern to use for lookup. The pattern does
    /// not have defaults filled/substituted (Fontconfig thing) so callers
    /// must still do this.
    pub fn toFcPattern(self: Descriptor) *fontconfig.Pattern {
        const pat = fontconfig.Pattern.create();
        if (self.family) |family| {
            assert(pat.add(.family, .{ .string = family }, false));
        }
        if (self.style) |style| {
            assert(pat.add(.style, .{ .string = style }, false));
        }
        if (self.codepoint > 0) {
            const cs = fontconfig.CharSet.create();
            defer cs.destroy();
            assert(cs.addChar(self.codepoint));
            assert(pat.add(.charset, .{ .char_set = cs }, false));
        }
        if (self.size > 0) assert(pat.add(
            .size,
            .{ .integer = @intFromFloat(@round(self.size)) },
            false,
        ));
        if (self.bold) assert(pat.add(
            .weight,
            .{ .integer = @backingInt(fontconfig.Weight.bold) },
            false,
        ));
        if (self.italic) assert(pat.add(
            .slant,
            .{ .integer = @backingInt(fontconfig.Slant.italic) },
            false,
        ));

        // For fontconfig, we always add monospace in the pattern. Since
        // fontconfig sorts by closeness to the pattern, this doesn't fully
        // exclude non-monospace but helps prefer it.
        assert(pat.add(
            .spacing,
            .{ .integer = @backingInt(fontconfig.Spacing.mono) },
            false,
        ));

        return pat;
    }

    /// Convert to Core Text font descriptor to use for lookup or
    /// conversion to a specific font.
    pub fn toCoreTextDescriptor(self: Descriptor) !*macos.text.FontDescriptor {
        const attrs = try macos.foundation.MutableDictionary.create(0);
        defer attrs.release();

        // Family
        if (self.family) |family_bytes| {
            const family = try macos.foundation.String.createWithBytes(family_bytes, .utf8, false);
            defer family.release();
            attrs.setValue(
                macos.text.FontAttribute.family_name.key(),
                family,
            );
        }

        // Style
        if (self.style) |style_bytes| {
            const style = try macos.foundation.String.createWithBytes(style_bytes, .utf8, false);
            defer style.release();
            attrs.setValue(
                macos.text.FontAttribute.style_name.key(),
                style,
            );
        }

        // Codepoint support
        if (self.codepoint > 0) {
            const cs = try macos.foundation.CharacterSet.createWithCharactersInRange(.{
                .location = self.codepoint,
                .length = 1,
            });
            defer cs.release();
            attrs.setValue(
                macos.text.FontAttribute.character_set.key(),
                cs,
            );
        }

        // Set our size attribute if set
        if (self.size > 0) {
            const size32: i32 = @intFromFloat(@round(self.size));
            const size = try macos.foundation.Number.create(
                .sint32,
                &size32,
            );
            defer size.release();
            attrs.setValue(
                macos.text.FontAttribute.size.key(),
                size,
            );
        }

        // Build our traits. If we set any, then we store it in the attributes
        // otherwise we do nothing. We determine this by setting up the packed
        // struct, converting to an int, and checking if it is non-zero.
        const traits: macos.text.FontSymbolicTraits = .{
            .bold = self.bold,
            .italic = self.italic,
            .monospace = self.monospace,
        };
        const traits_cval: u32 = @bitCast(traits);
        if (traits_cval > 0) {
            // Setting traits is a pain. We have to create a nested dictionary
            // of the symbolic traits value, and set that in our attributes.
            const traits_num = try macos.foundation.Number.create(
                .sint32,
                @as(*const i32, @ptrCast(&traits_cval)),
            );
            defer traits_num.release();

            const traits_dict = try macos.foundation.MutableDictionary.create(0);
            defer traits_dict.release();
            traits_dict.setValue(
                macos.text.FontTraitKey.symbolic.key(),
                traits_num,
            );

            attrs.setValue(
                macos.text.FontAttribute.traits.key(),
                traits_dict,
            );
        }

        return try macos.text.FontDescriptor.createWithAttributes(@ptrCast(attrs));
    }
};

pub const Fontconfig = struct {
    fc_config: *fontconfig.Config,

    pub fn init(lib: Library) fontconfig.Error!Fontconfig {
        _ = lib;
        // Use the default configuration rather than loading one of our
        // own. Loading a configuration means parsing every config file
        // and reading every font cache (or, without caches, scanning every
        // font), and the default one is loaded anyway when anything else
        // in the process, such as GTK's text rendering through Pango,
        // uses fontconfig.
        return .{ .fc_config = try fontconfig.referenceCurrentConfig() };
    }

    pub fn deinit(self: *Fontconfig) void {
        self.fc_config.destroy();
    }

    /// Discover fonts from a descriptor. This returns an iterator that can
    /// be used to build up the deferred fonts.
    pub fn discover(
        self: *const Fontconfig,
        alloc: Allocator,
        desc: Descriptor,
    ) !DiscoverIterator {
        _ = alloc;

        // Build our pattern that we'll search for
        const pat = desc.toFcPattern();
        errdefer pat.destroy();
        assert(self.fc_config.substituteWithPat(pat, .pattern));
        pat.defaultSubstitute();

        // Search
        const res = self.fc_config.fontSort(pat, false, null);
        if (res.result != .match) return error.FontConfigFailed;
        errdefer res.fs.destroy();

        return .{
            .config = self.fc_config,
            .pattern = pat,
            .set = res.fs,
            .fonts = res.fs.fonts(),
            .variations = desc.variations,
            .i = 0,
        };
    }

    pub fn discoverFallback(
        self: *const Fontconfig,
        alloc: Allocator,
        collection: *Collection,
        desc: Descriptor,
    ) !DiscoverIterator {
        _ = collection;
        return try self.discover(alloc, desc);
    }

    pub const DiscoverIterator = struct {
        config: *fontconfig.Config,
        pattern: *fontconfig.Pattern,
        set: *fontconfig.FontSet,
        fonts: []*fontconfig.Pattern,
        variations: []const Variation,
        i: usize,

        pub fn deinit(self: *DiscoverIterator) void {
            self.set.destroy();
            self.pattern.destroy();
            self.* = undefined;
        }

        /// True if the pattern names something `DeferredFace` can load:
        /// a file and an index within it.
        fn loadable(pat: *fontconfig.Pattern) bool {
            const file = pat.get(.file, 0) catch return false;
            if (file != .string) return false;
            const index = pat.get(.index, 0) catch return false;
            return index == .integer;
        }

        pub fn next(self: *DiscoverIterator) fontconfig.Error!?DeferredFace {
            const font_pattern = while (self.i < self.fonts.len) {
                // Get the copied pattern from our fontset that has the
                // attributes configured for rendering.
                const font_pattern = try self.config.fontRenderPrepare(
                    self.pattern,
                    self.fonts[self.i],
                );

                // Increment whether we return this font or skip it.
                self.i += 1;

                // A font we cannot open is no use to us however well it
                // matches. Fontconfig has been seen to return entries
                // from a user's cache that carry a charset and a lang
                // but no file, family or index; accepting one wins the
                // codepoint for a face that can never load, so skip it
                // and let the next candidate have it.
                if (loadable(font_pattern)) break font_pattern;

                log.warn(
                    "skipping fontconfig match with no file or index",
                    .{},
                );
                font_pattern.destroy();
            } else return null;
            errdefer font_pattern.destroy();

            return DeferredFace{
                .fc = .{
                    .pattern = font_pattern,
                    .charset = (try font_pattern.get(.charset, 0)).char_set,
                    // NOTE: In vast majority of situations this contains a
                    // `*const LangSet`, but Fontconfig falls back to a simple string
                    // ("en") if the pattern fails to match any language. Bad bad bad
                    // bad API design. But we must handle it gracefully here.
                    .langset = try font_pattern.get(.lang, 0),
                    .variations = self.variations,
                },
            };
        }
    };
};

pub const CoreText = struct {
    /// Never fails, but returns an error union to match the other
    /// discovery backends, whose init can.
    pub fn init(lib: Library) error{}!CoreText {
        _ = lib;
        // Required for the "interface" but does nothing for CoreText.
        return .{};
    }

    pub fn deinit(self: *CoreText) void {
        _ = self;
    }

    /// Warm up the system font registry.
    ///
    /// The first CoreText query in a process initializes the system font
    /// database, which takes multiple milliseconds, while subsequent
    /// queries are microseconds.
    pub fn warmup() void {
        const name = macos.foundation.String.createWithBytes(
            "AppleColorEmoji",
            .utf8,
            false,
        ) catch return;
        defer name.release();
        const ct_font = macos.text.Font.createWithName(name, 12) catch return;
        ct_font.release();
    }

    /// Discover fonts from a descriptor. This returns an iterator that can
    /// be used to build up the deferred fonts.
    pub fn discover(self: *const CoreText, alloc: Allocator, desc: Descriptor) !DiscoverIterator {
        _ = self;

        // Build our pattern that we'll search for
        const ct_desc = try desc.toCoreTextDescriptor();
        defer ct_desc.release();

        // Our descriptors have to be in an array
        var ct_desc_arr = [_]*const macos.text.FontDescriptor{ct_desc};
        const desc_arr = try macos.foundation.Array.create(macos.text.FontDescriptor, &ct_desc_arr);
        defer desc_arr.release();

        // Build our collection
        const set = try macos.text.FontCollection.createWithFontDescriptors(desc_arr);
        defer set.release();
        const list = set.createMatchingFontDescriptors();
        defer list.release();

        // Sort our descriptors
        const zig_list = try copyMatchingDescriptors(alloc, list);
        errdefer alloc.free(zig_list);
        sortMatchingDescriptors(&desc, zig_list);

        return DiscoverIterator{
            .alloc = alloc,
            .list = zig_list,
            .variations = desc.variations,
            .i = 0,
        };
    }

    /// Discover a font by its exact name (family, full, or PostScript
    /// name). This is significantly faster than `discover` because it
    /// avoids the system-wide font matching that CTFontCollection does
    /// (which takes multiple milliseconds). This should be preferred
    /// when the desired font is known exactly, e.g. system fonts such
    /// as Apple Color Emoji.
    ///
    /// Returns null if no font with this exact family name exists;
    /// CoreText fallback fonts are never returned.
    pub fn discoverExactFamily(
        self: *const CoreText,
        family: []const u8,
    ) !?DeferredFace {
        _ = self;

        const family_str = try macos.foundation.String.createWithBytes(
            family,
            .utf8,
            false,
        );
        defer family_str.release();

        // Create our font. We need a size to initialize it so we use size
        // 12 but we will alter the size later (same as DiscoverIterator).
        const ct_font = try macos.text.Font.createWithName(family_str, 12);

        // CTFontCreateWithName never returns null: if the requested font
        // isn't installed it returns a substitute font. Verify we got
        // the family we asked for, otherwise report not found.
        const found: bool = found: {
            const actual = ct_font.copyFamilyName();
            defer actual.release();
            var buf: [256]u8 = undefined;
            const actual_slice = actual.cstring(&buf, .utf8) orelse
                break :found false;
            break :found std.mem.eql(u8, actual_slice, family);
        };
        if (!found) {
            ct_font.release();
            return null;
        }

        return .{ .ct = .{
            .font = ct_font,
            .variations = &.{},
        } };
    }

    pub fn discoverFallback(
        self: *const CoreText,
        alloc: Allocator,
        collection: *Collection,
        desc: Descriptor,
    ) !DiscoverIterator {
        // If we have a codepoint within the CJK unified ideographs block
        // then we fallback to macOS to find a font that supports it because
        // there isn't a better way manually with CoreText that I can find that
        // properly takes into account system locale.
        //
        // References:
        // - http://unicode.org/charts/PDF/U4E00.pdf
        // - https://chromium.googlesource.com/chromium/src/+/main/third_party/blink/renderer/platform/fonts/LocaleInFonts.md#unified-han-ideographs
        if (desc.codepoint >= 0x4E00 and
            desc.codepoint <= 0x9FFF)
        han: {
            const han = try self.discoverCodepoint(
                collection,
                desc,
            ) orelse break :han;

            // This is silly but our discover iterator needs a slice so
            // we allocate here. This isn't a performance bottleneck but
            // this is something we can optimize very easily...
            const list = try alloc.alloc(*macos.text.FontDescriptor, 1);
            errdefer alloc.free(list);
            list[0] = han;

            return DiscoverIterator{
                .alloc = alloc,
                .list = list,
                .variations = desc.variations,
                .i = 0,
            };
        }

        const it = try self.discover(alloc, desc);

        // If our normal discovery doesn't find anything and we have a specific
        // codepoint, then fallback to using CTFontCreateForString to find a
        // matching font CoreText wants to use. See:
        // https://github.com/ghostty-org/ghostty/issues/2499
        if (it.list.len == 0 and desc.codepoint > 0) codepoint: {
            const ct_desc = try self.discoverCodepoint(
                collection,
                desc,
            ) orelse break :codepoint;

            const list = try alloc.alloc(*macos.text.FontDescriptor, 1);
            errdefer alloc.free(list);
            list[0] = ct_desc;

            return DiscoverIterator{
                .alloc = alloc,
                .list = list,
                .variations = desc.variations,
                .i = 0,
            };
        }

        return it;
    }

    /// Discover a font for a specific codepoint using the CoreText
    /// CTFontCreateForString API.
    fn discoverCodepoint(
        self: *const CoreText,
        collection: *Collection,
        desc: Descriptor,
    ) !?*macos.text.FontDescriptor {
        _ = self;

        if (comptime options.backend.hasFreetype()) {
            // If we have freetype, we can't use CoreText to find a font
            // that supports a specific codepoint because we need to
            // have a CoreText font to be able to do so.
            return null;
        }

        assert(desc.codepoint > 0);

        // Get our original font. This is dependent on the requested style
        // from the descriptor.
        const original = original: {
            // In all the styles below, we try to match it but if we don't
            // we always fall back to some other option. The order matters
            // here.

            if (desc.bold and desc.italic) {
                const entries = collection.faces.get(.bold_italic);
                if (entries.count() > 0) {
                    break :original try collection.getFace(.{ .style = .bold_italic });
                }
            }

            if (desc.bold) {
                const entries = collection.faces.get(.bold);
                if (entries.count() > 0) {
                    break :original try collection.getFace(.{ .style = .bold });
                }
            }

            if (desc.italic) {
                const entries = collection.faces.get(.italic);
                if (entries.count() > 0) {
                    break :original try collection.getFace(.{ .style = .italic });
                }
            }

            break :original try collection.getFace(.{ .style = .regular });
        };

        // We need it in utf8 format
        var buf: [4]u8 = undefined;
        const len = try std.unicode.utf8Encode(
            @intCast(desc.codepoint),
            &buf,
        );

        // We need a CFString
        const str = try macos.foundation.String.createWithBytes(
            buf[0..len],
            .utf8,
            false,
        );
        defer str.release();

        // Get our range length for CTFontCreateForString. It looks like
        // the range uses UTF-16 codepoints and not UTF-32 codepoints.
        const range_len: usize = range_len: {
            var unichars: [2]u16 = undefined;
            const pair = macos.foundation.stringGetSurrogatePairForLongCharacter(
                desc.codepoint,
                &unichars,
            );
            break :range_len if (pair) 2 else 1;
        };

        // Get our font
        const font = original.font.createForString(
            str,
            macos.foundation.Range.init(0, range_len),
        ) orelse return null;
        defer font.release();

        // Do not allow the last resort font to go through. This is the
        // last font used by CoreText if it can't find anything else and
        // only contains replacement characters.
        last_resort: {
            const name_str = font.copyPostScriptName();
            defer name_str.release();

            // If the name doesn't fit in our buffer, then it can't
            // be the last resort font so we break out.
            var name_buf: [64]u8 = undefined;
            const name: []const u8 = name_str.cstring(&name_buf, .utf8) orelse
                break :last_resort;

            // If the name is "LastResort" then we don't want to use it.
            if (std.mem.eql(u8, "LastResort", name)) return null;
        }

        // Get the descriptor
        return font.copyDescriptor();
    }

    fn copyMatchingDescriptors(
        alloc: Allocator,
        list: *macos.foundation.Array,
    ) ![]*macos.text.FontDescriptor {
        var result = try alloc.alloc(*macos.text.FontDescriptor, list.getCount());
        errdefer alloc.free(result);
        for (0..result.len) |i| {
            result[i] = list.getValueAtIndex(macos.text.FontDescriptor, i);

            // We need to retain because once the list is freed it will
            // release all its members.
            result[i].retain();
        }
        return result;
    }

    fn sortMatchingDescriptors(
        desc: *const Descriptor,
        list: []*macos.text.FontDescriptor,
    ) void {
        std.mem.sortUnstable(*macos.text.FontDescriptor, list, desc, struct {
            fn lessThan(
                desc_inner: *const Descriptor,
                lhs: *macos.text.FontDescriptor,
                rhs: *macos.text.FontDescriptor,
            ) bool {
                const lhs_score: Score = .score(desc_inner, lhs);
                const rhs_score: Score = .score(desc_inner, rhs);
                // Higher score is "less" (earlier)
                return lhs_score.int() > rhs_score.int();
            }
        }.lessThan);
    }

    /// We represent our sorting score as a packed struct so that we
    /// can compare scores numerically but build scores symbolically.
    ///
    /// Note that packed structs store their fields from least to most
    /// significant, so the fields here are defined in increasing order
    /// of precedence.
    const Score = packed struct {
        const Backing = @typeInfo(@This()).@"struct".backing_integer.?;

        /// Number of glyphs in the font, if two fonts have identical
        /// scores otherwise then we prefer the one with more glyphs.
        ///
        /// (Number of glyphs clamped at u16 intmax)
        glyph_count: u16 = 0,
        /// A fuzzy match on the style string, less important than
        /// an exact match, and less important than trait matches.
        fuzzy_style: u8 = 0,
        /// Whether the bold-ness of the font matches the descriptor.
        /// This is less important than italic because a font that's italic
        /// when it shouldn't be or not italic when it should be is a bigger
        /// problem (subjectively) than being the wrong weight.
        bold: bool = false,
        /// Whether the italic-ness of the font matches the descriptor.
        /// This is less important than an exact match on the style string
        /// because we want users to be allowed to override trait matching
        /// for the bold/italic/bold italic styles if they want.
        italic: bool = false,
        /// An exact (case-insensitive) match on the style string.
        exact_style: bool = false,
        /// Whether the font is monospace, this is more important than any of
        /// the other fields unless we're looking for a specific codepoint,
        /// in which case that is the most important thing.
        monospace: bool = false,
        /// If we're looking for a codepoint, whether this font has it.
        codepoint: bool = false,

        pub fn int(self: Score) Backing {
            return @bitCast(self);
        }

        fn score(desc: *const Descriptor, ct_desc: *const macos.text.FontDescriptor) Score {
            var self: Score = .{};

            // We always load the font if we can since some things can only be
            // inspected on the font itself. Fonts that can't be loaded score
            // 0 automatically because we don't want a font we can't load.
            const font: *macos.text.Font = macos.text.Font.createWithFontDescriptor(
                ct_desc,
                12,
            ) catch return self;
            defer font.release();

            // We prefer fonts with more glyphs, all else being equal.
            {
                const Type = @TypeOf(self.glyph_count);
                self.glyph_count = std.math.cast(
                    Type,
                    font.getGlyphCount(),
                ) orelse std.math.maxInt(Type);
            }

            // If we're searching for a codepoint, then we
            // prioritize fonts that have that codepoint.
            if (desc.codepoint > 0) {
                // Turn UTF-32 into UTF-16 for CT API
                var unichars: [2]u16 = undefined;
                const pair = macos.foundation.stringGetSurrogatePairForLongCharacter(
                    desc.codepoint,
                    &unichars,
                );
                const len: usize = if (pair) 2 else 1;

                // Get our glyphs
                var glyphs = [2]macos.graphics.Glyph{ 0, 0 };
                self.codepoint = font.getGlyphsForCharacters(
                    unichars[0..len],
                    glyphs[0..len],
                );
            }

            // Get our symbolic traits for the descriptor so we can
            // compare boolean attributes like bold, monospace, etc.
            const symbolic_traits: macos.text.FontSymbolicTraits = traits: {
                const traits = ct_desc.copyAttribute(.traits) orelse break :traits .{};
                defer traits.release();

                const key = macos.text.FontTraitKey.symbolic.key();
                const symbolic = traits.getValue(macos.foundation.Number, key) orelse
                    break :traits .{};

                break :traits macos.text.FontSymbolicTraits.init(symbolic);
            };

            self.monospace = symbolic_traits.monospace;

            // We try to derived data from the font itself, which is generally
            // more reliable than only using the symbolic traits for this.
            const is_bold: bool, const is_italic: bool = derived: {
                // We start with initial guesses based on the symbolic traits,
                // but refine these with more information if we can get it.
                var is_italic = symbolic_traits.italic;
                var is_bold = symbolic_traits.bold;

                // Read the 'head' table out of the font data if it's available.
                if (head: {
                    const tag = macos.text.FontTableTag.init("head");
                    const data = font.copyTable(tag) orelse break :head null;
                    defer data.release();
                    const ptr = data.getPointer();
                    const len = data.getLength();
                    break :head opentype.Head.init(ptr[0..len]) catch |err| {
                        log.warn("error parsing head table: {}", .{err});
                        break :head null;
                    };
                }) |head_| {
                    const head: opentype.Head = head_;
                    is_bold = is_bold or (head.macStyle & 1 == 1);
                    is_italic = is_italic or (head.macStyle & 2 == 2);
                }

                // Read the 'OS/2' table out of the font data if it's available.
                if (os2: {
                    const tag = macos.text.FontTableTag.init("OS/2");
                    const data = font.copyTable(tag) orelse break :os2 null;
                    defer data.release();
                    const ptr = data.getPointer();
                    const len = data.getLength();
                    break :os2 opentype.OS2.init(ptr[0..len]) catch |err| {
                        log.warn("error parsing OS/2 table: {}", .{err});
                        break :os2 null;
                    };
                }) |os2| {
                    is_bold = is_bold or os2.fsSelection.bold;
                    is_italic = is_italic or os2.fsSelection.italic;
                }

                // Check if we have variation axes in our descriptor, if we
                // do then we can derive weight italic-ness or both from them.
                if (font.copyAttribute(.variation_axes)) |axes| variations: {
                    defer axes.release();

                    // Copy the variation values for this instance of the font.
                    // if there are none then we just break out immediately.
                    const values: *macos.foundation.Dictionary =
                        font.copyAttribute(.variation) orelse break :variations;
                    defer values.release();

                    var buf: [1024]u8 = undefined;

                    // If we see the 'ital' value then we ignore 'slnt'.
                    var ital_seen = false;

                    const len = axes.getCount();
                    for (0..len) |i| {
                        const dict = axes.getValueAtIndex(macos.foundation.Dictionary, i);
                        const Key = macos.text.FontVariationAxisKey;
                        const cf_id = dict.getValue(Key.identifier.Value(), Key.identifier.key()).?;
                        const cf_name = dict.getValue(Key.name.Value(), Key.name.key()).?;
                        const cf_def = dict.getValue(Key.default_value.Value(), Key.default_value.key()).?;

                        const name_str = cf_name.cstring(&buf, .utf8) orelse "";

                        // Default value
                        var def: f64 = 0;
                        _ = cf_def.getValue(.double, &def);
                        // Value in this font
                        var val: f64 = def;
                        if (values.getValue(
                            macos.foundation.Number,
                            cf_id,
                        )) |cf_val| _ = cf_val.getValue(.double, &val);

                        if (std.mem.eql(u8, "wght", name_str)) {
                            // Somewhat subjective threshold, we consider fonts
                            // bold if they have a 'wght' set greater than 600.
                            is_bold = val > 600;
                            continue;
                        }
                        if (std.mem.eql(u8, "ital", name_str)) {
                            is_italic = val > 0.5;
                            ital_seen = true;
                            continue;
                        }
                        if (!ital_seen and std.mem.eql(u8, "slnt", name_str)) {
                            // Arbitrary threshold of anything more than a 5
                            // degree clockwise slant is considered italic.
                            is_italic = val <= -5.0;
                            continue;
                        }
                    }
                }

                break :derived .{ is_bold, is_italic };
            };

            self.bold = desc.bold == is_bold;
            self.italic = desc.italic == is_italic;

            // Get the style string from the font.
            var style_str_buf: [128]u8 = undefined;
            const style_str: []const u8 = style_str: {
                const style = ct_desc.copyAttribute(.style_name) orelse
                    break :style_str "";
                defer style.release();

                break :style_str style.cstring(&style_str_buf, .utf8) orelse "";
            };

            // The first string in this slice will be used for the exact match,
            // and for the fuzzy match, all matching substrings will increase
            // the rank.
            const desired_styles: []const [:0]const u8 = desired: {
                if (desc.style) |s| break :desired &.{s};

                // If we don't have an explicitly desired style name, we base
                // it on the bold and italic properties, this isn't ideal since
                // fonts may use style names other than these, but it helps in
                // some edge cases.
                if (desc.bold) {
                    if (desc.italic) break :desired &.{ "bold italic", "bold", "italic", "oblique" };
                    break :desired &.{ "bold", "upright" };
                } else if (desc.italic) {
                    break :desired &.{ "italic", "regular", "oblique" };
                }
                break :desired &.{ "regular", "upright" };
            };

            self.exact_style = std.ascii.eqlIgnoreCase(
                style_str,
                desired_styles[0],
            );
            // Our "fuzzy match" score is 0 if the desired style isn't present
            // in the string, otherwise we give higher priority for styles that
            // have fewer characters not in the desired_styles list.
            const fuzzy_type = @TypeOf(self.fuzzy_style);
            self.fuzzy_style = @intCast(style_str.len);
            for (desired_styles) |s| {
                if (std.ascii.findIgnoreCase(style_str, s) != null) {
                    self.fuzzy_style -|= @intCast(s.len);
                }
            }
            self.fuzzy_style = std.math.maxInt(fuzzy_type) -| self.fuzzy_style;

            return self;
        }
    };

    pub const DiscoverIterator = struct {
        alloc: Allocator,
        list: []const *macos.text.FontDescriptor,
        variations: []const Variation,
        i: usize,

        pub fn deinit(self: *DiscoverIterator) void {
            for (self.list) |desc| {
                desc.release();
            }
            self.alloc.free(self.list);
            self.* = undefined;
        }

        pub fn next(self: *DiscoverIterator) !?DeferredFace {
            if (self.i >= self.list.len) return null;

            // Get our descriptor. We need to remove the character set
            // limitation because we may have used that to filter but we
            // don't want it anymore because it'll restrict the characters
            // available.
            const desc = desc: {
                // We create a copy, overwriting the character set attribute.
                const attrs = try macos.foundation.MutableDictionary.create(0);
                defer attrs.release();

                attrs.setValue(
                    macos.text.FontAttribute.character_set.key(),
                    macos.c.kCFNull,
                );

                break :desc try macos.text.FontDescriptor.createCopyWithAttributes(
                    self.list[self.i],
                    @ptrCast(attrs),
                );
            };
            defer desc.release();

            // Create our font. We need a size to initialize it so we use size
            // 12 but we will alter the size later.
            const font = try macos.text.Font.createWithFontDescriptor(desc, 12);
            errdefer font.release();

            // Increment after we return
            defer self.i += 1;

            return DeferredFace{
                .ct = .{
                    .font = font,
                    .variations = self.variations,
                },
            };
        }
    };
};

/// Windows font discovery. Enumerates font files in the system and
/// per-user font directories and matches them to a descriptor via
/// FreeType's family_name field (with a fallback to the SFNT name
/// table when family_name is missing).
///
/// A name query first asks DirectWrite for the family's face for the
/// style, and a codepoint query asks DirectWrite's fallback. Anything
/// DirectWrite doesn't answer is looked up in `Coverage`, which opens
/// every font once per process to note its names, styles, and characters:
/// probing every font for each query made a family that isn't installed
/// cost a walk per style (about 90 ms each with 900 font files), and a
/// character that no font has about 25 ms.
pub const Windows = struct {
    lib: Library,

    /// Never fails, but returns an error union to match the other
    /// discovery backends, whose init can.
    pub fn init(lib: Library) error{}!Windows {
        return .{ .lib = lib };
    }

    pub fn deinit(self: *Windows) void {
        _ = self;
    }

    pub fn discover(
        self: *const Windows,
        alloc: Allocator,
        desc: Descriptor,
    ) !DiscoverIterator {
        return .{
            .alloc = alloc,
            .lib = self.lib,
            .desc = desc,
            .variations = desc.variations,
            // First ask Windows which font it would use for a codepoint,
            // or which face of a family it has for a style.
            .state = if (desc.family != null)
                .dwrite_family
            else if (desc.codepoint != 0)
                .dwrite
            else
                .system,
            .coverage_next = 0,
            .dir = null,
            .iter = null,
            .system_path = null,
            .user_path = null,
        };
    }

    pub fn discoverFallback(
        self: *const Windows,
        alloc: Allocator,
        collection: *Collection,
        desc: Descriptor,
    ) !DiscoverIterator {
        _ = collection;
        return self.discover(alloc, desc);
    }

    pub const DiscoverIterator = struct {
        alloc: Allocator,
        lib: Library,
        desc: Descriptor,
        variations: []const Variation,
        state: State,
        dir: ?std.Io.Dir,
        iter: ?std.Io.Dir.Iterator,
        system_path: ?[:0]const u8,
        user_path: ?[:0]const u8,

        /// The next face in `Coverage` to check, in the coverage state.
        coverage_next: usize,

        /// The fonts DirectWrite knows outside the font directories, and
        /// the next one to check, in the others state.
        others: ?[]dwrite_fallback.Font = null,
        others_next: usize = 0,

        const State = enum { dwrite, dwrite_family, coverage, system, user, others, done };

        pub fn deinit(self: *DiscoverIterator) void {
            if (self.others) |fonts| dwrite_fallback.freeFonts(self.alloc, fonts);
            if (self.dir) |*d| d.close(global.io());
            if (self.system_path) |p| self.alloc.free(p);
            if (self.user_path) |p| self.alloc.free(p);
            self.* = undefined;
        }

        pub fn next(self: *DiscoverIterator) !?DeferredFace {
            while (true) {
                // Ensure we have a directory iterator for the current state.
                if (self.iter == null) {
                    switch (self.state) {
                        .dwrite => {
                            self.state = .coverage;
                            if (try self.systemFallback()) |face| return face;
                            continue;
                        },
                        .dwrite_family => {
                            self.state = .coverage;
                            if (try self.systemFamily()) |face| return face;
                            continue;
                        },
                        .coverage => {
                            const faces = Coverage.get(self.lib) orelse {
                                // Without the index, probe every font.
                                self.state = .system;
                                continue;
                            };
                            while (self.coverage_next < faces.len) {
                                const info = &faces[self.coverage_next];
                                self.coverage_next += 1;
                                if (!info.matches(self.desc)) continue;
                                var face = Face.initFile(
                                    self.lib,
                                    info.path,
                                    info.index,
                                    .{ .size = .{ .points = 12 } },
                                ) catch continue;
                                if (!self.matches(&face)) {
                                    face.deinit();
                                    continue;
                                }
                                return try self.makeDeferred(face, info.path, info.index);
                            }
                            self.state = .done;
                            continue;
                        },
                        .system => {
                            const path = self.systemFontsPath() orelse {
                                self.state = .user;
                                continue;
                            };
                            self.system_path = path;
                            self.dir = std.Io.Dir.openDirAbsolute(
                                global.io(),
                                path,
                                .{ .iterate = true },
                            ) catch {
                                self.state = .user;
                                continue;
                            };
                            self.iter = self.dir.?.iterate();
                        },
                        .user => {
                            const path = self.userFontsPath() orelse {
                                self.state = .others;
                                continue;
                            };
                            self.user_path = path;
                            self.dir = std.Io.Dir.openDirAbsolute(
                                global.io(),
                                path,
                                .{ .iterate = true },
                            ) catch {
                                self.state = .others;
                                continue;
                            };
                            self.iter = self.dir.?.iterate();
                        },
                        .others => {
                            if (try self.otherFont()) |face| return face;
                            self.state = .done;
                            continue;
                        },
                        .done => return null,
                    }
                }

                const entry = (self.iter.?.next(global.io()) catch null) orelse {
                    // Finished this directory; advance state.
                    if (self.dir) |*d| d.close(global.io());
                    self.dir = null;
                    self.iter = null;
                    self.state = switch (self.state) {
                        .dwrite, .dwrite_family, .coverage, .system => .user,
                        .user => .others,
                        .others, .done => .done,
                    };
                    continue;
                };

                if (entry.kind != .file) continue;
                if (!isFontFile(entry.name)) continue;

                if (try self.tryMatch(entry.name)) |face| return face;
            }
        }

        /// Build the system fonts directory from %SYSTEMROOT%. Returns null
        /// if SYSTEMROOT is unset, which shouldn't happen on a healthy
        /// Windows install but we just skip the directory rather than
        /// falling back to a hardcoded drive letter.
        fn systemFontsPath(self: *DiscoverIterator) ?[:0]const u8 {
            return Windows.systemFontsPath(self.alloc);
        }

        fn userFontsPath(self: *DiscoverIterator) ?[:0]const u8 {
            return Windows.userFontsPath(self.alloc);
        }

        /// The font DirectWrite's system font fallback chooses for our
        /// codepoint, if it matches the rest of the descriptor.
        fn systemFallback(self: *DiscoverIterator) !?DeferredFace {
            const cp = std.math.cast(u21, self.desc.codepoint) orelse return null;
            const font = dwrite_fallback.find(self.alloc, cp, self.desc.bold, self.desc.italic) orelse
                return null;
            defer self.alloc.free(font.path);

            var face = Face.initFile(
                self.lib,
                font.path,
                @intCast(font.index),
                .{ .size = .{ .points = 12 } },
            ) catch return null;
            if (!self.matches(&face)) {
                face.deinit();
                return null;
            }
            return try self.makeDeferred(face, font.path, @intCast(font.index));
        }

        /// The face DirectWrite has for our family and style, if it
        /// matches the rest of the descriptor.
        fn systemFamily(self: *DiscoverIterator) !?DeferredFace {
            const family = self.desc.family orelse return null;
            const font = dwrite_fallback.findFamily(
                self.alloc,
                family,
                self.desc.bold,
                self.desc.italic,
            ) orelse return null;
            defer self.alloc.free(font.path);

            const index: i32 = @intCast(font.index);
            var face = Face.initFile(
                self.lib,
                font.path,
                index,
                .{ .size = .{ .points = 12 } },
            ) catch return null;
            if (self.matches(&face)) return try self.makeDeferred(face, font.path, index);
            face.deinit();

            // A variable font keeps its weights as named instances of one
            // face, which FreeType opens as the default instance: Cascadia
            // Mono Bold is instance 6 of the face DirectWrite returns for
            // regular and bold alike. Load the instance with the weight
            // DirectWrite matched, so bold is the font's own bold rather
            // than synthetic bold.
            var instance = (self.namedInstance(font) orelse return null);
            if (self.matches(&instance.face)) {
                return try self.makeDeferred(instance.face, font.path, instance.index);
            }
            instance.face.deinit();
            return null;
        }

        /// The next font DirectWrite knows outside the font directories
        /// that matches the descriptor. The walk never sees them: fonts
        /// that packaged apps register are in the apps' own directories.
        /// Only listing every font needs them, because name and codepoint
        /// queries ask DirectWrite first.
        fn otherFont(self: *DiscoverIterator) !?DeferredFace {
            const fonts = self.others orelse fonts: {
                var dirs: [2][]const u8 = undefined;
                var n: usize = 0;
                for ([_]?[:0]const u8{ self.system_path, self.user_path }) |path| {
                    dirs[n] = path orelse continue;
                    n += 1;
                }
                self.others = dwrite_fallback.otherFonts(self.alloc, dirs[0..n]);
                break :fonts self.others.?;
            };
            while (self.others_next < fonts.len) {
                const font = fonts[self.others_next];
                self.others_next += 1;

                // Each weight of a variable font is its named instance.
                if (self.namedInstance(font)) |instance_| {
                    var instance = instance_;
                    if (self.matches(&instance.face)) {
                        return try self.makeDeferred(instance.face, font.path, instance.index);
                    }
                    instance.face.deinit();
                    continue;
                }

                const index: i32 = @intCast(font.index);
                var face = Face.initFile(
                    self.lib,
                    font.path,
                    index,
                    .{ .size = .{ .points = 12 } },
                ) catch continue;
                if (!self.matches(&face)) {
                    face.deinit();
                    continue;
                }
                return try self.makeDeferred(face, font.path, index);
            }
            return null;
        }

        /// The named instance of a variable font with the weight
        /// DirectWrite gave, or null if the face has none with it.
        fn namedInstance(
            self: *DiscoverIterator,
            font: dwrite_fallback.Font,
        ) ?struct { face: Face, index: i32 } {
            const index: i32 = @intCast(font.index);
            const instances = instances: {
                var face = Face.initFile(
                    self.lib,
                    font.path,
                    index,
                    .{ .size = .{ .points = 12 } },
                ) catch return null;
                defer face.deinit();
                break :instances face.face.handle.*.style_flags >> 16;
            };

            var n: i32 = 1;
            while (n <= instances) : (n += 1) {
                const instance_index = (n << 16) | index;
                var instance = Face.initFile(
                    self.lib,
                    font.path,
                    instance_index,
                    .{ .size = .{ .points = 12 } },
                ) catch continue;
                if (instanceWeight(&instance) == @as(f64, @floatFromInt(font.weight))) {
                    return .{ .face = instance, .index = instance_index };
                }
                instance.deinit();
            }
            return null;
        }

        fn tryMatch(
            self: *DiscoverIterator,
            name: []const u8,
        ) !?DeferredFace {
            const dir_path = switch (self.state) {
                .system => self.system_path.?,
                .user => self.user_path.?,
                .dwrite, .dwrite_family, .coverage, .others, .done => return null,
            };

            var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const full_path = std.mem.printSentinel(
                &path_buf,
                "{s}\\{s}",
                .{ dir_path, name },
                0,
            ) catch return null;

            const is_ttc = std.ascii.endsWithIgnoreCase(name, ".ttc");
            const max_faces: i32 = if (is_ttc) 16 else 1;

            // Probe each face in the file.
            var face_index: i32 = 0;
            while (face_index < max_faces) : (face_index += 1) {
                var face = Face.initFile(
                    self.lib,
                    full_path,
                    face_index,
                    .{ .size = .{ .points = 12 } },
                ) catch break;

                if (self.matches(&face)) {
                    return try self.makeDeferred(face, full_path, face_index);
                }

                face.deinit();
            }

            return null;
        }

        /// Check whether the given face matches the descriptor.
        fn matches(self: *const DiscoverIterator, face: *Face) bool {
            if (self.desc.family) |family| {
                if (!familyMatches(face, family)) return false;

                // Each style is a separate face of the family, such as
                // consolab.ttf for Consolas Bold. Without this, every
                // style got the first face found, usually the regular
                // one, so bold and italic text was drawn regular. A
                // family without the style isn't found, so the style is
                // synthesized instead (font-synthetic-style).
                const style = faceStyle(face);
                if (style.bold != self.desc.bold or style.italic != self.desc.italic) return false;
            }
            if (self.desc.codepoint != 0) {
                if (face.glyphIndex(self.desc.codepoint) == null) return false;
            }
            return true;
        }

        fn makeDeferred(
            self: *DiscoverIterator,
            face: Face,
            full_path: []const u8,
            face_index: i32,
        ) !DeferredFace {
            const path_owned = try self.alloc.dupeSentinel(u8, full_path, 0);
            errdefer self.alloc.free(path_owned);

            const presentation: Presentation =
                if (face.hasColor()) .emoji else .text;

            return DeferredFace{
                .win = .{
                    .path = path_owned,
                    .face_index = face_index,
                    .variations = self.variations,
                    .peek = face,
                    .presentation = presentation,
                    .alloc = self.alloc,
                },
            };
        }
    };

    fn systemFontsPath(alloc: Allocator) ?[:0]const u8 {
        const systemroot = global.environ().getAlloc(
            alloc,
            "SYSTEMROOT",
        ) catch return null;
        defer alloc.free(systemroot);
        return alloc.printSentinel(
            "{s}\\Fonts",
            .{systemroot},
            0,
        ) catch null;
    }

    fn userFontsPath(alloc: Allocator) ?[:0]const u8 {
        const local_appdata = global.environ().getAlloc(
            alloc,
            "LOCALAPPDATA",
        ) catch return null;
        defer alloc.free(local_appdata);
        return alloc.printSentinel(
            "{s}\\Microsoft\\Windows\\Fonts",
            .{local_appdata},
            0,
        ) catch null;
    }

    fn faceStyle(face: *Face) struct { bold: bool, italic: bool } {
        const flags = face.face.handle.*.style_flags;
        return .{
            // FreeType gives every named instance the default instance's
            // flags, so a Bold instance isn't flagged bold. Like CoreText
            // discovery, take a weight of 600 or more as bold.
            .bold = if (instanceWeight(face)) |weight|
                weight >= 600
            else
                flags & freetype.c.FT_STYLE_FLAG_BOLD != 0,
            .italic = flags & freetype.c.FT_STYLE_FLAG_ITALIC != 0,
        };
    }

    /// The 'wght' coordinate of a face that is a named instance of a
    /// variable font, or null for any other face.
    fn instanceWeight(face: *Face) ?f64 {
        if (face.face.handle.*.face_index >> 16 == 0) return null;
        const mm = face.face.getMMVar() catch return null;
        defer face.lib.lib.doneMMVar(mm);

        var coords_buf: [32]freetype.c.FT_Fixed = undefined;
        const coords = coords_buf[0..@min(coords_buf.len, mm.num_axis)];
        face.face.getVarDesignCoordinates(coords) catch return null;
        const wght: u32 = @bitCast(Variation.Id.init("wght"));
        for (coords, 0..) |coord, i| {
            if (std.math.cast(u32, mm.axis[i].tag) == wght) {
                return @as(f64, @floatFromInt(coord)) / 65536;
            }
        }
        return null;
    }

    /// The names, styles, and characters of every face in the system and
    /// per-user font directories, in the order a directory walk finds
    /// them. It's built the first time a query gets past DirectWrite,
    /// which costs about one walk that opens every font, and kept for the
    /// process, so fonts installed after that are only found through
    /// DirectWrite. Before, each such query walked the directories: a
    /// family that isn't installed took a walk for each of its styles.
    const Coverage = struct {
        const Range = struct { first: u32, last: u32 };

        const FaceInfo = struct {
            path: [:0]const u8,
            index: i32,

            /// FreeType's family name and the SFNT name, which
            /// `familyMatches` compares too.
            family: []const u8,
            name: []const u8,
            bold: bool,
            italic: bool,

            /// Sorted, disjoint ranges of the codepoints the face maps.
            ranges: []const Range,

            /// Whether the face is a candidate for `desc`, which the
            /// iterator still checks against the face itself.
            fn matches(self: *const FaceInfo, desc: Descriptor) bool {
                if (desc.family) |family| {
                    if (!std.ascii.eqlIgnoreCase(self.family, family) and
                        !std.ascii.eqlIgnoreCase(self.name, family)) return false;
                    if (self.bold != desc.bold or self.italic != desc.italic) return false;
                }
                if (desc.codepoint != 0 and !self.has(desc.codepoint)) return false;
                return true;
            }

            fn has(self: *const FaceInfo, cp: u32) bool {
                var lo: usize = 0;
                var hi: usize = self.ranges.len;
                while (lo < hi) {
                    const mid = lo + (hi - lo) / 2;
                    const r = self.ranges[mid];
                    if (cp < r.first) {
                        hi = mid;
                    } else if (cp > r.last) {
                        lo = mid + 1;
                    } else return true;
                }
                return false;
            }
        };

        var mutex: std.Io.Mutex = .init;
        var built = false;
        var faces: ?[]const FaceInfo = null;
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);

        /// The faces, building the index on first use. Null if it
        /// couldn't be built, so callers walk the font directories.
        fn get(lib: Library) ?[]const FaceInfo {
            mutex.lockUncancelable(global.io());
            defer mutex.unlock(global.io());
            if (!built) {
                built = true;
                faces = build(lib) catch |err| faces: {
                    log.warn("unable to index font coverage err={}", .{err});
                    break :faces null;
                };
            }
            return faces;
        }

        fn build(lib: Library) ![]const FaceInfo {
            const alloc = arena.allocator();
            var list: std.ArrayList(FaceInfo) = .empty;
            var ranges: std.ArrayList(Range) = .empty;
            defer ranges.deinit(std.heap.page_allocator);

            const dirs = [_]?[:0]const u8{ systemFontsPath(alloc), userFontsPath(alloc) };
            for (dirs) |dir_path_| {
                const dir_path = dir_path_ orelse continue;
                var dir = std.Io.Dir.openDirAbsolute(
                    global.io(),
                    dir_path,
                    .{ .iterate = true },
                ) catch continue;
                defer dir.close(global.io());

                var it = dir.iterate();
                while (it.next(global.io()) catch null) |entry| {
                    if (entry.kind != .file) continue;
                    if (!isFontFile(entry.name)) continue;
                    const path = try alloc.printSentinel(
                        "{s}\\{s}",
                        .{ dir_path, entry.name },
                        0,
                    );

                    const is_ttc = std.ascii.endsWithIgnoreCase(entry.name, ".ttc");
                    const max_faces: i32 = if (is_ttc) 16 else 1;
                    var face_index: i32 = 0;
                    while (face_index < max_faces) : (face_index += 1) {
                        var face = Face.initFile(
                            lib,
                            path,
                            face_index,
                            .{ .size = .{ .points = 12 } },
                        ) catch break;
                        defer face.deinit();

                        ranges.clearRetainingCapacity();
                        var next = face.face.getFirstChar();
                        while (next) |cg| : (next = face.face.getNextChar(cg.char)) {
                            const items = ranges.items;
                            if (items.len > 0 and items[items.len - 1].last + 1 == cg.char) {
                                items[items.len - 1].last = cg.char;
                            } else {
                                try ranges.append(std.heap.page_allocator, .{
                                    .first = cg.char,
                                    .last = cg.char,
                                });
                            }
                        }

                        const ft_family: ?[*:0]const u8 = face.face.handle.*.family_name;
                        var name_buf: [256]u8 = undefined;
                        const style = faceStyle(&face);
                        try list.append(alloc, .{
                            .path = path,
                            .index = face_index,
                            .family = try alloc.dupe(u8, if (ft_family) |f| std.mem.span(f) else ""),
                            .name = try alloc.dupe(u8, face.name(&name_buf) catch ""),
                            .bold = style.bold,
                            .italic = style.italic,
                            .ranges = try alloc.dupe(Range, ranges.items),
                        });
                    }
                }
            }

            return list.items;
        }
    };

    fn isFontFile(name: []const u8) bool {
        return std.ascii.endsWithIgnoreCase(name, ".ttf") or
            std.ascii.endsWithIgnoreCase(name, ".ttc") or
            std.ascii.endsWithIgnoreCase(name, ".otf");
    }

    /// Compare a face's family against a requested family name. Checks
    /// FreeType's family_name first, then falls back to the SFNT name
    /// table entry.
    fn familyMatches(face: *Face, family: [:0]const u8) bool {
        const ft_family: ?[*:0]const u8 = face.face.handle.*.family_name;
        if (ft_family) |f| {
            if (std.ascii.eqlIgnoreCase(std.mem.span(f), family)) return true;
        }
        var buf: [256]u8 = undefined;
        const sfnt = face.name(&buf) catch "";
        return sfnt.len > 0 and std.ascii.eqlIgnoreCase(sfnt, family);
    }
};

test "descriptor hash" {
    const testing = std.testing;

    var d: Descriptor = .{};
    try testing.expect(d.hashcode() != 0);
}

test "descriptor hash family names" {
    const testing = std.testing;

    var d1: Descriptor = .{ .family = "A" };
    var d2: Descriptor = .{ .family = "B" };
    try testing.expect(d1.hashcode() != d2.hashcode());
}

test "fontconfig" {
    if (options.backend != .fontconfig_freetype) return error.SkipZigTest;

    const testing = std.testing;
    const alloc = testing.allocator;

    var lib = try Library.init(alloc);
    defer lib.deinit();

    var fc = try Fontconfig.init(lib);
    defer fc.deinit();
    var it = try fc.discover(alloc, .{ .family = "monospace", .size = 12 });
    defer it.deinit();
}

test "fontconfig codepoint" {
    if (options.backend != .fontconfig_freetype) return error.SkipZigTest;

    const testing = std.testing;
    const alloc = testing.allocator;

    var lib = try Library.init(alloc);
    defer lib.deinit();

    var fc = try Fontconfig.init(lib);
    defer fc.deinit();
    var it = try fc.discover(alloc, .{ .codepoint = 'A', .size = 12 });
    defer it.deinit();

    // The first result should have the codepoint. Later ones may not
    // because fontconfig returns all fonts sorted.
    var face = (try it.next()).?;
    defer face.deinit();
    try testing.expect(face.hasCodepoint('A', null));

    // Should have other codepoints too
    try testing.expect(face.hasCodepoint('B', null));
}

test "coretext" {
    if (options.backend != .coretext and options.backend != .coretext_freetype)
        return error.SkipZigTest;

    const testing = std.testing;
    const alloc = testing.allocator;

    var lib = try Library.init(alloc);
    defer lib.deinit();

    var ct = try CoreText.init(lib);
    defer ct.deinit();
    var it = try ct.discover(alloc, .{ .family = "Monaco", .size = 12 });
    defer it.deinit();
    var count: usize = 0;
    while (try it.next()) |_| {
        count += 1;
    }
    try testing.expect(count > 0);
}

test "coretext codepoint" {
    if (options.backend != .coretext and options.backend != .coretext_freetype)
        return error.SkipZigTest;

    const testing = std.testing;
    const alloc = testing.allocator;

    var lib = try Library.init(alloc);
    defer lib.deinit();

    var ct = try CoreText.init(lib);
    defer ct.deinit();
    var it = try ct.discover(alloc, .{ .codepoint = 'A', .size = 12 });
    defer it.deinit();

    // The first result should have the codepoint. Later ones may not
    // because fontconfig returns all fonts sorted.
    const face = (try it.next()).?;
    try testing.expect(face.hasCodepoint('A', null));

    // Should have other codepoints too
    try testing.expect(face.hasCodepoint('B', null));
}

test "coretext sorting" {
    if (options.backend != .coretext and options.backend != .coretext_freetype)
        return error.SkipZigTest;

    // !!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!//
    // FIXME: Disabled for now because SF Pro is not available in CI
    //        The solution likely involves directly testing that the
    //        `sortMatchingDescriptors` function sorts a bundled test
    //        font correctly, instead of relying on the system fonts.
    if (true) return error.SkipZigTest;
    // !!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!//

    const testing = std.testing;
    const alloc = testing.allocator;

    var lib = try Library.init(alloc);
    defer lib.deinit();

    var ct = try CoreText.init(lib);
    defer ct.deinit();

    // We try to get a Regular, Italic, Bold, & Bold Italic version of SF Pro,
    // which should be installed on all Macs, and has many styles which makes
    // it a good test, since there will be many results for each discovery.

    // Regular
    {
        var it = try ct.discover(alloc, .{
            .family = "SF Pro",
            .size = 12,
        });
        defer it.deinit();
        const res = (try it.next()).?;
        var buf: [1024]u8 = undefined;
        const name = try res.name(&buf);
        try testing.expectEqualStrings("SF Pro Regular", name);
    }

    // Regular Italic
    //
    // NOTE: This makes sure that we don't accidentally prefer "Thin Italic",
    //       which we previously did, because it has a shorter name.
    {
        var it = try ct.discover(alloc, .{
            .family = "SF Pro",
            .size = 12,
            .italic = true,
        });
        defer it.deinit();
        const res = (try it.next()).?;
        var buf: [1024]u8 = undefined;
        const name = try res.name(&buf);
        try testing.expectEqualStrings("SF Pro Regular Italic", name);
    }

    // Bold
    {
        var it = try ct.discover(alloc, .{
            .family = "SF Pro",
            .size = 12,
            .bold = true,
        });
        defer it.deinit();
        const res = (try it.next()).?;
        var buf: [1024]u8 = undefined;
        const name = try res.name(&buf);
        try testing.expectEqualStrings("SF Pro Bold", name);
    }

    // Bold Italic
    {
        var it = try ct.discover(alloc, .{
            .family = "SF Pro",
            .size = 12,
            .bold = true,
            .italic = true,
        });
        defer it.deinit();
        const res = (try it.next()).?;
        var buf: [1024]u8 = undefined;
        const name = try res.name(&buf);
        try testing.expectEqualStrings("SF Pro Bold Italic", name);
    }
}

test "windows" {
    if (options.backend != .freetype_windows) return error.SkipZigTest;

    const testing = std.testing;
    const alloc = testing.allocator;

    var lib = try Library.init(alloc);
    defer lib.deinit();

    var win = try Windows.init(lib);
    defer win.deinit();

    // Arial ships on every stock Windows install.
    var it = try win.discover(alloc, .{ .family = "Arial", .size = 12 });
    defer it.deinit();

    var face = (try it.next()) orelse return error.TestFontNotFound;
    defer face.deinit();
    try testing.expect(face.hasCodepoint('A', null));
}

test "windows styles" {
    if (options.backend != .freetype_windows) return error.SkipZigTest;

    const testing = std.testing;
    const alloc = testing.allocator;

    var lib = try Library.init(alloc);
    defer lib.deinit();

    var win = try Windows.init(lib);
    defer win.deinit();

    // Consolas ships on every stock Windows install with a file for each
    // style.
    const styles = [_]struct { bold: bool, italic: bool, file: []const u8 }{
        .{ .bold = false, .italic = false, .file = "consola.ttf" },
        .{ .bold = true, .italic = false, .file = "consolab.ttf" },
        .{ .bold = false, .italic = true, .file = "consolai.ttf" },
        .{ .bold = true, .italic = true, .file = "consolaz.ttf" },
    };
    for (styles) |style| {
        var it = try win.discover(alloc, .{
            .family = "Consolas",
            .size = 12,
            .bold = style.bold,
            .italic = style.italic,
        });
        defer it.deinit();
        var face = (try it.next()) orelse return error.TestFontNotFound;
        defer face.deinit();
        try testing.expect(std.ascii.endsWithIgnoreCase(face.win.?.path, style.file));
    }
}

test "windows variable font weights" {
    if (options.backend != .freetype_windows) return error.SkipZigTest;

    const testing = std.testing;
    const alloc = testing.allocator;

    var lib = try Library.init(alloc);
    defer lib.deinit();

    var win = try Windows.init(lib);
    defer win.deinit();

    // Cascadia Mono is one variable font with its weights as named
    // instances. It comes with Windows Terminal, so it may be missing.
    var it = try win.discover(alloc, .{
        .family = "Cascadia Mono",
        .size = 12,
        .bold = true,
    });
    defer it.deinit();
    var face = (try it.next()) orelse return error.SkipZigTest;
    defer face.deinit();
    errdefer std.debug.print("found {s} index=0x{x}\n", .{ face.win.?.path, face.win.?.face_index });
    try testing.expect(face.win.?.face_index >> 16 != 0);
    try testing.expectEqual(@as(?f64, 700), Windows.instanceWeight(&face.win.?.peek));
}

test "windows lists fonts outside the font directories" {
    if (options.backend != .freetype_windows) return error.SkipZigTest;

    const testing = std.testing;
    const alloc = testing.allocator;

    // Windows Terminal registers Cascadia Mono from its own package
    // directory, which isn't one the walk visits.
    const cascadia = dwrite_fallback.findFamily(alloc, "Cascadia Mono", true, false) orelse
        return error.SkipZigTest;
    defer alloc.free(cascadia.path);
    const fonts_dir = Windows.systemFontsPath(alloc) orelse return error.SkipZigTest;
    defer alloc.free(fonts_dir);
    if (std.ascii.startsWithIgnoreCase(cascadia.path, fonts_dir)) return error.SkipZigTest;

    var lib = try Library.init(alloc);
    defer lib.deinit();

    var win = try Windows.init(lib);
    defer win.deinit();

    var it = try win.discover(alloc, .{});
    defer it.deinit();
    var found = false;
    while (try it.next()) |face_| {
        var face = face_;
        defer face.deinit();
        var buf: [256]u8 = undefined;
        if (std.mem.eql(u8, try face.name(&buf), "Cascadia Mono Bold")) found = true;
    }
    try testing.expect(found);
}

test "windows codepoint coverage" {
    if (options.backend != .freetype_windows) return error.SkipZigTest;

    const testing = std.testing;
    const alloc = testing.allocator;

    var lib = try Library.init(alloc);
    defer lib.deinit();

    const faces = Windows.Coverage.get(lib) orelse return error.TestNoCoverage;
    var with_a: usize = 0;
    for (faces) |*info| {
        if (info.has('A')) with_a += 1;
    }
    try testing.expect(with_a > 0);

    var win = try Windows.init(lib);
    defer win.deinit();

    // A codepoint found through the index, then one that's unassigned
    // (in the Thai block), which no font should have.
    {
        var it = try win.discover(alloc, .{ .codepoint = 0x2603, .size = 12 });
        defer it.deinit();
        var face = (try it.next()) orelse return error.TestFontNotFound;
        defer face.deinit();
        try testing.expect(face.hasCodepoint(0x2603, null));
    }
    {
        var it = try win.discover(alloc, .{ .codepoint = 0x0E7F, .size = 12 });
        defer it.deinit();
        try testing.expect(try it.next() == null);
    }
}

test {
    if (comptime options.backend == .freetype_windows) _ = dwrite_fallback;
}
