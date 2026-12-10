module image::png::encode_test;
import image::png;
import image::png::chunks;
import image::png::zlib;
import std::io::file;
import std::hash::crc32;

const char[16] RGBA_2X2 = { 255, 0, 0, 255,  0, 255, 0, 255,  0, 0, 255, 255,  255, 255, 0, 255 };

fn void roundtrip(PixelFormat format, char[] pixels)
{
	Image img = { .width = 2, .height = 2, .bit_depth = 8, .format = format, .pixels = pixels };
	char[] encoded = png::save_bytes(&img)!!;
	defer alloc::free(mem, encoded);

	Image decoded = png::load_bytes(encoded)!!;
	defer decoded.free();
	test::@check(decoded.width == 2);
	test::@check(decoded.height == 2);
	test::@check(decoded.bit_depth == 8);
	test::@check(decoded.format == format);
	test::@check(decoded.pixels == pixels);
}

fn void roundtrip_full(
	uint width,
	uint height,
	char bit_depth,
	PixelFormat format,
	char[] pixels,
	png::FilterStrategy filter = ADAPTIVE,
	int level = png::DEFAULT_COMPRESSION_LEVEL
)
{
	Image img = {
		.width = width,
		.height = height,
		.bit_depth = bit_depth,
		.format = format,
		.pixels = pixels,
	};
	char[] encoded = png::save_bytes(&img, mem, filter, level)!!;
	defer alloc::free(mem, encoded);

	Image decoded = png::load_bytes(encoded)!!;
	defer decoded.free();
	test::@check(decoded.width == width);
	test::@check(decoded.height == height);
	test::@check(decoded.bit_depth == bit_depth);
	test::@check(decoded.format == format);
	test::@check(decoded.pixels == pixels);
}

// Fill pixel buffer with deterministic patterns covering all 5 PNG filter sweet spots.
enum Pattern : char
{
	H_GRADIENT,
	V_GRADIENT,
	DIAG_GRADIENT,
	NOISE,
}

fn char[] make_pattern(Allocator allocator, uint width, uint height, char bit_depth, PixelFormat format, Pattern pat)
{
	Image tmp = { .width = width, .height = height, .bit_depth = bit_depth, .format = format };
	sz bpp = tmp.bytes_per_pixel();
	char[] pixels = alloc::alloc_array(allocator, char, (sz)width * (sz)height * bpp);
	uint rng = 0x9E37_79B9u ^ (width * 31u + height * 17u + (uint)format * 131u + (uint)bit_depth);

	for (uint y = 0; y < height; y++)
	{
		for (uint x = 0; x < width; x++)
		{
			sz off = ((sz)y * (sz)width + (sz)x) * bpp;
			for (sz c = 0; c < bpp; c++)
			{
				char v;
				switch (pat)
				{
					case H_GRADIENT:
						v = (char)((x * 3u + (uint)c * 41u) & 0xFFu);
					case V_GRADIENT:
						v = (char)((y * 5u + (uint)c * 29u) & 0xFFu);
					case DIAG_GRADIENT:
						v = (char)(((x * 2u + y * 3u) + (uint)c * 37u) & 0xFFu);
					case NOISE:
						rng = rng * 1664525u + 1013904223u;
						v = (char)(rng >> 24);
				}
				pixels[off + c] = v;
			}
		}
	}
	return pixels;
}

fn void test_encode_rgba() @test
{
	roundtrip(RGBA, &&RGBA_2X2);
}

fn void test_encode_rgb() @test
{
	roundtrip(RGB, &&(char[12]){ 255, 0, 0,  0, 255, 0,  0, 0, 255,  255, 255, 0 });
}

fn void test_encode_grayscale() @test
{
	roundtrip(GRAYSCALE, &&(char[4]){ 0, 85, 170, 255 });
}

fn void test_encode_grayscale_alpha() @test
{
	roundtrip(GRAYSCALE_ALPHA, &&(char[8]){ 0, 255,  85, 200,  170, 128,  255, 0 });
}

fn void test_save_file() @test
{
	const String PATH = "build/c3_test_encode.png";
	char[16] pixels = RGBA_2X2;
	Image img = { .width = 2, .height = 2, .bit_depth = 8, .format = RGBA, .pixels = &pixels };
	png::save_file(&img, PATH)!!;
	defer (void)file::delete(PATH);

	Image decoded = png::load_file(PATH)!!;
	defer decoded.free();
	test::@check(decoded.format == RGBA);
	test::@check(decoded.pixels == pixels[..]);
}

