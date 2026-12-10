module image::png;
import image;
import image::png::chunks;
import image::png::filters;
import image::png::zlib;
import std::compression::deflate;
import std::hash::crc32;
import std::io::file;

<* Strategy for choosing each scanline's PNG filter during encoding. *>
alias FilterStrategy = filters::FilterStrategy;

<* Default deflate level used by `save_bytes` and `save_file`. *>
const int DEFAULT_COMPRESSION_LEVEL = zlib::DEFAULT_LEVEL;

fn bool is_valid_image(Image* img) @private
{
	if (img.width == 0 || img.height == 0) return false;
	if (img.bit_depth != 8 && img.bit_depth != 16) return false;
	return img.pixels.len >= (sz)img.width * (sz)img.height * img.bytes_per_pixel();
}

<*
 Encode an image as a lossless PNG stream (single IDAT).

 @param [&in] img : "The image to encode"
 @param [&inout] allocator : "The allocator for the encoded bytes"
 @param filter : "Per-scanline filter strategy (ADAPTIVE by default)"
 @param level : "Deflate compression effort from 1 (fastest) to 9 (smallest)"
 @require level >= deflate::MIN_LEVEL && level <= deflate::MAX_LEVEL : "Compression level out of range"

 @return "The PNG file bytes, owned by `allocator`"
 @return? INVALID_IMAGE_DATA, zlib::compress!
*>
fn char[]? save_bytes(
	Image* img,
	Allocator allocator = mem,
	FilterStrategy filter = ADAPTIVE,
	int level = DEFAULT_COMPRESSION_LEVEL
)
{
	if (!is_valid_image(img)) return INVALID_IMAGE_DATA~;

	sz bpp = img.bytes_per_pixel();
	sz scanline_bytes = (sz)img.height * ((sz)img.width * bpp + 1);
	char[] filtered = alloc::alloc_array(allocator, char, scanline_bytes);
	defer alloc::free(allocator, filtered);
	filters::encode_scanlines(img.pixels, filtered, img.width, img.height, bpp, filter);

	char[] compressed = zlib::compress(allocator, filtered, level)!;
	defer alloc::free(allocator, compressed);

	// Compression, filter and interlace methods stay 0.
	char[13] ihdr;
	bitorder::write(img.width, ihdr[0:4], UIntBE);
	bitorder::write(img.height, ihdr[4:4], UIntBE);
	ihdr[8] = img.bit_depth;
	ihdr[9] = color_type_of(img.format);

	char[] output = alloc::alloc_array(allocator, char, 8 + (12 + ihdr.len) + (12 + compressed.len) + 12);
	output[:8] = chunks::PNG_SIGNATURE[..];
	sz pos = 8;
	pos += write_chunk(output[pos..], "IHDR", ihdr[..]);
	pos += write_chunk(output[pos..], "IDAT", compressed);
	write_chunk(output[pos..], "IEND", {});
	return output;
}

<*
 Encode an image as PNG and write it to `path`.

 @param [&in] img : "The image to encode"
 @param path : "Destination file path"
 @param [&inout] allocator : "Temporary allocator for the encoded bytes"
 @param filter : "Per-scanline filter strategy (ADAPTIVE by default)"
 @param level : "Deflate compression effort from 1 (fastest) to 9 (smallest)"
 @require level >= deflate::MIN_LEVEL && level <= deflate::MAX_LEVEL : "Compression level out of range"

 @return? save_bytes!, file::save!
*>
fn void? save_file(
	Image* img,
	String path,
	Allocator allocator = mem,
	FilterStrategy filter = ADAPTIVE,
	int level = DEFAULT_COMPRESSION_LEVEL
)
{
	char[] data = save_bytes(img, allocator, filter, level)!;
	defer alloc::free(allocator, data);
	file::save(path, data)!;
}

<*
 Encode an image as PNG into temp memory.

 @param [&in] img : "The image to encode"
 @param filter : "Per-scanline filter strategy (ADAPTIVE by default)"
 @param level : "Deflate compression effort from 1 (fastest) to 9 (smallest)"
 @require level >= deflate::MIN_LEVEL && level <= deflate::MAX_LEVEL : "Compression level out of range"

 @return "The PNG file bytes, owned by `tmem`"
 @return? save_bytes!
*>
fn char[]? tsave_bytes(
	Image* img,
	FilterStrategy filter = ADAPTIVE,
	int level = DEFAULT_COMPRESSION_LEVEL
) => save_bytes(img, tmem, filter, level);

<*
 Encode an image as PNG using temp memory and write it to `path`.

 @param [&in] img : "The image to encode"
 @param path : "Destination file path"
 @param filter : "Per-scanline filter strategy (ADAPTIVE by default)"
 @param level : "Deflate compression effort from 1 (fastest) to 9 (smallest)"
 @require level >= deflate::MIN_LEVEL && level <= deflate::MAX_LEVEL : "Compression level out of range"

 @return? save_file!
*>
fn void? tsave_file(
	Image* img,
	String path,
	FilterStrategy filter = ADAPTIVE,
	int level = DEFAULT_COMPRESSION_LEVEL
) => save_file(img, path, tmem, filter, level);

<*
 Write one chunk (length, type, data, CRC) to the start of `buf`.

 @require chunk_type.len == 4 : "Chunk types are four characters"
 @require buf.len >= 12 + data.len : "Buffer too small"

 @return "Bytes written"
*>
fn sz write_chunk(char[] buf, String chunk_type, char[] data) @private
{
	sz len = data.len;
	bitorder::write((uint)len, buf[0:4], UIntBE);
	buf[4:4] = chunk_type[..];
	buf[8:len] = data[..];
	bitorder::write(crc32::hash(buf[4:4 + len]), buf[8 + len:4], UIntBE);
	return 12 + len;
}

fn char color_type_of(PixelFormat format) @private
{
	switch (format)
	{
		case GRAYSCALE: return chunks::COLOR_TYPE_GRAYSCALE;
		case GRAYSCALE_ALPHA: return chunks::COLOR_TYPE_GRAYSCALE_ALPHA;
		case RGB: return chunks::COLOR_TYPE_RGB;
		case RGBA: return chunks::COLOR_TYPE_RGBA;
	}
}