fn void test_tsave_bytes_and_file() @test => @pool()
{
	const String PATH = "build/c3_test_tencode.png";
	char[] pixels = make_pattern(tmem, 32, 24, 8, RGB, DIAG_GRADIENT);
	Image img = { .width = 32, .height = 24, .bit_depth = 8, .format = RGB, .pixels = pixels };

	char[] encoded = png::tsave_bytes(&img)!!;
	Image decoded = png::tload_bytes(encoded)!!;
	test::@check(decoded.pixels == pixels);

	png::tsave_file(&img, PATH)!!;
	defer (void)file::delete(PATH);
	Image from_file = png::tload_file(PATH)!!;
	test::@check(from_file.pixels == pixels);
}

fn void test_roundtrip_existing() @test
{
	Image original = png::load_file("test/test_rgba.png")!!;
	defer original.free();
	char[] encoded = png::save_bytes(&original)!!;
	defer alloc::free(mem, encoded);

	Image decoded = png::load_bytes(encoded)!!;
	defer decoded.free();
	test::@check(decoded.width == original.width);
	test::@check(decoded.height == original.height);
	test::@check(decoded.format == original.format);
	test::@check(decoded.pixels == original.pixels);
}

fn void test_rejects_invalid_image() @test
{
	Image img = { .width = 2, .height = 2, .bit_depth = 8, .format = RGBA, .pixels = RGBA_2X2[:8] };
	test::@error(png::save_bytes(&img), png::INVALID_IMAGE_DATA);
}

// A file whose IHDR claims more rows than its IDAT holds must fail cleanly.
fn void test_truncated_idat() @test
{
	char[16] pixels = RGBA_2X2;
	Image img = { .width = 2, .height = 2, .bit_depth = 8, .format = RGBA, .pixels = &pixels };
	char[] encoded = png::save_bytes(&img)!!;
	defer alloc::free(mem, encoded);

	// IHDR data starts at byte 16; height is at 20 and the CRC follows the 13 data bytes.
	bitorder::write(3u, encoded[20:4], UIntBE);
	bitorder::write(crc32::hash(encoded[12:17]), encoded[29:4], UIntBE);
	test::@error(png::load_bytes(encoded), png::INCOMPLETE_DATA);
}

fn void test_roundtrip_all_formats_depths_and_edge_dims() @test => @pool()
{
	const PixelFormat[*] FORMATS = { GRAYSCALE, GRAYSCALE_ALPHA, RGB, RGBA };
	const char[*] DEPTHS = { 8, 16 };
	const uint[2][*] DIMS = { { 1, 1 }, { 1, 7 }, { 7, 1 }, { 17, 13 } };
	const Pattern[*] PATTERNS = { H_GRADIENT, V_GRADIENT, DIAG_GRADIENT, NOISE };

	foreach (fmt : FORMATS)
	{
		foreach (bd : DEPTHS)
		{
			foreach (d : DIMS)
			{
				foreach (pat : PATTERNS)
				{
					char[] pixels = make_pattern(tmem, d[0], d[1], bd, fmt, pat);
					roundtrip_full(d[0], d[1], bd, fmt, pixels);
				}
			}
		}
	}
}

fn void test_roundtrip_all_filter_strategies_and_levels() @test => @pool()
{
	const png::FilterStrategy[*] STRATEGIES = { ADAPTIVE, NONE, SUB, UP, AVERAGE, PAETH };
	char[] pixels8 = make_pattern(tmem, 37, 29, 8, RGBA, DIAG_GRADIENT);
	char[] pixels16 = make_pattern(tmem, 19, 13, 16, RGB, DIAG_GRADIENT);

	foreach (strat : STRATEGIES)
	{
		roundtrip_full(37, 29, 8, RGBA, pixels8, strat);
		roundtrip_full(19, 13, 16, RGB, pixels16, strat);
	}

	for (int level = 1; level <= 9; level++)
	{
		roundtrip_full(37, 29, 8, RGBA, pixels8, ADAPTIVE, level);
	}
}

fn void test_adaptive_beats_unfiltered_on_gradients() @test => @pool()
{
	const uint W = 128;
	const uint H = 128;

	// Smooth 2D curved field (similar to a normal/height map) where neither rows nor pixels repeat verbatim.
	char[] smooth_2d = alloc::alloc_array(tmem, char, (sz)W * (sz)H * 3);
	for (uint y = 0; y < H; y++)
	{
		for (uint x = 0; x < W; x++)
		{
			sz off = ((sz)y * (sz)W + (sz)x) * 3;
			smooth_2d[off + 0] = (char)(((x * x + y * y) >> 5) & 0xFFu);
			smooth_2d[off + 1] = (char)(((x * 2u + y * 3u + ((x * y) >> 5)) & 0xFFu));
			smooth_2d[off + 2] = (char)(((255u - x) * 2u + ((y * y) >> 6)) & 0xFFu);
		}
	}
	Image smooth_img = { .width = W, .height = H, .bit_depth = 8, .format = RGB, .pixels = smooth_2d };
	char[] smooth_unfiltered = png::save_bytes(&smooth_img, mem, NONE)!!;
	defer alloc::free(mem, smooth_unfiltered);
	char[] smooth_adaptive = png::save_bytes(&smooth_img, mem, ADAPTIVE)!!;
	defer alloc::free(mem, smooth_adaptive);

	// Adaptive filtering must cut smooth 2D gradient PNGs by more than 50%.
	test::@check(smooth_adaptive.len * 2 < smooth_unfiltered.len);

	Image smooth_dec = png::load_bytes(smooth_adaptive)!!;
	defer smooth_dec.free();
	test::@check(smooth_dec.pixels == smooth_2d);

	// Linear axis and diagonal gradients must also round-trip cleanly and never regress vs unfiltered.
	const Pattern[*] GRADIENTS = { H_GRADIENT, V_GRADIENT, DIAG_GRADIENT };
	foreach (pat : GRADIENTS)
	{
		char[] pixels = make_pattern(tmem, W, H, 8, RGB, pat);
		Image img = { .width = W, .height = H, .bit_depth = 8, .format = RGB, .pixels = pixels };

		char[] unfiltered = png::save_bytes(&img, mem, NONE)!!;
		defer alloc::free(mem, unfiltered);
		char[] adaptive = png::save_bytes(&img, mem, ADAPTIVE)!!;
		defer alloc::free(mem, adaptive);

		test::@check(adaptive.len < unfiltered.len);

		Image decoded = png::load_bytes(adaptive)!!;
		defer decoded.free();
		test::@check(decoded.pixels == pixels);
	}
}

fn void test_adaptive_selects_expected_filters() @test => @pool()
{
	// Solid constant RGB image: row 1+ must pick Up (filter 2) because all residuals are zero.
	const uint W = 32;
	const uint H = 8;
	char[] solid = alloc::alloc_array(tmem, char, (sz)W * (sz)H * 3);
	for (sz i = 0; i < (sz)W * (sz)H; i++)
	{
		solid[i * 3 + 0] = 128;
		solid[i * 3 + 1] = 128;
		solid[i * 3 + 2] = 255;
	}
	Image img = { .width = W, .height = H, .bit_depth = 8, .format = RGB, .pixels = solid };
	char[] encoded = png::save_bytes(&img)!!;
	defer alloc::free(mem, encoded);

	// Extract IDAT payload and inspect per-row filter bytes.
	chunks::Chunk ihdr = chunks::parse_chunk(encoded, 8)!!;
	chunks::Chunk idat = chunks::parse_chunk(encoded, 8 + ihdr.total_size())!!;
	char[] scanlines = zlib::decompress(tmem, idat.data)!!;
	sz stride = (sz)W * 3 + 1;
	test::eq(scanlines[0], (char)1); // Row 0: Sub eliminates horizontal repetition
	for (uint y = 1; y < H; y++)
	{
		test::eq(scanlines[(sz)y * stride], (char)2); // Row y > 0: Up produces all-zero residuals
	}
}

fn void test_incompressible_noise_roundtrip() @test => @pool()
{
	// Large pseudo-random RGB image (> 32 KB window and > 16K token block) exercises stored/huffman fallback.
	const uint W = 128;
	const uint H = 96;
	char[] pixels = make_pattern(tmem, W, H, 8, RGB, NOISE);
	Image img = { .width = W, .height = H, .bit_depth = 8, .format = RGB, .pixels = pixels };

	char[] encoded = png::save_bytes(&img)!!;
	defer alloc::free(mem, encoded);
	// Must not bloat significantly past raw scanline size (stored-block ceiling).
	test::@check(encoded.len < pixels.len + (sz)H + 256);

	Image decoded = png::load_bytes(encoded)!!;
	defer decoded.free();
	test::@check(decoded.pixels == pixels);
}

fn void test_zlib_window_boundary_match() @test => @pool()
{
	// Regression test for matches at exact 32 KB window boundaries across compression levels.
	char[] data = alloc::alloc_array(tmem, char, 70000);
	uint s = 0x1234_5678u;
	for (sz i = 0; i < data.len; i++)
	{
		s = s * 1664525u + 1013904223u;
		data[i] = (char)(s >> 24);
	}
	// Match at 65534 pointing 32767 bytes back (triggers off-by-one window slide bugs).
	data[65534:8] = data[32767:8];

	const int[*] LEVELS = { 1, 4, 6, 9 };
	foreach (lvl : LEVELS)
	{
		char[] compressed = zlib::compress(tmem, data, lvl)!!;
		char[] inflated = zlib::decompress(tmem, compressed)!!;
		test::@check(inflated == data);
	}
}
